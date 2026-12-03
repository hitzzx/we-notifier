"""
lldb Python breakpoint script: hook Apple CommonCrypto to capture
WeChat 4.x SQLCipher AES keys at database-read time.

机制（见 3351666087/wechat-key-macos 的 method.md §4a，已验证）:
  - 微信 4.x 用 SQLCipher raw-key 模式：每个库一个独立 32 字节 AES key，
    每次读数据库页都会把它传给 CommonCrypto 的加密函数。
  - 所以只要 hook 加密函数，让微信正常读库（打开聊天等），key 就会不断
    流过寄存器；用 page-1 HMAC 校验即可筛出真正的数据库 key。
  - 必须让微信以【当前用户身份】运行并登录，它才会读用户的真实数据库。
    若用 sudo 启动微信，会进入 root 的空容器，抓到的是无关账号的 key。

Hook points (libcommonCrypto.dylib，系统符号不会被 strip，arm64):
  CCCryptorCreate(op,alg,options,key,keyLen,iv,ref)      x1=alg x3=key x4=keyLen
  CCCrypt(op,alg,options,key,keyLen,iv,...)              x1=alg x3=key x4=keyLen
  CCCryptorCreateWithMode(op,mode,alg,pad,iv,key,klen,..) x2=alg x5=key x6=keyLen
  过滤 alg==kCCAlgorithmAES(0) 且 keyLen==32。

兼容 lldb 内嵌 Python 3.9：不用 PEP 604 / 泛型注解。
"""
import lldb

OUT = "/tmp/wxkey_captured.txt"
_seen = set()


def _read_mem(proc, ptr, length):
    if not ptr or length <= 0 or length > 256:
        return None
    err = lldb.SBError()
    data = proc.ReadMemory(ptr, length, err)
    return data.hex() if err.Success() else None


def _log(tag, fields):
    line = "[" + tag + "] " + " ".join("%s=%s" % (k, v) for k, v in fields)
    if line in _seen:
        return
    _seen.add(line)
    try:
        with open(OUT, "a") as f:
            f.write(line + "\n")
    except OSError:
        pass
    print(line, flush=True)


def cryptor_bp(frame, bp_loc, internal_dict):
    """CCCryptorCreate — x3=key, x4=keyLen, x1=alg。"""
    try:
        proc = frame.GetThread().GetProcess()
        alg = frame.FindRegister("x1").GetValueAsUnsigned()
        key_len = frame.FindRegister("x4").GetValueAsUnsigned()
        if alg != 0 or key_len != 32:  # AES + 32 字节
            return False
        key_ptr = frame.FindRegister("x3").GetValueAsUnsigned()
        key_hex = _read_mem(proc, key_ptr, 32)
        if key_hex:
            _log("AESKEY", [("len", 32), ("key", key_hex)])
    except Exception:
        pass
    return False  # 不 stop 进程


def crypt_bp(frame, bp_loc, internal_dict):
    """CCCrypt — x3=key, x4=keyLen, x1=alg。"""
    try:
        proc = frame.GetThread().GetProcess()
        alg = frame.FindRegister("x1").GetValueAsUnsigned()
        key_len = frame.FindRegister("x4").GetValueAsUnsigned()
        if alg != 0 or key_len != 32:
            return False
        key_ptr = frame.FindRegister("x3").GetValueAsUnsigned()
        key_hex = _read_mem(proc, key_ptr, 32)
        if key_hex:
            _log("AESKEY", [("len", 32), ("key", key_hex)])
    except Exception:
        pass
    return False


def cryptormode_bp(frame, bp_loc, internal_dict):
    """CCCryptorCreateWithMode — x2=alg, x5=key, x6=keyLen。"""
    try:
        proc = frame.GetThread().GetProcess()
        alg = frame.FindRegister("x2").GetValueAsUnsigned()
        key_len = frame.FindRegister("x6").GetValueAsUnsigned()
        if alg != 0 or key_len != 32:
            return False
        key_ptr = frame.FindRegister("x5").GetValueAsUnsigned()
        key_hex = _read_mem(proc, key_ptr, 32)
        if key_hex:
            _log("AESKEY", [("len", 32), ("key", key_hex)])
    except Exception:
        pass
    return False


def __lldb_init_module(debugger, internal_dict):
    pass
