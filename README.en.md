<p align="center"><img src="docs/assets/wisp.png" width="120" alt="Wisp"></p>
<h1 align="center">Wisp</h1>
<p align="center"><strong>Find the right window. Put it where you need it.</strong><br>
Nine desktop tools for macOS, each with its own switch.</p>
<p align="center">macOS 26+ · Apple Silicon · 0.1.0 developer preview</p>
<p align="center"><a href="README.md">简体中文</a> · <a href="#nine-tools">Features</a> · <a href="#build-and-run">Build and run</a> · <a href="#permissions-and-data">Permissions and data</a></p>

<p align="center">
  <img src="docs/assets/overview-en.png" width="850" alt="Wisp overview with quick actions and all nine modules enabled">
</p>

With five browser windows open, switching to the browser only gets you halfway there. Hold **Control + Option**, tap **Tab** to select the document you want, then release. Press **⌃⌥ ←** to move it to the left half of the screen and keep your notes on the right.

## Nine tools

### Launch apps and arrange windows

**Launchpad · ⌃⌥ Space**

Search by name, pinyin or initials. Drag icons to reorder them or hold one over another to create a folder. Hide rarely used apps and bring them back from app management.

**Window switcher · ⌃⌥ Tab**

Browse recent windows, type part of a title or filter by app. Shift + Tab steps back. Release the modifiers to switch. Use a workbench to arrange a group of windows or Focus mode to temporarily hide other apps.

<p align="center">
  <img src="docs/assets/switcher.png" width="820" alt="Window switcher showing sample windows grouped by app">
  <br><sub>Window switcher rendered with sample windows.</sub>
</p>

**Window layout · ⌃⌥ ← / →**

Place a browser beside your notes or drag a window to an edge or corner to preview a layout. Require Option to snap if you often trigger it by accident. Assign a shortcut to restore the previous position.

**Dock · Off by default**

Follow pinned apps, folders and spacers from the system Dock or keep a separate arrangement. Hover to preview windows and drop a file on an app to open it. Folder stacks offer grid and list views. Dropping files into a stack moves them by default. Hold Option to copy.

### Capture, read and record

**Capture and recognition · ⌃⌥ 4**

Select a window or draw a region and fine-tune it with the arrow keys. Stitch a scrolling page before adding arrows, text or masks. Extract text, read QR codes, translate with macOS or sample a color from the screen.

**Screen recording · ⌃⌥ 5**

Record a region, window or display. Choose MP4 for tutorials with optional system audio and microphone narration, or a silent GIF for a short demo. Pause and resume as needed, then press the shortcut again to stop and preview.

### Move files and tune scrolling

**Shelf · ⌃⌥ S**

Gather attachments from several folders, switch to your email draft and drag them out together. Moving or deleting originals breaks references. Choose the copy option to keep independent files.

**Finder actions · Requires the Finder extension**

Right-click to create a file from a template, copy a path or open Terminal. Compress files into a ZIP or preview an archive before extracting it.

**Mouse and scrolling · Off by default**

Adjust direction, speed and smoothing for a physical mouse wheel while keeping continuous trackpad scrolling intact. Hold Shift to scroll horizontally or Option to bypass smoothing. Exclude individual apps as needed.

⌃ means Control and ⌥ means Option. Customize bindings in **Shortcuts** or assign keys for window search, the color picker and Focus mode.

## Build and run

Use an Apple Silicon Mac running macOS 26 or later and Xcode with Swift 6 and a compatible macOS SDK. Quit any existing instance of Wisp or DesktopHub. From the repository root, run the following commands.

```sh
swift test
zsh scripts/build-app.sh release
open build/Wisp.app
```

The build script uses an Apple Development identity from your keychain. For a temporary local build without a certificate, run `DESKTOPHUB_SIGN_IDENTITY=- zsh scripts/build-app.sh debug`. A rebuild with ad hoc signing may require new permission grants. The script remembers the chosen identity in `build/signing-identity.txt`. Set the same environment variable to override it.

On first launch, Wisp opens a two-step Setup Assistant: first choose which of the nine modules to enable (seven recommended modules are on by default; Dock and Mouse & scrolling are off), then review required and optional permissions for your selection. You can switch between Simplified Chinese and English right in the assistant, or authorize permissions later before entering Settings. No background modules, global shortcuts, or system changes run until you finish. Existing DesktopHub or Wisp users keep their saved configuration without being forced through setup again, and you can re-open **Run Setup Assistant** anytime from Settings Overview, the app menu, or the status bar menu. The preview above shows all modules enabled.

## Permissions and data

The Setup Assistant lists permissions for the modules you select. Open **Permissions** at any time to see the full list. Accessibility enables window controls and mouse scrolling (and optional auto-scroll capture or Dock window actions). Screen & System Audio Recording enables screenshots, recording, and optional window thumbnails. Microphone access is optional for recording narration. Enable the Finder extension for context menus. Full Disk Access is optional and lets the Dock Trash icon report whether it is empty.

Screenshot history is stored locally by default. Turn it off before capturing sensitive material. The shelf stores file references unless you choose to copy files. Wisp keeps DesktopHub’s bundle identifier and data folder at `~/Library/Application Support/DesktopHub/` for compatibility.

## Resource use and limitations

A short measurement of a pre-rename Release build on a 16 GB Mac mini recorded a **135 MB physical footprint** with the Dock and Settings visible and capture closed. The peak since launch was **150 MB**. Six CPU readings ranged from **0.0% to 4.2%**. A separate dual-display capture run used a different build and cannot establish a memory saving. See the [measurements and methodology in Chinese](docs/Performance.md).

This source preview has not been signed for distribution or notarized. Setup permission changes and restart, quitting and reopening from the app menu, full-screen Spaces, mixed display scales, long recordings and Finder integration still need hands-on testing. Please include your macOS version, hardware, steps and outcome in bug reports. Remove personal paths and window titles before sharing diagnostics.

---

Swift, SwiftUI and AppKit · [App](Sources/DesktopHub) · [Core](Sources/HubCore) · [Finder extension](FinderExtension) · [Tests](Tests)
