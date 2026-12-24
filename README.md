# UsageProxy — 轻量 macOS 原生菜单栏代理

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](LICENSE)

一个原生 AppKit 菜单栏代理控制器：自身代码只负责菜单栏 UI、订阅解析、配置生成、系统代理切换和进程管理，代理数据面交给独立的 `sing-box` 子进程。

面向 JustMySocks 等 Clash YAML 订阅：自动把订阅里的 Shadowsocks / VLESS 节点转成 sing-box 配置，**国内流量直连、国外流量代理**，并带 DNS 分流。

## 功能（MVP）

- **轻量**：实测 UI 进程约 53 MB footprint，sing-box 核心约 16–18 MB；对比 Clash Verge（GUI 63 MB + mihomo 48 MB ≈ 111 MB）
- **订阅**：使用 UsageProxy 独立配置 `~/.config/usage-proxy/config.json`（不读取/不共享 UsageWidgets 的 JMS 配置），本地解析 Clash YAML（SS / VLESS + REALITY），不经过第三方转换网站
- **节点**：菜单栏随时切换「自动选择（最快）」或任意节点；支持测试当前节点延迟
- **分流**：
  - 私有地址 / `.local` / `localhost` → 直连
  - 国内域名（`geosite-cn`）→ 直连
  - 解析后国内 IP（`geoip-cn`）→ 直连
  - 其余 → 代理（默认自动选最快）
  - DNS 同步分流：国内域名/私有域名走国内 DNS 直连，国外域名走代理 DNS（Cloudflare DoH）
- **系统代理**：一键开启 HTTP / HTTPS / SOCKS 系统代理（127.0.0.1:17890），关闭或退出时恢复开启前的系统代理状态
- **生命周期**：核心作为独立子进程运行，退出应用时自动停止核心并恢复系统代理；核心意外退出会在开启状态下自动尝试重启
- **订阅设置**：菜单栏「订阅设置…」可直接修改订阅链接并立即更新，配置独立保存在 `~/.config/usage-proxy/config.json`（权限 600）
- **开机启动**：菜单栏里可一键开关（LaunchAgent）
- **日志**：`~/Library/Logs/UsageProxy.log` 与 `~/Library/Application Support/UsageProxy/singbox.log`

## 当前不包含

- **TUN / 增强模式**：MVP 仅支持系统代理（浏览器和遵守系统代理的应用生效；不走系统代理的终端命令/部分 App 不覆盖）。TUN 需要特权 helper / Network Extension，后续可加。
- 完整 Clash 规则编辑器、策略组编辑、自定义分流规则 UI。
- 规则集自动定时更新；当前规则集随应用打包（`Resources/rule-sets/`，来自 SagerNet `sing-geosite` / `sing-geoip`）。

## 系统要求

- macOS 13+，Apple Silicon（build.sh 也会为 Intel 选择 amd64 内核资产）
- 编译需要 Command Line Tools（`xcode-select --install`）
- 首次构建会自动下载 `sing-box v1.14.11` 到 `build/cache/` 并打包进 App；会自动探测系统 HTTP 代理用于下载

## 构建与安装

```bash
./install.sh              # 编译并安装到 ~/Applications/UsageProxy.app，然后启动
./install.sh autostart    # 登录后自动启动（也可在菜单栏里勾选「开机启动」）
./install.sh noautostart  # 关闭开机自启
./install.sh uninstall    # 卸载 App 和开机自启（源码/配置保留）

./build.sh                # 只重新编译，产物在 dist/UsageProxy.app
```

首次使用：

1. 点击菜单栏图标 →「订阅设置…」，粘贴自己的 Clash 格式订阅链接（如 `...&format=clash`），保存并更新
2. 确认节点加载完成后，点击「开启系统代理」；菜单里可切换节点、测速

订阅地址只写入 UsageProxy 自己的配置文件 `~/.config/usage-proxy/config.json`，不会读取或修改 UsageWidgets 的 `~/.config/jms-widget/config.json`。

## 端口与文件

- 本地混合代理：`127.0.0.1:17890`（HTTP + SOCKS5）
- sing-box Clash API：`127.0.0.1:17891`（`Authorization: Bearer <本地随机密钥>`）
- 订阅配置：`~/.config/usage-proxy/config.json`（权限 600）
- 应用支持目录：`~/Library/Application Support/UsageProxy/`
  - `singbox.json`（权限 600）
  - `subscription.yaml`（权限 600）
  - `singbox.log`
- 日志：`~/Library/Logs/UsageProxy.log`
- 开机自启：`~/Library/LaunchAgents/com.usageproxy.app.plist`

## 目录结构

```
usage-proxy/
├── main.swift                       # 单实例入口
├── App/AppDelegate.swift            # 菜单栏图标与菜单
├── Core/
│   ├── Models.swift                 # 数据模型/错误/路径
│   ├── ProxySubscription.swift      # 最小 YAML 解析 + sing-box 配置生成 + 订阅下载
│   ├── SingBoxCore.swift            # sing-box 子进程与 Clash API 客户端
│   ├── SystemProxy.swift            # networksetup 系统代理快照/开启/恢复
│   ├── ProxyController.swift        # 状态机、刷新、选节点、测速、异常重启
│   └── Logging.swift
├── Resources/rule-sets/             # 打包的 geosite-cn.srs / geoip-cn.srs
├── build.sh / install.sh
└── LICENSE
```

## 第三方组件

- [sing-box](https://github.com/SagerNet/sing-box) v1.14.11（GPL-3.0）：独立可执行文件，作为子进程运行；见 App 内 `Contents/Resources/THIRD_PARTY_NOTICES.txt`
- [sing-geosite](https://github.com/SagerNet/sing-geosite) `geosite-cn.srs`
- [sing-geoip](https://github.com/SagerNet/sing-geoip) `geoip-cn.srs`

## 许可

本仓库代码采用 MITNC-1.0，详见 [LICENSE](LICENSE)。
