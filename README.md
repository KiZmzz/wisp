<p align="center">
  <img src="docs/assets/wisp.png" width="120" alt="Wisp 的两缕轻烟组成字母 W">
</p>

<h1 align="center">Wisp</h1>

<p align="center"><strong>启动应用、切换窗口、截图取字，一组快捷键就够了。</strong><br>
为 Mac 设计的九个桌面工具，按需开启。</p>

<p align="center">macOS 26+　·　Apple Silicon　·　0.1.0 开发预览</p>
<p align="center">
  <a href="#从源码运行">从源码运行</a>　·　
  <a href="docs/Guide.md">使用指南</a>　·　
  <a href="docs/Performance.md">资源占用</a>　·　
  <a href="README.en.md">English</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
    <img src="docs/assets/overview.png" width="850" alt="Wisp 设置概览，包含快速启动、模块开关和权限检查">
  </picture>
</p>

浏览器开了五个窗口，你只想回到刚才那份文档。按住 <kbd>⌃</kbd> <kbd>⌥</kbd>，轻按 <kbd>Tab</kbd> 选中它，松手切换。再按 **⌃⌥ ←** 把文档放到左边，右边留给笔记。需要引用一段图片里的文字？按 **⌃⌥ 4** 框选，点文字识别。

## 从源码运行

需要 Apple Silicon Mac、macOS 26 或更高版本，以及带 Swift 6 和对应 macOS SDK 的 Xcode。构建脚本默认使用钥匙串中的 Apple Development 签名身份。请先退出已有的 Wisp 或 DesktopHub，再在项目根目录运行以下命令。

```sh
swift test
zsh scripts/build-app.sh release
open build/Wisp.app
```

首次打开会进入两步配置引导：先选择需要开启的功能（默认开启七个常用模块，应用栏和鼠标与滚动默认关闭，支持恢复推荐、全部关闭和中英文切换），再按所选模块动态核对需要的系统权限，可稍后授权并直接进入设置概览。完成前不会启动后台模块、注册全局快捷键或修改系统设置。已有 DesktopHub 或 Wisp 用户升级后会保留原配置，不强制重新引导；如需调整，可随时在设置概览、应用菜单或菜单栏中选择「重新运行配置引导」。

<details>
<summary>没有开发证书，或想在 Xcode 里调试？</summary>

仅在自己的 Mac 上临时试用，可运行 `DESKTOPHUB_SIGN_IDENTITY=- zsh scripts/build-app.sh debug`。这种临时签名可能导致重建后需要重新授权。脚本会把本次身份记在 `build/signing-identity.txt`，下次可以用同一个环境变量显式指定开发身份。

在 Xcode 打开 [Package.swift](Package.swift) 可阅读和调试主程序。要同时检查图标、本地化和 Finder 扩展，请用 [构建脚本](scripts/build-app.sh) 生成完整应用包。

</details>

## 常用操作

⌃ 是 Control，⌥ 是 Option。组合键可以在「快捷键」里重新录制。

| 想做什么 | 默认快捷键 | 还能做什么 |
| --- | --- | --- |
| 找应用 | **⌃⌥ Space** | 用拼音或首字母搜索，拖动图标整理文件夹 |
| 找窗口 | **⌃⌥ Tab** | 按标题搜索、按应用筛选，切换工作台 |
| 并排对照 | **⌃⌥ ← / →** | 拖到屏幕边角吸附，或恢复原位置 |
| 截图与识别 | **⌃⌥ 4** | 标注、滚动长截图、识别文字和二维码、翻译 |
| 录制屏幕 | **⌃⌥ 5** | 选区域、窗口或整屏，输出 MP4 或 GIF |
| 临时收集文件 | **⌃⌥ S** | 在应用间拖放文件，按需保留独立副本 |

另外三个工具在日常操作中直接使用。**应用栏**可以跟随系统 Dock 的排列、预览窗口和展开文件夹。**访达右键菜单**可以新建文件、复制路径、压缩与解压。**鼠标与滚动**可以单独调整物理鼠标的滚动方向和速度。

<p align="center">
  <img src="docs/assets/switcher.png" width="820" alt="窗口切换面板，使用示例窗口展示应用分组和键盘选择">
  <br><sub>窗口切换 · 使用示例窗口渲染。上方概览展示全部模块开启的状态。</sub>
</p>

## 权限与数据

首次配置引导按所选功能显示对应权限。可随时在「权限中心」查看完整列表。只使用默认启动台或暂存架时，无需额外授权。

| 系统权限或扩展 | 用途 |
| --- | --- |
| 辅助功能 | 切换和排列窗口、标题栏操作、鼠标滚动 |
| 屏幕与系统音频录制 | 截图、窗口缩略图和录屏 |
| 麦克风 | 录屏时可选的麦克风音轨 |
| Finder 扩展 | 访达与桌面的右键文件操作 |
| 完全磁盘访问 | 可选，用于读取废纸篓是否为空。未授权时显示问号 |

**截图历史默认保存在本机，暂存架默认只记录文件路径。** 可在截图设置中关闭历史。为兼容旧版 DesktopHub，Wisp 继续使用 `~/Library/Application Support/DesktopHub/`。备份和迁移前请先阅读[数据与升级说明](docs/Guide.md#数据与升级)。

## 资源占用与已知限制

在一台 16 GB Mac mini 上，应用栏和设置概览打开、截图关闭时，旧名 DesktopHub 的一次 Release 采样记录到 **135 MB 物理占用**，进程启动以来峰值 **150 MB**。6 次 CPU 读数为 **0.0%–4.2%**。这是一次短时记录。另一次双屏截图测试使用不同构建，不能用来推算节省量。[查看原始读数、测量条件与复测步骤](docs/Performance.md)。

当前提供开发预览源码，尚未完成正式分发签名与公证。首次配置后的真实系统授权与重启、从应用菜单退出并重新打开、跨桌面和全屏切换、混合缩放多屏、长时间录制及 Finder 扩展仍需实机验证。遇到问题时，请在 Issues 中附上系统版本、芯片、具体操作和实际结果，先遮住截图中的个人信息。

---

Swift、SwiftUI、AppKit　｜　[主程序](Sources/DesktopHub) · [核心逻辑](Sources/HubCore) · [Finder 扩展](FinderExtension) · [测试](Tests)
