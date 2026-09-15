//
//  DownloadProgressDelegate.swift
//  Ari
//
//  Byte counting for a URLSession data task.
//
//  It sat at the bottom of ModelManagementView.swift, which is nineteen hundred
//  lines of settings UI, and MediaModelStore needed nothing else from that file.
//  The Photos editing extension downloads the same restoration models on first
//  use as the app does, and could not do it without dragging all of that in.
//  So it lives on its own, which is where a forty-line URLSession delegate
//  belonged anyway.
//

import Foundation

class DownloadProgressDelegate: NSObject, URLSessionDataDelegate {
    var progressHandler: ((Float) -> Void)?
    private var expectedContentLength: Int64 = 0
    private var totalBytesReceived: Int64 = 0
    
    init(progressHandler: @escaping (Float) -> Void) {
        self.progressHandler = progressHandler
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        expectedContentLength = response.expectedContentLength
        totalBytesReceived = 0
        completionHandler(.allow)
    }
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        totalBytesReceived += Int64(data.count)
        if expectedContentLength > 0 {
            let progress = Float(totalBytesReceived) / Float(expectedContentLength)
            DispatchQueue.main.async {
                self.progressHandler?(progress)
            }
        }
    }
}
