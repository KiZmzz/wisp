# Wisp 发布与在线更新操作指南（Sparkle 2 + GitHub Releases）

本文档面向 Wisp 维护者，说明如何在不修改客户端更新代码的前提下完成版本递增、EdDSA 签名密钥管理、Release 打包、公证、生成 `appcast.xml`、发布到 GitHub Releases、匿名验证以及版本回退。

---

## 1. 更新渠道架构与安全底线

- **更新框架**：Sparkle 2（SPM 官方 `binaryTarget`，已锁定在 `Package.resolved`）。
- **安装包托管**：GitHub Releases（默认预留 `https://github.com/KiZmzz/wisp`）。
- **正式订阅地址**：`https://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml`
- **手动下载页面**：`https://github.com/KiZmzz/wisp/releases/latest`
- **私有源码 / 独立公开分发仓库支持**：
  - 0.1.0 仅提供手动下载，`Resources/Info.plist` 中 `WispUpdateChannelPublished` 默认为 `false`、`SUPublicEDKey` 为空。更新服务不会自动联网。
  - 若未来希望保留源码私有，只需新建一个公开的纯安装包分发仓库（例如 `https://github.com/KiZmzz/wisp-releases`），在打包时通过 `Info.plist` 或环境变量覆盖 `SUFeedURL`、`WispManualDownloadURL`、`SUPublicEDKey` 和 `WispUpdateChannelPublished=true`，**无需修改客户端代码**。
- **严禁事项**：
  - 严禁在客户端、仓库或任何提交中嵌入 GitHub Token、EdDSA 私钥或 Apple 证书私钥。
  - 严禁使用 HTTP（非 HTTPS）发布地址或绕过签名校验。

---

## 2. 一次性初始化：生成与安全保存 EdDSA 更新签名密钥

Sparkle 2 的命令行工具位于 SwiftPM 产物目录：

```bash
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
```

### 2.1 生成 Ed25519 密钥对

```bash
"$SPARKLE_BIN/generate_keys"
```

- 该命令会将 **私钥** 安全存入本机 macOS 钥匙串（`Keychain`），并在终端输出 **公钥**（`SUPublicEDKey` 字符串）。
- 将公钥填入 `Resources/Info.plist` 的 `SUPublicEDKey` 字段（或打包时通过 `WISP_PUBLIC_ED_KEY` 注入）。

### 2.2 备份私钥（高危操作，务必离线保管）

```bash
"$SPARKLE_BIN/generate_keys" -x /path/to/offline-encrypted-backup/wisp-eddsa-private.key
```

- 将导出文件存放在加密密码管理器或离线加密介质中，导出后立即安全删除本地明文副本。
- **千万不要**将私钥文件放入仓库目录、`build/` 或 CI 明文日志中。CI 发布时应以加密 Secret 形式注入（`SPARKLE_PRIVATE_KEY`），并通过 `generate_keys -f` / `sign_update -f` 或临时钥匙串使用。

---

## 3. 版本号与构建号管理

每次发布新版本前，更新 `Resources/Info.plist`（或在打包命令中通过环境变量注入）：

| Info.plist 键 | 含义 | 规则 |
| --- | --- | --- |
| `CFBundleShortVersionString` | 用户可见版本号（如 `0.2.0`） | 语义化版本 `MAJOR.MINOR.PATCH` |
| `CFBundleVersion` | Sparkle 比较用的构建号（如 `2`、`3`） | **严格单调递增整数**，每次正式包必须大于上一版 |
| `WispUpdateChannelPublished` | 是否开放正式在线更新 | 正式对外发布设为 `true`；开发预览保持 `false` |
| `SUPublicEDKey` | Ed25519 公钥（Base64） | 与签名私钥严格配对，不要随意更换 |
| `SUFeedURL` | `appcast.xml` HTTPS 地址 | 指向公开 Releases 的 `latest/download/appcast.xml` |
| `WispManualDownloadURL` | 手动下载页 HTTPS 地址 | 指向公开 Releases 的 `/releases/latest`（禁止源码 ZIP） |

---

## 4. 构建、签名与公证 Release 安装包

### 4.1 打包并验证 Sparkle 嵌入与深度签名

```bash
DESKTOPHUB_SIGN_IDENTITY="Developer ID Application: <Your Team Name> (<TEAMID>)" \
WISP_HARDENED_RUNTIME=1 \
WISP_SHORT_VERSION="0.2.0" \
WISP_BUILD_VERSION="2" \
WISP_PUBLIC_ED_KEY="<YOUR_PUBLIC_ED_KEY>" \
WISP_UPDATE_CHANNEL_PUBLISHED=true \
./scripts/build-app.sh release
```

`scripts/build-app.sh` 会自动完成：
1. Release 编译 `DesktopHub` 与 `DesktopHubFinder.appex`；
2. 将 `Sparkle.framework`（含 `Versions/B/Sparkle`、`Autoupdate`、`Updater.app`、`XPCServices/Installer.xpc`、`XPCServices/Downloader.xpc`）完整嵌入 `Wisp.app/Contents/Frameworks/`；
3. 写入并核对 `@executable_path/../Frameworks` rpath 与 `otool -L` 链接关系；
4. 按 Sparkle 2 官方要求由内向外签名（`Downloader.xpc` → `Installer.xpc` → `Autoupdate` → `Updater.app` → `Sparkle.framework` → `DesktopHubFinder.appex` → `Wisp.app`），并执行 `codesign --verify --deep --strict`。

### 4.2 制作分发压缩包（ZIP 或 DMG）

推荐使用 `ditto` 生成保留符号链接和扩展属性的 ZIP（Sparkle 2 原生支持，解压速度最快）：

```bash
RELEASE_DIR="release-artifacts/0.2.0"
mkdir -p "$RELEASE_DIR"
ditto -c -k --sequesterRsrc --keepParent build/Wisp.app "$RELEASE_DIR/Wisp-0.2.0.zip"
```

如需同时提供面向首次下载用户的 DMG，可使用 `hdiutil create` 制作并单独签名公证。

### 4.3 提交 Apple 公证与装订票据（Notarization & Stapling）

```bash
xcrun notarytool submit "$RELEASE_DIR/Wisp-0.2.0.zip" \
  --keychain-profile "wisp-notary" \
  --wait

xcrun stapler staple build/Wisp.app
# 装订票据后重新压缩最终分发包，确保离线也可通过 Gatekeeper 校验
rm -f "$RELEASE_DIR/Wisp-0.2.0.zip"
ditto -c -k --sequesterRsrc --keepParent build/Wisp.app "$RELEASE_DIR/Wisp-0.2.0.zip"
spctl -a -vvv -t install build/Wisp.app
```

---

## 5. 生成更新日志与签名 `appcast.xml`

1. 在 `$RELEASE_DIR/` 中创建与安装包同名的更新说明文件 `Wisp-0.2.0.md`（或 `.html`），例如：

```markdown
### 新增
- 支持更多窗口布局方式
- 新增截图编辑功能

### 优化
- 降低后台内存占用
- 提升窗口切换流畅度

### 修复
- 修复部分场景下的窗口位置异常
```

2. 使用 Sparkle 官方 `generate_appcast` 自动计算文件大小、写入 `sparkle:edSignature` 并生成 `appcast.xml`：

```bash
"$SPARKLE_BIN/generate_appcast" \
  --download-url-prefix "https://github.com/KiZmzz/wisp/releases/download/v0.2.0/" \
  --link "https://github.com/KiZmzz/wisp/releases/tag/v0.2.0" \
  -o "$RELEASE_DIR/appcast.xml" \
  "$RELEASE_DIR"
```

3. 人工核对生成的 `$RELEASE_DIR/appcast.xml`：
   - `<sparkle:version>` 与 `CFBundleVersion` 一致；
   - `<sparkle:shortVersionString>` 与 `CFBundleShortVersionString` 一致；
   - `<sparkle:minimumSystemVersion>` 为 `26.0`；
   - `<enclosure>` 包含正确的 `url`、`length` 与 `sparkle:edSignature`；
   - `<description>` 包含真实更新日志。

---

## 6. 上传到 GitHub Releases 并验证匿名下载

1. 在 GitHub 仓库创建正式 Release（标签如 `v0.2.0`，勾选 **Set as the latest release**，不要勾选 Pre-release）。
2. 上传以下两个资产（文件名必须与 `SUFeedURL` 和 `appcast.xml` 中一致）：
   - `Wisp-0.2.0.zip`（以及可选的 `Wisp-0.2.0.dmg`）
   - `appcast.xml`
3. **匿名访问与签名验证**（确保未登录 GitHub 的普通用户可正常访问）：

```bash
# 验证 appcast.xml 匿名返回 200（跟踪重定向）
curl -fsSLI "https://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml" | grep -iE "^HTTP/|^content-length:"

# 验证下载包 URL 匿名可下载
curl -fsSLI "https://github.com/KiZmzz/wisp/releases/download/v0.2.0/Wisp-0.2.0.zip" | grep -iE "^HTTP/|^content-length:"

# 验证手动下载页面返回 200
curl -fsSLI "https://github.com/KiZmzz/wisp/releases/latest" | grep -i "^HTTP/"
```

4. 在一台干净测试机（或隔离用户目录）使用旧版 `Wisp.app` 通过「Wisp → 检查更新…」完成一次完整升级并核对版本号及用户配置完整保留。

---

## 7. 版本回退与故障处理

### 7.1 紧急撤回问题版本
- **方式 A（立即止血）**：将 GitHub Releases 中的上一个稳定版本重新设为 `Latest release`，并确保其资产中的 `appcast.xml` 只包含稳定版本条目；正在运行旧版的用户将立即不再收到问题版本推送。
- **方式 B（发布热修复版本）**：绝不复用旧版本号或降级构建号。应发布 `CFBundleShortVersionString = 0.2.1`、`CFBundleVersion = 3`（大于问题版本的 `2`），让已升级到 `0.2.0` 的用户也能平滑升级修复。

### 7.2 常见故障排查

| 现象 | 排查要点 |
| --- | --- |
| 客户端显示「开发预览版本」 | 检查 `Wisp.app/Contents/Info.plist` 中 `WispUpdateChannelPublished` 是否为 `true`、`SUPublicEDKey` 是否非空、`SUFeedURL` 是否为合法 HTTPS。 |
| 报错「安装包签名校验失败」 | 检查 `appcast.xml` 中的 `sparkle:edSignature` 是否对应**装订公证票据后重新打包**的最终 ZIP，且与 `SUPublicEDKey` 密钥对一致；检查新旧两个 `.app` 是否由同一 Team 的 Developer ID 签名。 |
| 报错「HTTP 404 / 403」 | 检查仓库是否已设为 Public（或已切到公开分发仓库）、Release 是否为 Latest（非 Draft/Pre-release）、资产中是否包含 `appcast.xml`。 |
| 应用无法启动（缺少 Sparkle） | 运行 `otool -L Wisp.app/Contents/MacOS/DesktopHub` 和 `ls Wisp.app/Contents/Frameworks/Sparkle.framework`，确认 `build-app.sh` 完整嵌入并通过 `codesign --verify --deep --strict`。 |
| 下载后未立即重启 | 核对是否有录屏、长截图、解压、工作台恢复或未保存偏好正在进行；Wisp 默认保护当前工作，待任务完成后可随时安装或退出时自动安装。 |
