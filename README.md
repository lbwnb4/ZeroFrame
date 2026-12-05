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

与传统远程桌面工具不同，ZeroFrame 重点解决了**物理显示器息屏断流/亮屏黑屏、跨网络 NAT 建连慢、高帧率带宽占用高、多人共用中继带宽竞争**以及**多端账号唯一性校验**等工程问题，并配套完整的 Go 服务端组件、PostgreSQL 数据库与端口流量监控后台。

> **开源说明**：本公开仓库源码已完整脱敏，不含任何私有服务器地址、公钥、签名证书或数据库凭据。

---

## 快速下载

| 版本 | 适用场景 | 官网直链（国内高速） | GitHub 镜像 |
| :--- | :--- | :--- | :--- |
| **Windows 安装版** (`ZeroFrame-install.exe`) | **推荐**：自动注册系统服务，支持管理员确认窗口（UAC）与锁屏界面操作 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-install.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Windows 便携版** (`ZeroFrame-portable.exe`) | 单文件绿色免安装，即开即用 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-portable.exe) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |
| **Android 客户端** (`ZeroFrame-android.apk`) | ARM64 硬件解码，支持虚拟键盘、键位映射与虚拟手柄 | [立即下载](https://rp.lbwnb450.xyz/downloads/ZeroFrame-android.apk) | [Releases](https://github.com/lbwnb4/ZeroFrame/releases/latest) |

---

## 核心亮点

| 维度 | 核心能力 |
| :--- | :--- |
| **息屏与虚拟多屏** | 集成 Parsec 虚拟显示器（VDD）与拓扑原子恢复：息屏不断连、开屏不黑屏，单显示器可一键多开最多 4 块 1080p 扩展虚拟屏，断连自动清理 |
| **一键隐私屏** | 基于 Windows `WDA_EXCLUDEFROMCAPTURE` 采集排除机制，被控端黑屏防旁观并锁定本地键鼠，主控端画面正常操作，断连或 `Ctrl+Alt+Del` 自动恢复 |
| **多屏全览与切换** | 支持被控端多块物理屏与虚拟屏自由切换，Windows 与 Android 均支持「全部屏幕」并排全览 |
| **低延迟高帧率** | Windows D3D11 / Android MediaCodec 全链路硬件编解码，支持最高 120 FPS 与静止画面自动降帧节能 |
| **智能混合连接** | 自动按 **局域网直连 → 公网 UDP P2P → QUIC/UDP 中继 → TCP 中继** 优选，多网卡环境自适应物理路由 |
| **公平中继排队** | 局域网与 P2P 直连**不排队不限速**；中继默认 **15 路并发、单路 10 Mbps、30 分钟无操作自动让位** |
| **账号唯一性保护** | 注册与登录严格分离，账号全局唯一防重名（`409`），强制密码复杂度校验，连续错密 5 次临时锁定 10 分钟 |
| **无线高刷副屏** | 一键将闲置手机、平板或笔记本变为最高 120Hz 无线扩展副屏，自动按设备物理比例匹配虚拟显示器分辨率与刷新率 |
| **智能盯屏看守** | 内置纯自研 **高清分块 RGB 微变识别引擎**（支持 PR 细进度条、红绿变色、Codex 小字微变、飘雪粒子形态过滤、闪烁光标周期抑制与动态背景自学习）与**单窗口 DWM 独立采帧**，断开远控后直推 PC / 手机系统通知 |
| **双端交互优化** | 桌面端自动收起悬浮控制栏、多鼠标协同、跨端剪贴板文件粘贴；移动端增强虚拟键盘、游戏手柄与按需后台保活 |
| **运营监控后台** | 基于 `iptables` 统计链实现按端口流量计量、`tc` 带宽限速、异常连接访问控制、排队热调参及仓库统计 |

---

## 自研技术

下表总结了本项目在原版内核基础上重点自研与优化的底层模块：

| 技术模块 | 解决的痛点 | 实现与实测效果 | 代码位置 |
| :--- | :--- | :--- | :--- |
| **三态显示采集与拓扑恢复** | 关显示器后 DXGI 停帧、亮屏黑屏丢壁纸 | DXGI → GDI → Parsec VDD 自动切换 + `SetDisplayConfig` 原子恢复 | [`parsec_vdd.rs`](src/platform/parsec_vdd.rs) |
| **静止降帧 + 抗丢包滤波** | 静态桌面空耗带宽、移动网偶发抖动导致糊屏 | 125ms 双采样静止降帧（低至 5 FPS）+ KCP 5 秒窗三点中位数滤波 | [`kcp_fec.rs`](src/kcp_fec.rs) |
| **毫秒级物理网卡优选** | 旧版 `SendARP` 枚举耗时 3~4s 影响建连窗口 | 改用 `GetAdaptersAddresses` + `GetIfEntry2`，耗时降至 **1.7~4.3 ms** | [`connection_policy.rs`](src/connection_policy.rs) |
| **QUIC/UDP 中继与流控** | 复杂 NAT 环境连接中断、单会话占满带宽 | Go `quic-go` TLS 1.3 + 3 秒保活 + 单流 **10 Mbps 令牌桶限速** | [`tools/udp-relay/`](tools/udp-relay/) |
| **中继并发 FIFO 排队** | 小带宽服务器多人中继争抢、挂机空占席位 | 15 槽位公平排队 + 客户端实时位次弹窗 + **30 分钟无操作双端自动回收** | [`relay_queue.go`](tools/remoteplay-directory/relay_queue.go) |
| **全链路端口与运营监控** | 缺乏端口级流量、在线设备与下载数据观测 | `iptables` 独立统计链 + `tc` HTB 限速 + PostgreSQL 3NF + 仓库统计面板 | [`tools/zeroframe-monitor/`](tools/zeroframe-monitor/) |

<details>
<summary><b>展开查看：连接优先级与排队流转细节</b></summary>

1. **同一局域网**：优先 `LAN KCP/UDP 直连` → `TCP 直连`（确认直连后自动归还中继名额，不消耗中继流量）。
2. **跨公网**：并行执行公网 UDP P2P 直连协商与 QUIC 中继准备；直连成功走 `UDP P2P`（不消耗中继流量），对称 NAT 受限时走 `QUIC/UDP 中继` → `TCP 中继` 兜底。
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
        Mon["zeroframe-monitor\n端口流量 · 访问控制 · 仓库统计"]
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
| [`tools/remoteplay-directory/`](tools/remoteplay-directory/) | Go 账号唯一性目录服务、设备心跳与 15 路中继排队调度 |
| [`tools/udp-relay/`](tools/udp-relay/) | Go QUIC/UDP 中继（默认 `-max-mbps 10` 单流限速） |
| [`tools/zeroframe-monitor/`](tools/zeroframe-monitor/) | 端口流量监控、访问策略管理、排队热配置与统计后台 |

**Android 发布签名**：在本地新建 `flutter/android/key.properties`（已被 `.gitignore` 忽略，切勿提交）：
```properties
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
keyAlias=YOUR_KEY_ALIAS
storeFile=/path/to/your-release-key.jks
```

</details>

---

## 更新日志与路线图

### v1.3.1（当前版本）
- **Android 后台保活与切回无感恢复**：新增轻量级 `KeepAliveService` 前台保活服务（`specialUse` 类型静音常驻通知，远控期间自动持有 Wi-Fi 低延迟锁与部分唤醒锁），防止小米/澎湃等系统切回桌面几十秒后内核冻结导致远控断连或漏收盯屏提醒；并在手机端设置页新增「后台保活与电池白名单」一键入口。
- **修复直连硬解切回前台黑屏与通知弹窗异常**：修复 Android `SurfaceView` 直连硬解（`_remoteDecodeTexture == -2`）回到前台未主动请求关键帧的问题，并将前台提醒横幅切换至稳定的 `Get.snackbar`。

### v1.3.0
- **智能盯屏看守 · PC / 手机原生系统通知直推**：面向挂机、跑模型训练、编译与视频渲染等无人值守场景，支持「画面静止超时」「画面变动」「Windows 进程结束」三种触发规则；被控端在断开远控后继续低开销后台巡检，触发后通过同账户安全通道直接弹出 **Windows 10/11 系统通知** 与 **Android 状态栏横幅通知**（免配置邮件或第三方服务），点击通知即可一键回连处理。

### v1.2.0
- **一键 120Hz 无线扩展副屏模式（跨公网可用）**：在 Windows 控制中心与 Android 悬浮球新增「一键变身 120Hz 无线副屏」入口——自动识别手机 / 平板 / 副电脑的真实屏幕比例与物理像素，通过 Parsec VDD 创建精确匹配分辨率的 120Hz 扩展虚拟屏，自动切换至无黑边全屏副屏画面，主机鼠标可直接从主屏滑入副屏，一键退出或断连后自动回收虚拟显示器。

### v1.1.1
- **修复亮屏间歇性黑屏**：优化熄屏虚拟显示器触发策略，在 GDI 像素变化检测后增加 DXGI 帧复查，并在已存在多开虚拟屏或采集虚拟屏时跳过熄屏接管，消除正常亮屏下的误切闪屏。
- **修复多屏与虚拟屏切换**：桌面端控制中心与 Android 悬浮球统一通过 `openMonitorInTheSameTab` 同步更新渲染纹理与当前屏幕索引，实时刷新多屏列表并按主坐标 `(0, 0)` 准确识别主屏。
- **统一版本号与升级体验**：产品展示版本、Windows 安装包元信息、注册表版本号与 Android `versionName` 全部对齐 GitHub Release 版本（`1.1.1`），并兼容浏览器重复下载重命名（如 `ZeroFrame-v1.1.1-install (1).exe`）自动拉起安装向导。

### v1.1.0
- **单显示器多开虚拟屏**：基于内置 Parsec VDD 驱动，主控端控制中心/悬浮球支持一键新增最多 4 块 1080p 扩展虚拟显示器，支持逐块移除或一键清理，远控断开自动回收。
- **一键隐私屏（Privacy Mode）**：Windows 与 Android 主控端新增「隐私屏」一键开关，开启后被控端本地黑屏防旁观并锁定本地键鼠，断连自动恢复。
- **多屏体验升级**：修复 Android 悬浮球在多显示器主机下未展示切屏按钮的问题，双端新增「全部屏幕」并排全览切换。

### v1.0.2
- 新增 15 路并发中继 FIFO 公平排队、单路 10 Mbps 令牌桶限速与 30 分钟无操作自动让位；局域网与 P2P 直连永不排队不限速。
- 新增账号注册与登录分离机制、全局唯一防重名校验与连续错密锁定保护。
- 新增全栈端口流量监控与运营后台（`tools/zeroframe-monitor/`）。

### 后续平台规划（Roadmap）
- **Linux 客户端（`.deb` / `.AppImage`）**：计划开放跨平台连接策略至 Linux，完善 X11 / Wayland 采集与包分发。
- **macOS 客户端（`.dmg`）**：计划适配 Apple Silicon 与 Intel 双架构及 VideoToolbox 硬件编解码。
- **鸿蒙（HarmonyOS NEXT）**：鸿蒙 4.x 及以下可直接使用现有 Android APK；纯血鸿蒙（`.hap`）计划作为后续长期规划优先推进主控端适配。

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
