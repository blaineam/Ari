//
//  LiveCameraSession.swift
//  Ari
//
//  A camera that hands over a frame when one is wanted, and not before.
//
//  The camera runs at thirty frames a second and a model takes seconds to
//  answer, so the interesting problem is not capture — it is refusing almost
//  every frame. A naive loop sends whatever arrives and ends up with a queue of
//  questions about a scene that has already changed, each answer describing a
//  moment further in the past.
//
//  So nothing is captured on a timer. The session keeps only the most recent
//  frame, and hands it over when asked — which happens when the previous answer
//  came back. The result self-regulates: a fast model looks often, a slow one
//  looks rarely, and neither falls behind.
//

import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import VideoToolbox

@MainActor
final class LiveCameraSession: NSObject, ObservableObject {

    enum Availability: Equatable {
        case ready
        case needsPermission
        case denied
        case unavailable(String)
    }

    @Published private(set) var availability: Availability = .needsPermission
    @Published private(set) var isRunning = false
    /// Set once a frame has arrived, so the interface can stop saying
    /// "starting" without waiting on a timer.
    @Published private(set) var hasFrame = false

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "com.blaineam.Ari.camera", qos: .userInitiated)

    /// The most recent frame. Overwritten constantly and read rarely; that
    /// asymmetry is the whole design.
    private let frameLock = NSLock()
    nonisolated(unsafe) private var latest: CGImage?

    // MARK: Permission

    func requestAccess() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            availability = .ready
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            availability = granted ? .ready : .denied
        case .denied, .restricted:
            availability = .denied
        @unknown default:
            availability = .denied
        }
    }

    // MARK: Running

    func start() async {
        await requestAccess()
        guard availability == .ready else { return }
        guard !isRunning else { return }

        if session.inputs.isEmpty {
            guard configure() else { return }
        }
        let session = self.session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // startRunning blocks; on the main actor it would stall the
                // interface for as long as the camera takes to warm up.
                session.startRunning()
                continuation.resume()
            }
        }
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        let session = self.session
        queue.async { session.stopRunning() }
        isRunning = false
        hasFrame = false
        frameLock.lock(); latest = nil; frameLock.unlock()
    }

    private func configure() -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            availability = .unavailable("No camera is available.")
            return false
        }
        session.addInput(input)

        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        // Frames that arrive while the last one is still being converted are
        // dropped rather than queued: a stale frame has no value here.
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            availability = .unavailable("The camera can't deliver frames.")
            return false
        }
        session.addOutput(output)
        return true
    }

    // MARK: Frames

    /// The most recent frame, or nil if none has arrived yet.
    func currentFrame() -> CGImage? {
        frameLock.lock()
        defer { frameLock.unlock() }
        return latest
    }
}

extension LiveCameraSession: AVCaptureVideoDataOutputSampleBufferDelegate {

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        guard let image else { return }

        frameLock.lock()
        let first = latest == nil
        latest = image
        frameLock.unlock()

        if first {
            Task { @MainActor in self.hasFrame = true }
        }
    }
}
