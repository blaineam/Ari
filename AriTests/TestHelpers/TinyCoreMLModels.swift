//
//  TinyCoreMLModels.swift
//  AriTests
//
//  Real Core ML models a few dozen bytes long, so the image pipelines can be
//  run end to end in the simulator without downloading anything. Each is a
//  hand-encoded `Model` protobuf (specification version 4) holding a one-layer
//  neural network, checked with `xcrun coremlcompiler compile` and a
//  prediction on the Mac when they were made:
//
//  - `relu`:    multiArray x [1,3,8,8] → ReLU → y [1,3,8,8]. Identity on
//               the 0…1 values an image tile carries.
//  - `upscale2`: multiArray x [1,3,8,8] → nearest-neighbour upsample ×2 →
//               y [1,3,16,16].
//  - `reluImage`: 8×8 RGB image x → ReLU → 8×8 RGB image y.
//  - `lightnessToChroma`: multiArray x [1,1,8,8] → concat(x, x) →
//               y [1,2,8,8] — the shape of a colorizer (L in, a and b out).
//
//  Plus a stored-entry zip writer, for handing one to MediaModelStore the way
//  a download would arrive.
//

import Foundation
import CoreML

enum TinyCoreMLModels {

    static let relu = hex("0804122a0a130a01781a0e2a0c080108030808080810a0800452130a01791a0e2a0c080108030808080810a08004a21f120a0e0a01721201781a017992080252002801")
    static let upscale2 = hex("0804122a0a130a01781a0e2a0c080108030808080810a0800452130a01791a0e2a0c080108030810081010a08004a21f140a100a01751201781a0179920d04080208022801")
    static let reluImage = hex("0804121e0a0d0a01781a082206080810081814520d0a01791a082206080810081814a21f100a0e0a01721201781a01799208025200")
    static let lightnessToChroma = hex("0804122a0a130a01781a0e2a0c080108010808080810a0800452130a01791a0e2a0c080108020808080810a08004a21f130a0f0a01631201781201781a01798214002801")

    private static func hex(_ string: String) -> Data {
        var data = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    /// Writes the spec to a temp `.mlmodel`, compiles it and loads it on the CPU.
    static func load(_ spec: Data, in folder: URL) throws -> (model: MLModel, compiled: URL) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("tiny-\(UUID().uuidString).mlmodel")
        try spec.write(to: source)
        let compiled = try MLModel.compileModel(at: source)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        return (try MLModel(contentsOf: compiled, configuration: configuration), compiled)
    }

    // MARK: Zip

    struct ZipEntry {
        var name: String
        var data: Data
    }

    /// A zip of stored (uncompressed) entries — PKWARE layout, no descriptors.
    static func zip(_ entries: [ZipEntry]) -> Data {
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        var body = Data(), central = Data()
        for entry in entries {
            let name = Data(entry.name.utf8)
            let offset = body.count
            body += le32(0x0403_4b50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
            body += le32(entry.data.count) + le32(entry.data.count) + le16(name.count) + le16(0) + name + entry.data
            central += le32(0x0201_4b50) + le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
            central += le32(entry.data.count) + le32(entry.data.count) + le16(name.count) + le16(0) + le16(0)
            central += le16(0) + le16(0) + le32(0) + le32(offset) + name
        }
        let end = le32(0x0605_4b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
            + le32(central.count) + le32(body.count) + le16(0)
        return body + central + end
    }
}
