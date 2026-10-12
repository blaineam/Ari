//
//  DrawThingsStubStream.swift
//  AriTests
//
//  A finished Draw Things generation as gRPC bytes, for ProviderStub: one
//  message carrying `frames` solid-colour tensors, then OK trailers. Lets a
//  test run anything that talks to a Draw Things server without one.
//

import Foundation
import CoreGraphics
import SwiftProtobuf
@testable import Ari

enum DrawThingsStubStream {

    /// The reply for one generation that produced `frames` pictures.
    static func reply(frames: Int, size: Int = 64, red: CGFloat = 0.1, green: CGFloat = 0.7, blue: CGFloat = 0.2) throws -> ProviderStub.Reply {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let picture = context.makeImage()!
        guard let tensor = DrawThingsTensor.encode(picture, width: size, height: size) else {
            throw DrawThingsError.invalidResponse
        }
        var result = ImageGenerationResponse()
        result.generatedImages = Array(repeating: tensor, count: frames)

        var body = DrawThingsFraming.frame(try result.serializedData())
        var trailers = DrawThingsFraming.frame(Data("grpc-status: 0\r\n".utf8))
        trailers[trailers.startIndex] = 0x80
        body.append(trailers)
        return .data(body, headers: ["Content-Type": "application/grpc"])
    }

    /// The generation request a recorded call carried.
    static func request(of recorded: ProviderStub.Recorded) throws -> ImageGenerationRequest {
        var buffer = recorded.body
        guard case .message(let payload)? = try DrawThingsFraming.drain(&buffer).first else {
            throw DrawThingsError.invalidResponse
        }
        return try ImageGenerationRequest(serializedBytes: payload)
    }
}
