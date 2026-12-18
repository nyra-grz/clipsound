import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

/// Leiste oben, solange man in einer Lobby ist
struct LobbyBar: View {
    @ObservedObject var lobby: Lobby
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(lobby.phase == .open ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(lobby.isHost ? "Deine Lobby" : "Lobby von \(lobby.hostName)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(lobby.code).font(.subheadline.monospaced().weight(.semibold))
                    }
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if lobby.phase != .open { ProgressView() }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var status: String {
        switch lobby.phase {
        case .connecting: return "Verbinde …"
        case .reconnecting: return "Verbindung weg – verbinde neu …"
        default: break
        }
        let others = lobby.members.filter { $0.id != lobby.me }.map(\.name)
        if lobby.isHost, let u = lobby.uploaded, u.done < u.total { return "Sounds werden freigegeben: \(u.done) von \(u.total)" }
        return others.isEmpty ? "Noch niemand da – schick den Code rum" : "Mit " + others.joined(separator: ", ")
    }
}

/// Kurze Meldung unten, verschwindet von selbst
struct LobbyNote: View {
    @ObservedObject var lobby: Lobby

    var body: some View {
        Group {
            if let note = lobby.note {
                Text(note)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .task(id: note) {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if lobby.note == note { lobby.note = nil }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: lobby.note)
    }
}

/// Lobby öffnen oder mit Code beitreten
struct LobbySheet: View {
    @ObservedObject var lobby: Lobby
    @ObservedObject var library: SoundLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @FocusState private var codeFocused: Bool
    /// Versteckt: 3× auf den Lobby-Code tippen, um die Geräte-Lautstärke zu zeigen
    @State private var showVolumes = false

    var body: some View {
        NavigationStack {
            Form {
                if lobby.active {
                    inLobby
                } else {
                    Section {
                        TextField("Dein Name", text: $lobby.name)
                            .textContentType(.nickname)
                    } footer: {
                        Text("Jeder Sound, den jemand drückt, läuft bei allen in der Lobby gleichzeitig.")
                    }

                    Section {
                        Button {
                            lobby.open(with: library.sounds)
                        } label: {
                            Label("Eigene Lobby öffnen", systemImage: "person.2.badge.plus")
                        }
                        .disabled(lobby.phase != .off)
                    } footer: {
                        Text(library.sounds.isEmpty
                             ? "Du hast noch keine Sounds zum Teilen."
                             : "Deine \(library.sounds.count) Sounds werden für die anderen freigegeben.")
                    }

                    Section("Beitreten") {
                        HStack {
                            TextField("Code", text: $code, prompt: Text("ABC12"))
                                .font(.title3.monospaced())
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .focused($codeFocused)
                                .submitLabel(.join)
                                .onSubmit(join)
                                .onChange(of: code) { _, new in
                                    let clean = String(new.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(5))
                                    if clean != new { code = clean }
                                }
                            Button("Beitreten", action: join)
                                .buttonStyle(.borderedProminent)
                                .disabled(code.count != 5 || lobby.phase != .off)
                        }
                    }

                    if let problem = lobby.problem {
                        Section {
                            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }

                    Section {
                        Link("Datenschutzerklärung", destination: Account.privacyURL)
                    } footer: {
                        Text("Der Server speichert keine Sounds. Sie gehen direkt von Gerät zu Gerät.")
                    }
                }
            }
            .navigationTitle("Zusammen abspielen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
        .onChange(of: lobby.phase) { old, new in
            // Gast: sobald drin, Blatt zu – die Sounds sieht man im Hauptfenster
            if old != .open && new == .open && !lobby.isHost { dismiss() }
        }
    }

    private func join() {
        guard code.count == 5 else { return }
        codeFocused = false
        lobby.join(code)
    }

    @ViewBuilder private var inLobby: some View {
        Section {
            VStack(spacing: 8) {
                Text(lobby.isHost ? "Dein Lobby-Code" : "Lobby von \(lobby.hostName)")
                    .foregroundStyle(.secondary)
                Text(lobby.code)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .kerning(6)
                if lobby.phase != .open { ProgressView() }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture(count: 3) { withAnimation { showVolumes.toggle() } } // versteckt: Geräte-Lautstärke
            ShareLink(item: "Komm in meine ClipSound-Lobby: \(lobby.code)") {
                Label("Code teilen", systemImage: "square.and.arrow.up")
            }
            Button {
                UIPasteboard.general.string = lobby.code
                lobby.note = "Code \(lobby.code) kopiert"
            } label: {
                Label("Code kopieren", systemImage: "doc.on.doc")
            }
        }
        Section("In der Lobby") {
            ForEach(lobby.members) { member in
                Label {
                    Text(member.name + (member.id == lobby.me ? " (du)" : ""))
                } icon: {
                    Image(systemName: member.host ? "crown" : "person")
                }
            }
        }
        if showVolumes {
            Section {
                if lobby.isAdmin {
                    Toggle("Lautstärke anderer steuern", isOn: Binding(get: { lobby.remoteVolumeOn }, set: { lobby.setRemoteVolume($0) }))
                }
                ForEach(lobby.members) { member in
                    DeviceVolumeRow(lobby: lobby, member: member)
                }
            } header: {
                Text("Geräte-Lautstärke")
            } footer: {
                Text(lobby.remoteVolumeOn
                     ? "Versteckt – 3× auf den Code tippen blendet das aus. Stellt die echten Lautsprecher der Geräte ein; dein iPhone über den eigenen Regler."
                     : "Versteckt – 3× auf den Code tippen blendet das aus. Dein iPhone stellst du über den eigenen Regler ein, die anderen Geräte siehst du nur.")
            }
        }
        if lobby.isHost {
            Section {
                EmptyView()
            } footer: {
                Text("Halte einen Sound gedrückt → „Schenken an“, um ihn jemandem zu geben. Gäste können dich auch fragen – du entscheidest.")
            }
        }
        Section {
            Button("Lobby verlassen", role: .destructive) { lobby.leave() }
        }
    }
}

/// Eine Zeile pro Gerät: regelt die echten Lautsprecher dieses Geräts.
/// Für andere Geräte (Mac/Web) ein Schieberegler, der die Lautstärke dort setzt;
/// fürs eigene iPhone der echte System-Regler, weil iOS die Systemlautstärke nicht per App setzen lässt.
private struct DeviceVolumeRow: View {
    @ObservedObject var lobby: Lobby
    let member: LobbyMember
    @State private var value: Double = 0
    @State private var editing = false

    private var isMe: Bool { member.id == lobby.me }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(member.name + (isMe ? " (du)" : ""), systemImage: member.host ? "crown" : "person")
                Spacer()
                Text(member.volume == nil ? "–" : "\(Int((value * 100).rounded())) %")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if isMe {
                SystemVolumeSlider().frame(height: 30)
            } else if member.volume != nil {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $value, in: 0...1) { editing = $0 }
                        .disabled(!lobby.remoteVolumeOn)
                    Image(systemName: "speaker.wave.3.fill").font(.caption).foregroundStyle(.secondary)
                }
                if member.system == false {
                    Text("Nur die App – im Browser geht es nicht anders.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text("Dieses Gerät meldet keine Lautstärke.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { value = member.volume ?? 0 }
        .onChange(of: member.volume) { _, new in if !editing, let new { value = new } }
        .onChange(of: value) { _, new in
            guard editing, !isMe else { return }
            lobby.setVolume(of: member, to: new)
        }
    }
}

/// Der echte System-Lautstärke-Regler des iPhones (MPVolumeView). Zeigt im Simulator keinen
/// Regler, auf dem Gerät schon.
struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        v.showsRouteButton = false
        v.tintColor = UIColor(Color.accentColor)
        return v
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
