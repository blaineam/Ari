//
//  CarPlaySceneDelegate.swift
//  Ari
//
//  Ari in the car: a voice-based conversational CarPlay app. The ONLY screen
//  is the system Voice Control template — a prompt, an animated status icon
//  and at most two buttons — so there is nothing to read or tap beyond the
//  one big control. The conversation itself runs in CarPlayVoiceSession.
//
//  Gating: the scene only connects when the build carries the CarPlay
//  voice-based-conversation entitlement (see docs/CARPLAY.md — it is not in
//  the shipping entitlements yet), and everything here is also behind
//  `#available(iOS 26.4)`, the first OS with the category. Without either, this
//  file is dead code and Ari behaves exactly as before.
//

#if os(iOS)
import CarPlay
import UIKit

final class AriCarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: AnyObject?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        guard #available(iOS 26.4, *) else { return }
        MainActor.assumeIsolated {
            let controller = CarPlayVoiceController(interfaceController: interfaceController)
            self.controller = controller
            controller.start()
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        guard #available(iOS 26.4, *) else { return }
        MainActor.assumeIsolated {
            (controller as? CarPlayVoiceController)?.teardown()
            controller = nil
        }
    }
}

/// Renders `CarPlayVoiceSession.state` as a Voice Control template and turns
/// button taps into session commands.
@available(iOS 26.4, *)
@MainActor
final class CarPlayVoiceController {
    private enum Identifier {
        static let ready = "ready"
        static let listening = "listening"
        static let thinking = "thinking"
        static let speaking = "speaking"
        static let unavailable = "unavailable"
    }

    private let interfaceController: CPInterfaceController
    private let session: CarPlayVoiceSession
    private var template: CPVoiceControlTemplate?

    init(
        interfaceController: CPInterfaceController,
        session: CarPlayVoiceSession? = nil
    ) {
        self.interfaceController = interfaceController
        self.session = session ?? CarPlayVoiceSession(
            listener: CarPlaySpeechListener(),
            speaker: CarPlaySynthesizer(),
            cues: CarPlayCuePlayer(),
            inference: CarPlayLiveInference()
        )
    }

    func start() {
        session.onStateChange = { [weak self] state in self?.render(state) }
        let template = makeTemplate()
        self.template = template
        interfaceController.setRootTemplate(template, animated: false) { [weak self] _, _ in
            // Opening Ari in the car is the request to talk: go hands-free.
            Task { @MainActor in self?.session.talk() }
        }
    }

    func teardown() {
        session.onStateChange = nil
        session.teardown()
        template = nil
    }

    // MARK: Template

    private func makeTemplate() -> CPVoiceControlTemplate {
        let states = [
            CPVoiceControlState(identifier: Identifier.ready, titleVariants: ["Tap Talk to speak with Ari", "Talk to Ari"],
                                image: Self.symbol("mic.fill"), repeats: false),
            CPVoiceControlState(identifier: Identifier.listening, titleVariants: ["Listening…"],
                                image: Self.animatedSymbol("waveform", frames: 6), repeats: true),
            CPVoiceControlState(identifier: Identifier.thinking, titleVariants: ["Thinking…"],
                                image: Self.animatedSymbol("ellipsis", frames: 4), repeats: true),
            CPVoiceControlState(identifier: Identifier.speaking, titleVariants: ["Ari is speaking"],
                                image: Self.animatedSymbol("speaker.wave.3.fill", frames: 4), repeats: true),
            CPVoiceControlState(identifier: Identifier.unavailable, titleVariants: ["Ari can't listen right now"],
                                image: Self.symbol("exclamationmark.triangle.fill"), repeats: false),
        ]
        for voiceState in states {
            voiceState.actionButtons = buttons(for: voiceState.identifier)
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    private func render(_ state: CarPlayVoiceState) {
        guard let template else { return }
        let identifier: String
        switch state {
        case .ready: identifier = Identifier.ready
        case .listening: identifier = Identifier.listening
        case .thinking: identifier = Identifier.thinking
        case .speaking: identifier = Identifier.speaking
        case .unavailable: identifier = Identifier.unavailable
        }
        template.activateVoiceControlState(withIdentifier: identifier)
    }

    /// At most two buttons per state (`CPVoiceControlTemplate.maximumActionButtonCount`).
    private func buttons(for identifier: String) -> [CPButton] {
        func button(_ title: String, _ symbol: String, _ action: @escaping @MainActor (CarPlayVoiceSession) -> Void) -> CPButton {
            let button = CPButton(image: Self.symbol(symbol)) { [weak self] _ in
                Task { @MainActor in
                    if let session = self?.session { action(session) }
                }
            }
            button.title = title
            return button
        }
        switch identifier {
        case Identifier.ready, Identifier.unavailable:
            return [button("Talk", "mic.fill") { $0.talk() }]
        case Identifier.listening, Identifier.thinking:
            return [button("Cancel", "xmark") { $0.stop() }]
        case Identifier.speaking:
            return [button("Skip", "forward.fill") { $0.skip() }, button("Stop", "stop.fill") { $0.stop() }]
        default:
            return []
        }
    }

    // MARK: Images (max 150×150 pt)

    private static func symbol(_ name: String) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: 72, weight: .medium)
        return UIImage(systemName: name, withConfiguration: configuration) ?? UIImage()
    }

    /// The animated status icon: the symbol's variable value sweeps up and
    /// back, which reads as a pulse on both light and dark car displays.
    private static func animatedSymbol(_ name: String, frames: Int) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: 72, weight: .medium)
        let steps = (0..<frames).map { Double($0 + 1) / Double(frames) }
        let sweep = steps + steps.dropLast().reversed()
        let images = sweep.compactMap { UIImage(systemName: name, variableValue: $0, configuration: configuration) }
        return UIImage.animatedImage(with: images, duration: 1.2) ?? symbol(name)
    }
}
#endif
