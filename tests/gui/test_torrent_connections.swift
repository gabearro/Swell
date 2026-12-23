import Foundation

extension TorrentLibraryTests {
    static func testConnectionSettings() {
        let response: [String: Any] = [
            "bindInterface": "test0", "bindAddress": "192.0.2.1",
            "bindings": [["interface": "test0", "address": "192.0.2.1"],
                         ["interface": "test0", "address": "192.0.2.1"]],
            "proxyKind": 2, "proxyHost": "localhost", "proxyPort": 1080,
            "proxyUsername": "test", "hasPassword": true,
            "blocklistPath": "/fixture/list", "locationsPath": "/fixture/locations",
            "persistPeers": true, "dhtReadOnly": true, "uploadPolicy": 2,
            "diskCacheMiB": 32, "diskPendingMiB": 96, "verifyWorkers": 2, "writeWorkers": 1,
            "ranges": 6,
            "disk": ["cacheLimit": 33554432, "cacheBytes": 64, "cacheEntries": 1,
                     "pendingLimit": 100663296, "pendingBytes": 16384, "pendingWaiters": 1, "pendingWaits": 2,
                     "cacheHits": 3, "cacheMisses": 2, "cacheEvictions": 1,
                     "verifyLimit": 2, "writeLimit": 1, "scanLimit": 1,
                     "verifying": 1, "writing": 0, "scanning": 0, "verificationWaits": 2, "writeWaits": 0],
            "dht": ["nodes4": 12, "nodes6": 7, "pending": 2, "storedItems": 1, "storedSwarms": 4,
                    "bootstrapAttempts": 2, "bootstrapFailures": 1, "ready": true,
                    "readOnly": true, "lastResponse": 123.5] as [String: Any]
        ]
        guard let report = ConnectionReport.decode(response) else { fatalError("Missing connection profile") }
        precondition(report.dht?.nodes6 == 7 && report.disk?.verifyLimit == 2 && report.ranges == 6)
        precondition(report.disk?.pendingBytes == 16384 && report.disk?.pendingWaiters == 1)
        var draft = ConnectionDraft(report)
        precondition(report.choices(including: draft.binding).count == 3)
        let unchanged = draft.payload(report, password: "")!
        precondition(unchanged["proxyPassword"] == nil && unchanged["hasPassword"] == nil)
        for key in ["proxyKind", "proxyPort", "uploadPolicy", "diskCacheMiB", "diskPendingMiB", "verifyWorkers", "writeWorkers"] {
            precondition(unchanged[key] as? Int == response[key] as? Int)
        }
        precondition(unchanged["dhtReadOnly"] as? Bool == true && unchanged["persistPeers"] as? Bool == true)
        precondition(unchanged["bindAddress"] as? String == "192.0.2.1")
        precondition(unchanged["blocklistPath"] as? String == "/fixture/list")

        for key in ["proxyHost", "proxyPort", "proxyKind", "proxyUsername", "hasPassword"] {
            var changed = response
            switch key {
            case "proxyKind": changed[key] = 1
            case "proxyPort": changed[key] = 1081
            case "hasPassword": changed[key] = false
            default: changed[key] = "changed"
            }
            precondition(draft.payload(ConnectionReport.decode(changed)!, password: "") == nil)
        }
        draft.proxy.port = "65536"
        precondition(draft.payload(report, password: "example") == nil)
        draft.proxy.port = "1081"
        precondition(draft.payload(report, password: " example ")?["proxyPassword"] as? String == " example ")
        draft.proxy.kind = 0
        let direct = draft.payload(report, password: "example")!
        precondition(direct["proxyPassword"] == nil && direct["proxyUsername"] == nil && direct["proxyHost"] == nil)

        var offline = response
        offline["bindings"] = []
        offline["disk"] = nil
        offline["dht"] = nil
        offline["error"] = "Interface unavailable"
        let stale = ConnectionReport.decode(offline)!
        precondition(stale.choices(including: draft.binding).contains(draft.binding))
        precondition(draft.payload(stale, password: "") == nil)
        draft.binding = .automatic
        for invalid in ["", "-1", "513", "1.5"] {
            draft.cacheMiB = invalid
            precondition(draft.payload(stale, password: "") == nil)
        }
        for size in [0, 512] {
            draft.cacheMiB = String(size)
            precondition(draft.payload(stale, password: "")?["diskCacheMiB"] as? Int == size)
        }
        for invalid in ["", "-1", "0", "1025", "1.5"] {
            draft.pendingMiB = invalid
            precondition(draft.payload(stale, password: "") == nil)
        }
        for size in [1, 64, 1024] {
            draft.pendingMiB = String(size)
            precondition(draft.payload(stale, password: "")?["diskPendingMiB"] as? Int == size)
        }
        offline["proxyKind"] = nil
        precondition(ConnectionReport.decode(offline) == nil)
    }
}
