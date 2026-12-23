#!/usr/bin/env bash
# 构建发布产物：工时记录.app 与 工时记录.zip（默认 release）。
# 用法：./scripts/build_app.sh [release|debug]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="${1:-release}"
APP_NAME="工时记录"
echo "==> 构建 ${APP_NAME}（${CONFIG}）"
swift build -c "$CONFIG" --product WorkTimeRecorder

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/WorkTimeRecorder"

echo "==> 生成应用图标"
"$BIN" --render-icons "$ROOT/Assets"
iconutil -c icns "$ROOT/Assets/AppIcon.iconset" -o "$ROOT/Assets/AppIcon.icns"

echo "==> 组装 ${APP_NAME}.app"
mkdir -p "$ROOT/dist"
APP="$ROOT/dist/${APP_NAME}.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WorkTimeRecorder"
cp "$ROOT/Assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Assets/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/WorkTimeRecorder"

# 清理可能混入的扩展属性/资源叉，保证 ad-hoc 签名干净
xattr -cr "$APP" 2>/dev/null || true

if command -v codesign >/dev/null 2>&1; then
  echo "==> Ad-hoc 签名"
  codesign --force --deep --sign - --timestamp=none "$APP"
  codesign --verify --strict "$APP"
fi

echo "==> 自检（--self-check）"
"$APP/Contents/MacOS/WorkTimeRecorder" --self-check

echo "==> 界面压力与主线程防死循环压测（--stress-check）"
"$APP/Contents/MacOS/WorkTimeRecorder" --stress-check

echo "==> 打包 ${APP_NAME}.zip（标准 UTF-8 文件名、保留执行权限、不含 __MACOSX / ._ 垃圾文件）"
ZIP="$ROOT/dist/${APP_NAME}.zip"
rm -f "$ZIP"
/usr/bin/python3 - "$APP" "$ZIP" <<'PYZIP'
import os, stat, sys, zipfile

app_path = os.path.abspath(sys.argv[1])
zip_path = sys.argv[2]
app_name = os.path.basename(app_path)

with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for root, dirs, files in os.walk(app_path):
        dirs[:] = sorted(d for d in dirs if d != "__MACOSX")
        rel_root = os.path.relpath(root, os.path.dirname(app_path))
        for d in dirs:
            full = os.path.join(root, d)
            st = os.lstat(full)
            arc = f"{os.path.relpath(full, os.path.dirname(app_path)).replace(os.sep, '/')}/"
            info = zipfile.ZipInfo.from_file(full, arc)
            info.external_attr = (st.st_mode & 0xFFFF) << 16 | 0x10
            zf.writestr(info, b"")
        for f in sorted(files):
            if f == ".DS_Store" or f.startswith("._"):
                continue
            full = os.path.join(root, f)
            arc = os.path.relpath(full, os.path.dirname(app_path)).replace(os.sep, "/")
            st = os.lstat(full)
            info = zipfile.ZipInfo.from_file(full, arc)
            info.external_attr = (st.st_mode & 0xFFFF) << 16
            with open(full, "rb") as fp:
                zf.writestr(info, fp.read(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
PYZIP

echo ""
echo "发布完成："
echo "  App: $APP"
echo "  Zip: $ZIP"
echo ""
echo "安装到 /Applications（会先备份旧 App 和数据并优雅重启）："
echo "  ./scripts/install_app.sh"
