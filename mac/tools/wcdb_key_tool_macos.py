#!/usr/bin/env python3
"""wcdb-key-tool (macOS) — 微信数据库密钥提取工具

macOS 微信数据库密钥提取工具。老版本走内存扫描，微信 4.1.10+ 走 LLDB
断点抓 passphrase + PBKDF2 派生，原理与 Linux 版（wcdb_key_tool.py）一致。

Usage:
    sudo python3 wcdb_key_tool_macos.py extract          # 提取密钥（首次需要重新登录微信）
    sudo python3 wcdb_key_tool_macos.py decrypt           # 解密数据库
    sudo python3 wcdb_key_tool_macos.py extract --decrypt  # 提取 + 解密一步完成

Requirements:
    - Python 3.10+
    - lldb（随 Xcode Command Line Tools 安装：xcode-select --install）
    - 微信需先 ad-hoc 重签名去除 Hardened Runtime（见下方 Prerequisite）
    - Root 权限（task_for_pid / lldb attach 需要）

Prerequisite（每次微信自动更新后可能需要重做一次）:
    sudo codesign --force --sign - /Applications/WeChat.app
    然后重启微信
    注意：不要用 --deep —— 微信内置 Chromium 内核有上百个嵌套 framework，
    --deep 递归重签会在子 framework 上失败；只签外层即可去掉主程序 runtime 标志。

https://github.com/TANGandXUE/wcdb-key-tool
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import hashlib
import hmac as hmac_mod
import json
import logging
import os
import pathlib
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import time

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
logger = logging.getLogger(__name__)

_print = lambda *a, **kw: print(*a, flush=True, **kw)  # noqa: E731

# ============================================================
# Constants
# ============================================================
PAGE_SZ = 4096
KEY_SZ = 32
SALT_SZ = 16
IV_SZ = 16
HMAC_SZ = 64
RESERVE_SZ = 80  # IV(16) + HMAC(64)
SQLITE_HDR = b"SQLite format 3\x00"

PASSPHRASE_FILE = os.path.join(os.path.expanduser("~"), ".wcdb-key-tool", "wechat-passphrase.json")


# ============================================================
# AES-CBC via CommonCrypto (macOS 系统自带，无需第三方依赖)
# ============================================================

_libSystem = ctypes.CDLL(ctypes.util.find_library("System"))
_libSystem.CCCrypt.argtypes = [
    ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
    ctypes.c_char_p, ctypes.c_size_t,
    ctypes.c_char_p,
    ctypes.c_char_p, ctypes.c_size_t,
    ctypes.c_char_p, ctypes.c_size_t,
    ctypes.POINTER(ctypes.c_size_t),
]
_libSystem.CCCrypt.restype = ctypes.c_int32

_kCCDecrypt = 1
_kCCAlgorithmAES = 0


def aes_cbc_decrypt(key: bytes, iv: bytes, data: bytes) -> bytes:
    """AES-256-CBC 解密（无 padding），走 CommonCrypto 的 CCCrypt。"""
    out_buf = ctypes.create_string_buffer(len(data) + 32)
    out_len = ctypes.c_size_t(0)
    status = _libSystem.CCCrypt(
        _kCCDecrypt, _kCCAlgorithmAES, 0,  # options=0 -> 无 padding，SQLCipher 自管 padding
        key, len(key),
        iv,
        data, len(data),
        out_buf, len(out_buf),
        ctypes.byref(out_len),
    )
    if status != 0:
        raise RuntimeError(f"CCCrypt 解密失败: status={status}")
    return out_buf.raw[: out_len.value]


# ============================================================
# HMAC Verification（与 SQLCipher4 规范一致，跨平台通用）
# ============================================================

def verify_enc_key(enc_key: bytes, db_page1: bytes) -> bool:
    """通过 HMAC-SHA512 校验 page 1 验证 enc_key 是否正确。

    SQLCipher4 参数：
    - MAC salt = DB salt XOR 0x3A
    - MAC key = PBKDF2(enc_key, mac_salt, iterations=2, sha512, 32B)
    - HMAC 范围: page1[16:4032]
    - 存储的 HMAC: page1[4032:4096] (64B SHA512)
    """
    salt = db_page1[:SALT_SZ]
    mac_salt = bytes(b ^ 0x3A for b in salt)
    mac_key = hashlib.pbkdf2_hmac("sha512", enc_key, mac_salt, 2, dklen=KEY_SZ)
    hmac_data = db_page1[SALT_SZ: PAGE_SZ - 80 + 16]
    stored_hmac = db_page1[PAGE_SZ - 64: PAGE_SZ]
    hm = hmac_mod.new(mac_key, hmac_data, hashlib.sha512)
    hm.update(struct.pack("<I", 1))
    return hm.digest() == stored_hmac


# ============================================================
# DB File Collection
# ============================================================

def collect_db_files(db_dir: str) -> tuple[list, dict]:
    """遍历 db_dir 收集所有 .db 文件及其 salt。

    Returns:
        db_files: [(rel_path, abs_path, size, salt_hex, page1_bytes), ...]
        salt_to_dbs: {salt_hex: [rel_path, ...]}
    """
    db_files: list = []
    salt_to_dbs: dict[str, list[str]] = {}
    for root, _dirs, files in os.walk(db_dir):
        for name in files:
            if not name.endswith(".db") or name.endswith("-wal") or name.endswith("-shm"):
                continue
            path = os.path.join(root, name)
            size = os.path.getsize(path)
            if size < PAGE_SZ:
                continue
            with open(path, "rb") as f:
                page1 = f.read(PAGE_SZ)
            rel = os.path.relpath(path, db_dir)
            salt = page1[:SALT_SZ].hex()
            db_files.append((rel, path, size, salt, page1))
            salt_to_dbs.setdefault(salt, []).append(rel)
    return db_files, salt_to_dbs


# ============================================================
# 内存扫描（微信 4.0.x：raw key 仍以明文缓存在进程内存）
# ============================================================
#
# 前提：目标 App 需先重签名移除 Hardened Runtime（见文件头 Prerequisite），
# 否则内核会拒绝 task_for_pid。

KERN_SUCCESS = 0
VM_REGION_BASIC_INFO_64 = 9
VM_REGION_BASIC_INFO_COUNT_64 = 9
VM_PROT_READ = 0x01

_WECHAT_KEY_PATTERN = re.compile(rb"x'([0-9a-f]{96})'")


class vm_region_basic_info_64(ctypes.Structure):
    _fields_ = [
        ("protection", ctypes.c_int32),
        ("max_protection", ctypes.c_int32),
        ("inheritance", ctypes.c_uint32),
        ("shared", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32),
        ("offset", ctypes.c_uint64),
        ("behavior", ctypes.c_int32),
        ("user_wired_count", ctypes.c_uint16),
    ]


class SignatureInvalidError(RuntimeError):
    """所有微信进程 task_for_pid 失败（签名被系统还原），需要重新执行重签名。"""


class KeysNotFoundError(RuntimeError):
    """能读内存但扫不到密钥（微信可能未登录，或已是 4.1.10+ 不再缓存明文密钥）。"""


def _task_for_pid(pid: int) -> int:
    task = ctypes.c_uint32(0)
    kr = _libSystem.task_for_pid(_libSystem.mach_task_self(), ctypes.c_int(pid), ctypes.byref(task))
    if kr != KERN_SUCCESS:
        raise PermissionError(
            f"task_for_pid failed for PID={pid} (kern_return={kr})。"
            "请确认已对微信执行重签名（见文件头 Prerequisite）并重启微信。"
        )
    return task.value


def _enum_readable_regions(task: int) -> list[tuple[int, int]]:
    regions: list[tuple[int, int]] = []
    address = ctypes.c_uint64(0)
    size = ctypes.c_uint64(0)
    info = vm_region_basic_info_64()
    info_count = ctypes.c_uint32(VM_REGION_BASIC_INFO_COUNT_64)
    object_name = ctypes.c_uint32(0)

    while True:
        kr = _libSystem.mach_vm_region(
            ctypes.c_uint32(task),
            ctypes.byref(address),
            ctypes.byref(size),
            ctypes.c_int(VM_REGION_BASIC_INFO_64),
            ctypes.byref(info),
            ctypes.byref(info_count),
            ctypes.byref(object_name),
        )
        if kr != KERN_SUCCESS:
            break

        reg_size = size.value
        if (info.protection & VM_PROT_READ) and 0 < reg_size < 500 * 1024 * 1024:
            regions.append((address.value, reg_size))

        next_addr = address.value + reg_size
        if next_addr <= address.value:
            break
        address.value = next_addr

    return regions


def _read_memory(task: int, address: int, size: int) -> bytes | None:
    data_ptr = ctypes.c_uint64(0)
    data_size = ctypes.c_uint64(0)
    kr = _libSystem.mach_vm_read(
        ctypes.c_uint32(task),
        ctypes.c_uint64(address),
        ctypes.c_uint64(size),
        ctypes.byref(data_ptr),
        ctypes.byref(data_size),
    )
    if kr != KERN_SUCCESS:
        return None
    try:
        return ctypes.string_at(data_ptr.value, data_size.value)
    finally:
        _libSystem.mach_vm_deallocate(_libSystem.mach_task_self(), data_ptr, data_size)


def _find_pids(process_name: str) -> list[int]:
    try:
        r = subprocess.run(["pgrep", "-x", process_name], capture_output=True, text=True)
        return [int(p) for p in r.stdout.strip().split() if p.strip().isdigit()]
    except (FileNotFoundError, ValueError):
        return []


def _scan_memory_raw_key(db_dir: str, keys_file: str) -> dict:
    """扫描微信进程内存，匹配 x'<64hex_enc_key><32hex_salt>' 明文密钥模式（微信 4.0.x）。"""
    db_files, salt_to_dbs = collect_db_files(db_dir)
    if not db_files:
        raise RuntimeError(f"在 {db_dir} 未找到可解密的 .db 文件")

    _print(f"找到 {len(db_files)} 个数据库, {len(salt_to_dbs)} 个不同的 salt")

    pids = _find_pids("WeChat")
    if not pids:
        # 非致命：launch 模式下微信稍后才由 lldb 亲自启动，此刻必然找不到进程；
        # attach 模式下 capture_passphrase_lldb 会再找一次并给出更明确的提示。
        # 绝不能抛裸 RuntimeError——否则 cmd_extract 的 except 接不住，程序会在
        # 到达 LLDB 捕获之前就崩溃（实测过的崩溃点）。
        raise KeysNotFoundError("未找到微信进程（可能尚未启动），交由 LLDB 步骤处理")
    _print(f"找到微信进程: {pids}")

    key_map: dict[str, str] = {}
    remaining_salts = set(salt_to_dbs.keys())
    task_ok_count = 0
    t0 = time.time()

    for pid in pids:
        if not remaining_salts:
            break
        _print(f"\n[*] 扫描 PID={pid}")
        try:
            task = _task_for_pid(pid)
            task_ok_count += 1
        except PermissionError as e:
            _print(f"[WARN] {e}")
            continue

        regions = _enum_readable_regions(task)
        total_mb = sum(s for _, s in regions) / 1024 / 1024
        _print(f"  {len(regions)} 个区域, {total_mb:.0f}MB")

        for base, size in regions:
            if not remaining_salts:
                break
            data = _read_memory(task, base, size)
            if not data:
                continue
            for m in _WECHAT_KEY_PATTERN.finditer(data):
                hex_str = m.group(1).decode()
                enc_key_hex, salt_hex = hex_str[:64], hex_str[64:]
                if salt_hex not in remaining_salts:
                    continue
                enc_key = bytes.fromhex(enc_key_hex)
                for rel, _path, _sz, s, page1 in db_files:
                    if s == salt_hex and verify_enc_key(enc_key, page1):
                        key_map[salt_hex] = enc_key_hex
                        remaining_salts.discard(salt_hex)
                        _print(f"  [FOUND] salt={salt_hex} enc_key={enc_key_hex}")
                        break

    _print(f"\n扫描完成: {time.time() - t0:.1f}s, {len(pids)} 个进程")

    if not key_map:
        if task_ok_count == 0:
            raise SignatureInvalidError(
                "所有微信进程都无法读取内存（task_for_pid 失败），微信签名可能被系统更新还原，需重新执行重签名。"
            )
        raise KeysNotFoundError("能读内存但未扫到密钥（微信可能未登录，或已是不再缓存明文密钥的新版本）")

    _save_results(db_files, salt_to_dbs, key_map, db_dir, keys_file)
    return key_map


# ============================================================
# LLDB 断点捕获（微信 4.1.10+：内存里只剩 passphrase，需断点系统函数）
# ============================================================
#
# 微信 4.1.10 起改为在内存中只保留 passphrase（不再是可直接使用的 raw key），
# SQLCipher4 派生密钥时调用的是苹果系统函数 CCKeyDerivationPBKDF
# （CommonCrypto 导出符号，系统自带，不需要对被剥符号的微信二进制做逆向）。
# 在该函数下断点，等待用户退出登录再重新登录（触发数据库重新打开 -> 重新派生），
# 从参数寄存器读出 32 字节 passphrase：
#   CCKeyDerivationPBKDF(alg, password, passwordLen, salt, saltLen, prf, rounds, ...)
#   arm64:  x1=password, x2=passwordLen(==32)
#   x86_64: rsi=password, rdx=passwordLen(==32)

DEFAULT_TIMEOUT = 180


class CaptureError(RuntimeError):
    pass


def check_lldb_prerequisites() -> list[str]:
    issues = []
    if not shutil.which("lldb"):
        issues.append("未检测到 lldb，请安装 Xcode Command Line Tools: xcode-select --install")

    # LLDB attach 同样受 Hardened Runtime 保护：微信未重签名时 attach 必然失败。
    # 提前检测并在提示里给出可复制的修复命令，避免用户等 180 秒后才发现根因。
    # macOS 15+/26 上原版微信带 com.apple.macl 保护、连 root 都改不了，
    # 脚本会改用「克隆 app 再重签」方案，并把实际路径通过 WX_APP_PATH 传入。
    wxapp = os.environ.get("WX_APP_PATH", "").strip()
    if not wxapp or not os.path.isdir(wxapp):
        wxapp = "/Applications/WeChat.app"
    if not os.path.isdir(wxapp):
        wxapp = os.path.expanduser("~/Applications/WeChat.app")
    if os.path.isdir(wxapp):
        try:
            r = subprocess.run(["codesign", "-dv", "--verbose=4", wxapp],
                               capture_output=True, text=True, timeout=10)
            if "(runtime)" in (r.stderr + r.stdout):
                issues.append(
                    "微信尚未重签名（带 Hardened Runtime 保护），调试器无法附加。\n"
                    "      → 请重新打开 app，点『数据库密钥』那一行完成重签名；\n"
                    "      → 或手动执行：sudo codesign --force --sign - " + wxapp + "\n"
                    "      （不要加 --deep：微信内置 Chromium 内核有上百个嵌套 framework，--deep 会在子 framework 上失败）"
                )
        except Exception:
            pass
    return issues


def _find_wechat_pid() -> int | None:
    r = subprocess.run(["pgrep", "-x", "WeChat"], capture_output=True, text=True)
    pids = [int(p) for p in r.stdout.split() if p.strip().isdigit()]
    return pids[0] if pids else None


def _cleanup_lldb_orphans() -> None:
    for pat in (["pkill", "-9", "-x", "lldb"],
                ["pkill", "-9", "-f", "LLDB.framework.*debugserver"]):
        try:
            subprocess.run(pat, capture_output=True, timeout=5)
        except Exception:
            pass


def _parse_passphrase(out: str) -> str | None:
    """从 lldb `memory read --format x` 的 hexdump 中解析 32 字节 passphrase。

    兼容两种 LLDB 输出：
      0x000000016fdff3b0: 0x12 0x34 0x56 ...
      0x000000016fdff3b0: 12 34 56 ...
    只认「地址: 后跟字节」的行，避免把 attach/detach 日志里的十六进制地址误当密钥。
    """
    by: list[str] = []
    for line in out.splitlines():
        m = re.match(r"^\s*0x[0-9a-fA-F]+:\s+(.*)$", line)
        if not m:
            continue
        found = re.findall(
            r"0x([0-9a-fA-F]{2})|(?<![0-9a-fA-F])([0-9a-fA-F]{2})(?![0-9a-fA-F])",
            m.group(1),
        )
        by += [a or b for a, b in found]
    return "".join(by[:32]) if len(by) >= 32 else None


def capture_passphrase_lldb(timeout: int = DEFAULT_TIMEOUT, mode: str = "relogin",
                            launch_app: str | None = None) -> str:
    """在 CCKeyDerivationPBKDF 上断点，捕获微信 4.1.10+ 的 32 字节 passphrase。

    两种触发方式：
    - launch_app 指定 app 路径：用 lldb **直接启动**微信，断点在进程诞生前就挂好。
      微信启动/自动登录那一刻的密钥派生会立即命中，用户无需「退出登录再登录」。
      这是最可靠的方式——实测微信「退出登录」会让整个进程 exit，
      重新登录跑的是新进程，attach 到旧进程的断点永远抓不到（hit count=0）。
    - 否则 attach 到已运行的微信，提示用户退出重登（旧方式，仅作兼容兜底）。
    """
    import platform
    import plistlib
    # 前置检测必须先于任何「已挂好」提示，避免用户白等一场
    issues = check_lldb_prerequisites()
    if issues:
        raise CaptureError("; ".join(issues))

    is_arm = platform.machine() in ("arm64", "aarch64")
    pw_reg, len_reg = ("x1", "x2") if is_arm else ("rsi", "rdx")
    # ★关键★：微信启动早期会多次调用 CCKeyDerivationPBKDF（解密配置/登录凭据等），
    # 只按 passwordLen==32 过滤会命中第一次「无关调用」，抓到错 passphrase，
    # 导致 PBKDF2 派生出的 26 个密钥全部 HMAC 校验失败（实测过的坑）。
    # 数据库密钥派生这一次的 rounds 固定为 256000（SQLCipher4 规范），
    # arm64 下 rounds 在第 7 个参数 x6。加这个条件即可只命中数据库派生。
    rounds_reg = "x6" if is_arm else None
    bp_cond = f"${len_reg} == 32 && ${rounds_reg} == 256000" if is_arm else f"${len_reg} == 32"

    if launch_app:
        # 从 Info.plist 解析真正的可执行文件名，拼出二进制路径
        info = os.path.join(launch_app, "Contents", "Info.plist")
        exe_name = "WeChat"
        try:
            with open(info, "rb") as f:
                exe_name = plistlib.load(f).get("CFBundleExecutable", "WeChat")
        except Exception:
            pass
        exe = os.path.join(launch_app, "Contents", "MacOS", exe_name)
        if not os.path.isfile(exe):
            raise CaptureError(f"找不到微信可执行文件: {exe}")

        # 必须清干净残留进程，否则新启动的实例会把请求转给已有进程后自己退出
        subprocess.run(["pkill", "-9", "-x", "WeChat"], capture_output=True, timeout=5)
        time.sleep(1)

        action = "等待微信启动并登录（自动登录或扫一次码）"
        _print("[*] 正在用调试器启动微信（断点从进程第一刻就挂好）…")
        script = (
            "settings set target.preload-symbols false\n"
            f'target create "{exe}"\n'
            f"breakpoint set -n CCKeyDerivationPBKDF -c '{bp_cond}'\n"
            "breakpoint list\n"
            "breakpoint command add 1\n"
            f"memory read --size 1 --count 32 --format x ${pw_reg}\n"
            + (f"expr (int)${rounds_reg}\n" if is_arm else "") +
            "detach\n"
            "quit\n"
            "DONE\n"
            # 注意：不要用 --no-stdin，本机 lldb-1500 报 unknown option，
            # 会导致整个 launch 失败、断点永不命中（已实测）。
            "process launch\n"
        )
    else:
        action = "退出登录 → 重新登录"
        _print("[*] 正在挂调试器…挂好后请【退出登录 → 重新登录】来触发捕获。")
        pid = _find_wechat_pid()
        if not pid:
            raise CaptureError("未找到微信进程，请先启动并登录微信")
        script = (
            "settings set target.preload-symbols false\n"
            f"process attach -p {pid}\n"
            f"breakpoint set -n CCKeyDerivationPBKDF -c '{bp_cond}'\n"
            "breakpoint list\n"
            "breakpoint command add 1\n"
            f"memory read --size 1 --count 32 --format x ${pw_reg}\n"
            + (f"expr (int)${rounds_reg}\n" if is_arm else "") +
            "detach\n"
            "quit\n"
            "DONE\n"
            "process continue\n"
        )
    fd, sp = tempfile.mkstemp(suffix=".lldb", prefix="wxcap_")
    with os.fdopen(fd, "w") as f:
        f.write(script)

    # 用 sleep 保活 stdin：lldb continue 后是异步的，必须等命中才能收尾，
    # 否则读到 EOF 就直接退出，根本等不到用户重新登录触发断点。
    #
    # ★关键★：必须清掉 PYTHONHOME/PYTHONPATH。本工具运行在 app 内置 Python 上，
    # 调用方通过 sudo env PYTHONHOME=... 传入；而 lldb 自带一个系统 Python 3.9
    # 解释器，若继承了这个 PYTHONHOME（指向 3.12 runtime），lldb 启动即崩溃：
    #   Fatal Python error: init_fs_encoding ... No module named 'encodings'
    # 表现就是断点从未挂上、空等整个 timeout。清除后 lldb 用回自己的解释器。
    child_env = os.environ.copy()
    for _k in ("PYTHONHOME", "PYTHONPATH", "PYTHONEXECUTABLE", "__PYVENV_LAUNCHER__"):
        child_env.pop(_k, None)
    proc = subprocess.Popen(
        ["bash", "-c", f"( cat {sp}; sleep {timeout} ) | TERM=dumb lldb"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        env=child_env,
    )
    buf = ""
    deadline = time.time() + timeout
    # 每 30 秒给一次可见反馈，避免用户以为卡死；同时明确告诉用户该做什么
    next_hint = deadline - timeout + 5
    try:
        while time.time() < deadline:
            r, _, _ = select.select([proc.stdout], [], [], 3.0)
            if r:
                line = proc.stdout.readline()
                if not line:
                    if proc.poll() is not None:
                        break
                    continue
                buf += line
            if _parse_passphrase(buf):
                break
            # 启动期致命错误立即中止，不再让用户白等整个 timeout
            if ("Fatal Python error" in buf or "ModuleNotFoundError: No module named 'encodings'" in buf
                    or "No module named 'encodings'" in buf):
                raise CaptureError(
                    "调试器(lldb)启动失败：它的内嵌 Python 被 PYTHONHOME 污染。"
                    "本版本应已在启动 lldb 时清除该变量；若仍出现，请把这段原始输出发给开发者。"
                )
            now = time.time()
            if now >= next_hint:
                remain = max(0, int(deadline - now))
                _print(f"[*] 等待中… 剩余 {remain}s —— 请【{action}】来触发捕获")
                next_hint = now + 30
    finally:
        try:
            proc.terminate()
            proc.wait(timeout=3)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        try:
            os.unlink(sp)
        except OSError:
            pass
        _cleanup_lldb_orphans()

    ph = _parse_passphrase(buf)
    if ph:
        logger.info("LLDB passphrase 捕获成功")
        return ph

    # 失败时把 LLDB 原始输出打出来——之前被完全吞掉，导致反复失败却无法定位。
    # 这些输出能直接看出：断点是否 resolved、有没有命中、attach 是否被拒。
    _print("\n----- 调试器原始输出（供排查）-----")
    tail = buf.strip()
    _print(tail[-3000:] if len(tail) > 3000 else (tail or "(调试器没有任何输出)"))
    _print("------------------------------------")
    raise CaptureError(f"未捕获到 passphrase，请确认在等待期间完成了【{action}】")


# ============================================================
# 微信 4.1.x raw-key 模式：CCCryptorCreate hook 抓逐库 enc_key
# ============================================================
# 微信 4.1.x 用 SQLCipher 的 raw-key 模式：每个数据库有独立 32 字节 enc_key，
# 直接作为 AES key，不存在一个全局 passphrase 能派生所有库。
# 关键：key 只在 CCCryptorCreate 调用瞬间出现在寄存器（x3），调用后即被覆盖，
# 所以必须在数据库打开前挂断点，在回调里读寄存器。
# 方案实测 26/26 库成功（来源：dylan121322/wxkey-hook）。
CAPTURED_FILE = "/tmp/wxkey_captured.txt"


def _xor_3a(hex_salt: str) -> str:
    return bytes(b ^ 0x3A for b in bytes.fromhex(hex_salt)).hex()


def _parse_captured_keys(path: str) -> dict[str, set[str]]:
    """解析 hook 输出 → {rawkey_hex: {mac_salt_hex, ...}}（只取 rounds=2）。"""
    raw2salts: dict[str, set[str]] = {}
    pat = re.compile(
        r"rounds=(\d+)\s+pwlen=(\d+)\s+rawkey=([0-9a-f]{64})\s+salt=([0-9a-f]{32})"
    )
    try:
        with open(path, errors="ignore") as f:
            for line in f:
                m = pat.search(line)
                if not m:
                    continue
                if int(m.group(1)) != 2:  # 只要逐库的 mac_key 派生（rounds=2）
                    continue
                raw2salts.setdefault(m.group(3), set()).add(m.group(4))
    except OSError:
        pass
    return raw2salts


def _match_captured_keys(db_files: list) -> dict[str, str]:
    """暴力校验：每个抓到的 AES key × 每个库 page1 做 HMAC，通过即认定。

    微信 4.2.x 上 PBKDF 的 salt 参数与磁盘 file_salt 的对应关系不稳定，
    因此不再依赖 salt 匹配；page-1 HMAC 校验本身是密钥正确性的黄金标准
    （见 3351666087/wechat-key-macos method.md §2 / §4a）。
    复杂度 O(keys × dbs)，key 通常几十个、库几十个，秒级完成。

    Returns: {salt_hex: enc_key_hex}（已通过 HMAC 校验）。
    """
    # 从捕获文件取所有 AES key（去重）
    keys: set[str] = set()
    try:
        with open(CAPTURED_FILE, errors="ignore") as f:
            for line in f:
                m = re.search(r"\[AESKEY\].*key=([0-9a-f]{64})", line)
                if m:
                    keys.add(m.group(1))
    except OSError:
        pass
    if not keys:
        return {}

    key_map: dict[str, str] = {}
    remaining = list(db_files)
    _print(f"[*] 暴力校验 {len(keys)} 个 key × {len(remaining)} 个库…")
    for rel, path, size, salt_hex, page1 in remaining:
        for k in keys:
            if verify_enc_key(bytes.fromhex(k), page1):
                key_map[salt_hex] = k
                _print(f"  ✓ {rel}  HMAC OK (key {k[:8]}...)")
                break
    return key_map


def capture_keys_hook(launch_app: str, db_files: list, timeout: int = 120,
                      min_keys: int = 0) -> dict[str, str]:
    """hook 用户已登录的微信进程，抓每次读库时流过 CommonCrypto 的 AES key。

    关键（避免之前反复失败的根因）：
      - 绝不能用 sudo 启动微信——那会进入 root 的空容器、读不到用户真实数据库，
        抓到的 key 与磁盘上的库完全对不上（实测 da63328a... 那次就是）。
      - 微信必须由【当前用户身份】正常启动并登录，调试器只 attach 上去抓 key。
      - hook 三个加密函数（CCCryptorCreate / CCCrypt / CCCryptorCreateWithMode），
        过滤 AES + keyLen==32；回调不停进程，微信正常读库时 key 会不断流过。
      - 抓到后暴力 HMAC 校验（见 _match_captured_keys），谁通过就是哪个库的 key。

    Returns: {salt_hex: enc_key_hex}（逐库真实密钥）。
    """
    import platform

    is_arm = platform.machine() in ("arm64", "aarch64")
    if not is_arm:
        raise CaptureError("当前为非 arm64 架构，raw-key hook 方案仅支持 Apple Silicon（x86_64 寄存器映射不同）")

    issues = check_lldb_prerequisites()
    if issues:
        raise CaptureError("; ".join(issues))

    # 定位 hook 脚本（与本工具同目录）
    hook_py = os.path.join(os.path.dirname(os.path.abspath(__file__)), "wx_hook.py")
    if not os.path.isfile(hook_py):
        raise CaptureError(f"缺少 hook 脚本: {hook_py}")

    # 找用户身份正在运行的微信进程（绝不能自己启动，否则进 root 空容器）
    pids = _find_pids("WeChat")
    if not pids:
        raise CaptureError(
            "微信没有运行。请先用你自己的账号正常打开并登录微信（不是本脚本启动的），"
            "确认能看到聊天列表后，再重新运行本工具。"
        )
    pid = pids[0]
    _print(f"[*] 附加到已登录的微信进程 PID={pid}（不会重启微信）")

    # 清空捕获文件（以 root 写，先建好并放宽权限）
    try:
        with open(CAPTURED_FILE, "w"):
            pass
        os.chmod(CAPTURED_FILE, 0o666)
    except OSError:
        pass

    if min_keys <= 0:
        min_keys = min(len(db_files), 30)

    # LLDB 脚本：attach 到用户微信 → 挂三个 hook → continue 让它正常跑。
    # 注意：断点回调 return False 不停进程；attach 后必须 process continue，
    # 否则进程一直处于 SIGSTOP，微信不会读库、断点永不命中。
    lldb_cmds = (
        f"command script import {hook_py}\n"
        "breakpoint set -n CCCryptorCreate\n"
        "breakpoint command add -F wx_hook.cryptor_bp\n"
        "breakpoint set -n CCCrypt\n"
        "breakpoint command add -F wx_hook.crypt_bp\n"
        "breakpoint set -n CCCryptorCreateWithMode\n"
        "breakpoint command add -F wx_hook.cryptormode_bp\n"
        f"process attach -p {pid}\n"
        "process continue\n"
    )
    fd, sp = tempfile.mkstemp(suffix=".lldb", prefix="wxhook_")
    with os.fdopen(fd, "w") as f:
        f.write(lldb_cmds)

    child_env = os.environ.copy()
    for _k in ("PYTHONHOME", "PYTHONPATH", "PYTHONEXECUTABLE", "__PYVENV_LAUNCHER__"):
        child_env.pop(_k, None)
    proc = subprocess.Popen(
        ["bash", "-c", f"( cat {sp}; sleep {timeout} ) | TERM=dumb lldb"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=child_env,
    )
    buf = ""
    got_enough = False
    deadline = time.time() + timeout
    next_hint = time.time() + 10
    last_count = 0
    stable = 0
    hint_stage = 0
    try:
        while time.time() < deadline:
            r, _, _ = select.select([proc.stdout], [], [], 2.0)
            if r:
                line = proc.stdout.readline()
                if line:
                    buf += line
            try:
                with open(CAPTURED_FILE, errors="ignore") as f:
                    content = f.read()
            except OSError:
                content = ""
            cnt = content.count("[AESKEY]")
            if cnt != last_count:
                last_count = cnt
                stable = 0
            else:
                stable += 1
            # 收集到与库数量相当的 key，或数量稳定一段时间，就认为完成
            if cnt >= min_keys:
                got_enough = True
                break
            if cnt >= 3 and stable >= 8:
                got_enough = True
                break
            if time.time() >= next_hint:
                if hint_stage == 0:
                    _print("[*] 调试器已挂好。现在请去微信里【随便打开几个聊天窗口、翻几条消息】，")
                    _print("    让微信读取数据库（这样 key 才会流过）…")
                    hint_stage = 1
                else:
                    _print(f"[*] 已捕获 {cnt} 个 key…（如偏少，请继续在微信里多开几个聊天/通讯录）")
                next_hint = time.time() + 15
            if ("Fatal Python error" in buf or "No module named" in buf
                    or "could not load" in buf.lower()):
                break
    finally:
        try:
            proc.terminate()
            proc.wait(timeout=3)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        try:
            os.unlink(sp)
        except OSError:
            pass
        _cleanup_lldb_orphans()
        # 关键：保留用户的微信进程运行（它是用户身份启动的、读的是真实数据库）。
        # lldb detach 后微信可能短暂 SIGSTOP，发 SIGCONT 让它继续正常可用。
        subprocess.run(["kill", "-CONT", str(pid)], capture_output=True, timeout=5)

    try:
        with open(CAPTURED_FILE, errors="ignore") as f:
            content = f.read()
    except OSError:
        content = ""
    aes_cnt = content.count("[AESKEY]")
    _print(f"[*] 调试器捕获到 {aes_cnt} 个 AES key，正在匹配数据库…")

    if not got_enough and aes_cnt < 3:
        _print("\n----- 调试器原始输出（供排查）-----")
        _print(buf[-3000:] if len(buf) > 3000 else (buf or "(无输出)"))
        _print("------------------------------------")
        raise CaptureError("未能捕获到足够的密钥（少于3个），请把上面的原始输出发开发者")

    key_map = _match_captured_keys(db_files)
    if not key_map:
        _print("\n----- 调试器原始输出（供排查）-----")
        _print(buf[-3000:] if len(buf) > 3000 else (buf or "(无输出)"))
        _print("------------------------------------")
        raise CaptureError("抓到了密钥但没能匹配/校验任何数据库，请把上面的原始输出发开发者")
    return key_map


def load_passphrase() -> str | None:
    try:
        with open(PASSPHRASE_FILE, "r") as f:
            return json.load(f).get("passphrase")
    except (FileNotFoundError, json.JSONDecodeError, KeyError, PermissionError):
        # PermissionError：旧版本以 sudo 写出 root:root 600 文件，普通用户读不到。
        # 当作「无缓存」处理，走重新捕获流程；新版本保存时会用 SUDO_USER 修正属主。
        return None


def save_passphrase(passphrase: str) -> None:
    os.makedirs(os.path.dirname(PASSPHRASE_FILE), exist_ok=True)
    with open(PASSPHRASE_FILE, "w") as f:
        json.dump({"passphrase": passphrase}, f, indent=2)
    # 本工具以 sudo 运行，默认写出的文件属主是 root、权限 600。
    # 这会导致：(1) 普通用户（含 app 的非 sudo 读取、排查）读不到；
    #            (2) 下次以普通用户身份加载 passphrase 时静默失败。
    # 用 SUDO_USER 把属主还给真实用户，并放宽到 600（仅属主可读写，仍安全）。
    try:
        real_user = os.environ.get("SUDO_USER")
        if real_user:
            import pwd
            pw = pwd.getpwnam(real_user)
            os.chown(os.path.dirname(PASSPHRASE_FILE), pw.pw_uid, pw.pw_gid)
            os.chown(PASSPHRASE_FILE, pw.pw_uid, pw.pw_gid)
    except (KeyError, OSError, PermissionError):
        pass
    os.chmod(PASSPHRASE_FILE, 0o600)
    logger.info(f"passphrase 已保存到 {PASSPHRASE_FILE}")


# ============================================================
# PBKDF2 Key Derivation（拿到 passphrase 后，两个平台通用）
# ============================================================

def _derive_keys_from_passphrase(passphrase: bytes, db_files: list, salt_to_dbs: dict) -> dict:
    key_map: dict[str, str] = {}
    total = len(salt_to_dbs)
    for i, salt_hex in enumerate(salt_to_dbs):
        salt = bytes.fromhex(salt_hex)
        enc_key = hashlib.pbkdf2_hmac("sha512", passphrase, salt, 256000, dklen=KEY_SZ)
        for _rel, _path, _sz, s, page1 in db_files:
            if s == salt_hex and verify_enc_key(enc_key, page1):
                key_map[salt_hex] = enc_key.hex()
                break
        if (i + 1) % 5 == 0 or i == total - 1:
            _print(f"  PBKDF2 派生: {i + 1}/{total} ({len(key_map)} 验证通过)")
    return key_map


# ============================================================
# Key helpers（同 Linux 版）
# ============================================================

def _strip_key_metadata(keys: dict) -> dict:
    return {k: v for k, v in keys.items() if not k.startswith("_")}


def _key_path_variants(rel_path: str) -> list[str]:
    normalized = rel_path.replace("\\", "/")
    variants: list[str] = []
    for candidate in (rel_path, normalized, normalized.replace("/", "\\"), normalized.replace("/", os.sep)):
        if candidate not in variants:
            variants.append(candidate)
    return variants


def _get_key_info(keys: dict, rel_path: str) -> dict | None:
    if ".." in rel_path.replace("\\", "/").split("/"):
        return None
    for candidate in _key_path_variants(rel_path):
        if candidate in keys and not candidate.startswith("_"):
            return keys[candidate]
    return None


def _save_results(db_files: list, salt_to_dbs: dict, key_map: dict, db_dir: str,
                  out_file: str, merge: bool = False) -> None:
    _print(f"\n{'=' * 60}")
    _print(f"结果: {len(key_map)}/{len(salt_to_dbs)} salts 找到密钥")

    result: dict = {}
    for rel, _path, sz, salt_hex, _page1 in db_files:
        if salt_hex in key_map:
            result[rel] = {"enc_key": key_map[salt_hex], "salt": salt_hex, "size_mb": round(sz / 1024 / 1024, 1)}
            _print(f"  OK: {rel} ({sz / 1024 / 1024:.1f}MB)")
        else:
            _print(f"  MISSING: {rel} (salt={salt_hex})")

    if not result:
        raise RuntimeError("未能提取到任何密钥")

    result["_db_dir"] = db_dir

    # 合并模式：保留已有密钥文件里仍然有效的条目，只补充/覆盖本次抓到的库。
    # 这样补抓 message_0.db 等缺失库时，绝不会丢掉之前已验证的 19 个 key。
    if merge and os.path.exists(out_file):
        try:
            with open(out_file, encoding="utf-8") as f:
                old = json.load(f)
            merged = dict(old)
            merged.update(result)          # 本次抓到的为准
            merged["_db_dir"] = db_dir
            result = merged
            added = [k for k in result if not k.startswith("_") and k not in old]
            _print(f"[+] 合并模式：保留旧密钥，新增 {len(added)} 个库")
        except (OSError, json.JSONDecodeError, ValueError):
            _print("[!] 合并读取旧密钥失败，改为直接写入")
    with open(out_file, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=2, ensure_ascii=False)
    _print(f"\n密钥保存到: {out_file}")


# ============================================================
# Config Detection（自动检测微信数据目录 —— macOS 4.x 沙盒容器路径）
# ============================================================

def auto_detect_db_dir() -> str | None:
    """自动检测微信数据库目录。

    macOS 微信 4.x 数据存储在 App 沙盒容器内：
    ~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/<wxid>/db_storage
    """
    container_root = os.path.expanduser(
        "~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
    )
    if not os.path.isdir(container_root):
        return None

    candidates = []
    for entry in os.listdir(container_root):
        db_storage = os.path.join(container_root, entry, "db_storage")
        if os.path.isdir(db_storage):
            candidates.append(db_storage)

    for candidate in candidates:
        for _ in pathlib.Path(candidate).rglob("*.db"):
            return candidate

    return candidates[0] if candidates else None


# ============================================================
# Database Decryption（与 Linux 版一致，仅底层 AES 实现换成 CommonCrypto）
# ============================================================

def _decrypt_page(enc_key: bytes, page_data: bytes, pgno: int) -> bytes:
    iv = page_data[PAGE_SZ - RESERVE_SZ: PAGE_SZ - RESERVE_SZ + IV_SZ]
    if pgno == 1:
        encrypted = page_data[SALT_SZ: PAGE_SZ - RESERVE_SZ]
        decrypted = aes_cbc_decrypt(enc_key, iv, encrypted)
        return bytes(SQLITE_HDR + decrypted + b"\x00" * RESERVE_SZ)
    else:
        encrypted = page_data[: PAGE_SZ - RESERVE_SZ]
        decrypted = aes_cbc_decrypt(enc_key, iv, encrypted)
        return decrypted + b"\x00" * RESERVE_SZ


def _decrypt_database(db_path: str, out_path: str, enc_key: bytes) -> bool:
    file_size = os.path.getsize(db_path)
    total_pages = file_size // PAGE_SZ
    if file_size % PAGE_SZ != 0:
        _print(f"  [WARN] 文件大小 {file_size} 不是 {PAGE_SZ} 的倍数")
        total_pages += 1

    with open(db_path, "rb") as fin:
        page1 = fin.read(PAGE_SZ)
    if len(page1) < PAGE_SZ:
        _print("  [ERROR] 文件太小")
        return False

    salt = page1[:SALT_SZ]
    mac_salt = bytes(b ^ 0x3A for b in salt)
    mac_key = hashlib.pbkdf2_hmac("sha512", enc_key, mac_salt, 2, dklen=KEY_SZ)
    p1_hmac_data = page1[SALT_SZ: PAGE_SZ - RESERVE_SZ + IV_SZ]
    p1_stored_hmac = page1[PAGE_SZ - HMAC_SZ: PAGE_SZ]
    hm = hmac_mod.new(mac_key, p1_hmac_data, hashlib.sha512)
    hm.update(struct.pack("<I", 1))
    if hm.digest() != p1_stored_hmac:
        _print(f"  [ERROR] Page 1 HMAC 验证失败! salt: {salt.hex()}")
        return False

    _print(f"  HMAC OK, {total_pages} pages")
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    with open(db_path, "rb") as fin, open(out_path, "wb") as fout:
        for pgno in range(1, total_pages + 1):
            page = fin.read(PAGE_SZ)
            if len(page) < PAGE_SZ:
                if len(page) > 0:
                    page = page + b"\x00" * (PAGE_SZ - len(page))
                else:
                    break
            fout.write(_decrypt_page(enc_key, page, pgno))
            if pgno % 10000 == 0:
                _print(f"  进度: {pgno}/{total_pages} ({100 * pgno / total_pages:.1f}%)")

    return True


def decrypt_all(db_dir: str, out_dir: str, keys_file: str) -> dict:
    _print("=" * 60)
    _print("  WeChat 数据库解密器 (macOS)")
    _print("=" * 60)

    if not os.path.exists(keys_file):
        _print(f"[ERROR] 密钥文件不存在: {keys_file}")
        _print("请先运行: sudo python3 wcdb_key_tool_macos.py extract")
        sys.exit(1)

    with open(keys_file, encoding="utf-8") as f:
        keys = json.load(f)
    keys = _strip_key_metadata(keys)
    _print(f"\n加载 {len(keys)} 个数据库密钥")
    _print(f"输出目录: {out_dir}")
    os.makedirs(out_dir, exist_ok=True)

    db_files: list[tuple[str, str, int]] = []
    for root, _dirs, files in os.walk(db_dir):
        for fname in files:
            if fname.endswith(".db") and not fname.endswith("-wal") and not fname.endswith("-shm"):
                path = os.path.join(root, fname)
                rel = os.path.relpath(path, db_dir)
                db_files.append((rel, path, os.path.getsize(path)))

    db_files.sort(key=lambda x: x[2])
    _print(f"找到 {len(db_files)} 个数据库文件\n")

    success = 0
    failed = 0
    total_bytes = 0

    for rel, path, sz in db_files:
        key_info = _get_key_info(keys, rel)
        if not key_info:
            _print(f"SKIP: {rel} (无密钥)")
            failed += 1
            continue

        enc_key = bytes.fromhex(key_info["enc_key"])
        out_path = os.path.join(out_dir, rel)
        _print(f"解密: {rel} ({sz / 1024 / 1024:.1f}MB) ...", end=" ")

        if _decrypt_database(path, out_path, enc_key):
            try:
                import sqlite3
                conn = sqlite3.connect(out_path)
                tables = conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
                conn.close()
                table_names = [t[0] for t in tables]
                _print(f"  OK! 表: {', '.join(table_names[:5])}", end="")
                if len(table_names) > 5:
                    _print(f" ...共{len(table_names)}个", end="")
                _print()
                success += 1
                total_bytes += sz
            except Exception as e:
                _print(f"  [WARN] SQLite 验证失败: {e}")
                failed += 1
        else:
            failed += 1

    _print(f"\n{'=' * 60}")
    _print(f"结果: {success} 成功, {failed} 失败, 共 {len(db_files)} 个")
    _print(f"解密数据量: {total_bytes / 1024 / 1024 / 1024:.1f}GB")
    _print(f"解密文件在: {out_dir}")

    return {"success": success, "failed": failed, "total": len(db_files), "total_bytes": total_bytes}


# ============================================================
# CLI
# ============================================================

def cmd_extract(args: argparse.Namespace) -> None:
    db_dir = args.db_dir or auto_detect_db_dir()
    if not db_dir:
        _print("[ERROR] 未能自动检测微信数据库目录，请使用 --db-dir 手动指定")
        sys.exit(1)
    _print(f"[*] 数据库目录: {db_dir}")

    db_files, salt_to_dbs = collect_db_files(db_dir)
    if not db_files:
        _print(f"[ERROR] 在 {db_dir} 未找到可解密的 .db 文件")
        sys.exit(1)

    out_file = args.output
    merge = getattr(args, "merge", False)
    # 补抓模式必须跳过第 1 级「已缓存密钥全部验证通过就返回」：
    # 那会导致 message_0.db 缺 key 时直接退出，根本不进入 hook 补抓。
    if merge:
        _print("[*] 补抓模式：即使已有密钥有效，也会尝试补齐缺失的库")

    # === 第 1 级：已缓存的 keys ===
    if os.path.exists(out_file):
        try:
            with open(out_file, encoding="utf-8") as f:
                existing = _strip_key_metadata(json.load(f))
            if all(
                _get_key_info(existing, rel) and verify_enc_key(bytes.fromhex(_get_key_info(existing, rel)["enc_key"]), page1)
                for rel, _p, _s, _salt, page1 in db_files
            ):
                if not merge:
                    _print("[+] 已缓存的密钥全部验证通过，无需重新提取")
                    if args.decrypt:
                        decrypt_all(db_dir, "decrypted", out_file)
                    return
                # merge 模式：全部有效说明没有缺失，直接提示即可
                _print("[+] 已缓存密钥已覆盖全部数据库，无需补抓")
                return
        except (json.JSONDecodeError, KeyError, ValueError):
            pass

    # === 第 2 级：已保存的 passphrase + PBKDF2 派生（微信 4.1.10+ 主路径）===
    passphrase_hex = load_passphrase()
    if passphrase_hex:
        _print("[*] 使用已保存的 passphrase 派生密钥（PBKDF2，约需 30-60 秒）...")
        key_map = _derive_keys_from_passphrase(bytes.fromhex(passphrase_hex), db_files, salt_to_dbs)
        if key_map:
            _print(f"[+] passphrase 派生成功: {len(key_map)}/{len(salt_to_dbs)} 密钥")
            _save_results(db_files, salt_to_dbs, key_map, db_dir, out_file, merge=merge)
            if args.decrypt:
                decrypt_all(db_dir, "decrypted", out_file)
            return
        _print("[!] 已保存的 passphrase 无效（微信可能已更新或换了账号），将重新尝试")

    # === 第 3 级：内存扫描 raw key（微信 4.0.x）===
    # 注意：内存扫描失败不是致命错误——微信 4.1.10+ 本就不缓存明文 key，
    # 无论扫不到还是没权限，都应继续尝试第 4 级 LLDB 捕获。
    #
    # launch 模式必须跳过本步：此时微信尚未启动（由第 4 级的 lldb 亲自启动），
    # 内存扫描必然找不到进程。上一版没跳过，抛裸 RuntimeError 且未被捕获，
    # 导致程序在到达 LLDB 捕获之前就崩溃——这正是用户看到的 traceback。
    if getattr(args, "launch_app", None):
        _print("[*] launch 模式：跳过内存扫描，稍后由调试器启动微信并在登录瞬间捕获")
    else:
        try:
            _scan_memory_raw_key(db_dir, out_file)
            if args.decrypt:
                decrypt_all(db_dir, "decrypted", out_file)
            return
        except SignatureInvalidError:
            _print("[*] 无法读取微信内存（签名保护或未重签名），改用 LLDB 断点捕获")
        except KeysNotFoundError:
            _print("[*] 内存里没有明文密钥（微信 4.1.10+），改用 LLDB 断点捕获")

    # === 第 4 级：LLDB 断点捕获 passphrase ===
    # 关键：前置条件检测必须早于任何「就绪 / 请扫码」提示。
    # 否则用户按提示扫码后才发现微信没重签名，白白浪费一次扫码且非常困惑。
    pre_issues = check_lldb_prerequisites()
    if pre_issues:
        _print()
        _print("=" * 60)
        _print("  [停止] 调试器前置条件不满足，未开始等待，无需扫码")
        _print("=" * 60)
        for issue in pre_issues:
            _print(f"  ✗ {issue}")
        _print()
        _print("  修复后请重新双击 app 里的『数据库密钥』那一行再试。")
        sys.exit(1)

    # === 第 4 级：CCCryptorCreate hook 抓逐库 enc_key（微信 4.1.x raw-key 模式）===
    # 微信 4.1.x 每个库有独立 32 字节 enc_key 直接做 AES key，
    # 不存在全局 passphrase；key 只在微信读库时短暂出现在 CommonCrypto 的寄存器。
    # 调试器 attach 到【用户已登录】的微信，hook 加密函数逐个抓取并 HMAC 校验。
    # 绝不能 sudo 启动微信——那会进 root 空容器，抓到的是无关账号的 key。
    _print()
    _print("=" * 60)
    _print("  调试器已就绪 · 请去微信打开几个聊天")
    _print("=" * 60)
    _print()
    _print("  请在你已登录的微信里【随便打开几个聊天、翻几条消息】。")
    _print("  微信每次读数据库都会让密钥流过，工具会自动抓取并校验。")
    _print("  不需要退出登录、不需要重新扫码。")
    _print()
    _print(f"最多等待 {args.timeout} 秒。")

    # 签名检测用的克隆体路径：优先命令行 --launch-app，其次环境变量 WX_APP_PATH。
    # 但不再用它启动微信，只用于确认克隆体已去掉 runtime。
    app_path = getattr(args, "launch_app", None) or os.environ.get("WX_APP_PATH")
    if not app_path:
        _print("[ERROR] 需要克隆微信路径（WX_APP_PATH）来确认签名，请重跑首次设置脚本")
        sys.exit(1)

    try:
        key_map = capture_keys_hook(
            launch_app=app_path,
            db_files=db_files,
            timeout=args.timeout,
        )
    except CaptureError as e:
        _print(f"[ERROR] 捕获失败: {e}")
        sys.exit(1)

    _print(f"[+] 成功抓取并校验 {len(key_map)}/{len(salt_to_dbs)} 个数据库密钥")
    if not key_map:
        _print("[ERROR] 未能校验任何密钥，请检查数据库目录")
        sys.exit(1)

    _save_results(db_files, salt_to_dbs, key_map, db_dir, out_file, merge=merge)
    if args.decrypt:
        decrypt_all(db_dir, "decrypted", out_file)


def cmd_verify(args: argparse.Namespace) -> None:
    """验证已保存的密钥是否仍匹配当前数据库（微信更新后快速判断是否需重提）。"""
    keys_file = args.keys
    if not os.path.exists(keys_file):
        sys.exit(1)
    try:
        with open(keys_file, encoding="utf-8") as f:
            keys = _strip_key_metadata(json.load(f))
    except (json.JSONDecodeError, OSError):
        sys.exit(1)

    db_dir = args.db_dir or keys.get("_db_dir") or auto_detect_db_dir()
    if not db_dir or not os.path.isdir(db_dir):
        sys.exit(1)
    db_files, _salt_to_dbs = collect_db_files(db_dir)
    if not db_files:
        sys.exit(1)

    # 只要有一个库密钥验证通过，就认为密钥集仍有效（部分库可能尚未创建）
    ok = 0
    for rel, path, _sz, _salt, page1 in db_files:
        info = _get_key_info(keys, rel)
        if not info:
            continue
        try:
            if verify_enc_key(bytes.fromhex(info["enc_key"]), page1):
                ok += 1
        except (KeyError, ValueError):
            continue
    if ok == 0:
        sys.exit(1)
    _print(f"[+] 密钥验证通过（{ok} 个库匹配）")


def cmd_decrypt(args: argparse.Namespace) -> None:
    db_dir = args.db_dir
    if not db_dir and os.path.exists(args.keys):
        try:
            with open(args.keys, encoding="utf-8") as f:
                db_dir = json.load(f).get("_db_dir")
        except Exception:
            pass
    db_dir = db_dir or auto_detect_db_dir()
    if not db_dir:
        _print("[ERROR] 未能确定数据库目录，请使用 --db-dir 手动指定")
        sys.exit(1)
    decrypt_all(db_dir, args.output, args.keys)


def main() -> None:
    parser = argparse.ArgumentParser(description="wcdb-key-tool (macOS) — 微信数据库密钥提取工具")
    parser.add_argument("--verbose", "-v", action="store_true")
    sub = parser.add_subparsers(dest="command", metavar="command")
    sub.required = True

    extract_cmd = sub.add_parser("extract", help="提取数据库密钥")
    extract_cmd.add_argument("--db-dir", help="微信 db_storage 目录（默认自动检测）")
    extract_cmd.add_argument("--merge", action="store_true", help="补抓模式：合并到已有密钥文件，保留已验证的库")
    extract_cmd.add_argument("--output", default="all_keys.json")
    extract_cmd.add_argument("--decrypt", action="store_true")
    extract_cmd.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    extract_cmd.add_argument("--mode", choices=["first-login", "relogin"], default="relogin",
                             help="等待密钥派生的场景：重签名后首次扫码用 first-login，已登录时用 relogin")
    extract_cmd.add_argument("--launch-app", metavar="APP_PATH",
                             help="用 lldb 直接启动该微信 app 并在进程诞生前挂断点（最可靠，无需退出重登）")

    decrypt_cmd = sub.add_parser("decrypt", help="解密数据库（需要已有密钥文件）")
    decrypt_cmd.add_argument("--db-dir")
    decrypt_cmd.add_argument("--keys", default="all_keys.json")
    decrypt_cmd.add_argument("--output", default="decrypted")

    verify_cmd = sub.add_parser("verify", help="验证已有密钥是否仍有效（静默退出码）")
    verify_cmd.add_argument("--db-dir")
    verify_cmd.add_argument("--keys", default="all_keys.json")

    args = parser.parse_args()
    if args.verbose:
        logging.getLogger().setLevel(logging.DEBUG)

    if args.command == "extract":
        cmd_extract(args)
    elif args.command == "decrypt":
        cmd_decrypt(args)
    elif args.command == "verify":
        cmd_verify(args)


if __name__ == "__main__":
    main()
