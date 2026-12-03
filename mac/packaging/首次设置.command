#!/bin/zsh
# WeChatNotifier 首次设置：一次运行完成「依赖检查 → 密钥提取 → 配置生成」。
# 关键改进：不再要求用户分两次运行脚本；每一步都说明「为什么」和「接下来做什么」。
set -uo pipefail

clear
echo "============================================================"
echo "  WeChatNotifier · 首次设置（密钥提取）"
echo "============================================================"
echo
echo "本工具只读取本机微信数据库，不会发送消息、不会上传任何数据。"
echo

HERE="${0:A:h}"
APP=""
if   [ -d "$HERE/WeChatNotifier.app" ]; then APP="$HERE/WeChatNotifier.app"
elif [ -d "/Applications/WeChatNotifier.app" ]; then APP="/Applications/WeChatNotifier.app"
elif [ -d "$HOME/Applications/WeChatNotifier.app" ]; then APP="$HOME/Applications/WeChatNotifier.app"
fi

if [ -z "$APP" ]; then
  echo "[错误] 找不到 WeChatNotifier.app。"
  echo "请先把 app 拖进「应用程序」，并把本脚本与 app 放在同一目录后双击。"
  echo
  read -r "?按回车退出... "
  exit 1
fi

RES="$APP/Contents/Resources"
DATA="$HOME/Library/Application Support/WeChatNotifier"
KEYS="$DATA/all_keys.json"
mkdir -p "$DATA"
echo "应用位置：$APP"
echo "数据目录：$DATA"
echo

# ---- 1. 选择 Python ----
PY=""
PYHOME=""
if [ -x "$RES/runtime/bin/python3" ] &&
   PYTHONHOME="$RES/runtime" "$RES/runtime/bin/python3" -c 'pass' 2>/dev/null; then
  PY="$RES/runtime/bin/python3"
  PYHOME="$RES/runtime"
  echo "[1/7] Python：使用 app 内置运行时"
else
  for c in /opt/homebrew/bin/python3 /usr/local/bin/python3 \
           "$HOME/miniconda3/bin/python3" "$HOME/miniconda3/miniconda3/bin/python3" \
           "$HOME/anaconda3/bin/python3" /usr/bin/python3; do
    if [ -x "$c" ]; then PY="$c"; break; fi
  done
  echo "[1/7] Python：使用本机 $PY"
fi

if [ -z "$PY" ]; then
  echo "[错误] 本机没有 python3，请先安装 Xcode Command Line Tools："
  echo "       xcode-select --install"
  echo
  read -r "?按回车退出... "
  exit 1
fi

runpy() {
  if [ -n "$PYHOME" ]; then PYTHONHOME="$PYHOME" "$PY" "$@"; else "$PY" "$@"; fi
}

# ---- 2. 依赖检查 ----
if runpy -c 'import Crypto.Cipher.AES, zstandard' 2>/dev/null; then
  echo "[2/7] 依赖：已就绪"
else
  echo "[2/7] 正在安装依赖 pycryptodome / zstandard ..."
  runpy -m pip install --user pycryptodome zstandard 2>&1 | tail -6
  if ! runpy -c 'import Crypto.Cipher.AES, zstandard' 2>/dev/null; then
    echo "      [错误] 自动安装失败。请手动执行后重试："
    echo "      $PY -m pip install --user pycryptodome zstandard"
    echo
    read -r "?按回车退出... "
    exit 1
  fi
  echo "      依赖安装完成"
fi
echo

# ---- 3. 生成默认配置 ----
if [ ! -f "$DATA/config.json" ] && [ -f "$RES/defaults/config.json" ]; then
  cp "$RES/defaults/config.json" "$DATA/config.json"
  echo "[3/7] 已生成配置：$DATA/config.json"
else
  echo "[3/7] 配置已存在，保持不变"
fi
echo

# ---- 4. 检查已有密钥 ----
# 关键：不仅要看密钥「有效」，还要看是否「齐全」。
# 之前只验证 1 个库匹配就算有效，导致 message_0.db（最新活跃库，新消息都写这里）
# 缺失时仍提示"无需重提"，结果监听永远检测不到新消息。
NEED_REFRESH=0
if [ -s "$KEYS" ]; then
  echo "[4/7] 检测到已有密钥，正在验证完整性与有效性..."
  # 4a. 先验证有效性（至少一个库匹配）
  if runpy "$RES/scripts/wcdb_key_tool_macos.py" verify --keys "$KEYS" >/dev/null 2>&1; then
    # 4b. 再检查 message_*.db 是否都有 key（缺一个就需要补抓）
    MISSING_MSG="$(runpy - "$KEYS" <<'PY'
import json, pathlib, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
names = {pathlib.Path(k).name for k in d if not k.startswith('_')}
db_dir = pathlib.Path(d.get('_db_dir') or '').expanduser()
msg = db_dir / 'message'
if not msg.is_dir():
    print(''); sys.exit(0)
missing = [p.name for p in msg.glob('message_*.db') if p.name not in names]
print(' '.join(missing))
PY
)"
    if [ -z "$MISSING_MSG" ]; then
      echo "[4/7] 密钥齐全且有效，无需重新提取。设置完成！"
      echo
      echo "现在可以打开 WeChatNotifier，点「选择对象」开始使用了。"
      echo
      read -r "?按回车关闭窗口... "
      exit 0
    fi
    echo "[4/7] 密钥有效但缺少消息库：$MISSING_MSG"
    echo "      这些库通常是新消息写入的活跃库，缺失会导致收不到通知。"
    echo "      下面进入【补抓模式】：不重新克隆、不重新登录，只补齐缺失的库。"
    NEED_REFRESH=1
  else
    echo "[4/7] 已有密钥已失效（微信可能更新或换了账号），需要重新提取。"
    NEED_REFRESH=2
  fi
fi
echo

# ---- 补抓模式：密钥有效但缺库，跳过克隆/登录，直接用已登录微信补齐 ----
if [ "$NEED_REFRESH" -eq 1 ]; then
  echo
  echo "============================================================"
  echo "  补抓缺失的消息库密钥（不需要重新克隆、不需要重新登录）"
  echo "============================================================"
  echo "  接下来请保持微信登录。调试器会附加到你已登录的微信，"
  echo "  请在提示出现后【打开几个最近有新消息的聊天、翻几条消息】，"
  echo "  让缺失库（$MISSING_MSG）的密钥流过，工具会自动抓取并合并到现有密钥。"
  echo
  # 找已运行的微信（原版或克隆体都可），确认它带可调试签名
  WXPID="$(pgrep -f '/WeChat.app/Contents/MacOS/WeChat|WeChat Resigned.app/Contents/MacOS/WeChat' | head -1)"
  if [ -z "$WXPID" ]; then
    echo "  [提示] 微信未运行。请先打开并登录微信（能看到聊天列表），再重新双击本脚本。"
    echo
    read -r "?按回车退出... "; exit 0
  fi
  echo "  已找到微信进程 PID=$WXPID。"
  # 定位数据库目录（与第 7 步相同逻辑）
  DB_DIR="$(runpy - "$DATA/config.json" <<'PY'
import json, pathlib, sys
cfg_path = pathlib.Path(sys.argv[1])
try: cfg = json.loads(cfg_path.read_text(encoding='utf-8'))
except Exception: cfg = {}
explicit = str(cfg.get('account_dir') or '').strip()
if explicit:
    p = pathlib.Path(explicit).expanduser() / 'db_storage'
    print(p if p.is_dir() else '')
else:
    root = pathlib.Path.home() / 'Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files'
    best, score = '', -1.0
    if root.is_dir():
        for d in root.iterdir():
            db = d / 'db_storage'
            if not db.is_dir(): continue
            msg = db / 'message'
            files = list(msg.glob('*.db')) if msg.is_dir() else []
            m = max((f.stat().st_mtime for f in files), default=d.stat().st_mtime)
            if m > score: score, best = m, str(db)
    print(best)
PY
)"
  if [ -z "$DB_DIR" ] || [ ! -d "$DB_DIR" ]; then
    echo "  [错误] 找不到微信数据库目录，请确认微信已登录并同步过聊天记录。"
    echo
    read -r "?按回车退出... "; exit 1
  fi
  # 找可调试的克隆体路径（用于签名确认）；若微信本身就是克隆体则直接用
  CLONEAPP="/Applications/WeChat Resigned.app"
  [ -d "$CLONEAPP" ] || CLONEAPP="$WXAPP"
  export WX_APP_PATH="$CLONEAPP"
  echo
  echo "  正在附加到微信补抓密钥…（sudo 会要一次电脑密码，输入后回车）"
  echo "  密码输完后，请打开几个【最近有新消息】的聊天，让密钥流过。"
  echo
  if [ -n "$PYHOME" ]; then
    sudo env PYTHONHOME="$PYHOME" WX_APP_PATH="$CLONEAPP" "$PY" "$RES/scripts/wcdb_key_tool_macos.py" extract \
         --db-dir "$DB_DIR" --output "$KEYS" --timeout 240 --mode relogin --merge
  else
    sudo env WX_APP_PATH="$CLONEAPP" "$PY" "$RES/scripts/wcdb_key_tool_macos.py" extract \
         --db-dir "$DB_DIR" --output "$KEYS" --timeout 240 --mode relogin --merge
  fi
  echo
  sudo chown "$(id -u):$(id -g)" "$KEYS" 2>/dev/null || true
  chmod 600 "$KEYS"
  COUNT="$(runpy -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len([k for k in d if not k.startswith("_")]))' "$KEYS" 2>/dev/null || echo '?')"
  STILL_MISSING="$(runpy - "$KEYS" <<'PY'
import json, pathlib, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
names = {pathlib.Path(k).name for k in d if not k.startswith('_')}
msg = pathlib.Path(d.get('_db_dir') or '') / 'message'
missing = [p.name for p in msg.glob('message_*.db') if p.name not in names] if msg.is_dir() else []
print(' '.join(missing))
PY
)"
  echo "============================================================"
  if [ -z "$STILL_MISSING" ]; then
    echo "  ✅ 补抓完成！消息库密钥已齐全（$COUNT 个库）"
  else
    echo "  ⚠ 补抓后仍缺少：$STILL_MISSING"
    echo "  请再试一次，并在抓取时务必打开这些库里有消息的聊天。"
  fi
  echo "============================================================"
  echo "  完成后回到 WeChatNotifier 面板，点「停止监听」再点「启动监听」，"
  echo "  让监听器重新加载密钥即可生效。"
  echo
  read -r "?按回车关闭窗口... "; exit 0
fi

# ---- 5. 检查微信与签名（完整重提流程）----
if ! pgrep -x WeChat >/dev/null 2>&1; then
  echo "[5/7] 微信未运行，尝试打开..."
  open -a WeChat 2>/dev/null || true
  sleep 3
fi
if ! pgrep -x WeChat >/dev/null 2>&1; then
  echo "[提示] 请打开并登录微信后，重新双击本脚本。"
  echo
  read -r "?按回车退出... "
  exit 0
fi
echo "[5/7] 微信已运行。"

WXAPP="/Applications/WeChat.app"
if [ ! -d "$WXAPP" ]; then WXAPP="$HOME/Applications/WeChat.app"; fi
# 方案 B：macOS 15+/26 上原版微信带 com.apple.macl 保护，连 root 都无法重签
# （实测 Operation not permitted）。改用「克隆一份微信 → 重签克隆体」：
# 克隆体与原版 bundle id 相同 → 共用账号数据与聊天记录；原版完全不动。
CLONEAPP="/Applications/WeChat Resigned.app"

echo
echo "============================================================"
echo "  第 5 步：准备可调试的微信（只需一次）"
echo "============================================================"
echo "  你的 macOS 版本较新，微信原程序受系统保护，无法直接修改。"
echo "  我会克隆一份微信、去掉它的安全保护——"
echo "   · 克隆体与原版共用同一个账号和聊天记录"
echo "   · 原版微信完全不动，随时删掉克隆体即可恢复原样"
echo "   · 克隆会占用几百 MB 磁盘空间，全程几秒到几十秒"
echo
echo "  接下来会发生："
echo "   ① 微信会退出（聊天记录不会丢）"
echo "   ② 克隆微信并去掉保护（这一步不需要密码）"
echo "   ③ 调试器亲自启动克隆体，并在登录前挂好断点"
echo "   ④ 若弹出登录界面，你扫码登录一次即可（自动登录则无需操作）"
echo
read -r "REPLY?现在开始？直接回车=是，输入 n=取消 [Y/n] "
if [[ "$REPLY" == "n" || "$REPLY" == "N" ]]; then
  echo "  已取消。未准备好可调试的微信时无法提取密钥。"
  echo
  read -r "?按回车退出... "; exit 0
fi

echo
echo "  >>> 正在退出微信..."
osascript -e 'tell application "WeChat" to quit' 2>/dev/null || true
sleep 2
pkill -x WeChat 2>/dev/null || true
sleep 1

echo "  >>> 正在克隆微信（APFS 克隆，原版不受影响）..."
rm -rf "$CLONEAPP" 2>/dev/null || true
if ! cp -Rc "$WXAPP" "$CLONEAPP" 2>/dev/null; then
  echo "      APFS 克隆不可用，改用普通复制（稍慢）..."
  if ! cp -R "$WXAPP" "$CLONEAPP" 2>/dev/null; then
    echo "  [错误] 克隆微信失败。请确认 /Applications 可写。"
    echo
    read -r "?按回车退出... "; exit 1
  fi
fi
# 清掉可能存在的隔离属性，避免 Gatekeeper 拦截克隆体
xattr -dr com.apple.quarantine "$CLONEAPP" 2>/dev/null || true

echo "  >>> 正在去掉克隆体的安全保护（不需要密码）..."
# 注意：不用 --deep。微信内置 Chromium 内核有上百个嵌套 framework，
# --deep 递归重签会在子 framework 上失败；只签外层即可去掉主程序 runtime 标志。
SIGN_LOG="$(mktemp)"
codesign --force --sign - "$CLONEAPP" > "$SIGN_LOG" 2>&1
SIGN_RC=$?
if [ "$SIGN_RC" -ne 0 ]; then
  echo "  [错误] 克隆体重签名失败（退出码 $SIGN_RC）。完整输出："
  sed 's/^/    /' "$SIGN_LOG"
  rm -f "$SIGN_LOG"
  echo
  read -r "?按回车退出... "; exit 1
fi
rm -f "$SIGN_LOG"
# codesign 返回 0 不代表 runtime 真的去掉，必须二次验证。
VERIFY_SIGN="$(codesign -dv --verbose=4 "$CLONEAPP" 2>&1 || true)"
if [[ "$VERIFY_SIGN" == *"(runtime)"* ]]; then
  echo "  [错误] 克隆体仍带安全保护标志，无法继续。"
  echo
  read -r "?按回车退出... "; exit 1
fi
# 让 Python 工具检测/attach 的是克隆体而非原版
export WX_APP_PATH="$CLONEAPP"
echo "  >>> ✅ 完成：克隆体已可调试，原版微信未改动。"

# 第 6 步：用【你自己的身份】启动克隆体微信并登录。
# 关键教训：之前用 sudo lldb process launch 启动微信——那是 root 的空容器，
# 读到的是全新空账号，抓到的 key 与真实数据库完全对不上（反复失败的根因）。
# 正确做法：微信由用户自己启动登录（读真实数据库），调试器只 attach 抓 key。
echo
echo "============================================================"
echo "  第 6 步：启动微信并确认已登录"
echo "============================================================"
echo "  接下来会在你自己的账号下打开微信克隆体（能读到你的聊天记录）。"
echo "  如果弹出登录界面，请扫码登录；如果自动登录，等聊天列表出现即可。"
echo
read -r "?登录好、看到聊天列表后，直接按回车... "
# 以当前用户身份启动克隆体（绝对路径，绝不能用 sudo）。
# 先清掉可能残留的旧克隆体进程，避免 attach 到错误的那个。
pkill -f "WeChat Resigned.app" 2>/dev/null || true
sleep 1
open -a "$CLONEAPP" 2>/dev/null || open "$CLONEAPP" 2>/dev/null || true
echo "  >>> 微信已启动（你的账号身份）。等待它加载数据库…"
sleep 3
if ! pgrep -f "WeChat Resigned.app" >/dev/null 2>&1; then
  echo "  [错误] 克隆体微信未能启动。请手动打开 /Applications/WeChat Resigned.app 登录后重跑。"
  echo
  read -r "?按回车退出... "; exit 1
fi
EXTRACT_MODE="relogin"   # 仅作兼容保留；attach + hook 方案不依赖它
echo

# ---- 7. 定位数据库并提取密钥（一次运行完成）----
echo "[7/7] 正在定位微信数据库目录..."
DB_DIR="$(runpy - "$DATA/config.json" <<'PY'
import json, pathlib, sys
cfg_path = pathlib.Path(sys.argv[1])
try:
    cfg = json.loads(cfg_path.read_text(encoding='utf-8'))
except Exception:
    cfg = {}
explicit = str(cfg.get('account_dir') or '').strip()
if explicit:
    p = pathlib.Path(explicit).expanduser() / 'db_storage'
    print(p if p.is_dir() else '')
else:
    root = pathlib.Path.home() / 'Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files'
    best, score = '', -1.0
    if root.is_dir():
        for d in root.iterdir():
            db = d / 'db_storage'
            if not db.is_dir():
                continue
            msg = db / 'message'
            files = list(msg.glob('*.db')) if msg.is_dir() else []
            m = max((f.stat().st_mtime for f in files), default=d.stat().st_mtime)
            if m > score:
                score, best = m, str(db)
    print(best)
PY
)"

if [ -z "$DB_DIR" ] || [ ! -d "$DB_DIR" ]; then
  echo "[错误] 找不到微信数据库目录。请确认微信已登录并同步过聊天记录。"
  echo "       也可手动在 $DATA/config.json 里填写 account_dir。"
  echo
  read -r "?按回车退出... "
  exit 1
fi
echo "      数据库目录：$DB_DIR"
echo

# 调试器 attach 到你已登录的微信，抓每次读库时流过的 AES key。
echo "  正在附加到你的微信并抓取密钥…（sudo 会要一次电脑密码，输入后回车）"
echo "  密码输完后，按屏幕提示去微信里随便打开几个聊天窗口即可。"
echo
# 注意：sudo 默认会清除环境变量，必须用 `sudo env` 显式带上 WX_APP_PATH。
# 不再传 --launch-app：微信由用户自己启动登录，工具只 attach（避免 root 空容器）。
if [ -n "$PYHOME" ]; then
  sudo env PYTHONHOME="$PYHOME" WX_APP_PATH="$CLONEAPP" "$PY" "$RES/scripts/wcdb_key_tool_macos.py" extract \
       --db-dir "$DB_DIR" --output "$KEYS" --timeout 240 --mode "$EXTRACT_MODE"
else
  sudo env WX_APP_PATH="$CLONEAPP" "$PY" "$RES/scripts/wcdb_key_tool_macos.py" extract \
       --db-dir "$DB_DIR" --output "$KEYS" --timeout 240 --mode "$EXTRACT_MODE"
fi

echo
if [ -s "$KEYS" ]; then
  sudo chown "$(id -u):$(id -g)" "$KEYS" 2>/dev/null || true
  chmod 600 "$KEYS"
  COUNT="$(runpy -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len([k for k in d if not k.startswith("_")]))' "$KEYS" 2>/dev/null || echo '?')"
  echo "============================================================"
  echo "  ✅ 设置完成！密钥已就绪（$COUNT 个库）"
  echo "     文件：$KEYS（权限 600，请勿外传）"
  echo "============================================================"
  echo
  echo "下一步："
  echo "  1. 打开 WeChatNotifier（点状态栏猫头，或再双击一次 app）"
  echo "  2. 点「选择对象」，从微信好友/群列表里勾选并保存"
  echo "  3. 状态全绿后会自动开始监听，新消息会弹通知"
else
  echo "============================================================"
  echo "  [错误] 未生成密钥文件。"
  echo "  常见原因（看上面『调试器原始输出』可进一步确认）："
  echo "   · 微信没有完成登录，数据库尚未打开——弹登录界面时要扫一次码"
  echo "   · 捕获到的密钥没能通过校验——把上面原始输出发开发者"
  echo "   · 微信未重签名，调试器无法附加：重跑本脚本会重新克隆签名"
  echo "  重新双击本脚本可再试一次：克隆体已就绪时会直接进到第 7 步。"
  echo "============================================================"
fi
echo
read -r "?按回车关闭窗口... "
