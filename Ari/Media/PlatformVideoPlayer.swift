//
//  PlatformVideoPlayer.swift
//  Ari
//
//  SwiftUI's `VideoPlayer` on the Mac, in 7.1.0 build 732, aborted the app the
//  moment it was first put on screen: `_AVKit_SwiftUI`'s player view is a
//  subclass of AVKit's `AVPlayerView`, and the Swift runtime could not find
//  that superclass (`getSuperclassMetadata` → fatalError) because AVKit itself
//  was never loaded. `import AVKit` only autolinks a framework, and the linker
//  drops an autolinked framework nothing references directly — every use in
//  Ari went through the `_AVKit_SwiftUI` overlay, so the Mac binary linked
//  `_AVKit_SwiftUI` but not `AVKit`. The showcase's camera-shake (film) demo
//  was the first `VideoPlayer` most people reached.
//
//  Two belts: the Mac app target links AVKit explicitly
//  (`OTHER_LDFLAGS[sdk=macosx*]`), and on the Mac this view hosts an
//  `AVPlayerView` directly, which references AVKit's class itself, so the link
//  can never be dead-stripped again.
//

import SwiftUI
import AVKit

/// A video player for every platform: `VideoPlayer` on iOS, an `AVPlayerView`
/// on the Mac.
struct PlatformVideoPlayer: View {
    let player: AVPlayer
    /// The Mac's inline transport controls; iOS's `VideoPlayer` manages its own.
    var showsControls: Bool = true

    var body: some View {
        #if os(macOS)
        MacPlayerView(player: player, showsControls: showsControls)
        #else
        VideoPlayer(player: player)
        #endif
    }
}

#if os(macOS)
/// `AVPlayerView` in SwiftUI.
struct MacPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var showsControls: Bool = true

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = showsControls ? .inline : .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = showsControls
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        view.controlsStyle = showsControls ? .inline : .none
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}
#endif
