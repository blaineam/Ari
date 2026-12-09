//
//  MediaDocumentTools.swift
//  Ari
//
//  On-device Office / PDF / image tools for Code Sessions.
//  All paths must be workspace-confined (caller validates via WorkspaceManager).
//  No cloud services; uses PDFKit, ImageIO, Core Image, and ZIP for Office OOXML.
//

import Foundation
import PDFKit
import ImageIO
import CoreImage
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Document text extraction & simple create

enum DocumentToolkit {

    enum DocError: LocalizedError {
        case unsupported(String)
        case failed(String)
        case empty

        var errorDescription: String? {
            switch self {
            case .unsupported(let s): return "Unsupported format: \(s)"
            case .failed(let s): return s
            case .empty: return "Document produced no text"
            }
        }
    }

    /// Extract human-readable text from common office/document types.
    /// Largest document read whole into memory (every format reads the file or its decoded text in full). The 16 MB read cap
    /// on read_file did not cover this tool.
    static let maxDocumentBytes = 32 * 1024 * 1024

    static func checkSize(_ url: URL) throws {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxDocumentBytes {
            throw DocError.failed("File is \(size / 1_048_576) MB; documents over \(maxDocumentBytes / 1_048_576) MB are not read")
        }
    }

    static func extractText(from url: URL, maxChars: Int = 80_000) throws -> String {
        try checkSize(url)
        let ext = url.pathExtension.lowercased()
        let text: String
        switch ext {
        case "pdf":
            text = try extractPDF(url, maxChars: maxChars)
        case "docx":
            text = try extractDOCX(url)
        case "xlsx":
            text = try extractXLSX(url)
        case "pptx":
            text = try extractPPTX(url)
        case "rtf":
            text = try extractRTF(url)
        case "txt", "md", "csv", "tsv", "json", "xml", "html", "htm", "log", "swift", "py", "js", "ts", "css":
            text = try String(contentsOf: url, encoding: .utf8)
        default:
            // Best-effort UTF-8
            if let s = try? String(contentsOf: url, encoding: .utf8), !s.isEmpty {
                text = s
            } else {
                throw DocError.unsupported(ext.isEmpty ? "(no extension)" : ext)
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DocError.empty }
        if trimmed.count > maxChars {
            return String(trimmed.prefix(maxChars)) + "\n\n[truncated at \(maxChars) chars]"
        }
        return trimmed
    }

    /// Create a simple document. Formats: txt, md, csv, html, docx (minimal WordprocessingML).
    static func createDocument(at url: URL, format: String, content: String) throws {
        let fmt = format.lowercased()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        switch fmt {
        case "txt", "md", "csv", "html", "htm":
            try content.write(to: url, atomically: true, encoding: .utf8)
        case "docx":
            try writeMinimalDOCX(content: content, to: url)
        default:
            throw DocError.unsupported(fmt)
        }
    }

    // MARK: PDF

    private static func extractPDF(_ url: URL, maxChars: Int) throws -> String {
        guard let doc = PDFDocument(url: url) else {
            throw DocError.failed("Could not open PDF")
        }
        var parts: [String] = []
        var total = 0
        // Stop once there is more than will be returned, and never walk an enormous page tree.
        for i in 0..<min(doc.pageCount, 2_000) {
            guard let page = doc.page(at: i) else { continue }
            let t = page.string ?? ""
            parts.append(t)
            total += t.count
            if total > maxChars * 2 { break }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: RTF

    private static func extractRTF(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let attr = try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil
        ) {
            return attr.string
        }
        throw DocError.failed("Could not parse RTF")
    }

    // MARK: DOCX (word/document.xml)

    private static func extractDOCX(_ url: URL) throws -> String {
        let xml = try readZipEntry(url: url, path: "word/document.xml")
        // Word writes paragraphs back to back; break lines where they end.
        return stripXMLToText(xml
            .replacingOccurrences(of: "</w:p>", with: "</w:p>\n")
            .replacingOccurrences(of: "<w:br/>", with: "\n")
            .replacingOccurrences(of: "<w:tab/>", with: "\t"))
    }

    private static func writeMinimalDOCX(content: String, to url: URL) throws {
        // Minimal valid OOXML package
        let escaped = xmlEscape(content)
        let paragraphs = escaped
            .components(separatedBy: "\n")
            .map { line in
                if line.isEmpty {
                    return "<w:p/>"
                }
                return "<w:p><w:r><w:t xml:space=\"preserve\">\(line)</w:t></w:r></w:p>"
            }
            .joined()

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            \(paragraphs)
            <w:sectPr/>
          </w:body>
        </w:document>
        """

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """

        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ari-docx-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("word"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("_rels"), withIntermediateDirectories: true)
        try contentTypes.write(to: tmp.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try rels.write(to: tmp.appendingPathComponent("_rels/.rels"), atomically: true, encoding: .utf8)
        try documentXML.write(to: tmp.appendingPathComponent("word/document.xml"), atomically: true, encoding: .utf8)

        try zipDirectory(tmp, to: url)
    }

    // MARK: XLSX (sharedStrings + sheet1)

    private static func extractXLSX(_ url: URL) throws -> String {
        var parts: [String] = []
        if let shared = try? readZipEntry(url: url, path: "xl/sharedStrings.xml") {
            parts.append(stripXMLToText(shared.replacingOccurrences(of: "</si>", with: "</si>\n")))
        }
        // First few sheets
        for i in 1...5 {
            if let sheet = try? readZipEntry(url: url, path: "xl/worksheets/sheet\(i).xml") {
                // One line per row, tab between cells.
                let laidOut = sheet
                    .replacingOccurrences(of: "</c>", with: "</c>\t")
                    .replacingOccurrences(of: "</row>", with: "</row>\n")
                parts.append("--- sheet\(i) ---\n" + stripXMLToText(laidOut))
            }
        }
        let text = parts.joined(separator: "\n\n")
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DocError.failed("No extractable text in XLSX")
        }
        return text
    }

    // MARK: PPTX (slide XML)

    private static func extractPPTX(_ url: URL) throws -> String {
        var slides: [String] = []
        for i in 1...30 {
            guard let xml = try? readZipEntry(url: url, path: "ppt/slides/slide\(i).xml") else { break }
            slides.append("--- slide \(i) ---\n" + stripXMLToText(xml.replacingOccurrences(of: "</a:p>", with: "</a:p>\n")))
        }
        if slides.isEmpty { throw DocError.failed("No slides found in PPTX") }
        return slides.joined(separator: "\n\n")
    }

    // MARK: ZIP helpers (Foundation only)

    private static func readZipEntry(url: URL, path: String) throws -> String {
        // Use NSData reading via temporary unzip with /usr/bin/unzip is sandbox-hostile.
        // Prefer Compression framework isn't ideal for zip. Use Process-free approach:
        // Coordinate-based unzip via FileManager is not built-in for zip.
        // Simple ZIP local-file parser for stored/deflated entries.
        let data = try ZipDataCache.data(for: url)
        guard let entry = ZipReader.data(forPath: path, in: data) else {
            throw DocError.failed("ZIP entry not found: \(path)")
        }
        guard let s = String(data: entry, encoding: .utf8) else {
            throw DocError.failed("ZIP entry not UTF-8: \(path)")
        }
        return s
    }

    private static func zipDirectory(_ dir: URL, to dest: URL) throws {
        // Build a minimal ZIP with store method (no compression) for reliability.
        try ZipWriter.writeDirectory(dir, to: dest)
    }

    private static func stripXMLToText(_ xml: String) -> String {
        // Pull text between tags; collapse whitespace lightly
        var result = ""
        var i = xml.startIndex
        while i < xml.endIndex {
            if xml[i] == "<" {
                if let close = xml[i...].firstIndex(of: ">") {
                    i = xml.index(after: close)
                    continue
                }
                break
            }
            result.append(xml[i])
            i = xml.index(after: i)
        }
        return result
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#10;", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Image tools

enum ImageToolkit {

    enum ImageError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            if case .failed(let s) = self { return s }
            return nil
        }
    }

    static func info(at url: URL) throws -> String {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageError.failed("Could not open image")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let type = CGImageSourceGetType(src) as String? ?? "unknown"
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        return "path: \(url.lastPathComponent)\nformat: \(type)\nsize: \(w)×\(h)\nbytes: \(bytes)"
    }

    /// Decode ANY ImageIO-readable image (PNG, JPEG, HEIC, WebP, TIFF, GIF's
    /// first frame…) and re-encode it as a PNG small enough to hand a vision
    /// model, with its real dimensions reported alongside.
    ///
    /// This is what `view_image` needs: the model cannot look at a .heic, and
    /// a 48-megapixel photo is a waste of context (and of the request), so the
    /// longest edge is capped. Downsampling happens in ImageIO, so the full
    /// bitmap is never materialised.
    /// Pixel budget. A few hundred kilobytes of PNG can declare 30000 x 30000 pixels, and a decode allocates every one of
    /// them; width and height asked for by the model are bounded the same way (a value near Int.max traps outright).
    static let maxSourcePixels = 100_000_000
    static let maxOutputEdge = 8192
    static let maxOutputPixels = 64_000_000

    /// Open an image after checking, from its header, that decoding it is affordable.
    static func openChecked(_ url: URL) throws -> CGImageSource {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 64 * 1024 * 1024 {
            throw ImageError.failed("Image file is too large")
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageError.failed("Could not open image")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard w > 0, h > 0 else { throw ImageError.failed("Image reports no dimensions") }
        guard w <= 65_535, h <= 65_535, w.multipliedReportingOverflow(by: h).partialValue <= maxSourcePixels,
              !w.multipliedReportingOverflow(by: h).overflow else {
            throw ImageError.failed("Image is too large to process (\(w) x \(h) pixels)")
        }
        return src
    }

    static func viewablePNG(at url: URL, maxDimension: Int) throws -> (data: Data, width: Int, height: Int, sourceFormat: String) {
        let src = try openChecked(url)
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let fullWidth = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let fullHeight = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let format = CGImageSourceGetType(src) as String? ?? "unknown"

        let cap = max(64, maxDimension)
        let longestEdge = max(fullWidth, fullHeight)
        let cg: CGImage?
        if longestEdge > cap {
            cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: cap,
                // Honour EXIF orientation: a rotated photo must not reach the
                // model sideways.
                kCGImageSourceCreateThumbnailWithTransform: true
            ] as CFDictionary)
        } else {
            cg = CGImageSourceCreateImageAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailWithTransform: true
            ] as CFDictionary)
        }
        guard let image = cg else {
            throw ImageError.failed("Could not decode image")
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageError.failed("Could not encode PNG")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageError.failed("Could not encode PNG")
        }
        return (
            out as Data,
            fullWidth > 0 ? fullWidth : image.width,
            fullHeight > 0 ? fullHeight : image.height,
            format
        )
    }

    /// Resize keeping aspect if only one dimension set.
    static func resize(at url: URL, width: Int?, height: Int?, output: URL) throws {
        let src = try openChecked(url)
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ImageError.failed("Could not decode image")
        }
        let ow = cg.width
        let oh = cg.height
        // Bounded BEFORE any arithmetic: `width=9223372036854775807` traps in Int(Double(...)), and 100000 x 100000 asks
        // CoreImage for a 40 GB bitmap.
        func bounded(_ v: Int) throws -> Int {
            guard v >= 1, v <= maxOutputEdge else { throw ImageError.failed("Width and height must be between 1 and \(maxOutputEdge)") }
            return v
        }
        let tw: Int
        let th: Int
        if let width, let height {
            tw = try bounded(width); th = try bounded(height)
        } else if let width {
            tw = try bounded(width)
            th = try bounded(max(1, Int((Double(oh) * Double(tw) / Double(max(ow, 1))).rounded())))
        } else if let height {
            th = try bounded(height)
            tw = try bounded(max(1, Int((Double(ow) * Double(th) / Double(max(oh, 1))).rounded())))
        } else {
            throw ImageError.failed("Provide width and/or height")
        }
        guard tw * th <= maxOutputPixels else { throw ImageError.failed("Requested size is too large (\(tw) x \(th))") }

        let ci = CIImage(cgImage: cg)
        let scaleX = CGFloat(tw) / CGFloat(ow)
        let scaleY = CGFloat(th) / CGFloat(oh)
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        try writeCIImage(scaled, to: output, utType: outputUTType(for: output))
    }

    static func convert(at url: URL, output: URL) throws {
        let src = try openChecked(url)
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ImageError.failed("Could not decode image")
        }
        try writeCGImage(cg, to: output, utType: outputUTType(for: output))
    }

    /// brightness/contrast in -1...1 range roughly
    static func adjust(at url: URL, brightness: Double, contrast: Double, output: URL) throws {
        let src = try openChecked(url)
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw ImageError.failed("Could not decode image")
        }
        var image = CIImage(cgImage: cg)
        if let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(Float(brightness), forKey: kCIInputBrightnessKey)
            filter.setValue(Float(1.0 + contrast), forKey: kCIInputContrastKey)
            if let out = filter.outputImage {
                image = out
            }
        }
        try writeCIImage(image, to: output, utType: outputUTType(for: output))
    }

    private static func outputUTType(for url: URL) -> CFString {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return UTType.jpeg.identifier as CFString
        case "png": return UTType.png.identifier as CFString
        case "heic": return UTType.heic.identifier as CFString
        case "gif": return UTType.gif.identifier as CFString
        case "webp": return "public.webp" as CFString
        default: return UTType.png.identifier as CFString
        }
    }

    private static func writeCIImage(_ image: CIImage, to url: URL, utType: CFString) throws {
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(image, from: image.extent) else {
            throw ImageError.failed("Could not render image")
        }
        try writeCGImage(cg, to: url, utType: utType)
    }

    private static func writeCGImage(_ image: CGImage, to url: URL, utType: CFString) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType, 1, nil) else {
            throw ImageError.failed("Could not create image destination")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageError.failed("Could not write image")
        }
    }
}

/// The archive read by the last office-document extraction: a PPTX/XLSX read asks for up to 30 entries and used to
/// re-read the whole file for each. One slot, keyed by path and modification date.
enum ZipDataCache {
    private static let lock = NSLock()
    private static var last: (key: String, data: Data)?

    static func data(for url: URL) throws -> Data {
        try DocumentToolkit.checkSize(url)
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = url.path + "|" + String(mtime)
        lock.lock(); defer { lock.unlock() }
        if let last, last.key == key { return last.data }
        let data = try Data(contentsOf: url)
        last = (key, data)
        return data
    }
}

// MARK: - Minimal ZIP reader/writer (store + deflate inflate via Compression)

import Compression

enum ZipReader {
    static func data(forPath path: String, in zipData: Data) -> Data? {
        // Parse local file headers sequentially
        var offset = 0
        let bytes = [UInt8](zipData)
        while offset + 30 <= bytes.count {
            // local file header signature 0x04034b50
            let sig = u32(bytes, offset)
            if sig != 0x04034b50 {
                // try central directory skip — for simplicity scan next
                offset += 1
                continue
            }
            let method = u16(bytes, offset + 8)
            let compSize = Int(u32(bytes, offset + 18))
            let uncompSize = Int(u32(bytes, offset + 22))
            let nameLen = Int(u16(bytes, offset + 26))
            let extraLen = Int(u16(bytes, offset + 28))
            let nameStart = offset + 30
            let nameEnd = nameStart + nameLen
            guard nameEnd + extraLen + compSize <= bytes.count else { return nil }
            let nameData = Data(bytes[nameStart..<nameEnd])
            let name = String(data: nameData, encoding: .utf8) ?? ""
            let dataStart = nameEnd + extraLen
            let dataEnd = dataStart + compSize
            let payload = Data(bytes[dataStart..<dataEnd])
            if name == path || name.hasSuffix("/" + path) {
                if method == 0 {
                    return payload
                } else if method == 8 {
                    return inflate(payload, expectedSize: uncompSize)
                } else {
                    return nil
                }
            }
            offset = dataEnd
        }
        return nil
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize < 50_000_000 else { return nil }
        var dst = Data(count: expectedSize)
        let status = dst.withUnsafeMutableBytes { dstPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return compression_decode_buffer(
                    dstBase, expectedSize,
                    srcBase, data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        // ZIP uses raw deflate; try COMPRESSION_ZLIB first, then raw DEFLATE
        if status > 0 {
            return dst.prefix(status)
        }
        // Raw deflate (no zlib wrapper) — Compression framework uses COMPRESSION_ZLIB which expects zlib header.
        // Many OOXML entries are raw deflate. Use zlib inflate with -MAX_WBITS via a simple approach:
        return inflateRaw(data, expectedSize: expectedSize)
    }

    private static func inflateRaw(_ data: Data, expectedSize: Int) -> Data? {
        // Prepend zlib header for raw deflate streams used in ZIP
        // Actually ZIP method 8 is raw deflate without zlib wrapper.
        // compression_decode_buffer with COMPRESSION_ZLIB expects zlib. Use inflate with windowBits.
        // Fallback: use Process-free inflate via Compression stream API with COMPRESSION_ZLIB and fake header.
        var input = Data([0x78, 0x01]) // zlib header
        input.append(data)
        // Adler32 trailer optional for decode_buffer sometimes
        var dst = Data(count: expectedSize + 64)
        let n = dst.withUnsafeMutableBytes { dstPtr -> Int in
            input.withUnsafeBytes { srcPtr -> Int in
                guard let d = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let s = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, expectedSize + 64, s, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        return dst.prefix(n)
    }
}

enum ZipWriter {
    /// Write directory contents as an uncompressed ZIP (store method).
    static func writeDirectory(_ dir: URL, to dest: URL) throws {
        var entries: [(name: String, data: Data)] = []
        let fm = FileManager.default
        // No .skipsHiddenFiles: OOXML needs _rels/.rels, a dotfile.
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
            throw DocumentToolkit.DocError.failed("Could not enumerate for zip")
        }
        for case let fileURL as URL in enumerator {
            let vals = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard vals.isRegularFile == true else { continue }
            let rel = fileURL.path.replacingOccurrences(of: dir.path + "/", with: "")
            let data = try Data(contentsOf: fileURL)
            entries.append((rel, data))
        }

        var out = Data()
        var central = Data()
        var offsets: [UInt32] = []

        for (name, data) in entries {
            offsets.append(UInt32(out.count))
            let nameData = Data(name.utf8)
            // Local file header
            out.append(contentsOf: u32(0x04034b50))
            out.append(contentsOf: u16(20)) // version needed
            out.append(contentsOf: u16(0))  // flags
            out.append(contentsOf: u16(0))  // store
            out.append(contentsOf: u16(0))  // time
            out.append(contentsOf: u16(0))  // date
            let crc = crc32(data)
            out.append(contentsOf: u32(crc))
            out.append(contentsOf: u32(UInt32(data.count)))
            out.append(contentsOf: u32(UInt32(data.count)))
            out.append(contentsOf: u16(UInt16(nameData.count)))
            out.append(contentsOf: u16(0)) // extra
            out.append(nameData)
            out.append(data)

            // Central directory header
            central.append(contentsOf: u32(0x02014b50))
            central.append(contentsOf: u16(20))
            central.append(contentsOf: u16(20))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u32(crc))
            central.append(contentsOf: u32(UInt32(data.count)))
            central.append(contentsOf: u32(UInt32(data.count)))
            central.append(contentsOf: u16(UInt16(nameData.count)))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u32(0))
            central.append(contentsOf: u32(offsets.last!))
            central.append(nameData)
        }

        let centralOffset = UInt32(out.count)
        out.append(central)
        // End of central directory
        out.append(contentsOf: u32(0x06054b50))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(0))
        out.append(contentsOf: u16(UInt16(entries.count)))
        out.append(contentsOf: u16(UInt16(entries.count)))
        out.append(contentsOf: u32(UInt32(central.count)))
        out.append(contentsOf: u32(centralOffset))
        out.append(contentsOf: u16(0))

        try out.write(to: dest, options: .atomic)
    }

    private static func u16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]
    }
    private static func u32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: Int32(crc & 1) * -1)
                crc = (crc >> 1) ^ (0xedb88320 & mask)
            }
        }
        return ~crc
    }
}

// MARK: - Open with app (macOS)

#if os(macOS)
enum AppLaunchToolkit {
    /// Open a file or URL with the default app, or a specific bundle id / app name.
    static func open(pathOrURL: String, app: String?) throws -> String {
        let url: URL
        if pathOrURL.hasPrefix("http://") || pathOrURL.hasPrefix("https://") {
            guard let u = URL(string: pathOrURL) else {
                throw DocumentToolkit.DocError.failed("Invalid URL")
            }
            url = u
        } else {
            url = URL(fileURLWithPath: pathOrURL)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw DocumentToolkit.DocError.failed("File not found: \(pathOrURL)")
            }
        }

        if let app, !app.isEmpty {
            // Bundle id or app name
            let config = NSWorkspace.OpenConfiguration()
            if app.contains(".") {
                guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else {
                    throw DocumentToolkit.DocError.failed("No app with bundle id \(app)")
                }
                NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                return "Opened \(url.lastPathComponent) with \(app)"
            } else {
                // Try /Applications/Name.app
                let appURL = URL(fileURLWithPath: "/Applications/\(app).app")
                if FileManager.default.fileExists(atPath: appURL.path) {
                    NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                    return "Opened \(url.lastPathComponent) with \(app)"
                }
                // Fallback default
                NSWorkspace.shared.open(url)
                return "Opened \(url.absoluteString) with default app (could not find \(app).app)"
            }
        } else {
            NSWorkspace.shared.open(url)
            return "Opened \(url.absoluteString) with default app"
        }
    }

    static func revealInFinder(path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DocumentToolkit.DocError.failed("File not found")
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return "Revealed in Finder: \(url.path)"
    }
}
#endif
