import Foundation

@main struct ServiceChecks {
    static func main() throws {
        let directory = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS")
        func write(_ name: String, _ value: Any) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent(name))
        }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
        func reset() throws {
            for name in ["asserted.json", "notified.json", "notification-fails"] {
                if exists(name) { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            }
        }
        let service = StoreService()
        func request(required: Bool = false, verified: Bool = false) throws -> [String:Any] {
            let done = DispatchSemaphore(value: 0)
            var response = Data()
            let input: [String:Any] = ["op":"auto_assert", "id":"fixture", "site":"example.com", "verified":verified,
                "verification_required":required,"allowed":["fixture-id"],"client_data_hash":"fixture-hash"]
            service.request(try JSONSerialization.data(withJSONObject: input)) { response = $0; done.signal() }
            precondition(done.wait(timeout: .now()+15) == .success)
            return try JSONSerialization.jsonObject(with: response) as! [String:Any]
        }
        try write("policy.json", ["ok":true,"result":["auto_approve":false]])
        try write("permission.json", ["authorized":true])
        let response1 = try request()
        precondition(response1["error"] as? String == "interaction_required")
        precondition(!exists("asserted.json"))
        try write("policy.json", ["ok":true,"result":["auto_approve":true]])
        let response2 = try request(required:true)
        precondition(response2["error"] as? String == "interaction_required")
        precondition(!exists("asserted.json"))
        try write("permission.json", ["authorized":false])
        let response3 = try request()
        precondition(response3["error"] as? String == "interaction_required")
        precondition(!exists("asserted.json"))
        try write("permission.json", ["authorized":true])
        let response4 = try request(verified:true)
        precondition(response4["ok"] as? Bool == true)
        let assertion = try JSONSerialization.jsonObject(with: Data(contentsOf:directory.appendingPathComponent("asserted.json"))) as! [String:Any]
        precondition(assertion["op"] as? String == "assert" && assertion["verified"] as? Bool == false)
        let notice = try JSONSerialization.jsonObject(with: Data(contentsOf:directory.appendingPathComponent("notified.json"))) as! [String:String]
        precondition(notice == ["site":"example.com","username":"alice"])
        try reset()
        try Data().write(to:directory.appendingPathComponent("notification-fails"))
        let response5 = try request()
        precondition(response5["ok"] as? Bool == false)
        precondition(exists("asserted.json") && !exists("notified.json"))
        print("Automatic approval pipeline: opt-in, required verification, permission denial, truthful UV, notification, and delivery failure passed")
    }
}
