import Foundation

extension TorrentLibraryTests {
    @MainActor private static func testSettingsPickers() {
        var state = GUIState()
        func payload(_ id: UInt16) -> Data? {
            guiBridgeEncodeRequestFields(actionTag: guiActionTag(.saveSettings), state: state)
                .first { $0.fieldId == id }?.payload
        }

        // The checkmark and description must match what the bridge will use.
        // Rendering a fallback should not edit the draft.
        state.encryptionMode = "legacy"
        state.downloadBandwidthUnit = "KB"
        state.uploadBandwidthUnit = ""
        precondition(state.encryptionChoice == .preferEncrypted)
        precondition(state.encryptionChoice.detail == TorrentPeerEncryption.preferEncrypted.detail)
        precondition(state.downloadUnitChoice == .kib && state.uploadUnitChoice == .kib)
        precondition(state.encryptionMode == "legacy" && state.downloadBandwidthUnit == "KB")
        state.encryptionMode = "REQUIRE_ENCRYPTED"
        precondition(state.encryptionChoice == .requireEncrypted)
        precondition(TorrentPeerEncryption.allCases.map(\.rawValue)
                     == ["prefer_encrypted", "prefer_plaintext", "require_encrypted", "force_rc4"])
        for mode in TorrentPeerEncryption.allCases {
            state.encryptionChoice = mode
            precondition(state.encryptionChoice == mode && payload(27) == Data(mode.rawValue.utf8))
        }
        precondition(TorrentBandwidthUnit.allCases.map(\.rawValue) == ["KiB", "MiB", "GiB"])
        for down in TorrentBandwidthUnit.allCases {
            for up in TorrentBandwidthUnit.allCases {
                state.downloadUnitChoice = down
                state.uploadUnitChoice = up
                precondition(state.downloadUnitChoice == down && payload(16) == Data(down.rawValue.utf8))
                precondition(state.uploadUnitChoice == up && payload(17) == Data(up.rawValue.utf8))
            }
        }
        for (action, percent) in [(GUIAction.setBandwidth50, "50"), (.setBandwidth80, "80"), (.setBandwidth100, "100")] {
            precondition(guiActionOwner(action) == .swift)
            _ = guiReduce(state: &state, action: action)
            precondition(state.bandwidthPercent == percent && payload(18) == Data(percent.utf8))
        }

        // Keeping a dependent choice checked while disabled must not enable
        // the parent or clear the child on Save.
        let dependencies: [(WritableKeyPath<GUIState, Bool>, UInt16, WritableKeyPath<GUIState, Bool>, UInt16)] = [
            (\.utpEnabled, 23, \.holepunchEnabled, 26),
            (\.dhtEnabled, 20, \.dhtScrapeEnabled, 98),
            (\.dhtEnabled, 20, \.dhtItemsEnabled, 99),
            (\.dhtEnabled, 20, \.dhtSampleRepliesEnabled, 100),
            (\.webSeedEnabled, 24, \.httpSeedsEnabled, 94),
            (\.webSeedEnabled, 24, \.urlSeedsEnabled, 95),
            (\.blockRacingEnabled, 102, \.optimisticVerificationEnabled, 101)
        ]
        for (parent, parentID, child, childID) in dependencies {
            state[keyPath: child] = true
            state[keyPath: parent] = false
            precondition(payload(parentID) == Data([0]) && payload(childID) == Data([1]))
            state[keyPath: parent] = true
            precondition(payload(parentID) == Data([1]) && payload(childID) == Data([1]))
            state[keyPath: child] = false
            precondition(payload(childID) == Data([0]))
        }
        // The build capability comes from the bridge and cannot be changed
        // by a settings draft. The user's WebTorrent preference is separate.
        precondition(state.webTorrentEnabled && payload(106) == Data([1]))
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 107, valueType: guiBridgeValueTypeBool,
                                               payload: Data([1])))
        precondition(state.webTorrentAvailable && payload(107) == nil)
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 106, valueType: guiBridgeValueTypeBool,
                                               payload: Data([0])))
        precondition(!state.webTorrentEnabled && state.webTorrentAvailable)
        let switches: [(WritableKeyPath<GUIState, Bool>, UInt16)] = [
            (\.pexEnabled, 21), (\.lsdEnabled, 22), (\.magnetPeersEnabled, 93),
            (\.trackerScrapeEnabled, 25), (\.trackerIpHintsEnabled, 96), (\.trackerUrlDataEnabled, 97),
            (\.superSeedingDefault, 89), (\.shareModeDefault, 90), (\.trackerExchangeDefault, 92),
            (\.portMappingEnabled, 49), (\.pauseAfterDownload, 53), (\.incomingPeersEnabled, 103),
            (\.webTorrentEnabled, 106)
        ]
        for (setting, id) in switches {
            for value in [false, true] {
                state[keyPath: setting] = value
                precondition(payload(id) == Data([value ? 1 : 0]))
            }
        }
        state.shareTargetDefault = "5"
        precondition(payload(91) == Data("5".utf8))
    }

    @MainActor static func testConnectionSettings() {
        testSettingsPickers()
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
                     "cacheTargetBytes": 8388672, "cacheProtectedBytes": 64, "cachePromotions": 1,
                     "pendingLimit": 100663296, "pendingBytes": 16384, "pendingWaiters": 1, "pendingWaits": 2,
                     "cacheHits": 3, "cacheMisses": 2, "cacheEvictions": 1,
                     "verifyLimit": 2, "writeLimit": 1, "scanLimit": 1,
                     "verifying": 1, "writing": 0, "scanning": 0, "verificationWaits": 2, "writeWaits": 0],
            "dht": ["nodes4": 12, "nodes6": 7, "pending": 2, "storedItems": 1, "storedSwarms": 4,
                    "bootstrapAttempts": 2, "bootstrapFailures": 1, "ready": true,
                    "recentContacts": 68, "sampleReplies": 14, "sampleFailures": 2,
                    "readOnly": true, "lastResponse": 123.5] as [String: Any]
        ]
        guard let report = ConnectionReport.decode(response) else { fatalError("Missing connection profile") }
        precondition(report.dht?.nodes6 == 7 && report.disk?.verifyLimit == 2 && report.ranges == 6)
        precondition(report.dht?.recentContacts == 68 && report.dht?.sampleReplies == 14 && report.dht?.sampleFailures == 2)
        precondition(report.disk?.pendingBytes == 16384 && report.disk?.pendingWaiters == 1)
        precondition(report.disk?.cacheTargetBytes == 8388672 && report.disk?.cacheProtectedBytes == 64)
        var oldResponse = response
        var oldDisk = response["disk"] as! [String: Int]
        for key in ["cacheTargetBytes", "cacheProtectedBytes", "cachePromotions"] { oldDisk.removeValue(forKey: key) }
        oldResponse["disk"] = oldDisk
        precondition(ConnectionReport.decode(oldResponse)?.disk?.cacheEntries == 1)
        var draft = ConnectionDraft(report)
        let choices = report.choices(including: draft.binding)
        precondition(choices == [.automatic, .init(interface: "test0", address: ""), report.binding])
        for choice in choices {
            var selection = draft
            selection.binding = choice
            let profile = selection.payload(report, password: "")!
            precondition(profile["bindInterface"] as? String == choice.interface && profile["bindAddress"] as? String == choice.address)
        }
        for index in 0...2 {
            var selection = draft
            selection.proxy.kind = index
            selection.uploadPolicy = 2 - index
            let profile = selection.payload(report, password: "example")!
            precondition(profile["proxyKind"] as? Int == index && profile["uploadPolicy"] as? Int == 2 - index)
        }
        for verifiers in 1...8 {
            var selection = draft
            selection.verifyWorkers = verifiers
            selection.writeWorkers = (verifiers % 4) + 1
            let profile = selection.payload(report, password: "")!
            precondition(profile["verifyWorkers"] as? Int == verifiers && profile["writeWorkers"] as? Int == selection.writeWorkers)
        }
        let unchanged = draft.payload(report, password: "")!
        precondition(unchanged["uploadSlots"] as? Int == 0)
        var slots = ConnectionDraft(report)
        precondition(slots.automaticUploadSlots)
        slots.automaticUploadSlots = false
        precondition(slots.uploadSlots == 4)
        slots.fixedUploadSlots = 12
        slots.automaticUploadSlots = true
        precondition(slots.payload(report, password: "")?["uploadSlots"] as? Int == 0)
        slots.automaticUploadSlots = false
        precondition(slots.payload(report, password: "")?["uploadSlots"] as? Int == 12)
        slots.fixedUploadSlots = 65
        precondition(slots.payload(report, password: "") == nil)

        var fixed = response
        fixed["uploadSlots"] = 7
        fixed["uploadPolicy"] = 1
        fixed["verifyWorkers"] = 8
        fixed["writeWorkers"] = 4
        fixed["proxyHost"] = "changed.invalid"
        fixed["bindAddress"] = ""
        let fixedProfile = ConnectionReport.decode(fixed)!
        var updated = ConnectionDraft()
        updated.refresh(from: nil, to: report, passwordEntered: false)
        updated.pendingMiB = ""
        updated.verifyWorkers = 3
        updated.refresh(from: report, to: fixedProfile, passwordEntered: false)
        precondition(updated.pendingMiB.isEmpty && updated.verifyWorkers == 3)
        precondition(updated.binding == fixedProfile.binding && updated.proxy.host == fixedProfile.proxyHost)
        precondition(updated.uploadPolicy == 1 && updated.writeWorkers == 4 && !updated.automaticUploadSlots)
        updated.automaticUploadSlots = true
        updated.automaticUploadSlots = false
        updated.restoreDiskDefaults()
        let refreshed = updated.payload(fixedProfile, password: "")!
        precondition(refreshed["uploadSlots"] as? Int == 7 && refreshed["uploadPolicy"] as? Int == 1)
        precondition(refreshed["verifyWorkers"] as? Int == 2 && refreshed["writeWorkers"] as? Int == 2)
        precondition(refreshed["diskCacheMiB"] as? Int == 32 && refreshed["diskPendingMiB"] as? Int == 64)
        var withPassword = ConnectionDraft(report)
        withPassword.refresh(from: report, to: fixedProfile, passwordEntered: true)
        precondition(withPassword.payload(fixedProfile, password: "example")?["proxyHost"] as? String == report.proxyHost)
        fixed["uploadSlots"] = 65
        precondition(ConnectionReport.decode(fixed) == nil)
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
