#!/bin/bash
# UsageProxy 安装 / 开机自启 / 卸载脚本
set -euo pipefail
cd "$(dirname "$0")"

DEST="$HOME/Applications/UsageProxy.app"
LA="$HOME/Library/LaunchAgents/com.usageproxy.app.plist"
LABEL="com.usageproxy.app"
UID_NUM="$(id -u)"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

register_installed_app() {
    if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -f "$DEST" >/dev/null 2>&1 || true
    fi
}

build_and_install() {
    ./build.sh
    local had_autostart=0
    local was_enabled=0
    if [ -f "$LA" ]; then had_autostart=1; fi
    if defaults read com.usageproxy.app proxyEnabled 2>/dev/null | grep -qE '1|true|YES'; then
        was_enabled=1
    fi
    # 先让旧实例优雅退出：停止核心并恢复系统代理（最多等待 12 秒）
    if pgrep -x UsageProxy >/dev/null 2>&1; then
        osascript -e 'tell application id "com.usageproxy.app" to quit' >/dev/null 2>&1 || true
        for _ in $(seq 1 40); do
            pgrep -x UsageProxy >/dev/null 2>&1 || break
            sleep 0.3
        done
    fi
    # 先卸载 launchd 服务，避免 pkill 后被 KeepAlive 立刻拉起或与 bootout 竞态
    launchctl bootout "gui/$UID_NUM" "$LA" 2>/dev/null || true
    if pgrep -x UsageProxy >/dev/null 2>&1; then
        echo "==> 旧实例未在超时内退出，强制结束"
        pkill -x UsageProxy 2>/dev/null || true
        sleep 0.5
    fi
    # 清理可能残留的旧核心
    pkill -f "$DEST/Contents/Resources/bin/sing-box" 2>/dev/null || true
    sleep 0.3
    mkdir -p "$HOME/Applications"
    rm -rf "$DEST"
    cp -R .build/UsageProxy.app "$DEST"
    register_installed_app
    # 保留用户原先的代理开启状态（优雅退出会把它写成 false，新实例启动前恢复）
    if [ "$was_enabled" = "1" ]; then
        defaults write com.usageproxy.app proxyEnabled -bool true
    fi
    if [ "$had_autostart" = "1" ]; then
        write_launchagent
        launchctl enable "gui/$UID_NUM/$LABEL" 2>/dev/null || true
        launchctl bootstrap "gui/$UID_NUM" "$LA" 2>/dev/null || true
    else
        open "$DEST"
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
        launchctl enable "gui/$UID_NUM/$LABEL" 2>/dev/null || true
        launchctl bootstrap "gui/$UID_NUM" "$LA" 2>/dev/null || true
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
