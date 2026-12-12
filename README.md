<div align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="WLP MenuBar Icon" />
  <h1>WLP MenuBar</h1>
  <p><strong>轻量、开源、原生 Swift 打造的 macOS 菜单栏聚合管理工具（支持 macOS 13 – macOS 26）</strong></p>
  <p>告别刘海屏遮挡与顶部菜单栏杂乱 · 悬浮聚合栏 · 悬停秒出 · 原生点击回放 · 自定义磨砂背景色 · 永久免费无广告</p>

  <p>
    <a href="https://github.com/wanglipingep/WLP-MenuBar/releases/latest">
      <img src="https://img.shields.io/github/v/release/wanglipingep/WLP-MenuBar?color=7c3aed&label=Download%20DMG&style=for-the-badge" alt="Latest Release" />
    </a>
    <img src="https://img.shields.io/badge/macOS-13.0%20--%2026+-000000?style=for-the-badge&logo=apple" alt="macOS 13 to 26+" />
    <img src="https://img.shields.io/badge/Swift-AppKit%20%2B%20SwiftUI-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-MIT-22c55e?style=for-the-badge" alt="MIT License" />
    </a>
  </p>
</div>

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
  - **高清透明原图采集**：优先采集单窗口透明通道图像（`CGWindowListCreateImageFromArray` / `ScreenCaptureKit`），无杂色方块底边，自适应深浅色菜单栏。
  - **原生左/右键点击回放**：在聚合栏中直接左键或右键点击任意图标，自动临时展开并精准派发原生点击事件，直接呼出原应用的下拉菜单或弹窗，无需手动展开再找图标。
- **⚡️ 三种丝滑唤出方式**
  - **点击 WLP 菜单栏图标**（右键点击 WLP 图标可随时打开快捷设置菜单）
  - **点击系统菜单栏空白处**
  - **光标进入系统菜单栏空白处停留 0.5 秒**（自动精准避开左侧应用菜单与右侧状态栏图标）
- **🎨 聚合栏背景色与样式高度可定制**
  - **自动跟随系统菜单栏（推荐）**：实时采样顶部菜单栏真实底色，根据明暗自动适配前景图标对比度，白色/深色图标均清晰锐利。
  - **深色磨砂 / 浅色磨砂 / 自定义背景色**：内置取色器与不透明度滑块（35% – 100%），随心搭配你的桌面壁纸。
  - 聚合栏右侧自带快捷工具：**固定面板**、**刷新图标**、**临时展开/收起**、**偏好设置**。
- **🗂️ 直观的「菜单栏布局」三态控制**
  - **显示**：始终保留在顶部系统菜单栏（WLP 图标右侧）。
  - **聚合**：从顶部菜单栏隐藏，收入悬浮聚合栏中随用随点。
  - **彻底隐藏**：顶部菜单栏和悬浮聚合栏均不显示，彻底净化视觉。
  - **运行中置顶 & 未运行预配置**：运行中的程序自动排在最前并标注绿色 `运行中` 标签；对尚未启动的程序也可提前设置规则，应用启动后自动归位。
  - 支持勾选「包含系统内置项」，统一管理 Wi-Fi、蓝牙、电池、天气、输入法等系统图标；同时完全兼容按住 `⌘ (Command)` 直接拖拽排序。
- **📏 菜单栏图标间隙实时调节**
  - 提供 **默认间隙 / 中间隙 / 小间隙 / 极小间隙** 四档预设及可视化预览，切换后自动刷新 `ControlCenter` 立即生效，一屏多放数个图标。
- **⏱️ 自动隐藏延迟 & 全量参数持久保存**
  - 支持 **3s – 60s** 自动隐藏延迟时间滑块调节；点击聚合栏图标使用完毕后自动收起恢复整洁。
  - 所有用户配置（触发方式、图标间隙、状态栏图标、背景色、各应用三态规则等）采用 `UserDefaults` + `~/Library/Application Support/WLP MenuBar/settings.json` 双重持久化，重启/升级绝不丢失。
- **🪶 纯原生轻量化，永久免费开源**
  - 100% 原生 Swift（AppKit + SwiftUI + ScreenCaptureKit）构建，无 Electron 臃肿运行时，常驻内存占用极低，支持 **Apple Silicon** 与 **macOS 13 – macOS 26**。

---

## 📦 下载与安装

1. 前往 [**Releases 页面**](https://github.com/wanglipingep/WLP-MenuBar/releases/latest) 下载最新的 `WLP-MenuBar-x.x.x.dmg`。
2. 双击打开 DMG，将左侧 **`WLP MenuBar.app`** 拖入右侧 **`Applications（应用程序）`** 文件夹。
3. 在「应用程序」或聚焦搜索（Spotlight）中打开 **WLP MenuBar**。
4. 首次运行按「权限设置」页引导开启两项系统权限即可完整体验：
   - **屏幕录制权限**：用于采集隐藏菜单栏图标的高清透明截图与顶部菜单栏底色。
   - **辅助功能权限**：用于识别应用归属、检测菜单栏空白区域及模拟原生点击/移动图标。

> **小提示**：如果你之前安装了 iBar、Bartender、Ice 等同类菜单栏隐藏工具，建议先退出其他工具再运行 WLP MenuBar，避免多个隐藏占位项互相干扰。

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

打包产物位于 `build/WLP-MenuBar-1.1.0.dmg`。

---

## 🌐 Overview (English)

**WLP MenuBar** is a lightweight, native Swift (AppKit + SwiftUI) **macOS Menu Bar Manager & Aggregator** (supporting **macOS 13 through macOS 26**), designed as a clean, free, open-source alternative to iBar (Aggregation Mode), Bartender, and Ice.

- **Floating Aggregation Bar**: Keeps your MacBook notch & top menu bar clean by moving secondary status icons into a sleek frosted floating bar right below the menu bar.
- **3 Trigger Modes**: Click the WLP icon, click blank space on the menu bar, or hover over blank menu bar space for 0.5s.
- **Native Click Replay & Auto-Hide**: Left- or right-click any aggregated icon to trigger its native dropdown menu, then auto-hide after your configured delay (3s–60s).
- **Full macOS 26 Compatibility**: Accurately attributes ControlCenter-hosted status items to their real host apps, supports transparent Retina icon capture, live menu bar background color sampling, custom colors/opacity, and instant menu bar icon spacing adjustments.
- **3-State Layout Manager**: Easily set every menu bar app (running or pre-configured) to **Show (`显示`)**, **Aggregate (`聚合`)**, or **Always Hide (`彻底隐藏`)**.

---

## 📄 开源协议

本项目基于 [MIT License](LICENSE) 开源，欢迎 Star ⭐️、提 Issue 或 PR 一起完善！
