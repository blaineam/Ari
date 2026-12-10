import Foundation

/// Round 20: the approve/trust decision, extracted so it has no dependency on the app and can be compiled and executed by
/// `scripts/harness/run_approval.sh` (the XCTest target cannot be built on macOS because of the SwiftTerm plugin collision).
///
/// Rules (rounds 12-14):
///  * A call is "locally approved" only when a person pressed Approve in this app. A bulk ("Approve All") approval of a card that was held for
///    git never counts, and a remote / notification / Shortcut / dispatch approval never reaches `approve` at all.
///  * Acknowledging git integrity reports and trusting workspace layouts happen only on a non-bulk approval of a card that was built under a
///    hold, and only for the layouts/reports that card SHOWED. `git_*` tools (libgit2, in-process) acknowledge but never trust a layout.
///  * A held call runs only when its card was locally approved and the state it showed is still the current state.
struct ApprovalLedger<Card: Equatable> {
    private(set) var held: [UUID: Card] = [:]
    private(set) var locallyApproved: Set<UUID> = []

    /// What `approve` did, for the caller (and the harness) to see.
    struct Outcome: Equatable {
        var markedLocal = false
        var acknowledged = false
        var trusted = false
    }

    /// Remember the card shown for a held call.
    mutating func hold(_ id: UUID, card: Card) {
        if held.count > 500 { held.removeAll() }
        held[id] = card
    }

    func isHeld(_ id: UUID) -> Bool { held[id] != nil }

    /// A person approved `id`. `isGitInvocation` is the verifier's judgement of the call (not `echo git`); `tool` is the tool name.
    /// `acknowledge` and `trust` receive the card that was shown, and are called only when the rules above allow it.
    @discardableResult
    mutating func approve(id: UUID, tool: String, isGitInvocation: Bool, bulk: Bool, liveIDs: @autoclosure () -> Set<UUID>,
                          acknowledge: (Card) -> Void, trust: (Card) -> Void) -> Outcome {
        var out = Outcome()
        if locallyApproved.count > 500 { locallyApproved.formIntersection(liveIDs()) }
        if !(bulk && held[id] != nil) { locallyApproved.insert(id); out.markedLocal = true }
        if !bulk, let shown = held[id] {
            if isGitInvocation {
                acknowledge(shown); out.acknowledged = true
                if !tool.hasPrefix("git_") { trust(shown); out.trusted = true }
            } else if tool == "terminal_open" || tool == "terminal_send" {
                trust(shown); out.trusted = true
            }
        }
        return out
    }

    /// The executor's last gate: may a call that is under a hold run now? On refusal the stale card is dropped.
    mutating func mayRunHeld(_ id: UUID, current: Card) -> Bool {
        guard let card = held[id], locallyApproved.contains(id), card == current else { held[id] = nil; return false }
        return true
    }
}
