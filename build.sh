#!/bin/bash
# 构建B站桌面字幕（Bili Listen）。产物是 build/BiliLyrics.app（自签名的本地应用）。用法：./build.sh [--install]
#   --install  构建后安装到 /Applications/B站桌面字幕.app（会先退出正在运行的旧版本）
# 第一次构建会自动下载 whisper.cpp 源码到 third_party/ 并编译语音识别静态库，之后复用。
# 事先要装好：Xcode 命令行工具（xcode-select --install）、git、cmake（brew install cmake）。
# 访问 GitHub 慢的话，可以用环境变量 WHISPER_REPO 换成 whisper.cpp 的镜像地址。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD="$ROOT/build"
APP="$BUILD/BiliLyrics.app"
VERSION="1.0.0"
WHISPER_TAG="v1.7.6"
WHISPER_REPO="${WHISPER_REPO:-https://github.com/ggml-org/whisper.cpp}"
WH="$ROOT/third_party/whisper.cpp"

fail() { echo "$*" >&2; exit 1; }

# ---- 依赖检查 ----
SDK="$(xcrun --show-sdk-path 2>/dev/null)" || fail "找不到 macOS 开发工具。请先运行：xcode-select --install"
command -v swiftc >/dev/null 2>&1 || fail "找不到 swiftc。请先运行：xcode-select --install"
command -v git >/dev/null 2>&1 || fail "找不到 git（下载 whisper.cpp 源码要用）。请先安装 Xcode 命令行工具：xcode-select --install"
if [ -n "${CMAKE:-}" ] && [ ! -x "$CMAKE" ]; then fail "CMAKE 环境变量指定的文件不可执行：$CMAKE"; fi

# cmake：CMAKE 环境变量指定的 > 系统里的 > toolchain/ 下的便携版
find_cmake() {
  if [ -n "${CMAKE:-}" ]; then echo "$CMAKE"; return 0; fi
  if command -v cmake >/dev/null 2>&1; then command -v cmake; return 0; fi
  local c
  for c in "$ROOT"/toolchain/cmake-*/CMake.app/Contents/bin/cmake; do
    if [ -x "$c" ]; then echo "$c"; return 0; fi
  done
  return 1
}
CMAKE="$(find_cmake)" || fail "找不到 cmake。请先安装：brew install cmake（或从 https://cmake.org/download/ 下载）"

mkdir -p "$BUILD"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 图标（已生成的 icns 放在 resources/ 源目录；缺失时跳过）
if [ -f "$ROOT/resources/AppIcon.icns" ]; then
  cp "$ROOT/resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
if [ -f "$ROOT/resources/Help.txt" ]; then
  cp "$ROOT/resources/Help.txt" "$APP/Contents/Resources/使用说明.txt"
fi

# ---- whisper.cpp 源码（不放进仓库；没有就下载固定版本，也可以自己解压源码包放到这个目录）----
if [ ! -f "$WH/CMakeLists.txt" ]; then
  echo "下载 whisper.cpp $WHISPER_TAG 源码…"
  mkdir -p "$ROOT/third_party"
  rm -rf "$WH" "$WH.tmp"
  git clone --depth 1 --branch "$WHISPER_TAG" "$WHISPER_REPO" "$WH.tmp" \
    || fail "下载 whisper.cpp 失败。请检查网络；访问 GitHub 慢可以用镜像：WHISPER_REPO=<镜像地址> ./build.sh"
  mv "$WH.tmp" "$WH"
elif [ "$(git -C "$WH" describe --tags --always 2>/dev/null)" != "$WHISPER_TAG" ]; then
  echo "提示：third_party/whisper.cpp 不是 $WHISPER_TAG。如果编译失败，删掉这个目录后重新运行本脚本。"
fi

if [ ! -f "$WH/build/src/libwhisper.a" ]; then
  echo "首次构建：编译语音识别引擎 whisper.cpp（几分钟）…"
  (cd "$WH" && "$CMAKE" -B build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
      -DGGML_ACCELERATE=ON -DGGML_BLAS=OFF -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF -DWHISPER_BUILD_TESTS=OFF \
      -DWHISPER_BUILD_EXAMPLES=OFF -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 > "$BUILD/whisper-configure.log" 2>&1 \
    && "$CMAKE" --build build -j8 --config Release > "$BUILD/whisper-build.log" 2>&1) \
    || { tail -20 "$BUILD/whisper-configure.log" 2>/dev/null; tail -20 "$BUILD/whisper-build.log" 2>/dev/null; echo "whisper.cpp 编译失败"; exit 1; }
fi

echo "编译中…"
if ! swiftc -O -target arm64-apple-macosx13.0 -sdk "$SDK" -module-name BiliLyrics \
    -import-objc-header "$ROOT/include/BiliLyrics-Bridging-Header.h" \
    -I "$WH/include" -I "$WH/ggml/include" -I "$WH/ggml/src" -I "$WH/ggml/src/ggml-cpu" \
    "$ROOT"/src/*.swift -o "$APP/Contents/MacOS/BiliLyrics" \
    -L"$WH/build/src" -lwhisper -L"$WH/build/ggml/src" -lggml -lggml-cpu -lggml-base \
    -L"$WH/build/ggml/src/ggml-metal" -lggml-metal -lc++ \
    -framework WebKit -framework AppKit -framework ServiceManagement \
    -framework AVFoundation -framework Accelerate -framework Metal -framework MetalKit -framework Network \
    > "$BUILD/swiftc.log" 2>&1; then
  grep -E "error|Undefined|ld: " -A4 "$BUILD/swiftc.log" | head -60
  echo "编译失败"
  exit 1
fi
grep -E "warning:" "$BUILD/swiftc.log" | grep -vE "sendable|Sendable" | sort | uniq | head -20 || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>BiliLyrics</string>
  <key>CFBundleIdentifier</key><string>cn.yhqiu.bililyrics</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>B站桌面字幕</string>
  <key>CFBundleDisplayName</key><string>B站桌面字幕</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>${VERSION//./}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>仅供个人使用</string>
</dict></plist>
PLIST

# 中文系统里 Finder / 程序坞显示的名字（开发构建的目录名仍是 BiliLyrics.app）
mkdir -p "$APP/Contents/Resources/zh_CN.lproj"
cat > "$APP/Contents/Resources/zh_CN.lproj/InfoPlist.strings" <<STRINGS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>B站桌面字幕</string>
  <key>CFBundleDisplayName</key><string>B站桌面字幕</string>
</dict></plist>
STRINGS
plutil -convert binary1 "$APP/Contents/Resources/zh_CN.lproj/InfoPlist.strings"

codesign --force --sign - "$APP" >/dev/null 2>&1
codesign --verify --strict "$APP" && echo "签名校验通过"
echo "构建完成：$APP"

if [ "${1:-}" = "--install" ]; then
  TARGET="/Applications/B站桌面字幕.app"
  if [ -d "$TARGET" ]; then
    # 更新前先退出正在运行的旧版本
    pkill -x BiliLyrics >/dev/null 2>&1 || true
    sleep 1
    rm -rf "$TARGET"
  fi
  ditto "$APP" "$TARGET"
  echo "已安装到 $TARGET"
fi
