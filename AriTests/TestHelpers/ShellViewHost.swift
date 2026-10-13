//
//  ShellViewHost.swift
//  AriTests
//
//  Hosts a SwiftUI view in a real window so its body, bindings, `.onAppear`
//  and `.task` blocks actually run, then reads back what it drew. Settings
//  sheets and pickers are pure view code; this is the cheapest honest way to
//  know they still build a body for every state they can be in.
//

import SwiftUI
import UIKit
import XCTest

@MainActor
final class ShellHostedView {
    let window: UIWindow
    let controller: UIViewController
    private let fitting: (CGSize) -> CGSize

    fileprivate init(window: UIWindow, controller: UIViewController, fitting: @escaping (CGSize) -> CGSize) {
        self.window = window
        self.controller = controller
        self.fitting = fitting
    }

    private func spinRunLoopOnce() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }

    /// Lets layout, appearance callbacks and queued main-actor work run. Each
    /// pass drains the run loop once, so this is bounded and never sleeps.
    func settle(passes: Int = 6) async {
        for _ in 0..<passes {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            spinRunLoopOnce()
            await Task.yield()
        }
    }

    /// Every accessibility label and value found in the hosted tree.
    var texts: [String] {
        var found: [String] = []
        ShellHostedView.collect(controller.view!, into: &found)
        return found
    }

    var allText: String { texts.joined(separator: "\n") }

    /// The natural height of the content at the hosted width.
    var contentHeight: CGFloat {
        fitting(CGSize(width: window.bounds.width, height: .greatestFiniteMagnitude)).height
    }

    /// How much content the hosted screen has: the tallest scroll view's
    /// content height (a ScrollView, List or Form), or, for a screen that does
    /// not scroll, the height SwiftUI says it needs. Comparing two
    /// renderings of the same screen with this tells whether a state added or
    /// removed anything, without depending on text being exposed.
    var contentExtent: CGFloat {
        var tallest: CGFloat = 0
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView { tallest = max(tallest, scroll.contentSize.height) }
            view.subviews.forEach(walk)
        }
        walk(controller.view)
        return tallest > 0 ? tallest : contentHeight
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }

    private static func collect(_ object: Any, into found: inout [String]) {
        if let label = (object as? NSObject)?.accessibilityLabel, !label.isEmpty {
            found.append(label)
        }
        if let view = object as? UIView {
            if let elements = view.accessibilityElements {
                for element in elements { collect(element, into: &found) }
            }
            for sub in view.subviews { collect(sub, into: &found) }
        }
        if let nsObject = object as? NSObject, !(object is UIView) {
            let count = nsObject.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for i in 0..<count {
                    if let child = nsObject.accessibilityElement(at: i) { collect(child, into: &found) }
                }
            }
        }
    }
}

@MainActor
enum ShellViewHost {
    /// A tall window by default so lazy stacks lay out every row.
    static func host<V: View>(_ view: V,
                              size: CGSize = CGSize(width: 402, height: 3000),
                              dark: Bool = false) throws -> ShellHostedView {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("the test host has no window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        return ShellHostedView(window: window, controller: controller,
                               fitting: { controller.sizeThatFits(in: $0) })
    }
}
