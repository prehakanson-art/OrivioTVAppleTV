import Foundation

// MARK: - Wire models (Android's `com.nuvio.tv.core.party`)

/// What is being watched. Field names are the server's; `key` is how a party
/// decides two devices are on the same title/episode.
struct PartySource: Codable, Equatable {
    var infoHash: String?
    var fileIdx: Int?
    var filename: String?
    var videoSize: Int64?
    var bingeGroup: String?
    var addonId: String?
    var name: String?

    enum CodingKeys: String, CodingKey {
        case infoHash = "info_hash"
        case fileIdx = "file_idx"
        case filename
        case videoSize = "video_size"
        case bingeGroup = "binge_group"
        case addonId = "addon_id"
        case name
    }
}

struct PartyMedia: Codable, Equatable {
    var type: String
    var metaId: String
    var metaType: String
    var videoId: String?
    var season: Int?
    var episode: Int?
    var title: String
    var episodeTitle: String?
    var description: String?
    var poster: String?
    var background: String?
    var logo: String?
    var source: PartySource?

    var key: String {
        [metaType.lowercased(), metaId, season.map(String.init) ?? "", episode.map(String.init) ?? ""]
            .joined(separator: "|")
    }

    enum CodingKeys: String, CodingKey {
        case type
        case metaId = "meta_id"
        case metaType = "meta_type"
        case videoId = "video_id"
        case season
        case episode
        case title
        case episodeTitle = "episode_title"
        case description
        case poster
        case background
        case logo
        case source
    }
}

struct PartyPlayback: Codable, Equatable {
    var seq: Int64
    var memberId: String?
    var paused: Bool
    var positionMs: Int64
    var rate: Float
    /// Server clock, milliseconds. `positionMs` is where the film was at `at`.
    var at: Int64
    var mediaKey: String?
    var waiting: Bool

    init(seq: Int64, memberId: String?, paused: Bool, positionMs: Int64,
         rate: Float, at: Int64, mediaKey: String?, waiting: Bool = false) {
        self.seq = seq
        self.memberId = memberId
        self.paused = paused
        self.positionMs = positionMs
        self.rate = rate
        self.at = at
        self.mediaKey = mediaKey
        self.waiting = waiting
    }

    enum CodingKeys: String, CodingKey {
        case seq
        case memberId = "member_id"
        case paused
        case positionMs = "position_ms"
        case rate
        case at
        case mediaKey = "media_key"
        case waiting
    }
}

struct PartyMember: Codable, Identifiable, Equatable {
    var id: String
    var displayName: String
    var avatarUrl: String?
    var avatarColor: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case avatarUrl = "avatar_url"
        case avatarColor = "avatar_color"
    }

    var initials: String {
        let parts = displayName.split(separator: " ").prefix(2)
        let s = parts.compactMap { $0.first.map(String.init) }.joined()
        return s.isEmpty ? "?" : s.uppercased()
    }
}

struct PartyInfo: Codable, Equatable {
    var id: String
    var code: String
    var hostMemberId: String?
    var hostOnly: Bool
    var media: PartyMedia
    var playback: PartyPlayback?
    var maxMembers: Int

    enum CodingKeys: String, CodingKey {
        case id
        case code
        case hostMemberId = "host_member_id"
        case hostOnly = "host_only"
        case media
        case playback
        case maxMembers = "max_members"
    }
}

struct PartySnapshot: Codable {
    var party: PartyInfo?
    var members: [PartyMember]
    var memberId: String?
    var serverTimeMs: Int64?
    var error: String?
    var ok: Bool?

    init(party: PartyInfo? = nil, members: [PartyMember] = [], memberId: String? = nil,
         serverTimeMs: Int64? = nil, error: String? = nil, ok: Bool? = nil) {
        self.party = party
        self.members = members
        self.memberId = memberId
        self.serverTimeMs = serverTimeMs
        self.error = error
        self.ok = ok
    }

    enum CodingKeys: String, CodingKey {
        case party
        case members
        case memberId = "member_id"
        case serverTimeMs = "server_time_ms"
        case error
        case ok
    }
}

struct PartyPreview: Codable {
    var media: PartyMedia?
    var host: PartyMember?
    var members: Int
    var maxMembers: Int
    var error: String?

    enum CodingKeys: String, CodingKey {
        case media
        case host
        case members
        case maxMembers = "max_members"
        case error
    }
}

/// The party this device is in, flattened from the last snapshot.
struct ActiveParty: Equatable {
    var id: String
    var code: String
    var memberId: String
    var hostMemberId: String?
    var members: [PartyMember]
    var media: PartyMedia
    var maxMembers: Int
    var hostOnly: Bool

    var isHost: Bool { memberId == hostMemberId }
    var hostName: String? {
        guard let hostMemberId else { return nil }
        return members.first { $0.id == hostMemberId }?.displayName
    }
    var canControl: Bool { !hostOnly || isHost }

    func member(_ id: String?) -> PartyMember? {
        guard let id else { return nil }
        return members.first { $0.id == id }
    }
}

// MARK: - Player bridge

/// The little bit of the player the party needs. Kept as a protocol so the
/// service never has to know about the classic player's engine internals.
@MainActor
protocol WatchPartyPlayer: AnyObject {
    var watchPartyPosition: Double { get }
    var watchPartyPaused: Bool { get }
    var watchPartyRate: Float { get }
    var watchPartyMedia: PartyMedia { get }
    /// Apply a state the party coordinator published. `position` is seconds.
    func watchPartyApply(paused: Bool, position: Double, rate: Float)
}

// MARK: - Service

/// Polling watch party. The backend exposes the same RPCs Android's realtime
/// channel persists through (`watch_party_create`, `join`, `preview`,
/// `heartbeat`, `update`, `leave`, `end`, `clock`); polling them is enough for
/// playback sync without a websocket dependency.
///
/// Flow:
/// - host: `create` sends the title and the first playback state, then every
///   local pause/seek/speed change is published (debounced 1.2 s).
/// - guest: `join` gets the party and its latest playback; the poll applies it
///   through `WatchPartyPlayer`. Members who may control also publish.
@MainActor
final class WatchPartyService: ObservableObject {
    static let shared = WatchPartyService()

    private let account = OrivioAccount.shared
    private let stores = AppStores.shared

    @Published private(set) var party: ActiveParty?
    @Published private(set) var busy = false
    @Published private(set) var errorText: String?
    @Published private(set) var notice: String?
    /// False once the server says watch party is switched off.
    @Published private(set) var available = true
    @Published private(set) var connected = false
    /// Set when the host switched to a different title/episode.
    @Published private(set) var pendingMedia: PartyMedia?

    weak var player: (any WatchPartyPlayer)?

    private var pollTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private var clockOffsetMs: Double = 0
    private var lastApplied: PartyPlayback?
    private var localSeq: Int64 = 0
    private var applyingRemote = false
    private var joinedAt = Date.distantPast
    /// The live channel (see `PartyRealtimeChannel`). The RPC poll stays as
    /// the fallback and for membership.
    private var realtime: PartyRealtimeChannel?

    private init() {}

    var isSignedIn: Bool { account.isSignedIn }
    var canControl: Bool { party?.canControl ?? false }

    // MARK: Availability

    func refreshAvailability() async {
        guard account.isSignedIn else {
            available = false
            return
        }
        do {
            let data = try await account.rpc("watch_party_enabled", [:])
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            available = text.lowercased() != "false"
        } catch {
            // A probe failure is not proof the feature is off: leave it on and
            // let create/join surface the real error.
        }
    }

    // MARK: Create / join / leave

    func create(media: PartyMedia, position: Double, paused: Bool, rate: Float) async {
        guard await ready() else { return }
        busy = true
        errorText = nil
        notice = nil
        defer { busy = false }
        let playback = PartyPlayback(seq: 1,
                                     memberId: nil,
                                     paused: paused,
                                     positionMs: Int64(max(0, position) * 1000),
                                     rate: max(0.25, min(rate, 4)),
                                     at: serverNowMs(),
                                     mediaKey: media.key,
                                     waiting: false)
        do {
            var body = identityBody()
            body["p_media"] = try jsonObject(media)
            body["p_playback"] = try jsonObject(playback)
            let data = try await call("watch_party_create", body, withProfile: true)
            let snapshot = try decode(PartySnapshot.self, from: data)
            try adopt(snapshot)
            localSeq = 1
            lastApplied = playback
            startSession()
        } catch {
            errorText = message(for: error)
        }
    }

    func join(code: String) async {
        let normalized = Self.normalize(code)
        guard normalized.count == 6 else {
            errorText = "A party code is six characters."
            return
        }
        guard await ready() else { return }
        busy = true
        errorText = nil
        notice = nil
        defer { busy = false }
        do {
            var body = identityBody()
            body["p_code"] = normalized
            let data = try await call("watch_party_join", body, withProfile: true)
            let snapshot = try decode(PartySnapshot.self, from: data)
            try adopt(snapshot)
            localSeq = snapshot.party?.playback?.seq ?? 0
            lastApplied = snapshot.party?.playback
            startSession()
            // Joined from a different title: nothing can sync until this
            // device plays the party's one, so say so instead of sitting
            // silently out of step.
            if let p = party, let playing = player?.watchPartyMedia.key, playing != p.media.key {
                pendingMedia = p.media
                notice = "The party is watching \(p.media.title)."
            }
            if let pb = snapshot.party?.playback, let p = party,
               pb.memberId != p.memberId, pb.mediaKey == nil || pb.mediaKey == p.media.key {
                follow(pb)
            }
        } catch {
            errorText = message(for: error)
        }
    }

    func preview(code: String) async -> PartyPreview? {
        let normalized = Self.normalize(code)
        guard normalized.count == 6 else { return nil }
        do {
            let data = try await call("watch_party_preview", ["p_code": normalized])
            return try decode(PartyPreview.self, from: data)
        } catch {
            return PartyPreview(media: nil, host: nil, members: 0, maxMembers: 0,
                                error: message(for: error))
        }
    }

    func leave() {
        guard let p = party else { return }
        let device = deviceID
        stopSession()
        party = nil
        pendingMedia = nil
        notice = "You left the party."
        Task { _ = try? await account.rpc("watch_party_leave",
                                          ["p_party_id": p.id, "p_device_id": device]) }
    }

    func end() {
        guard let p = party, p.isHost else { return }
        let device = deviceID
        stopSession()
        party = nil
        pendingMedia = nil
        notice = "The party ended."
        Task { _ = try? await account.rpc("watch_party_end",
                                          ["p_party_id": p.id, "p_device_id": device]) }
    }

    // MARK: Local playback → server

    /// Called by the player on a pause, seek or speed change. Coalesced: a run
    /// of skip presses becomes one update.
    func publishLocal(paused: Bool, position: Double, rate: Float) {
        guard let p = party, p.canControl, !applyingRemote else { return }
        // Do not publish the join itself: the snapshot we just received is the
        // host's state, not a new command from us.
        guard Date().timeIntervalSince(joinedAt) > 0.75 else { return }
        localSeq = max(localSeq + 1, (lastApplied?.seq ?? 0) + 1)
        let pb = PartyPlayback(seq: localSeq,
                               memberId: p.memberId,
                               paused: paused,
                               positionMs: Int64(max(0, position) * 1000),
                               rate: max(0.25, min(rate, 4)),
                               at: serverNowMs(),
                               mediaKey: p.media.key,
                               waiting: false)
        lastApplied = pb
        // Live first — this is what Nuvio devices act on. The RPC below only
        // persists it (late joiners and the heartbeat read that copy).
        if let payload = try? jsonObject(pb) as? [String: Any] {
            realtime?.send("state", payload)
        }
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled, self.party?.id == p.id else { return }
            do {
                let body: [String: Any] = [
                    "p_party_id": p.id,
                    "p_device_id": self.deviceID,
                    "p_playback": try self.jsonObject(pb),
                ]
                let data = try await self.call("watch_party_update", body)
                let snapshot = try self.decode(PartySnapshot.self, from: data)
                self.adoptSnapshot(snapshot, applyPlayback: false)
            } catch {
                self.connected = false
            }
        }
    }

    /// The host moved to a different title/episode. The panel offers the
    /// viewer a way to load it; nothing switches under them silently.
    func acknowledgePendingMedia() {
        pendingMedia = nil
    }

    /// The host changed episode/title inside the player. Push the new media
    /// alongside a fresh playback state so guests know what to load.
    func publishMedia(_ media: PartyMedia, position: Double, paused: Bool, rate: Float) {
        guard let p = party, p.isHost else { return }
        localSeq = max(localSeq + 1, (lastApplied?.seq ?? 0) + 1)
        let pb = PartyPlayback(seq: localSeq,
                               memberId: p.memberId,
                               paused: paused,
                               positionMs: Int64(max(0, position) * 1000),
                               rate: max(0.25, min(rate, 4)),
                               at: serverNowMs(),
                               mediaKey: media.key,
                               waiting: false)
        lastApplied = pb
        party?.media = media
        if let m = try? jsonObject(media), let b = try? jsonObject(pb) {
            realtime?.send("media", ["media": m, "playback": b])
        }
        Task { [weak self] in
            guard let self, self.party?.id == p.id else { return }
            do {
                let body: [String: Any] = [
                    "p_party_id": p.id,
                    "p_device_id": self.deviceID,
                    "p_media": try self.jsonObject(media),
                    "p_playback": try self.jsonObject(pb),
                ]
                let data = try await self.call("watch_party_update", body)
                let snapshot = try self.decode(PartySnapshot.self, from: data)
                self.adoptSnapshot(snapshot, applyPlayback: false)
            } catch {
                self.connected = false
            }
        }
    }

    /// Surface a local validation message in the panel.
    func report(_ text: String) {
        errorText = text
    }

    // MARK: Polling

    private func startSession() {
        joinedAt = Date()
        connected = true
        pendingMedia = nil
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            // The first poll waits a beat so it doesn't race the create/join
            // response that just installed the state.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                // With the live channel up, playback arrives on it and the
                // poll is only membership upkeep (Nuvio's own heartbeat is two
                // minutes). Polling every 3 s regardless risked `rate_limited`.
                let live = self.realtime?.isSubscribed == true
                try? await Task.sleep(nanoseconds: live ? 30_000_000_000 : 3_000_000_000)
            }
        }
        syncClock()
        openRealtime()
    }

    private func openRealtime() {
        realtime?.close()
        realtime = nil
        guard let p = party else { return }
        let channel = PartyRealtimeChannel(partyID: p.id, memberID: p.memberId) { [weak self] in
            await self?.realtimeToken()
        }
        channel?.onConnected = { [weak self] up in self?.realtimeConnected(up) }
        channel?.onBroadcast = { [weak self] event, payload in self?.realtimeMessage(event, payload) }
        realtime = channel
        channel?.open()
    }

    /// The access token for the channel, refreshed first when it is about to
    /// expire (the channel is joined with it and closed when it lapses).
    private func realtimeToken() async -> String? {
        guard let token = account.session?.accessToken else { return nil }
        if Self.jwtExpiresSoon(token) { _ = await account.refresh() }
        return account.session?.accessToken
    }

    private static func jwtExpiresSoon(_ jwt: String) -> Bool {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return false }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return false }
        return exp - Date().timeIntervalSince1970 < 60
    }

    private func presencePayload() -> [String: Any] {
        guard let p = party else { return [:] }
        var payload: [String: Any] = ["member_id": p.memberId]
        if let key = player?.watchPartyMedia.key {
            payload["status"] = key == p.media.key ? "ready" : "browsing"
            payload["media_key"] = key
        } else {
            payload["status"] = "browsing"
        }
        return payload
    }

    /// Joined (or re-joined): announce ourselves, offer our latest state to
    /// anyone who missed it, and ask for theirs — what Nuvio does on connect.
    private func realtimeConnected(_ up: Bool) {
        guard up, let p = party, let channel = realtime else { return }
        connected = true
        let presence = presencePayload()
        channel.track(presence)
        channel.send("status", presence)
        if let current = lastApplied, let payload = try? jsonObject(current) as? [String: Any] {
            channel.send("state", payload)
        }
        channel.send("state_request", ["member_id": p.memberId])
    }

    private func realtimeMessage(_ event: String, _ payload: [String: Any]) {
        guard let p = party else { return }
        switch event {
        case "state":
            if let pb = decodeDict(PartyPlayback.self, payload) { acceptRemote(pb) }
        case "state_request":
            if payload["member_id"] as? String == p.memberId { return }
            realtime?.send("status", presencePayload())
            if let current = lastApplied, let body = try? jsonObject(current) as? [String: Any] {
                realtime?.send("state", body)
            }
        case "control":
            if let hostOnly = payload["host_only"] as? Bool { party?.hostOnly = hostOnly }
        case "member_joined":
            Task { await self.poll() }
        case "member_left":
            let id = payload["member_id"] as? String
            if id == p.memberId {
                if payload["reason"] as? String == "removed" {
                    finish("You are no longer in the party.")
                } else {
                    Task { await self.poll() }
                }
                return
            }
            if let id { party?.members.removeAll { $0.id == id } }
            if let host = payload["host_member_id"] as? String { party?.hostMemberId = host }
        case "ended":
            if payload["reason"] as? String == "disabled" { available = false }
            finish("The party ended.")
        case "media":
            guard let mediaDict = payload["media"] as? [String: Any],
                  let media = decodeDict(PartyMedia.self, mediaDict) else { return }
            let pb = (payload["playback"] as? [String: Any]).flatMap { decodeDict(PartyPlayback.self, $0) }
            if media.key == p.media.key {
                if let pb { acceptRemote(pb) }
                return
            }
            party?.media = media
            if media.key != player?.watchPartyMedia.key {
                pendingMedia = media
                notice = "The host is watching \(media.title)."
            } else {
                pendingMedia = nil
            }
            if let pb, pb.mediaKey == nil || pb.mediaKey == media.key {
                lastApplied = pb
                if pb.memberId != p.memberId, media.key == player?.watchPartyMedia.key { follow(pb) }
            }
        default:
            break
        }
    }

    /// A playback state from the channel: the same acceptance rules as a
    /// polled one (newer only, this title only, the host only when locked).
    private func acceptRemote(_ pb: PartyPlayback) {
        guard let p = party else { return }
        if let key = pb.mediaKey, key != p.media.key { return }
        if p.hostOnly, pb.memberId != p.hostMemberId { return }
        if let current = lastApplied, !Self.isNewer(pb, than: current) { return }
        lastApplied = pb
        if pb.memberId == p.memberId { return }
        follow(pb)
    }

    private func decodeDict<T: Decodable>(_ type: T.Type, _ dict: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func stopSession() {
        realtime?.close()
        realtime = nil
        pollTask?.cancel()
        pollTask = nil
        publishTask?.cancel()
        publishTask = nil
        clockTask?.cancel()
        clockTask = nil
        connected = false
        lastApplied = nil
        localSeq = 0
    }

    private func poll() async {
        guard let p = party else { return }
        do {
            let data = try await account.rpc("watch_party_heartbeat",
                                             ["p_party_id": p.id, "p_device_id": deviceID])
            let snapshot = try decode(PartySnapshot.self, from: data)
            if let error = snapshot.error {
                handlePartyError(error)
                return
            }
            connected = true
            adoptSnapshot(snapshot)
        } catch {
            connected = false
        }
    }

    private func adoptSnapshot(_ snapshot: PartySnapshot, applyPlayback: Bool = true) {
        guard let info = snapshot.party, let memberId = snapshot.memberId else { return }
        let previous = party
        var next = ActiveParty(id: info.id,
                               code: info.code,
                               memberId: memberId,
                               hostMemberId: info.hostMemberId,
                               members: snapshot.members,
                               media: info.media,
                               maxMembers: info.maxMembers,
                               hostOnly: info.hostOnly)
        if next.members.isEmpty { next.members = previous?.members ?? [] }
        if let old = previous, old.media.key != next.media.key {
            // The host switched titles. Tell the panel; do not yank playback.
            if next.media.key != player?.watchPartyMedia.key {
                pendingMedia = next.media
                notice = "The host is watching \(next.media.title)."
            } else {
                pendingMedia = nil
            }
        }
        party = next
        if let server = snapshot.serverTimeMs { sampleClock(server) }
        guard applyPlayback, let pb = info.playback else { return }
        if let current = lastApplied, !Self.isNewer(pb, than: current) { return }
        if pb.memberId == next.memberId { return }
        guard pb.mediaKey == nil || pb.mediaKey == next.media.key else { return }
        lastApplied = pb
        follow(pb)
    }

    private func follow(_ pb: PartyPlayback) {
        guard let player, !applyingRemote else { return }
        let expected = Self.expectedPositionMs(pb, now: serverNowMs())
        let localMs = Int64(player.watchPartyPosition * 1000)
        let drift = abs(localMs - expected)
        let wantPause = pb.paused
        let rateChanged = abs(player.watchPartyRate - pb.rate) > 0.01

        if wantPause {
            if !player.watchPartyPaused || drift > 750 {
                applyingRemote = true
                player.watchPartyApply(paused: true, position: Double(expected) / 1000, rate: pb.rate)
                applyingRemote = false
            }
            return
        }
        if player.watchPartyPaused || drift > 1_500 {
            applyingRemote = true
            player.watchPartyApply(paused: false, position: Double(expected) / 1000, rate: pb.rate)
            applyingRemote = false
        } else if rateChanged {
            applyingRemote = true
            player.watchPartyApply(paused: false, position: player.watchPartyPosition, rate: pb.rate)
            applyingRemote = false
        }
    }

    private func handlePartyError(_ error: String) {
        switch error {
        case "party_ended", "ended":
            finish("The party ended.")
        case "removed", "not_member":
            finish("You are no longer in the party.")
        case "party_not_found":
            finish("That party no longer exists.")
        case "rate_limited":
            errorText = "Too many requests — try again in a moment."
        case "unavailable":
            available = false
            finish("Watch Party is unavailable right now.")
        default:
            break
        }
    }

    private func finish(_ message: String) {
        stopSession()
        party = nil
        pendingMedia = nil
        notice = message
        ToastCenter.shared.show(message, systemImage: "person.2.slash")
    }

    // MARK: Clock

    private func syncClock() {
        clockTask?.cancel()
        clockTask = Task { [weak self] in
            for _ in 0..<3 {
                guard let self, !Task.isCancelled else { return }
                let sent = Date()
                do {
                    let data = try await self.account.rpc("watch_party_clock", [:])
                    let text = String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let server = Double(text) {
                        let rtt = Date().timeIntervalSince(sent) * 1000
                        let offset = server + rtt / 2 - Date().timeIntervalSince1970 * 1000
                        if abs(offset) < 60_000 { self.clockOffsetMs = offset }
                    }
                } catch {
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    private func sampleClock(_ serverMs: Int64) {
        // A heartbeat carries the server's clock too; treat it as a coarse
        // sample only when we have never synced.
        if abs(clockOffsetMs) < 1 {
            clockOffsetMs = Double(serverMs) - Date().timeIntervalSince1970 * 1000
        }
    }

    private func serverNowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000 + clockOffsetMs)
    }

    private static func expectedPositionMs(_ pb: PartyPlayback, now: Int64) -> Int64 {
        guard !pb.paused else { return max(0, pb.positionMs) }
        let elapsed = max(0, now - pb.at)
        return max(0, pb.positionMs + Int64(Double(elapsed) * Double(pb.rate)))
    }

    private static func isNewer(_ candidate: PartyPlayback, than current: PartyPlayback) -> Bool {
        if candidate.seq != current.seq { return candidate.seq > current.seq }
        return (candidate.memberId ?? "") > (current.memberId ?? "")
    }

    // MARK: Identity / RPC helpers

    private var deviceID: String { OrivioSync.shared.clientID }

    private var profile: Profile { stores.profiles.active }

    private func identityBody() -> [String: Any] {
        var body: [String: Any] = [
            "p_device_id": deviceID,
            "p_display_name": profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Orivio" : String(profile.name.prefix(40)),
            "p_avatar_color": profile.avatarColorHex,
        ]
        if let url = profile.avatarURL, url.hasPrefix("https://"), url.count <= 512 {
            body["p_avatar_url"] = url
        }
        return body
    }

    private func ready() async -> Bool {
        guard account.isSignedIn else {
            errorText = "Sign in to Orivio to use Watch Party."
            return false
        }
        if !available { await refreshAvailability() }
        guard available else {
            errorText = "Watch Party is unavailable on this account."
            return false
        }
        return true
    }

    private func call(_ name: String, _ body: [String: Any], withProfile: Bool = false) async throws -> Data {
        guard withProfile else { return try await account.rpc(name, body) }
        var profiled = body
        profiled["p_profile_index"] = profile.id
        do {
            return try await account.rpc(name, profiled)
        } catch let error as OrivioAuthError where error.isMissingRPC {
            // Older deployments don't take the profile index. Retry exactly
            // like Android: the function exists, the extra argument does not.
            return try await account.rpc(name, body)
        }
    }

    private func adopt(_ snapshot: PartySnapshot) throws {
        if let error = snapshot.error { throw PartyServiceError.party(error) }
        guard let info = snapshot.party, let memberId = snapshot.memberId else {
            throw PartyServiceError.party("network")
        }
        party = ActiveParty(id: info.id,
                            code: info.code,
                            memberId: memberId,
                            hostMemberId: info.hostMemberId,
                            members: snapshot.members,
                            media: info.media,
                            maxMembers: info.maxMembers,
                            hostOnly: info.hostOnly)
        if let server = snapshot.serverTimeMs { sampleClock(server) }
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> Any {
        let data = try JSONEncoder().encode(value)
        return try JSONSerialization.jsonObject(with: data)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    private func message(for error: Error) -> String {
        if let e = error as? PartyServiceError { return e.text }
        if let e = error as? OrivioAuthError { return e.errorDescription ?? "Watch Party failed." }
        return error.localizedDescription
    }

    static func normalize(_ code: String) -> String {
        let alphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String(code.uppercased().filter { alphabet.contains($0) }.prefix(6))
    }

    static func format(_ code: String) -> String {
        let n = normalize(code)
        return n.count == 6 ? "\(n.prefix(3)) \(n.suffix(3))" : n
    }
}

private enum PartyServiceError: Error {
    case party(String)

    var text: String {
        guard case .party(let code) = self else { return "Watch Party failed." }
        switch code {
        case "party_not_found": return "That party doesn't exist."
        case "party_full": return "That party is full."
        case "party_ended", "ended": return "That party has ended."
        case "removed", "not_member": return "You are no longer in that party."
        case "rate_limited": return "Too many attempts — try again in a moment."
        case "unavailable": return "Watch Party is unavailable right now."
        case "invalid_code": return "That code isn't valid."
        default: return "Couldn't reach the party — check your connection."
        }
    }
}

// MARK: - Lenient decoding

// The server stores what each client sent, and not every client sends every
// field (Nuvio's own clients default `rate`, `waiting`, `title`, `host_only`,
// `max_members` and `members` when absent). With strict synthesized decoding
// ONE missing field failed the whole snapshot — the heartbeat then read as a
// network error and the party sat on "Reconnecting…" with nothing applied.

extension PartyPlayback {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(seq: try c.decodeIfPresent(Int64.self, forKey: .seq) ?? 0,
                  memberId: try c.decodeIfPresent(String.self, forKey: .memberId),
                  paused: try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false,
                  positionMs: try c.decodeIfPresent(Int64.self, forKey: .positionMs) ?? 0,
                  rate: try c.decodeIfPresent(Float.self, forKey: .rate) ?? 1,
                  at: try c.decodeIfPresent(Int64.self, forKey: .at) ?? 0,
                  mediaKey: try c.decodeIfPresent(String.self, forKey: .mediaKey),
                  waiting: try c.decodeIfPresent(Bool.self, forKey: .waiting) ?? false)
    }
}

extension PartyMedia {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let metaType = try c.decodeIfPresent(String.self, forKey: .metaType)
            ?? c.decodeIfPresent(String.self, forKey: .type) ?? "movie"
        self.init(type: try c.decodeIfPresent(String.self, forKey: .type) ?? metaType,
                  metaId: try c.decode(String.self, forKey: .metaId),
                  metaType: metaType,
                  videoId: try c.decodeIfPresent(String.self, forKey: .videoId),
                  season: try c.decodeIfPresent(Int.self, forKey: .season),
                  episode: try c.decodeIfPresent(Int.self, forKey: .episode),
                  title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                  episodeTitle: try c.decodeIfPresent(String.self, forKey: .episodeTitle),
                  description: try c.decodeIfPresent(String.self, forKey: .description),
                  poster: try c.decodeIfPresent(String.self, forKey: .poster),
                  background: try c.decodeIfPresent(String.self, forKey: .background),
                  logo: try c.decodeIfPresent(String.self, forKey: .logo),
                  source: try? c.decodeIfPresent(PartySource.self, forKey: .source))
    }
}

extension PartyInfo {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  code: try c.decodeIfPresent(String.self, forKey: .code) ?? "",
                  hostMemberId: try c.decodeIfPresent(String.self, forKey: .hostMemberId),
                  hostOnly: try c.decodeIfPresent(Bool.self, forKey: .hostOnly) ?? false,
                  media: try c.decode(PartyMedia.self, forKey: .media),
                  playback: try? c.decodeIfPresent(PartyPlayback.self, forKey: .playback),
                  maxMembers: try c.decodeIfPresent(Int.self, forKey: .maxMembers) ?? 3)
    }
}

extension PartySnapshot {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(party: try c.decodeIfPresent(PartyInfo.self, forKey: .party),
                  members: (try? c.decodeIfPresent([PartyMember].self, forKey: .members)) ?? [],
                  memberId: try c.decodeIfPresent(String.self, forKey: .memberId),
                  serverTimeMs: try c.decodeIfPresent(Int64.self, forKey: .serverTimeMs),
                  error: try c.decodeIfPresent(String.self, forKey: .error),
                  ok: try c.decodeIfPresent(Bool.self, forKey: .ok))
    }
}

extension PartyPreview {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(media: try? c.decodeIfPresent(PartyMedia.self, forKey: .media),
                  host: try? c.decodeIfPresent(PartyMember.self, forKey: .host),
                  members: try c.decodeIfPresent(Int.self, forKey: .members) ?? 0,
                  maxMembers: try c.decodeIfPresent(Int.self, forKey: .maxMembers) ?? 0,
                  error: try c.decodeIfPresent(String.self, forKey: .error))
    }
}

// MARK: - Realtime channel

/// The party's live channel: Supabase Realtime (Phoenix protocol v1), private
/// topic `watch-party:<party id>`, broadcast + presence — what Nuvio's apps
/// talk over.
///
/// WHY THIS EXISTS. Nuvio's clients send every pause, play, seek and speed
/// change as a `state` BROADCAST on this channel, persist it through
/// `watch_party_update` 1.5 s later, and only re-read the persisted state on a
/// two-minute heartbeat. Orivio used to poll the RPCs alone, so its own pauses
/// and seeks reached a Nuvio device up to two minutes late (they only ever
/// arrived through that heartbeat), and theirs reached Orivio only after the
/// persist + the next poll. "Nuvio watch party isn't working."
///
/// Endpoint facts (from Nuvio's published clients — no code taken): the
/// socket is `<backend>/realtime/v1/websocket?nuvio_realtime=1&apikey=<anon>
/// &vsn=1.0.0`, joined with the user's access token, a 15 s heartbeat, and a
/// 3 s reconnect.
@MainActor
final class PartyRealtimeChannel {
    var onBroadcast: ((String, [String: Any]) -> Void)?
    var onConnected: ((Bool) -> Void)?
    private(set) var isSubscribed = false

    private let topic: String
    private let presenceKey: String
    private let url: URL
    private let accessToken: () async -> String?
    private let session = URLSession(configuration: .default)
    private var task: URLSessionWebSocketTask?
    private var ref = 0
    private var joinRef: String?
    private var pendingHeartbeat: String?
    private var lastToken: String?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var rejoinTask: Task<Void, Never>?
    private var closed = false

    init?(partyID: String, memberID: String, accessToken: @escaping () async -> String?) {
        var base = Secrets.supabaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasPrefix("https://") { base = "wss://" + String(base.dropFirst("https://".count)) }
        else if base.hasPrefix("http://") { base = "ws://" + String(base.dropFirst("http://".count)) }
        else { return nil }
        guard var comps = URLComponents(string: base + "/realtime/v1/websocket") else { return nil }
        comps.queryItems = [URLQueryItem(name: "nuvio_realtime", value: "1"),
                            URLQueryItem(name: "apikey", value: Secrets.supabaseAnonKey),
                            URLQueryItem(name: "vsn", value: "1.0.0")]
        guard let url = comps.url else { return nil }
        self.url = url
        self.topic = "realtime:watch-party:\(partyID)"
        self.presenceKey = memberID
        self.accessToken = accessToken
    }

    func open() {
        closed = false
        connect()
    }

    func close() {
        closed = true
        reconnectTask?.cancel(); reconnectTask = nil
        rejoinTask?.cancel(); rejoinTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        if isSubscribed { push(["topic": topic, "event": "phx_leave", "payload": [String: Any](), "ref": nextRef(), "join_ref": joinRef ?? NSNull()]) }
        isSubscribed = false
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    /// A broadcast to everyone else on the channel (we never hear our own).
    func send(_ event: String, _ payload: [String: Any]) {
        guard isSubscribed else { return }
        push(["topic": topic, "event": "broadcast",
              "payload": ["type": "broadcast", "event": event, "payload": payload],
              "ref": nextRef(), "join_ref": joinRef ?? NSNull()])
    }

    /// Our presence on the channel (Nuvio uses it to see who is online).
    func track(_ state: [String: Any]) {
        guard isSubscribed else { return }
        push(["topic": topic, "event": "presence",
              "payload": ["type": "presence", "event": "track", "payload": state],
              "ref": nextRef(), "join_ref": joinRef ?? NSNull()])
    }

    // MARK: Socket

    private func nextRef() -> String {
        ref += 1
        return String(ref)
    }

    private func connect() {
        guard !closed, task == nil else { return }
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        receive(t)
        startHeartbeat()
        Task { await self.join() }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text): self.handle(text)
                    case .data(let data): self.handle(String(decoding: data, as: UTF8.self))
                    @unknown default: break
                    }
                    self.receive(t)
                case .failure:
                    self.dropConnection()
                }
            }
        }
    }

    private func push(_ message: [String: Any]) {
        guard let t = task,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        t.send(.string(text)) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.task === t else { return }
                self.dropConnection()
            }
        }
    }

    private func join() async {
        guard let t = task, !closed else { return }
        let token = await accessToken()
        guard task === t, !closed else { return }
        let r = nextRef()
        joinRef = r
        lastToken = token
        var payload: [String: Any] = [
            "config": [
                "broadcast": ["ack": false, "self": false],
                "presence": ["key": presenceKey, "enabled": true],
                "postgres_changes": [Any](),
                "private": true,
            ] as [String: Any],
        ]
        if let token { payload["access_token"] = token }
        push(["topic": topic, "event": "phx_join", "payload": payload, "ref": r, "join_ref": r])
    }

    private func handle(_ text: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        let messageTopic = obj["topic"] as? String
        let event = obj["event"] as? String ?? ""
        let payload = obj["payload"] as? [String: Any] ?? [:]
        let messageRef = obj["ref"] as? String
        if messageTopic == "phoenix" {
            if let messageRef, messageRef == pendingHeartbeat { pendingHeartbeat = nil }
            return
        }
        guard messageTopic == topic else { return }
        switch event {
        case "phx_reply":
            guard let messageRef, messageRef == joinRef else { return }
            if payload["status"] as? String == "ok" {
                setSubscribed(true)
            } else {
                NSLog("[WatchParty] realtime join refused: %@", String(describing: payload["response"] ?? payload))
                setSubscribed(false)
                scheduleRejoin()
            }
        case "system":
            if payload["status"] as? String == "ok", joinRef != nil, !isSubscribed { setSubscribed(true) }
        case "phx_close", "phx_error":
            if let jr = obj["join_ref"] as? String, let mine = joinRef, jr != mine { return }
            setSubscribed(false)
            scheduleRejoin()
        case "broadcast":
            let name = payload["event"] as? String ?? ""
            let body = payload["payload"] as? [String: Any] ?? [:]
            onBroadcast?(name, body)
        default:
            break   // presence_state / presence_diff: not used here
        }
    }

    private func setSubscribed(_ value: Bool) {
        guard value != isSubscribed else { return }
        isSubscribed = value
        onConnected?(value)
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        pendingHeartbeat = nil
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.heartbeat()
            }
        }
    }

    private func heartbeat() async {
        guard task != nil else { return }
        // The previous heartbeat was never answered: the socket is dead.
        if pendingHeartbeat != nil {
            dropConnection()
            return
        }
        let r = nextRef()
        pendingHeartbeat = r
        push(["topic": "phoenix", "event": "heartbeat", "payload": [String: Any](), "ref": r])
        // A refreshed access token has to reach the channel, or the server
        // closes it when the old one expires.
        if isSubscribed, let token = await accessToken(), token != lastToken {
            lastToken = token
            push(["topic": topic, "event": "access_token", "payload": ["access_token": token],
                  "ref": nextRef(), "join_ref": joinRef ?? NSNull()])
        }
    }

    private func dropConnection() {
        heartbeatTask?.cancel(); heartbeatTask = nil
        rejoinTask?.cancel(); rejoinTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        pendingHeartbeat = nil
        setSubscribed(false)
        guard !closed, reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }

    private func scheduleRejoin() {
        guard !closed, rejoinTask == nil else { return }
        rejoinTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.rejoinTask = nil
            guard !self.closed, !self.isSubscribed, self.task != nil else { return }
            await self.join()
        }
    }
}
