# Leapin for Windows

独立运行的 Windows 桌面版与命令行工具：零外部运行依赖、单包绿色解压即用，与 macOS 版共享同一套规则语法、`/v1` 控制面契约与三星球视觉工作台。

- 架构：`Windows/`（纯 Go 标准库，零第三方依赖，支持 `amd64` 与 `arm64`）
- 产物：
  - 安装包：`dist/Leapin-<版本>-Windows-x64-Setup.exe` / `Leapin-<版本>-Windows-arm64-Setup.exe`（图形安装向导，自动创建桌面/开始菜单快捷方式、加入用户 `PATH`、注册「设置 → 应用」标准卸载，支持覆盖升级与 `/S` 静默安装）
  - 绿色便携包：`dist/Leapin-<版本>-Windows-x64.zip` / `Leapin-<版本>-Windows-arm64.zip`（内含 `Leapin.exe` 桌面端与 `leapin-cli.exe` CLI）
- 配置目录：`%APPDATA%\Leapin`（可用 `LEAPIN_PROFILE_ROOT` 环境变量覆盖）

## 核心能力

| 能力 | 实现说明 |
| --- | --- |
| 本地混合代理 | `127.0.0.1:7890`（HTTP CONNECT + SOCKS5 + 普通 HTTP），另开 `7891`（HTTP）与 `7892`（SOCKS5） |
| 出站协议 | `DIRECT`、`REJECT`、`HTTP(S)`、`SOCKS5`、`Shadowsocks AEAD (SIP004: AES-256-GCM / AES-128-GCM / ChaCha20-IETF-Poly1305)`、`Trojan`；自动探测本机 `mihomo.exe` |
| 规则分流 | Clash YAML / Surge INI / JSON / Base64 URI 订阅导入与导出；支持 `DOMAIN` / `DOMAIN-SUFFIX` / `DOMAIN-KEYWORD` / `DOMAIN-REGEX` / `IP-CIDR` / `IP-CIDR6` / `SRC-IP-CIDR` / `GEOIP` / `MATCH` 与策略组选择 |
| 净化护盾（去广告） | 内置 `leapin-ads.txt` 起步名单 + ABP 子集（`||domain^`、`@@` 例外、`$third-party`）+ hosts 语法 + 反转标签 Trie + 白名单 + 实时命中测试 |
| 隐私 DNS | `127.0.0.1:5354`（UDP + TCP），支持 DoH（RFC 8484）、DoT、UDP 上游、静态 hosts、TTL 缓存、广告域名返回 NXDOMAIN、可选 Fake-IP（`198.18.0.0/15`） |
| Windows 系统代理 | 直接通过 WinINET 注册表（`HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`）+ `InternetSetOptionW` 广播即时生效；退出自动关闭，避免残留断网 |
| 桌面壳与系统托盘 | 原生 Win32 系统托盘（单击/双击打开窗口、右键菜单快速切换系统代理/重载/退出）；优先调用系统自带 Edge/Chrome `--app` 无地址栏原生桌面窗口模式，无 Chromium 时优雅降级为默认浏览器；支持登录自启（`HKCU\...\Run`） |
| 三星球桌面 UI | 内嵌 `go:embed` Web UI，还原「纸墨朱红」Editorial Instrument 视觉与 3D 交互式三星球星域（Leapin 体验 / 净化 / 融合），支持 SSE 实时流量粒子 |
| 控制面与手机联动 | 完整实现 `/v1/*` 控制面（Bearer Token 鉴权 + 审计日志 + SSE `/v1/events`），iOS / Android 手机端可直接配对连接这台 Windows |
| 抓包与脱敏 | 记录 HTTP 与被拦截请求，自动脱敏凭据/Cookie/Token，一键导出标准 HAR 1.2 |

## 本地构建

在 macOS / Linux / Windows 上均可直接构建（仅需 Go 1.23+，无需 CGO 或网络下载依赖）：

```bash
# 构建 Windows x64 绿色压缩包 -> dist/Leapin-<版本>-Windows-x64.zip
./scripts/build-windows.sh

# 同时构建 x64 与 arm64
./scripts/build-windows.sh all

# 运行单元测试与竞态检测
(cd Windows && go test -v -race ./...)
```

## 安装与使用

### 方式一：安装包（推荐）

1. 双击运行 `Leapin-<版本>-Windows-x64-Setup.exe`（ARM64 设备选 `arm64-Setup.exe`）。
2. 如首次触发 Windows SmartScreen，点击「更多信息 → 仍要运行」。
3. 点击「是」安装到 `%LOCALAPPDATA%\Programs\Leapin`（无需管理员权限，旧版会自动覆盖升级），自动创建桌面与开始菜单快捷方式、注册到 Windows「设置 → 应用」卸载列表，并把 `leapin-cli.exe` 目录加入用户 `PATH`。
4. 卸载时可在「设置 → 应用」或开始菜单点击「卸载 Leapin」，卸载器会自动关闭系统代理并清理开机自启。

### 方式二：绿色便携包

1. 解压 `Leapin-<版本>-Windows-x64.zip` 到任意目录（例如 `C:\Program Files\Leapin\` 或用户目录）。
2. 双击 `Leapin.exe` 启动，桌面窗口会自动打开，右下角托盘出现 Leapin 图标。
3. 在「Leapin · 体验」页导入 Clash / Surge / 订阅链接并选择出站，点击右上角 **开启系统代理** 即可开始使用。
4. 如需使用命令行工具，可在 PowerShell / Windows Terminal 中运行：

```powershell
.\leapin-cli.exe run --sysproxy       # 前台运行并启用系统代理
.\leapin-cli.exe rules github.com     # 解释路由命中过程
.\leapin-cli.exe adblock doubleclick.net
.\leapin-cli.exe dns example.com
.\leapin-cli.exe import .\clash.yaml
.\leapin-cli.exe export clash
.\leapin-cli.exe proxy status
.\leapin-cli.exe device
```

## 已知限制

- 当前 Windows 版提供系统代理与本地混合端口，不含 Wintun 内核级 TUN 虚拟网卡接管；不走系统代理的 CLI / 游戏需单独指定代理端口或配合外部 `mihomo.exe`。
- 未做 EV 代码签名，首次双击 `Leapin.exe` 如触发 Windows SmartScreen 提示，点「更多信息 → 仍要运行」。
- 抓包记录明文 HTTP 与被拦截连接，暂未内置 Windows 根证书自动安装与 HTTPS MITM 解密。
