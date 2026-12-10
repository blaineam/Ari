// Round 20 signing harness: the REAL DeviceSigning and QueuedPrompt (compiled together, -DARI_SIGNING_STANDALONE), a queue-file JSON round trip exactly
// as the app writes it (ISO-8601 dates), and every tamper the executor must refuse.
import Foundation

var total = 0, failures = 0
func check(_ n: String, _ ok: Bool) { total += 1; if ok { print("PASS \(n)") } else { failures += 1; print("FAIL \(n)") } }

let store = MemoryMasterKeyStore()
DeviceSigning.store = store

func roundTrip(_ p: QueuedPrompt) -> QueuedPrompt {
    let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    return try! d.decode(QueuedPrompt.self, from: try! e.encode(p))
}
func make(_ text: String = "build the app", source: String = "phone-1") -> QueuedPrompt {
    var p = QueuedPrompt(prompt: text); p.sourceDeviceID = source; p.targetDeviceID = "mac-1"; p.conversationID = UUID()
    p.imageData = [Data([1, 2, 3])]; p.selectedProvider = "OpenAI"; p.selectedModel = "gpt"
    return p
}

var p = make()
check("no key yet: verify is false and nothing is created", !p.hasValidSignature && store.master == nil)
check("sign creates the master and succeeds", p.sign() && store.master != nil && p.signature?.hasPrefix("v1.") == true)
check("valid signature verifies", p.hasValidSignature)
check("verifies after the queue-file JSON round trip (whole-second ISO-8601 dates)", roundTrip(p).hasValidSignature)

var t = p; t.prompt = "rm -rf ~"
check("tampered prompt text fails", !t.hasValidSignature)
t = p; t.sourceDeviceID = "mac-1"
check("source device id swapped to the Mac's own id fails (the id alone proves nothing)", !t.hasValidSignature)
t = p; t.targetDeviceID = "other"
check("retargeted prompt fails", !t.hasValidSignature)
t = p; t.imageData = [Data([9])]
check("swapped image fails", !t.hasValidSignature)
t = p; t.codeSessionControl = .init(action: .addWorkspacePath, boolValue: nil, stringValue: "/")
check("an added code-session control command fails", !t.hasValidSignature)
t = p; t.codeSessionWorkspacePaths = ["/Users"]
check("added workspace paths fail", !t.hasValidSignature)
t = p; t.isPrivateConversation.toggle()
check("flipping the private flag fails", !t.hasValidSignature)
t = p; t.signature = nil
check("a missing signature fails (older app versions are refused, fail closed)", !t.hasValidSignature)
t = p; t.signature = "v1." + String(repeating: "0", count: 64)
check("a made-up signature fails", !t.hasValidSignature)
t = p; t.signature = "garbage"
check("a malformed signature fails", !t.hasValidSignature)

var u = p; u.status = .completed; u.assignedDeviceID = "mac-1"; u.progress = 1; u.result = "ok"; u.startedAt = Date(); u.completedAt = Date(); u.lastActivityAt = Date(); u.cancelRequested = true
check("executor-updated fields do not invalidate the signature", u.hasValidSignature)

var q = p; q.sourceDeviceID = "phone-2"
var q2 = q; q2.signature = DeviceSigning.sign(q.signingPayload, purpose: .queuePrompt, as: "phone-1")   // signed by the wrong device for that source
check("a signature made as another device does not verify as the claimed source", !q2.hasValidSignature)

let otherMaster = Data(repeating: 7, count: 32)
check("a signature made without the account's master fails", !DeviceSigning.verify(DeviceSigning.sign(p.signingPayload, purpose: .queuePrompt, as: "phone-1", master: otherMaster), payload: p.signingPayload, purpose: .queuePrompt, from: "phone-1"))
check("a queue-prompt signature cannot be replayed as an approval request", !DeviceSigning.verify(p.signature, payload: p.signingPayload, purpose: .approvalRequest, from: "phone-1"))
let noKey = MemoryMasterKeyStore(); DeviceSigning.store = noKey
check("a device without the master verifies nothing", !p.hasValidSignature)
var noSign = make(); 
check("a device without the master can still create one (then it is a different account's key)", noSign.sign() && noKey.master != nil && !p.hasValidSignature)
DeviceSigning.store = store
check("canonical fields cannot bleed into each other", DeviceSigning.canonical(["ab", "c"]) != DeviceSigning.canonical(["a", "bc"]))
check("hex round trip", DeviceSigning.unhex(DeviceSigning.hex([0, 255, 16])) == Data([0, 255, 16]) && DeviceSigning.unhex("zz") == nil && DeviceSigning.unhex("abc") == nil)
print("\(total - failures)/\(total) passed"); exit(failures == 0 ? 0 : 1)
