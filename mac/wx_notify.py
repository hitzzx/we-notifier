#!/usr/bin/env python3
"""微信群/好友新消息 macOS 桌面通知（只读本地加密数据库）。

子命令：
  list-groups   列出本机可识别的群聊名称与 username
  list-friends  列出本机可识别的好友昵称/备注与 username
  list-targets  输出全部群/好友的 JSON（供状态栏 App 的勾选界面使用）
  init          解析监听目标并初始化游标（不弹通知）
  once          单次轮询，只打印不弹通知（用于验证）
  run           常驻轮询并弹窗通知

config.json 支持两种写法：
  1. 简单写法：group_name/group_username 监听群，friend_name/friend_username 监听好友；
  2. targets 数组：可同时配置任意多个群和好友，优先级高于简单写法。
"""

from __future__ import annotations

import argparse
import hashlib
import hmac as hmac_mod
import json
import os
import re
import sqlite3
import struct
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

from Crypto.Cipher import AES

APP_DIR = Path(__file__).resolve().parent          # 脚本目录（打包后在 .app 内，只读）
RESOURCE_DIR = APP_DIR.parent                     # 打包后为 Contents/Resources


def _default_config_path() -> Path | None:
    """打包版从 Resources/defaults 取默认配置；开发版回退到项目内示例。"""
    for candidate in (
        RESOURCE_DIR / "defaults" / "config.json",
        APP_DIR / "defaults" / "config.json",
        APP_DIR / "config.json",          # 本机开发目录：首次自动迁移已有配置
        APP_DIR / "config.example.json",
    ):
        if candidate.is_file():
            return candidate
    return None


def _data_dir() -> Path:
    """所有可写数据放在用户目录，绝不写入 .app bundle（签名后不可修改）。"""
    override = os.environ.get("WX_DATA_DIR")
    path = (
        Path(override).expanduser()
        if override
        else Path.home() / "Library/Application Support/WeChatNotifier"
    )
    path.mkdir(parents=True, exist_ok=True)
    return path


DATA_DIR = _data_dir()
CONFIG_PATH = DATA_DIR / "config.json"

MSG_TYPE_NAMES = {
    1: "文本", 3: "图片", 34: "语音", 42: "名片", 43: "视频",
    47: "表情", 48: "位置", 49: "链接/文件/小程序", 50: "通话",
    51: "系统消息", 10000: "系统提示", 10002: "撤回消息",
}

WAL_RE = re.compile(r"^message_\d+\.db$")
SENDER_PREFIX_RE = re.compile(r"^(wxid_[\w-]+|[\w-]+@chatroom)\s*:\s*\n?")
PLACEHOLDER_NAMES = {"请填写群名", "这里填群名", "请填写好友昵称", "请填写好友昵称/备注", "这里填好友昵称", "这里填好友昵称/备注"}

PAGE_SZ = 4096
RESERVE_SZ = 80
HMAC_SZ = 64
SQLITE_HDR = b"SQLite format 3\x00"
WAL_MAGICS = (0x377F0682, 0x377F0683)


QUIET = False


def log(msg: str) -> None:
    if not QUIET:
        print(msg, file=sys.stderr, flush=True)


def clean_config_text(value) -> str:
    text = str(value or "").strip()
    return "" if text in PLACEHOLDER_NAMES else text


def parse_bool(value, default: bool | None = None) -> bool | None:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    text = str(value).strip().lower()
    if text in ("1", "true", "yes", "y", "on"):
        return True
    if text in ("0", "false", "no", "n", "off"):
        return False
    return default


def load_config() -> dict:
    if not CONFIG_PATH.exists():
        default = _default_config_path()
        if not default:
            raise SystemExit(
                f"缺少配置文件：{CONFIG_PATH}\n请从应用包内的 defaults/config.json 复制一份并填写监听目标。"
            )
        CONFIG_PATH.write_text(default.read_text(encoding="utf-8"), encoding="utf-8")
        log(f"已生成默认配置：{CONFIG_PATH}（请填写要监听的群或好友）")
    cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    cfg.setdefault("poll_interval", 2)
    cfg.setdefault("notify_style", "banner")
    cfg.setdefault("notify_sound", True)
    cfg.setdefault("exclude_self", True)
    cfg.setdefault("max_chars", 180)
    return cfg


def parse_targets(cfg: dict) -> list[dict]:
    """读取 targets 数组；未配置时兼容 group_name/friend_name 等旧字段。"""
    raw_targets = cfg.get("targets")
    targets: list[dict] = []
    if isinstance(raw_targets, list):
        for index, item in enumerate(raw_targets, 1):
            if isinstance(item, str):
                item = {"name": item}
            if not isinstance(item, dict):
                raise SystemExit(f"targets 第 {index} 项格式不正确，应为对象或名称字符串。")
            kind = str(item.get("type") or item.get("kind") or "").strip().lower()
            name = clean_config_text(item.get("name"))
            username = str(item.get("username") or "").strip()
            if not name and not username:
                continue
            if kind not in ("group", "friend"):
                raise SystemExit(f"targets 第 {index} 项的 type 必须是 group 或 friend。")
            target: dict = {"kind": kind, "name": name, "username": username}
            exclude_self = parse_bool(item.get("exclude_self"))
            if exclude_self is not None:
                target["exclude_self"] = exclude_self
            targets.append(target)

    if not targets:
        for kind, name_key, username_key in (
            ("group", "group_name", "group_username"),
            ("friend", "friend_name", "friend_username"),
        ):
            name = clean_config_text(cfg.get(name_key))
            username = str(cfg.get(username_key) or "").strip()
            if name or username:
                targets.append({"kind": kind, "name": name, "username": username})

    if not targets:
        raise SystemExit(
            "没有配置监听目标。请在 config.json 填写 group_name（群）或 friend_name（好友），"
            "或使用 targets 数组。"
        )
    seen: set[tuple[str, str]] = set()
    result: list[dict] = []
    for target in targets:
        key = (target["kind"], target["username"] or target["name"])
        if key not in seen:
            seen.add(key)
            result.append(target)
    return result


def find_xwechat_root() -> Path:
    root = Path.home() / "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files"
    if not root.is_dir():
        raise SystemExit(f"找不到微信数据目录：{root}")
    return root


def detect_account(root: Path) -> Path:
    candidates = [d for d in root.iterdir() if d.is_dir() and (d / "db_storage").is_dir()]
    if not candidates:
        raise SystemExit(f"{root} 下没有找到含 db_storage 的微信账号目录")

    def score(d: Path) -> float:
        msg_dir = d / "db_storage/message"
        files = list(msg_dir.glob("*.db-wal")) + list(msg_dir.glob("*.db")) if msg_dir.is_dir() else []
        return max((p.stat().st_mtime for p in files), default=d.stat().st_mtime)

    return max(candidates, key=score)


def load_keys(path: Path) -> dict[str, str]:
    if not path.exists():
        raise SystemExit(
            f"密钥文件不存在：{path}\n"
            "请运行安装包里的「首次设置.command」提取密钥（微信 4.1+ 需先重签名并重新登录）。"
        )
    raw = json.loads(path.read_text(encoding="utf-8"))
    result: dict[str, str] = {}
    for rel, value in raw.items():
        if isinstance(value, dict):
            key = value.get("enc_key") or value.get("key") or value.get("raw_key")
        else:
            key = value
        if isinstance(key, str) and re.fullmatch(r"[0-9a-fA-F]{64}", key):
            result[rel] = key.lower()
            result[Path(rel).name] = key.lower()
    if not result:
        raise SystemExit(f"密钥文件格式不正确：{path}")
    return result


def key_for(keys: dict[str, str], rel: str) -> str | None:
    if rel in keys:
        return keys[rel]
    name = Path(rel).name
    if name in keys:
        return keys[name]
    # 不要做 endswith 模糊匹配：message_3.db 会错误命中 biz_message_3.db 的密钥，
    # 导致 HMAC 校验失败、整库被判为不可用。只允许路径完全一致或文件名完全一致。
    return None


def sql_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def derive_mac_key(enc_key: bytes, salt: bytes) -> bytes:
    mac_salt = bytes(b ^ 0x3A for b in salt)
    return hashlib.pbkdf2_hmac("sha512", enc_key, mac_salt, 2, dklen=32)


def verify_page_hmac(page: bytes, pgno: int, mac_key: bytes) -> bool:
    if len(page) != PAGE_SZ:
        return False
    # page 1 的前 16 字节是明文 salt，不参与 HMAC；其余页从第 0 字节开始
    start = 16 if pgno == 1 else 0
    protected = page[start : PAGE_SZ - HMAC_SZ]
    digest = hmac_mod.new(mac_key, protected + struct.pack("<I", pgno), hashlib.sha512).digest()
    return hmac_mod.compare_digest(digest, page[PAGE_SZ - HMAC_SZ :])


def decrypt_page(page: bytes, pgno: int, enc_key: bytes) -> bytes:
    iv = page[PAGE_SZ - RESERVE_SZ : PAGE_SZ - RESERVE_SZ + 16]
    if pgno == 1:
        encrypted = page[16 : PAGE_SZ - RESERVE_SZ]
        plain = AES.new(enc_key, AES.MODE_CBC, iv).decrypt(encrypted)
        return SQLITE_HDR + plain + b"\x00" * RESERVE_SZ
    encrypted = page[: PAGE_SZ - RESERVE_SZ]
    plain = AES.new(enc_key, AES.MODE_CBC, iv).decrypt(encrypted)
    return plain + b"\x00" * RESERVE_SZ


class EncryptedStore:
    """只读解密微信 SQLCipher 4 数据库，并把 WAL 中已提交的页重放到明文副本。"""

    def __init__(self, keys: dict[str, str], cache_dir: Path):
        self.keys = keys
        self.cache_dir = cache_dir
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        self._schema_cache: dict[str, set[str]] = {}
        self._key_cache: dict[str, tuple[bytes, bytes]] = {}

    def _crypto(self, db_path: Path) -> tuple[bytes, bytes]:
        name = db_path.name
        if name not in self._key_cache:
            key_hex = key_for(self.keys, name)
            if not key_hex:
                raise RuntimeError(f"没有找到 {name} 的密钥")
            enc_key = bytes.fromhex(key_hex)
            with db_path.open("rb") as fh:
                salt = fh.read(16)
            if len(salt) != 16:
                raise RuntimeError(f"{name} 文件太短，无法读取 salt")
            self._key_cache[name] = (enc_key, derive_mac_key(enc_key, salt))
        return self._key_cache[name]

    def _signature(self, db_path: Path) -> str:
        st = db_path.stat()
        wal = Path(str(db_path) + "-wal")
        wst = wal.stat() if wal.exists() else None
        return (
            f"{st.st_mtime_ns}:{st.st_size}:"
            f"{wst.st_mtime_ns if wst else 0}:{wst.st_size if wst else 0}"
        )

    def _plain_path(self, db_path: Path) -> Path:
        digest = hashlib.sha1(str(db_path).encode("utf-8")).hexdigest()[:20]
        return self.cache_dir / f"{db_path.stem}_{digest}.db"

    def _rebuild(self, db_path: Path, plain_path: Path) -> None:
        enc_key, mac_key = self._crypto(db_path)
        with db_path.open("rb") as fh:
            blob = fh.read()
        total = len(blob) // PAGE_SZ
        if total == 0:
            raise RuntimeError(f"{db_path.name} 没有完整的数据页")

        pages: dict[int, bytes] = {}
        for index in range(total):
            pgno = index + 1
            page = blob[index * PAGE_SZ : (pgno) * PAGE_SZ]
            if not verify_page_hmac(page, pgno, mac_key):
                raise RuntimeError(f"{db_path.name} 第 {pgno} 页 HMAC 校验失败")
            pages[pgno] = decrypt_page(page, pgno, enc_key)

        dbsize = total
        wal_path = Path(str(db_path) + "-wal")
        if wal_path.exists():
            wal = wal_path.read_bytes()
            if len(wal) > 32:
                magic, version, page_size, _ckpt, salt1, salt2 = struct.unpack(">6I", wal[:24])
                if magic in WAL_MAGICS and version == 3007000 and page_size == PAGE_SZ:
                    offset = 32
                    frames: list[tuple[int, int, bytes]] = []
                    commit_index: int | None = None
                    while offset + 24 + PAGE_SZ <= len(wal):
                        pgno, frame_dbsize, f_salt1, f_salt2 = struct.unpack(">4I", wal[offset : offset + 16])
                        if f_salt1 != salt1 or f_salt2 != salt2:
                            break
                        page = wal[offset + 24 : offset + 24 + PAGE_SZ]
                        if pgno == 0 or not verify_page_hmac(page, pgno, mac_key):
                            break
                        frames.append((pgno, frame_dbsize, page))
                        if frame_dbsize:
                            commit_index = len(frames) - 1
                        offset += 24 + PAGE_SZ
                    if commit_index is not None:
                        for pgno, frame_dbsize, page in frames[: commit_index + 1]:
                            pages[pgno] = decrypt_page(page, pgno, enc_key)
                            dbsize = max(dbsize, pgno, frame_dbsize)

        out = bytearray()
        for pgno in range(1, dbsize + 1):
            out.extend(pages.get(pgno, b"\x00" * PAGE_SZ))
        tmp = plain_path.with_suffix(".db.tmp")
        tmp.write_bytes(out)
        os.replace(tmp, plain_path)
        sig_path = plain_path.with_suffix(".sig")
        sig_path.write_text(self._signature(db_path), encoding="ascii")

    def plain_path(self, db_path: Path) -> Path:
        plain = self._plain_path(db_path)
        sig_path = plain.with_suffix(".sig")
        if (
            not plain.exists()
            or not sig_path.exists()
            or sig_path.read_text(encoding="ascii") != self._signature(db_path)
        ):
            self._rebuild(db_path, plain)
        return plain

    def query(self, db_path: Path, sql: str, timeout: int = 30) -> list[dict]:
        plain = self.plain_path(db_path)
        conn = sqlite3.connect(f"file:{plain}?mode=ro", uri=True, timeout=timeout)
        conn.row_factory = sqlite3.Row
        try:
            return [dict(row) for row in conn.execute(sql).fetchall()]
        finally:
            conn.close()

    def columns(self, db_path: Path, table: str) -> set[str]:
        cache_key = f"{db_path.name}:{table}"
        if cache_key not in self._schema_cache:
            rows = self.query(db_path, f"PRAGMA table_info({table});")
            self._schema_cache[cache_key] = {r["name"] for r in rows}
        return self._schema_cache[cache_key]

    def has_table(self, db_path: Path, table: str) -> bool:
        # 没有密钥的库（如首次抓 key 时未读到的 message_0.db）直接跳过，
        # 不能让 RuntimeError 冒泡中断整个监听循环。
        if key_for(self.keys, db_path.name) is None:
            return False
        try:
            rows = self.query(
                db_path,
                "SELECT count(*) AS n FROM sqlite_master "
                f"WHERE type='table' AND name={sql_quote(table)};",
            )
        except Exception as exc:
            log(f"[警告] 跳过无法解密的库 {db_path.name}: {exc}")
            return False
        return bool(rows and int(rows[0].get("n", 0)) > 0)


def message_dbs(account_dir: Path) -> list[Path]:
    msg_dir = account_dir / "db_storage/message"
    if not msg_dir.is_dir():
        raise SystemExit(f"找不到消息库目录：{msg_dir}")
    return sorted(p for p in msg_dir.glob("message_*.db") if WAL_RE.match(p.name))


def display_name(remark: str, nick: str, alias: str = "") -> str:
    return remark or nick or alias or ""


def load_contact_map(sc: EncryptedStore, contact_db: Path) -> dict[str, str]:
    if not contact_db.exists():
        return {}
    rows = sc.query(
        contact_db,
        "SELECT username, nick_name, remark, alias FROM contact;",
        timeout=60,
    )
    result = {}
    for row in rows:
        name = display_name(row.get("remark") or "", row.get("nick_name") or "", row.get("alias") or "")
        if row.get("username") and name:
            result[row["username"]] = name
    return result


def list_contacts(sc: EncryptedStore, contact_db: Path, kind: str) -> None:
    if kind == "group":
        where = "username LIKE '%@chatroom'"
        label = "群名"
        empty_hint = "没有在 contact.db 中找到群聊。请确认微信已登录并同步过通讯录。"
    else:
        where = "username NOT LIKE '%@chatroom' AND (nick_name <> '' OR remark <> '' OR alias <> '')"
        label = "好友"
        empty_hint = "没有在 contact.db 中找到好友。请确认微信已登录并同步过通讯录。"
    rows = sc.query(
        contact_db,
        f"SELECT username, nick_name, remark, alias FROM contact WHERE {where} "
        "ORDER BY remark, nick_name LIMIT 1000;",
        timeout=60,
    )
    if not rows:
        log(empty_hint)
        return
    print(f"{label:<28} username")
    print("-" * 90)
    for row in rows:
        name = display_name(row.get("remark") or "", row.get("nick_name") or "", row.get("alias") or "")
        if name:
            print(f"{name:<28} {row.get('username', '')}")


def list_targets_json(sc: EncryptedStore, contact_db: Path) -> None:
    """供状态栏 App 的勾选界面使用：输出真正的好友与群聊。

    contact 表还缓存了大量 local_type=3 的非好友记录（群成员、临时会话、
    早已删除但本地未清理的联系人），这些在微信通讯录里根本看不到，
    全部列出来会干扰选择，所以只保留好友(local_type=1)、群聊(local_type=2)
    以及文件传输助手这类特殊会话。
    """
    rows = sc.query(
        contact_db,
        "SELECT username, nick_name, remark, alias FROM contact "
        "WHERE local_type IN (1, 2) OR username LIKE '%@chatroom' "
        "OR username IN ('filehelper', 'notifymessage');",
        timeout=180,
    )
    items: list[dict] = []
    seen: set[str] = set()
    for row in rows:
        username = str(row.get("username") or "").strip()
        if not username or username in seen:
            continue
        name = display_name(row.get("remark") or "", row.get("nick_name") or "", row.get("alias") or "")
        if not name:
            continue
        seen.add(username)
        items.append({
            "type": "group" if username.endswith("@chatroom") else "friend",
            "name": name,
            "username": username,
        })
    print(json.dumps({"ok": True, "items": items}, ensure_ascii=False))


def resolve_target(sc: EncryptedStore, target: dict, contact_db: Path) -> dict:
    kind = target["kind"]
    list_cmd = "list-groups" if kind == "group" else "list-friends"
    if kind == "friend":
        label = "好友"
        username_field = "friend_username"
        scope = "username NOT LIKE '%@chatroom'"
    else:
        label = "群"
        username_field = "group_username"
        scope = "username LIKE '%@chatroom'"

    want_user = str(target.get("username") or "").strip()
    if want_user:
        rows = sc.query(
            contact_db,
            "SELECT username, nick_name, remark, alias FROM contact "
            f"WHERE username = {sql_quote(want_user)} LIMIT 1;",
        )
        name = display_name(
            rows[0].get("remark") or "", rows[0].get("nick_name") or "", rows[0].get("alias") or ""
        ) if rows else ""
        resolved = dict(target)
        resolved.update({"kind": kind, "username": want_user, "name": name or target.get("name") or want_user})
        return resolved

    want_name = str(target.get("name") or "").strip()
    escaped = sql_quote(want_name)
    like = sql_quote(f"%{want_name}%")
    rows = sc.query(
        contact_db,
        "SELECT username, nick_name, remark, alias FROM contact "
        f"WHERE {scope} AND (nick_name = {escaped} OR remark = {escaped} OR alias = {escaped}) LIMIT 20;",
    )
    if not rows:
        rows = sc.query(
            contact_db,
            "SELECT username, nick_name, remark, alias FROM contact "
            f"WHERE {scope} AND (nick_name LIKE {like} OR remark LIKE {like} OR alias LIKE {like}) LIMIT 20;",
        )
    if not rows:
        raise SystemExit(
            f"没有找到名为「{want_name}」的{label}。可运行 ./wx_notify.py {list_cmd} 查看可用名称。"
        )
    if len(rows) > 1:
        lines = [
            f"  {i}. {display_name(r.get('remark') or '', r.get('nick_name') or '', r.get('alias') or '')} "
            f"({r.get('username')})"
            for i, r in enumerate(rows, 1)
        ]
        raise SystemExit(
            f"匹配到多个{label}，请在 config.json 里用 {username_field} 精确指定，"
            f"或在 targets 中填写 username：\n" + "\n".join(lines)
        )
    row = rows[0]
    name = display_name(row.get("remark") or "", row.get("nick_name") or "", row.get("alias") or "")
    resolved = dict(target)
    resolved.update({"kind": kind, "username": row["username"], "name": name or want_name})
    return resolved


def resolve_targets(sc: EncryptedStore, cfg: dict, contact_db: Path) -> list[dict]:
    return [resolve_target(sc, target, contact_db) for target in parse_targets(cfg)]


def target_signature(targets: list[dict]) -> str:
    raw = "|".join(f"{t['kind']}:{t['username']}" for t in sorted(targets, key=lambda x: (x["kind"], x["username"])))
    return hashlib.sha1(raw.encode("utf-8")).hexdigest()


def detect_my_wxid(cfg: dict, account_dir: Path, sc: EncryptedStore, contact_db: Path) -> str:
    explicit = (cfg.get("my_wxid") or "").strip()
    if explicit:
        return explicit
    if contact_db.exists():
        try:
            rows = sc.query(
                contact_db,
                "SELECT username FROM contact WHERE local_type = 0 AND username LIKE 'wxid_%' LIMIT 1;",
            )
            if rows and rows[0].get("username"):
                return rows[0]["username"]
        except Exception:
            pass
    m = re.match(r"^(wxid_[A-Za-z0-9_-]+)_[0-9a-fA-F]{4}$", account_dir.name)
    return m.group(1) if m else ""


def decode_content(value, compressed: bool) -> str:
    if not value:
        return ""
    if isinstance(value, list):
        value = "".join(str(x) for x in value)
    text = str(value)
    try:
        raw = bytes.fromhex(text)
    except ValueError:
        return text
    if compressed and raw:
        try:
            import zstandard  # type: ignore

            raw = zstandard.ZstdDecompressor().decompress(raw)
        except Exception:
            return "[压缩内容]"
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("utf-8", errors="replace")


def format_message(
    row: dict,
    columns: set[str],
    contacts: dict[str, str],
    name2id: dict[str, str],
    my_wxid: str,
    exclude_self: bool = True,
    fallback_sender: str = "",
) -> tuple[str, str, str] | None:
    local_type = int(row.get("local_type") or 0)
    base_type = local_type & 0xFFFF
    sender_id = str(row.get("real_sender_id") or "")

    compressed = False
    if "WCDB_CT_message_content" in columns:
        try:
            compressed = int(row.get("WCDB_CT_message_content") or 0) == 4
        except (TypeError, ValueError):
            compressed = False

    content = decode_content(row.get("content_hex"), compressed)
    m = SENDER_PREFIX_RE.match(content)
    if m:
        prefix_wxid = m.group(1)
        if prefix_wxid.startswith("wxid_"):
            sender_id = prefix_wxid
        content = content[m.end():]
    elif sender_id.isdigit():
        sender_id = name2id.get(sender_id, sender_id)

    ts = row.get("create_time")
    try:
        time_str = datetime.fromtimestamp(int(ts)).strftime("%H:%M:%S") if ts else ""
    except (ValueError, OSError, TypeError):
        time_str = ""

    type_name = MSG_TYPE_NAMES.get(base_type, "消息")
    if base_type in (1, 3, 34, 43, 47, 49) and content:
        body = content.strip()
    elif base_type == 10002:
        body = "撤回了一条消息"
    else:
        body = f"[{type_name}]" + ((" " + content.strip()) if content.strip() else "")

    if exclude_self and my_wxid and sender_id == my_wxid:
        return None
    sender = contacts.get(sender_id) or fallback_sender or sender_id or "群成员"
    return sender, time_str, body.strip()


def apple_quote(text: str) -> str:
    clean = str(text).replace("\\", "\\\\").replace('"', '\\"')
    clean = clean.replace("\r", " ").replace("\n", " ")
    return '"' + clean + '"'


def notify(cfg: dict, group_name: str, sender: str, time_str: str, body: str) -> None:
    title = group_name
    subtitle = f"{sender}" + (f" · {time_str}" if time_str else "")
    body = body[: int(cfg["max_chars"])]
    if cfg.get("notify_style") == "dialog":
        script = (
            'tell application "System Events" to display dialog '
            f'{apple_quote(body)} with title {apple_quote(title)} '
            f'buttons {{"好"}} default button 1'
        )
    else:
        sound = ' sound name "Ping"' if cfg.get("notify_sound") else ""
        script = (
            f"display notification {apple_quote(body)} with title {apple_quote(title)} "
            f"subtitle {apple_quote(subtitle)}{sound}"
        )
    try:
        subprocess.run(["osascript", "-e", script], capture_output=True, timeout=10)
    except Exception as exc:
        log(f"通知失败：{exc}")
    # 写入信号文件，供 macOS 状态栏应用触发桌面宠物动画
    try:
        signal_dir = DATA_DIR
        signal = {
            "title": title,
            "subtitle": subtitle,
            "body": body,
            "ts": time.time(),
        }
        with (signal_dir / "notify_signal.jsonl").open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(signal, ensure_ascii=False) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
    except Exception as exc:
        log(f"写入通知信号失败：{exc}")


def target_cursor_key(target: dict[str, str]) -> str:
    return f"{target['kind']}:{target['username']}"


def load_state(path: Path, signature: str, legacy_group_username: str = "") -> dict:
    if path.exists():
        state = json.loads(path.read_text(encoding="utf-8"))
        if state.get("targets_signature") == signature:
            return state
        if (
            legacy_group_username
            and not state.get("targets_signature")
            and state.get("group_username") == legacy_group_username
        ):
            return {
                "targets_signature": signature,
                "cursors": {"group:" + legacy_group_username: state.get("cursors", {})},
            }
    return {"targets_signature": signature, "cursors": {}}


def save_state(path: Path, state: dict) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def poll_target(
    sc: EncryptedStore,
    cfg: dict,
    account_dir: Path,
    target: dict,
    state: dict,
    contacts: dict[str, str],
    my_wxid: str,
    do_notify: bool,
) -> int:
    username = str(target["username"])
    exclude_self = parse_bool(target.get("exclude_self"), bool(cfg.get("exclude_self", True)))
    table = "Msg_" + hashlib.md5(username.encode("utf-8")).hexdigest()
    cursors = state.setdefault("cursors", {}).setdefault(target_cursor_key(target), {})
    label = "群" if target["kind"] == "group" else "好友"
    found = 0

    for db_path in message_dbs(account_dir):
        if not sc.has_table(db_path, table):
            continue
        cols = sc.columns(db_path, table)
        name2id: dict[str, str] = {}
        if sc.has_table(db_path, "Name2Id"):
            try:
                for item in sc.query(db_path, "SELECT rowid, user_name FROM Name2Id;"):
                    name2id[str(item["rowid"])] = str(item.get("user_name") or "")
            except Exception:
                pass
        last = int(cursors.get(db_path.name, {}).get(table, 0))
        select_cols = [
            "local_id", "server_id", "local_type", "create_time", "real_sender_id",
            "hex(message_content) AS content_hex",
        ]
        if "WCDB_CT_message_content" in cols:
            select_cols.append("WCDB_CT_message_content")
        sql = (
            "SELECT " + ", ".join(select_cols) +
            f" FROM {table} WHERE local_id > {last} ORDER BY local_id ASC LIMIT 500;"
        )
        try:
            rows = sc.query(db_path, sql)
        except Exception as exc:
            log(f"[警告] {db_path.name}: {exc}")
            continue
        if not rows:
            continue

        for row in rows:
            local_id = int(row.get("local_id") or 0)
            if local_id > last:
                last = local_id
            formatted = format_message(
                row,
                cols,
                contacts,
                name2id,
                my_wxid,
                exclude_self=bool(exclude_self),
                fallback_sender=target["name"] if target["kind"] == "friend" else "",
            )
            if not formatted:
                continue
            sender, time_str, body = formatted
            found += 1
            if do_notify:
                notify(cfg, target["name"], sender, time_str, body)
            else:
                print(f"[{label}:{target['name']}] [{time_str}] {sender}: {body}")
        cursors.setdefault(db_path.name, {})[table] = last

    return found


def poll_once(
    sc: EncryptedStore,
    cfg: dict,
    account_dir: Path,
    targets: list[dict],
    state: dict,
    contacts: dict[str, str],
    my_wxid: str,
    do_notify: bool,
) -> int:
    return sum(
        poll_target(sc, cfg, account_dir, target, state, contacts, my_wxid, do_notify)
        for target in targets
    )


def initialize_cursors(
    sc: EncryptedStore, account_dir: Path, targets: list[dict], state: dict
) -> None:
    all_cursors = state.setdefault("cursors", {})
    for target in targets:
        table = "Msg_" + hashlib.md5(target["username"].encode("utf-8")).hexdigest()
        cursors = all_cursors.setdefault(target_cursor_key(target), {})
        initialized = False
        for db_path in message_dbs(account_dir):
            if not sc.has_table(db_path, table):
                continue
            rows = sc.query(db_path, f"SELECT max(local_id) AS m FROM {table};")
            max_id = int(rows[0].get("m") or 0) if rows else 0
            cursors.setdefault(db_path.name, {})[table] = max_id
            initialized = True
        label = "群" if target["kind"] == "group" else "好友"
        if not initialized:
            log(f"[提示] 没有找到{target['name']}（{label}）的消息表，可能尚未在本机聊天。")


def main() -> None:
    parser = argparse.ArgumentParser(description="微信群/好友新消息 macOS 通知")
    parser.add_argument(
        "command", choices=["list-groups", "list-friends", "list-targets", "init", "once", "run"]
    )
    args = parser.parse_args()

    global QUIET
    QUIET = args.command == "list-targets"

    if args.command == "list-targets":
        try:
            cfg = load_config()
            root = find_xwechat_root()
            account_dir = Path(cfg["account_dir"]).expanduser() if cfg.get("account_dir") else detect_account(root)
            if not account_dir.is_dir():
                raise RuntimeError(f"账号目录不存在：{account_dir}")
            keys_path = Path(cfg["keys_file"]).expanduser()
            if not keys_path.is_absolute():
                keys_path = DATA_DIR / keys_path
            sc = EncryptedStore(load_keys(keys_path), DATA_DIR / "decrypted_cache")
            list_targets_json(sc, account_dir / "db_storage/contact/contact.db")
        except Exception as exc:
            print(json.dumps({"ok": False, "error": f"{type(exc).__name__}: {exc}"},
                             ensure_ascii=False))
        return

    cfg = load_config()
    root = find_xwechat_root()
    account_dir = Path(cfg["account_dir"]).expanduser() if cfg.get("account_dir") else detect_account(root)
    if not account_dir.is_dir():
        raise SystemExit(f"账号目录不存在：{account_dir}")
    log(f"账号目录：{account_dir}")

    keys_path = Path(cfg["keys_file"]).expanduser()
    if not keys_path.is_absolute():
        keys_path = DATA_DIR / keys_path
    sc = EncryptedStore(load_keys(keys_path), DATA_DIR / "decrypted_cache")

    contact_db = account_dir / "db_storage/contact/contact.db"

    if args.command in ("list-groups", "list-friends"):
        list_contacts(sc, contact_db, "group" if args.command == "list-groups" else "friend")
        return

    targets = resolve_targets(sc, cfg, contact_db)
    for target in targets:
        label = "群" if target["kind"] == "group" else "好友"
        log(f"监听{label}：{target['name']} ({target['username']})")

    state_path = Path(cfg["state_file"]).expanduser()
    if not state_path.is_absolute():
        state_path = DATA_DIR / state_path
    legacy_group = (
        targets[0]["username"] if len(targets) == 1 and targets[0]["kind"] == "group" else ""
    )
    state = load_state(state_path, target_signature(targets), legacy_group)

    if args.command == "init":
        initialize_cursors(sc, account_dir, targets, state)
        state["targets_signature"] = target_signature(targets)
        save_state(state_path, state)
        log(f"状态已保存：{state_path}，不会回放历史消息。")
        return

    if args.command == "run":
        # 状态栏 App 自动拉起时不会先手动 init：这里把游标对齐到当前历史末尾，
        # 避免把旧消息当成新消息弹出来。
        # 关键：不能只在 cursors 完全为空时初始化。补抓密钥后 message_0.db 等活跃库
        # 才第一次可读，但旧 cursors 已非空（只有 message_1/2.db），旧逻辑会跳过初始化，
        # 导致新库永远进不了游标、新消息永远检测不到。这里改为：逐库检查，缺哪个补哪个。
        need_init = not state.get("cursors")
        if not need_init:
            for _t in targets:
                _table = "Msg_" + hashlib.md5(_t["username"].encode("utf-8")).hexdigest()
                _cur = state["cursors"].get(target_cursor_key(_t), {})
                for _db in message_dbs(account_dir):
                    if not sc.has_table(_db, _table):
                        continue
                    if _db.name not in _cur:
                        need_init = True
                        break
                if need_init:
                    break
        if need_init:
            log("游标需要补齐（新库/新目标），对齐到当前历史位置（不回放历史消息）。")
            initialize_cursors(sc, account_dir, targets, state)
            state["targets_signature"] = target_signature(targets)
            save_state(state_path, state)

    contacts = load_contact_map(sc, contact_db)
    my_wxid = detect_my_wxid(cfg, account_dir, sc, contact_db)
    log(f"联系人 {len(contacts)} 条；本人 {my_wxid or '未识别'}")

    if args.command == "once":
        count = poll_once(sc, cfg, account_dir, targets, state, contacts, my_wxid, do_notify=False)
        state["targets_signature"] = target_signature(targets)
        save_state(state_path, state)
        log(f"本次新增 {count} 条（只打印，未弹通知）")
        return

    interval = max(1, int(cfg["poll_interval"]))
    log(f"开始监听，每 {interval} 秒轮询一次。Ctrl+C 停止。")
    try:
        while True:
            try:
                count = poll_once(sc, cfg, account_dir, targets, state, contacts, my_wxid, do_notify=True)
                if count:
                    state["targets_signature"] = target_signature(targets)
                    save_state(state_path, state)
            except Exception as exc:
                log(f"[错误] 轮询失败：{exc}")
            time.sleep(interval)
    except KeyboardInterrupt:
        state["targets_signature"] = target_signature(targets)
        save_state(state_path, state)
        log("已停止。")


if __name__ == "__main__":
    main()
