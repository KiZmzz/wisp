import XCTest
@testable import HubCore

final class OnboardingTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisp-onboarding-core-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Defaults

    func testRecommendedModulesMatchProductSpec() {
        let expected: Set<HubModule> = [.launcher, .switcher, .layout, .capture, .recorder, .files, .shelf]
        XCTAssertEqual(OnboardingPermissionPlanner.recommendedModules, expected)
        XCTAssertEqual(HubModule.allCases.count, 9)
        XCTAssertFalse(expected.contains(.dock))
        XCTAssertFalse(expected.contains(.mouse))
    }

    // MARK: - Exhaustive 512-Combination Permission Matrix

    func testAll512ModuleCombinationsUnderDefaultContext() {
        verifyAll512Combinations(context: OnboardingPermissionContext())
    }

    func testAll512ModuleCombinationsUnderAlternateContexts() {
        verifyAll512Combinations(context: OnboardingPermissionContext(
            launcherPinchEnabled: true,
            dockShowsTrash: false,
            dockPreviewOnHover: false
        ))
        verifyAll512Combinations(context: OnboardingPermissionContext(
            launcherPinchEnabled: true,
            dockShowsTrash: false,
            dockPreviewOnHover: true
        ))
    }

    private func verifyAll512Combinations(context: OnboardingPermissionContext) {
        let allModules = HubModule.allCases
        XCTAssertEqual(allModules.count, 9)

        let totalMasks = 1 << allModules.count // 512
        XCTAssertEqual(totalMasks, 512)

        for mask in 0..<totalMasks {
            var enabled = Set<HubModule>()
            for (bit, module) in allModules.enumerated() where (mask & (1 << bit)) != 0 {
                enabled.insert(module)
            }

            let plan = OnboardingPermissionPlanner.plan(for: enabled, context: context)
            let combined = plan.required + plan.optional

            // 1. Every permission kind appears at most once across required + optional.
            let kinds = combined.map(\.kind)
            XCTAssertEqual(Set(kinds).count, kinds.count, "Duplicate permission in mask \(mask): \(kinds)")
            XCTAssertEqual(plan.all, combined)
            XCTAssertEqual(plan.isEmpty, combined.isEmpty)

            // 2. Priorities match their buckets strictly.
            XCTAssertTrue(plan.required.allSatisfy { $0.priority == .required })
            XCTAssertTrue(plan.optional.allSatisfy { $0.priority == .optional })

            // 3. No disabled module ever appears in any permission item.
            for item in combined {
                XCTAssertTrue(Set(item.allModules).isSubset(of: enabled),
                              "Disabled module leaked into \(item.kind) for mask \(mask)")
                XCTAssertTrue(Set(item.requiredModules).isSubset(of: enabled))
                XCTAssertTrue(Set(item.optionalModules).isSubset(of: enabled))
                XCTAssertFalse(item.allModules.isEmpty)

                // Bilingual copy must always be populated.
                XCTAssertFalse(item.kind.title(english: false).isEmpty)
                XCTAssertFalse(item.kind.title(english: true).isEmpty)
                XCTAssertFalse(item.purposeSummary(english: false).isEmpty)
                XCTAssertFalse(item.purposeSummary(english: true).isEmpty)
                XCTAssertFalse(item.declineImpact(english: false).isEmpty)
                XCTAssertFalse(item.declineImpact(english: true).isEmpty)
            }

            // 4. Verify exact ground-truth rules per permission kind.
            let axRequired = !enabled.isDisjoint(with: [.switcher, .layout, .mouse])
            let axOptionalOnly = !axRequired && (
                enabled.contains(.capture) ||
                enabled.contains(.dock) ||
                (enabled.contains(.launcher) && context.launcherPinchEnabled)
            )
            assertPermission(.accessibility, required: axRequired, optionalOnly: axOptionalOnly, in: plan, mask: mask)

            let screenRequired = !enabled.isDisjoint(with: [.capture, .recorder])
            let screenOptionalOnly = !screenRequired && (
                enabled.contains(.switcher) ||
                (enabled.contains(.dock) && context.dockPreviewOnHover)
            )
            assertPermission(.screenRecording, required: screenRequired, optionalOnly: screenOptionalOnly, in: plan, mask: mask)

            let finderRequired = enabled.contains(.files)
            assertPermission(.finderExtension, required: finderRequired, optionalOnly: false, in: plan, mask: mask)

            let micOptional = enabled.contains(.recorder)
            assertPermission(.microphone, required: false, optionalOnly: micOptional, in: plan, mask: mask)

            let fdaOptional = enabled.contains(.dock) && context.dockShowsTrash
            assertPermission(.fullDiskAccess, required: false, optionalOnly: fdaOptional, in: plan, mask: mask)
        }
    }

    private func assertPermission(
        _ kind: OnboardingPermissionKind,
        required: Bool,
        optionalOnly: Bool,
        in plan: OnboardingPermissionPlan,
        mask: Int
    ) {
        let inRequired = plan.required.contains { $0.kind == kind }
        let inOptional = plan.optional.contains { $0.kind == kind }
        XCTAssertEqual(inRequired, required, "Unexpected required state for \(kind) at mask \(mask)")
        XCTAssertEqual(inOptional, optionalOnly, "Unexpected optional state for \(kind) at mask \(mask)")
    }

    // MARK: - Key Concrete Combinations

    func testRepresentativeModuleCombinations() {
        // 0 modules -> no permissions
        XCTAssertTrue(OnboardingPermissionPlanner.plan(for: []).isEmpty)

        // Shelf only -> no permissions
        XCTAssertTrue(OnboardingPermissionPlanner.plan(for: [.shelf]).isEmpty)

        // Launcher only (default pinch off) -> no permissions
        XCTAssertTrue(OnboardingPermissionPlanner.plan(for: [.launcher]).isEmpty)

        // Launcher with pinch enabled -> optional Accessibility only
        let pinchPlan = OnboardingPermissionPlanner.plan(
            for: [.launcher],
            context: OnboardingPermissionContext(launcherPinchEnabled: true)
        )
        XCTAssertTrue(pinchPlan.required.isEmpty)
        XCTAssertEqual(pinchPlan.optional.map(\.kind), [.accessibility])

        // Dock only -> 0 required, 3 optional
        let dockPlan = OnboardingPermissionPlanner.plan(for: [.dock])
        XCTAssertTrue(dockPlan.required.isEmpty)
        XCTAssertEqual(dockPlan.optional.map(\.kind), [.accessibility, .screenRecording, .fullDiskAccess])

        // Switcher + Capture -> deduplicated & promoted to required
        let scPlan = OnboardingPermissionPlanner.plan(for: [.switcher, .capture])
        XCTAssertEqual(scPlan.required.map(\.kind), [.accessibility, .screenRecording])
        XCTAssertTrue(scPlan.optional.isEmpty)
        XCTAssertEqual(scPlan.all.first(where: { $0.kind == .accessibility })?.requiredModules, [.switcher])
        XCTAssertEqual(scPlan.all.first(where: { $0.kind == .accessibility })?.optionalModules, [.capture])
        XCTAssertEqual(scPlan.all.first(where: { $0.kind == .screenRecording })?.requiredModules, [.capture])
        XCTAssertEqual(scPlan.all.first(where: { $0.kind == .screenRecording })?.optionalModules, [.switcher])

        // Recommended 7 -> Accessibility, Screen Recording, Finder required; Microphone optional
        let recPlan = OnboardingPermissionPlanner.plan(for: OnboardingPermissionPlanner.recommendedModules)
        XCTAssertEqual(recPlan.required.map(\.kind), [.accessibility, .screenRecording, .finderExtension])
        XCTAssertEqual(recPlan.optional.map(\.kind), [.microphone])

        // All 9 -> Accessibility, Screen Recording, Finder required; Microphone, Full Disk Access optional
        let allPlan = OnboardingPermissionPlanner.plan(for: Set(HubModule.allCases))
        XCTAssertEqual(allPlan.required.map(\.kind), [.accessibility, .screenRecording, .finderExtension])
        XCTAssertEqual(allPlan.optional.map(\.kind), [.microphone, .fullDiskAccess])
    }

    func testMissingRequiredPermissionsRespectsEnabledModules() {
        var shelfOnly = HubPreferences()
        shelfOnly.enabled = [.shelf]
        XCTAssertTrue(
            OnboardingPermissionPlanner.missingRequiredPermissions(for: shelfOnly, granted: { _ in false }).isEmpty
        )

        var switcherAndFiles = HubPreferences()
        switcherAndFiles.enabled = [.switcher, .files]
        let missing = OnboardingPermissionPlanner.missingRequiredPermissions(
            for: switcherAndFiles,
            granted: { $0 == .accessibility }
        )
        XCTAssertEqual(missing.map(\.kind), [.finderExtension])
    }

    // MARK: - Launch Detection & Legacy Upgrade Compatibility

    func testDetectLaunchFreshInstallAndResumeDraft() throws {
        // Brand-new empty directory -> fresh install
        guard case .freshInstall(let initialDraft) = OnboardingStorage.detectLaunch(in: tempDir) else {
            return XCTFail("Expected .freshInstall on empty directory")
        }
        XCTAssertEqual(initialDraft.step, .chooseModules)
        XCTAssertEqual(initialDraft.enabled, OnboardingPermissionPlanner.recommendedModules)

        // Save draft -> resume draft
        let draft = OnboardingDraft(step: .permissions, enabled: [.capture, .shelf], language: "en")
        try OnboardingStorage.saveDraft(draft, in: tempDir)
        XCTAssertEqual(OnboardingStorage.detectLaunch(in: tempDir), .resumeDraft(draft))
    }

    func testDetectLaunchLegacyDesktopHubPreferencesWithoutOnboardingKey() throws {
        // Pre-onboarding preferences.json had no `onboardingCompleted` field.
        let legacyJSON = """
        {
          "enabled": ["dock", "capture"],
          "language": "en",
          "dockGlassFrost": 0.68
        }
        """.data(using: .utf8)!
        try legacyJSON.write(to: OnboardingStorage.preferencesURL(in: tempDir))

        let decision = OnboardingStorage.detectLaunch(in: tempDir)
        guard case .existingUser(let prefs) = decision else {
            return XCTFail("Expected .existingUser for legacy preferences.json, got \(decision)")
        }
        XCTAssertTrue(prefs.onboardingCompleted)
        XCTAssertEqual(prefs.enabled, [.dock, .capture])
        XCTAssertEqual(prefs.language, "en")
        XCTAssertEqual(prefs.dockGlassFrost, 0.68, accuracy: 0.001)
    }

    func testDetectLaunchLegacyArtifactsWithoutPreferencesFile() throws {
        try Data("{}".utf8).write(to: tempDir.appendingPathComponent("launchpad.json"))
        let decision = OnboardingStorage.detectLaunch(in: tempDir)
        guard case .existingUser(let prefs) = decision else {
            return XCTFail("Expected .existingUser when launchpad.json exists, got \(decision)")
        }
        XCTAssertTrue(prefs.onboardingCompleted)
    }

    func testDetectLaunchCorruptedPreferencesNeverTreatedAsFreshInstall() throws {
        let broken = Data("{not-valid-json".utf8)
        let url = OnboardingStorage.preferencesURL(in: tempDir)
        try broken.write(to: url)

        guard case .unreadablePreferences = OnboardingStorage.detectLaunch(in: tempDir) else {
            return XCTFail("Expected .unreadablePreferences for corrupted JSON")
        }
        // Original bytes remain untouched
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }

    func testMergedFirstRunAndMergedRerunPreserveSafetyAndConcurrentEdits() {
        let draft = OnboardingDraft(step: .permissions, enabled: [.dock, .capture], language: "en")
        var base = HubPreferences()
        base.hidesSystemDock = true

        let committedFirst = OnboardingStorage.mergedFirstRun(draft: draft, base: base)
        XCTAssertTrue(committedFirst.onboardingCompleted)
        XCTAssertEqual(committedFirst.enabled, [.dock, .capture])
        XCTAssertEqual(committedFirst.language, "en")
        XCTAssertFalse(committedFirst.hidesSystemDock, "First-run onboarding must never silently hide system Dock")

        // Re-run merge: started with [.launcher, .capture] & zh-Hans.
        // User toggled .mouse ON in onboarding, did not touch .dock or language.
        // Meanwhile, live preferences turned .dock ON and changed dockGlassFrost to 0.42.
        let initialEnabled: Set<HubModule> = [.launcher, .capture]
        let rerunDraft = OnboardingDraft(step: .permissions, enabled: [.launcher, .capture, .mouse], language: "zh-Hans")
        var latest = HubPreferences()
        latest.enabled = [.launcher, .capture, .dock]
        latest.language = "en"
        latest.dockGlassFrost = 0.42
        latest.hidesSystemDock = true

        let merged = OnboardingStorage.mergedRerun(
            draft: rerunDraft,
            initialEnabled: initialEnabled,
            initialLanguage: "zh-Hans",
            latest: latest
        )
        XCTAssertEqual(merged.enabled, [.launcher, .capture, .dock, .mouse])
        XCTAssertEqual(merged.language, "en", "Unchanged language in rerun must preserve live language")
        XCTAssertEqual(merged.dockGlassFrost, 0.42, accuracy: 0.001)
        XCTAssertTrue(merged.hidesSystemDock, "Re-run must preserve user's existing hidesSystemDock setting")
        XCTAssertTrue(merged.onboardingCompleted)
    }

    func testRelevantPermissionKindsExactMappingAcrossAll512Subsets() {
        let allModules = HubModule.allCases
        for mask in 0..<(1 << allModules.count) {
            var enabled = Set<HubModule>()
            for (bit, module) in allModules.enumerated() where (mask & (1 << bit)) != 0 {
                enabled.insert(module)
            }
            let plan = OnboardingPermissionPlanner.plan(for: enabled)
            let kinds = OnboardingPermissionPlanner.relevantPermissionKinds(for: enabled)
            XCTAssertEqual(kinds, Set(plan.all.map(\.kind)))
        }

        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: []), [])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.shelf]), [])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.launcher]), [])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.layout]), [.accessibility])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.recorder]), [.screenRecording, .microphone])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.files]), [.finderExtension])
        XCTAssertEqual(OnboardingPermissionPlanner.relevantPermissionKinds(for: [.switcher, .capture]), [.accessibility, .screenRecording])
    }

    func testRerunDraftPersistenceExpirationAndCorruptedBackup() throws {
        let now = Date()
        let rerun = OnboardingRerunDraft(
            step: .permissions,
            enabled: [.launcher, .capture, .mouse],
            language: "en",
            initialEnabled: [.launcher, .capture],
            initialLanguage: "zh-Hans",
            savedAt: now
        )
        try OnboardingStorage.saveRerunDraft(rerun, in: tempDir)
        let loaded = OnboardingStorage.loadRerunDraft(in: tempDir, referenceDate: now.addingTimeInterval(60))
        XCTAssertEqual(loaded, rerun)

        // Expired rerun draft (>30 min) is discarded so it never loops users back into setup.
        let expired = OnboardingStorage.loadRerunDraft(in: tempDir, referenceDate: now.addingTimeInterval(31 * 60))
        XCTAssertNil(expired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: OnboardingStorage.rerunDraftURL(in: tempDir).path))

        // Corrupted preferences backup preserves exact bytes without deleting original.
        let corruptedBytes = Data("{broken-json-content".utf8)
        let prefsURL = OnboardingStorage.preferencesURL(in: tempDir)
        try corruptedBytes.write(to: prefsURL)

        let backupURL = try OnboardingStorage.backupCorruptedPreferences(in: tempDir, date: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(try Data(contentsOf: backupURL), corruptedBytes)
        XCTAssertEqual(try Data(contentsOf: prefsURL), corruptedBytes)
    }

    func testAll7PermissionStatusesHaveBilingualLabelsAndHonestGuidance() {
        let states: [OnboardingPermissionStatus] = [
            .checking, .notGranted, .granted, .denied, .restricted, .needsRestart, .probeError("timeout")
        ]
        for state in states {
            XCTAssertFalse(state.label(english: false).isEmpty)
            XCTAssertFalse(state.label(english: true).isEmpty)
        }
        XCTAssertNotNil(OnboardingPermissionStatus.denied.guidance(for: .microphone, english: false))
        XCTAssertNotNil(OnboardingPermissionStatus.restricted.guidance(for: .microphone, english: true))
        XCTAssertNotNil(OnboardingPermissionStatus.needsRestart.guidance(for: .accessibility, english: false))
        XCTAssertNotNil(OnboardingPermissionStatus.probeError("AX error").guidance(for: .accessibility, english: true))
    }
}
