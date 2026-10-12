//
//  WorkspaceBinaryDetectionTests.swift
//  AriTests
//
//  readFile / readRawFile sniff the first 4 KB to refuse binaries. The sniff
//  used to count every byte above 0x7E as "binary", which made a Japanese,
//  Chinese or Korean source file unreadable to the agent.
//

import XCTest
@testable import Ari

final class WorkspaceBinaryDetectionTests: XCTestCase {
    private var dir: URL!
    private var workspace: WorkspaceManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinSniff-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        workspace = WorkspaceManager(url: dir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func write(_ name: String, _ data: Data) throws {
        try data.write(to: dir.appendingPathComponent(name))
    }

    func testCJKAndEmojiTextIsNotMistakenForBinary() throws {
        let text = String(repeating: "こんにちは世界。日本語のテキスト 🙂\n", count: 300)
        try write("ja.txt", Data(text.utf8))
        XCTAssertEqual(try workspace.readRawFile(relativePath: "ja.txt"), text)
        XCTAssertTrue(try workspace.readFile(relativePath: "ja.txt").hasPrefix("1\tこんにちは世界。"))
    }

    func testMultiByteCharacterSplitAtTheSampleBoundaryIsStillText() throws {
        // 4094 ASCII bytes then a 3-byte character straddling the 4096 cut.
        let text = String(repeating: "a", count: 4094) + "世界世界"
        try write("edge.txt", Data(text.utf8))
        XCTAssertEqual(try workspace.readRawFile(relativePath: "edge.txt"), text)
    }

    func testControlByteHeavyAndInvalidUTF8FilesAreBinary() throws {
        try write("nul.dat", Data(repeating: 0, count: 600) + Data("tail".utf8))
        try write("noise.dat", Data((0..<1000).map { UInt8(truncatingIfNeeded: 0x80 + $0 % 100) }))
        for name in ["nul.dat", "noise.dat"] {
            XCTAssertThrowsError(try workspace.readRawFile(relativePath: name), name) { error in
                guard case .binaryFile = error as? WorkspaceError else { return XCTFail("\(name): \(error)") }
            }
            XCTAssertThrowsError(try workspace.readFile(relativePath: name), name)
        }
    }

    func testFewStrayControlBytesStayText() throws {
        var data = Data(String(repeating: "plain line\n", count: 100).utf8)
        data.append(contentsOf: [0x01, 0x02, 0x1B])
        try write("ansi.log", data)
        XCTAssertNoThrow(try workspace.readRawFile(relativePath: "ansi.log"))
    }

    func testEmptyFileReadsAsEmptyAndKnownBinaryExtensionIsRefused() throws {
        try write("empty.txt", Data())
        XCTAssertEqual(try workspace.readRawFile(relativePath: "empty.txt"), "")
        try write("pic.png", Data("not really".utf8))
        XCTAssertThrowsError(try workspace.readFile(relativePath: "pic.png"))
        XCTAssertThrowsError(try workspace.readRawFile(relativePath: "missing.txt")) { error in
            guard case .fileNotFound = error as? WorkspaceError else { return XCTFail("\(error)") }
        }
    }
}
