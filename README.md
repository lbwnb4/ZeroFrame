<div align="center">

# ZeroFrame（零帧远控）

**高帧率、低延迟、可全栈自托管的跨平台远程桌面软件**

[![Release](https://img.shields.io/github/v/release/lbwnb4/ZeroFrame?style=flat-square&color=0ea5e9&label=Release)](https://github.com/lbwnb4/ZeroFrame/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/lbwnb4/ZeroFrame/total?style=flat-square&color=10b981&label=Downloads)](https://github.com/lbwnb4/ZeroFrame/releases)
[![Stars](https://img.shields.io/github/stars/lbwnb4/ZeroFrame?style=flat-square&color=f59e0b)](https://github.com/lbwnb4/ZeroFrame/stargazers)
[![Platform](https://img.shields.io/badge/Platform-Windows%20%7C%20Android-6366f1?style=flat-square)](#快速下载)
[![License](https://img.shields.io/badge/License-AGPL--3.0-64748b?style=flat-square)](LICENCE)

[官网高速下载](https://rp.lbwnb450.xyz) · [核心亮点](#核心亮点) · [自研技术](#自研技术) · [系统架构](#系统架构) · [自建部署](#自建部署) · [联系作者](#联系作者)

</div>

---

## 简介

**ZeroFrame（零帧远控）** 基于开源 [RustDesk](https://github.com/rustdesk/rustdesk) 内核深度定制，面向 **Windows 与 Android** 跨平台远程办公与远程协助场景打造。

与传统远控不同，ZeroFrame 重点攻克了**物理显示器息屏断流/亮屏黑屏、校园网/移动网穿透慢、高帧率吃带宽、多人共用中继抢带宽**以及**账号撞名越权**等真实工程痛点，并配套完整的 Go 微服务、PostgreSQL 数据库与端口流量管控后台。

> **安全说明**：本开源仓库代码已完整脱敏，不含任何私有服务器 IP、公钥、签名证书或数据库凭据。

---

## 快速下载

| 版本 | 适用场景 | 官网直链（国内高速） | GitHub 镜像 |
| :--- | :--- | :--- | :--- |
| **Windows 安装版** (`ZeroFrame-install.exe`) | **推荐**：自动注册系统服务，支持 UAC 提权与锁屏界面操作 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-install.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Windows 便携版** (`ZeroFrame-portable.exe`) | 单文件绿色免安装，即开即用 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-portable.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Android 客户端** (`ZeroFrame-android.apk`) | ARM64 硬件解码，虚拟键盘 / 键位映射 / 虚拟手柄 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-android.apk) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |

---

## 核心亮点

| 维度 | 核心能力 |
| :--- | :--- |
| **息屏不断连** | 集成 Parsec 虚拟显示器（VDD）与显示拓扑原子恢复，关闭显示器照常远控，开屏不黑屏、不丢壁纸 |
| **低延迟高帧率** | Windows D3D11 / Android MediaCodec 全链路硬编硬解，支持最高 120 FPS 与静止画面自动降帧节能 |
| **智能混合连接** | 自动按 **局域网直连 → 公网 UDP P2P → QUIC/UDP 中继 → TCP 中继** 优选，开 VPN 也能自适应路由 |
| **公平中继排队** | 局域网与 P2P 直连**永不排队不限速**；中继默认 **15 路并发、单路 10 Mbps、30 分钟无操作自动让位** |
| **账号安全防越权** | 注册/登录严格分离，账号全局唯一防重名（`409`），强制安全密码，连续错密 5 次锁定 10 分钟 |
| **双端交互打磨** | 桌面端自动收起悬浮控制栏、多鼠标协同、跨端剪贴板文件粘贴；移动端增强虚拟键盘与游戏手柄 |
| **自带运营管控台** | 独立 `iptables` 端口流量计量、`tc` 带宽限速、恶意 IP 封禁、排队热调参及 GitHub 仓库数据监控 |

---

## 自研技术

下表总结了本项目在原版内核基础上重点自研与优化的底层模块：

| 技术模块 | 解决的痛点 | 实现与实测效果 | 代码位置 |
| :--- | :--- | :--- | :--- |
| **三态显示采集与拓扑恢复** | 关显示器后 DXGI 停帧、亮屏黑屏丢壁纸 | DXGI → GDI → Parsec VDD 自动容灾 + `SetDisplayConfig` 原子恢复 | [`parsec_vdd.rs`](src/platform/parsec_vdd.rs) |
| **静止降帧 + 抗丢包滤波** | 静态桌面空耗带宽、移动网偶发抖动导致糊屏 | 125ms 双采样静止降帧（低至 5 FPS）+ KCP 5 秒窗三点中位数滤波 | [`kcp_fec.rs`](src/kcp_fec.rs) |
| **毫秒级物理网卡优选** | 旧版 `SendARP` 枚举耗时 3~4s 拖垮打洞窗口 | 改用 `GetAdaptersAddresses` + `GetIfEntry2`，耗时降至 **1.7~4.3 ms** | [`connection_policy.rs`](src/connection_policy.rs) |
| **QUIC/UDP 中继与流控** | 校园网 NAT 30 秒断流、单用户占满中继带宽 | Go `quic-go` TLS 1.3 + 3 秒保活 + 单流 **10 Mbps 令牌桶限速** | [`tools/udp-relay/`](tools/udp-relay/) |
| **中继并发 FIFO 排队** | 小带宽服务器多人中继互抢、挂机空占席位 | 15 槽位公平排队 + 客户端实时位次弹窗 + **30 分钟无操作双端自动回收** | [`relay_queue.go`](tools/remoteplay-directory/relay_queue.go) |
| **全链路端口与运营监控** | 看不到各端口流量、在线设备与 GitHub 增长 | `iptables` 独立统计链 + `tc` HTB 限速 + PostgreSQL 3NF + GitHub API | [`tools/zeroframe-monitor/`](tools/zeroframe-monitor/) |

<details>
<summary><b>展开查看：连接优先级与排队流转细节</b></summary>

1. **同一局域网**：优先 `LAN KCP/UDP 直连` → `TCP 直连`（确认直连后自动归还中继名额，0 服务器流量）。
2. **跨公网**：并行执行公网 UDP P2P 打洞与 QUIC 中继预协商；打洞成功走 `UDP P2P 直连`（0 中继流量），对称 NAT 受限时走 `QUIC/UDP 中继` → `TCP 中继` 兜底。
3. **中继席位规则**：默认最多 15 路并发、单路最高 10 Mbps；满载时自动进入 FIFO 队列并每 3 秒轮询晋级；客户端与服务端双重监测键鼠/触控活跃时间，满 30 分钟无操作或主动断开后立即释放席位给下一位；支持后台配置 VIP 免排队白名单。

</details>

---

## 系统架构

```mermaid
flowchart LR
    subgraph Client["客户端（Flutter + Rust）"]
        W["Windows x64"]
        A["Android ARM64"]
    end

    subgraph Net["传输层"]
        D["LAN / UDP P2P 直连\n（不排队 · 不限速）"]
        R["QUIC / TCP 中继\n（15 并发 · 10 Mbps · 30m 闲置让位）"]
    end

    subgraph Srv["自建服务端（Go + PostgreSQL 16）"]
        Dir["remoteplay-directory\n账号认证 · 心跳 · 排队调度"]
        Udp["zeroframe-udp-relay\nQUIC 转发 · 令牌桶流控"]
        Mon["zeroframe-monitor\n端口流量 · IP 封禁 · GitHub 监控"]
        PG[("zeroframe_db\n5 表 × 5 字段 (3NF)")]
    end

    W & A --> D & R
    W & A <--> Dir
    R <--> Udp
    Dir & Mon --> PG
    Mon <--> Dir
```

---

## 自建部署

### 1. 构建时注入自建服务器地址

无需硬编码修改源码，构建时通过环境变量传入即可：

```bash
# Rust 核心（Windows / Android 原生库）
export ZEROFRAME_RENDEZVOUS_SERVER="your-server.example.com:21116"
export ZEROFRAME_RELAY_SERVER="your-server.example.com:21117"
export ZEROFRAME_SERVER_KEY="YOUR_HBBS_PUBLIC_KEY"

# Flutter 客户端
flutter build windows --release \
  --dart-define=ZEROFRAME_RENDEZVOUS_SERVER=your-server.example.com:21116 \
  --dart-define=ZEROFRAME_DIRECTORY_SERVER=http://your-server.example.com \
  --dart-define=ZEROFRAME_DIRECTORY_API=http://your-server.example.com:21114
```

<details>
<summary><b>展开查看：配套服务端目录与 Android 签名说明</b></summary>

| 目录 | 作用 |
| :--- | :--- |
| [`tools/zeroframe-db/`](tools/zeroframe-db/) | 独立 PostgreSQL 16 容器部署脚本（`users` / `devices` / `device_configs` / `remote_sessions` / `device_logs`） |
| [`tools/remoteplay-directory/`](tools/remoteplay-directory/) | Go 账号防重名目录服务、设备心跳与 15 路中继排队调度 |
| [`tools/udp-relay/`](tools/udp-relay/) | Go QUIC/UDP 中继（默认 `-max-mbps 10` 单流限速） |
| [`tools/zeroframe-monitor/`](tools/zeroframe-monitor/) | 端口流量监控、防火墙管控、排队热配置与 GitHub 统计后台 |

**Android 发布签名**：在本地新建 `flutter/android/key.properties`（已被 `.gitignore` 忽略，切勿提交）：
```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=YOUR_KEY_ALIAS
storeFile=/path/to/your-release-key.jks
```

</details>

---

## 开源协议

本项目基于 [RustDesk](https://github.com/rustdesk/rustdesk) 二次开发，遵循 **AGPL-3.0** 协议开源，详见 [`LICENCE`](LICENCE)。

---

## 联系作者

欢迎提交 [Issue](https://github.com/lbwnb4/ZeroFrame/issues) / Pull Request，或通过以下方式交流反馈：

- **邮箱**：`lbwnb450@163.com`
- **官网**：https://rp.lbwnb450.xyz
- **仓库**：https://github.com/lbwnb4/ZeroFrame

> 如果 ZeroFrame 对你有帮助，欢迎点一个 ⭐ **Star** 支持项目持续更新！
