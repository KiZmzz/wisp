import XCTest
@testable import HubCore

final class WorkbenchTests: XCTestCase {
    private func member(_ app: String, _ title: String, id: String? = nil, uuid: UUID = UUID()) -> WorkbenchMember {
        WorkbenchMember(id: uuid, bundleID: app, appName: app, title: title, windowIdentity: id)
    }
    private func candidate(_ app: String, _ title: String, identity: String) -> WorkbenchCandidate {
        WorkbenchCandidate(identity: identity, bundleID: app, title: title)
    }

    func testLayoutFillsTheAreaWithoutOverlap() {
        let area = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        for count in 1...6 {
            let frames = WorkbenchLayout.frames(count: count, in: area, gap: 10)
            XCTAssertEqual(frames.count, count)
            for (index, frame) in frames.enumerated() {
                XCTAssertTrue(area.insetBy(dx: -1, dy: -1).contains(frame))
                for other in frames[(index + 1)...] { XCTAssertFalse(frame.intersects(other)) }
            }
            // The last cell must still end at the right/bottom edge of the area.
            let maxX = frames.map(\.maxX).max() ?? 0
            XCTAssertEqual(maxX, area.maxX, accuracy: 0.5)
        }
    }

    func testColumnChoiceKeepsCellsCloseToSixteenByTen() {
        let aspect: CGFloat = 1.6
        XCTAssertEqual(WorkbenchLayout.bestColumns(count: 1, aspect: aspect), 1)
        XCTAssertEqual(WorkbenchLayout.bestColumns(count: 2, aspect: aspect), 2)
        XCTAssertEqual(WorkbenchLayout.bestColumns(count: 4, aspect: aspect), 2)
        XCTAssertEqual(WorkbenchLayout.bestColumns(count: 6, aspect: aspect), 3)
        XCTAssertEqual(WorkbenchLayout.bestColumns(count: 9, aspect: aspect), 3)
    }

    func testMatchingIsExactAndNeverBorrowsANeighbour() {
        let members = [member("com.apple.Safari", "设计稿"), member("com.apple.Safari", "新闻")]
        let candidates = [candidate("com.apple.Safari", "新闻", identity: "a"),
                          candidate("com.apple.Safari", "设计稿", identity: "b")]
        let binding = WorkbenchMatching.bind(members, to: candidates)
        XCTAssertEqual(binding.bound[members[0].id], "b")
        XCTAssertEqual(binding.bound[members[1].id], "a")
        // A renamed window is missing, not silently bound to the other Safari window.
        XCTAssertEqual(WorkbenchMatching.bind([member("com.apple.Safari", "已改名")], to: candidates).unmatched.count, 1)
        // Same title, different application.
        XCTAssertEqual(WorkbenchMatching.bind([member("com.google.Chrome", "新闻")], to: candidates).unmatched.count, 1)
    }

    /// The defect this covers: two windows of one app with one title used to collapse into
    /// a single member at creation, and both members then bound to the first candidate.
    func testDuplicateTitlesAreSeparateMembersAndBindToTheirOwnWindow() {
        let shared = UUID()
        let first = member("com.apple.Safari", "新标签页", id: "pid:1", uuid: shared)
        let second = member("com.apple.Safari", "新标签页", id: "pid:2")
        XCTAssertNotEqual(first.id, second.id)

        let candidates = [candidate("com.apple.Safari", "新标签页", identity: "pid:2"),
                          candidate("com.apple.Safari", "新标签页", identity: "pid:1")]
        let binding = WorkbenchMatching.bind([first, second], to: candidates)
        XCTAssertEqual(binding.bound[first.id], "pid:1")
        XCTAssertEqual(binding.bound[second.id], "pid:2")
        XCTAssertTrue(binding.complete)
    }

    func testDuplicateTitlesWithoutHintsAreAmbiguousNotFirstPick() {
        let members = [member("com.apple.Safari", "新标签页"), member("com.apple.Safari", "新标签页")]
        let candidates = [candidate("com.apple.Safari", "新标签页", identity: "pid:1"),
                          candidate("com.apple.Safari", "新标签页", identity: "pid:2")]
        let binding = WorkbenchMatching.bind(members, to: candidates)
        XCTAssertTrue(binding.bound.isEmpty, "a restart without identity must not guess")
        XCTAssertEqual(Set(binding.ambiguous), Set(members.map(\.id)))
        XCTAssertEqual(WorkbenchMatching.coverage(members, in: candidates), 0)
    }

    /// Three members, two candidates, one of them hinted. The hinted member takes its own
    /// window first; the remaining member then has exactly one candidate and must bind.
    /// A single pass that bound unique candidates in list order let the *third* member take
    /// that window and left the second one reported as ambiguous, which is what "the list
    /// order decided" looks like from the outside.
    func testAmbiguityResolvesAfterTheHintedMemberTakesItsWindow() {
        let hinted = member("com.apple.Safari", "新标签页", id: "pid:2")
        let bare = member("com.apple.Safari", "新标签页")
        let extra = member("com.apple.Safari", "新标签页")
        let candidates = [candidate("com.apple.Safari", "新标签页", identity: "pid:1"),
                          candidate("com.apple.Safari", "新标签页", identity: "pid:2")]
        let binding = WorkbenchMatching.bind([bare, hinted, extra], to: candidates)
        XCTAssertEqual(binding.bound[hinted.id], "pid:2")
        XCTAssertEqual(binding.bound[bare.id], "pid:1")
        XCTAssertEqual(binding.unmatched, [extra.id], "no window left for the third member")
    }

    func testEnumerationOrderChangeDoesNotMoveTheBinding() {
        let members = [member("com.apple.Safari", "新标签页", id: "pid:1", uuid: UUID())]
        let forwards = [candidate("com.apple.Safari", "新标签页", identity: "pid:1"),
                        candidate("com.apple.Safari", "新标签页", identity: "pid:2")]
        let backwards = Array(forwards.reversed())
        XCTAssertEqual(WorkbenchMatching.bind(members, to: forwards).bound[members[0].id], "pid:1")
        XCTAssertEqual(WorkbenchMatching.bind(members, to: backwards).bound[members[0].id], "pid:1")
    }

    func testEncodingKeepsMemberIdentityAcrossLaunches() throws {
        let shared = UUID()
        let workbench = Workbench(name: "写作", members: [
            member("com.apple.Safari", "资料", id: "pid:9", uuid: shared),
            member("com.apple.Safari", "资料")
        ])
        let restored = try JSONDecoder().decode(Workbench.self, from: JSONEncoder().encode(workbench))
        XCTAssertEqual(restored, workbench)
        XCTAssertEqual(restored.members[0].id, shared)
        XCTAssertEqual(restored.members[0].windowIdentity, "pid:9")
        XCTAssertNotEqual(restored.members[0].id, restored.members[1].id)
    }

    // MARK: - Session commit

    private func entry(_ member: UUID, original: CGRect, target: CGRect? = nil,
                       placed: CGRect? = nil, keptByUser: Bool? = nil,
                       writePending: Bool? = nil) -> WorkbenchSessionEntry {
        WorkbenchSessionEntry(member: member, identity: "pid:\(member.uuidString.prefix(4))",
                              bundleID: "app", title: "t", original: original, target: target,
                              placed: placed, keptByUser: keptByUser, writePending: writePending)
    }

    func testSessionOnlyCommitsWhatWasConfirmed() {
        let a = UUID(), b = UUID(), c = UUID()
        let session = WorkbenchSession(workbench: UUID(), entries: [
            entry(a, original: .init(x: 0, y: 0, width: 100, height: 100), placed: .init(x: 200, y: 0, width: 100, height: 100)),
            entry(b, original: .init(x: 0, y: 200, width: 100, height: 100), placed: .init(x: 200, y: 200, width: 100, height: 100)),
            entry(c, original: .init(x: 0, y: 400, width: 100, height: 100), placed: .init(x: 200, y: 400, width: 100, height: 100))
        ])
        XCTAssertFalse(session.isClean)
        let partial = session.resolving([a, c])
        XCTAssertEqual(partial.pending.map(\.member), [b])
        XCTAssertFalse(partial.isClean)
        XCTAssertTrue(partial.resolving([b]).isClean)
    }

    func testRestoreKeepsAPositionThePersonMoved() {
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let placed = CGRect(x: 500, y: 200, width: 400, height: 300)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed, current: placed),
                       .putBack(original))
        // Two points of drift is the window server, not a drag.
        let drift = placed.offsetBy(dx: 2, dy: -2)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed, current: drift),
                       .putBack(original))
        // A real move wins over the saved position.
        let moved = CGRect(x: 80, y: 60, width: 700, height: 500)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed, current: moved),
                       .keepUserPlacement)
        // No answer is not proof of disappearance: aim at the saved position and let the
        // caller keep the entry pending when the move cannot be confirmed.
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed, current: nil),
                       .putBack(original))
    }

    /// A repair run has no user in the loop: a window that is not where the session placed
    /// it must still go back to the record's original. Treating "differs from placed" as
    /// "the person moved it" during a retry is what let a queued AX write from an
    /// unresponsive application delete the record over a desktop still in the grid.
    func testRecoveringAlwaysUsesTheRecord() {
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let placed = CGRect(x: 500, y: 200, width: 400, height: 300)
        let gridLeftover = CGRect(x: 115, y: 531, width: 560, height: 392)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed,
                                                       current: gridLeftover, mode: .leaving), .keepUserPlacement)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: placed, placed: placed,
                                                       current: gridLeftover, mode: .recovering), .putBack(original))
    }

    /// A timed-out write is not cancelled by a correct read. The application may apply the
    /// queued request after that read, so the entry must stay pending and the record must
    /// survive; otherwise a late write moves a window after the record was deleted.
    func testVerificationNeverClearsATimedOutWriteByReadingTheOriginal() {
        let member = UUID()
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let value = entry(member, original: original)
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: value, current: original, requestPending: true),
                       .unproven)
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: value, current: original, requestPending: false),
                       .resolved)
    }

    func testVerificationKeepsUnreadableAndOffTargetSeparate() {
        let member = UUID()
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let value = entry(member, original: original)
        // No frame: the application did not answer, so there is nothing to prove.
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: value, current: nil, requestPending: false),
                       .unproven)
        // Readable but not restored: another placement round can fix this.
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: value, current: CGRect(x: 500, y: 500, width: 400, height: 300),
                                                    requestPending: false), .offTarget)
        // A deliberate keep is resolved wherever it is.
        let kept = entry(member, original: original, keptByUser: true)
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: kept, current: CGRect(x: 500, y: 500, width: 400, height: 300),
                                                    requestPending: false), .resolved)
    }

    /// Records written before `keptByUser` existed must still decode; the field is optional
    /// and nil means "not kept".
    func testOldSessionWithoutKeptByUserDecodes() throws {
        let value = WorkbenchSession(workbench: UUID(), entries: [
            entry(UUID(), original: CGRect(x: 10, y: 10, width: 400, height: 300))
        ])
        let encoded = try JSONEncoder().encode(value)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "keptByUser")
        entries[0].removeValue(forKey: "writePending")
        object["entries"] = entries
        let legacy = try JSONSerialization.data(withJSONObject: object)

        let restored = try JSONDecoder().decode(WorkbenchSession.self, from: legacy)
        XCTAssertEqual(restored.entries.count, 1)
        XCTAssertNil(restored.entries[0].keptByUser)
        XCTAssertNil(restored.entries[0].writePending)
        XCTAssertFalse(restored.isClean)
    }

    /// A timed-out placement survives on disk. A later leave or launch has to know that a
    /// request may still be queued, even if the window happens to read at its original now.
    func testPendingWriteFlagIsPersistedAndBlocksVerification() throws {
        let member = UUID()
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let value = WorkbenchSession(workbench: UUID(), entries: [
            entry(member, original: original, writePending: true)
        ])
        let restored = try JSONDecoder().decode(WorkbenchSession.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(restored.entries[0].writePending, true)
        XCTAssertEqual(WorkbenchRestorePolicy.check(entry: restored.entries[0], current: original,
                                                    requestPending: false), .unproven)
    }

    /// The bug this covers: the session read the frame back while the window was still
    /// animating, stored that as the placement, and then reported "the person moved it"
    /// about a window the session itself had moved — leaving it in the grid and deleting
    /// the record.
    func testUnconfirmedEntryUsesTheTargetNotAnAnimationFrame() {
        let original = CGRect(x: 10, y: 10, width: 400, height: 300)
        let target = CGRect(x: 900, y: 300, width: 800, height: 600)
        // The animation frame is neither the original nor the target: without confirmation
        // the decision must fall back to the target, not to "somebody moved it".
        let animating = CGRect(x: 700, y: 250, width: 700, height: 500)
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: target, placed: nil, current: animating,
                                                       mode: .recovering), .putBack(original))
        // Without a confirmed placement there is no evidence the current position is a
        // decision by the person, so the saved position stays the destination.
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: target, placed: nil, current: animating,
                                                       mode: .leaving), .putBack(original))
        // It did arrive, the confirmation just did not make it to disk.
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: target, placed: nil, current: target),
                       .putBack(original))
        // It never moved.
        XCTAssertEqual(WorkbenchRestorePolicy.decision(original: original, target: target, placed: nil, current: original),
                       .alreadyInPlace)
    }

    // MARK: - Recovery store

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("workbench-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRecoveryStoreWritesCreatesDirectoriesAndReadsBack() throws {
        let url = try temporaryDirectory().appendingPathComponent("nested/record.json")
        let value = WorkbenchSession(workbench: UUID(), entries: [
            entry(UUID(), original: .init(x: 1, y: 2, width: 3, height: 4), placed: nil)
        ])
        try RecoveryStore.write(value, to: url)
        guard case .stored(let restored) = RecoveryStore.load(WorkbenchSession.self, from: url) else {
            return XCTFail("expected a stored record")
        }
        XCTAssertEqual(restored, value)
    }

    func testRecoveryStoreDistinguishesAbsentFromCorrupt() throws {
        let directory = try temporaryDirectory()
        let missing = directory.appendingPathComponent("missing.json")
        guard case .absent = RecoveryStore.load(WorkbenchSession.self, from: missing) else {
            return XCTFail("missing file must read as absent")
        }
        let broken = directory.appendingPathComponent("broken.json")
        try Data("not json".utf8).write(to: broken)
        guard case .corrupt = RecoveryStore.load(WorkbenchSession.self, from: broken) else {
            return XCTFail("unreadable file must read as corrupt, not absent")
        }
        // The corrupt file is still there: it is the only description of the desktop.
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
    }

    func testRecoveryStoreReportsWriteFailures() throws {
        // A directory where the file should be: `Data.write(atomic:)` cannot replace it.
        let directory = try temporaryDirectory()
        let blocked = directory.appendingPathComponent("record.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(try RecoveryStore.write([1, 2, 3], to: blocked))
    }
}
