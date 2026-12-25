<div align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="WLP MenuBar macOS 菜单栏聚合管理工具图标" />
  <h1>WLP MenuBar</h1>
  <p><strong>轻量、开源、原生 Swift 打造的 macOS 菜单栏聚合管理工具（支持 macOS 13 – macOS 27+）</strong></p>
  <p><em>A Free, Open-Source, Native Swift macOS Menu Bar Manager &amp; Aggregator — Alternative to Bartender, Ice &amp; iBar</em></p>
  <p>告别 MacBook 刘海屏遮挡与顶部菜单栏杂乱 · 悬浮聚合栏 · 悬停秒出 · 0.0% 静默待机 CPU · 100% 本地离线 · 永久免费无广告</p>

  <p>
    <a href="https://github.com/wanglipingep/WLP-MenuBar/releases/latest">
      <img src="https://img.shields.io/github/v/release/wanglipingep/WLP-MenuBar?color=7c3aed&label=Download%20DMG&style=for-the-badge" alt="Latest Release Download DMG" />
    </a>
    <a href="https://wanglp.cn:8081/wlp-menubar/">
      <img src="https://img.shields.io/badge/Live%20Demo-%E5%AE%98%E7%BD%91%E4%BA%A4%E4%BA%92%E6%BC%94%E7%A4%BA-1faf5a?style=for-the-badge" alt="官网在线交互演示" />
    </a>
    <img src="https://img.shields.io/badge/macOS-13.0%20--%2027+-000000?style=for-the-badge&logo=apple" alt="macOS 13 to 27+" />
    <img src="https://img.shields.io/badge/Idle%20CPU-0.0%25-10b981?style=for-the-badge" alt="0.0% Idle CPU" />
    <img src="https://img.shields.io/badge/Swift-AppKit%20%2B%20SwiftUI-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Native Swift AppKit SwiftUI" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-MIT-22c55e?style=for-the-badge" alt="MIT License" />
    </a>
  </p>

  <p>
    <a href="https://github.com/wanglipingep/WLP-MenuBar/stargazers">
      <img src="https://img.shields.io/github/stars/wanglipingep/WLP-MenuBar?style=flat-square&color=f59e0b" alt="GitHub Stars" />
    </a>
    <a href="https://github.com/wanglipingep/WLP-MenuBar/releases">
      <img src="https://img.shields.io/github/downloads/wanglipingep/WLP-MenuBar/total?style=flat-square&color=6366f1" alt="GitHub Downloads" />
    </a>
    <a href="https://github.com/wanglipingep/WLP-MenuBar/issues">
      <img src="https://img.shields.io/github/issues/wanglipingep/WLP-MenuBar?style=flat-square" alt="GitHub Issues" />
    </a>
  </p>

  <p>
    <a href="https://wanglp.cn:8081/wlp-menubar/">🌐 官网与在线悬停交互演示</a> ·
    <a href="#-为什么选择-wlp-menubar">🆚 同类工具对比</a> ·
    <a href="#-界面预览">✨ 界面预览</a> ·
    <a href="#-核心功能亮点">🚀 核心亮点</a> ·
    <a href="#-下载与安装">📦 下载安装</a> ·
    <a href="#-常见问题-faq">❓ 常见问题</a> ·
    <a href="#-overview-english">🌐 English</a>
  </p>
</div>

---

## 💡 简介

**WLP MenuBar** 是一款 100% 使用原生 **Swift（AppKit + SwiftUI）** 开发的 **macOS 菜单栏图标隐藏与聚合管理工具**，完整适配 **macOS 13 Ventura 到 macOS 26 Tahoe** 及 **MacBook Pro 刘海屏（Notch）** 与多显示器环境。

把顶部菜单栏塞不下的第三方图标干净折叠，统一收进菜单栏正下方的**悬浮磨砂聚合条**中——**没广告、不联网、不传云端、永久 MIT 开源免费**，可作为 **iBar（聚合模式）、Bartender、Ice、Hidden Bar** 的轻量化原生开源替代方案。

> 👉 想先体验悬浮聚合栏的丝滑展开与固定效果？可直接访问官网在线交互演示：[**wanglp.cn:8081/wlp-menubar/**](https://wanglp.cn:8081/wlp-menubar/)

---

## 🆚 为什么选择 WLP MenuBar

| 特性对比 | **WLP MenuBar** | Bartender | iBar | Ice | Hidden Bar |
| :--- | :---: | :---: | :---: | :---: | :---: |
| 开源免费（MIT） | ✅ 永久免费开源 | ❌ 付费闭源 | ❌ 部分收费/闭源 | ✅ 开源 | ✅ 开源 |
| 悬浮磨砂聚合栏（iBar 聚合模式） | ✅ 原生支持 | ✅ | ✅ | ✅ | ❌ 仅折叠 |
| **macOS 26 (Tahoe) & 刘海屏深度适配** | ✅ 直连 WindowID 引擎 | ✅ | ✅ | ⚠️ 适配中 | ⚠️ |
| 静默待机 CPU 占用 | **0.0%**（纯事件驱动） | 低 | 中 | 低 | 低 |
| 显示 / 聚合 / 彻底隐藏 三态管理 | ✅ 含未运行预配置 | ✅ | ✅ | ✅ | ❌ |
| 顶部菜单栏图标间隙实时调节 | ✅ 四档即时生效 | ✅ | ✅ | ✅ | ❌ |
| 自动采样顶栏底色 & 自定义磨砂色 | ✅ 支持取色器/透明度 | ✅ | ✅ | ✅ | ❌ |
| 100% 本地离线、无广告、无遥测 | ✅ | ❌ | ❌ | ✅ | ✅ |

---

## ⚡️ 性能与架构指标（v1.2.0 实测）

- **0.0% 静默待机 CPU**：全面采用纯事件驱动刷新与按屏幕宽度动态计算的隐藏占位条，彻底消除 60 FPS 布局重排与 30 秒后台轮询。
- **~112 MB 常驻内存**：移除重量级后台流采集与常驻时钟，改用轻量级单窗口透明通道采集（`CGWindowListCreateImageFromArray`）与空白窗口 TTL 缓存。
- **0ms 瞬开聚合栏 · 4.6 – 9.8 ms 缓存扫描**：全异步后台扫描引擎移出主线程，按菜单栏窗口 ID 精确查询，命中缓存时零跨进程 AX IPC 阻塞。
- **直连 `CGWindowID` 两阶段切换引擎**：切换「显示 ↔ 聚合」无需反复拆除占位条，动态追踪实时坐标并串行互斥，彻底解决 **macOS 26**、**MacBook Pro 刘海屏**及 **QQ 音乐等宽图标（153px+）** 切换失效问题。

---

## ✨ 界面预览

### 1. 悬浮聚合菜单栏（Aggregation Bar）
将不常用的第三方菜单栏图标收进独立悬浮磨砂条中，**高清透明原图显示**，不占用顶部宝贵空间，完美解决 MacBook 刘海屏（Notch）图标被遮挡的痛点；支持自动跟随顶部菜单栏底色或自由设定任意背景色与不透明度：

![悬浮聚合菜单栏效果](docs/images/aggregate-panel.png)

### 2. 通用设置与聚合模式专用功能
支持开机自启动、顶部菜单栏图标间隙实时调节（默认 / 中 / 小 / 极小）、三种聚合栏唤出方式、自动隐藏延迟时间（3s – 60s）、自定义状态栏图标与聚合栏背景色：

![通用设置与聚合模式功能](docs/images/general-settings.png)

### 3. 一体化「菜单栏布局」三态管理
直接读取 macOS「允许在菜单栏显示」全部应用清单，运行中程序自动置顶并带绿色标记，每个程序一键切换 **「显示 / 聚合 / 彻底隐藏」** 三种状态，并支持预先配置未运行程序：

![菜单栏布局三态管理](docs/images/menubar-layout.png)

---

## 🚀 核心功能亮点

- **🧲 悬浮聚合模式（Aggregation Mode）**
  - 将顶部菜单栏左侧多余图标干净折叠隐藏，统一收纳到菜单栏正下方的**悬浮磨砂聚合栏**中展示。
  - **高清透明原图采集**：直接采集单窗口透明通道图像（`CGWindowListCreateImageFromArray`），无杂色方块底边，自适应深浅色菜单栏。
  - **原生左/右键点击回放**：在聚合栏中直接左键或右键点击任意图标，自动精准派发原生点击事件，直接呼出原应用的下拉菜单或弹窗，用完按设定延迟自动收起。
- **⚡️ 三种丝滑唤出方式**
  - **点击 WLP 菜单栏图标**（右键点击 WLP 图标可随时打开快捷设置菜单）
  - **点击系统菜单栏空白处**
  - **光标进入系统菜单栏空白处停留 0.5 秒**（自动精准避开左侧应用菜单与右侧状态栏图标）
- **🎨 聚合栏背景色与样式高度可定制**
  - **自动跟随系统菜单栏（推荐）**：实时采样顶部菜单栏真实底色，根据明暗自动适配前景图标对比度，白色/深色图标均清晰锐利。
  - **深色磨砂 / 浅色磨砂 / 自定义背景色**：内置取色器与不透明度滑块（35% – 100%），随心搭配桌面壁纸。
  - 聚合栏右侧自带快捷工具：**固定面板**、**刷新图标**、**临时展开/收起**、**偏好设置**。
- **🗂️ 直观的「菜单栏布局」三态控制**
  - **显示**：始终保留在顶部系统菜单栏（WLP 图标右侧）。
  - **聚合**：从顶部菜单栏隐藏，收入悬浮聚合栏中随用随点。
  - **彻底隐藏**：顶部菜单栏和悬浮聚合栏均不显示，彻底净化视觉。
  - **运行中置顶 & 未运行预配置**：运行中的程序自动排在最前并标注绿色 `运行中` 标签；对尚未启动的程序也可提前设置规则，应用启动后自动归位。
  - 支持勾选「包含系统内置项」，统一管理 Wi-Fi、蓝牙、电池、天气、输入法等系统图标；同时完全兼容按住 `⌘ (Command)` 直接拖拽排序。
- **📏 菜单栏图标间隙实时调节**
  - 提供 **默认间隙 / 中间隙 / 小间隙 / 极小间隙** 四档预设及可视化预览，切换后自动刷新 `ControlCenter` 立即生效，一屏多放数个图标。
- **⏱️ 自动隐藏延迟 & 全量参数双重持久保存**
  - 支持 **3s – 60s** 自动隐藏延迟时间滑块调节；点击聚合栏图标使用完毕后自动收起恢复整洁。
  - 所有用户配置（触发方式、图标间隙、状态栏图标、背景色、各应用三态规则等）采用 `UserDefaults` + `~/Library/Application Support/WLP MenuBar/settings.json` 双重异步防抖持久化，重启或覆盖升级绝不丢失。
- **🪶 纯原生轻量化，永久免费开源**
  - 100% 原生 Swift（AppKit + SwiftUI）构建，无 Electron 臃肿运行时，100% 本地离线运行，Universal 通用版支持 **Apple Silicon (M1/M2/M3/M4) + Intel** 与 **macOS 13 – macOS 27+**。

---

## 📦 下载与安装

1. 前往 [**GitHub Releases 页面**](https://github.com/wanglipingep/WLP-MenuBar/releases/latest) 下载最新的 `WLP-MenuBar-1.2.6.dmg`。
2. 双击打开 DMG，将左侧 **`WLP MenuBar.app`** 拖入右侧 **`Applications（应用程序）`** 文件夹（覆盖升级自动保留所有配置）。
3. 在「应用程序」或聚焦搜索（Spotlight）中打开 **WLP MenuBar**。
4. 首次运行按「权限设置」页引导开启两项系统权限即可完整体验：
   - **屏幕录制权限**：仅用于本地采集隐藏菜单栏图标的高清透明截图与顶部菜单栏底色。
   - **辅助功能权限**：仅用于识别应用归属、检测菜单栏空白区域及模拟原生点击/移动图标。

> **小提示**：如果你之前安装了 iBar、Bartender、Ice、Hidden Bar 等同类菜单栏隐藏工具，建议先退出其他工具再运行 WLP MenuBar，避免多个隐藏占位项互相干扰。

---

## 🛠️ 从源码构建与打包 DMG

需要 macOS 13+ 及 Xcode / Swift 5.9+ 命令行工具：

```bash
git clone https://github.com/wanglipingep/WLP-MenuBar.git
cd WLP-MenuBar

# 1. 编译 Release 版本并打包 WLP MenuBar.app
./build.sh

# 2. 一键编译并制作带拖拽安装界面的 DMG 安装包
./scripts/package_dmg.sh
```

打包产物位于 `build/WLP-MenuBar-1.2.6.dmg`（并同步生成官网更新清单 `build/latest.json`）。

---

## 📝 更新日志（Changelog）

- **v1.2.6**（2026-12-25）：彻底修复顶部菜单栏紫色屏幕录制隐私指示图标常驻不消失的问题：
  - macOS 27+ 全面移除 `CGWindowListCreateImage` 顶栏切片与合成窗口采集，改用零录屏开销的应用原生高清图标与硬件磨砂玻璃外观，不再触发 `replayd` 指示灯，也不再需要开启屏幕录制权限。
  - macOS 13–26 移除未使用的 `ScreenCaptureKit` 链接、后台切屏/启停截屏与 120 秒全屏采色，延长空白窗口负缓存至 10 分钟，并新增「仅使用应用原生图标（彻底不触发系统录屏指示图标）」可选开关。
- **v1.2.5**（2026-12-24）：完整重构 **macOS 27+（含 27.3 `MenuBarAgent` 架构）** 原生聚合与扫描后端：
  - 新增原生 `trackedApplications` 容器偏好显示/隐藏引擎与并发 `AXExtrasMenuBar` 扫描，解决运行中应用误显「无菜单栏图标」、部分原生 AppKit/Qt 应用（如千问、腾讯会议）点击聚合后布局仍显示「显示」及聚合栏漏显图标的问题；退出或重启自动恢复所有已隐藏应用。
  - 修复 macOS 27.3 切换菜单栏图标间隙时触发 `MenuBarAgent` 重启导致的黑屏闪烁与假回弹；双域（`CurrentHost` + `AnyHost`）写入并在启动/唤醒时自动守护防丢失，新增安全的「重启应用生效」快捷操作，同时完整兼容 macOS 13–26。
  - 聚合栏支持动态宽度与超宽横向滚动，全部已聚合应用图标完整展示。
- **v1.2.2**（2026-12-18）：适配 macOS 27.3+「系统与 App 保护覆盖」（原辅助功能）授权流程与 Universal 通用二进制构建。
- **v1.2.1**（2026-12-15）：新增内置**双源自动更新系统**（官网主源 `wanglp.cn:8081` 优先，异常自动切换 GitHub Releases 备用源），支持下载进度显示、SHA-256 完整性校验、一键静默挂载 DMG 替换升级与自动重启；新增更新弹窗（含 Markdown 更新日志与错误重试）、侧边栏 `↑ vX.Y.Z` 徽章与右键菜单「检查更新」入口。
- **v1.2.0**（2026-12-13）：彻底修复 macOS 26 及 MacBook Pro 刘海屏「显示 ↔ 聚合」切换问题；新增直连 `CGWindowID` 两阶段移动引擎与串行互斥，兼容宽图标应用；静默待机 CPU 降至 **0.0%**，常驻内存由 ~214 MB 降至 **~112 MB**。
- **v1.1.1**（2026-12-12）：修复「显示 ↔ 聚合」切换偶发无效与多显示器定位偏移；采用与 ControlCenter 一致的事件序列提升第三方应用重排稳定性。
- **v1.1.0**（2026-12-12）：全异步后台扫描引擎移出主线程，鼠标移动零 IPC 阻塞，悬浮聚合栏 0ms 瞬开；修复双屏屏外图标识别问题。
- **v1.0.0**（2026-12-07）：首个正式版本发布，支持悬浮聚合菜单栏、三种唤出方式、背景色采样定制、三态布局与四档图标间隙调节。

查看完整版本历史与安装包：[**All Releases**](https://github.com/wanglipingep/WLP-MenuBar/releases)

---

## ❓ 常见问题（FAQ）

<details>
<summary><strong>1. 支持 macOS 26 (Tahoe) 和 MacBook Pro 刘海屏吗？</strong></summary>
<p>完全支持。WLP MenuBar v1.2.0 针对 macOS 26 <code>ControlCenter</code> 托管机制与 MacBook Pro 刘海屏（Notch）专门重构了直连 <code>CGWindowID</code> 的两阶段移动引擎，支持常规图标与宽图标（如 QQ 音乐等）稳定双向切换，同时兼容外接多显示器。</p>
</details>

<details>
<summary><strong>2. 为什么需要「屏幕录制」和「辅助功能」权限？会联网或上传隐私吗？</strong></summary>
<p>WLP MenuBar <strong>100% 本地离线运行，不包含任何网络请求、统计埋点或广告</strong>。系统「屏幕录制」权限仅用于截取被隐藏菜单栏图标的透明原图与顶栏底色；「辅助功能」权限仅用于识别图标所属应用与转发原生左/右键点击事件。全部源代码均以 MIT 协议公开，可随时审查或自行编译。</p>
</details>

<details>
<summary><strong>3. 覆盖升级新版本会丢失我的图标布局和配置吗？</strong></summary>
<p>不会。所有设置和每个应用的「显示 / 聚合 / 彻底隐藏」规则均保存在 <code>UserDefaults</code> 与 <code>~/Library/Application Support/WLP MenuBar/settings.json</code> 中，直接拖入新版本覆盖即可无缝保留。</p>
</details>

<details>
<summary><strong>4. 可以和 iBar / Bartender / Ice 同时开启吗？</strong></summary>
<p>不建议同时运行多个菜单栏隐藏工具，因为它们都会在系统菜单栏创建隐藏占位项，同时开启可能导致图标位置互相抢占。建议退出其他工具后单独使用 WLP MenuBar。</p>
</details>

---

## 🌐 Overview (English)

**WLP MenuBar** is a lightweight, native Swift (**AppKit + SwiftUI**) **macOS Menu Bar Manager & Aggregator** supporting **macOS 13 Ventura through macOS 27+** (including **MacBook Pro Notch**, `MenuBarAgent`, and multi-monitor setups). Built as a fast, 100% offline, ad-free, **MIT open-source alternative to Bartender, Ice, iBar (Aggregation Mode), and Hidden Bar**.

### Key Highlights
- **Floating Aggregation Bar**: Keeps your MacBook notch & top menu bar clean by hiding secondary status icons into a sleek frosted floating bar right below the menu bar with crisp Retina transparent icon rendering.
- **0.0% Idle CPU & Lightweight**: Purely event-driven refresh with zero background polling, ~112 MB RSS, 0ms panel open, and 4.6–9.8 ms cached scans.
- **Full macOS 26 (Tahoe) & Notch Support**: Direct `CGWindowID` two-stage mover engine ensures reliable Show ↔ Aggregate switching even for wide menu bar items (153px+) around the MacBook Pro camera notch.
- **3 Trigger Modes**: Click the WLP status icon, click blank space on the menu bar, or hover over blank menu bar space for 0.5s.
- **Native Click Replay & Auto-Hide**: Left- or right-click any aggregated icon to open its native dropdown menu, then auto-hide after your configured delay (3s–60s).
- **3-State Layout Manager & Spacing Control**: Set every menu bar app (running or pre-configured) to **Show (`显示`)**, **Aggregate (`聚合`)**, or **Always Hide (`彻底隐藏`)**, and adjust system menu bar icon spacing (Default / Medium / Small / Compact) on the fly.
- **Live Interactive Demo**: Try the hover aggregation bar online at [**wanglp.cn:8081/wlp-menubar/**](https://wanglp.cn:8081/wlp-menubar/).

---

## 🧰 作者的更多开源 macOS 工具

- [**NotepadPlus**](https://github.com/wanglipingep/notepadPlus) — 原生 Swift 打造的 macOS 文本与代码编辑器（多层级文档分组、JSON/SQL 工具、日志 Tail 监控、文件比对与列编辑）
- [**wanglp.cn 工具与作品主页**](https://wanglp.cn:8081/) — 更多 macOS 效率应用与本地开发小工具

---

## 📄 开源协议

本项目基于 [MIT License](LICENSE) 开源，如果 WLP MenuBar 帮你找回了清爽的顶部菜单栏，欢迎点一个 **Star ⭐️** 支持，也欢迎提 Issue 或 PR 一起完善！
