//
//  PlansOffer.swift
//  Ari
//
//  Shows Ari's plans on its own, rarely, to someone who keeps using Ari and has bought nothing. The rule is the
//  shared one (MillerSuite, SuiteOffer.swift), with replies as the measure: the first reply earns the first
//  offer, three in all, weeks apart, and a quiet week around a review request. The only moment it may appear
//  is when the person moves to another conversation, never during a reply, a voice chat or while they type.
//

import Foundation
import MillerSuite
import SwiftUI

@MainActor
enum PlansOffer {
    /// The first good reply earns the first offer, as in every app. A reply is quick to get, so the later ones take more of them.
    static let rules = SuiteOfferRules(daysOfUse: 1, wins: 1, repeats: [.init(days: 30, wins: 30), .init(days: 90, wins: 30)])

    static let center = makeCenter()

    private static func makeCenter() -> SuiteOfferCenter {
        let center = SuiteOfferCenter(
            policy: SuiteOfferPolicy(appID: AriSuiteConfig.bundleID, rules: rules),
            productIDs: [AriSuiteConfig.lifetimeProductID] + AriSuiteConfig.ownSubscriptionIDs,
            ownership: {
                await AriSuite.shared.refresh()
                if AriSuite.shared.isPro { return .paid }
                if await AriOwnEntitlement.earlierPurchase() == .unknown { return .unknown }
                return await .check(alreadyPaid: false)
            })
        center.isEnabled = !AriScreenshotMode.skipsLaunchServices
        return center
    }

    /// Ari finished a reply: it counts for the plans offer and for the review request, which keep out of each
    /// other's way.
    nonisolated static func replyFinished() {
        AppStoreRatingManager.shared.incrementSignificantActionCount()
        Task { @MainActor in
            center.finishedSomething()
            if center.mayAskForReview { AppStoreRatingManager.shared.requestReviewIfAppropriate() }
        }
    }
}

/// On the chat screen: offers the plans when another conversation is opened and nothing is running.
struct PlansOfferHost: ViewModifier {
    let conversation: UUID?
    let isBusy: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: conversation) { _, _ in if !isBusy { PlansOffer.center.calmMoment() } }
            .onChange(of: isBusy) { _, busy in if busy { PlansOffer.center.startedSomething() } }
            .suiteOffer(PlansOffer.center) { AriPaywallSheet() }
    }
}
