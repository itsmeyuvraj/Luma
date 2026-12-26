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
                Label("Watch Together", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if party.role != .idle {
                    Button("Leave") {
                        onUserInteraction()
                        party.leaveRoom()
                    }
                    .buttonStyle(IINAActionButtonStyle(prominent: false))
                    .controlSize(.small)
                }
            }

            HairlineDivider()

            if party.role == .idle {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Room name (optional)", text: $roomNameInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    TextField("Passcode (optional, 4 digits)", text: $pinInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    HStack {
                        Button("Start Room") {
                            onUserInteraction()
                            party.hostRoom(roomName: roomNameInput, pin: pinInput)
                        }
                        .buttonStyle(IINAActionButtonStyle(prominent: true))
                        .controlSize(.small)

                        Button("Find Nearby") {
                            onUserInteraction()
                            party.startDiscovery()
                        }
                        .buttonStyle(IINAActionButtonStyle(prominent: false))
                        .controlSize(.small)
                    }

                    if !party.statusMessage.isEmpty {
                        Text(party.statusMessage)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(party.statusMessage.localizedCaseInsensitiveContains("looking") ? .white.opacity(0.65) : Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !party.discoveredRooms.isEmpty {
                    HairlineDivider()
                    Text("Nearby Rooms")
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
                            .buttonStyle(IINAActionButtonStyle(prominent: true))
                            .controlSize(.mini)
                        }
                    }
                }
            } else {
                Text(party.statusMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.green)

                if let pin = party.activePIN, party.role == .hosting {
                    Text("Passcode: \(pin)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }

                if party.connectedPeers.isEmpty {
                    Text("Waiting for friends to join…")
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
                            Text(String(format: "Sync %.0f ms", peer.rttMs))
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
        .background {
            ZStack {
                VisualEffectBlur(material: .popover, blendingMode: .withinWindow)
                Color(white: 0.10).opacity(0.45)
            }
        }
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
