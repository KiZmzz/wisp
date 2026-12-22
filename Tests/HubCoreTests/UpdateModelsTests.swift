import XCTest
@testable import HubCore

final class UpdateModelsTests: XCTestCase {

    // MARK: - URL Policy & Trust

    func testFeedURLRequiresHTTPSUnlessLoopbackTestingEnabled() {
        XCTAssertNotNil(UpdateURLPolicy.validatedFeedURL("https://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml"))
        XCTAssertNotNil(UpdateURLPolicy.validatedFeedURL("https://github.com/KiZmzz/wisp-releases/releases/latest/download/appcast.xml"))

        // Plain HTTP rejected in production
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL("http://github.com/KiZmzz/wisp/releases/latest/download/appcast.xml"))
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL("http://127.0.0.1:8080/appcast.xml", allowLoopbackHTTPForTesting: false))
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL("file:///tmp/appcast.xml"))
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL("javascript:alert(1)"))
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL(""))

        // Loopback HTTP allowed ONLY when explicit testing override is enabled
        XCTAssertNotNil(UpdateURLPolicy.validatedFeedURL("http://127.0.0.1:18080/appcast.xml", allowLoopbackHTTPForTesting: true))
        XCTAssertNotNil(UpdateURLPolicy.validatedFeedURL("http://localhost:18080/appcast.xml", allowLoopbackHTTPForTesting: true))
        // Non-loopback HTTP still rejected even when loopback testing is enabled
        XCTAssertNil(UpdateURLPolicy.validatedFeedURL("http://example.com/appcast.xml", allowLoopbackHTTPForTesting: true))
    }

    func testManualDownloadURLRejectsSourceArchivesAndUntrustedHosts() {
        // Official release page accepted
        let official = UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/releases/latest")
        XCTAssertEqual(official?.absoluteString, "https://github.com/KiZmzz/wisp/releases/latest")

        // Separate public distribution repo releases page accepted
        let distRepo = UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp-releases/releases/latest")
        XCTAssertEqual(distRepo?.absoluteString, "https://github.com/KiZmzz/wisp-releases/releases/latest")

        // Reject source-code ZIP / tarball / archive links
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/archive/refs/heads/main.zip"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/archive/refs/tags/v0.2.0.tar.gz"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/tarball/main"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/zipball/main"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/releases/download/v0.2.0/source.zip"))

        // Reject repo root / non-releases pages on github.com
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://github.com/KiZmzz/wisp/issues"))

        // Reject HTTP & untrusted hosts (never trust arbitrary URLs from error payloads)
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("http://github.com/KiZmzz/wisp/releases/latest"))
        XCTAssertNil(UpdateURLPolicy.validatedManualDownloadURL("https://evil.example.com/KiZmzz/wisp/releases/latest"))
    }

    // MARK: - Channel Configuration

    func testChannelOpenRequiresPublishedFlagFeedAndPublicEDKey() {
        let feed = URL(string: UpdateURLPolicy.defaultFeedURLString)!
        let manual = URL(string: UpdateURLPolicy.defaultManualDownloadURLString)!

        // Private / unreleased default
        let preview = UpdateChannelConfiguration(
            channelPublished: false,
            feedURL: feed,
            manualDownloadURL: manual,
            publicEDKey: nil
        )
        XCTAssertFalse(preview.isChannelOpen)

        // Published true without public key -> still closed (never run unsigned Sparkle feed)
        let noKey = UpdateChannelConfiguration(
            channelPublished: true,
            feedURL: feed,
            manualDownloadURL: manual,
            publicEDKey: "   "
        )
        XCTAssertFalse(noKey.isChannelOpen)

        // Published true with feed + public key -> open
        let open = UpdateChannelConfiguration(
            channelPublished: true,
            feedURL: feed,
            manualDownloadURL: manual,
            publicEDKey: "dGVzdC1wdWJsaWMta2V5"
        )
        XCTAssertTrue(open.isChannelOpen)
    }

    func testChannelResolveSupportsDedicatedPublicReleaseRepoOverride() {
        let env: [String: String] = [
            "WISP_UPDATE_CHANNEL_PUBLISHED": "1",
            "WISP_UPDATE_FEED_URL": "https://github.com/KiZmzz/wisp-releases/releases/latest/download/appcast.xml",
            "WISP_UPDATE_MANUAL_URL": "https://github.com/KiZmzz/wisp-releases/releases/latest",
            "WISP_UPDATE_PUBLIC_ED_KEY": "ZmFrZS1lZC1rZXk="
        ]
        let config = UpdateChannelConfiguration.resolve(bundle: .main, environment: env)
        XCTAssertTrue(config.isChannelOpen)
        XCTAssertEqual(config.feedURL?.absoluteString, "https://github.com/KiZmzz/wisp-releases/releases/latest/download/appcast.xml")
        XCTAssertEqual(config.manualDownloadURL.absoluteString, "https://github.com/KiZmzz/wisp-releases/releases/latest")
        XCTAssertEqual(config.publicEDKey, "ZmFrZS1lZC1rZXk=")
    }

    func testChannelResolveFallsBackToDefaultManualURLWhenOverrideIsUntrusted() {
        let env: [String: String] = [
            "WISP_UPDATE_MANUAL_URL": "https://evil.example.com/archive/main.zip"
        ]
        let config = UpdateChannelConfiguration.resolve(bundle: .main, environment: env)
        XCTAssertEqual(config.manualDownloadURL.absoluteString, UpdateURLPolicy.defaultManualDownloadURLString)
    }

    // MARK: - Release Notes Cleaning

    func testCleanReleaseNotesConvertsHTMLAndPreservesMarkdown() {
        let html = """
        <h3>新增</h3>
        <ul><li>支持更多窗口布局方式</li><li>新增截图编辑功能</li></ul>
        <p>修复 &amp; 优化 &lt;性能&gt;</p>
        """
        let cleaned = UpdateReleaseInfo.cleanReleaseNotes(from: html)
        XCTAssertTrue(cleaned.contains("新增"))
        XCTAssertTrue(cleaned.contains("• 支持更多窗口布局方式"))
        XCTAssertTrue(cleaned.contains("• 新增截图编辑功能"))
        XCTAssertTrue(cleaned.contains("修复 & 优化 <性能>"))
        XCTAssertFalse(cleaned.contains("<li>"))

        let markdown = "新增\n• 窗口布局优化\n• 降低后台内存占用"
        XCTAssertEqual(UpdateReleaseInfo.cleanReleaseNotes(from: markdown), markdown)
    }

    // MARK: - Error Classification

    func testErrorClassifierDistinguishesAllFailureCategories() {
        // GitHub HTTP 403 / 404 / 429 / 503 MUST NEVER be misclassified as up-to-date
        for code in [403, 404, 429, 503] {
            let err = NSError(
                domain: UpdateErrorClassifier.sparkleErrorDomain,
                code: 1002,
                userInfo: ["SUSparkleHTTPStatusCode": code]
            )
            XCTAssertEqual(UpdateErrorClassifier.classify(err), .githubUnavailable(statusCode: code))
        }

        // Network offline
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(UpdateErrorClassifier.classify(offline), .networkOffline)

        // Check timed out
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertEqual(UpdateErrorClassifier.classify(timeout), .checkTimedOut)

        // Feed parse error
        let parse = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 1000)
        XCTAssertEqual(UpdateErrorClassifier.classify(parse), .feedParseFailed)

        // Download error
        let download = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 2001)
        XCTAssertEqual(UpdateErrorClassifier.classify(download), .downloadFailed)

        // Signature verification error (security warning!)
        let sig = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 3001)
        let sigCategory = UpdateErrorClassifier.classify(sig)
        XCTAssertEqual(sigCategory, .signatureInvalid)
        XCTAssertTrue(sigCategory.isSecurityWarning)

        // Disk full (Cocoa and POSIX ENOSPC)
        let cocoaSpace = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        XCTAssertEqual(UpdateErrorClassifier.classify(cocoaSpace), .insufficientDiskSpace)
        let posixSpace = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        XCTAssertEqual(UpdateErrorClassifier.classify(posixSpace), .insufficientDiskSpace)

        // User cancel
        let userCancel = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertEqual(UpdateErrorClassifier.classify(userCancel), .userCancelled)
        let sparkleCancel = NSError(domain: UpdateErrorClassifier.sparkleErrorDomain, code: 4007)
        XCTAssertEqual(UpdateErrorClassifier.classify(sparkleCancel), .userCancelled)

        // Up-to-date vs incompatible macOS/hardware
        let onLatest = NSError(
            domain: UpdateErrorClassifier.sparkleErrorDomain,
            code: 1001,
            userInfo: [UpdateErrorClassifier.noUpdateFoundReasonKey: 1]
        )
        XCTAssertNil(UpdateErrorClassifier.classifyNoUpdateError(onLatest))

        let tooOld = NSError(
            domain: UpdateErrorClassifier.sparkleErrorDomain,
            code: 1001,
            userInfo: [UpdateErrorClassifier.noUpdateFoundReasonKey: 3]
        )
        if case .incompatibleSystem = UpdateErrorClassifier.classifyNoUpdateError(tooOld) {
            // expected
        } else {
            XCTFail("Expected .incompatibleSystem for systemIsTooOld")
        }

        let arm64Only = NSError(
            domain: UpdateErrorClassifier.sparkleErrorDomain,
            code: 1001,
            userInfo: [UpdateErrorClassifier.noUpdateFoundReasonKey: 5]
        )
        if case .incompatibleSystem = UpdateErrorClassifier.classifyNoUpdateError(arm64Only) {
            // expected
        } else {
            XCTFail("Expected .incompatibleSystem for hardwareDoesNotSupportARM64")
        }
    }

    // MARK: - Daily Scheduler Policy

    func testAutoCheckSchedulerHonorsOnboardingAndDailyThrottle() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Blocked while onboarding is incomplete
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: false,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: nil,
            now: now
        ))

        // Blocked when preferences failed to load
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: true,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: nil,
            now: now
        ))

        // Blocked when channel is closed (preview build)
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: false,
            lastCheckedAt: nil,
            now: now
        ))

        // Blocked when user disabled auto check
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: false,
            channelOpen: true,
            lastCheckedAt: nil,
            now: now
        ))

        // Allowed when never checked
        XCTAssertTrue(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: nil,
            now: now
        ))

        // Throttled if checked 12 hours ago
        let twelveHoursAgo = now.addingTimeInterval(-12 * 3600)
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: twelveHoursAgo,
            now: now
        ))

        // Allowed if checked 25 hours ago
        let twentyFiveHoursAgo = now.addingTimeInterval(-25 * 3600)
        XCTAssertTrue(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: twentyFiveHoursAgo,
            now: now
        ))

        // P0-1: Failed automatic attempt 1 hour ago MUST throttle even when lastCheckedAt is nil or >24h old
        let oneHourAgo = now.addingTimeInterval(-3600)
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: nil,
            lastAutoAttemptAt: oneHourAgo,
            now: now
        ))
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: twentyFiveHoursAgo,
            lastAutoAttemptAt: oneHourAgo,
            now: now
        ))
        let remainingDelay = UpdateCheckSchedulerPolicy.nextAutomaticCheckDelay(
            lastCheckedAt: nil,
            lastAutoAttemptAt: oneHourAgo,
            now: now,
            initialLaunchGrace: 30
        )
        XCTAssertEqual(remainingDelay, 23 * 3600, accuracy: 1.0)

        // Minor clock rollback (30 min behind last attempt) waits full 24h rather than retrying early
        let minorFutureAttempt = now.addingTimeInterval(1800)
        XCTAssertFalse(UpdateCheckSchedulerPolicy.shouldPerformAutomaticCheck(
            onboardingCompleted: true,
            preferencesLoadFailed: false,
            autoCheckEnabled: true,
            channelOpen: true,
            lastCheckedAt: nil,
            lastAutoAttemptAt: minorFutureAttempt,
            now: now
        ))
        let minorRollbackDelay = UpdateCheckSchedulerPolicy.nextAutomaticCheckDelay(
            lastCheckedAt: nil,
            lastAutoAttemptAt: minorFutureAttempt,
            now: now,
            initialLaunchGrace: 30
        )
        XCTAssertEqual(minorRollbackDelay, 24 * 3600, accuracy: 1.0)
    }

    // MARK: - HubPreferences Backward Compatibility

    func testPreferencesDecodeLegacyJSONWithoutUpdateFields() throws {
        // Simulate an older Wisp / DesktopHub preferences.json without the new update keys
        let legacy = HubPreferences()
        let encoded = try JSONEncoder().encode(legacy)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        obj.removeValue(forKey: "autoCheckUpdates")
        obj.removeValue(forKey: "lastUpdateCheckAt")
        obj.removeValue(forKey: "skippedUpdateVersion")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)

        let decoded = try JSONDecoder().decode(HubPreferences.self, from: legacyData)
        XCTAssertTrue(decoded.autoCheckUpdates)
        XCTAssertNil(decoded.lastUpdateCheckAt)
        XCTAssertNil(decoded.skippedUpdateVersion)
    }

    func testPreferencesRoundTripUpdateFields() throws {
        var prefs = HubPreferences()
        prefs.autoCheckUpdates = false
        prefs.lastUpdateCheckAt = Date(timeIntervalSince1970: 1_797_000_000)
        prefs.skippedUpdateVersion = "42"

        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
        XCTAssertFalse(decoded.autoCheckUpdates)
        XCTAssertEqual(decoded.lastUpdateCheckAt?.timeIntervalSince1970 ?? 0, 1_797_000_000, accuracy: 0.001)
        XCTAssertEqual(decoded.skippedUpdateVersion, "42")
    }

    func testInstallBlockersHaveBilingualDescriptions() {
        XCTAssertEqual(UpdateInstallBlocker.allCases.count, 9)
        for blocker in UpdateInstallBlocker.allCases {
            XCTAssertFalse(blocker.title(english: false).isEmpty)
            XCTAssertFalse(blocker.title(english: true).isEmpty)
        }
        let zh = UpdateInstallBlocker.describe([.recording, .archiveOperation], english: false)
        XCTAssertTrue(zh.contains("屏幕录制"))
        XCTAssertTrue(zh.contains("文件压缩与解压"))
        let en = UpdateInstallBlocker.describe([.recording, .archiveOperation], english: true)
        XCTAssertTrue(en.contains("Screen recording"))
        XCTAssertTrue(en.contains("Archive compression or extraction"))
    }
}
