//
//  DispatchGate.swift
//  Ari
//
//  Decides WHEN this device runs remote-dispatched prompts. A dispatch host
//  that answers the queue at full tilt while its own user is mid-prompt makes
//  the machine feel locked up — inference saturates the GPU and the local
//  prompt queues behind a stranger's batch. The gate gives the person at the
//  keyboard three explicit priorities, judged from signals the sandbox already
//  has (no Accessibility grant, no input observation — only "how long ago was
//  any input", never what it was).
//

import Foundation
import SwiftUI
#if os(macOS)
import CoreGraphics
#endif

enum DispatchPriorityMode: String, CaseIterable, Identifiable {
    /// Run dispatched prompts the moment they arrive, even while the local
    /// user is mid-prompt. The pre-gate behavior.
    case always
    /// Default: dispatched prompts wait whenever the person at THIS machine
    /// has prompts of their own in flight — and a local prompt preempts an
    /// in-flight dispatched single (requeued, never failed). Batches yield at
    /// their next iteration boundary.
    case userIdle
    /// Dispatched prompts run only when nobody is using the machine at all —
    /// no keyboard / mouse / scroll input for a few minutes. macOS only; on
    /// other platforms this behaves like `userIdle`.
    case machineIdle

    var id: String { rawValue }

    /// Picker label. `String(localized:)` so the literal is the catalog key and
    /// `Text(mode.label)` receives an already-translated String — a plain
    /// literal here never reaches Localizable.xcstrings and shows English in
    /// every locale (the 5.12.1 TestFlight build).
    var label: String {
        switch self {
        case .always: return String(localized: "Immediately")
        case .userIdle: return String(localized: "When I'm not prompting")
        case .machineIdle: return String(localized: "Only while this Mac is idle")
        }
    }

    /// One-line explanation shown under the picker. The idle threshold is
    /// interpolated through the localized format string (`%lld` in the
    /// catalog), so translations can place the number where their grammar
    /// wants it.
    var help: String {
        switch self {
        case .always:
            return String(localized: "Dispatched prompts run as soon as they arrive, sharing the machine with whatever you're doing.")
        case .userIdle:
            return String(localized: "Your own prompts always go first. A dispatched prompt already running steps aside and re-queues.")
        case .machineIdle:
            return String(localized: "Dispatched prompts wait until the Mac has seen no input for \(Int(DispatchGate.machineIdleThreshold / 60)) minutes.")
        }
    }
}

@MainActor
final class DispatchGate: ObservableObject {
    static let shared = DispatchGate()
    static let modeDefaultsKey = "remoteDispatchPriorityMode"

    /// Input-idle threshold for `.machineIdle`: long enough that "stepped
    /// away" is real, short enough that an idle Mac starts serving quickly.
    nonisolated static let machineIdleThreshold: TimeInterval = 180

    @Published var mode: DispatchPriorityMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.modeDefaultsKey) }
    }

    /// Conversations with an INTERACTIVE generation in flight — a prompt the
    /// person at this device just submitted. Mirrored from ChatView by a single
    /// `.onChange` (the view owns that state).
    ///
    /// Deliberately NOT every in-flight run. Template and repeat permutations
    /// are unattended batch work: they run back to back with a half-second gap,
    /// so mirroring the whole loading set meant one local batch held this gate
    /// for its entire run and every other conversation's queue waited behind it
    /// indefinitely. Batches share the machine through `LocalRunScheduler`'s
    /// rotation instead, which is the thing that actually knows how to be fair.
    ///
    /// The dispatch runner's own conversation is excluded below as well, so
    /// dispatched work can never gate itself.
    var loadingConversations: Set<UUID> = [] {
        didSet {
            guard mode != .always, localUserBusy else { return }
            DispatchQueueProcessor.shared.preemptForLocalUser()
        }
    }

    private var lastHoldSignature: String?

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        mode = raw.flatMap(DispatchPriorityMode.init(rawValue:)) ?? .userIdle
    }

    /// Is somebody actively running THEIR OWN, just-submitted prompt on this
    /// device right now? Batch runs don't count — see `loadingConversations`.
    var localUserBusy: Bool {
        // Subtract EVERY conversation the dispatch runner is driving, not just
        // the most recent one: several batches can be in flight at once now,
        // and counting the others as "the local user" would have dispatched
        // work gate itself.
        let active = loadingConversations
            .subtracting(DispatchQueueProcessor.shared.processingConversations)
        return !active.isEmpty
    }

    #if os(macOS)
    /// Seconds since the last keyboard / mouse / scroll input, session-wide.
    /// CGEventSource STATE queries are sandbox-safe and carry no content —
    /// per-type "seconds since" values, min-combined so any input counts.
    static func systemIdleSeconds() -> TimeInterval {
        let types: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown,
                                    .rightMouseDown, .otherMouseDown, .scrollWheel]
        return types.map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }.min() ?? 0
    }
    #endif

    /// May the processor START a dispatched prompt (or continue past a batch
    /// iteration boundary) right now?
    func allowsDispatchWork() -> Bool {
        switch mode {
        case .always:
            return true
        case .userIdle:
            return !localUserBusy
        case .machineIdle:
            guard !localUserBusy else { return false }
            #if os(macOS)
            return Self.systemIdleSeconds() >= Self.machineIdleThreshold
            #else
            return true   // no input-idle signal here; behaves like userIdle
            #endif
        }
    }

    /// One diagnostic line per DISTINCT hold state — the caller ticks every
    /// 3 seconds and must not spam the log while parked.
    func logHeldIfNeeded(queued: Int) {
        var reason = "local user is prompting"
        #if os(macOS)
        if mode == .machineIdle && !localUserBusy {
            reason = "machine not idle (last input \(Int(Self.systemIdleSeconds()))s ago)"
        }
        #endif
        let signature = "\(mode.rawValue)/\(reason)/\(queued > 0)"
        guard signature != lastHoldSignature else { return }
        lastHoldSignature = signature
        if queued > 0 {
            DispatchDiagnosticLog.log("gate: holding \(queued) queued prompt(s) — \(reason) (mode=\(mode.rawValue))")
        }
    }

    func clearHoldLog() { lastHoldSignature = nil }

    /// Suspend until dispatch work is allowed again. Used between batch
    /// iterations so a template/repeat run yields the machine at the next
    /// boundary instead of hogging it to the end.
    func waitWhileHeld() async {
        while !Task.isCancelled && !allowsDispatchWork() {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}
