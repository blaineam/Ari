import Foundation
@testable import Ari

/// Round 20: queue files and approval requests are signed by their sender. Tests that stand in for a legitimate peer sign what they write, AFTER their
/// last edit to it (the signature covers the fields the executor acts on); tests of forged or tampered files leave it unsigned or edit it afterwards.
extension RemoteApprovalRequest {
    mutating func signForTest() {
        signature = DeviceSigning.sign(requestPayload, purpose: .approvalRequest, as: executorDeviceID)
        if let response { responseSignature = DeviceSigning.sign(responsePayload(response), purpose: .approvalResponse, as: sourceDeviceID) }
    }
}

extension QueuedPrompt {
    /// A prompt as its sender would have queued it (signed as `sourceDeviceID`; a nil source stays unsigned).
    var signedAsSender: QueuedPrompt { var p = self; _ = p.sign(); return p }
}
