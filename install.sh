#!/bin/bash
# UsageProxy 安装 / 开机自启 / 卸载脚本
set -euo pipefail
cd "$(dirname "$0")"

DEST="$HOME/Applications/UsageProxy.app"
LA="$HOME/Library/LaunchAgents/com.usageproxy.app.plist"
LABEL="com.usageproxy.app"
UID_NUM="$(id -u)"

build_and_install() {
    ./build.sh
    local had_autostart=0
    if [ -f "$LA" ]; then
        had_autostart=1
        launchctl bootout "gui/$UID_NUM" "$LA" 2>/dev/null || true
    fi
    mkdir -p "$HOME/Applications"
    # 先正常关闭旧实例，让它恢复系统代理并停掉核心
    if pgrep -x UsageProxy >/dev/null 2>&1; then
        osascript -e 'tell application id "com.usageproxy.app" to quit' 2>/dev/null || true
        sleep 1
        pkill -x UsageProxy 2>/dev/null || true
        sleep 1
    fi
    rm -rf "$DEST"
    cp -R dist/UsageProxy.app "$DEST"
    open "$DEST"
    if [ "$had_autostart" = "1" ]; then
        sleep 1
        launchctl bootstrap "gui/$UID_NUM" "$LA" 2>/dev/null || true
    fi
}

write_launchagent() {
    mkdir -p "$(dirname "$LA")"
    cat > "$LA" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.usageproxy.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST/Contents/MacOS/UsageProxy</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
PLIST
}

case "${1:-install}" in
    install)
        build_and_install
        echo "==> 已安装并启动: $DEST"
        echo "==> 菜单栏图标里可开启系统代理 / 选择节点 / 开启开机启动"
        ;;
    autostart)
        [ -d "$DEST" ] || build_and_install
        write_launchagent
        launchctl bootout "gui/$UID_NUM" "$LA" 2>/dev/null || true
        launchctl bootstrap "gui/$UID_NUM" "$LA"
        echo "==> 已开启开机自启（${LABEL}）"
        ;;
    noautostart)
        launchctl bootout "gui/$UID_NUM" "$LA" 2>/dev/null || true
        rm -f "$LA"
        echo "==> 已关闭开机自启"
        ;;
    uninstall)
        if pgrep -x UsageProxy >/dev/null 2>&1; then
            osascript -e 'tell application id "com.usageproxy.app" to quit' 2>/dev/null || true
            sleep 1
            pkill -x UsageProxy 2>/dev/null || true
        fi
        launchctl bootout "gui/$UID_NUM" "$LA" 2>/dev/null || true
        rm -f "$LA"
        rm -rf "$DEST"
        echo "==> 已卸载 UsageProxy（源码、日志与配置保留）"
        ;;
    *)
        echo "用法: $0 [install|autostart|noautostart|uninstall]"
        exit 1
        ;;
esac
