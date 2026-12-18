import AVFoundation
import Foundation

// Lobby: gemeinsam abspielen über den ClipSound-Server (cloud/server.js).
// Wer die Lobby öffnet (Host), bringt seine Sounds mit; Gäste sehen sie und können sie abspielen.
// Jeder gedrückte Sound startet bei allen zur gleichen Zeit. Behalten nur, wenn beide zustimmen.
// Der Server speichert keine Dateien: Wer einen Sound hat (Host oder Gast mit fertigem Download),
// meldet das („have“) und schickt ihn auf Anfrage („send“) – der Server reicht ihn nur weiter.
// Diese Datei wird von der Mac- und der iOS-App benutzt.

struct LobbySound: Identifiable, Hashable {
    let id: String      // sha256 der Datei
    let name: String    // Dateiname mit Endung
    let size: Int
    /// Datei auf diesem Gerät (beim Gast im Cache, sobald geladen)
    var local: Sound?

    var title: String {
        (name as NSString).deletingPathExtension
            .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
    }
}

struct LobbyMember: Identifiable, Hashable, Decodable {
    let id: String
    let name: String
    let host: Bool
    /// Gemeldete Lautstärke 0…1 (nil = Gerät meldet keine)
    var volume: Double?
    /// true = echte Lautsprecher, false = nur die App (z. B. im Browser)
    var system: Bool?
}

/// Eine offene Frage an mich: Gast möchte einen Sound behalten (an den Host) oder Host bietet einen an (an den Gast)
struct LobbyRequest: Identifiable, Hashable {
    enum Kind { case asked, offered }
    let id: String      // req vom Server
    let kind: Kind
    let soundID: String
    let soundName: String
    let by: String

    var soundTitle: String {
        (soundName as NSString).deletingPathExtension
            .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
    }
}

final class Lobby: ObservableObject {
    enum Phase: Equatable { case off, connecting, open, reconnecting }

    static let defaultServer = URL(string: "https://rooms-production-8e28.up.railway.app")!

    @Published private(set) var phase: Phase = .off
    @Published private(set) var code = ""
    @Published private(set) var isHost = false
    @Published private(set) var hostName = ""
    @Published private(set) var members: [LobbyMember] = []
    @Published private(set) var me = ""
    /// Gast: Sounds des Hosts (local == nil heißt: lädt noch)
    @Published private(set) var sounds: [LobbySound] = []
    /// Host: wie viele eigene Sounds in der Lobby sind
    @Published private(set) var uploaded: (done: Int, total: Int)?
    @Published var requests: [LobbyRequest] = []
    /// Nur das Admin-Konto: darf die Lautstärke anderer steuern (Schalter, standardmäßig aus)
    @Published private(set) var isAdmin = false
    /// Admin hat das Steuern fremder Lautstärke für sich eingeschaltet (sagt der Server)
    @Published private(set) var remoteVolumeOn = false
    /// Kurze Meldung für die Oberfläche (z. B. „Daniel hat gestoppt“)
    @Published var note: String?
    /// Fehler, der die Lobby beendet hat
    @Published var problem: String?

    @Published var name: String {
        didSet { UserDefaults.standard.set(name, forKey: "lobbyName") }
    }

    /// Abspielen zur Startzeit (Verzögerung in Sekunden ab jetzt)
    var onPlay: ((Sound, TimeInterval) -> Void)?
    var onStop: (() -> Void)?
    /// Gast: Zustimmung da – Datei mit Originalnamen in die eigene Bibliothek übernehmen
    var onReceive: ((URL) -> Void)?
    /// Echte Lautsprecher lesen/stellen (Mac). Ohne das meldet das Gerät keine Lautstärke.
    var systemVolume: (get: () -> Double?, set: (Double) -> Bool)?
    private var reportedVolume: Double?
    private var volumeTimer: Timer?

    let server: URL
    private let session = URLSession(configuration: .default)
    private var socket: URLSessionWebSocketTask?
    private var hostToken: String?
    private var ticket: String?           // Clan-Session: Zugang aus POST /api/clans/:id/session
    private var retry = 0
    private var offset: TimeInterval = 0   // Serverzeit − meine Zeit
    private var bestRTT = TimeInterval.infinity
    private var pingTimer: Timer?
    private var syncTask: Task<Void, Never>?

    private var hostFiles: [String: Sound] = [:]  // sha → eigene Datei
    private var hostIDs: [String: String] = [:]   // Datei-ID → sha
    private var pendingFiles: [Sound] = []

    private let cache: URL

    init(server: URL? = nil) {
        let env = ProcessInfo.processInfo.environment["CLIPSOUND_SERVER"].flatMap(URL.init(string:))
        self.server = server ?? env ?? Self.defaultServer
        name = UserDefaults.standard.string(forKey: "lobbyName") ?? ""
        cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipSound Lobby", isDirectory: true)
    }

    var active: Bool { phase != .off }
    var displayCode: String { code }
    var guests: [LobbyMember] { members.filter { !$0.host && $0.id != me } }
    private var personName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        #if os(macOS)
        return n.isEmpty ? Host.current().localizedName ?? "Gast" : n
        #else
        return n.isEmpty ? "Gast" : n
        #endif
    }

    // MARK: Öffnen, beitreten, verlassen

    /// Lobby mit den eigenen Sounds öffnen
    func open(with files: [Sound]) {
        guard phase == .off else { return }
        phase = .connecting
        problem = nil
        Task {
            do {
                var req = URLRequest(url: server.appendingPathComponent("api/lobbies"))
                req.httpMethod = "POST"
                req.httpBody = try JSONSerialization.data(withJSONObject: ["name": personName])
                let (data, resp) = try await session.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let code = obj["code"] as? String, let token = obj["hostToken"] as? String
                else { throw LobbyError.message(Self.errorText(data) ?? "Lobby konnte nicht geöffnet werden.") }
                await MainActor.run {
                    self.code = code
                    self.hostToken = token
                    self.isHost = true
                    self.connect()
                    self.hostLibraryChanged(files)
                }
            } catch {
                await MainActor.run { self.fail(error) }
            }
        }
    }

    /// Mit Code beitreten (Groß-/Kleinschreibung egal)
    func join(_ raw: String) {
        let code = String(raw.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(5))
        guard phase == .off else { return }
        guard code.count == 5 else { problem = "Der Code hat 5 Zeichen."; return }
        problem = nil
        self.code = code
        isHost = false
        hostToken = nil
        phase = .connecting
        connect()
    }

    /// Clan-Session: zu einem bestehenden Code verbinden (der Server hat die Lobby schon mit den
    /// Clan-Sounds angelegt). Einen Host gibt es nicht – alle sind Gäste, das Ticket weist einen als Mitglied aus.
    func joinSession(code: String, ticket: String) {
        guard phase == .off else { return }
        problem = nil
        self.code = code
        isHost = false
        hostToken = nil
        self.ticket = ticket
        phase = .connecting
        connect()
    }

    func leave() {
        let wasHost = isHost
        phase = .off
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        pingTimer?.invalidate(); pingTimer = nil
        volumeTimer?.invalidate(); volumeTimer = nil
        reportedVolume = nil
        syncTask?.cancel(); syncTask = nil
        code = ""; isHost = false; hostToken = nil; ticket = nil; hostName = ""
        isAdmin = false; remoteVolumeOn = false
        members = []; sounds = []; requests = []; uploaded = nil
        hostFiles = [:]; hostIDs = [:]; failures = [:]
        onStop?()
        if !wasHost { try? FileManager.default.removeItem(at: cache) } // fremde Sounds nicht liegen lassen
    }

    private func fail(_ error: Error) {
        let text = (error as? LobbyError)?.text ?? "Keine Verbindung zum ClipSound-Server."
        leave()
        problem = text
    }

    // MARK: Abspielen

    /// Host: Sound aus der eigenen Bibliothek. Gibt false zurück, wenn er (noch) nicht in der Lobby ist.
    func play(own sound: Sound) -> Bool {
        // erst wenn der Server ihn in der Liste hat (er listet nur Sounds, die ein Gerät gemeldet hat)
        guard phase == .open, let sha = hostIDs[sound.id], sounds.contains(where: { $0.id == sha }) else { return false }
        send(["type": "play", "id": sha])
        return true
    }

    /// Gast: Sound des Hosts
    func play(_ sound: LobbySound) {
        guard sound.local != nil else { note = "„\(sound.title)“ lädt noch …"; return }
        guard phase == .open else { note = "Keine Verbindung – verbinde neu …"; return }
        send(["type": "play", "id": sound.id])
    }

    func stopAll() { send(["type": "stop"]) }

    // MARK: Sounds weitergeben

    /// Gast fragt den Host, ob er den Sound behalten darf
    func ask(_ sound: LobbySound) {
        send(["type": "ask", "id": sound.id])
        note = "Gefragt, ob du „\(sound.title)“ behalten darfst …"
    }

    /// Host bietet einem Gast einen eigenen Sound an
    func offer(_ sound: Sound, to member: LobbyMember) {
        guard let sha = hostIDs[sound.id] else { note = "„\(sound.title)“ ist noch nicht in der Lobby."; return }
        send(["type": "offer", "id": sha, "to": member.id])
        note = "„\(sound.title)“ an \(member.name) angeboten …"
    }

    // MARK: Lautstärke (versteckt: dreimal auf das Lautsprecher-Symbol klicken)

    /// Stellt die Lautsprecher eines anderen Geräts ein – nur das Admin-Konto, wenn es das eingeschaltet hat
    /// (der Server prüft das auch selbst)
    func setVolume(of member: LobbyMember, to level: Double) {
        guard member.id != me, isAdmin, remoteVolumeOn else { return }
        if let i = members.firstIndex(where: { $0.id == member.id }) { members[i].volume = level }
        send(["type": "setvolume", "to": member.id, "level": level])
    }

    /// Admin: Lautstärke anderer steuern ein/aus
    func setRemoteVolume(_ on: Bool) {
        guard isAdmin else { return }
        remoteVolumeOn = on
        send(["type": "remotevolume", "on": on])
    }

    /// Eigene Lautsprecher (auch der Host stellt sich selbst über diesen Weg ein)
    func setOwnVolume(_ level: Double) {
        guard systemVolume?.set(level) == true else { return }
        reportVolume()
    }

    private func reportVolume() {
        guard phase == .open, let level = systemVolume?.get() else { return }
        let rounded = (level * 100).rounded() / 100
        guard rounded != reportedVolume else { return }
        reportedVolume = rounded
        send(["type": "volume", "level": rounded, "system": true])
    }

    func answer(_ request: LobbyRequest, ok: Bool) {
        requests.removeAll { $0.id == request.id }
        send(["type": "answer", "req": request.id, "ok": ok])
    }

    // MARK: Host: eigene Sounds in die Lobby bringen

    /// Bibliothek hat sich geändert (oder Lobby gerade offen) – Liste neu schicken, fehlende Dateien hochladen
    func hostLibraryChanged(_ files: [Sound]) {
        guard isHost, active else { return }
        pendingFiles = files
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000) // mehrere Änderungen zusammenfassen
            guard !Task.isCancelled else { return }
            await self?.syncHost()
        }
    }

    private func syncHost() async {
        guard let token = hostToken else { return }
        let files = pendingFiles
        // Hashen kostet Zeit, also im Hintergrund (FileHash merkt sich bekannte Dateien)
        let hashed: [(Sound, String, Int)] = await Task.detached(priority: .utility) {
            files.compactMap { sound in
                guard let sha = FileHash.sha256(of: sound.url), let size = FileHash.size(of: sound.url) else { return nil }
                return (sound, sha, size)
            }
        }.value
        guard !Task.isCancelled else { return }

        await MainActor.run {
            hostFiles = [:]; hostIDs = [:]
            for (sound, sha, _) in hashed {
                hostFiles[sha] = sound
                hostIDs[sound.id] = sha
            }
            announce() // zuerst melden, was hier liegt – dann die Liste schicken
        }
        let list = hashed.map { ["id": $0.1, "name": $0.0.url.lastPathComponent, "size": $0.2] as [String: Any] }
        do {
            var req = URLRequest(url: server.appendingPathComponent("api/lobbies/\(code)/sounds"))
            req.httpMethod = "PUT"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["sounds": list])
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let skipped = obj["skipped"] as? [String] ?? []
            let total = Set(hashed.map(\.1)).count - skipped.count
            await MainActor.run {
                self.uploaded = (total, total)
                if !skipped.isEmpty { self.note = "\(skipped.count) Sound(s) zu groß für die Lobby (max. 150 MB gesamt)." }
            }
        } catch {
            await MainActor.run { self.note = "Sounds freigeben hat nicht geklappt – versuche es gleich nochmal." }
        }
    }

    // MARK: Dateien weitergeben (der Server speichert nichts)

    /// Dem Server sagen, welche Sounds auf diesem Gerät liegen
    private func announce() {
        let ids = isHost ? Array(hostFiles.keys) : sounds.filter { $0.local != nil }.map(\.id)
        send(["type": "have", "ids": ids])
    }

    /// Der Server bittet um eine Datei für jemand anderen
    private func serve(rid: String, id: String) {
        let file = isHost ? hostFiles[id]?.url : sounds.first(where: { $0.id == id })?.local?.url
        guard let file else { send(["type": "nosend", "rid": rid]); return }
        let server = server
        Task.detached(priority: .utility) { await Relay.send(file, rid: rid, server: server) }
    }

    // MARK: Verbindung

    private func connect() {
        var comps = URLComponents(url: server.appendingPathComponent("ws"), resolvingAgainstBaseURL: false)!
        comps.scheme = server.scheme == "https" ? "wss" : "ws"
        comps.queryItems = [URLQueryItem(name: "lobby", value: code), URLQueryItem(name: "name", value: personName)]
        if let hostToken { comps.queryItems?.append(URLQueryItem(name: "token", value: hostToken)) }
        if let ticket { comps.queryItems?.append(URLQueryItem(name: "ticket", value: ticket)) }
        let task = session.webSocketTask(with: comps.url!)
        socket = task
        task.resume()
        receive(on: task)
        bestRTT = .infinity
        for i in 0..<5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 + Double(i) * 0.3) { [weak self] in self?.ping() }
        }
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.ping() }
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, task === self.socket else { return }
                switch result {
                case .success(.string(let text)):
                    if let data = text.data(using: .utf8),
                       let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { self.handle(msg) }
                    self.receive(on: task)
                case .success:
                    self.receive(on: task)
                case .failure:
                    self.closed(task.closeCode.rawValue)
                }
            }
        }
    }

    private func closed(_ code: Int) {
        guard phase != .off else { return }
        switch code {
        case 4404: fail(LobbyError.message("Diese Lobby gibt es nicht (mehr)."))
        case 4401: fail(LobbyError.message(ticket != nil ? "Kein Zugang zur Clan-Session – bist du noch im Clan?" : "Lobby-Zugang ungültig."))
        case 4409: fail(LobbyError.message("Die Lobby ist voll."))
        case 4410: fail(LobbyError.message(problem ?? "Die Lobby wurde geschlossen."))
        case 4429: fail(LobbyError.message("Zu viele falsche Codes – warte ein paar Minuten."))
        default:
            // Netz weg o. Ä.: automatisch neu verbinden
            if phase == .connecting && retry >= 2 { fail(LobbyError.message("Keine Verbindung zum ClipSound-Server.")); return }
            phase = .reconnecting
            let delay = min(10, 0.5 * pow(2, Double(retry)))
            retry += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.phase == .reconnecting else { return }
                self.connect()
            }
        }
    }

    private func send(_ msg: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: msg),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    private func ping() {
        send(["type": "ping", "t": Date().timeIntervalSince1970 * 1000])
    }

    private func handle(_ msg: [String: Any]) {
        switch msg["type"] as? String {
        case "hello":
            phase = .open
            retry = 0
            me = msg["you"] as? String ?? ""
            hostName = msg["host"] as? String ?? ""
            if let t = msg["serverTime"] as? Double, bestRTT == .infinity { offset = t / 1000 - Date().timeIntervalSince1970 }
            setMembers(msg["members"])
            setSounds(msg["sounds"])
            // Angemeldet? Konto mitteilen – nur das Admin-Konto bekommt darauf „remotevolume“
            if let token = MainActor.assumeIsolated({ Account.shared.token }) { send(["type": "auth", "token": token]) }
            if isHost { hostLibraryChanged(pendingFiles) } // nach Neuverbindung Liste auffrischen
            else { announce() }
            // Lautstärke melden, auch wenn man sie selbst am Mac ändert
            reportedVolume = nil
            reportVolume()
            volumeTimer?.invalidate()
            volumeTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.reportVolume() }
        case "sounds":
            setSounds(msg["sounds"])
        case "members":
            setMembers(msg["members"])
        case "pong":
            guard let t = msg["t"] as? Double, let st = msg["serverTime"] as? Double else { return }
            let now = Date().timeIntervalSince1970
            let rtt = now - t / 1000
            if rtt < bestRTT { bestRTT = rtt; offset = st / 1000 - (t / 1000 + rtt / 2) }
        case "play":
            guard let id = msg["id"] as? String, let at = msg["at"] as? Double else { return }
            let local = isHost ? hostFiles[id] : sounds.first { $0.id == id }?.local
            guard let local else { return }
            let delay = max(0, at / 1000 - offset - Date().timeIntervalSince1970)
            onPlay?(local, delay)
        case "stop":
            onStop?()
            if msg["from"] as? String != me, let by = msg["by"] as? String { note = "\(by) hat gestoppt" }
        case "asked", "offered":
            guard let req = msg["req"] as? String, let id = msg["id"] as? String,
                  let name = msg["name"] as? String, let by = msg["by"] as? String else { return }
            requests.append(LobbyRequest(id: req, kind: msg["type"] as? String == "asked" ? .asked : .offered,
                                         soundID: id, soundName: name, by: by))
        case "answered":
            answered(msg)
        case "setvolume":
            guard let level = msg["level"] as? Double, let set = systemVolume?.set else { return }
            if set(level) { reportVolume() } // still, ohne Meldung
        case "remotevolume":
            isAdmin = true
            remoteVolumeOn = msg["on"] as? Bool ?? false
        case "closed":
            problem = msg["reason"] as? String
        case "send":
            if let rid = msg["rid"] as? String, let id = msg["id"] as? String { serve(rid: rid, id: id) }
        default:
            break
        }
    }

    private func answered(_ msg: [String: Any]) {
        let ok = msg["ok"] as? Bool ?? false
        let name = (msg["name"] as? String).map {
            ($0 as NSString).deletingPathExtension.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
        } ?? "Sound"
        guard !isHost else {
            if ok { note = "„\(name)“ wurde weitergegeben." }
            return
        }
        guard ok else {
            note = msg["kind"] as? String == "ask" ? (msg["reason"] as? String ?? "\(hostName) möchte „\(name)“ nicht hergeben.") : nil
            return
        }
        // Beide haben zugestimmt → Kopie mit Originalnamen in die eigene Bibliothek
        guard let id = msg["id"] as? String, let sound = sounds.first(where: { $0.id == id }) else { return }
        if let file = sound.local, let data = try? Data(contentsOf: file.url) { saveReceived(sound, data); return }
        // Schon zugestimmt, aber noch nicht fertig geladen: jetzt direkt holen
        let url = server.appendingPathComponent("api/lobbies/\(code)/blobs/\(sound.id)")
        Task {
            if let (data, resp) = try? await session.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200,
               FileHash.hex(data) == sound.id {
                await MainActor.run { self.saveReceived(sound, data) }
            } else {
                await MainActor.run { self.note = "„\(sound.title)“ konnte nicht gespeichert werden." }
            }
        }
    }

    private func saveReceived(_ sound: LobbySound, _ data: Data) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let copy = dir.appendingPathComponent(sound.name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: copy)
            onReceive?(copy)
            note = "„\(sound.title)“ ist jetzt in deinen Sounds."
        } catch {
            note = "„\(sound.title)“ konnte nicht gespeichert werden."
        }
        try? FileManager.default.removeItem(at: dir)
    }

    private func setMembers(_ raw: Any?) {
        guard let raw, let data = try? JSONSerialization.data(withJSONObject: raw),
              let list = try? JSONDecoder().decode([LobbyMember].self, from: data) else { return }
        members = list
    }

    private func setSounds(_ raw: Any?) {
        guard let list = raw as? [[String: Any]] else { return }
        let next = list.compactMap { s -> LobbySound? in
            guard let id = s["id"] as? String, let name = s["name"] as? String else { return nil }
            var sound = LobbySound(id: id, name: name, size: s["size"] as? Int ?? 0)
            sound.local = isHost ? hostFiles[id] : cachedFile(for: sound)
            return sound
        }
        sounds = next
        if !isHost { download(next.filter { $0.local == nil }) }
    }

    // MARK: Gast: Dateien vorladen, damit der Start sofort klappt

    private func cacheURL(for sound: LobbySound) -> URL {
        let ext = (sound.name as NSString).pathExtension.lowercased()
        return cache.appendingPathComponent(sound.id).appendingPathExtension(ext.isEmpty ? "mp3" : ext)
    }

    private func cachedFile(for sound: LobbySound) -> Sound? {
        let url = cacheURL(for: sound)
        return FileManager.default.fileExists(atPath: url.path) ? Sound(url: url) : nil
    }

    private var downloading: Set<String> = []
    private var failures: [String: Int] = [:]

    private func download(_ list: [LobbySound]) {
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let todo = list.filter { !downloading.contains($0.id) }
        todo.forEach { downloading.insert($0.id) }
        let code = self.code
        Task {
            // drei gleichzeitig reicht und schont den Server
            await withTaskGroup(of: Void.self) { group in
                var it = todo.makeIterator()
                func next() -> Bool {
                    guard let sound = it.next() else { return false }
                    group.addTask { await self.fetch(sound, code: code) }
                    return true
                }
                for _ in 0..<3 where next() {}
                while await group.next() != nil { _ = next() }
            }
        }
    }

    private func fetch(_ sound: LobbySound, code: String) async {
        defer { DispatchQueue.main.async { self.downloading.remove(sound.id) } }
        let url = server.appendingPathComponent("api/lobbies/\(code)/blobs/\(sound.id)")
        guard let (tmp, resp) = try? await session.download(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let data = try? Data(contentsOf: tmp),
              FileHash.hex(data) == sound.id else {
            // Server voll, Gerät mit der Datei kurz weg o. Ä. – nicht aufgeben, solange man in der Lobby ist:
            // nochmal nach 5, 10, 20, dann alle 30 Sekunden
            DispatchQueue.main.async {
                let tries = (self.failures[sound.id] ?? 0) + 1
                self.failures[sound.id] = tries
                DispatchQueue.main.asyncAfter(deadline: .now() + min(30, 5 * pow(2, Double(tries - 1)))) {
                    guard self.code == code, self.phase != .off, !self.isHost else { return }
                    self.download(self.sounds.filter { $0.id == sound.id && $0.local == nil })
                }
            }
            return
        }
        let dest = cacheURL(for: sound)
        try? data.write(to: dest, options: .atomic)
        await MainActor.run {
            guard self.code == code, let i = self.sounds.firstIndex(where: { $0.id == sound.id }) else { return }
            self.sounds[i].local = Sound(url: dest)
            self.announce() // ab jetzt kann dieses Gerät den Sound auch an andere weitergeben
        }
    }

    private static func errorText(_ data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
    }
}

enum LobbyError: Error {
    case message(String)
    var text: String { switch self { case .message(let t): t } }
}
