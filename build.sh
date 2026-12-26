#!/bin/bash
# 构建 UsageProxy.app（原生菜单栏代理控制器 + 内置 sing-box 内核）
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="UsageProxy"
# 产物放隐藏目录，避免 Spotlight / LaunchServices 把构建产物当成第二个已安装应用（否则“打开方式”/启动台会出现重复图标）
DIST=".build"
APP="$DIST/$APP_NAME.app"
SB_VERSION="1.14.11"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin" "$APP/Contents/Resources/rule-sets"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>UsageProxy</string>
    <key>CFBundleDisplayName</key>
    <string>UsageProxy 代理</string>
    <key>CFBundleIdentifier</key>
    <string>com.usageproxy.app</string>
    <key>CFBundleExecutable</key>
    <string>UsageProxy</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

echo "==> 准备 sing-box v${SB_VERSION} 内核"
mkdir -p build/cache
system_proxy_url() {
    if [ -n "${HTTPS_PROXY:-}" ]; then echo "$HTTPS_PROXY"; return; fi
    local enable host port
    enable=$(scutil --proxy 2>/dev/null | awk '/HTTPEnable/ {print $3}')
    host=$(scutil --proxy 2>/dev/null | awk '/HTTPProxy/ {print $3}')
    port=$(scutil --proxy 2>/dev/null | awk '/HTTPPort/ {print $3}')
    if [ "$enable" = "1" ] && [ -n "$host" ] && [ -n "$port" ]; then
        echo "http://$host:$port"
    fi
}
download_url() {
    local url="$1" out="$2" proxy
    proxy="$(system_proxy_url)"
    if [ -n "$proxy" ]; then
        curl --proxy "$proxy" -L --fail --connect-timeout 15 --max-time 300 -fsS "$url" -o "$out"
    else
        curl -L --fail --connect-timeout 15 --max-time 300 -fsS "$url" -o "$out"
    fi
}

if [ ! -x build/cache/sing-box ]; then
    ARCH="$(uname -m)"
    case "$ARCH" in
        arm64) SB_ARCH="arm64" ;;
        x86_64) SB_ARCH="amd64" ;;
        *) echo "不支持的架构: $ARCH" >&2; exit 1 ;;
    esac
    TARBALL="build/cache/sing-box-${SB_VERSION}-darwin-${SB_ARCH}.tar.gz"
    URL="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/sing-box-${SB_VERSION}-darwin-${SB_ARCH}.tar.gz"
    echo "    下载 $URL"
    download_url "$URL" "$TARBALL"
    tar -xzf "$TARBALL" -C build/cache
    cp "build/cache/sing-box-${SB_VERSION}-darwin-${SB_ARCH}/sing-box" build/cache/sing-box
    chmod +x build/cache/sing-box
fi
cp build/cache/sing-box "$APP/Contents/Resources/bin/sing-box"
chmod +x "$APP/Contents/Resources/bin/sing-box"

echo "==> 准备国内分流规则集"
for pair in "geosite-cn https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs" \
            "geoip-cn https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs"; do
    name="${pair%% *}"
    url="${pair#* }"
    if [ ! -s "Resources/rule-sets/${name}.srs" ]; then
        download_url "$url" "Resources/rule-sets/${name}.srs"
    fi
    cp "Resources/rule-sets/${name}.srs" "$APP/Contents/Resources/rule-sets/${name}.srs"
done

echo "==> 编译 Swift 源码"
swiftc -O -swift-version 5 \
    main.swift \
    Core/*.swift \
    App/*.swift \
    -o "$APP/Contents/MacOS/$APP_NAME" \
    -framework AppKit \
    -framework CFNetwork

cat > "$APP/Contents/Resources/THIRD_PARTY_NOTICES.txt" <<'NOTICE'
UsageProxy bundles third-party components:

- sing-box (https://github.com/SagerNet/sing-box), licensed under GPL-3.0.
- sing-geosite rule-set data (https://github.com/SagerNet/sing-geosite)
- sing-geoip rule-set data (https://github.com/SagerNet/sing-geoip)

UsageProxy only controls sing-box as a separate child process and generates its configuration locally.
NOTICE

echo "==> 临时签名"
codesign --force --sign - --requirements '=designated => identifier "com.usageproxy.app"' "$APP" >/dev/null 2>&1 || true

# 确保构建产物不留在 LaunchServices 注册表里，只有 ~/Applications 下的安装副本对外可见
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -u "$(pwd)/$APP" >/dev/null 2>&1 || true
fi

echo "==> 构建完成: $(pwd)/$APP"
