import Foundation
import CoreGraphics

/// One window a workbench remembers.
///
/// Identity is a persistent member id, not `bundleID + title`: two windows of the same
/// app can carry the same title (two "New Tab" windows, two documents called "Untitled"),
/// and the old composite id silently merged them at creation and then bound both members
/// to whichever candidate came first.
///
/// `windowIdentity` is the runtime handle (`pid:CFHash(AX element)`) of the window this
/// member was bound to when it was added. It is a *hint*, valid for the current process
/// lifetime; after a restart the AX identity changes and the hint only helps to break a
/// tie between otherwise identical candidates. When it cannot, the binding is reported as
/// ambiguous instead of picking one.
public struct WorkbenchMember: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var bundleID: String
    public var appName: String
    public var title: String
    public var windowIdentity: String?
    public init(id: UUID = UUID(), bundleID: String, appName: String, title: String, windowIdentity: String? = nil) {
        self.id = id; self.bundleID = bundleID; self.appName = appName; self.title = title
        self.windowIdentity = windowIdentity
    }
}

public struct Workbench: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var members: [WorkbenchMember]
    public var createdAt: Date
    public init(id: UUID = UUID(), name: String, members: [WorkbenchMember] = [], createdAt: Date = Date()) {
        self.id = id; self.name = name; self.members = members; self.createdAt = createdAt
    }
}

/// A window the matcher may bind to. Kept free of AppKit so the rules are testable.
public struct WorkbenchCandidate: Equatable, Sendable {
    public let identity: String
    public let bundleID: String
    public let title: String
    public init(identity: String, bundleID: String, title: String) {
        self.identity = identity; self.bundleID = bundleID; self.title = title
    }
}

/// Binding result: what could be bound, what could not, and what was ambiguous.
///
/// Ambiguity is a first-class outcome. Two same-title windows after a restart have no
/// reliable discriminator, and acting on the first one would move a window the user did
/// not choose. The caller must report it, not guess.
public struct WorkbenchBinding: Equatable, Sendable {
    public var bound: [UUID: String]
    public var unmatched: [UUID]
    public var ambiguous: [UUID]
    public init(bound: [UUID: String] = [:], unmatched: [UUID] = [], ambiguous: [UUID] = []) {
        self.bound = bound; self.unmatched = unmatched; self.ambiguous = ambiguous
    }
    public var resolvedCount: Int { bound.count }
    public var complete: Bool { unmatched.isEmpty && ambiguous.isEmpty }
}

public enum WorkbenchMatching {
    /// Binds members to candidates, each candidate at most once.
    ///
    /// 1. Candidates are filtered to the same bundle and the same exact title.
    /// 2. Exactly one → bind it.
    /// 3. More than one → bind only if the member's runtime hint is still among them;
    ///    otherwise the member is *ambiguous* and stays unbound.
    /// 4. None → unmatched.
    ///
    /// Two passes, in this order:
    ///
    /// 1. **Explicit identity first.** A member whose runtime identity is still among
    ///    several same-title candidates takes that candidate before anything else, so
    ///    enumeration order cannot decide for it.
    /// 2. **Then the remaining members in order**, each taking the only candidate left.
    ///
    /// The order matters: binding the first *unique* candidate before resolving a hint
    /// lets a later member take the window an earlier, hinted member was about to claim.
    public static func bind(_ members: [WorkbenchMember], to candidates: [WorkbenchCandidate]) -> WorkbenchBinding {
        var used = Set<String>()
        var result = WorkbenchBinding()
        var pending: [WorkbenchMember] = []
        for member in members {
            let matching = candidates.filter {
                !used.contains($0.identity) && $0.bundleID == member.bundleID && $0.title == member.title
            }
            if matching.count > 1, let hint = member.windowIdentity,
               matching.contains(where: { $0.identity == hint }) {
                result.bound[member.id] = hint
                used.insert(hint)
            } else {
                pending.append(member)
            }
        }
        for member in pending {
            let matching = candidates.filter {
                !used.contains($0.identity) && $0.bundleID == member.bundleID && $0.title == member.title
            }
            if matching.count == 1, let only = matching.first {
                result.bound[member.id] = only.identity
                used.insert(only.identity)
            } else if matching.isEmpty {
                result.unmatched.append(member.id)
            } else {
                result.ambiguous.append(member.id)
            }
        }
        return result
    }

    /// How many members a workbench would find right now, counting only unambiguous ones.
    public static func coverage(_ members: [WorkbenchMember], in candidates: [WorkbenchCandidate]) -> Int {
        bind(members, to: candidates).resolvedCount
    }
}

// MARK: - Session

/// One window in an active workbench session.
///
/// `original` and `placed` are both needed to answer the only question that matters when
/// leaving: did *this* session put the window where it is, or did the person move it
/// afterwards? Without `placed` the code would have to assume every window still sits in
/// the grid, and putting it back would undo a deliberate adjustment.
public struct WorkbenchSessionEntry: Codable, Equatable, Sendable {
    public var member: UUID
    /// Runtime window identity this session bound to. Not reused for another window.
    public var identity: String
    public var bundleID: String
    public var title: String
    public var original: CGRect
    /// Where this session meant to put the window. Written before the first move so a
    /// crash still knows what was attempted.
    public var target: CGRect?
    /// Where the window server *confirmed* the window is. `nil` until a move has been
    /// verified: an observation taken while the resize was still animating would describe
    /// a position the session never intended, and leaving would then treat a window it
    /// moved as one the person moved.
    public var placed: CGRect?
    public var restored: Bool
    /// The person moved this window during the session; the restore deliberately leaves it
    /// where they put it, so "not at the original frame" is the expected end state.
    /// Optional so an older record without the key still decodes; `nil` means "not kept".
    public var keptByUser: Bool?
    /// A placement request to this window timed out. The request was delivered and may be
    /// applied after the record would otherwise be committed, so the entry cannot be
    /// retired until a later transaction starts from a readable window and writes it again
    /// without a timeout. Optional so an older record still decodes; `nil` means none.
    public var writePending: Bool?
    public init(member: UUID, identity: String, bundleID: String, title: String,
                original: CGRect, target: CGRect? = nil, placed: CGRect? = nil,
                restored: Bool = false, keptByUser: Bool? = nil, writePending: Bool? = nil) {
        self.member = member; self.identity = identity; self.bundleID = bundleID; self.title = title
        self.original = original; self.target = target; self.placed = placed
        self.restored = restored; self.keptByUser = keptByUser; self.writePending = writePending
    }
}

public struct WorkbenchSession: Codable, Equatable, Sendable {
    public var workbench: UUID
    public var startedAt: Date
    public var entries: [WorkbenchSessionEntry]
    public init(workbench: UUID, startedAt: Date = Date(), entries: [WorkbenchSessionEntry] = []) {
        self.workbench = workbench; self.startedAt = startedAt; self.entries = entries
    }
    public var pending: [WorkbenchSessionEntry] { entries.filter { !$0.restored } }
    public var isClean: Bool { entries.allSatisfy(\.restored) }
    /// Commits exactly the windows the window server confirmed. Everything else stays
    /// pending, which is what makes a partial restore recoverable instead of a silent
    /// data loss.
    public func resolving(_ members: Set<UUID>) -> WorkbenchSession {
        var copy = self
        for index in copy.entries.indices where members.contains(copy.entries[index].member) {
            copy.entries[index].restored = true
        }
        return copy
    }
}

/// What leaving should do with one window.
public enum WorkbenchRestoreDecision: Equatable, Sendable {
    /// Still in the grid this session created: put it back.
    case putBack(CGRect)
    /// The person moved it themselves; their position wins over the saved one.
    case keepUserPlacement
    /// It is already where the record says it belongs; nothing to move.
    case alreadyInPlace
}

/// The result of reading one entry back before the recovery record may be deleted.
public enum WorkbenchRestoreCheck: Equatable, Sendable {
    /// Gone, deliberately kept by the person, or read at the recorded original.
    case resolved
    /// Readable but not at the recorded original. Another placement round can fix it.
    case offTarget
    /// Unreadable, or a write to this window timed out. The record has to stay: a queued
    /// request can still land and a later read cannot prove it will not.
    case unproven
}

public enum WorkbenchRestorePolicy {
    /// Tolerance for "the window is still where the session left it". Two points is
    /// below what a person can drag and above window-server rounding.
    public static let tolerance: CGFloat = 2

    /// Commits only what was *proven*, never what merely happened to read correctly once.
    ///
    /// `requestPending` means a setter to this window returned an error (usually a timeout)
    /// in this restore. The request was still delivered; when the application wakes it can
    /// apply it after any number of successful reads. No frame observation can clear that,
    /// so the entry stays pending and the record survives.
    public static func check(entry: WorkbenchSessionEntry, current: CGRect?,
                             requestPending: Bool) -> WorkbenchRestoreCheck {
        if entry.restored || entry.keptByUser == true { return .resolved }
        if requestPending || entry.writePending == true { return .unproven }
        guard let current else { return .unproven }
        return approximatelyEqual(current, entry.original) ? .resolved : .offTarget
    }

    /// Why the restore is running. Leaving is a user action taken against a desktop they
    /// can see; a crash recovery runs at the next launch, against a desktop nobody has
    /// looked at, and has to be more willing to put things back.
    public enum Mode: Sendable { case leaving, recovering }

    /// Decides per window, from three facts: where it was, where the session put it, and
    /// where it is now.
    ///
    /// A missing `placed` is not "assume the grid": without a confirmed placement the
    /// saved original cannot be proven to be the right destination, so the current
    /// position wins. Overwriting is irreversible; leaving a window where the person put
    /// it is not. The one exception is a crash before the placement was recorded — there
    /// is no evidence the grid was applied, and the saved original is the only position
    /// the session knows about.
    public static func decision(original: CGRect, target: CGRect?, placed: CGRect?,
                                current: CGRect?, mode: Mode = .leaving) -> WorkbenchRestoreDecision {
        guard let current else {
            // The application did not answer. That is not evidence the window is gone, and
            // it is not evidence it is where this session left it: aim at the saved
            // position and let the caller keep the entry pending if the move cannot be
            // confirmed. A window that really disappeared is filtered out by the caller,
            // which knows the current window list.
            return .putBack(original)
        }
        // A repair run (retry after a failed leave, or launch recovery) has no user in the
        // loop: the record is the authority. The "the person moved this window" rule below
        // is only valid while leaving a live session — during a retry it turned queued AX
        // writes from an unresponsive application into "the user did that", settled them,
        // and deleted the record over a desktop that was still in the grid.
        if mode == .recovering { return .putBack(original) }
        if let placed {
            // A confirmed placement is the reference: still there means the grid is still
            // ours, anything else means somebody moved it after we did.
            return approximatelyEqual(current, placed) ? .putBack(original) : .keepUserPlacement
        }
        // No confirmation. The window may have arrived late, never moved at all, or be in
        // a state an unresponsive application produced after our request timed out. None of
        // those is a decision by the person, so the saved position stays the destination:
        // `keepUserPlacement` is reserved for a window this session actually placed and
        // somebody then moved, which is the only case where the current position is known
        // to be deliberate.
        if let target, approximatelyEqual(current, target) { return .putBack(original) }
        if approximatelyEqual(current, original) { return .alreadyInPlace }
        return .putBack(original)
    }

    public static func approximatelyEqual(_ left: CGRect, _ right: CGRect) -> Bool {
        abs(left.minX - right.minX) <= tolerance && abs(left.minY - right.minY) <= tolerance
            && abs(left.width - right.width) <= tolerance && abs(left.height - right.height) <= tolerance
    }
}

public enum WorkbenchLayout {    /// Cells for `count` windows inside `rect`, reading order, separated by `gap`.
    ///
    /// The grid is chosen to keep every cell as close to 16:10 as the count allows,
    /// which is what makes a workbench readable: two windows side by side, three as one
    /// wide plus two, four as a quad.
    public static func frames(count: Int, in rect: CGRect, gap: CGFloat = 10) -> [CGRect] {
        guard count > 0, rect.width > 0, rect.height > 0 else { return [] }
        let columns = bestColumns(count: count, aspect: rect.width / rect.height)
        let rows = Int(ceil(Double(count) / Double(columns)))
        let cellWidth = (rect.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let cellHeight = (rect.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        guard cellWidth > 40, cellHeight > 40 else { return [] }
        return (0..<count).map { index in
            let column = index % columns, row = index / columns
            return CGRect(x: rect.minX + CGFloat(column) * (cellWidth + gap),
                          y: rect.minY + CGFloat(row) * (cellHeight + gap),
                          width: cellWidth, height: cellHeight)
        }
    }

    /// Picks the column count whose cell aspect is closest to 16:10.
    public static func bestColumns(count: Int, aspect: CGFloat) -> Int {
        guard count > 0 else { return 1 }
        var best = 1
        var bestScore = CGFloat.greatestFiniteMagnitude
        // Descending, so a tie prefers more columns: two windows side by side read
        // better than two stacked, and the scores for 1.6:1 genuinely tie.
        for columns in stride(from: max(1, count), through: 1, by: -1) {
            let rows = Int(ceil(Double(count) / Double(columns)))
            let cellAspect = (aspect / CGFloat(columns)) / (1 / CGFloat(rows))
            let score = abs(log(max(0.01, cellAspect) / 1.6))
            if score < bestScore { bestScore = score; best = columns }
        }
        return best
    }
}
