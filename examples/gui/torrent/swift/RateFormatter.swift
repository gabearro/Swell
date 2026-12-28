import Foundation
import SwiftUI

// A full replacement row clears missing counters and destinations. Avoid
// serializing empty groups for every inactive torrent on every refresh.
extension Torrent {
    var timers: TransferTimers {
        get { activeTimers ?? TransferTimers() }
        set { activeTimers = newValue }
    }
    var introductions: PeerIntroductions {
        get { introductionStats ?? PeerIntroductions() }
        set { introductionStats = newValue }
    }
    var webSources: WebSourceCounters {
        get { webSourceStats ?? WebSourceCounters() }
        set { webSourceStats = newValue }
    }
    var completion: TransferDestination {
        get { completionDestination ?? TransferDestination() }
        set { completionDestination = newValue }
    }
}

/// Use the same binary units as the speed limits in Settings.
func formatRate(_ bytesPerSec: Double) -> String {
    guard bytesPerSec.isFinite else { return "—" }
    return bytesPerSec < 1 ? "0 B/s" : formatBytes(bytesPerSec) + "/s"
}

func formatBytes(_ bytes: Double) -> String {
    guard bytes.isFinite else { return "—" }
    if bytes <= 0 {
        return "0 B"
    } else if bytes < 1024 {
        return String(format: "%.0f B", bytes)
    } else if bytes < 1024 * 1024 {
        return String(format: "%.1f KiB", bytes / 1024)
    } else if bytes < 1024 * 1024 * 1024 {
        return String(format: "%.1f MiB", bytes / (1024 * 1024))
    } else if bytes < 1024 * 1024 * 1024 * 1024 {
        return String(format: "%.2f GiB", bytes / (1024 * 1024 * 1024))
    } else {
        return String(format: "%.2f TiB", bytes / (1024 * 1024 * 1024 * 1024))
    }
}

/// Format a progress percentage (0.0 - 1.0) to a string like "73.2%"
func formatPercent(_ progress: Double) -> String {
    guard progress.isFinite else { return "—" }
    if progress >= 1.0 {
        return "100%"
    } else if progress <= 0.0 {
        return "0%"
    } else {
        // Rounding must never indicate completion before every piece verifies.
        return String(format: "%.1f%%", min(99.9, progress * 100))
    }
}

extension PeerInfo {
    // formatPeerAddr brackets IPv6 and canonicalizes IPv4-mapped addresses.
    var usesIPv6: Bool { address.first == "[" }
    var sourceLabel: String {
        guard source == "Incoming" else { return source }
        return usesIPv6 ? "Incoming IPv6" : "Incoming IPv4"
    }

    var holepunched: Bool { source == "Holepunch" && transport != "WebRTC" }
    var isEncrypted: Bool { transport == "WebRTC" || flags.contains("E") }
    var encryptionDescription: String {
        if transport == "WebRTC" {
            return flags.contains("E") ? "Encrypted with DTLS and MSE" : "Encrypted with DTLS"
        }
        return flags.contains("E") ? "Encrypted" : "Unencrypted"
    }

    // A capabilities cell owns the flag description. Speeds have separate
    // accessible cells, so rate ticks need not redraw the icons.
    var accessibilityTitle: String {
        [address, client, transport, sourceLabel].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var accessibilityStatus: String {
        [formatPercent(progress) + " complete", "Download " + formatRate(downloadRate),
         "Upload " + formatRate(uploadRate), accessibilityCapabilities].joined(separator: ", ")
    }

    var accessibilityCapabilities: String {
        var attributes: [String] = []
        if flags.contains("D") { attributes.append("Downloading") }
        if flags.contains("Q") { attributes.append("Waiting for requested blocks") }
        if flags.contains("W") { attributes.append("Unchoked, no outstanding requests") }
        if flags.contains("U") { attributes.append("Uploading") }
        if flags.contains("G") { attributes.append("Upload slot granted, no recent payload") }
        if flags.contains("S") { attributes.append("Seed") }
        if flags.contains("d") { attributes.append("Download choked") }
        if flags.contains("u") { attributes.append("Upload choked") }
        if flags.contains("O") { attributes.append("Upload only") }
        if holepunched { attributes.append("Connected through a hole punch") }
        if flags.contains("H") { attributes.append("Hole punching supported") }
        if flags.contains("T") { attributes.append("uTP supported") }
        if flags.contains("P") { attributes.append("Peer exchange supported") }
        if flags.contains("X") { attributes.append("Tracker exchange advertised") }
        attributes.append(encryptionDescription)
        return attributes.joined(separator: ", ")
    }
}

/// Format an ETA string to a human-readable display.
func formatEta(_ eta: String) -> String {
    if eta.isEmpty { return "∞" }
    return eta
}

func gatewayDetected(_ name: String) -> Bool {
    switch name {
    case "", "Disabled", "Closing...", "Discovering...", "Not available", "No NAT": return false
    default: return true
    }
}

enum PortMappingStatus {
    case disabled, cleanupWarning, closing, discovering, unavailable, pending, inactive, partial, complete

    var label: String {
        switch self {
        case .disabled, .cleanupWarning: return "Mapping off"
        case .closing: return "Removing mappings…"
        case .discovering: return "Finding gateway…"
        case .unavailable: return "Mapping unavailable"
        case .pending: return "Mapping ports…"
        case .inactive: return "No ports mapped"
        case .partial: return "Partly mapped"
        case .complete: return "Ports mapped"
        }
    }

    var symbol: String {
        switch self {
        case .disabled: return "minus"
        case .closing: return "hourglass"
        case .discovering, .pending: return "antenna.radiowaves.left.and.right"
        case .complete: return "checkmark"
        case .cleanupWarning, .unavailable, .inactive, .partial: return "exclamationmark.triangle"
        }
    }

    func color(_ dark: Bool) -> Color {
        switch self {
        case .disabled: return transferSecondaryColor(dark)
        case .closing, .discovering, .pending: return transferLabelColor("downloading", dark)
        case .cleanupWarning, .unavailable, .partial: return transferLabelColor("updating", dark)
        case .inactive: return transferLabelColor("error", dark)
        case .complete: return transferLabelColor("working", dark)
        }
    }
}

extension GUIState {
    var holepunchNotice: String {
        if !utpEnabled { return "Enable uTP in BitTorrent settings to use hole punching." }
        if !pexEnabled && dhtEnabled { return "Ask connected peers to introduce public DHT peers. Enable PEX to prioritize known relays." }
        if !pexEnabled { return "Enable PEX or DHT to request introductions. Peers can still introduce you to others." }
        return "Use relay peers to connect through NAT. Private torrents are excluded."
    }

    // The toggle edits a draft until Save. Cleanup can also be in progress
    // while a saved request to enable mapping again is queued.
    var mappingPreferenceHint: String {
        if !incomingPeersEnabled && portMappingEnabled {
            return utpEnabled
                ? "Only the uTP (UDP) port will be mapped while incoming connections are off."
                : "No ports will be mapped while incoming connections and uTP are off."
        }
        switch mappingStatus {
        case .disabled, .cleanupWarning:
            if portMappingEnabled { return "Save to request mappings for the current listening ports." }
        case .closing:
            break
        default:
            if !portMappingEnabled {
                return "Save to stop renewals and ask the router to remove this app’s mappings."
            }
        }
        return "Request IPv4 mappings and IPv6 firewall pinholes where supported."
    }

    // Only the live gateway snapshot describes this session.
    var mappingStatus: PortMappingStatus {
        if natProtocol == "Disabled" { return natDetail.isEmpty ? .disabled : .cleanupWarning }
        if natProtocol == "Closing..." { return .closing }
        if natProtocol == "Discovering..." { return .discovering }
        guard gatewayDetected(natProtocol) else { return .unavailable }
        if natActiveMappings > 0 {
            return natPortsForwarded ? .complete : .partial
        }
        return natTcpMapping == "Pending" || natUdpMapping == "Pending" ? .pending : .inactive
    }

    var mappingLabel: String {
        let prefix = gatewayDetected(natProtocol) && natDoubleNat ? "2× NAT · " : ""
        return prefix + mappingStatus.label
    }

    var mappingNotice: String {
        if !natDetail.isEmpty { return natDetail }
        switch mappingStatus {
        case .disabled, .cleanupWarning: return "Automatic port mapping is off."
        case .closing: return "Asking the router to remove this app’s previous mappings."
        case .discovering: return "Looking for a compatible router on this network."
        case .unavailable: return "Couldn’t find a compatible router on this network."
        case .pending: return "Waiting for the router to respond."
        case .inactive: return "The router has no active IPv4 mappings for this app."
        case .partial: return "Some requested IPv4 mappings are missing."
        case .complete: return "The router reports all requested IPv4 mappings."
        }
    }

    var mappingHeading: String {
        gatewayDetected(natProtocol) ? mappingLabel + " · " + natProtocol : mappingLabel
    }

    var mappingDetails: String {
        guard gatewayDetected(natProtocol) else { return mappingStatus == .disabled ? "" : mappingNotice }
        var lines = [mappingNotice]
        if !natTcpMapping.isEmpty { lines.append("TCP " + natTcpMapping) }
        if !natUdpMapping.isEmpty { lines.append("UDP " + natUdpMapping) }
        if !natIpv6Firewall.isEmpty { lines.append("IPv6 firewall · " + natIpv6Firewall) }
        return lines.joined(separator: "\n")
    }

    var mappingHelp: String {
        [mappingHeading, mappingDetails].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension Torrent {
    var hasMetadata: Bool { pieceCount > 0 && totalSize > 0 }
    var changingLocation: Bool { state == "moving" }
    var measuringLocation: Bool {
        changingLocation && (locationPhase == "copying" || locationPhase == "checking" ||
                             locationPhase == "comparing")
    }

    var temporaryLimitSummary: String? {
        guard timers.limitUntil > 0 else { return nil }
        func limit(_ rate: Int) -> String { rate == 0 ? "unlimited" : "\(rate.formatted()) KiB/s" }
        return "Until \(SwellProfiles.time(timers.limitUntil)) · Download \(limit(timers.download)) · Upload \(limit(timers.upload))"
    }

    var activityLabel: String {
        if pendingAction == "removing" { return "Removing…" }
        if pendingAction == "pausing" { return "Pausing…" }
        if state == "paused" && timers.pauseUntil > 0 {
            return "Paused until \(SwellProfiles.time(timers.pauseUntil))"
        }
        if state == "queued" { return queueYielded ? "Looking for sources" : "Queued · #\(queuePosition + 1)" }
        if showsMetadataStage { return metadataStage }
        if openingFiles { return "Opening files" }
        if changingLocation {
            switch locationPhase {
            case "queued": return "Waiting to change folder…"
            case "preparing": return "Preparing the new folder…"
            case "copying": return "Copying and comparing files…"
            case "checking": return "Checking the new location…"
            case "saving": return "Saving the new location…"
            case "comparing": return "Comparing files before removing originals…"
            default: break
            }
        }
        return stateLabel(state)
    }

    var overallProgressLabel: String {
        hasMetadata || progress > 0 ? formatPercent(progress) : "—"
    }

    var displayProgress: Double {
        if measuringLocation { return min(1, max(0, locationProgress)) }
        guard state == "checking" else { return progress }
        guard piecesToCheck > 0 else { return 0 }
        return min(1, max(0, Double(checkedPieces) / Double(piecesToCheck)))
    }

    var displayProgressLabel: String {
        if measuringLocation { return formatPercent(displayProgress) }
        guard state == "checking" else { return overallProgressLabel }
        return piecesToCheck > 0 ? formatPercent(displayProgress) : "…"
    }

    var openingFiles: Bool { state == "checking" && piecesToCheck == 0 }

    private var checkNotice: String {
        openingFiles ? "Opening the download folder…" : "Checking the torrent files…"
    }

    var progressDescription: String {
        if changingLocation { return activityLabel }
        if openingFiles { return "Opening files" }
        return state == "checking" ? "Disk check" : "Entire torrent"
    }

    var ringCaption: String {
        if measuringLocation {
            if locationPhase == "comparing" { return "Compare" }
            return locationPhase == "checking" ? "Disk check" : "Copy"
        }
        if state == "checking" { return progressDescription }
        if showsSelectionProgress { return "All files" }
        return state == "downloading" && !showsMetadataStage ? eta : ""
    }

    var selectionETA: String {
        state == "downloading" && !showsMetadataStage && showsSelectionProgress && wantedRemaining > 0
            ? eta : ""
    }

    // The ETA describes the requested bytes. Use that same scope in the
    // sidebar while the Overview continues to show the entire torrent.
    var sidebarShowsSelection: Bool {
        !changingLocation && state != "checking" && hasMetadata && wantedBytes > 0 && wantedBytes < totalSize
    }

    var sidebarProgress: Double {
        if awaitingMetadata { return metadataProgress }
        return sidebarShowsSelection ? wantedProgress : displayProgress
    }

    var sidebarLabel: String {
        if changingLocation { return measuringLocation ? displayProgressLabel : "" }
        if awaitingMetadata {
            return metadataPieces > 0 ? "\(metadataReceived) of \(metadataPieces)" : "—"
        }
        guard sidebarShowsSelection else { return displayProgressLabel }
        return formatPercent(wantedProgress) + (state == "selected" ? "" : " selected")
    }

    var emptyPeerNotice: String {
        if let queueNotice { return queueNotice }
        if changingLocation { return "Changing the download folder…" }
        if openingSource { return "Opening the torrent…" }
        switch state {
        case "paused": return "Resume this transfer to connect to peers."
        case "error": return "Retry this transfer to connect to peers."
        case "checking": return checkNotice
        default:
            if protocolPrivate && hasNoTrackers { return "No trackers are listed. Waiting for incoming peers." }
            return "Waiting for peer connections"
        }
    }

    var hasNoTrackers: Bool {
        hasMetadata && !openingSource && trackerCount == 0 && trackerHosts.isEmpty
    }

    var emptyTrackerNotice: String {
        if changingLocation { return "Changing the download folder…" }
        if openingSource { return "Opening the torrent…" }
        if state == "error" && !errorText.isEmpty { return errorText }
        if hasNoTrackers {
            if protocolPrivate {
                return "DHT, peer exchange and local discovery are disabled for private torrents."
            }
            return "This torrent lists no tracker URLs."
        }
        if let queueNotice { return queueNotice }
        if state == "paused" { return "Resume this transfer to check its trackers." }
        return "Waiting for tracker information…"
    }

    var hasTransferTotals: Bool {
        downloaded > 0 || uploaded > 0 || (hasMetadata && canPause)
    }

    var awaitingMetadata: Bool { state == "downloading" && !hasMetadata }
    var showsMetadataStage: Bool { awaitingMetadata || (openingSource && canPause) }

    var metadataStage: String {
        if openingSource { return "Opening torrent" }
        if metadataPieces > 0 { return "Receiving metadata" }
        return peerCount > 0 ? "Requesting metadata" : "Finding peers"
    }

    var metadataProgress: Double {
        guard metadataPieces > 0 else { return 0 }
        return min(1, max(0, Double(metadataReceived) / Double(metadataPieces)))
    }

    var pieceMapNotice: String {
        if let queueNotice { return queueNotice }
        if !canPause && !openingSource { return "Piece map unavailable" }
        if state == "checking" { return checkNotice }
        return hasMetadata ? "Loading piece map…" : "Waiting for torrent information"
    }

    var pieceMapHint: String {
        if !errorText.isEmpty { return errorText }
        if hasMetadata && state == "paused" {
            return "Resume to check the files and rebuild the piece map."
        }
        return fileListNotice
    }

    var optimisticSummary: String? {
        guard optimisticAccepted > 0 else { return nil }
        // Canceled checks leave the queue without a verification or rejection.
        var counts = ["Optimistic checks this run", "\(optimisticAccepted.formatted()) accepted",
                      "\(optimisticConfirmed.formatted()) verified", "\(optimisticPending.formatted()) pending",
                      "\(optimisticRejected.formatted()) rejected"]
        let recent = recentCheckIndices(recentChecks, pieceCount: pieceCount).count
        if recent > 0 { counts.append("\(recent) recent in amber") }
        return counts.joined(separator: " · ")
    }

    var optimisticHelp: String {
        "Solid amber pieces are pending. Teal pieces passed the full hash check and disk write after peers agreed. An amber outline marks a check started in the last two seconds. Canceled checks don’t count as rejections."
    }

    var metadataNotice: String {
        if let queueNotice { return queueNotice }
        if changingLocation { return "Changing the download folder…" }
        if openingSource { return "Reading the file list from disk…" }
        switch state {
        case "paused": return "Resume this transfer to load the file list."
        case "error": return "Retry this transfer to load the file list."
        case "checking": return checkNotice
        default:
            if metadataPieces > 0 {
                return "Received \(metadataReceived) of \(metadataPieces) metadata blocks"
            }
            return peerCount == 0 ? "Finding peers with the file list…" : "Waiting for peers to send the file list…"
        }
    }

    var fileListNotice: String {
        if let queueNotice { return queueNotice }
        if changingLocation { return "Changing the download folder…" }
        if !errorText.isEmpty { return errorText }
        if openingSource || state == "paused" || state == "error" || awaitingMetadata { return metadataNotice }
        return "Reading file information…"
    }

    // The bridge includes an encryption mode with every live protocol snapshot.
    // The previous snapshot can remain in memory after a transfer stops.
    var hasProtocolDetails: Bool { canPause && queueNotice == nil && !protocolEncryptionMode.isEmpty }

    private var queueNotice: String? {
        switch state {
        case "queued": queueYielded ? "Looking for sources without using a download slot." :
            "Waiting for a transfer slot. Position \(queuePosition + 1) in the queue."
        case "waiting": "Reconnect the download drive or choose another download folder."
        default: nil
        }
    }

    var protocolNotice: String {
        if let queueNotice { return queueNotice }
        switch state {
        case "moving": return "Changing the download folder…"
        case "paused": return "Resume this transfer to see live protocol details."
        case "error": return "Protocol details are unavailable while the transfer is stopped."
        default: return "Waiting for protocol details…"
        }
    }

    var enabledProtocolsLabel: String {
        var names: [String] = []
        if protocolDhtEnabled { names.append("DHT") }
        if protocolPexEnabled { names.append("PEX") }
        if protocolLsdEnabled { names.append("LSD") }
        if protocolUtpEnabled { names.append("uTP") }
        if protocolWebTorrentEnabled { names.append("WebTorrent") }
        if protocolWebSeedEnabled { names.append("Web seeds") }
        if protocolScrapeEnabled { names.append("Scrape") }
        if protocolHolepunchEnabled { names.append("Hole punching") }
        return names.isEmpty ? "None" : names.joined(separator: " · ")
    }

    var transportLabel: String {
        let native = "uTP \(protocolUtpPeers) / TCP \(protocolTcpPeers)"
        guard protocolWebTorrentEnabled || protocolWebTorrentPeers > 0 else { return native }
        return native + " / WebRTC \(protocolWebTorrentPeers)"
    }

    var showsLsdFlag: Bool {
        !protocolPrivate && (protocolLsdEnabled || !protocolLsdRestriction.isEmpty)
    }

    var lsdStatusLabel: String {
        if protocolPrivate { return "Off for private torrents" }
        guard protocolLsdEnabled else {
            return protocolLsdRestriction.isEmpty ? "Off in Settings" : protocolLsdRestriction
        }
        let found = protocolLsdPeers == 1 ? "1 peer found" : "\(protocolLsdPeers) peers found"
        if awaitingMetadata && protocolLsdAnnounces == 0 { return "Waiting for metadata · " + found }
        let sent = protocolLsdAnnounces == 1 ? "1 announcement sent" : "\(protocolLsdAnnounces) announcements sent"
        return sent + " · " + found
    }

    var lsdHelp: String {
        let title = name.isEmpty ? "Local discovery for this torrent" : "Local discovery for “\(name)”"
        return title + "\n" + lsdDetails
    }

    var lsdDetails: String {
        let summary = lsdStatusLabel
        guard protocolLsdEnabled && !protocolPrivate else { return summary }
        if !protocolLsdLastError.isEmpty { return summary + "\n" + protocolLsdLastError }
        if awaitingMetadata {
            return summary + "\nAnnouncements wait until metadata confirms the torrent is public."
        }
        if protocolLsdAnnounces == 0 { return summary + "\nWaiting for the first announcement." }
        if protocolLsdPeers == 0 {
            return summary + "\nNearby devices must announce the same public torrent on the local network."
        }
        return summary + "\nThese peers were discovered during this run. They may no longer be connected."
    }

    var lsdBadge: String {
        if !protocolLsdEnabled { return "LSD off" }
        if !protocolLsdLastError.isEmpty { return "LSD !" }
        return protocolLsdAnnounces == 0 ? "LSD…" : "LSD"
    }

    func lsdBadgeColor(_ dark: Bool) -> Color {
        if !protocolLsdEnabled { return transferSecondaryColor(dark) }
        if !protocolLsdLastError.isEmpty { return transferLabelColor("updating", dark) }
        return protocolLsdAnnounces == 0 ? transferSecondaryColor(dark) : transferLabelColor("working", dark)
    }

    var holepunchActiveLabel: String {
        introductions.active == 1 ? "1 active peer" : "\(introductions.active) active peers"
    }

    var dhtRelayLabel: String {
        let asked = introductions.dhtProbes == 1 ? "1 request" : "\(introductions.dhtProbes) requests"
        return "\(asked) · \(introductions.dhtDeclines) declined · \(introductions.dhtIntroduced) connected"
    }

    var dhtRelayHelp: String {
        let replies = introductions.dhtConnects == 1 ? "1 CONNECT reply" : "\(introductions.dhtConnects) CONNECT replies"
        return "For DHT peers without a PEX hint, the client asks a relay while connecting directly. " +
            "The relay may not know the peer. \(replies) matched a request. " +
            "Connected counts peers that completed the BitTorrent handshake over uTP after an introduction."
    }

    var holepunchStatusLabel: String {
        let attempts = introductions.attempts
        let connected = introductions.successes
        if attempts == 0 && connected == 0 { return "No attempts yet" }
        let count = connected == 1 ? "1 connection" : "\(connected) connections"
        // Older clients counted accepted connections only in the numerator.
        if connected > attempts { return count }
        return count + (attempts == 1 ? " from 1 attempt" : " from \(attempts) attempts")
    }

    var holepunchErrorLabel: String {
        switch introductions.lastError {
        case "NoSuchPeer": return "Unknown peer address"
        case "NotConnected": return "Relay has no connection to the peer"
        case "NoSupport": return "Peer does not support hole punching"
        case "NoSelf": return "Relay rejected a self-connection"
        default: return introductions.lastError
        }
    }

    var encryptionLabel: String {
        switch protocolEncryptionMode {
        case "prefer_plaintext": return "Prefer plaintext"
        case "prefer_encrypted": return "Prefer encrypted"
        case "require_encrypted": return "Require encrypted"
        case "force_rc4": return "Force RC4"
        case "": return "—"
        default: return protocolEncryptionMode
        }
    }

    var showsSelectionProgress: Bool {
        // A newly resumed transfer can have zero wanted bytes until its first update.
        if changingLocation { return false }
        return state == "idle" || state == "selected" || (wantedBytes > 0 && wantedBytes < totalSize)
    }

    var showsProtocolFlags: Bool {
        (state == "downloading" || state == "seeding" || state == "selected") &&
        (protocolDhtEnabled || protocolPexEnabled || showsLsdFlag || protocolUtpEnabled ||
         protocolWebTorrentEnabled || protocolHolepunchEnabled)
    }

    var trackerSeedLabel: String {
        seedCount < 0 ? "—" : String(seedCount)
    }
}

extension TrackerInfo {
    var hasProblem: Bool { status != "disabled" && !errorText.isEmpty }

    var webTorrentHint: String? {
        let prefix = url.prefix(6).lowercased()
        guard prefix.hasPrefix("ws://") || prefix == "wss://" else { return nil }
        if status == "disabled" {
            return "Check Settings → BitTorrent → WebTorrent. Requires a public v1 or hybrid transfer with no proxy, network binding, IP blocklist or forced RC4 encryption."
        }
        return prefix == "wss://" ? "WebTorrent tracker using secure WebSockets." : "WebTorrent tracker using unencrypted WebSockets."
    }

    var announceTiming: String {
        timing("announce", lastAnnounce, nextAnnounce)
    }

    var scrapeTiming: String {
        timing("scrape", lastScrape, nextScrape)
    }

    private func timing(_ name: String, _ previous: String, _ next: String) -> String {
        var parts: [String] = []
        if !previous.isEmpty { parts.append("Last \(name) \(previous)") }
        if status != "disabled" && !next.isEmpty { parts.append("Next \(name) \(next)") }
        return parts.joined(separator: "  ·  ")
    }
}

func stateLabel(_ state: String) -> String {
    switch state {
    // Frequent protocol states are already known. Avoid allocating a
    // capitalized string per row and per comparison in a status sort.
    case "downloading": return "Downloading"
    case "seeding": return "Seeding"
    case "queued": return "Queued"
    case "paused": return "Paused"
    case "checking": return "Checking"
    case "error": return "Error"
    case "waiting": return "Waiting for drive"
    case "moving": return "Changing download folder…"
    case "selected": return "Selection complete"
    case "idle": return "No files selected"
    default: return state.capitalized
    }
}

/// Return an SF Symbol name for a torrent state.
func stateIcon(_ state: String) -> String {
    switch state {
    case "moving": return "folder"
    case "downloading": return "arrow.down.circle.fill"
    case "seeding": return "arrow.up.circle.fill"
    case "selected": return "checkmark.circle.fill"
    case "idle": return "minus.circle"
    case "paused": return "pause.circle.fill"
    case "checking": return "checkmark.circle"
    case "error": return "exclamationmark.triangle.fill"
    case "queued": return "clock.fill"
    case "waiting": return "externaldrive.badge.exclamationmark"
    default: return "circle"
    }
}

/// Text and small graphics have less contrast than a solid fill of the
/// same color. These foregrounds also work on the selected row background.
func transferLabelColor(_ state: String, _ dark: Bool) -> Color {
    switch state {
    case "downloading":
        return dark ? Color(red: 0.68, green: 0.74, blue: 1) : Color(red: 0.23, green: 0.22, blue: 0.65)
    case "seeding", "selected", "working":
        return dark ? Color(red: 0.40, green: 0.90, blue: 0.56) : Color(red: 0.02, green: 0.37, blue: 0.17)
    case "checking", "updating", "moving", "waiting":
        return dark ? Color(red: 1, green: 0.83, blue: 0.28) : Color(red: 0.46, green: 0.29, blue: 0.01)
    case "error":
        return dark ? Color(red: 1, green: 0.63, blue: 0.61) : Color(red: 0.66, green: 0.11, blue: 0.10)
    default:
        return transferSecondaryColor(dark)
    }
}

func transferSecondaryColor(_ dark: Bool) -> Color {
    dark ? Color(red: 0.73, green: 0.74, blue: 0.78) : Color(red: 0.31, green: 0.32, blue: 0.36)
}

/// Return an SF Symbol name for a file based on its extension.
func fileIcon(_ path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    switch ext {
    case "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm":
        return "film"
    case "mp3", "flac", "aac", "ogg", "wav", "m4a":
        return "music.note"
    case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "webp", "svg":
        return "photo"
    case "zip", "rar", "7z", "tar", "gz", "bz2", "xz":
        return "archivebox"
    case "pdf":
        return "doc.richtext"
    case "txt", "md", "log", "nfo":
        return "doc.text"
    case "iso", "img", "dmg":
        return "opticaldisc"
    case "exe", "msi", "app", "deb", "rpm":
        return "app.badge"
    default:
        return "doc"
    }
}

/// Format a ratio value (e.g., 1.234 → "1.23")
func formatRatio(_ ratio: Double) -> String {
    return String(format: "%.2f", ratio)
}
