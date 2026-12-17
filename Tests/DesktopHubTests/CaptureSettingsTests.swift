import AppKit
import XCTest
import HubCore
@testable import DesktopHub

final class CapturePreferenceTests: XCTestCase {
    func testOlderOrInvalidPreferencesKeepAutomaticTranslation() throws {
        for json in ["{}", #"{"captureTranslationTarget":42}"#, #"{"captureTranslationTarget":"unknown"}"#] {
            let decoded = try JSONDecoder().decode(HubPreferences.self, from: Data(json.utf8))
            XCTAssertEqual(decoded.captureTranslationTarget, "auto")
            XCTAssertEqual(decoded.recordFPS, 30)
            XCTAssertTrue(decoded.captureSaveHistory)
        }
    }

    func testTranslationPreferenceSurvivesRoundTripWithoutChangingRecordingDefaults() throws {
        var preferences = HubPreferences()
        preferences.captureTranslationTarget = "ja"
        let restored = try JSONDecoder().decode(HubPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored, preferences)
    }

    func testSettingsSearchFindsThePageThatOwnsTheOption() {
        for (module, query, expected) in [(HubModule.capture, "translation", "recognition"), (.capture, "翻译", "recognition"),
                                           (.capture, "jpeg", "capture"), (.recorder, "fps", "video"),
                                           (.recorder, "麦克风", "audio"), (.recorder, "倒计时", "recording"),
                                           (.dock, "opacity", "appearance"), (.launcher, "pinch", "browsing")] {
            XCTAssertEqual(SettingsCatalog.pages(for: module).filter { $0.matches(query) }.map(\.id), [expected])
        }
        for module in HubModule.allCases {
            let pages = SettingsCatalog.pages(for: module)
            XCTAssertFalse(pages.isEmpty)
            for page in pages {
                XCTAssertFalse(page.title(english: false).isEmpty)
                XCTAssertFalse(page.title(english: true).isEmpty)
            }
        }
    }
}

@MainActor final class OCRSettingsConnectionTests: XCTestCase {
    func testNewResultUsesConfiguredTargetAndWindowOverrideDoesNotOverwriteDefault() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = HubState(directory: directory)
        state.update { $0.captureTranslationTarget = "ja" }
        let model = OCRResultModel(image: NSImage(size: NSSize(width: 10, height: 10)), mode: .recognize, qr: false, state: state)
        XCTAssertEqual(model.target, .japanese)
        // Changing editable text normally reselects the source-aware target in auto mode.
        model.updateText("Hello world")
        XCTAssertEqual(model.target, .japanese)
        model.selectTarget(.english)
        XCTAssertEqual(state.preferences.captureTranslationTarget, "ja")
        let next = OCRResultModel(image: model.image, mode: .recognize, qr: false, state: state)
        XCTAssertEqual(next.target, .japanese)
    }
}
