import SwiftUI

/// Router replies and incoming-connection evidence can change independently
/// of the two editable switches. Keep them out of the unsaved-changes check.
struct RouterSettingsSnapshot: Equatable {
    let active: Int
    let forwarded, doubleNAT: Bool
    let gateway, status: [String]

    init(_ state: GUIState) {
        active = state.natActiveMappings
        forwarded = state.natPortsForwarded
        doubleNAT = state.natDoubleNat
        gateway = [state.natProtocol, state.natGatewayIp, state.natLocalIp, state.natExternalIp,
                   state.natOuterProtocol, state.natOuterGatewayIp]
        status = [state.natDetail, state.natTcpMapping, state.natUdpMapping, state.natIpv6Firewall,
                  state.natInbound4, state.natInbound6, state.routerCheck, state.routerMappings]
    }
}

struct PortMappingSettings: View {
    let store: GUIStore
    @ObservedObject var draft: SettingsDraft

    // A grouped form can expose only the second Text as the switch's name.
    // Keep the name stable when the mapping status changes the explanation.
    private func preference(_ title: LocalizedStringKey, isOn: Binding<Bool>, hint: String) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(hint).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(hint)
    }

    var body: some View {
        let state = store.state
        let detected = gatewayDetected(state.natProtocol)
        let mapping = state.mappingStatus
        Form {
            Section {
                preference("Accept incoming connections", isOn: store.setting(\.incomingPeersEnabled),
                           hint: "Turning this off closes the TCP listener and declines WebRTC offers. Existing peers stay connected. Incoming uTP requires a confirmed hole punch.")
                preference("Automatic port mapping", isOn: store.setting(\.portMappingEnabled),
                           hint: state.mappingPreferenceHint)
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
                    Button("Check Router") { store.send(.checkRouter) }
                        .disabled(state.routerCheck == "Checking…")
                        .help("Check router services and list IPv4 UPnP mappings without opening ports.")
                        .fixedSize()
                }
                if mapping != .complete || !state.natDetail.isEmpty {
                    Text(state.mappingNotice).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if !state.routerCheck.isEmpty {
                    Text(state.routerCheck).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if detected {
                    detail("IPv4 TCP", state.natTcpMapping)
                    detail("IPv4 UDP", state.natUdpMapping)
                }
                detail("IPv6 firewall", state.natIpv6Firewall)
            } header: {
                Text("Router grants")
            } footer: {
                if detected && (!state.natTcpMapping.isEmpty || !state.natUdpMapping.isEmpty) {
                    Text("Local port → router port. A grant alone doesn’t confirm incoming traffic.")
                }
            }

            if !state.natInbound4.isEmpty || !state.natInbound6.isEmpty {
                Section {
                    detail("IPv4", state.natInbound4)
                    detail("IPv6", state.natInbound6)
                } header: {
                    Text("Incoming peers")
                } footer: {
                    Text("Confirmed means a public peer connected directly in the last 10 minutes. UDP uses uTP. Hole punches and WebRTC don’t count.")
                }
            }

            if !state.routerCheck.isEmpty && !state.routerMappings.isEmpty {
                RouterMappings(payload: state.routerMappings).equatable()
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
                    if outer {
                        Text("IPv4 forwarding requires a mapping on both routers.")
                    } else if state.natDetail.isEmpty {
                        Text("Couldn’t confirm an upstream gateway.")
                    }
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
                    .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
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
