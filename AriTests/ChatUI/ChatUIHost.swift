//
//  ChatUIHost.swift
//  AriTests
//
//  Hosts a SwiftUI view in a real UIWindow so its body is evaluated and laid
//  out, then reads back what it rendered through the accessibility tree.
//
//  Used by the Chat UI tests to cover view bodies without a UI-test run.
//

import XCTest
import SwiftUI
@testable import Ari

#if canImport(UIKit)
import UIKit

/// One short turn of the main run loop. A plain function because
/// `RunLoop.run(mode:before:)` is unavailable from async contexts.
func pumpMainRunLoop() {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
}

/// Spins the main run loop until `condition` holds or `timeout` passes.
@MainActor
func spinUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        pumpMainRunLoop()
        await Task.yield()
    }
    return condition()
}

@MainActor
final class ChatUIHost {
    let window: UIWindow
    let controller: UIHostingController<AnyView>

    /// Hosts `view` in a window sized like an iPhone. Nil when the test host
    /// has no window scene (the caller `XCTUnwrap`s so that fails loudly).
    init?<V: View>(_ view: V, size: CGSize = CGSize(width: 402, height: 874)) {
        Self.enableAccessibilityTree()
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return nil }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        controller = UIHostingController(rootView: AnyView(view))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        layout()
    }

    /// Asks the accessibility runtime to build SwiftUI's accessibility tree in
    /// this process, as UI automation does, so the walk below can read what the
    /// views drew. Best effort: the symbols are looked up at run time and the
    /// walk reports an empty tree if they are missing.
    private static let accessibilityEnabled: Void = {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return }
        typealias SetEnabled = @convention(c) (Bool) -> Void
        for name in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let symbol = dlsym(handle, name) {
                unsafeBitCast(symbol, to: SetEnabled.self)(true)
            }
        }
    }()

    static func enableAccessibilityTree() { _ = accessibilityEnabled }

    deinit {
        let window = self.window
        MainActor.assumeIsolated {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    /// One full layout pass.
    func layout() {
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        CATransaction.flush()
    }

    /// Lets queued main-actor work (`.task`, `onAppear` state changes) run,
    /// then lays out again. Yields rather than sleeping.
    func settle(turns: Int = 6) async {
        for _ in 0..<turns {
            await Task.yield()
            layout()
        }
    }

    /// Runs the main run loop in short turns until `condition` holds or
    /// `timeout` passes. For work that hops through a background queue (image
    /// decoding, analysis) where yielding alone cannot know when it finished.
    @discardableResult
    func settle(until condition: () -> Bool, timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            pumpMainRunLoop()
            await Task.yield()
            layout()
        }
        layout()
        return condition()
    }

    /// The hosted view controller and everything presented over it (sheets,
    /// covers, alerts), top-most last.
    func presentedRoots() -> [UIViewController] {
        var roots: [UIViewController] = [controller]
        while let next = roots.last?.presentedViewController { roots.append(next) }
        return roots
    }

    /// Every accessibility label/value/identifier the hosted tree exposes.
    func accessibilityStrings() -> [String] {
        var out: [String] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            if let l = object.accessibilityLabel, !l.isEmpty { out.append(l) }
            if let v = object.accessibilityValue, !v.isEmpty { out.append(v) }
            if let i = Self.identifier(of: object), !i.isEmpty {
                out.append("#" + i)
            }
            if let view = object as? UIView {
                for sub in view.subviews { visit(sub) }
            }
            if let elements = object.accessibilityElements {
                for case let e as NSObject in elements { visit(e) }
            }
            let n = object.accessibilityElementCount()
            if n != NSNotFound, n > 0, n < 500 {
                for i in 0..<n {
                    if let e = object.accessibilityElement(at: i) as? NSObject { visit(e) }
                }
            }
        }
        for root in presentedRoots() { visit(root.view) }
        return out
    }

    /// The accessibility identifier of a UIView or a SwiftUI accessibility
    /// node (which only answers the selector, without declaring the protocol).
    static func identifier(of object: NSObject) -> String? {
        let selector = NSSelectorFromString("accessibilityIdentifier")
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    /// The first accessibility element (view or SwiftUI node) with this identifier.
    func accessibilityElement(identifier: String) -> NSObject? {
        var found: NSObject?
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            if Self.identifier(of: object) == identifier { found = object; return }
            if let view = object as? UIView { for sub in view.subviews { visit(sub) } }
            if let elements = object.accessibilityElements {
                for case let e as NSObject in elements { visit(e) }
            }
            let n = object.accessibilityElementCount()
            if n != NSNotFound, n > 0, n < 500 {
                for i in 0..<n {
                    if let e = object.accessibilityElement(at: i) as? NSObject { visit(e) }
                }
            }
        }
        for root in presentedRoots() { visit(root.view) }
        return found
    }

    /// The first accessibility element whose label contains `text`.
    func accessibilityElement(labelContaining text: String) -> NSObject? {
        var found: NSObject?
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard found == nil, seen.insert(ObjectIdentifier(object)).inserted else { return }
            if let label = object.accessibilityLabel, label.contains(text), object.isAccessibilityElement { found = object; return }
            if let view = object as? UIView { for sub in view.subviews { visit(sub) } }
            if let elements = object.accessibilityElements {
                for case let e as NSObject in elements { visit(e) }
            }
            let n = object.accessibilityElementCount()
            if n != NSNotFound, n > 0, n < 500 {
                for i in 0..<n {
                    if let e = object.accessibilityElement(at: i) as? NSObject { visit(e) }
                }
            }
        }
        for root in presentedRoots() { visit(root.view) }
        return found
    }

    /// Presses a button of the alert currently on screen by running its handler.
    @discardableResult
    func tapAlertAction(titled title: String) -> Bool {
        guard let alert = presentedRoots().last as? UIAlertController,
              let action = alert.actions.first(where: { $0.title == title }),
              let block = action.value(forKey: "handler") else { return false }
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        unsafeBitCast(block as AnyObject, to: Handler.self)(action)
        alert.dismiss(animated: false)
        return true
    }

    /// The alert currently on screen, if any.
    var presentedAlert: UIAlertController? { presentedRoots().last as? UIAlertController }

    /// Every UIKit view of a type in the hosted tree.
    func subviews<T: UIView>(ofType type: T.Type) -> [T] {
        var out: [T] = []
        func walk(_ view: UIView) {
            if let match = view as? T { out.append(match) }
            for sub in view.subviews { walk(sub) }
        }
        walk(controller.view)
        return out
    }

    /// True when the test host exposes SwiftUI's accessibility tree at all.
    /// Text assertions are gated on this so a host that doesn't surface it
    /// still gets the layout assertions.
    var exposesAccessibility: Bool { !accessibilityStrings().isEmpty }

    func hasText(_ needle: String) -> Bool {
        accessibilityStrings().contains { $0.contains(needle) }
    }

    /// Size SwiftUI wants for the root content, less the window's safe areas
    /// (the hosting controller adds them) — a stand-in for "it drew something"
    /// when no text is exposed. An empty view measures zero.
    func fittingSize(width: CGFloat = 402) -> CGSize {
        let size = controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let insets = controller.view.safeAreaInsets
        return CGSize(width: max(0, size.width - insets.left - insets.right),
                      height: max(0, size.height - insets.top - insets.bottom))
    }
}
#endif
