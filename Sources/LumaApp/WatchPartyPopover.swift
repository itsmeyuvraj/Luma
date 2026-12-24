import LumaCore
import SwiftUI

struct WatchPartyPopover: View {
    @Bindable var session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    let onUserInteraction: () -> Void

    @State private var roomNameInput: String = ""
    @State private var pinInput: String = ""

    var body: some View {
        let party = session.watchParty
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("LAN Watch Together", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if party.role != .idle {
                    Button("Leave") {
                        onUserInteraction()
                        party.leaveRoom()
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.small)
                }
            }

            EtchedMetalDivider()

            if party.role == .idle {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Optional room name", text: $roomNameInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    TextField("Optional 4-digit pairing PIN", text: $pinInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    HStack {
                        Button("Host Room") {
                            onUserInteraction()
                            party.hostRoom(roomName: roomNameInput, pin: pinInput)
                        }
                        .buttonStyle(MetalActionButtonStyle(prominent: true))
                        .controlSize(.small)

                        Button("Scan LAN") {
                            onUserInteraction()
                            party.startDiscovery()
                        }
                        .buttonStyle(MetalActionButtonStyle(prominent: false))
                        .controlSize(.small)
                    }

                    if !party.statusMessage.isEmpty {
                        Text(party.statusMessage)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(party.statusMessage.localizedCaseInsensitiveContains("scanning") ? .white.opacity(0.65) : .orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !party.discoveredRooms.isEmpty {
                    EtchedMetalDivider()
                    Text("Nearby Macs")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    ForEach(party.discoveredRooms) { room in
                        HStack {
                            Image(systemName: "macbook")
                                .foregroundStyle(.white.opacity(0.75))
                            Text(room.roomName)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Spacer()
                            Button("Join") {
                                onUserInteraction()
                                party.joinRoom(room, pin: pinInput.isEmpty ? nil : pinInput)
                            }
                            .buttonStyle(MetalActionButtonStyle(prominent: true))
                            .controlSize(.mini)
                        }
                    }
                }
            } else {
                Text(party.statusMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)

                if let pin = party.activePIN, party.role == .hosting {
                    Text("Room PIN: \(pin)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.orange)
                }

                if party.connectedPeers.isEmpty {
                    Text("Waiting for matching media peers…")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                } else {
                    ForEach(party.connectedPeers) { peer in
                        HStack {
                            Image(systemName: "person.fill.checkmark")
                                .foregroundStyle(.green)
                            Text(peer.name)
                                .font(.system(size: 11.5))
                            Spacer()
                            Text(String(format: "%.0fms • %+.0fms", peer.rttMs, peer.driftMs))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
            }
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(14)
        .frame(width: 310)
        .background(Color(white: 0.11).opacity(0.85))
        .preferredColorScheme(.dark)
        .onAppear {
            hudModel.activePopoverCount += 1
            if party.role == .idle {
                party.startDiscovery()
            }
        }
        .onDisappear {
            hudModel.activePopoverCount = max(0, hudModel.activePopoverCount - 1)
            party.stopDiscoveryIfIdle()
        }
    }
}
