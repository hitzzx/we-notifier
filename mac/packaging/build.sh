#!/bin/zsh
# 构建可分发的 WeChatNotifier.app + DMG。
# 只在本机运行；产物在 dist/。
set -euo pipefail

ROOT="${0:A:h:h:h}"          # 仓库根
MAC="$ROOT/mac"
SHARED="$ROOT/shared"
PACK="$MAC/packaging"
DIST="$ROOT/dist"
APP="$DIST/WeChatNotifier.app"
RES="$APP/Contents/Resources"
# Python 3.12 来源：优先仓库内约定的 conda 路径，否则用 python.org Framework。
# 两种布局都向同一个可移植运行时收敛：主可执行 + libpython + @rpath。
CONDA="/Users/xianxiaoge/miniconda3/miniconda3"
PYVER="3.12"
PYBIN=""
PYDIR=""
PYROOT=""     # Python 安装根（framework 根 或 conda 根），用于拼 dylib 路径
if [ -x "$CONDA/bin/python3.12" ]; then
  PYBIN="$CONDA/bin/python3.12"
  PYDIR="$CONDA/lib/python3.12"
  PYROOT="$CONDA"
  PY_LAYOUT="conda"
else
  # python.org Framework：真正的解释器在 Python.app，bin/python3.12 只是 launcher
  CANDIDATES=(
    "/Library/Frameworks/Python.framework/Versions/3.12"
    "/usr/local/opt/python@3.12/Frameworks/Python.framework/Versions/3.12"
    "/opt/homebrew/opt/python@3.12/Frameworks/Python.framework/Versions/3.12"
  )
  for c in "${CANDIDATES[@]}"; do
    if [ -x "$c/Resources/Python.app/Contents/MacOS/Python" ]; then
      PYBIN="$c/Resources/Python.app/Contents/MacOS/Python"
      PYDIR="$c/lib/python3.12"
      PYROOT="$c"
      PY_LAYOUT="framework"
      break
    fi
  done
fi
if [ -z "$PYBIN" ] || [ -z "$PYDIR" ]; then
  echo "[错误] 找不到 Python 3.12（需含 pycryptodome / zstandard）。请先安装 Python 3.12 并 pip install pycryptodome zstandard。" >&2
  exit 1
fi
SP="$PYDIR/site-packages"

echo "==> 清理旧产物"
rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$RES"

echo "==> 生成 Info.plist"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>WeChatNotifier</string>
    <key>CFBundleIdentifier</key>
    <string>com.wechatnotifier.statusbar</string>
    <key>CFBundleName</key>
    <string>微信消息通知</string>
    <key>CFBundleDisplayName</key>
    <string>微信消息通知</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.17</string>
    <key>CFBundleVersion</key>
    <string>19</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.wechatnotifier.statusbar</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>wechatnotifier</string>
            </array>
        </dict>
    </array>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "==> 编译 Swift 状态栏应用"
swiftc -O "$MAC/StatusBarApp/main.swift" -o "$APP/Contents/MacOS/WeChatNotifier"

echo "==> 复制脚本、默认配置与绿幕抠像透明帧序列"
mkdir -p "$RES/scripts" "$RES/defaults" "$RES/setup" "$RES/media"
if [[ ! -s "$SHARED/assets/cat_alpha/f000.png" ]] || \
   [[ $(ls "$SHARED/assets/cat_alpha"/f*.png 2>/dev/null | wc -l) -lt 200 ]]; then
  echo "缺少 shared/assets/cat_alpha（透明帧序列），请先运行 shared/tools/make_green_alpha.py" >&2
  exit 1
fi
# 唯一动画资源是 1280x720 透明 PNG 帧；绿幕原片 cat.mp4 与旧帧都不随包分发
rm -rf "$RES/media/cat_frames" "$RES/media/cat.mp4" "$RES/media/cat_alpha"
cp -R "$SHARED/assets/cat_alpha" "$RES/media/cat_alpha"
# 状态栏白猫图标（放 Resources 根，Bundle.main.url(forResource:) 直接加载）
cp "$SHARED/assets/status_cat.png" "$RES/status_cat.png"
cp "$MAC/wx_notify.py" "$RES/scripts/wx_notify.py"
cp "$MAC/tools/wcdb_key_tool_macos.py" "$RES/scripts/wcdb_key_tool_macos.py"
cp "$MAC/tools/wx_hook.py" "$RES/scripts/wx_hook.py"
cp "$PACK/config.default.json" "$RES/defaults/config.json"
# 内置一份首次设置脚本：由 App 写出到用户目录后再打开，绕开 Gatekeeper 对下载脚本的拦截
cp "$PACK/首次设置.command" "$RES/setup/首次设置.command"
chmod +x "$RES/setup/首次设置.command"

echo "==> 内嵌 Python 运行时（约 50 MB）· 布局: $PY_LAYOUT"
R="$RES/runtime"
mkdir -p "$R/bin" "$R/lib/python3.12/site-packages"
cp "$PYBIN" "$R/bin/python3"
rsync -a \
  --exclude='site-packages' --exclude='__pycache__' --exclude='test' \
  --exclude='idlelib' --exclude='tkinter' --exclude='turtledemo' \
  --exclude='lib2to3' --exclude='ensurepip' --exclude='pydoc_data' \
  --exclude='*.pyc' \
  "$PYDIR/" "$R/lib/python3.12/"
# 用 rsync 排除 SelfTest / __pycache__：测试样例文件会触发安全策略误判，
# 且运行时并不需要，历史上的 cp -R 在部分环境会被中断。
rsync -a --exclude='SelfTest' --exclude='__pycache__' --exclude='*.pyc' \
  "$SP/Crypto/" "$R/lib/python3.12/site-packages/Crypto/"
rsync -a --exclude='__pycache__' --exclude='*.pyc' \
  "$SP/zstandard/" "$R/lib/python3.12/site-packages/zstandard/"

if [ "$PY_LAYOUT" = "framework" ]; then
  FW="$PYROOT"
  # python.org Framework 的二进制硬编码了 /Library/Frameworks 绝对路径。
  # 拷入运行时后必须把所有绝对路径改写成 @rpath，并带上对应的动态库。
  echo "==> 改造 python.org Framework 为可移植结构"
  cp -L "$FW/Python" "$R/lib/libpython3.12.dylib"
  # 主解释器 + 主库：绝对路径 -> @rpath
  install_name_tool -change "$FW/Python" "@rpath/libpython3.12.dylib" "$R/bin/python3" 2>/dev/null || true
  install_name_tool -add_rpath "@loader_path/../lib" "$R/bin/python3" 2>/dev/null || true
  install_name_tool -id "@rpath/libpython3.12.dylib" "$R/lib/libpython3.12.dylib" 2>/dev/null || true
  # lib-dynload 扩展里可能引用 framework 内的 libssl/libcrypto/tcl/tk
  for so in "$R"/lib/python3.12/lib-dynload/*.so; do
    [ -f "$so" ] || continue
    for lib in libssl.3.dylib libcrypto.3.dylib libtcl8.6.dylib libtk8.6.dylib; do
      if otool -L "$so" 2>/dev/null | grep -qF "$FW/lib/$lib"; then
        [ -f "$R/lib/$lib" ] || cp -L "$FW/lib/$lib" "$R/lib/$lib"
        install_name_tool -change "$FW/lib/$lib" "@rpath/$lib" "$so" 2>/dev/null || true
        install_name_tool -add_rpath "@loader_path/../../../lib" "$so" 2>/dev/null || true
      fi
    done
  done
  # site-packages 的 .so（Crypto/zstandard）也可能引用外部动态库，扫描后按需拷入并改写
  find "$R/lib/python3.12/site-packages" -name '*.so' -print0 | while IFS= read -r -d '' so; do
    while IFS= read -r dep; do
      case "$dep" in
        "$FW"/*|/usr/local/*|/opt/homebrew/*)
          lib="$(basename "$dep")"
          [ -f "$R/lib/$lib" ] || cp -L "$dep" "$R/lib/$lib"
          install_name_tool -change "$dep" "@rpath/$lib" "$so" 2>/dev/null || true
          install_name_tool -add_rpath "@loader_path/../../../../lib" "$so" 2>/dev/null || true
          ;;
      esac
    done < <(otool -L "$so" 2>/dev/null | awk '/\t\//{gsub(/^[ \t]+/,""); print $1}')
  done
else
  # conda 布局：二进制多为静态链接，但也要把主库依赖改为相对路径
  if [ -f "$CONDA/lib/libpython3.12.dylib" ]; then
    cp -L "$CONDA/lib/libpython3.12.dylib" "$R/lib/libpython3.12.dylib"
    install_name_tool -change "$CONDA/lib/libpython3.12.dylib" "@rpath/libpython3.12.dylib" "$R/bin/python3" 2>/dev/null || true
    install_name_tool -add_rpath "@loader_path/../lib" "$R/bin/python3" 2>/dev/null || true
    install_name_tool -id "@rpath/libpython3.12.dylib" "$R/lib/libpython3.12.dylib" 2>/dev/null || true
  fi
  for n in libbz2 libffi.8 libncursesw.6 libpanelw.6 libcrypto.3 liblzma.5 \
           libsqlite3.0 libssl.3 libz.1 libexpat.1 libreadline.8 \
           libzstd.1.5.6 libtcl8.6 libtk8.6; do
    f="$CONDA/lib/$n.dylib"
    [ -f "$f" ] && cp -L "$f" "$R/lib/$(basename "$f")"
  done
  [ -f "$CONDA/lib/libzstd.1.5.6.dylib" ] && cp -L "$CONDA/lib/libzstd.1.5.6.dylib" "$R/lib/libzstd.1.dylib"
fi

# 改写后签名失效，ad-hoc 重签所有 Mach-O，避免被系统 kill
find "$R" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 | xargs -0 -P4 codesign --force --sign - 2>/dev/null || true
codesign --force --sign - "$R/bin/python3" 2>/dev/null || true

echo "==> 验证内嵌运行时"
PYTHONHOME="$R" "$R/bin/python3" -c \
  'import sqlite3, hashlib, ssl, zlib, ctypes; from Crypto.Cipher import AES; import zstandard; print("   runtime OK:", sqlite3.sqlite_version, zstandard.__version__)'
PYTHONHOME="$R" "$R/bin/python3" -m py_compile "$RES/scripts/wx_notify.py" \
  "$RES/scripts/wcdb_key_tool_macos.py"
rm -rf "$RES/scripts/__pycache__"

echo "==> 清理运行时里的本机构建路径"
rm -rf "$R/lib/python3.12/config-3.12-darwin"
find "$R/lib/python3.12" -maxdepth 1 \( -name '*.orig' -o -name '*.pyc' \) -delete
# 用 Python 做文本替换：部分环境下 sed -i '' 的参数解析会失败
PYTHONHOME="$R" "$R/bin/python3" - "$R" "$CONDA" "$PYDIR" "$PYROOT" <<'PY'
import glob, pathlib, sys
root, conda, pydir, pyroot = (pathlib.Path(sys.argv[1]), sys.argv[2],
                             sys.argv[3], sys.argv[4])
# 替换所有可能的本机构建路径前缀（conda 与 python.org Framework）
prefixes = [p for p in (conda, pydir, pyroot,
                        "/Library/Frameworks/Python.framework/Versions/3.12",
                        "/Library/Frameworks/Python.framework") if p]
for p in root.rglob("*.py"):
    try:
        text = p.read_text()
    except Exception:
        continue
    fixed = text
    for pref in prefixes:
        fixed = fixed.replace(pref, "@WX_RUNTIME@")
    if fixed != text:
        p.write_text(fixed)
        print("   清理路径:", p.relative_to(root))
PY

echo "==> 可移植性检查"
# 只检查构建机自身路径；/Users/sysadmin 是 python.org 官方构建机路径（无害元数据）
LEAK_PATTERN='/Users/xianxiaoge|/Users/'"$(id -un)"'|/Library/Frameworks/Python.framework'
# 文本资源：扫描构建机用户目录与 framework 绝对路径
LEAK="$(grep -rIlE "$LEAK_PATTERN" "$APP/Contents/Resources" \
        --include='*.py' --include='*.json' --include='*.plist' --include='*.txt' \
        2>/dev/null || true)"
if [ -n "$LEAK" ]; then
  echo "   [错误] 资源文本里仍含本机绝对路径："; echo "$LEAK"; exit 1
fi
# Mach-O：用 otool 检查加载命令里是否还有构建机绝对路径
MACH_LEAK=""
while IFS= read -r -d '' m; do
  if otool -L "$m" 2>/dev/null | grep -qE '/Users/|/Library/Frameworks/Python.framework'; then
    MACH_LEAK="$MACH_LEAK  $m\n"
  fi
done < <(find "$R" -type f \( -name '*.so' -o -name '*.dylib' \) -o -name 'python3' -path '*/bin/*' | grep -E '\.(so|dylib)$|/bin/python3$')
if [ -n "$MACH_LEAK" ]; then
  printf "   [错误] 二进制仍含本机 dylib 绝对路径：\n$MACH_LEAK"; exit 1
fi
echo "   二进制与资源均无本机绝对路径"
PYTHONHOME="$R" "$R/bin/python3" -c \
  'import sqlite3, ssl, ctypes; from Crypto.Cipher import AES; import zstandard; print("   清理后运行时仍可加载")'

echo "==> ad-hoc 签名"
xattr -cr "$APP" 2>/dev/null || true
codesign --force --deep --sign - "$APP"
plutil -lint "$APP/Contents/Info.plist"
codesign -dv "$APP" 2>&1 | grep -E 'Identifier|Signature' | head -3

echo "==> 组装 DMG"
DMGDIR="$DIST/dmg"
mkdir -p "$DMGDIR"
rm -rf "$DMGDIR/WeChatNotifier.app"
# ditto 比 cp -R 更稳，且不会在复制运行时库时触发安全策略误判
ditto "$APP" "$DMGDIR/WeChatNotifier.app"
# 不再把「首次设置.command」单独放进 DMG 根目录：
# 配置统一从 app 面板的「数据库密钥」那一行进入（脚本已内置在 app 的
# Contents/Resources/setup/ 下，面板点按时会写出到数据目录再打开）。
# 之前 DMG 里的独立文件容易被用户直接双击、绕过面板引导，导致困惑。
cp "$PACK/使用说明.txt" "$DMGDIR/使用说明.txt"
ln -s /Applications "$DMGDIR/应用程序" 2>/dev/null || true
hdiutil create -volname "WeChatNotifier" -srcfolder "$DMGDIR" -ov \
  -format UDZO "$DIST/WeChatNotifier.dmg" >/dev/null

echo "==> 同步本机 app 到新版本"
pkill -9 -f 'WeChatNotifier.app/Contents/MacOS/WeChatNotifier' 2>/dev/null || true
sleep 1
rm -rf "$ROOT/WeChatNotifier.app"
ditto "$APP" "$ROOT/WeChatNotifier.app"

# 若本机已安装到 /Applications，一并同步，避免用户仍在用旧版
if [ -d "/Applications/WeChatNotifier.app" ]; then
  rm -rf "/Applications/WeChatNotifier.app"
  ditto "$APP" "/Applications/WeChatNotifier.app"
  echo "   已同步 /Applications/WeChatNotifier.app"
fi

echo
echo "==> 完成"
ls -lh "$DIST/WeChatNotifier.dmg"
du -sh "$APP"
echo "DMG: $DIST/WeChatNotifier.dmg"
