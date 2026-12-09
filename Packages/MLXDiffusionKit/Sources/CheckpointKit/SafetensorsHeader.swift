//
//  SafetensorsHeader.swift
//  CheckpointKit
//
//  The table of contents at the front of a `.safetensors` file.
//
//  The format is an 8-byte little-endian length, that many bytes of JSON
//  naming every tensor (dtype, shape, byte range), then the raw data. Reading
//  the JSON is enough to know what a file is — which network, which variant,
//  whether it is all there — without touching the gigabytes behind it.
//

import Foundation

public struct SafetensorsHeader: Sendable, Equatable {

    public struct Tensor: Sendable, Equatable {
        public var dtype: String
        public var shape: [Int]
        public var start: Int
        public var end: Int

        /// Saturating product: a hostile header can name a shape whose product overflows
        /// Int (a trap, so a crafted file crashed the importer). Capped at 2^40 elements,
        /// far above any real tensor, so sums and `* bytesPerElement` downstream cannot overflow.
        public var elementCount: Int {
            let cap = 1 << 40
            var total = 1
            for dim in shape {
                let (product, overflow) = total.multipliedReportingOverflow(by: max(dim, 0))
                if overflow || product > cap { return cap }
                total = product
            }
            return total
        }
    }

    public enum ReadError: Error, Equatable, Sendable {
        /// Too short to hold even the length prefix, or the length is absurd.
        case notSafetensors
        /// The header is there but is not the JSON the format promises.
        case malformedHeader
        /// The header names more bytes than the file holds — almost always a
        /// download that stopped partway.
        case truncated(expected: Int64, actual: Int64)
    }

    /// Every tensor, by name.
    public var tensors: [String: Tensor]
    /// The free-form `__metadata__` block, when the file has one.
    public var metadata: [String: String]
    /// Bytes before the first tensor: the prefix plus the JSON.
    public var dataOffset: Int
    public var fileSize: Int64

    /// A header can be large (hundreds of kilobytes for a checkpoint with
    /// thousands of tensors) but never hundreds of megabytes; anything that
    /// claims to be is not this format.
    static let maximumHeaderBytes = 100 << 20

    public static func read(from url: URL) throws -> SafetensorsHeader {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = Int64(try handle.seekToEnd())
        try handle.seek(toOffset: 0)

        guard fileSize >= 8, let prefix = try handle.read(upToCount: 8), prefix.count == 8 else {
            throw ReadError.notSafetensors
        }
        let length = prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard length >= 2, length <= UInt64(maximumHeaderBytes) else { throw ReadError.notSafetensors }
        guard Int64(length) + 8 <= fileSize else {
            throw ReadError.truncated(expected: Int64(length) + 8, actual: fileSize)
        }
        guard let json = try handle.read(upToCount: Int(length)), json.count == Int(length) else {
            throw ReadError.notSafetensors
        }
        return try parse(json: json, fileSize: fileSize)
    }

    /// Parses the JSON block. Separate from `read` so tests can build headers
    /// in memory.
    public static func parse(json: Data, fileSize: Int64) throws -> SafetensorsHeader {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw ReadError.malformedHeader
        }
        var tensors: [String: Tensor] = [:]
        var metadata: [String: String] = [:]
        var furthest = 0
        for (name, value) in object {
            if name == "__metadata__" {
                if let map = value as? [String: Any] {
                    for (key, item) in map { metadata[key] = item as? String ?? "\(item)" }
                }
                continue
            }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let shape = entry["shape"] as? [Int],
                  let offsets = entry["data_offsets"] as? [Int], offsets.count == 2,
                  offsets[0] >= 0, offsets[1] >= offsets[0],
                  !shape.contains(where: { $0 < 0 }), shape.count <= 32
            else { throw ReadError.malformedHeader }
            tensors[name] = Tensor(dtype: dtype, shape: shape, start: offsets[0], end: offsets[1])
            furthest = max(furthest, offsets[1])
        }
        let dataOffset = 8 + json.count
        let (expected, overflow) = Int64(dataOffset).addingReportingOverflow(Int64(furthest))
        guard !overflow else { throw ReadError.malformedHeader }
        guard expected <= fileSize else { throw ReadError.truncated(expected: expected, actual: fileSize) }
        return SafetensorsHeader(tensors: tensors, metadata: metadata, dataOffset: dataOffset, fileSize: fileSize)
    }

    /// Builds the bytes of a safetensors file. Used by tests to make tiny
    /// fixtures with real key names; never by the app.
    public static func encode(
        _ entries: [(name: String, dtype: String, shape: [Int])],
        metadata: [String: String]? = nil
    ) -> Data {
        var header: [String: Any] = [:]
        var offset = 0
        var payload = Data()
        for entry in entries {
            let width: Int
            switch entry.dtype {
            case "F32", "I32", "U32": width = 4
            case "F64", "I64", "U64": width = 8
            case "U8", "I8", "BOOL", "F8_E4M3", "F8_E5M2": width = 1
            default: width = 2
            }
            let bytes = entry.shape.reduce(1, *) * width
            header[entry.name] = ["dtype": entry.dtype, "shape": entry.shape, "data_offsets": [offset, offset + bytes]]
            payload.append(Data(count: bytes))
            offset += bytes
        }
        if let metadata { header["__metadata__"] = metadata }
        var json = (try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])) ?? Data("{}".utf8)
        // The format pads the header with spaces to an 8-byte boundary.
        while json.count % 8 != 0 { json.append(0x20) }
        var length = UInt64(json.count).littleEndian
        var data = Data(bytes: &length, count: 8)
        data.append(json)
        data.append(payload)
        return data
    }
}
