<div align="center">

```text
 ███████╗███████╗██████╗  ██████╗ ███████╗██████╗  █████╗ ███╗   ███╗███████╗
 ╚══███╔╝██╔════╝██╔══██╗██╔═══██╗██╔════╝██╔══██╗██╔══██╗████╗ ████║██╔════╝
   ███╔╝ █████╗  ██████╔╝██║   ██║█████╗  ██████╔╝███████║██╔████╔██║█████╗
  ███╔╝  ██╔══╝  ██╔══██╗██║   ██║██╔══╝  ██╔══██╗██╔══██║██║╚██╔╝██║██╔══╝
 ███████╗███████╗██║  ██║╚██████╔╝██║     ██║  ██║██║  ██║██║ ╚═╝ ██║███████╗
 ╚══════╝╚══════╝╚═╝  ╚═╝ ╚═════╝ ╚═╝     ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝     ╚═╝╚══════╝
                 零帧远控 · Zero-Latency Cross-Platform Remote Desktop
```

[![Release](https://img.shields.io/github/v/release/lbwnb4/ZeroFrame?style=flat-square&color=38bdf8&label=Release)](https://github.com/lbwnb4/ZeroFrame/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/lbwnb4/ZeroFrame/total?style=flat-square&color=34d399&label=GitHub%20Downloads)](https://github.com/lbwnb4/ZeroFrame/releases)
[![Stars](https://img.shields.io/github/stars/lbwnb4/ZeroFrame?style=flat-square&color=fbbf24)](https://github.com/lbwnb4/ZeroFrame/stargazers)
[![License](https://img.shields.io/badge/License-AGPL--3.0-a78bfa?style=flat-square)](LICENCE)
[![Stack](https://img.shields.io/badge/Stack-Rust%20%7C%20Flutter%20%7C%20Go%20%7C%20PostgreSQL%2016-1e293b?style=flat-square)](#architecture)

**面向 Windows & Android 的高帧率、低延迟、可全栈自托管远程桌面系统**  
息屏不断连 · 硬件编解码 · QUIC/P2P 混合穿透 · 15 路并发中继智能排队 · 全链路端口流量管控

[官网高速下载](https://rp.lbwnb450.xyz) · [GitHub Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) · [架构与自研技术](#core-tech) · [自建部署指南](#self-host) · [联系作者](#contact)

</div>

---

## 0x00 // 为什么造 ZeroFrame？

常规商用远控要么对高帧率与弱网传输层层限速，要么在**物理显示器关闭（息屏/无头主机）**时直接黑屏断流、在 **UAC 管理员提权弹窗 / 锁屏界面**下失去响应，亦或是缺乏可控的**中继并发排队与端口流量治理**能力。

**ZeroFrame（零帧远控）** 基于开源 [RustDesk](https://github.com/rustdesk/rustdesk) 内核深度演进，采用 **Rust（音视频与传输引擎）+ Flutter（双端交互）+ Go（目录 / QUIC 中继 / 端口管控监控）+ PostgreSQL 16（3NF 业务与审计持久化）** 四层解耦架构，面向真实跨网远控与中小团队自托管场景打造了一套工程级闭环方案。

> **开源安全声明**：本公开源码仓库已彻底脱敏，**不包含任何私有服务器 IP、公钥、签名证书或数据库凭据**，所有服务端地址均支持构建时环境变量无侵入注入。

---

## 0x01 // 获取客户端（开箱即用）

| 平台与版本 | 推荐场景 | 官网高速直链 | GitHub 备用镜像 |
| :--- | :--- | :--- | :--- |
| **Windows 标准安装版** (`ZeroFrame-install.exe`) | **推荐**：自动注册 LocalSystem 服务，支持 UAC 提权与锁屏界面操作 | [官网直链下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-install.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Windows 绿色便携版** (`ZeroFrame-portable.exe`) | 单文件免安装，U 盘携带或临时主控即开即用 | [官网直链下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-portable.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Android 安卓版** (`ZeroFrame-android.apk`) | ARM64 MediaCodec 硬解，虚拟键盘 / 键位映射 / 虚拟手柄 | [官网直链下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-android.apk) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |

---

<a id="architecture"></a>
## 0x02 // 系统全景架构

```mermaid
flowchart TB
    subgraph Client["客户端双端（Flutter UI + Rust Core）"]
        Win["Windows x64 客户端\nDXGI / GDI / Parsec VDD · LocalSystem 服务\n全屏自动收起控制栏 · 多鼠标协同 · 文件粘贴"]
        And["Android ARM64 客户端\nMediaCodec 硬解 · 物理网卡绕过 VPN\n增强虚拟键盘 · 键位映射 · 虚拟手柄"]
    end

    subgraph Transport["混合网络传输层（零排队直连 + 公平排队中继）"]
        LAN["① LAN 局域网直连\n毫秒级物理网卡优选 · 0 服务器流量"]
        P2P["② 公网 UDP P2P 穿透\nKCP + FEC 5s窗中位数滤波 · 0 中继流量"]
        Relay["③ 自建 QUIC/UDP & TCP 中继\n15 路并发 FIFO 排队 · 单路 10 Mbps 令牌桶 · 30min 闲置让位"]
    end

    subgraph Server["Go 微服务与可观测性底座"]
        Dir["remoteplay-directory (Go)\n唯一账号注册/防爆破 · 设备心跳 · 中继排队调度"]
        UdpR["zeroframe-udp-relay (Go)\nQUIC TLS1.3 转发 · 3s 保活 · 单流 10 Mbps 限速"]
        Mon["zeroframe-monitor (Go)\niptables 端口流量计量 · tc 限速 · IP 封禁 · GitHub 监控"]
        PG[("PostgreSQL 16 (3NF)\nusers / devices / device_configs\nremote_sessions / device_logs")]
    end

    Win & And --> LAN & P2P & Relay
    Win & And <--> Dir
    Relay <--> UdpR
    Dir --> PG
    Mon --> PG
    Mon <--> Dir
```

---

<a id="core-tech"></a>
## 0x03 // 设计亮点与自研核心技术

### 1. 息屏 / 无显示器三态采集与拓扑原子恢复引擎（`src/platform/parsec_vdd.rs`）
- **痛点**：Windows 物理显示器关闭（EDID 断开）时，传统 DXGI Desktop Duplication 立即停止出帧，强行切虚拟屏又容易导致重新开屏后黑屏、窗口乱飘或壁纸丢失。
- **自研方案**：
  - 实现 **DXGI → GDI → Parsec VDD** 无缝三态容灾采集：DXGI 连续 750 ms 无帧自动切换同屏 GDI 或激活虚拟显示器；
  - 引入基于 Win32 `QueryDisplayConfig` / `SetDisplayConfig` 的**显示拓扑快照与原子恢复机制**，并配合 `QDC_ALL_PATHS` HPD 热插拔检测 + `ES_DISPLAY_REQUIRED` / `SC_MONITORPOWER` 唤醒链路，做到**息屏不断连、开屏不黑屏、不丢壁纸与桌面图标布局**。

### 2. 125ms 双采样静止降帧 + KCP 5 秒窗中位数抗丢包滤波（`src/kcp_fec.rs` / `src/server/video_qos.rs`）
- **静态桌面节能**：采集前执行 125 ms 双采样帧差去重，桌面静止时平滑降至 5 FPS 低频保活，大幅削减无意义的重复编码与公网流量；检测到画面活动瞬间拉满至目标高帧率（60 / 90 / 120 FPS）。
- **弱网防抖动**：针对 4G/5G 与校园网偶发丢包尖峰，在 KCP + FEC 引擎内自研 **5 秒滑动窗口 + 三点中位数滤波器（Median-of-3 Filter）**，剔除孤立网络毛刺，避免瞬时误判导致画质剧烈闪烁。

### 3. 毫秒级物理网卡枚举 + QUIC/UDP 混合中继穿透（`tools/udp-relay/` / `src/relay_transport.rs`）
- **Windows 网卡加速**：摒弃旧版依赖 `SendARP`（实测耗时 3.2~4.2s）的网卡枚举方式，改用 `GetAdaptersAddresses` + `GetIfEntry2` 直接筛选物理网卡，将建连前探测压缩至 **1.7~4.3 ms**。
- **Android VPN 路由自适应**：`PhysicalNetwork.kt` 并发监听物理网卡与 VPN 状态，先探活物理直连通道，遇系统策略拦截（`EPERM`）立即回退默认路由，彻底解决开 VPN 断联问题。
- **自研 QUIC 中继（`zeroframe-udp-relay`）**：基于 Go `quic-go` + TLS 1.3 与 Ed25519 公钥固定校验，内置 **3 秒 QUIC Keepalive** 解决校园网 NAT 30 秒超时断连，内置单流 **10 Mbps 令牌桶平滑流控**。

### 4. 15 路并发中继公平排队 & 30 分钟无操作自动让位（`tools/remoteplay-directory/relay_queue.go`）
- **直连零干扰**：局域网（LAN）与公网 UDP P2P 直连一旦确认建立，客户端立即归还中继席位，**永远不排队、不限速**。
- **中继公平调度**：
  - 默认允许 **15 台设备**同时通过中继服务器转发，单路最高 **10 Mbps**；
  - 席位满载时自动进入 **FIFO 公平队列**，客户端弹出实时排队进度（当前排位、前方人数、预计等待时间），每 3 秒自动探测晋级，前一位断开瞬间无缝接入；
  - **防挂机白烧流量双保险**：客户端实时追踪键鼠/触控操作并每 20 秒上报闲置时长，**连续 30 分钟无操作**（或异常断网超过 90 秒失联）即自动断开并回收席位给队首下一位；
  - 支持后台热更新并发数、单路 Mbps、闲置时长、VIP 免排队白名单及一键强制释放席位。

### 5. 账号全局唯一防撞名 & 防暴力破解保护（`tools/remoteplay-directory/`）
- 注册（`POST /api/rp/register`）与登录（`POST /api/rp/login`）接口严格分离，禁止登录时静默建号；
- 账号名忽略大小写进行内存 + PostgreSQL `users` 表双重查重，重名严格返回 **`409 Conflict`**，数据库 `ON CONFLICT` 永不覆盖原密码哈希；
- 强制 3~32 位账号名与 ≥ 6 位独立密码（不可与账号同名）；
- 内置 **IP + 账号双维度防爆破锁死**：连续输错 5 次自动锁定 10 分钟（`429 Too Many Requests`），彻底防止他人撞名或猜密登录并远控你的主机。

### 6. 极客双端交互细节打磨
- **Windows 桌面端**：
  - 安装版自动注册 `LocalSystem` 系统服务，完整掌控 **UAC 提权弹窗与系统锁屏密码界面**；
  - 全屏悬浮控制栏默认顶部居中、可水平拖拽且无操作自动折叠为 11px 极简手柄，绝不遮挡浏览器右上角按钮；
  - 移除多鼠标互斥锁定延迟实现多设备丝滑协同；修复跨端（被控端 → 主控端）剪贴板文件直接复制粘贴。
- **Android 移动端**：
  - 升级全功能虚拟键盘：支持长按连发、顶部/底部停靠、三档透明度调节、实时输入预览与可见中文候选输入条；
  - 内置游戏键位映射与虚拟手柄。

### 7. 全栈端口管控 & GitHub 运营监控后台（`tools/zeroframe-monitor/`）
- 轻量单文件 Go 监控服务（仅 ~12 MB 内存），零外部 CDN 依赖内置暗色极客 Web 看板：
  - **独立 `iptables` 链按端口精确计量**：实时监控 `21114~21117` 入站/出站吞吐速率、今日流量、历史累计与 5 秒采样双曲线趋势图；
  - **安全端口治理**：支持单端口放行/拦截、`tc` HTB 中继带宽上限、活跃连接 IP 监控与一键端口级 IP 封禁（代码白名单严格隔离，绝不触碰 SSH 22 或其他业务端口）；
  - **业务数据与 GitHub 监控**：直连 PostgreSQL 16 五表×五字段 3NF 数据库统计用户/设备/会话/日志，并同步监控 GitHub 仓库 **Stars、14~30 天 Views 访客、Clones 克隆量、引流来源及 Release 精细下载统计**。

---

<a id="self-host"></a>
## 0x04 // 自建部署与构建注入指南

### 1. 构建注入你自己的服务器地址（零源码修改）

**Rust 核心（Windows / Android 原生库）**：
```bash
export ZEROFRAME_RENDEZVOUS_SERVER="your-server.example.com:21116"
export ZEROFRAME_RELAY_SERVER="your-server.example.com:21117"
export ZEROFRAME_SERVER_KEY="YOUR_HBBS_PUBLIC_KEY"
```

**Flutter 客户端（Windows / Android）**：
```bash
flutter build windows --release \
  --dart-define=ZEROFRAME_RENDEZVOUS_SERVER=your-server.example.com:21116 \
  --dart-define=ZEROFRAME_DIRECTORY_SERVER=http://your-server.example.com \
  --dart-define=ZEROFRAME_DIRECTORY_API=http://your-server.example.com:21114
```

> 对应配置入口：[`src/connection_policy.rs`](src/connection_policy.rs)、[`flutter/lib/consts.dart`](flutter/lib/consts.dart)、[`flutter/lib/common/remoteplay_directory.dart`](flutter/lib/common/remoteplay_directory.dart)、[`flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/PhysicalNetwork.kt`](flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/PhysicalNetwork.kt)。

### 2. 部署配套 Go 服务端组件（`tools/`）

| 组件目录 | 说明 | 启动方式 |
| :--- | :--- | :--- |
| [`tools/zeroframe-db/`](tools/zeroframe-db/) | 独立 PostgreSQL 16（5 表 × 5 字段 3NF） | 修改 `.env.example` 为 `.env` 后运行 `bash deploy.sh` |
| [`tools/remoteplay-directory/`](tools/remoteplay-directory/) | 账号防重名目录服务 + 15 路中继排队调度 | `go build` 后配置 `ZEROFRAME_PG_DSN` 与 `ZEROFRAME_ADMIN_SECRET` |
| [`tools/udp-relay/`](tools/udp-relay/) | QUIC/UDP 中继（默认 `-max-mbps 10` 单流限速） | 配合 `zeroframe-udp-relay.service` 运行 |
| [`tools/zeroframe-monitor/`](tools/zeroframe-monitor/) | 端口管控、中继排队后台与 GitHub 运营看板 | 设置 `ZEROFRAME_ADMIN_PASSWORD`、`ZEROFRAME_PG_DSN` 等环境变量启动 |

### 3. Android 发布签名
在本地新建 `flutter/android/key.properties`（已加入 `.gitignore`，切勿提交）：
```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=YOUR_KEY_ALIAS
storeFile=/path/to/your-release-key.jks
```

---

## 0x05 // 开源协议

本项目基于开源 [RustDesk](https://github.com/rustdesk/rustdesk) 深度定制开发，严格遵循 **GNU Affero General Public License v3.0 (AGPL-3.0)** 协议开源，详见 [`LICENCE`](LICENCE)。

---

<a id="contact"></a>
## 0x06 // 联系作者 & 社区交流

欢迎提交 Issue / PR 共同改进 ZeroFrame，或通过以下方式直接联系我：

- **作者邮箱**：`lbwnb450@163.com`
- **官网下载**：https://rp.lbwnb450.xyz
- **GitHub 仓库**：https://github.com/lbwnb4/ZeroFrame

> 如果这个项目帮到了你，欢迎点一个免费的 ⭐ **Star** 支持持续迭代！
