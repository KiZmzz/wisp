<p align="center"><img src="docs/assets/wisp.png" width="120" alt="Wisp"></p>
<h1 align="center">Wisp</h1>
<p align="center"><strong>Find the right window. Put it where you need it.</strong><br>
Nine desktop tools for macOS, each with its own switch.</p>
<p align="center">macOS 26+ · Apple Silicon · 0.1.0 developer preview</p>
<p align="center"><a href="README.md">简体中文</a> · <a href="#build-and-run">Build and run</a> · <a href="#permissions-and-data">Permissions and data</a></p>

<p align="center">
  <img src="docs/assets/overview-en.png" width="850" alt="Wisp overview with quick actions and all nine modules enabled">
</p>

With five browser windows open, switching to the browser only gets you halfway there. Hold **Control + Option**, tap **Tab** to select the document you want, then release. Press **⌃⌥ ←** to move it to the left half of the screen and keep your notes on the right.

## Build and run

Use an Apple Silicon Mac running macOS 26 or later and Xcode with Swift 6 and a compatible macOS SDK. Quit any existing instance of Wisp or DesktopHub. From the repository root, run the following commands.

```sh
swift test
zsh scripts/build-app.sh release
open build/Wisp.app
```

The build script uses an Apple Development identity from your keychain. For a temporary local build without a certificate, run `DESKTOPHUB_SIGN_IDENTITY=- zsh scripts/build-app.sh debug`. A rebuild with ad hoc signing may require new permission grants. The script remembers the chosen identity in `build/signing-identity.txt`. Set the same environment variable to override it.

On first launch, Wisp opens a two-step Setup Assistant: first choose which of the nine modules to enable (seven recommended modules are on by default; Dock and Mouse & scrolling are off), then review required and optional permissions for your selection. You can switch between Simplified Chinese and English right in the assistant, or authorize permissions later before entering Settings. No background modules, global shortcuts, or system changes run until you finish. Existing DesktopHub or Wisp users keep their saved configuration without being forced through setup again, and you can re-open **Run Setup Assistant** anytime from Settings Overview, the app menu, or the status bar menu. The preview above shows all modules enabled.

## Keyboard shortcuts

| Default | Action |
| --- | --- |
| ⌃⌥ Space | Search for an app, browse pages and organize folders in Launchpad |
| ⌃⌥ Tab | Switch windows, search by title or filter by app |
| ⌃⌥ ← / → | Tile the front window to the left or right |
| ⌃⌥ 4 | Capture a region, annotate, extract text or translate it |
| ⌃⌥ 5 | Choose a recording area or stop an active recording |
| ⌃⌥ S | Toggle the shelf to carry files between apps |

Customize bindings in **Shortcuts**. The remaining three modules add a Dock with window previews and folder stacks, Finder context actions for files and archives, and per-app exclusions for mouse scrolling.

## Permissions and data

The Setup Assistant lists permissions for the modules you select. Open **Permissions** at any time to see the full list. Accessibility enables window controls and mouse scrolling (and optional auto-scroll capture or Dock window actions). Screen & System Audio Recording enables screenshots, recording, and optional window thumbnails. Microphone access is optional for recording narration. Enable the Finder extension for context menus. Full Disk Access is optional and lets the Dock Trash icon report whether it is empty.

Screenshot history is stored locally by default. Turn it off before capturing sensitive material. The shelf stores file references unless you choose to copy files. Wisp keeps DesktopHub’s bundle identifier and data folder at `~/Library/Application Support/DesktopHub/` for compatibility.

## Resource use and limitations

A short measurement of a pre-rename Release build on a 16 GB Mac mini recorded a **135 MB physical footprint** with the Dock and Settings visible and capture closed. The peak since launch was **150 MB**. Six CPU readings ranged from **0.0% to 4.2%**. A separate dual-display capture run used a different build and cannot establish a memory saving. See the [measurements and methodology in Chinese](docs/Performance.md).

This source preview has not been signed for distribution or notarized. Setup permission changes and restart, quitting and reopening from the app menu, full-screen Spaces, mixed display scales, long recordings and Finder integration still need hands-on testing. Please include your macOS version, hardware, steps and outcome in bug reports. Remove personal paths and window titles before sharing diagnostics.

---

Swift, SwiftUI and AppKit · [App](Sources/DesktopHub) · [Core](Sources/HubCore) · [Finder extension](FinderExtension) · [Tests](Tests)
