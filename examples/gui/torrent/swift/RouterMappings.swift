import SwiftUI

struct PortMappingSettings: View {
    @ObservedObject var store: GUIStore

    var body: some View {
        let state = store.state
        let detected = gatewayDetected(state.natProtocol)
        let mapping = state.mappingStatus
        Form {
            Section {
                Toggle(isOn: $store.state.incomingPeersEnabled) {
                    Text("Accept incoming connections")
                    Text("Turning this off closes the IPv4 and IPv6 TCP listener and declines incoming WebRTC offers. Existing peers stay connected. New incoming uTP connections require a confirmed hole punch.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $store.state.portMappingEnabled) {
                    Text("Automatic port mapping")
                    Text(state.mappingPreferenceHint).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)

            Section {
                HStack(spacing: 12) {
                    Label {
                        Text(state.mappingLabel).fontWeight(.medium)
                    } icon: {
                        Image(systemName: mapping.symbol).foregroundStyle(statusColor(mapping))
                    }
                    Spacer()
                    if detected {
                        Text("\(state.natActiveMappings) active").foregroundStyle(.secondary)
                            .accessibilityLabel("\(state.natActiveMappings) active port mappings")
                    }
                }
                Text(state.mappingNotice).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if detected {
                    detail("TCP", state.natTcpMapping)
                    detail("UDP", state.natUdpMapping)
                }
            } header: {
                Text("Current status")
            } footer: {
                if detected && (!state.natTcpMapping.isEmpty || !state.natUdpMapping.isEmpty) {
                    Text(state.natActiveMappings > 0
                         ? "Local port → router port. Incoming connections haven’t been tested."
                         : "Local port → router port.")
                }
            }

            Section {
                HStack(spacing: 16) {
                    Text("This read-only check lists IPv4 UPnP mappings. IPv6 connections depend on your router and Mac firewall settings.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Check Router") { store.send(.checkRouter) }
                        .disabled(state.routerCheck == "Checking…")
                        .fixedSize()
                }
                if !state.routerCheck.isEmpty {
                    Text(state.routerCheck).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Router check")
            }
            if !state.routerCheck.isEmpty && !state.routerMappings.isEmpty {
                RouterMappings(payload: state.routerMappings)
            }
            if detected || ((mapping == .discovering || mapping == .unavailable) && !state.natGatewayIp.isEmpty) {
                Section("Gateway") {
                    if detected { detail("Protocol", state.natProtocol) }
                    detail("Router address", state.natGatewayIp)
                    detail("Local IP", state.natLocalIp)
                    if detected { detail("External IP", state.natExternalIp) }
                }
            }
            if detected && state.natDoubleNat {
                let outer = gatewayDetected(state.natOuterProtocol)
                Section {
                    if outer { detail("Protocol", state.natOuterProtocol) }
                    detail("Router address", state.natOuterGatewayIp)
                    Text(outer ? "Incoming connections may require mappings on both routers."
                         : "Couldn’t detect a compatible outer router. Check port forwarding on both routers.")
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("Outer router")
                }
            }
            if !detected {
                Section("Port forwarding") {
                    Text("Port forwarding can let IPv4 peers reach this Mac through a router. IPv6 peers may connect directly if your router and Mac firewalls allow it.")
                    Text("Automatic port mapping tries PCP, NAT-PMP, then UPnP IGD. You can also forward the listen port manually on your router.")
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func statusColor(_ status: PortMappingStatus) -> Color {
        switch status {
        case .disabled: .secondary
        case .closing, .discovering, .pending: .accentColor
        case .cleanupWarning, .unavailable, .partial: .orange
        case .inactive: .red
        case .complete: .green
        }
    }

    @ViewBuilder private func detail(_ name: String, _ value: String) -> some View {
        if !value.isEmpty {
            LabeledContent(name) {
                Text(verbatim: value).monospacedDigit().textSelection(.enabled)
            }
        }
    }
}

/// A snapshot from the last explicit check, independent of automatic mapping.
struct RouterMappings: View, Equatable {
    let payload: String

    private struct Snapshot: Decodable {
        let local, notice: String
        let entries: [Entry]
    }

    private struct Entry: Decodable {
        let client, description, remote, `protocol`: String
        let externalPort, internalPort, leaseSeconds: Int
        let enabled: Bool

        var lease: String {
            switch leaseSeconds {
            case ..<0: return "Lease unknown"
            case 0: return "Permanent"
            default: return "Lease " + Duration.seconds(leaseSeconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            }
        }
    }

    private func row(_ item: Entry, local: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.protocol).fontWeight(.medium)
                Text("\(String(item.externalPort)) → \(item.client):\(String(item.internalPort))")
                    .monospacedDigit()
                Spacer(minLength: 0)
                if item.client == local { Text("This Mac").fontWeight(.medium) }
                if !item.enabled { Text("Disabled").foregroundStyle(.secondary) }
            }
            if !item.description.isEmpty { Text(verbatim: item.description) }
            Text(item.remote.isEmpty ? item.lease : "\(item.lease) · From \(item.remote)")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(payload.utf8)) {
            Section {
                if !snapshot.entries.isEmpty {
                    ForEach(snapshot.entries.indices, id: \.self) { i in
                        row(snapshot.entries[i], local: snapshot.local)
                    }
                } else if snapshot.notice.isEmpty {
                    Text("The router reported no UPnP port mappings.")
                }
                if !snapshot.notice.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(snapshot.entries.isEmpty ? "UPnP mapping list unavailable" : "Partial UPnP mapping list",
                              systemImage: "exclamationmark.triangle")
                        Text(verbatim: snapshot.notice).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("UPnP port mappings (\(snapshot.entries.count))")
            } footer: {
                Text("External port → local address and port. The list may omit manual rules and other protocols. Check again to refresh.")
            }
            .textSelection(.enabled)
        } else {
            Text("Couldn’t read the router’s mapping list.")
        }
    }
}
