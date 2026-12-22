import Foundation

/// Immutable metadata about the currently running application bundle.
/// Always read dynamically from `Info.plist` — never hardcoded.
public struct UpdateBundleVersion: Equatable, Sendable {
    public let shortVersion: String
    public let buildVersion: String
    public let bundleIdentifier: String
    public let isRunningFromAppBundle: Bool

    public init(
        shortVersion: String,
        buildVersion: String,
        bundleIdentifier: String,
        isRunningFromAppBundle: Bool
    ) {
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.bundleIdentifier = bundleIdentifier
        self.isRunningFromAppBundle = isRunningFromAppBundle
    }

    public static func from(bundle: Bundle) -> UpdateBundleVersion {
        let info = bundle.infoDictionary ?? [:]
        let short = (info["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (info["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (info["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? bundle.bundleIdentifier ?? "dev.local.DesktopHub"
        let isApp = bundle.bundleURL.pathExtension.lowercased() == "app"
        return UpdateBundleVersion(
            shortVersion: (short?.isEmpty == false ? short! : "0.0.0"),
            buildVersion: (build?.isEmpty == false ? build! : "0"),
            bundleIdentifier: id,
            isRunningFromAppBundle: isApp
        )
    }

    /// Display string such as `"0.1.0"` or `"0.1.0 (1)"`.
    public func formatted(includeBuild: Bool = false) -> String {
        if includeBuild && !buildVersion.isEmpty && buildVersion != shortVersion {
            return "\(shortVersion) (\(buildVersion))"
        }
        return shortVersion
    }
}

/// Strict URL trust validation for Wisp's official update feed and manual GitHub release page.
/// Never accepts arbitrary URLs extracted from error messages, never accepts source-code ZIPs,
/// and enforces HTTPS in production (allowing loopback HTTP only when an explicit local test
/// harness override is enabled).
public enum UpdateURLPolicy {
    public static let defaultFeedURLString = "https://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml"
    public static let defaultManualDownloadURLString = "https://github.com/KiZmzz/wisp/releases/latest"

    /// Validates an appcast feed URL. Production requires `https://` with a non-empty host.
    public static func validatedFeedURL(
        _ raw: String?,
        allowLoopbackHTTPForTesting: Bool = false
    ) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if scheme == "https" {
            return url
        }
        if allowLoopbackHTTPForTesting && scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return url
        }
        return nil
    }

    /// Validates the manual download URL opened when the user explicitly clicks
    /// "Download from GitHub ↗". Strictly requires HTTPS, rejects GitHub source-archive
    /// endpoints (`/archive/`, `/tarball/`, `/zipball/`), and rejects arbitrary hosts
    /// when a trusted host list is specified.
    public static func validatedManualDownloadURL(
        _ raw: String?,
        allowedHosts: Set<String> = ["github.com"]
    ) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if !allowedHosts.isEmpty && !allowedHosts.contains(host) {
            return nil
        }
        let lowerPath = url.path.lowercased()
        let forbiddenSegments = ["/archive/", "/tarball/", "/zipball/", ".tar.gz", ".zip"]
        if forbiddenSegments.contains(where: { lowerPath.contains($0) }) {
            return nil
        }
        if host == "github.com" {
            // Must point to a GitHub Releases page, never raw code/blob/tree/source download.
            let components = url.pathComponents.filter { $0 != "/" }
            guard components.count >= 3, components[2].lowercased() == "releases" else {
                return nil
            }
        }
        return url
    }
}

/// Independent update channel configuration read from `Info.plist` (or isolated test override).
/// Allows keeping source code private while publishing releases in either the main repo or
/// a dedicated public distribution repo without changing client logic.
public struct UpdateChannelConfiguration: Equatable, Sendable {
    public let channelPublished: Bool
    public let feedURL: URL?
    public let manualDownloadURL: URL
    public let publicEDKey: String?
    public let channelName: String

    public init(
        channelPublished: Bool,
        feedURL: URL?,
        manualDownloadURL: URL,
        publicEDKey: String?,
        channelName: String = "stable"
    ) {
        self.channelPublished = channelPublished
        self.feedURL = feedURL
        self.manualDownloadURL = manualDownloadURL
        let trimmedKey = publicEDKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.publicEDKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        self.channelName = channelName
    }

    /// True ONLY when an official public channel is explicitly marked open AND both a valid
    /// trusted feed URL and a non-empty EdDSA public key are configured.
    /// When false, Wisp enters development preview state and makes ZERO network requests.
    public var isChannelOpen: Bool {
        channelPublished && feedURL != nil && publicEDKey != nil
    }

    /// Reads configuration from bundle `Info.plist` with optional test-only environment overrides
    /// (`WISP_UPDATE_FEED_URL`, `WISP_UPDATE_PUBLIC_ED_KEY`, `WISP_UPDATE_CHANNEL_PUBLISHED`,
    /// `WISP_UPDATE_MANUAL_URL`). Never reads or stores private signing keys or GitHub tokens.
    public static func resolve(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UpdateChannelConfiguration {
        let info = bundle.infoDictionary ?? [:]
        let allowLoopback = environment["WISP_UPDATE_ALLOW_LOOPBACK_HTTP"] == "1"
            || (info["WispAllowLoopbackHTTPForTesting"] as? Bool == true)

        let publishedEnv = environment["WISP_UPDATE_CHANNEL_PUBLISHED"]
        let published: Bool
        if let publishedEnv {
            published = (publishedEnv == "1" || publishedEnv.lowercased() == "true")
        } else if let plistBool = info["WispUpdateChannelPublished"] as? Bool {
            published = plistBool
        } else {
            published = false
        }

        let rawFeed = environment["WISP_UPDATE_FEED_URL"]
            ?? (info["SUFeedURL"] as? String)
            ?? UpdateURLPolicy.defaultFeedURLString
        let feedURL = UpdateURLPolicy.validatedFeedURL(rawFeed, allowLoopbackHTTPForTesting: allowLoopback)

        let rawManual = environment["WISP_UPDATE_MANUAL_URL"]
            ?? (info["WispManualDownloadURL"] as? String)
            ?? UpdateURLPolicy.defaultManualDownloadURLString
        let fallbackManual = URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!
        let manualURL = UpdateURLPolicy.validatedManualDownloadURL(rawManual) ?? fallbackManual

        let rawKey = environment["WISP_UPDATE_PUBLIC_ED_KEY"]
            ?? (info["SUPublicEDKey"] as? String)
        let channelName = (info["WispUpdateChannel"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return UpdateChannelConfiguration(
            channelPublished: published,
            feedURL: feedURL,
            manualDownloadURL: manualURL,
            publicEDKey: rawKey,
            channelName: (channelName?.isEmpty == false ? channelName! : "stable")
        )
    }
}

/// Pure metadata for a discovered release from Sparkle's `SUAppcastItem`.
public struct UpdateReleaseInfo: Equatable, Sendable {
    public let shortVersion: String
    public let buildVersion: String
    public let contentLength: UInt64
    public let releaseNotes: String
    public let publishedAt: Date?
    public let isCritical: Bool
    public let isInformationalOnly: Bool

    public init(
        shortVersion: String,
        buildVersion: String,
        contentLength: UInt64 = 0,
        releaseNotes: String = "",
        publishedAt: Date? = nil,
        isCritical: Bool = false,
        isInformationalOnly: Bool = false
    ) {
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.contentLength = contentLength
        self.releaseNotes = releaseNotes
        self.publishedAt = publishedAt
        self.isCritical = isCritical
        self.isInformationalOnly = isInformationalOnly
    }

    public var formattedSize: String? {
        guard contentLength > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(contentLength), countStyle: .file)
    }

    /// Cleans inline HTML or Markdown release notes from an appcast item into readable
    /// plain text with preserved section headings and bullet points for native SwiftUI display.
    public static func cleanReleaseNotes(from raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Fast path: plain text / Markdown without HTML tags.
        guard trimmed.contains("<") && trimmed.contains(">") else {
            return trimmed
        }
        var text = trimmed
        let replacements: [(String, String)] = [
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)</p>", "\n\n"),
            ("(?i)</div>", "\n"),
            ("(?i)</tr>", "\n"),
            ("(?i)<h[1-6][^>]*>", "\n"),
            ("(?i)</h[1-6]>", "\n"),
            ("(?i)<li[^>]*>", "• "),
            ("(?i)</li>", "\n"),
            ("(?i)<[^>]+>", "")
        ]
        for (pattern, replacement) in replacements {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " ")
        ]
        for (entity, value) in entities {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var collapsed: [String] = []
        var previousBlank = true
        for line in lines {
            if line.isEmpty {
                if !previousBlank { collapsed.append("") }
                previousBlank = true
            } else {
                collapsed.append(line)
                previousBlank = false
            }
        }
        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Structured update error classification ensuring HTTP 403/404/429, network failures,
/// timeouts, stalls, parse errors, and signature errors are NEVER mislabeled as "up to date".
public enum UpdateErrorCategory: Equatable, Sendable {
    case channelUnavailable
    case checkTimedOut
    case downloadStalled
    case networkOffline
    case githubUnavailable(statusCode: Int?)
    case feedParseFailed
    case incompatibleSystem(detail: String)
    case downloadFailed
    case signatureInvalid
    case insufficientDiskSpace
    case installFailed
    case userCancelled
    case unknown

    public var isSecurityWarning: Bool {
        self == .signatureInvalid
    }

    public var canRetry: Bool {
        switch self {
        case .channelUnavailable, .userCancelled, .incompatibleSystem:
            return false
        case .checkTimedOut, .downloadStalled, .networkOffline, .githubUnavailable,
             .feedParseFailed, .downloadFailed, .signatureInvalid, .insufficientDiskSpace,
             .installFailed, .unknown:
            return true
        }
    }

    public var canOfferManualDownload: Bool {
        switch self {
        case .channelUnavailable, .userCancelled:
            return false
        default:
            return true
        }
    }

    public func alertTitle(english: Bool) -> String {
        switch self {
        case .signatureInvalid:
            return english ? "Update Security Verification Failed" : "更新安全校验未通过"
        case .insufficientDiskSpace:
            return english ? "Not Enough Disk Space" : "磁盘空间不足"
        case .incompatibleSystem:
            return english ? "Update Not Compatible With This Mac" : "此更新与当前系统不兼容"
        default:
            return english ? "Unable to Update Wisp" : "暂时无法更新 Wisp"
        }
    }

    public func alertMessage(english: Bool) -> String {
        switch self {
        case .channelUnavailable:
            return english
                ? "Online updates are not enabled for this development preview build. Once official releases are published, you can update directly from Wisp."
                : "当前为开发预览版本，暂未开放在线更新。正式版本发布后即可通过 Wisp 获取更新。"
        case .checkTimedOut:
            return english
                ? "Checking for updates timed out after 15 seconds. Check your network connection and try again, or download the latest version from GitHub."
                : "检查更新超过 15 秒无响应。请检查网络连接后重试，或前往 GitHub 下载最新版本手动安装。"
        case .downloadStalled:
            return english
                ? "The download had no progress for 30 seconds and was stopped. Try again, or download the latest version from GitHub."
                : "下载连续 30 秒没有进度，已停止本次下载。请重试，或前往 GitHub 下载最新版本手动安装。"
        case .networkOffline:
            return english
                ? "Check your network connection and try again, or download the latest version from GitHub."
                : "请检查网络连接后重试，或前往 GitHub 下载最新版本手动安装。"
        case .githubUnavailable(let code):
            if let code {
                return english
                    ? "GitHub returned an error (HTTP \(code)). Try again later, or download the latest version from GitHub."
                    : "GitHub 更新服务暂时不可用（HTTP \(code)）。请稍后重试，或前往 GitHub 下载最新版本手动安装。"
            }
            return english
                ? "The GitHub release service is temporarily unavailable. Try again later, or download the latest version from GitHub."
                : "GitHub 更新服务暂时不可用。请稍后重试，或前往 GitHub 下载最新版本手动安装。"
        case .feedParseFailed:
            return english
                ? "The update feed could not be read. Try again later, or download the latest version from GitHub."
                : "更新订阅信息解析失败。请稍后重试，或前往 GitHub 下载最新版本手动安装。"
        case .incompatibleSystem(let detail):
            return english
                ? "A newer release exists, but it is not compatible with this Mac (\(detail)). Your current version of Wisp remains ready to use."
                : "发现新版本，但与当前系统或硬件不兼容（\(detail)）。当前版本的 Wisp 仍可继续正常使用。"
        case .downloadFailed:
            return english
                ? "Downloading the update package failed. Check your network connection and try again, or download the latest version from GitHub."
                : "安装包下载失败。请检查网络连接后重试，或前往 GitHub 下载最新版本手动安装。"
        case .signatureInvalid:
            return english
                ? "The downloaded update failed cryptographic signature verification and has been blocked for your safety. Do not install unverified packages; download directly from the official GitHub Releases page."
                : "安装包签名校验失败，已阻止安装以保护系统安全。请勿安装未经验证的安装包，可前往官方 GitHub Releases 页面重新下载。"
        case .insufficientDiskSpace:
            return english
                ? "There is not enough free disk space to download or extract this update. Free up disk space and try again, or install manually from GitHub."
                : "可用磁盘空间不足，无法完成下载或解压。请释放磁盘空间后重试，或前往 GitHub 手动下载安装。"
        case .installFailed:
            return english
                ? "Installing the update did not complete. Your previous version of Wisp is intact and ready to use. You can try again or download the latest version from GitHub."
                : "安装新版本失败，原有可用版本已完整保留。你可以重试，或前往 GitHub 下载最新版本手动安装。"
        case .userCancelled:
            return english ? "Update cancelled." : "已取消更新。"
        case .unknown:
            return english
                ? "Check your network connection and try again, or download the latest version from GitHub."
                : "请检查网络连接后重试，或前往 GitHub 下载最新版本手动安装。"
        }
    }

    public func inlineSummary(english: Bool) -> String {
        switch self {
        case .channelUnavailable:
            return english ? "Development preview — updates not open yet" : "开发预览版本，暂未开放在线更新"
        case .checkTimedOut:
            return english ? "Update check timed out" : "检查更新超时"
        case .downloadStalled:
            return english ? "Download stalled — no progress for 30s" : "下载停滞（超过 30 秒无进度）"
        case .networkOffline:
            return english ? "Network unavailable" : "网络连接不可用"
        case .githubUnavailable(let code):
            if let code {
                return english ? "GitHub service error (HTTP \(code))" : "GitHub 服务异常（HTTP \(code)）"
            }
            return english ? "GitHub service unavailable" : "GitHub 服务异常"
        case .feedParseFailed:
            return english ? "Update feed could not be parsed" : "更新订阅解析失败"
        case .incompatibleSystem:
            return english ? "Newer version requires a newer macOS or different Mac" : "新版本与当前系统不兼容"
        case .downloadFailed:
            return english ? "Package download failed" : "安装包下载失败"
        case .signatureInvalid:
            return english ? "Blocked: signature verification failed" : "已阻止：安装包签名校验失败"
        case .insufficientDiskSpace:
            return english ? "Not enough disk space" : "磁盘空间不足"
        case .installFailed:
            return english ? "Installation failed (current version kept)" : "安装失败（已保留旧版本）"
        case .userCancelled:
            return english ? "Update cancelled" : "已取消更新"
        case .unknown:
            return english ? "Update failed" : "更新失败"
        }
    }
}

/// Pure classifier translating `NSError`s from Sparkle 2, `NSURLErrorDomain`, `NSCocoaErrorDomain`,
/// POSIX errors, and HTTP status codes into `UpdateErrorCategory`.
public enum UpdateErrorClassifier {
    public static let sparkleErrorDomain = "SUSparkleErrorDomain"
    public static let noUpdateFoundReasonKey = "SPUNoUpdateFoundReasonKey"

    /// Sparkle `SPUNoUpdateFoundReason` raw values (from `SUErrors.h`).
    public enum NoUpdateReason: Int {
        case unknown = 0
        case onLatestVersion = 1
        case onNewerThanLatestVersion = 2
        case systemIsTooOld = 3
        case systemIsTooNew = 4
        case hardwareDoesNotSupportARM64 = 5
    }

    public static func classifyNoUpdateError(_ error: NSError) -> UpdateErrorCategory? {
        if let raw = error.userInfo[noUpdateFoundReasonKey] as? Int,
           let reason = NoUpdateReason(rawValue: raw) {
            switch reason {
            case .onLatestVersion, .onNewerThanLatestVersion:
                return nil // Truly up to date
            case .systemIsTooOld:
                return .incompatibleSystem(detail: "macOS version too old")
            case .systemIsTooNew:
                return .incompatibleSystem(detail: "macOS version too new")
            case .hardwareDoesNotSupportARM64:
                return .incompatibleSystem(detail: "Apple Silicon required")
            case .unknown:
                return nil
            }
        }
        return nil
    }

    public static func classify(_ error: NSError) -> UpdateErrorCategory {
        // Inspect nested underlying errors first for HTTP status / disk full / network causes.
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError

        if isUserCancelled(error) || (underlying.map(isUserCancelled) ?? false) {
            return .userCancelled
        }
        if isOutOfSpace(error) || (underlying.map(isOutOfSpace) ?? false) {
            return .insufficientDiskSpace
        }
        if let status = extractHTTPStatusCode(from: error) ?? underlying.flatMap(extractHTTPStatusCode(from:)) {
            if status == 403 || status == 404 || status == 429 || (500...599).contains(status) {
                return .githubUnavailable(statusCode: status)
            }
        }

        if error.domain == sparkleErrorDomain {
            switch error.code {
            case 1, 2, 3001, 3002: // SUNoPublicDSAFoundError, SUInsufficientSigningError, SUSignatureError, SUValidationError
                return .signatureInvalid
            case 3, 4, 5, 6, 7: // SUInsecureFeedURLError, SUInvalidFeedURLError, etc.
                return .channelUnavailable
            case 1000, 1002, 1004: // SUAppcastParseError, SUAppcastError, SUResumeAppcastError
                if let underlying {
                    let sub = classify(underlying)
                    if sub != .unknown { return sub }
                }
                return .feedParseFailed
            case 1001: // SUNoUpdateError
                if let incompatible = classifyNoUpdateError(error) {
                    return incompatible
                }
                return .unknown
            case 2000, 2001: // SUTemporaryDirectoryError, SUDownloadError
                if let underlying {
                    let sub = classify(underlying)
                    if sub != .unknown { return sub }
                }
                return .downloadFailed
            case 3000, 4000, 4001, 4002, 4003, 4004, 4005, 4006, 4008, 4009, 4010, 4012, 1003, 1005:
                return .installFailed
            case 4007: // SUInstallationCanceledError
                return .userCancelled
            default:
                break
            }
        }

        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorCancelled:
                return .userCancelled
            case NSURLErrorTimedOut:
                return .checkTimedOut
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorInternationalRoamingOff,
                 NSURLErrorDataNotAllowed, NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorCannotLoadFromNetwork:
                return .networkOffline
            default:
                return .downloadFailed
            }
        }

        if let underlying {
            let nested = classify(underlying)
            if nested != .unknown { return nested }
        }

        let desc = error.localizedDescription.lowercased()
        if desc.contains("403") { return .githubUnavailable(statusCode: 403) }
        if desc.contains("404") { return .githubUnavailable(statusCode: 404) }
        if desc.contains("429") { return .githubUnavailable(statusCode: 429) }
        if desc.contains("signature") || desc.contains("eddsa") || desc.contains("code sign") {
            return .signatureInvalid
        }
        if desc.contains("no space") || desc.contains("disk full") {
            return .insufficientDiskSpace
        }
        if desc.contains("xml") || desc.contains("appcast") || desc.contains("parse") {
            return .feedParseFailed
        }
        return .unknown
    }

    private static func isUserCancelled(_ error: NSError) -> Bool {
        (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) ||
        (error.domain == sparkleErrorDomain && error.code == 4007) ||
        (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
    }

    private static func isOutOfSpace(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) ||
        (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC))
    }

    private static func extractHTTPStatusCode(from error: NSError) -> Int? {
        for key in ["SUSparkleHTTPStatusCode", "HTTPStatusCode", "statusCode", "NSHTTPStatusCode"] {
            if let value = error.userInfo[key] as? Int, (100...599).contains(value) {
                return value
            }
            if let num = error.userInfo[key] as? NSNumber, (100...599).contains(num.intValue) {
                return num.intValue
            }
        }
        return nil
    }
}

/// Pure daily automatic-check throttle and onboarding gate policy (Section 4 & Round 2 P0-1).
/// Tracks last automatic attempt timestamp independently from last successful check timestamp
/// so failed background checks NEVER trigger rapid retry loops.
public enum UpdateCheckSchedulerPolicy {
    /// Minimum interval between automatic background checks (24 hours = at most once per day).
    public static let dailyInterval: TimeInterval = 24 * 60 * 60

    /// Returns the most recent timestamp governing automatic-check rate limiting:
    /// the later of the last automatic check attempt (including failed attempts) and
    /// the last successful check (for backward compatibility with older preferences).
    public static func effectiveThrottleReference(
        lastCheckedAt: Date?,
        lastAutoAttemptAt: Date?
    ) -> Date? {
        switch (lastCheckedAt, lastAutoAttemptAt) {
        case (nil, nil): return nil
        case (let checked?, nil): return checked
        case (nil, let attempt?): return attempt
        case (let checked?, let attempt?): return max(checked, attempt)
        }
    }

    public static func shouldPerformAutomaticCheck(
        onboardingCompleted: Bool,
        preferencesLoadFailed: Bool,
        autoCheckEnabled: Bool,
        channelOpen: Bool,
        lastCheckedAt: Date?,
        lastAutoAttemptAt: Date? = nil,
        now: Date = Date(),
        interval: TimeInterval = dailyInterval
    ) -> Bool {
        guard onboardingCompleted, !preferencesLoadFailed, autoCheckEnabled, channelOpen else {
            return false
        }
        guard let reference = effectiveThrottleReference(
            lastCheckedAt: lastCheckedAt,
            lastAutoAttemptAt: lastAutoAttemptAt
        ) else {
            return true
        }
        let elapsed = now.timeIntervalSince(reference)
        // Guard against large backwards system clock jumps (> 1 hour) while ignoring minor NTP drift.
        return elapsed >= interval || elapsed < -3600
    }

    public static func nextAutomaticCheckDelay(
        lastCheckedAt: Date?,
        lastAutoAttemptAt: Date? = nil,
        now: Date = Date(),
        interval: TimeInterval = dailyInterval,
        initialLaunchGrace: TimeInterval = 30
    ) -> TimeInterval {
        guard let reference = effectiveThrottleReference(
            lastCheckedAt: lastCheckedAt,
            lastAutoAttemptAt: lastAutoAttemptAt
        ) else {
            return initialLaunchGrace
        }
        let elapsed = now.timeIntervalSince(reference)
        if elapsed >= interval || elapsed < -3600 {
            return initialLaunchGrace
        }
        if elapsed < 0 {
            // Minor clock rollback (within 1 hour): wait full interval rather than retrying early.
            return max(initialLaunchGrace, interval)
        }
        return max(initialLaunchGrace, interval - elapsed)
    }
}

/// Active Wisp workflows that MUST prevent immediate restart/installation until completed
/// or deferred by the user (Sections 8 & 13.3).
public enum UpdateInstallBlocker: String, CaseIterable, Hashable, Sendable {
    case recording
    case longCapture
    case captureEditing
    case ocrOrTranslation
    case archiveOperation
    case fileTransfer
    case workbenchOrFocus
    case onboarding
    case savingPreferences

    public func title(english: Bool) -> String {
        switch self {
        case .recording: return english ? "Screen recording" : "屏幕录制"
        case .longCapture: return english ? "Scrolling capture stitching" : "长截图拼接"
        case .captureEditing: return english ? "Screenshot annotation" : "截图编辑"
        case .ocrOrTranslation: return english ? "OCR or translation" : "文字识别或翻译"
        case .archiveOperation: return english ? "Archive compression or extraction" : "文件压缩与解压"
        case .fileTransfer: return english ? "File copy or move" : "文件复制与移动"
        case .workbenchOrFocus: return english ? "Workbench or Focus Mode restore" : "工作台切换与恢复"
        case .onboarding: return english ? "Setup Assistant" : "首次配置引导"
        case .savingPreferences: return english ? "Saving configuration" : "配置文件保存"
        }
    }

    public static func describe(_ blockers: [UpdateInstallBlocker], english: Bool) -> String {
        let separator = english ? ", " : "、"
        return blockers.map { $0.title(english: english) }.joined(separator: separator)
    }
}
