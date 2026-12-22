<p align="center">
  <img src="docs/assets/wisp.png" width="120" alt="Wisp 的两缕轻烟组成字母 W">
</p>

<h1 align="center">Wisp</h1>

<p align="center"><strong>启动应用、切换窗口、截图取字，一组快捷键就够了。</strong><br>
为 Mac 设计的九个桌面工具，按需开启。</p>

<p align="center">macOS 26+　·　Apple Silicon　·　0.1.0</p>
<p align="center">
  <a href="#下载安装">下载安装</a>　·　<a href="#九大功能">九大功能</a>　·　<a href="#从源码运行">从源码运行</a>　·　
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

## 下载安装

[下载 Wisp 0.1.0（DMG）](https://github.com/KiZmzz/wisp/releases/download/v0.1.0/Wisp-0.1.0.dmg) · [版本说明与 SHA-256 校验值](https://github.com/KiZmzz/wisp/releases/tag/v0.1.0)

适用于搭载 Apple 芯片、运行 macOS 26 或更高版本的 Mac。打开磁盘映像，将 Wisp 拖到「应用程序」，推出磁盘映像后再启动。

**此版本使用 Apple Development 开发签名，未经 Apple 公证。** 在其他 Mac 上，系统可能阻止打开应用或加载访达扩展。遇到拦截时，可按下方说明从源码构建。应用内自动更新尚未开放，请从 [GitHub Releases](https://github.com/KiZmzz/wisp/releases) 手动下载新版本。

## 九大功能

以下截图来自 Wisp 原生界面的离屏渲染，使用示例数据。点击图片可查看原图。上方概览展示全部模块开启的状态。

### 打开应用，整理窗口

**经典启动台 · ⌃⌥ Space**

忘了应用的英文名？试试输入中文名、拼音或首字母。拖动图标调整顺序，停在另一个图标上创建文件夹。很少用的应用可以先隐藏，随时从「应用管理」找回来。

<p align="center">
  <a href="docs/assets/launcher.png"><img src="docs/assets/launcher.png" width="800" alt="将应用整理到「常用工具」文件夹后浏览启动台"></a>
  <br><sub>将应用整理到「常用工具」文件夹后浏览启动台</sub>
</p>

**窗口切换 · ⌃⌥ Tab**

按最近使用顺序浏览窗口，输入标题关键词，或只看同一个应用的窗口。按 Shift + Tab 后退，松开修饰键确认。常用的一组窗口可以交给工作台安排位置，专注模式则能暂时隐藏其他应用。

<p align="center">
  <a href="docs/assets/switcher.png"><img src="docs/assets/switcher.png" width="800" alt="搜索 Wisp 后选中访达窗口，列表使用示例窗口"></a>
  <br><sub>搜索 Wisp 后选中访达窗口，列表使用示例窗口</sub>
</p>

**窗口布局 · ⌃⌥ ← / →**

把浏览器放左边、笔记放右边，也可以把窗口拖到屏幕边缘或角落，看到分区预览再松手。经常误触？改成按住 Option 才吸附。还可以为恢复窗口原位置设置快捷键。

<p align="center">
  <a href="docs/assets/layout.png"><img src="docs/assets/layout.png" width="800" alt="在窗口布局中选择左右分屏、四角或三分区"></a>
  <br><sub>在窗口布局中选择左右分屏、四角或三分区</sub>
</p>

**应用栏 · 默认关闭**

沿用系统 Dock 的固定应用、文件夹和间隔条，或单独整理一套排列。悬停查看窗口，把文件拖到应用图标上打开。文件夹堆栈支持网格和列表，拖入文件默认会移动原件，按住 Option 可改为复制。

<p align="center">
  <a href="docs/assets/dock.png"><img src="docs/assets/dock.png" width="800" alt="在应用栏设置中预览固定应用、图标大小和停靠位置"></a>
  <br><sub>在应用栏设置中预览固定应用、图标大小和停靠位置</sub>
</p>

### 截图、取字与录屏

**截图与识别 · ⌃⌥ 4**

框选区域或点选窗口，用方向键微调范围。截长网页时先滚动拼接，再添加箭头、文字或遮挡。也可以从图片里提取文字、识别二维码、调用系统翻译，或用屏幕取色工具读取颜色。

<p align="center">
  <a href="docs/assets/capture.png"><img src="docs/assets/capture.png" width="800" alt="在截图编辑器中用红色箭头标出「常用工具」文件夹"></a>
  <br><sub>在截图编辑器中用红色箭头标出「常用工具」文件夹</sub>
</p>

**屏幕录制 · ⌃⌥ 5**

录教程时只选一个窗口，按需开启系统声音和麦克风，输出 MP4。演示几步操作可以选无声 GIF。录制中可暂停、继续，再按一次快捷键停止并预览。

<p align="center">
  <a href="docs/assets/recorder.png"><img src="docs/assets/recorder.png" width="800" alt="在示例画面上框选录制区域，开始前检查 MP4 格式和倒计时"></a>
  <br><sub>在示例画面上框选录制区域，开始前检查 MP4 格式和倒计时</sub>
</p>

### 在应用之间传文件，调整鼠标手感

**暂存架 · ⌃⌥ S**

把散落在不同文件夹里的附件拖到暂存架，切到邮件窗口后一起拖出。默认只记录路径，移动或删除原件会让引用失效。需要保留独立副本时，选择「拷贝到暂存架」。

<p align="center">
  <a href="docs/assets/shelf.png"><img src="docs/assets/shelf.png" width="340" alt="暂存架已收集图片、Markdown 文档和 ZIP 压缩包"></a>
  <br><sub>暂存架已收集图片、Markdown 文档和 ZIP 压缩包</sub>
</p>

**右键与文件 · 需启用 Finder 扩展**

在访达中右键按模板新建文件、复制路径或打开终端。可以把文件压缩成 ZIP，也可以先预览压缩包内容再解压。

<p align="center">
  <a href="docs/assets/files.png"><img src="docs/assets/files.png" width="800" alt="解压前查看 Wisp.zip 中的两个文件及其大小"></a>
  <br><sub>解压前查看 Wisp.zip 中的两个文件及其大小</sub>
</p>

**鼠标与滚动 · 默认关闭**

单独调整物理鼠标的滚轮方向、速度和平滑程度，保留触控板的连续滚动手感。按住 Shift 横向滚动，按住 Option 临时跳过平滑，也可以排除特定应用。

<p align="center">
  <a href="docs/assets/mouse.png"><img src="docs/assets/mouse.png" width="800" alt="在鼠标设置中把滚动速度调到 1.40 倍，查看缓动时长"></a>
  <br><sub>在鼠标设置中把滚动速度调到 1.40 倍，查看缓动时长</sub>
</p>

⌃ 代表 Control，⌥ 代表 Option。在「快捷键」中可重新录制组合键，也能为窗口搜索、屏幕取色和专注模式单独绑定按键。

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

首次配置后的真实系统授权与重启、从应用菜单退出并重新打开、跨桌面和全屏切换、混合缩放多屏、长时间录制及 Finder 扩展仍需实机验证。遇到问题时，请在 Issues 中附上系统版本、芯片、具体操作和实际结果，先遮住截图中的个人信息。

---

Swift、SwiftUI、AppKit　｜　[主程序](Sources/DesktopHub) · [核心逻辑](Sources/HubCore) · [Finder 扩展](FinderExtension) · [测试](Tests)
