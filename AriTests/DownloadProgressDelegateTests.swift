//
//  DownloadProgressDelegateTests.swift
//  AriTests
//
//  The byte counter behind every model download progress bar: it reports a
//  fraction of the announced length, restarts on a new response, and stays
//  silent when the server does not announce a length at all.
//

import XCTest
@testable import Ari

final class DownloadProgressDelegateTests: XCTestCase {

    private let session = URLSession(configuration: .ephemeral)
    private var task: URLSessionDataTask { session.dataTask(with: URL(string: "https://example.invalid/model.bin")!) }

    private func response(length: Int) -> URLResponse {
        URLResponse(url: URL(string: "https://example.invalid/model.bin")!,
                    mimeType: nil, expectedContentLength: length, textEncodingName: nil)
    }

    func testProgressIsTheFractionOfTheAnnouncedLength() {
        let reported = expectation(description: "progress reported twice")
        reported.expectedFulfillmentCount = 2
        var values: [Float] = []
        let delegate = DownloadProgressDelegate { values.append($0); reported.fulfill() }
        let task = self.task

        var disposition: URLSession.ResponseDisposition?
        delegate.urlSession(session, dataTask: task, didReceive: response(length: 100)) { disposition = $0 }
        XCTAssertEqual(disposition, .allow)

        delegate.urlSession(session, dataTask: task, didReceive: Data(count: 25))
        delegate.urlSession(session, dataTask: task, didReceive: Data(count: 50))
        wait(for: [reported], timeout: 5)
        XCTAssertEqual(values, [0.25, 0.75])
    }

    func testUnknownLengthNeverReports() {
        let silent = expectation(description: "nothing reported")
        silent.isInverted = true
        let delegate = DownloadProgressDelegate { _ in silent.fulfill() }
        let task = self.task
        delegate.urlSession(session, dataTask: task, didReceive: response(length: -1)) { _ in }
        delegate.urlSession(session, dataTask: task, didReceive: Data(count: 1024))
        wait(for: [silent], timeout: 0.3)
    }

    func testANewResponseRestartsTheCount() {
        let reported = expectation(description: "progress reported")
        reported.expectedFulfillmentCount = 2
        var values: [Float] = []
        let delegate = DownloadProgressDelegate { values.append($0); reported.fulfill() }
        let task = self.task
        delegate.urlSession(session, dataTask: task, didReceive: response(length: 10)) { _ in }
        delegate.urlSession(session, dataTask: task, didReceive: Data(count: 10))
        // A resumed or redirected transfer announces itself again.
        delegate.urlSession(session, dataTask: task, didReceive: response(length: 20)) { _ in }
        delegate.urlSession(session, dataTask: task, didReceive: Data(count: 5))
        wait(for: [reported], timeout: 5)
        XCTAssertEqual(values, [1.0, 0.25])
    }
}
