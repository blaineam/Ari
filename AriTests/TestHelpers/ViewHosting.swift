//
//  ViewHosting.swift
//  AriTests
//
//  Hosts a SwiftUI view in a real window so its body, subviews and modifiers
//  actually run, then lets the main actor drain (`Task.yield`, no sleeps).
//  iOS only: nothing here ever opens a window on the owner's Mac desktop.
//

#if os(iOS)
import XCTest
import SwiftUI
import UIKit

@MainActor
final class HostedView {
    let window: UIWindow
    let controller: UIViewController

    init(window: UIWindow, controller: UIViewController) {
        self.window = window
        self.controller = controller
    }

    /// Lets queued main-actor work (onAppear, tasks, state updates) run, then lays out.
    func settle(rounds: Int = 12) async {
        for _ in 0..<rounds {
            await Task.yield()
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }
    }

    func teardown() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Every accessibility label the hosted hierarchy exposes, in order.
    var labels: [String] {
        var found: [String] = []
        func walk(_ object: Any) {
            if let view = object as? UIView {
                if let label = view.accessibilityLabel, !label.isEmpty { found.append(label) }
                let count = view.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let element = view.accessibilityElement(at: index) { walk(element) }
                    }
                }
                for sub in view.subviews { walk(sub) }
            } else if let element = object as? NSObject {
                if let label = element.accessibilityLabel, !label.isEmpty { found.append(label) }
                if let children = element.accessibilityElements {
                    for child in children { walk(child) }
                }
            }
        }
        walk(controller.view as Any)
        return found
    }

    /// A rendering of the window; used to prove something was actually drawn.
    func snapshot() -> UIImage {
        UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }

    /// True when the picture has more than one colour in it (not an empty host).
    var drewSomething: Bool {
        guard let cg = snapshot().cgImage else { return false }
        let width = min(cg.width, 64), height = min(cg.height, 64)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let first = pixels.prefix(4)
        return stride(from: 0, to: pixels.count, by: 4).contains { Array(pixels[$0..<$0 + 4]) != Array(first) }
    }
}

@MainActor
enum ViewHosting {
    /// Hosts `view` in a window of the given size (regular size class, so
    /// split views show every column) and returns once it has settled.
    static func host<V: View>(_ view: V, size: CGSize = CGSize(width: 1024, height: 768),
                              dark: Bool = false) async throws -> HostedView {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("the test host has no window scene")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let controller = UIHostingController(rootView: view)
        controller.traitOverrides.horizontalSizeClass = size.width >= 700 ? .regular : .compact
        controller.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let hosted = HostedView(window: window, controller: controller)
        await hosted.settle()
        return hosted
    }
}
#endif
