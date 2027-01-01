import XCTest
import SwiftUI
import Observation
import MillerSuite
@testable import Ari

/// A store with fixed offers, so the screens can be drawn without the App Store.
@MainActor @Observable
private final class FixedStore: SuiteShowcaseStore {
    var offers: [SuiteShowcaseOffer]
    var busy = false
    var message: String?
    private(set) var loads = 0
    private(set) var bought: [String] = []
    private(set) var restores = 0
    var outcome = SuiteShowcaseOutcome.bought

    init(offers: [SuiteShowcaseOffer] = [], message: String? = nil) {
        self.offers = offers
        self.message = message
    }
    func load() async { loads += 1 }
    func buy(_ id: String) async -> SuiteShowcaseOutcome { bought.append(id); return outcome }
    func restore() async { restores += 1 }
}

private func offer(_ id: String, _ term: SuiteShowcaseOffer.Term, _ price: Decimal,
                   owned: Bool = false, bundle: SuiteTier? = nil) -> SuiteShowcaseOffer {
    SuiteShowcaseOffer(id: id, name: id.components(separatedBy: ".").last ?? id, displayPrice: "$\(price)",
                       price: price, term: term, owned: owned, bundle: bundle)
}

/// The plans screens, drawn in a real window: each state has to put something on screen, and states that differ for the
/// person have to look different.
@MainActor
final class AriPaywallScreenTests: XCTestCase {
    private var windows: [UIWindow] = []
    private let phone = CGSize(width: 402, height: 874)
    private let tablet = CGSize(width: 1024, height: 1366)

    private var monthly: String { AriSuiteConfig.ownSubscriptionIDs[0] }
    private var yearly: String { AriSuiteConfig.ownSubscriptionIDs[1] }
    private var lifetime: String { AriSuiteConfig.lifetimeProductID }

    private func own(owned: Bool = false) -> [SuiteShowcaseOffer] {
        [offer(monthly, .monthly(trialDays: nil), 2.99, owned: owned),
         offer(yearly, .yearly(trialDays: 7), 14.99, owned: owned),
         offer(lifetime, .once, 24.99, owned: owned)]
    }
    private var bundles: [SuiteShowcaseOffer] {
        [offer("com.blaineam.Ari.suite.suite.monthly", .monthly(trialDays: nil), 4.99, bundle: .suite),
         offer("com.blaineam.Ari.suite.suite.yearly", .yearly(trialDays: nil), 39.99, bundle: .suite),
         offer("com.blaineam.Ari.suite.ultimate.monthly", .monthly(trialDays: nil), 9.99, bundle: .ultimate),
         offer("com.blaineam.Ari.suite.ultimate.yearly", .yearly(trialDays: nil), 79.99, bundle: .ultimate)]
    }

    override func tearDown() async throws {
        for window in windows { window.isHidden = true; window.rootViewController = nil }
        windows.removeAll()
        try await super.tearDown()
    }

    private func show<V: View>(_ view: V, size: CGSize) async throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        windows.append(window)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        return window
    }

    private func picture(_ window: UIWindow) -> Data {
        UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    /// A blank window compresses to almost nothing; a screen with text and artwork does not.
    private func assertDrawn(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(data.count, 20_000, "the screen is blank", file: file, line: line)
    }

    private func showcase(_ store: FixedStore, focus: String? = nil, thanks: String? = nil) -> SuiteShowcaseView {
        SuiteShowcaseView(store: store, content: .ariHelper(thanks: thanks), style: .ariHelper, focus: focus)
    }

    func testTheShowcaseAsksTheStoreAndShowsItsOffers() async throws {
        let empty = FixedStore(), full = FixedStore(offers: own() + bundles)
        let without = picture(try await show(showcase(empty), size: phone))
        let with = picture(try await show(showcase(full), size: phone))
        XCTAssertEqual(empty.loads, 1)
        XCTAssertEqual(full.loads, 1)
        assertDrawn(with)
        XCTAssertNotEqual(without, with, "offers and prices must be visible")
        XCTAssertTrue(full.bought.isEmpty, "opening the screen never buys")
        XCTAssertEqual(full.restores, 0)
    }

    func testTheShowcaseOnEveryShapeAndTextSize() async throws {
        let store = FixedStore(offers: own() + bundles, message: "Waiting for approval.")
        for size in [tablet, CGSize(width: 874, height: 402), CGSize(width: 375, height: 667)] {
            assertDrawn(picture(try await show(showcase(store, focus: lifetime), size: size)))
        }
        let large = showcase(store).environment(\.dynamicTypeSize, .accessibility3)
        assertDrawn(picture(try await show(large, size: phone)))
        let dark = showcase(store).environment(\.colorScheme, .dark)
        assertDrawn(picture(try await show(dark, size: phone)))
    }

    func testOpenedOnABundlePlanAndForAnEarlierBuyer() async throws {
        let plain = picture(try await show(showcase(FixedStore(offers: own() + bundles)), size: phone))
        let onBundle = picture(try await show(showcase(FixedStore(offers: own() + bundles),
                                                       focus: "com.blaineam.Ari.suite.ultimate.yearly"), size: phone))
        XCTAssertNotEqual(plain, onBundle, "a bundle's plans replace the app's own")
        let earlier = picture(try await show(showcase(FixedStore(offers: own(owned: true)), thanks: "Thank you."), size: phone))
        assertDrawn(earlier)
        XCTAssertNotEqual(plain, earlier)
    }

    /// With no price after the wait, the screen says so instead of spinning for ever.
    func testAStoreThatNeverAnswersIsReported() async throws {
        let store = FixedStore()
        let window = try await show(showcase(store), size: phone)
        let before = picture(window)
        try await Task.sleep(for: .seconds(13))
        XCTAssertNotEqual(before, picture(window))
        XCTAssertEqual(store.loads, 1)
    }

    func testTheAppsOwnStoreAndTheBundlesActAsOne() async {
        let ownStore = FixedStore(offers: own()), bundleStore = FixedStore(offers: bundles, message: "Bundles are unavailable.")
        let both = SuiteCombinedShowcaseStore(own: ownStore, bundles: bundleStore)
        XCTAssertEqual(both.offers.count, own().count + bundles.count)
        XCTAssertFalse(both.busy)
        await both.load()
        XCTAssertEqual([ownStore.loads, bundleStore.loads], [1, 1])
        let first = await both.buy(yearly)
        XCTAssertEqual(first, .bought)
        XCTAssertEqual(ownStore.bought, [yearly])
        XCTAssertTrue(bundleStore.bought.isEmpty)
        _ = await both.buy(bundles[0].id)
        XCTAssertEqual(bundleStore.bought, [bundles[0].id])
        XCTAssertEqual(ownStore.loads, 2, "a bundle changes what the app's own store owns")
        await both.restore()
        XCTAssertEqual([ownStore.restores, bundleStore.restores], [0, 1], "one App Store sync only")
    }

    func testTheBundlePlanListDrawsAndReportsAnEmptyStore() async throws {
        let model = SuitePaywallModel(bundleID: AriSuiteConfig.bundleID, family: .utility,
                                      lifetimeProductID: lifetime,
                                      ownSubscriptionIDs: AriSuiteConfig.ownSubscriptionIDs, ownName: "Ari")
        let view = SuitePaywallView(model: model, content: AriPaywall.content)
        assertDrawn(picture(try await show(view, size: phone)))
        assertDrawn(picture(try await show(SuitePaywallView(model: model, content: AriPaywall.content), size: tablet)))
        let adapter = SuiteModelShowcaseStore(model: model)
        let unknown = await adapter.buy("com.example.not-sold")
        XCTAssertEqual(unknown, .failed, "a product that is not listed is never bought")
    }

    func testAPaywallSheetLockPanelAndSettingsPageDraw() async throws {
        assertDrawn(picture(try await show(AriPaywallSheet(), size: phone)))
        assertDrawn(picture(try await show(AriLockedPanel(feature: .moreModels, fillsSpace: true), size: phone)))
        assertDrawn(picture(try await show(ScrollView { AriSuiteSettingsPage() }, size: phone)))
    }
}
