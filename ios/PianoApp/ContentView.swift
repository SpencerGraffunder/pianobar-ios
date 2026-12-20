//
// ContentView.swift — one-screen, button-first pianobar UI.
// No artwork, no fancy layout. Everything is a big button on one screen:
// transport, ratings, song info, station management, quick mix, volume,
// and search. When an action needs text input (add seed / rename), a text
// box appears (alert + keyboard).
//
// Copyright (c) 2025 Spencer Graffunder
// MIT licensed.
//

import SwiftUI
import Combine
import UIKit
import MediaPlayer

// MARK: - View model

@MainActor
final class AppModel: ObservableObject, MediaSessionModel {
    // auth
    @Published var username = ""
    @Published var password = ""
    @Published var loggedIn = false

    // data
    @Published var stations: [Station] = []
    @Published var selectedStationID: String?
    /// Full playlist from the last getPlaylist (song[0] is current, the
    /// rest are upcoming). The C structs are owned by the core and stay
    /// valid until the next getPlaylist call, so the whole array is
    /// replaced together — never keep a Song across a getPlaylist.
    @Published var playlist: [Song] = []
    @Published var searchText = ""
    @Published var searchResult: SearchResult?

    // Love toggle state (per-song, session-scoped). Pandora has no query for
    // "is this song loved", so we track which songs the user has loved here.
    @Published var lovedSongIDs: Set<String> = []
    // "Add Music" search sheet (search box is no longer always visible).
    @Published var showAddSearch = false

    // ui
    @Published var status = "Enter your Pandora account to begin."
    @Published var isWorking = false
    @Published var showUpcoming = false

    // offline mode + Offline Mix (cached songs as a pseudo-station)
    @Published var offlineMode = false
    @Published var offlineStations: [SavedStation] = []
    private let stationSnapshot = StationSnapshotStore()
    private var loginInFlight = false
    /// Offline Mix: the remaining shuffled entries with no connection.
    private var mixQueue: [SongCache.Entry] = []
    /// Last mix song played — a new shuffle pass never repeats it first.
    private var mixJustPlayed: String?
    /// Pseudo-station id for the cached-songs shuffle.
    static let offlineMixID = "offline-mix"

    /// Consecutive playback failures (a song's stream failed to load).
    /// Reset when a song plays to the end; the station gives up after this
    /// many in a row — mirrors the C core's maxRetry = 5 ("should be > 4,
    /// otherwise expired audio urls (403) can stop playback").
    private var consecutivePlaybackFailures = 0
    private static let maxConsecutivePlaybackFailures = 5

    // optimistic sync (server changes applied locally, sent when possible)
    /// Changes already reflected in the UI, waiting to reach Pandora.
    @Published private(set) var pendingCommands: [QueuedCommand] = []
    /// stationId -> new name applied locally, not yet confirmed by the
    /// server. The C station list keeps the old name until the queued
    /// rename succeeds, so the UI layers the new name over it.
    @Published private(set) var renames: [String: String] = [:]
    /// stationIds the user deleted locally; hidden from the list until the
    /// queued delete confirms (the C struct must stay alive until then).
    @Published private(set) var pendingDeletes: Set<String> = []

    var pendingCommandCount: Int { pendingCommands.count }

    // song cache (persistent audio — see SongCache.swift + SettingsSheet)
    @Published var showSettings = false
    @Published private(set) var cacheStats = SongCache.Stats()
    /// Cache cap in MB (0 = Off). Persisted through the cache itself.
    @Published var cacheSizeMB: Int = SongCache.defaultSizeMB {
        didSet {
            songCache.sizeMB = cacheSizeMB   // persists + runs eviction
            refreshCacheStats()
        }
    }
    @Published var cachePolicy: CachePolicy = .anySongs {
        didSet { songCache.policy = cachePolicy }
    }

    // text-input prompts
    @Published var prompt: Prompt?

    enum Prompt: Identifiable {
        case rename
        var id: Self { self }
    }
    @Published var promptText = ""
    @Published var confirmDelete = false

    // playback (forward Player's changes to our own objectWillChange)
    @Published private(set) var player = Player()
    private var playerCancellable: AnyCancellable?

    /// Now Playing / lock screen / remote-control layer.
    private var media: MediaSession!

    /// A saved .m4a ready to share (Music / Files / …).
    @Published var shareItem: ShareItem?
    /// Help sheet (explains every button).
    @Published var showHelp = false
    /// "Select stations" (QuickMix) sheet (issue #24): a checkmark list of the
    /// non-QuickMix stations the user wants included in the mix.
    @Published var showStationSelect = false
    /// Station ids (stableId) currently checked in that sheet.
    @Published var quickMixPicked: Set<String> = []

    private var client: PianoClient?
    private var working = false
    /// Serializes all PianoClient use between interactive actions and the
    /// background sync drain (interactive always wins).
    private let commandGate = ClientGate()
    private let pendingStore = PendingCommandsStore()
    private let songCache = SongCache()
    private var syncTask: Task<Void, Never>?
    /// Guards syncTask bookkeeping against a cancelled-but-still-finishing
    /// loop clearing a newer loop's slot (logout bumps the generation).
    private var syncGeneration = 0
    /// Remembers the last station the user played so the app can restore
    /// and auto-play it on the next launch (issue #4). Injectable so tests
    /// can point it at a private `UserDefaults` suite.
    var lastStation: LastStationStore = LastStationStore()

    init() {
        playerCancellable = player.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // Issue #75 screenshot hook: `--demoLoggedIn` shows the main
        // screen (whose Next tile carries the demo prefetch level) so
        // simulator evidence needs no Pandora credentials.
        if UserDefaults.standard.bool(forKey: "demoLoggedIn") {
            loggedIn = true
            status = "Screenshot demo mode — not signed in."
        }
        // When a song finishes playing naturally, fetch and start the next
        // one from the current station (issue #16). The callback fires on
        // the main thread; the model is main-actor isolated.
        player.onSongFinished = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                // A song that played to the end is a clean slate — the C
                // core resets playerErrors on a clean finish
                // (PLAYER_RET_OK).
                self.consecutivePlaybackFailures = 0
                self.nextSong()
            }
        }
        // When a song's stream fails to load (403 from an expired or
        // rejected stream URL, dead network), skip to the next song
        // instead of stopping the station — mirrors the C core's
        // SOFTFAIL handling (issue #72). The KVO that fires this can land
        // on an AVFoundation thread, so hop to the main actor before
        // touching model state.
        player.onPlaybackFailed = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.handlePlaybackFailure()
            }
        }
        media = MediaSession(model: self)
        songCache.onChange = { [weak self] in
            guard let self else { return }
            self.cacheStats = self.songCache.stats()
        }
        cacheSizeMB = songCache.sizeMB
        cachePolicy = songCache.policy
        cacheStats = songCache.stats()
        // Re-arm changes queued in a previous session (e.g. loves made
        // while offline); they go out once the auto-login below has a
        // client. Cleared on logout so they never cross accounts.
        pendingCommands = pendingStore.load()
        // Station names from the last online list, so the station bar can
        // show something when the app opens with no network.
        offlineStations = stationSnapshot.load()
        // Restore saved credentials and log in automatically, so the user
        // doesn't have to re-enter them on every launch. (If the login
        // fails — bad password, no network — the error shows in the status
        // line and the login screen stays up.)
        if let saved = Keychain.load() {
            username = saved.username
            password = saved.password
            login()
        }
    }

    // MARK: Derived state

    var selectedStation: Station? {
        guard let id = selectedStationID else { return nil }
        return stations.first { $0.stableId == id }
    }

    /// Stations to show in the picker / sheets: hides locally-deleted ones
    /// (the C list still contains them until the queued delete confirms).
    var visibleStations: [Station] {
        stations.filter { !pendingDeletes.contains($0.stableId) }
    }

    /// A station's name as the user currently sees it — the locally
    /// renamed name wins over the (not yet renamed) C-core name.
    func displayName(for station: Station) -> String {
        renames[station.stableId] ?? station.name ?? station.stableId
    }

    // MARK: MediaSessionModel (lock screen / Control Center / Bluetooth)

    var npTitle: String? { currentSong?.title }
    var npArtist: String? { currentSong?.artist }
    var npAlbum: String? { currentSong?.album }
    /// Prefer the player's measured duration; fall back to the core's
    /// song length (seconds).
    var npDuration: Double {
        let d = player.duration
        if d > 0 { return d }
        return Double(currentSong?.length ?? 0)
    }
    var npElapsed: Double { player.elapsed }

    var isPlayingNow: Bool { player.isPlaying }

    /// Whether AVPlayer is actually producing audio right now (drives the
    /// Now Playing transport icon — see MediaSession.updateNowPlaying).
    func npActivelyPlaying() -> Bool { player.isActivelyPlaying }

    func modelPlay() {
        // Resume the loaded song (lock-screen / Control-Center Play after a
        // Pause must continue where it stopped). Only (re)start from 0:00
        // when there is nothing to resume — no song loaded, or the current
        // one already finished playing.
        if player.canResume {
            player.resume()
            updateNowPlaying()
        } else if let song = currentSong, let u = playbackURL(for: song) {
            player.play(url: u)
            updateNowPlaying()
            prefetchNextSong()
            maybeCacheSong(song)
        }
    }

    func modelPause() {
        player.pause()
        updateNowPlaying()
    }

    func modelNext() { nextSong() }
    func modelPrevious() { nextSong() } // Pandora: no backward skip

    func resumable() -> Bool {
        player.isPlaying || player.elapsed > 0
    }

    /// Publish the current song + transport state to Now Playing.
    private func updateNowPlaying() {
        media.updateNowPlaying(
            title: npTitle, artist: npArtist, album: npAlbum,
            duration: npDuration, elapsed: npElapsed,
            playing: player.isPlaying,
            activelyPlaying: player.isActivelyPlaying)
    }

    var currentSong: Song? { playlist.first }

    /// Whether the cached-songs shuffle (pseudo-station) is selected.
    var isMixSelected: Bool { selectedStationID == Self.offlineMixID }

    /// Case/punctuation-insensitive song-name key for matching.
    nonisolated static func normalizeSongName(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// First search result whose title+artist match exactly (modulo case
    /// and punctuation) AND that carries a trackToken — used to resolve
    /// queued commands for cached songs predating token storage.
    nonisolated static func searchMatch(title: String, artist: String,
                                        in songs: [SearchSong]) -> SearchSong? {
        let wantT = normalizeSongName(title)
        let wantA = normalizeSongName(artist)
        guard !wantT.isEmpty, !wantA.isEmpty else { return nil }
        return songs.first {
            $0.trackToken != nil
                && normalizeSongName($0.title) == wantT
                && normalizeSongName($0.artist) == wantA
        }
    }

    var upcoming: [Song] { Array(playlist.dropFirst()) }

    /// Whether the currently-playing song is loved. True if the user loved
    /// it this session, OR if the server says so: the core parses the
    /// playlist's `songRating: 1` into `song->rating == PIANO_RATE_LOVE`
    /// (response.c GET_PLAYLIST), which covers songs loved days ago or from
    /// a different client.
    var isCurrentLoved: Bool {
        guard let s = currentSong else { return false }
        return s.rating == PIANO_RATE_LOVE
            || lovedSongIDs.contains(s.id)
    }

    // MARK: - Actions (each runs one C-core exchange; state stays on main)

    private func run(_ label: String,
                     _ work: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        isWorking = true
        status = label + "…"
        let started = status
        Task { [weak self] in
            guard let self else { return }
            // Serialize with the background sync drain — both drive the
            // one C-core handle. A queued send may be in flight; the tap
            // waits for that one request, and queued commands never start
            // while an interactive job is waiting.
            await self.commandGate.acquire()
            do {
                try await work()
                // Only apply the default success message when the action
                // did not set a more specific one itself (e.g. the Explain
                // button's "We're playing this track because it features …").
                if self.status == started { self.status = label + " done." }
                // A round trip just succeeded — the network is up; give
                // queued changes their turn now.
                self.startSyncLoop()
            } catch {
                self.status = "Error: \(error.localizedDescription)"
            }
            self.commandGate.release()
            self.isWorking = false
            self.working = false
        }
    }

    // MARK: Auth

    func login() {
        guard !username.isEmpty, !password.isEmpty, !loginInFlight else { return }
        loginInFlight = true
        run("Logging in") { [weak self] in
            guard let self else { return }
            defer { self.loginInFlight = false }
            if self.client == nil {
                self.client = try PianoClient(
                    username: self.username, password: self.password)
            }
            guard let client = self.client else { return }
            do {
                try await client.login()
            } catch {
                // NO NETWORK — not a rejected password — must never trap
                // the user behind the login screen: open the app in
                // offline mode, where the Offline Mix plays from cache.
                if AppModel.isOfflineError(error) {
                    self.enterOfflineMode()
                    return
                }
                throw error
            }
            self.loggedIn = true
            self.offlineMode = false
            // Remember the credentials for next time. (If the keychain is
            // unavailable the login still works; we just won't auto-login
            // next time.)
            var saveStatus = Keychain.save(username: self.username, password: self.password)
            try await client.getStations()
            self.stations = client.stations()
            self.saveStationSnapshot()
            // Restore the most recently played station (issue #4); fall
            // back to the first station if there's none saved or it's gone.
            if let last = self.lastStation.load(),
               let match = self.stations.first(where: { $0.stableId == last }) {
                self.selectedStationID = match.stableId
            } else if self.selectedStationID == nil, let first = self.stations.first {
                self.selectedStationID = first.stableId
            }
            // Auto-play a song from the selected station on launch (issue
            // #4). Covers both "restore the last station and play from it"
            // and "no station was played before — start from the first".
            // A failure here must not hide the fact that the login itself
            // succeeded.
            if saveStatus == errSecSuccess {
                self.status = "Logged in. \(self.stations.count) station(s)."
            } else {
                self.status = "Logged in (couldn't remember credentials: OSStatus \(saveStatus)). \(self.stations.count) station(s)."
            }
            // Queue may hold changes from offline mode — send them now.
            self.startSyncLoop()
            do {
                try await self.autoPlayFirstSongIfNeeded()
            } catch {
                self.status = "Logged in, but couldn't start music: \(error.localizedDescription)"
            }
        }
    }

    /// A network failure that means NO CONNECTION rather than a rejected
    /// credential — anything else must keep showing a real error.
    nonisolated static func isOfflineError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case PianoError.network = error { return true }
        return false
    }

    /// No internet at launch/reconnect: open the app anyway. The Offline
    /// Mix (cached songs) works with zero network; real stations wait for
    /// a connection and retry automatically on foreground or Refresh.
    private func enterOfflineMode() {
        offlineMode = true
        loggedIn = true
        stations = []
        playlist = []
        player.stop()
        media.clearNowPlaying()
        selectedStationID = nil
        offlineStations = stationSnapshot.load()
        status = "Offline — pick Offline Mix to play cached songs."
    }

    /// Persist the current station list as plain names+ids so the list
    /// survives offline (C Station structs die with the client).
    private func saveStationSnapshot() {
        stationSnapshot.save(stations.map {
            SavedStation(id: $0.stableId, name: displayName(for: $0))
        })
    }

    func refreshStations() {
        if offlineMode {
            // While offline the refresh button IS the reconnect button.
            login()
            return
        }
        guard let client = client else { return }
        run("Loading stations") { [weak self] in
            guard let self else { return }
            try await client.getStations()
            self.stations = client.stations()
            self.saveStationSnapshot()
            // Re-point selection if the current one vanished.
            if let id = self.selectedStationID,
               !self.stations.contains(where: { $0.stableId == id }) {
                self.selectedStationID = self.stations.first?.stableId
            } else if self.selectedStationID == nil,
                let first = self.stations.first {
                self.selectedStationID = first.stableId
            }
        }
    }

    func logout() {
        // The C core has no explicit logout; drop our session.
        // Queued changes belong to this account — never carry them across.
        syncTask?.cancel()
        syncTask = nil
        syncGeneration += 1
        pendingCommands = []
        pendingStore.save([])
        renames = [:]
        pendingDeletes = []
        client = nil
        loggedIn = false
        stations = []
        playlist = []
        searchResult = nil
        selectedStationID = nil
        player.stop()
        media.clearNowPlaying()
        // Forget the saved credentials so the next launch shows the login
        // screen. (Re-login stores the new credentials again.) Keep the
        // username for convenience; clear the password.
        Keychain.delete()
        password = ""
        // Forget the last-played station too: it belongs to this account,
        // and the next person to log in shouldn't be auto-started into it
        // (issue #4).
        lastStation.save(nil)
        // Account-scoped offline state goes too: the snapshot belongs to
        // this account's stations, and the mix queue references them.
        offlineMode = false
        offlineStations = []
        stationSnapshot.clear()
        mixQueue = []
        mixJustPlayed = nil
        status = "Logged out."
    }

    // MARK: Transport

    private func playIfAvailable() {
        if let song = currentSong, let u = playbackURL(for: song) {
            // A song is starting from this station — remember it as the
            // most recently played so the app can restore it on launch
            // (issue #4).
            if let id = selectedStation?.stableId {
                lastStation.save(id)
            }
            player.play(url: u)
            updateNowPlaying()
            // While this one plays, get a head start on the next (issue
            // #39): on a bad network the switch is then instant instead
            // of waiting for the download.
            prefetchNextSong()
            maybeCacheSong(song)
        } else if currentSong != nil {
            status = "This song has no audio URL."
        }
    }

    /// Where a song actually plays from: the local cache first (instant,
    /// works with no network at all), otherwise the remote audio URL.
    private func playbackURL(for song: Song) -> URL? {
        let key = SongCache.key(forMusicId: song.musicId,
                                title: song.title, artist: song.artist)
        if let local = songCache.cachedFileURL(forKey: key) {
            songCache.markPlayed(forKey: key)
            return local
        }
        return song.audioUrl.flatMap { URL(string: $0) }
    }

    /// Store a song in the cache when the policy says so: every song, or
    /// only loved ones (loved locally this session or loved by the server
    /// on the playlist). No-ops when the cache is off or the song is
    /// already stored / downloading.
    private func maybeCacheSong(_ song: Song) {
        guard songCache.isEnabled else { return }
        let loved = lovedSongIDs.contains(song.id)
            || song.rating == PIANO_RATE_LOVE
        guard songCache.policy == .anySongs || loved else { return }
        cacheSong(song)
    }

    /// Kick off the background download into the cache.
    private func cacheSong(_ song: Song) {
        songCache.ensureCached(
            key: SongCache.key(forMusicId: song.musicId,
                               title: song.title, artist: song.artist),
            remoteURL: song.audioUrl.flatMap { URL(string: $0) },
            title: song.title ?? "", artist: song.artist ?? "")
    }

    func refreshCacheStats() { cacheStats = songCache.stats() }


    /// Start downloading the next song's audio now so tapping Next (or the
    /// current song ending) doesn't wait on a fresh download (issue #39).
    /// The Player keeps exactly one song ahead; silently skipped when the
    /// upcoming song has no audio URL.
    private func prefetchNextSong() {
        if isMixSelected { return }   // local files — nothing to download
        guard let next = upcoming.first,
              let urlString = next.audioUrl,
              let url = URL(string: urlString) else { return }
        // Already in the cache — it plays from disk, no download needed.
        if songCache.cachedFileURL(forKey: SongCache.key(
                forMusicId: next.musicId, title: next.title,
                artist: next.artist)) != nil { return }
        player.prefetch(url: url)
    }

    /// Start (or restart) a song on the currently selected station. Used
    /// for issue #4's auto-play: on launch, after a station is created, or
    /// when the user picks a station while paused. Fetches the playlist
    /// (so there is always a song to play) and starts it.
    private func autoPlayFirstSongIfNeeded() async throws {
        guard let station = selectedStation else { return }
        let songs = try await client?.getPlaylist(station: station) ?? []
        playlist = songs
        showUpcoming = false
        playIfAvailable()
    }

    /// Called when the user picks a station in the station bar (issue #4).
    /// Always reflects the choice; and when nothing is playing (paused or
    /// no song yet), starts a song from the newly selected station. While a
    /// song is playing we leave it running — switching stations mid-song is
    /// a deliberate "pause + switch" the user can act on.
    func stationDidSelect(_ id: String?) {
        if id == Self.offlineMixID {
            // Pseudo-station: stop whatever played and start the shuffle.
            selectedStationID = id
            playlist = []
            showUpcoming = false
            player.stop()
            media.clearNowPlaying()
            startOfflineMix()
            return
        }
        mixQueue = []                       // leaving the Mix
        selectedStationID = id
        if offlineMode, id != nil {
            status = "Offline — reconnect to stream this station."
            return
        }
        guard let id,
              stations.contains(where: { $0.stableId == id }),
              player.isPlaying == false
        else { return }
        Task { @MainActor in
            do {
                try await self.autoPlayFirstSongIfNeeded()
            } catch {
                self.status = "Couldn't start music: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Offline Mix (pseudo-station: every cached song, shuffled)

    /// Start (or restart) the shuffled queue of ALL cached songs, ignoring
    /// which station each came from. No network involved.
    private func startOfflineMix() {
        let fresh = playableMixEntries()
        guard !fresh.isEmpty else {
            status = "Nothing cached yet — play songs with the cache on first."
            return
        }
        mixQueue = fresh.shuffled()
        status = "Offline Mix — " + String(fresh.count) + " cached songs."
        playNextMixSong(retriesLeft: fresh.count)
    }

    /// Entries whose audio file is actually still on disk (cachedFileURL
    /// lazily drops dangling index rows while filtering).
    private func playableMixEntries() -> [SongCache.Entry] {
        songCache.allEntries().filter {
            songCache.cachedFileURL(forKey: $0.key) != nil
        }
    }

    /// Play the head of the shuffle queue. When a pass runs out the mix
    /// behaves like a real station that never runs dry: a fresh shuffled
    /// pass starts, and the just-played song never repeats back-to-back.
    private func playNextMixSong(retriesLeft: Int) {
        if mixQueue.isEmpty {
            var next = playableMixEntries()
            guard !next.isEmpty else {
                status = "Offline Mix — cache is empty now."
                player.stop()
                media.clearNowPlaying()
                playlist = []
                return
            }
            if next.count > 1, let last = mixJustPlayed,
               let i = next.firstIndex(where: { $0.key == last }) {
                next.remove(at: i)
            }
            mixQueue = next.shuffled()
        }
        let entry = mixQueue.removeFirst()
        guard let url = songCache.cachedFileURL(forKey: entry.key) else {
            if retriesLeft > 0 {
                playNextMixSong(retriesLeft: retriesLeft - 1)
            }
            return
        }
        // Drive the EXISTING transport: playlist.first is the mix song and
        // playbackURL finds its cached file (which also refreshes its
        // eviction age). markStationCurrent cannot fire: selectedStation
        // is nil for the pseudo-station, so lastStation stays untouched.
        var song = Song.offline(title: entry.title, artist: entry.artist,
                                fileURL: url, musicId: entry.musicId,
                                trackToken: entry.trackToken,
                                stationId: entry.songStationId,
                                loved: false)
        if lovedSongIDs.contains(song.id) { song.rating = PIANO_RATE_LOVE }
        playlist = [song]
        showUpcoming = false
        playIfAvailable()
        mixJustPlayed = entry.key
        status = "Offline Mix — " + entry.title + " — " + entry.artist
    }

    func nextSong() {
        if isMixSelected {
            playNextMixSong(retriesLeft: 128)
            return
        }
        guard let client = client, let station = selectedStation else {
            status = offlineMode
                ? "Offline — pick Offline Mix to play cached songs."
                : "Pick a station first."
            return
        }
        // Songs a previous getPlaylist already returned are still valid to
        // play: advance to the queue's tail instead of re-fetching. This
        // costs no round trip, and the next song's audio is already
        // downloading/downloading (issue #39) — the whole point of the
        // prefetch would be lost if Next always fetched a fresh playlist
        // with different songs. A fresh playlist is fetched only once the
        // tail is empty.
        if !upcoming.isEmpty {
            playlist.removeFirst()
            showUpcoming = false
            playIfAvailable()
            return
        }
        run("Next song") { [weak self] in
            guard let self else { return }
            let songs = try await client.getPlaylist(station: station)
            self.playlist = songs
            self.markStationCurrent(station)
            self.showUpcoming = false
            self.playIfAvailable()
        }
    }

    func togglePlayback() {
        if player.isPlaying {
            player.pause()
            updateNowPlaying()
        } else if player.canResume {
            // A song is loaded and not finished — resume where it stopped
            // (same fix as the lock-screen/Control-Center path).
            player.resume()
            updateNowPlaying()
        } else if let song = currentSong, let u = playbackURL(for: song) {
            player.play(url: u)
            updateNowPlaying()
            prefetchNextSong()
            maybeCacheSong(song)
        } else {
            // No playable song yet (empty queue, or the current song has no
            // audio URL) — fetch the next song from the station and start it.
            nextSong()
        }
    }

    /// A song's stream failed to load: Pandora rejected the URL (an
    /// expired signed link, or a song this account can't stream) or the
    /// network died. The C core treats that as a SOFTFAIL — skip the song
    /// and play the next one, up to maxRetry consecutive failures. Same
    /// here: the station keeps moving instead of going dead with a
    /// cryptic AVPlayer error (issue #72).
    private func handlePlaybackFailure() {
        // A new song already started (a fast Next tap landed during the
        // failure) — don't skip on its behalf.
        guard loggedIn, !player.isPlaying else { return }
        if isMixSelected {
            // A missing/corrupt cached file must not stop the mix.
            status = "Couldn't play that cached song — skipping."
            nextSong()
            return
        }
        consecutivePlaybackFailures += 1
        if consecutivePlaybackFailures >= Self.maxConsecutivePlaybackFailures {
            // Too many in a row: stop instead of looping, with a message
            // the user can act on. Next or a station pick restarts
            // cleanly; a clean finish resets the counter.
            status = "Playback keeps failing — Pandora keeps rejecting the stream. Tap Next or pick a station to restart."
            player.stop()
            media.clearNowPlaying()
            return
        }
        status = "Couldn't play that song — Pandora rejected the stream (expired link, or a song your plan can't play). Skipping."
        nextSong()
    }

    // MARK: Rating (optimistic — the server command queues behind)

    /// Ban: the hated song must go SILENT right away regardless of network,
    /// then the next song starts from the local queue (its audio is already
    /// prefetched — issue #39) or via a fresh playlist fetch. The ban
    /// itself is queued and sent to Pandora when the network allows.
    func banSong() {
        guard let song = currentSong else {
            status = "Play a song first."
            return
        }
        // A banned song never comes back — don't hoard its cached audio.
        songCache.remove(forKey: SongCache.key(
            forMusicId: song.musicId, title: song.title, artist: song.artist))
        enqueue(.init(kind: .ban,
                      trackToken: song.trackToken,
                      songStationId: song.stationId,
                      songTitle: song.title,
                      songArtist: song.artist),
                "Banned — syncing when online.")
        skipNow()
    }

    /// Tired: same optimistic treatment as Ban (skip instantly, queue the
    /// "tired" command for later delivery).
    func markTired() {
        guard let song = currentSong else {
            status = "Play a song first."
            return
        }
        // A tired song must not linger in the cache (Spec's rule).
        songCache.remove(forKey: SongCache.key(
            forMusicId: song.musicId, title: song.title, artist: song.artist))
        enqueue(.init(kind: .tired,
                      trackToken: song.trackToken,
                      songStationId: song.stationId,
                      songTitle: song.title,
                      songArtist: song.artist),
                "Tired noted — syncing when online.")
        skipNow()
    }

    /// Skip immediately without a server round trip: prefer the already
    /// fetched queue tail (its audio is prefetched), and only fall back to
    /// a network playlist refresh when the tail is empty. On a dead
    /// network the song still stops and the queue keeps working —
    /// nextSong()'s refresh just reports the error instead of hanging up.
    private func skipNow() {
        if !upcoming.isEmpty {
            playlist.removeFirst()
            showUpcoming = false
            playIfAvailable()
        } else {
            player.stop()
            media.clearNowPlaying()
            playlist = []
            nextSong()
        }
    }

    /// Love is a toggle on the current song (it does NOT skip):
    ///  - first press: colors the heart IMMEDIATELY and queues the love;
    ///    the background sync loop sends it as soon as the network allows
    ///    (offline loves even survive an app relaunch).
    ///  - second press on the same song: un-colors it (clears local state).
    /// "Loved" includes songs the server already marked loved (see
    /// isCurrentLoved), so the second press must also clear the rating the
    /// core read from the server — Pandora has no "un-love" API, so that
    /// only clears local state.
    func toggleLove() {
        guard let song = currentSong else {
            status = "Play a song first."
            return
        }
        if isCurrentLoved {
            lovedSongIDs.remove(song.id)
            // Clear the server-loved flag on the stored copy so the heart
            // un-highlights (Pandora has no un-love API; this is local state).
            if song.rating == PIANO_RATE_LOVE,
               let i = playlist.firstIndex(where: { $0.id == song.id }) {
                playlist[i].rating = PIANO_RATE_NONE
            }
            status = "Un-loved."
        } else {
            lovedSongIDs.insert(song.id)
            enqueue(.init(kind: .love,
                          trackToken: song.trackToken,
                          songStationId: song.stationId,
                          songTitle: song.title,
                          songArtist: song.artist),
                    "Loved — syncing when online.")
            // A loved song is the likeliest to return — store it now,
            // even under the loved-only policy.
            cacheSong(song)
        }
    }

    // MARK: - Offline command queue (optimistic UI sync engine)

    /// Record a change the UI already applied and try to send it.
    private func enqueue(_ cmd: QueuedCommand, _ note: String) {
        // Don't keep exact duplicates (re-love of the same song); the
        // newest copy goes to the back of the queue.
        if let i = pendingCommands.firstIndex(of: cmd) {
            pendingCommands.remove(at: i)
        }
        pendingCommands.append(cmd)
        pendingStore.save(pendingCommands)
        status = note
        startSyncLoop()
    }

    /// Start the background drain if it isn't already running. Also called
    /// after any successful interactive round trip (network proven) and
    /// after a successful login.
    private func startSyncLoop() {
        guard syncTask == nil, client != nil, !pendingCommands.isEmpty
        else { return }
        syncGeneration += 1
        let gen = syncGeneration
        syncTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.client != nil, !self.pendingCommands.isEmpty
                else { break }
                // Only run when no interactive action wants the client —
                // a queued send must never delay Play/Next taps.
                await self.commandGate.waitUntilIdle()
                guard !Task.isCancelled else { break }
                guard self.commandGate.tryAcquireForBackground() else {
                    continue   // an interactive job beat us to it
                }
                let step = await self.syncOneLocked()
                self.commandGate.release()
                switch step {
                case .sent:
                    // RATE LIMIT: Pandora throttles bursts of taste
                    // commands, and an Offline Mix session can queue
                    // dozens at once. One command per cycle with a pause
                    // BETWEEN sends — the pause happens OUTSIDE the gate,
                    // so interactive taps always jump ahead during it.
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                case .retryLater:
                    // Network dead — check again after a longer backoff.
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                }
            }
            // Only clear the slot if nobody replaced us (logout + relogin
            // can start a fresh loop while this one unwinds).
            if let self, self.syncGeneration == gen { self.syncTask = nil }
        }
    }

    /// One drain step. Call only while holding the gate: resolves a
    /// legacy token if needed, then sends the head command. The loop paces
    /// sends (rate-limit) — this function sends exactly ONE command.
    private enum SyncStep { case sent, retryLater }

    private func syncOneLocked() async -> SyncStep {
        guard let client else { return .retryLater }
        guard var cmd = pendingCommands.first else { return .sent }
        // Legacy cached song (cached before tokens were stored): resolve
        // its taste token by search so the queued feedback can be sent,
        // and heal the cache entry so future taps need no lookup.
        if cmd.trackToken == nil,
           cmd.kind == .love || cmd.kind == .ban || cmd.kind == .tired,
           let title = cmd.songTitle, !title.isEmpty {
            let artist = cmd.songArtist ?? ""
            let match: SearchSong?
            do {
                let found = try await client.search(artist + " " + title)
                match = Self.searchMatch(title: title, artist: artist,
                                         in: found.songs)
            } catch {
                return .retryLater   // network dead — keep it queued
            }
            if let hit = match, let token = hit.trackToken {
                cmd.trackToken = token
                songCache.ensureCached(
                    key: SongCache.key(forMusicId: hit.musicId,
                                       title: hit.title, artist: hit.artist),
                    remoteURL: nil, title: hit.title, artist: hit.artist,
                    musicId: hit.musicId, trackToken: token)
            } else {
                pendingCommands.removeFirst()
                pendingStore.save(pendingCommands)
                status = "Couldn't sync — could not find \"\(title)\" "
                    + "on Pandora. Play it once online to fix."
                return .sent
            }
        }
        do {
            try await send(cmd, via: client)
            pendingCommands.removeFirst()
            pendingStore.save(pendingCommands)
            afterSynced(cmd)
            if pendingCommands.isEmpty, !working {
                status = "All changes synced to Pandora."
            }
            return .sent
        } catch let err as PianoError {
            // Transient (dead/off network, Pandora maintenance, an
            // auth token that outlived the queue) → keep and retry.
            // Anything else is a server-side rejection the queue can't
            // fix by waiting → drop it with a status note.
            let transient: Bool
            switch err {
            case .network:
                transient = true
            case .badData:
                transient = false
            case .piano(let rc):
                transient = (rc == PIANO_RET_P_MAINTENANCE_MODE
                          || rc == PIANO_RET_P_INSUFFICIENT_CONNECTIVITY
                          || rc == PIANO_RET_P_READ_ONLY_MODE
                          || rc == PIANO_RET_P_INVALID_AUTH_TOKEN)
            }
            if transient { return .retryLater }
            pendingCommands.removeFirst()
            pendingStore.save(pendingCommands)
            status = "Sync failed: \(err.localizedDescription)"
            return .sent
        } catch {
            // URLSession-level error (no route, DNS, timeout): keep
            // the command and try again after the backoff.
            return .retryLater
        }
    }

    /// One queued command → Pandora. `quick: true` sends use a short
    /// single-attempt timeout so a dead network fails fast off the gate.
    /// Stations are re-looked-up by id (the C structs from enqueue time may
    /// be long gone); a station that no longer exists means the command's
    /// goal is already satisfied (deleted) or unreachable (dropped).
    private func send(_ cmd: QueuedCommand, via client: PianoClient) async throws {
        switch cmd.kind {
        case .love:
            try await client.rateSong(trackToken: cmd.trackToken,
                                      stationId: cmd.songStationId,
                                      rating: PIANO_RATE_LOVE, quick: true)
        case .ban:
            try await client.rateSong(trackToken: cmd.trackToken,
                                      stationId: cmd.songStationId,
                                      rating: PIANO_RATE_BAN, quick: true)
        case .tired:
            try await client.markTired(trackToken: cmd.trackToken,
                                       stationId: cmd.songStationId,
                                       quick: true)
        case .addSeed:
            guard let sid = cmd.stationId,
                  let station = client.station(id: sid),
                  let musicId = cmd.musicId else { return }
            try await client.addSeed(to: station, musicId: musicId,
                                     quick: true)
        case .rename:
            guard let sid = cmd.stationId,
                  let station = client.station(id: sid),
                  let name = cmd.newName else { return }
            try await client.renameStation(station, newName: name,
                                           quick: true)
        case .deleteStation:
            guard let sid = cmd.stationId,
                  let station = client.station(id: sid) else { return }
            try await client.deleteStation(station, quick: true)
        }
    }

    /// Local bookkeeping after a queued command reaches the server.
    private func afterSynced(_ cmd: QueuedCommand) {
        switch cmd.kind {
        case .love, .ban, .tired, .addSeed:
            break   // the local UI was already correct; nothing to refresh
        case .rename:
            if let sid = cmd.stationId { renames.removeValue(forKey: sid) }
            if let client { stations = client.stations() }
        case .deleteStation:
            if let sid = cmd.stationId { pendingDeletes.remove(sid) }
            guard let client else { return }
            // The core freed the deleted station — rebuild our wrappers
            // BEFORE anything can touch a stale Station pointer.
            stations = client.stations()
            if let id = selectedStationID,
               !stations.contains(where: { $0.stableId == id }) {
                selectedStationID = visibleStations.first?.stableId
            }
        }
    }

    // MARK: Playback speed (Windows parity: 0.5x-2.0x in 0.25 steps)

    func speedDown() {
        setPlaybackSpeed(player.playbackSpeed - Player.speedStep)
    }

    func speedUp() {
        setPlaybackSpeed(player.playbackSpeed + Player.speedStep)
    }

    private func setPlaybackSpeed(_ v: Float) {
        player.setPlaybackSpeed(v)
        status = String(format: "Playback speed: %.2fx", player.playbackSpeed)
    }

    // MARK: Song info

    func explainSong() {
        guard let client = client, let song = currentSong else {
            status = "Play a song first."
            return
        }
        run("Explaining") { [weak self] in
            guard let self else { return }
            let why = try await client.explain(song)
            self.status = why.isEmpty
                ? "No explanation available for this song."
                : why
        }
    }

    func toggleUpcoming() {
        showUpcoming.toggle()
    }

    // MARK: Station management

    /// The station a playlist was last fetched for. Lets us distinguish a
    /// real user switch from the initial selection after login, so the
    /// station picker's onChange doesn't trigger a redundant fetch.
    private var lastStationID: String?

    /// Record that the playlist now belongs to this station.
    private func markStationCurrent(_ station: Station) {
        lastStationID = station.stableId
    }

    /// Fired when the user switches stations in the picker: drop the
    /// previous station's queue and start a song from the new station.
    /// Without this, the current song + playback keep pointing at the
    /// old station's queue until the user taps Next. Requires that a
    /// station was already active (lastStationID set), so the initial
    /// auto-selection at login does NOT trigger a fetch — the app still
    /// waits for an explicit Play/Next there.
    func stationDidChange() {
        guard let station = selectedStation,
              let last = lastStationID,
              station.stableId != last else { return }
        playlist = []
        showUpcoming = false
        player.stop()
        media.clearNowPlaying()
        nextSong()
    }

    func startRename() {
        guard let station = selectedStation else {
            status = "Pick a station first."
            return
        }
        promptText = station.name ?? ""
        prompt = .rename
    }

    func confirmRename() {
        guard let station = selectedStation else { return }
        let name = promptText.trimmingCharacters(in: .whitespaces)
        prompt = nil
        guard !name.isEmpty else { return }
        // Show the new name immediately (display overlay — the C list is
        // updated when the queued rename confirms) and queue the command.
        let sid = station.stableId
        renames[sid] = name
        enqueue(.init(kind: .rename, stationId: sid, newName: name),
                "Station renamed — syncing when online.")
    }

    func deleteStation() {
        guard let station = selectedStation else { return }
        let sid = station.stableId
        // Reflect the deletion immediately: hide the station (the C struct
        // must stay alive until the queued delete confirms), stop anything
        // playing from it, and move the selection to another station.
        pendingDeletes.insert(sid)
        renames.removeValue(forKey: sid)
        playlist = []
        showUpcoming = false
        player.stop()
        media.clearNowPlaying()
        selectedStationID = stations
            .first { $0.stableId != sid && !pendingDeletes.contains($0.stableId) }?
            .stableId
        enqueue(.init(kind: .deleteStation, stationId: sid),
                "Station deleted — syncing when online.")
    }

    // MARK: Quick mix / station selection (issue #24)

    /// Stations eligible for the QuickMix include list (everything except
    /// the QuickMix station itself and anything already deleted locally).
    var stationSelectList: [Station] {
        stations.filter { !$0.isQuickMix && !pendingDeletes.contains($0.stableId) }
    }

    /// Open the "Select stations" sheet (issue #24). Tapping the button now
    /// shows a checkmark list instead of blindly toggling everything on/off —
    /// the old behavior sent an empty mix list to Pandora on the first tap
    /// (which it rejected with an unmapped error) and then always skipped the
    /// current song.
    func openStationSelect() {
        quickMixPicked = Set(
            stations.filter { $0.useQuickMix && !$0.isQuickMix }
                .map { $0.stableId })
        showStationSelect = true
    }

    /// Toggle a single station in/out of the QuickMix include set (sheet rows).
    func toggleQuickMixPick(_ stableId: String) {
        if quickMixPicked.contains(stableId) {
            quickMixPicked.remove(stableId)
        } else {
            quickMixPicked.insert(stableId)
        }
    }

    /// Apply the checked station set: register it with Pandora, then refresh
    /// the playlist only if the currently-playing song is NOT from one of the
    /// selected stations (per issue #24). An empty selection is rejected
    /// locally because it is the root of the first-tap error.
    func applyStationSelect() {
        let picked = quickMixPicked
        showStationSelect = false
        guard !picked.isEmpty else {
            status = "Select at least one station to include."
            return
        }
        guard let client = client else {
            status = "Log in first."
            return
        }
        let included: Set<String> = picked
        run("Select stations") { [weak self] in
            guard let self else { return }
            // Mirror the checkmark set onto the C core's useQuickMix flags so
            // setQuickMix() sends exactly the included non-QuickMix stations
            // (operating on the core's authoritative station list, as the old
            // toggle did — no Swift-held raw pointers).
            for s in self.stations where !s.isQuickMix {
                s.raw.pointee.useQuickMix = included.contains(s.stableId) ? 1 : 0
            }
            try await client.setQuickMix()
            self.status = "Stations updated: \(included.count) included."
            // Only skip to a new song if the current one is from a station the
            // user just excluded. If it's still included, keep playing it.
            let currentStationId = self.currentSong?.stationId
            let keepPlaying = currentStationId.map { included.contains($0) } ?? false
            if !keepPlaying, let st = self.selectedStation {
                let songs = try await client.getPlaylist(station: st)
                self.playlist = songs
                self.markStationCurrent(st)
                self.showUpcoming = false
                self.playIfAvailable()
            }
        }
    }

    // MARK: Volume

    func volumeDown() { player.nudgeVolume(-0.1) }
    func volumeUp()   { player.nudgeVolume(+0.1) }
    func volumeReset() {
        player.resetVolume()
        status = "Volume reset."
    }

    // MARK: Save song (download + transcode → share to Music/Files)

    /// Download the current song and transcode to .m4a, then present the
    /// system share sheet (Music and Files are both share targets).
    func saveSong() {
        guard let song = currentSong,
              let urlStr = song.audioUrl,
              let url = URL(string: urlStr) else {
            status = "No song to save."
            return
        }
        guard !working else { return }
        working = true
        isWorking = true
        status = "Saving song…"
        Task { [weak self] in
            do {
                let file = try await SongSaver.save(url: url,
                                                     title: song.title ?? "")
                self?.status = "Saved — choose where to put it."
                self?.shareItem = ShareItem(url: file)
            } catch {
                self?.status = "Save failed: \(error.localizedDescription)"
            }
            self?.isWorking = false
            self?.working = false
        }
    }

    // MARK: Search

    func doSearch() {
        guard let client = client, !searchText.isEmpty else { return }
        run("Searching") { [weak self] in
            guard let self else { return }
            self.searchResult = try await client.search(self.searchText)
        }
    }

    private func makeStation(musicToken: String, name: String) {
        guard let client = client, !musicToken.isEmpty else { return }
        run("Making station for \(name)") { [weak self] in
            guard let self else { return }
            try await client.createStation(musicToken: musicToken)
            try await client.getStations()
            self.stations = client.stations()
            if let newStation = self.stations.last {
                self.selectedStationID = newStation.stableId
            }
            // Start music from the new station — the user just created and
            // selected it, and nothing is playing yet (issue #4). The play
            // also records it as the most recently played station.
            try await self.autoPlayFirstSongIfNeeded()
            self.searchResult = nil
            self.status = "Station \"\(name)\" created."
        }
    }

    func makeStationFromArtist(_ artist: SearchArtist) {
        makeStation(musicToken: artist.musicId, name: artist.name)
    }

    func makeStationFromSong(_ song: SearchSong) {
        makeStation(musicToken: song.musicId, name: song.title)
    }

    /// Add a search result to the current station as a seed (driven by the
    /// "Add Music" sheet). Results carry a musicId usable as a seed directly.
    /// Optimistic: the add is queued and sent when the network allows.
    func addSeedFromMusicId(_ musicId: String) {
        guard let station = selectedStation, !musicId.isEmpty else { return }
        enqueue(.init(kind: .addSeed, stationId: station.stableId,
                      musicId: musicId),
                "Added to station — syncing when online.")
    }
}

// MARK: - Control button descriptor

private struct Control: Identifiable {
    enum Role { case normal, prominent, destructive, loved }
    let id: String
    let title: String
    let systemImage: String
    let role: Role
    let enabled: Bool
    /// When true, the tile renders the stock iOS output picker inline
    /// (speaker / headphones / Bluetooth / AirPlay) instead of an SF Symbol,
    /// and the picker button itself owns the tap.
    var isDevicePicker: Bool = false
    let action: () -> Void
}

// MARK: - View

struct ContentView: View {
    @StateObject private var model = AppModel()
    @FocusState private var focus: Field?

    private enum Field { case username, password }

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if !model.loggedIn {
                    loginView
                } else {
                    mainView
                }
            }
            .padding(.horizontal)
            .navigationTitle("pianobar")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
        // Rename prompt — opens keyboard + text box.
        .alert(
            "Rename station",
            isPresented: promptBinding
        ) {
            TextField(
                "new station name",
                text: $model.promptText
            )
            .autocorrectionDisabled()
            .autocapitalization(.none)
            Button("Cancel", role: .cancel) { model.prompt = nil }
            Button("OK") { model.confirmRename() }
                .disabled(model.promptText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .confirmationDialog(
            "Delete this station?",
            isPresented: $model.confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete station") {
                model.deleteStation()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var promptBinding: Binding<Bool> {
        Binding(
            get: { model.prompt != nil },
            set: { if !$0 { model.prompt = nil } }
        )
    }

    // MARK: Login

    private var loginView: some View {
        VStack(spacing: 14) {
            Spacer()
            TextField("username", text: $model.username)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .autocapitalization(.none)
                .focused($focus, equals: .username)
            SecureField("password", text: $model.password)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit { model.login() }
            Button("Log in", action: model.login)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isWorking || model.username.isEmpty)
            Text(model.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer()
        }
    }

    // MARK: Main (everything on one screen)

    // Issue #82: the control grid used to live INSIDE the ScrollView below, so
    // every tile was a UIScrollView subview. UIKit will not hand a touch to
    // scrolled content until it has ruled out a drag (delaysContentTouches),
    // which is exactly the report: tiles feel dead until scrolling settles,
    // and a tap with a few pixels of travel becomes a scroll and is lost.
    // The grid is therefore pinned BELOW the scroll view — no scroll view
    // ancestor, so touches go straight to the buttons and fire immediately.
    // Everything else keeps scrolling exactly as before (station bar, song
    // card, position line, upcoming list, status text).
    private var mainView: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    stationBar
                    currentSongCard
                    songMetaLine
                    if model.showUpcoming {
                        upcomingList
                    }
                    statusText
                }
                .padding(.vertical, 8)
            }
            // The grid keeps its own height (fixedSize) so the ScrollView is
            // the part that shrinks when space gets tight — the buttons are
            // never scrolled, clipped or pushed off screen.
            controlGrid
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
        .sheet(isPresented: $model.showAddSearch) {
            AddMusicSheet(model: model)
        }
        .sheet(isPresented: $model.showHelp) {
            HelpSheet()
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsSheet(model: model)
        }
        .sheet(isPresented: $model.showStationSelect) {
            StationSelectSheet(model: model)
        }
        .sheet(item: $model.shareItem) { ShareSheet(url: $0.url) }
        .toolbar {
            // Help lives in the top-left toolbar (was a grid tile) and uses
            // the same plain icon-button style as the sign-out button on the
            // right.
            ToolbarItem(placement: .topBarLeading) {
                Button { model.showHelp = true } label: {
                    Image(systemName: "questionmark.circle")
                }
            }
            ToolbarItem(placement: .topBarLeading) {
                // Cache & playback settings (gear, next to Help).
                Button { model.showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { model.refreshStations() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                Button { model.logout() } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .onAppear {
            if !model.loggedIn { focus = .username }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            // Coming back to the app while offline: retry the real login
            // (a success also re-arms the queued-command drain).
            if model.offlineMode { model.login() }
        }
    }

    private var stationBar: some View {
        HStack {
            Picker("Station", selection: Binding(
            get: { model.selectedStationID },
            set: { model.stationDidSelect($0) }
        )) {
                Text("—").tag(String?.none)
                // The pseudo-station: every cached song, shuffled, played
                // from device storage — works with no connection at all.
                Text("Offline Mix — " + String(model.cacheStats.count)
                        + (model.cacheStats.count == 1 ? " song" : " songs"))
                    .tag(Optional(AppModel.offlineMixID))
                if model.offlineMode {
                    // Names from the last online list (C structs are gone).
                    ForEach(model.offlineStations) { s in
                        Text(s.name).tag(Optional(s.id))
                    }
                } else {
                    ForEach(model.visibleStations) { s in
                        Text(model.displayName(for: s)).tag(Optional(s.stableId))
                    }
                }
            }
            .pickerStyle(.menu)
            // Switching stations must start a song from the NEW station —
            // otherwise the current-song card and playback keep pointing at
            // the previous station's queue until the user taps Next.
            .onChange(of: model.selectedStationID) { _ in
                model.stationDidChange()
            }
            if model.isMixSelected {
                Text("MIX")
                    .font(.caption2.bold())
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.green.opacity(0.15), in: Capsule())
            }
            if model.offlineMode {
                Text("OFFLINE")
                    .font(.caption2.bold())
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.15), in: Capsule())
            }
        }
    }

    /// The now-playing card. Issue #38: the card must NEVER change height —
    /// a long song/artist/album name used to wrap onto a new line and push
    /// the whole layout down. Two lines are reserved for each field via
    /// invisible placeholder text (so the reserved height tracks Dynamic
    /// Type instead of a hard-coded constant), and every visible line is
    /// capped at 2 lines with a trailing ellipsis. The empty state uses the
    /// same reservation so the first song can't shift anything either.
    private var currentSongCard: some View {
        ZStack(alignment: .topLeading) {
            // Invisible 2-line-per-field placeholders size the card to its
            // maximum; real content can only ever be shorter.
            VStack(alignment: .leading, spacing: 3) {
                reservedLine(.headline)
                reservedLine(.headline)
                reservedLine(.subheadline)
                reservedLine(.subheadline)
                reservedLine(.caption)
                reservedLine(.caption)
            }
            .opacity(0)
            .accessibilityHidden(true)

            if let song = model.currentSong {
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title ?? "(untitled)")
                        .font(.headline)
                        .lineLimit(2)
                    Text(song.artist ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let album = song.album {
                        Text(album)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                    }
                }
            } else {
                Text("No song yet — tap Next.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    /// One invisible placeholder line used to reserve card height.
    private func reservedLine(_ font: Font) -> some View {
        Text("Ag").font(font).lineLimit(1)
    }

    /// Terminal-style position line under the song card: elapsed / duration
    /// on the left, current playback speed on the right. Lives outside the
    /// card (the card's height is fixed, issue #38) in its own little box;
    /// it pushes the controls down a bit instead. TimelineView refreshes
    /// the elapsed time every second.
    private var songMetaLine: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HStack(spacing: 10) {
                Text(locationText)
                Spacer()
                if model.pendingCommandCount > 0 {
                    // Optimistic changes waiting for a connection.
                    Text("\(model.pendingCommandCount) queued")
                        .foregroundStyle(.tertiary)
                }
                Text(String(format: "%.2fx", model.player.playbackSpeed))
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    /// "m:ss / m:ss" like the terminal UI; falls back to just the elapsed
    /// time while the duration is still unknown.
    private var locationText: String {
        let elapsed = model.player.elapsed
        let duration = model.player.duration > 0
            ? model.player.duration
            : Double(model.currentSong?.length ?? 0)
        return duration > 0
            ? "\(Self.formatTime(elapsed)) / \(Self.formatTime(duration))"
            : Self.formatTime(elapsed)
    }

    private static func formatTime(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    /// The button area: 5 rows × 3 tiles, 62 pt minimum per tile + 10 pt
    /// spacing ≈ 350 pt tall. It is pinned outside the ScrollView (issue #82)
    /// so it can never scroll away a tap, which also means it has to fit on
    /// its own: on the smallest supported screen (375×667 → ~603 pt under the
    /// nav bar) it takes ~58 % and the information above it scrolls; on an
    /// iPhone 13 mini (375×812 → ~684 pt) content + grid ≈ 648 pt, so nothing
    /// scrolls at all. No button scaling needed at the default text size.
    private var controlGrid: some View {
        let hasSong = model.currentSong != nil
        let hasStation = model.selectedStation != nil || model.isMixSelected
        let hasUpcoming = model.upcoming.count > 0
        let controls: [Control] = [
            // Order per issue #41: Delete/Rename/Select Stations, Explain/
            // Upcoming/Add Music, Ban/Love/Tired, Save/Play/Next,
            // Device/Slower/Faster. (Help moved to the top-left toolbar.)
            .init(id: "delete", title: "Delete Station", systemImage: "trash",
                  role: .normal, enabled: hasStation,
                  action: { model.confirmDelete = true }),
            .init(id: "rename", title: "Rename Station", systemImage: "pencil",
                  role: .normal, enabled: hasStation, action: model.startRename),
            .init(id: "quickmix", title: "Select Stations", systemImage: "shuffle",
                  role: .normal,
                  enabled: hasStation && model.selectedStation?.isQuickMix == true,
                  action: model.openStationSelect),
            .init(id: "explain", title: "Explain", systemImage: "questionmark.circle",
                  role: .normal, enabled: hasSong, action: model.explainSong),
            .init(id: "upcoming", title: "Upcoming", systemImage: "list.bullet",
                  role: .normal, enabled: hasUpcoming,
                  action: model.toggleUpcoming),
            .init(id: "addseed", title: "Add Music", systemImage: "plus.circle",
                  role: .normal, enabled: hasStation,
                  action: { model.showAddSearch = true }),
            .init(id: "ban", title: "Ban", systemImage: "nosign",
                  role: .normal, enabled: hasSong,
                  action: model.banSong),
            .init(id: "love", title: model.isCurrentLoved ? "Loved" : "Love",
                  systemImage: "heart.fill",
                  role: model.isCurrentLoved ? .loved : .normal,
                  enabled: hasSong,
                  action: model.toggleLove),
            .init(id: "tired", title: "Tired", systemImage: "zzz",
                  role: .normal, enabled: hasSong,
                  action: model.markTired),
            .init(id: "save", title: "Save", systemImage: "square.and.arrow.down",
                  role: .normal,
                  enabled: hasSong && model.currentSong?.audioUrl != nil,
                  action: model.saveSong),
            .init(id: "playpause", title: model.player.isPlaying ? "Pause" : "Play",
                  systemImage: model.player.isPlaying ? "pause.fill" : "play.fill",
                  role: .prominent, enabled: !model.player.isPlaying || hasSong,
                  action: model.togglePlayback),
            .init(id: "next", title: "Next", systemImage: "forward.fill",
                  role: .normal, enabled: hasStation, action: model.nextSong),
            .init(id: "device", title: "Device", systemImage: "hifispeaker",
                  role: .normal, enabled: true, isDevicePicker: true,
                  action: {}),
            .init(id: "speeddown", title: "Slower", systemImage: "tortoise.fill",
                  role: .normal, enabled: true, action: model.speedDown),
            .init(id: "speedup", title: "Faster", systemImage: "hare.fill",
                  role: .normal, enabled: true, action: model.speedUp),
        ]

        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(controls) { c in
                if c.isDevicePicker {
                    // Native iOS output picker, inline on the main screen.
                    // No SwiftUI Button wrapper — that would swallow the tap.
                    // A VStack is a plain layout container, so the embedded
                    // route button (speaker icon) keeps its own hit-testing
                    // and opens the system sheet (speaker / headphones /
                    // Bluetooth / AirPlay) when tapped.
                    VStack(spacing: 6) {
                        DevicePickerButton()
                            .frame(width: 30, height: 30)
                        Text(c.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 62)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color(.separator).opacity(0.4),
                                          lineWidth: 1)
                    )
                    .disabled(model.isWorking)
                } else {
                    // Issue #75: the Next tile shows live next-song
                    // prefetch progress (border stroke + percent badge).
                    // The overlay never moves the glyph or the label.
                    let progress = c.id == "next"
                        ? model.player.prefetchProgress : nil
                    Button(action: c.action) {
                        ZStack(alignment: .topTrailing) {
                            VStack(spacing: 6) {
                                Image(systemName: c.systemImage)
                                    .font(.system(size: 20, weight: .semibold))
                                Text(c.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .frame(maxWidth: .infinity, minHeight: 62)
                            if let p = progress {
                                Text("\(Int((p * 100).rounded()))%")
                                    .font(.system(size: 11, weight: .bold)
                                        .monospacedDigit())
                                    .foregroundStyle(.green)
                                    .padding(.top, 6)
                                    .padding(.trailing, 8)
                            }
                        }
                    }
                    .buttonStyle(GridButtonStyle(role: c.role,
                                                 downloadProgress: progress))
                    .disabled(!c.enabled || model.isWorking)
                }
            }
        }
    }

    private var upcomingList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Up next")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(model.upcoming.prefix(4).enumerated()),
                    id: \.element.id) { i, song in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(i + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: 14, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title ?? "(untitled)")
                            .font(.footnote)
                        Text(song.artist ?? "")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var statusText: some View {
        let err = model.player.lastError
        Text(err ?? model.status)
            .font(.footnote)
            .foregroundStyle(err != nil ? Color.red : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
}

// MARK: - Add Music sheet

/// Search sheet presented by the "Add Music" button. Search for an artist or
/// song and tap a result to add it to the current station as a seed.
struct AddMusicSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("artist, song, or music token",
                              text: $model.searchText)
                        .autocorrectionDisabled()
                        .autocapitalization(.none)
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { model.doSearch() }
                    Button("Search") { model.doSearch() }
                        .buttonStyle(.bordered)
                        .disabled(model.searchText.isEmpty || model.isWorking)
                }

                if let result = model.searchResult {
                    if !result.artists.isEmpty {
                        Text("Artists — tap to add to station")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(result.artists) { a in
                            Button {
                                model.addSeedFromMusicId(a.musicId)
                                dismiss()
                            } label: {
                                Text(a.name)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if !result.songs.isEmpty {
                        Text("Songs — tap to add to station")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(result.songs) { s in
                            Button {
                                model.addSeedFromMusicId(s.musicId)
                                dismiss()
                            } label: {
                                Text("\(s.title) — \(s.artist)")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if result.isEmpty {
                        Text("No results.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Search for an artist or song to add to the current station.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Add Music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        model.searchResult = nil
                        model.searchText = ""
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }
}

// MARK: - Button styling

private struct GridButtonStyle: ButtonStyle {
    let role: Control.Role
    /// Next-song prefetch progress (issue #75): when non-nil the tile's
    /// border carries the progress stroke over its gray track.
    /// Nil = plain tile.
    var downloadProgress: Double? = nil

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .background(background, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(border, lineWidth: 1)
                if let p = downloadProgress {
                    BorderProgressRing(level: p)
                }
            }
            .opacity(configuration.isPressed ? 0.6 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.2), value: downloadProgress)
    }

    private var foreground: Color {
        switch role {
        case .prominent: return .white
        case .destructive: return .red
        case .loved: return .red
        case .normal: return .primary
        }
    }

    private var background: Color {
        switch role {
        case .prominent: return .accentColor
        case .destructive: return Color.red.opacity(0.1)
        case .loved: return Color.red.opacity(0.15)
        case .normal: return Color(.secondarySystemBackground)
        }
    }

    private var border: Color {
        switch role {
        case .prominent: return .clear
        case .destructive: return .red.opacity(0.35)
        case .loved: return .red.opacity(0.5)
        case .normal: return Color(.separator).opacity(0.4)
        }
    }
}

/// Issue #75 option B (border stroke, the owner's Nov 13 pick): progress
/// strokes the tile's rounded border clockwise from top-center over a
/// gray track — the full track is the 0% state, visible the moment a
/// download starts (per the sim-peri mockups). Overlay only: the glyph
/// and label never move.
private struct BorderProgressRing: View {
    var level: Double   // 0...1
    static let lineWidth: CGFloat = 3

    var body: some View {
        let ring = PeriRoundedRect(cornerRadius: 12)
            .inset(by: Self.lineWidth / 2 + 0.5)  // stroke inside the tile
        ZStack {
            ring.stroke(Color(.separator), lineWidth: Self.lineWidth)
            ring.trim(from: 0, to: min(max(level, 0), 1))
                .stroke(Color.green, lineWidth: Self.lineWidth)
        }
        .allowsHitTesting(false)
    }
}

/// Rounded-rect path that starts at the TOP CENTER and runs CLOCKWISE
/// (top → right → bottom → left), so `.trim(from: 0, to: progress)`
/// advances the border stroke the way the issue #75 mockups show it.
/// The stock `RoundedRectangle().trim` starts at the bottom-left instead
/// (mockup gotcha B); the corners are explicit cubics so no arc
/// direction flags are involved. Insettable so the stroke can sit
/// inside the tile bounds.
private struct PeriRoundedRect: InsettableShape {
    var cornerRadius: CGFloat = 12
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let c = min(max(cornerRadius - insetAmount, 0.5),
                    min(r.width, r.height) / 2)
        let k = 0.5522847498 * c   // quarter-circle cubic constant
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + c),
                control1: CGPoint(x: r.maxX - c + k, y: r.minY),
                control2: CGPoint(x: r.maxX, y: r.minY + c - k))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
        p.addCurve(to: CGPoint(x: r.maxX - c, y: r.maxY),
                control1: CGPoint(x: r.maxX, y: r.maxY - c + k),
                control2: CGPoint(x: r.maxX - c + k, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY))
        p.addCurve(to: CGPoint(x: r.minX, y: r.maxY - c),
                control1: CGPoint(x: r.minX + c - k, y: r.maxY),
                control2: CGPoint(x: r.minX, y: r.maxY - c + k))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
        p.addCurve(to: CGPoint(x: r.minX + c, y: r.minY),
                control1: CGPoint(x: r.minX, y: r.minY + c - k),
                control2: CGPoint(x: r.minX + c - k, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX, y: r.minY))
        return p
    }

    func inset(by amount: CGFloat) -> PeriRoundedRect {
        var s = self
        s.insetAmount += amount
        return s
    }
}

#Preview {
    ContentView()
}

// MARK: - Select stations sheet (QuickMix include list, issue #24)

/// Checkmark list of the stations to blend into a QuickMix. Tapping a row
/// toggles it in/out of the include set; "Apply" sends the selection to the
/// QuickMix station and, if the currently playing song is from a station that
/// is no longer included, skips to a new song (issue #24).
struct StationSelectSheet: View {
    @ObservedObject var model: AppModel

    /// Rows are the non-QuickMix stations (the sources to blend); the
    /// currently-selected QuickMix station is excluded by the model's
    /// `stationSelectList`.
    private var rows: [StationPickRow] {
        model.stationSelectList.map { s in
            StationPickRow(station: s,
                           picked: model.quickMixPicked.contains(s.stableId))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows) { row in
                        Button {
                            model.toggleQuickMixPick(row.station.stableId)
                        } label: {
                            HStack {
                                Text(model.displayName(for: row.station))
                                    .lineLimit(1)
                                Spacer()
                                if row.picked {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    Text("Stations to blend into QuickMix")
                } footer: {
                    Text("Songs only play from checked stations. Unchecked stations are excluded from the mix.")
                }

                Section {
                    Button {
                        model.applyStationSelect()
                    } label: {
                        HStack {
                            Spacer()
                            Text("Apply")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(model.quickMixPicked.isEmpty)
                }
            }
            .navigationTitle("Select Stations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.showStationSelect = false }
                }
            }
        }
    }
}

/// One row in the "Select Stations" list.
private struct StationPickRow: Identifiable {
    let station: Station
    let picked: Bool
    var id: String { station.stableId }
}

// MARK: - Offline station-list snapshot
//
// Station rows from the last ONLINE list, kept as plain data: the real
// Station values wrap C structs that die with the client, so with no
// network (or a failed auto-login) the station bar renders these names
// and the Offline Mix row instead of an empty list.

struct SavedStation: Codable, Identifiable, Equatable {
    let id: String
    let name: String
}

/// UserDefaults-backed snapshot store (same pattern as LastStationStore
/// and PendingCommandsStore; names are non-sensitive, no Keychain).
struct StationSnapshotStore {
    static let key = "cached-stations-v1"

    var defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [SavedStation] {
        guard let data = defaults.data(forKey: Self.key),
              let list = try? JSONDecoder().decode(
                    [SavedStation].self, from: data)
        else { return [] }
        return list
    }

    func save(_ list: [SavedStation]) {
        if list.isEmpty {
            defaults.removeObject(forKey: Self.key)
            return
        }
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}

// MARK: - Help sheet (what each button does)

/// One row in the help sheet: icon, name, one-sentence explanation.
private struct HelpEntry: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let detail: String
}

/// Large sheet opened from the Help button. Lists every other button in the
/// app (grid + toolbar), each with a one-sentence explanation.
struct HelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let entries: [HelpEntry] = [
        HelpEntry(id: "delete", title: "Delete Station", systemImage: "trash",
                  detail: "Removes the currently selected station from your list right away; it is deleted from your account (for good) when a connection is back."),
        HelpEntry(id: "rename", title: "Rename Station", systemImage: "pencil",
                  detail: "Renames the currently selected station right away; the change is queued and sent to Pandora when a connection is back."),
        HelpEntry(id: "offlinemix", title: "Offline Mix", systemImage: "shuffle.circle",
                  detail: "A station-list entry that shuffles every cached song and plays it straight from the device — works with no connection at all. Love, Ban and Tired work on its songs too, and sync to Pandora when the network returns."),
        HelpEntry(id: "quickmix", title: "Select Stations", systemImage: "shuffle",
                  detail: "On a QuickMix station, choose which of your stations to blend into the mix (checkmark list). Only skips to a new song if the current song is from an excluded station."),
        HelpEntry(id: "explain", title: "Explain", systemImage: "questionmark.circle",
                  detail: "Shows Pandora's reason for playing this song (which seed it came from)."),
        HelpEntry(id: "upcoming", title: "Upcoming", systemImage: "list.bullet",
                  detail: "Toggles the list of the next few songs in the queue."),
        HelpEntry(id: "addseed", title: "Add Music", systemImage: "plus.circle",
                  detail: "Opens a search where you can add an artist or song to the current station as a seed. The add is queued and sent when a connection is back."),
        HelpEntry(id: "ban", title: "Ban", systemImage: "nosign",
                  detail: "Stops this song and moves on to the next one immediately, no matter the network; removes it from the playback cache, and queues the ban to send to Pandora when a connection is back."),
        HelpEntry(id: "love", title: "Love", systemImage: "heart.fill",
                  detail: "Colors the heart instantly and tells Pandora you love this song so you'll hear more like it; tap again on the same song to clear the heart. Works offline — the love is queued and sent when a connection is back (even after a relaunch)."),
        HelpEntry(id: "tired", title: "Tired", systemImage: "zzz",
                  detail: "Moves on to the next song immediately; the tired-note is queued and sent to Pandora when a connection is back."),
        HelpEntry(id: "save", title: "Save", systemImage: "square.and.arrow.down",
                  detail: "Downloads the current song as an .m4a and lets you save it to Music or Files."),
        HelpEntry(id: "playpause", title: "Play / Pause", systemImage: "play.fill",
                  detail: "Starts or pauses the current song; if nothing is queued it fetches the next song from your station first."),
        HelpEntry(id: "next", title: "Next", systemImage: "forward.fill",
                  detail: "Skips ahead and starts the next song from the selected station."),
        HelpEntry(id: "device", title: "Device", systemImage: "hifispeaker",
                  detail: "Opens the system picker to choose where audio plays (speaker, headphones, Bluetooth, AirPlay)."),
        HelpEntry(id: "speeddown", title: "Slower", systemImage: "tortoise.fill",
                  detail: "Plays the music slower, in 0.25x steps down to 0.5x."),
        HelpEntry(id: "speedup", title: "Faster", systemImage: "hare.fill",
                  detail: "Plays the music faster, in 0.25x steps up to 2.0x. The speed is remembered between launches."),
        HelpEntry(id: "refresh", title: "Refresh", systemImage: "arrow.clockwise",
                  detail: "Re-loads your station list from your Pandora account (top-right toolbar)."),
        HelpEntry(id: "logout", title: "Log out", systemImage: "rectangle.portrait.and.arrow.right",
                  detail: "Ends the session and returns you to the login screen (top-right toolbar)."),
        HelpEntry(id: "settings", title: "Settings", systemImage: "gearshape",
                  detail: "Opens the settings sheet (top-left toolbar, next to Help) — the playback cache: size, which songs to save, and how full it is."),
    ]

    var body: some View {
        NavigationStack {
            List(entries) { e in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: e.systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 26)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.title)
                            .font(.subheadline.weight(.semibold))
                        Text(e.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("What each button does")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - Device picker (stock iOS output picker)

/// A saved song file, Identifiable for `.sheet(item:)`.
struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// A stock iOS route button (speaker icon). Tapping it opens the system
/// output picker (speaker / headphones / Bluetooth / AirPlay) — the same
/// picker the volume HUD shows in other apps. Rendered inline in the
/// Device tile on the main screen (no popup sheet).
struct DevicePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView()
        v.showsRouteButton = true   // includes AirPlay on modern iOS
        v.showsVolumeSlider = false
        v.frame = CGRect(x: 0, y: 0, width: 48, height: 48)
        return v
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - Share sheet (saved song → Music / Files / …)

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url],
                                 applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController,
                                context: Context) {}
}
