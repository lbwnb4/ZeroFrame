# 零帧远控（ZeroFrame）

基于开源 [RustDesk](https://github.com/rustdesk/rustdesk) 深度定制的高帧率、低延迟远程桌面客户端与自建服务端组件（支持 **Windows** 与 **Android**）。

> 本仓库为**开源脱敏版本**，不包含任何私有服务器 IP、公钥、密钥、数据库凭据或已打包成品二进制文件。部署前请配置你自己的中继与目录服务器。

## 核心特性

- **关屏 / 无显示器稳定远控**：集成 Parsec 虚拟显示器（VDD）与智能显示拓扑保护，息屏不断连、不丢壁纸，重新亮屏自动恢复物理显示器。
- **高帧率低延迟传输**：支持硬解/硬编、KCP + FEC 抗丢包优化、QUIC UDP 中继与 NAT P2P 穿透。
- **桌面端交互优化**：
  - 全屏悬浮控制栏自动折叠与可拖拽，不遮挡浏览器窗口按钮；
  - Windows 系统服务（LocalSystem）支持 UAC 提权界面与锁屏密码界面操作；
  - 支持多鼠标协同控制与主/被控端跨端剪贴板文件复制粘贴。
- **Android 移动端体验**：支持虚拟键盘（长按连发、顶部/底部停靠、透明度调节、中文输入预览）、键位映射与虚拟手柄。
- **配套自建服务端组件（`tools/`）**：
  - `tools/remoteplay-directory/`：轻量 Go 账号与同账号跨外网设备目录服务；
  - `tools/udp-relay/`：QUIC / UDP 中继与打洞服务；
  - `tools/zeroframe-db/`：独立 PostgreSQL 16 数据库 Docker Compose 部署脚本。

## 配置你自己的服务器（构建时注入）

所有内置服务器地址均已脱敏，构建客户端时可通过环境变量注入你的自建服务器，无需硬编码提交到 Git：

### 1. Rust 核心（Windows / Android 原生库）

```bash
export ZEROFRAME_RENDEZVOUS_SERVER="your-server.example.com:21116"
export ZEROFRAME_RELAY_SERVER="your-server.example.com:21117"
export ZEROFRAME_SERVER_KEY="YOUR_HBBS_PUBLIC_KEY"
```

对应源码位置：[`src/connection_policy.rs`](src/connection_policy.rs)

### 2. Flutter 客户端（Desktop / Android）

```bash
flutter build windows --release \
  --dart-define=ZEROFRAME_RENDEZVOUS_SERVER=your-server.example.com:21116 \
  --dart-define=ZEROFRAME_DIRECTORY_SERVER=http://your-server.example.com \
  --dart-define=ZEROFRAME_DIRECTORY_API=http://your-server.example.com:21114
```

对应源码位置：
- [`flutter/lib/consts.dart`](flutter/lib/consts.dart)
- [`flutter/lib/common/remoteplay_directory.dart`](flutter/lib/common/remoteplay_directory.dart)
- [`flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/PhysicalNetwork.kt`](flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/PhysicalNetwork.kt)（可将 `probeHost` 改为你的服务器域名或公网 IP）

### 3. Android 发布签名

在本地新建 `flutter/android/key.properties`（已被 `.gitignore` 忽略，请勿提交）：

```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=YOUR_KEY_ALIAS
storeFile=/path/to/your-release-key.jks
```

## 开源协议

本项目基于 [RustDesk](https://github.com/rustdesk/rustdesk) 二次开发，遵循原项目 **AGPL-3.0** 协议，详见 [`LICENCE`](LICENCE)。
