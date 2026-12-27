import Foundation

extension TorrentLibraryTests {
    @MainActor static func testBridgeActionInputs() {
        var state = GUIState()
        func integer(_ value: Int64) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        @discardableResult
        func request(_ action: GUIAction, _ expected: Set<UInt16>) -> [UInt16: Data] {
            _ = guiReduce(state: &state, action: action)
            let tag = guiActionTag(action)
            let fields = guiBridgeEncodeRequestFields(actionTag: tag, state: state)
            let ids = Set(fields.map(\.fieldId))
            precondition(ids == expected && ids.count == fields.count,
                         "Unexpected fields for action \(tag), got \(ids.sorted())")
            return Dictionary(uniqueKeysWithValues: fields.map { ($0.fieldId, $0.payload) })
        }

        // Recreate a large previous batch, a closed magnet sheet and an
        // incoming tracker report. None belongs to a later selection change.
        let batch = (1...10_000).map(String.init).joined(separator: ",")
        let sent = request(.libraryCommand(ids: batch, operation: "pause", value: ""), [63, 64, 65])
        precondition(sent[63] == Data(batch.utf8))
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40) +
            "&dn=" + String(repeating: "y", count: 16_384)
        state.addMagnetLink = magnet
        state.addFilePriorities = String(repeating: "0", count: 100_000)
        state.importSources = String(repeating: "x", count: 40_000)
        state.scheduleRules = "[{}]"
        let report = String(repeating: "x", count: 32_768)
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 88,
            valueType: guiBridgeValueTypeString, payload: Data(report.utf8)))
        precondition(state.trackerExchangeReport == report)
        let selected = request(.selectTorrent(torrentId: 41), [2, 6])
        precondition(selected[2] == integer(41) && selected[6] == integer(0))
        // Request header plus two fixed-width fields, including TLV headers.
        let bytes = selected.values.reduce(8) { $0 + 8 + $1.count }
        precondition(bytes == 40)
        precondition(request(.setDetailTab(tab: 1), [2, 6])[6] == integer(1))
        let file = request(.setFilePriority(index: 3, priority: "high"), [2, 6, 28, 37])
        precondition(file[2] == integer(41) && file[37] == integer(3) && file[28] == Data("high".utf8))
        request(.setAllFilePriorities(priority: "normal"), [2, 6, 28])
        request(.downloadOnlyFile(index: 9), [2, 6, 37])
        request(.navigateTransfer(torrentId: 42, tab: 4), [2, 6])
        request(.readPieceLayout, [2, 6])
        request(.changeTorrentLocation(torrentId: 42, path: "/New", moveData: false), [37, 58, 59])
        for action in [GUIAction.pauseTorrent(torrentId: 3), .resumeTorrent(torrentId: 3),
                       .recheckTorrent(torrentId: 3), .openInFinder(torrentId: 3), .copyMagnetLink(torrentId: 3)] {
            precondition(request(action, [37])[37] == integer(3))
        }
        let undo = request(.libraryCommand(ids: "", operation: "undo", value: "16"), [63, 64, 65])
        precondition(undo[63] == Data() && undo[64] == Data("undo".utf8) && undo[65] == Data("16".utf8))
        for action in [GUIAction.poll, .startPoll, .pauseAll, .resumeAll, .checkRouter, .cancelPreview,
                       .appShutdown, .readPreview(request: "sample"), .connectionCommand(request: "sample")] {
            request(action, [])
        }

        // A cancelled Remove has no Nim event of its own. Save must echo
        // its closed state, and must preserve a concurrent visible Add form.
        let dialogs: Set<UInt16> = [8, 11, 35, 36]
        var settings = dialogs.union([49, 53, 70, 71, 84, 85, 106])
        settings.formUnion(12...27)
        settings.formUnion(89...103)
        request(.showRemoveConfirm(torrentId: 9), [37])
        request(.hideRemoveConfirm, [])
        let saved = request(.saveSettings, settings)
        precondition(saved[35] == Data([0]) && saved[71] == Data("[{}]".utf8))
        let options = try! JSONEncoder().encode(SettingsOptions())
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 120,
            valueType: guiBridgeValueTypeString, payload: options))
        precondition(SettingsOptions.decode(state.settingsOptions) == SettingsOptions())
        state.settingsEdits = try! SettingsEdits(automaticQueue: false).encoded()
        request(.poll, [])
        request(.hideSettings, [])
        request(.showSettings, [])
        request(.selectTorrent(torrentId: 42), [2, 6])
        let savedEdits = request(.saveSettings, settings.union([121]))
        precondition(savedEdits[121] == Data(state.settingsEdits.utf8))
        state.settingsEdits = ""
        request(.saveSettings, settings)
        request(.showRemoveConfirm(torrentId: 12), [37])
        request(.pauseTorrent(torrentId: 9), [37])
        let remove = request(.confirmRemove, [36, 37])
        precondition(remove[37] == integer(12) && remove[36] == Data([0]))

        request(.showAddTorrent, [])
        state.addMagnetLink = magnet
        precondition(request(.saveSettings, settings.union([9, 10]))[9] == Data(magnet.utf8))
        request(.previewTorrent, [9, 10])
        let add = dialogs.union([9, 10, 51, 52, 66])
        request(.addTorrentFromMagnet, add)
        request(.torrentFileSelected(path: "/Test.torrent"), [9, 10])
        state.addSeedSource = "/Original"
        state.addFilePriorities = "123"
        state.addPaused = true
        let submitted = request(.addTorrentFromFile, add.union([81]))
        precondition(submitted[9] == Data() && submitted[10] == Data("/Test.torrent".utf8))
        precondition(submitted[81] == Data("/Original".utf8) && submitted[52] == Data([1]) &&
                     submitted[66] == Data("123".utf8))
        request(.libraryCommand(ids: "", operation: "duplicate", value: "{}"), dialogs.union([63, 64, 65]))
        request(.hideAddTorrent, [])
        request(.dropTorrentFile(path: "/Drop.torrent"), dialogs.union([10]))
        request(.dropTorrents(sources: "drops"), dialogs.union([75]))
        request(.importTransfers(sources: "files", folder: "/Import", policy: "{}"), [75, 76, 77])
        let check = request(.validateImports(sources: "next", token: "batch"), [75, 77])
        precondition(check[75] == Data("next".utf8) && check[77] == Data("batch".utf8))
        print("PASS: action-specific bridge inputs, fixed \(bytes)-byte selection after a 10,000-item batch")
    }

    @MainActor static func testSettingsBridge() {
        guard let library = dlopen(CommandLine.arguments[1], RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(library, "swell_test_settings") else {
            preconditionFailure("Missing test settings session")
        }
        let session = unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Int32).self)
        precondition(session(1) == 1)
        defer { precondition(session(0) == 1) }
        let store = GUIStore()
        store.send(.showSettings)
        let old = SettingsDraft(store.state)
        precondition(old.available && old.value.queue && old.value.seeding.protect)
        old.value.queue = false
        store.state.listenPort = "12700"
        store.send(.hideSettings)
        store.send(.showSettings)
        let draft = SettingsDraft(store.state)
        precondition(draft.value.queue && store.state.listenPort != "12700" && !draft.changed(store.state))
        draft.value.queue = false
        draft.selectProfile("custom")
        draft.value.download = "8192"
        draft.value.upload = "384"
        draft.value.seeding.ratio = "1,5"
        draft.value.seeding.copies = 2
        draft.value.checks = 4
        store.state.maxConcurrent = "8"
        draft.save(store)
        precondition(!store.state.showSettings && store.state.settingsEdits.isEmpty, store.state.settingsError)
        store.send(.showSettings)
        let check = SettingsDraft(store.state)
        precondition(check.available && !check.changed(store.state) && store.state.maxConcurrent == "8")
        precondition(check.value.seeding.validated?.seedRatio == 1.5 && check.value.seeding.copies == 2)
        precondition(!check.value.queue && !check.value.indexing && check.value.checks == 4)
        precondition(check.value.profile == "custom" && check.bandwidth.uploadBps == 384 * 1024)
        store.send(.hideSettings)
        print("PASS: real Swift to Nim settings save, cancel, custom limits, seeding goals and reopen")
    }

    @MainActor static func testBridgeDialogInputs() {
        let store = GUIStore()
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
        let magnet = "magnet:?xt=invalid&dn=" + String(repeating: "x", count: 16_384)
        store.send(.showRemoveConfirm(torrentId: 7))
        store.send(.hideRemoveConfirm)
        store.send(.showSettings)
        let draft = SettingsDraft(store.state)
        precondition(draft.available && draft.value.queue == store.state.automaticQueue)
        precondition(!draft.changed(store.state))
        func rejectSettings() {
            // Exercise the real dialog reply without committing settings
            // or starting a network worker in the integration fixture.
            store.state.downloadDir = folder.path
            store.state.listenPort = "invalid"
            store.send(.saveSettings)
            precondition(!store.state.settingsError.isEmpty && store.state.showSettings)
            precondition(!store.state.showRemoveConfirm)
        }
        for useFile in [false, true] {
            store.send(.showAddTorrent)
            if useFile { store.state.addTorrentPath = folder.appendingPathComponent("file.torrent").path }
            else { store.state.addMagnetLink = magnet }
            let path = store.state.addTorrentPath, link = store.state.addMagnetLink
            rejectSettings()
            precondition(store.state.showAddTorrent && store.state.addTorrentPath == path &&
                         store.state.addMagnetLink == link)
            store.send(.hideAddTorrent)
            rejectSettings()
            precondition(!store.state.showAddTorrent && store.state.addTorrentPath.isEmpty &&
                         store.state.addMagnetLink.isEmpty)
        }
        store.send(.hideSettings)
        store.send(.showSettings)
        precondition(store.state.listenPort != "invalid" && store.state.settingsEdits.isEmpty)
        let fresh = SettingsDraft(store.state)
        precondition(fresh.available && !fresh.changed(store.state))
        store.send(.hideSettings)
        print("PASS: dialog replies preserve an active Add draft and clear closed sources")
    }
}
