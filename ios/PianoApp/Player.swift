//
// Player.swift — audio playback of Pandora stream URLs via AVPlayer.
// (The original pianobar shells out to ffplay; on iOS we stream the
// song's audioUrl directly — both AAC+ and MP3, which AVPlayer handles.)
//
// Failures (ATS, expired CDN tokens, bad codec) are surfaced via `lastError`
// instead of dying silently.
//
// Copyright (c) 2025 Spencer Graffunder
// MIT licensed.
//

import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

/// Minimal AVPlayer wrapper with a small observable state.
/// NSObject-derived so it can act as its prefetch URLSession's delegate
/// (issue #75) — URLSession dispatches delegate callbacks via ObjC.
final class Player: NSObject, ObservableObject {
    @Published private(set) var isPlaying = false
    /// Set when the current item fails to load/play; cleared on a new play.
    @Published private(set) var lastError: String?
    /// Set when the current item reached its end. Cleared on a new play.
    /// Used to tell "resume a paused song" from "restart an ended one".
    @Published private(set) var itemFinished = false
    @Published var volume: Float = 0.8

    // MARK: Playback speed (matches the Windows build's playback_speed:
    // 0.5x-2.0x in 0.25 steps, default 1.0x, persisted across launches)

    static let speedMin: Float = 0.5
    static let speedMax: Float = 2.0
    static let speedStep: Float = 0.25
    private static let speedKey = "playbackSpeed"

    /// Current rate multiplier. AVPlayer plays audio at 0.5x-2.0x with
    /// pitch correction, which is exactly the Windows build's range.
    private(set) var playbackSpeed: Float

    private var player: AVPlayer?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?

    // MARK: Next-song prefetch (issue #39)

    /// The one song in the future we keep downloaded ("only 1", per the
    /// issue): its remote URL and the local file it was saved to.
    private var prefetched: (remote: URL, local: URL)?
    /// Remote URL of the download currently in flight (nil if none).
    private var prefetchingURL: URL?
    /// 0...1 download progress of the next-song prefetch, nil when no
    /// prefetch is in flight. Drives the Next-button progress ring
    /// (issue #75); published at ~5 updates/s from the download delegate.
    @Published private(set) var prefetchProgress: Double?
    /// Uptime of the last progress publish (throttle, issue #75).
    private var lastProgressPublish: Double = 0
    /// When the playing item came from a prefetched local file, its file
    /// URL plus the remote one — a failed open falls back to streaming
    /// (issue #49).
    private var prefetchFallback: (local: URL, remote: URL)?
    private var prefetchTask: URLSessionDownloadTask?
    /// Session for the prefetch download. Ephemeral: nothing should be
    /// cached on disk beyond the single song file itself. Delegate-style
    /// (issue #75): the didWriteData callbacks drive the Next-button
    /// progress ring. All delegate callbacks run on the main queue, so the
    /// published progress needs no extra hop. URLSession retains its
    /// delegate — fine here, AppModel owns exactly one Player for the
    /// whole app lifetime.
    private lazy var prefetchSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: self,
                          delegateQueue: .main)
    }()

    /// Directory for the prefetched song file (Caches — iOS may purge it,
    /// which is fine: a missing file just falls back to streaming).
    private var prefetchDir: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                             in: .userDomainMask)[0]
        return caches.appendingPathComponent("NextSongPrefetch",
                                             isDirectory: true)
    }

    /// Invoked on the main thread when the current item finishes playing
    /// naturally (end of stream). The owning model (AppModel) sets this to
    /// fetch and start the next song (issue #16). Nil if no one is watching.
    var onSongFinished: (() -> Void)?

    /// Invoked when the current item fails terminally (load error: a 403
    /// from an expired or rejected Pandora stream URL, ATS, bad codec).
    /// The owning model skips to the next song instead of letting the
    /// station go dead — the upstream pianobar C core treats a failed
    /// audio URL the same way (SOFTFAIL, next song, up to maxRetry).
    /// Nil if no one is watching.
    var onPlaybackFailed: (() -> Void)?

    override init() {
        // Restore the saved playback speed (Windows parity: playback_speed
        // in the config). Clamp in case the stored value is out of range.
        // (Stored properties must be initialized before super.init().)
        let saved = UserDefaults.standard.object(forKey: Self.speedKey)
            as? Float ?? 1.0
        playbackSpeed = min(max(saved, Self.speedMin), Self.speedMax)
        super.init()
        try? AVAudioSession.sharedInstance()
            .setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        // Prefetched files are only useful within a session; drop any
        // leftovers from a previous launch.
        try? FileManager.default.removeItem(at: prefetchDir)
        // Issue #75 screenshot hook: launching the app with
        // `--demoPrefetchProgress 0.47` renders the Next tile's progress
        // ring at a fixed level with no real download in flight — used
        // for simulator evidence without a Pandora login.
        if let raw = UserDefaults.standard.object(
                forKey: "demoPrefetchProgress"),
           let level = Double("\(raw)".replacingOccurrences(of: "\"",
                                                           with: "")),
           (0...1).contains(level) {
            prefetchProgress = level
        }
    }

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    /// Watch an item for load failures and end-of-stream.
    private func observe(_ item: AVPlayerItem) {
        // KVO on status catches load failures (e.g. NSURLErrorDomain -1022
        // "App Transport Security requires a secure connection", 403 from an
        // expired CDN token, unsupported codec).
        statusObservation = item.observe(\.status, options: [.new]) {
            [weak self] it, _ in
            guard let self else { return }
            if it.status == .failed {
                // A prefetched download that won't open locally is retried
                // once straight from the network before giving up (issue
                // #49) — the download itself may be subtly broken even
                // though the URL streams fine.
                if let fb = self.prefetchFallback,
                   (it.asset as? AVURLAsset)?.url == fb.local {
                    self.prefetchFallback = nil
                    self.play(url: fb.remote)
                    return
                }
                let err = it.error
                self.lastError = "Playback failed: " +
                    (err?.localizedDescription ?? "unknown error")
                self.isPlaying = false
                // Hand the terminal failure to the owner: AppModel skips
                // to the next song instead of stopping the station (see
                // onPlaybackFailed).
                self.onPlaybackFailed?()
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            self?.isPlaying = false
            // The song finished: mark it so we don't "resume" it (issue #27),
            // then let the owner advance to the next one (issue #16 —
            // previously playback just stopped here).
            self?.itemFinished = true
            self?.onSongFinished?()
        }
    }

    func play(url: URL) {
        // Use the prefetched download when we have one for this URL
        // (issue #39): no network round trip, the song starts instantly.
        // Must run before stop(), which tears the prefetch down with the
        // rest of the player state.
        var source = url
        if let local = consumePrefetch(for: url) {
            source = local
            // Remember the remote URL so a failed open can fall back to
            // streaming (issue #49).
            prefetchFallback = (local: local, remote: url)
        } else {
            prefetchFallback = nil
        }
        stop()
        try? AVAudioSession.sharedInstance()
            .setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(url: source)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.volume = volume
        player = newPlayer
        observe(item)
        lastError = nil
        itemFinished = false
        newPlayer.play()
        if playbackSpeed != 1.0 {
            // AVPlayer.play() always starts at 1.0; re-apply the speed.
            newPlayer.rate = playbackSpeed
        }
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func stop() {
        player?.pause()
        player = nil
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        isPlaying = false
        // The item the error (if any) belonged to is torn down — a stale
        // red error would otherwise outlive the failed song and hide the
        // model's own status message.
        lastError = nil
        // Whatever was queued in the future is no longer wanted (new song
        // starting, station switch, logout) — drop the download and file.
        cancelPrefetch()
        // Release the audio session so other apps can play (the
        // system re-activates it on the next play()).
        try? AVAudioSession.sharedInstance().setActive(false,
            options: .notifyOthersOnDeactivation)
    }

    // MARK: Prefetch

    /// Download the next song's audio in the background so that switching
    /// to it is instant even on a bad network (issue #39). Only one song
    /// is kept ahead: a new prefetch replaces the previous one. Failures
    /// are silent — play(url:) falls back to streaming the remote URL.
    func prefetch(url: URL) {
        // Already have this song (downloaded or downloading) — nothing to do.
        guard prefetched?.remote != url, prefetchingURL != url else { return }
        cancelPrefetch()
        try? FileManager.default.createDirectory(at: prefetchDir,
                                                withIntermediateDirectories: true)
        prefetchingURL = url
        lastProgressPublish = 0
        prefetchProgress = 0   // issue #75: the track renders at 0% up front
        let task = prefetchSession.downloadTask(with: url)
        prefetchTask = task
        task.resume()
    }

    /// Publish next-song prefetch progress (issue #75), throttled to about
    /// five UI updates a second; the final 100% always lands.
    private func publishPrefetchProgress(_ raw: Double) {
        let p = min(max(raw, 0), 1)
        let now = ProcessInfo.processInfo.systemUptime
        if p >= 1 || now - lastProgressPublish >= 0.2 {
            lastProgressPublish = now
            prefetchProgress = p
        }
    }

    /// File extension for a prefetched download: the remote URL's own
    /// extension, else one derived from the response's MIME type. Nil when
    /// neither yields one — an extensionless local file can't be opened by
    /// AVPlayer (issue #49), so the prefetch is better skipped.
    private static func mediaExtension(for url: URL,
                                       mimeType: String?) -> String? {
        let ext = url.pathExtension
        if !ext.isEmpty { return ext }
        if let mime = mimeType,
           let uttype = UTType(mimeType: mime),
           let preferred = uttype.preferredFilenameExtension {
            return preferred
        }
        return nil
    }

    /// Drop the current prefetch (if any): cancel an in-flight download
    /// and delete the downloaded file. Also hides the Next-button progress
    /// ring (issue #75) — the overlay only exists while a download runs.
    func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchingURL = nil
        prefetchProgress = nil
        if let p = prefetched {
            try? FileManager.default.removeItem(at: p.local)
        }
        prefetched = nil
    }

    /// If `url` matches the prefetched song, hand back its local file URL
    /// (clearing the entry — the file is now the playing item). Otherwise
    /// nil: play from the network as before.
    private func consumePrefetch(for url: URL) -> URL? {
        guard let p = prefetched, p.remote == url,
              FileManager.default.fileExists(atPath: p.local.path)
        else { return nil }
        prefetched = nil
        return p.local
    }

    // MARK: Prefetch download delegate (issue #75)
    //
    // Byte progress for the Next-button progress ring: URLSession calls
    // these on the main queue (the session's delegateQueue), so the
    // published property needs no extra dispatch. A callback from a
    // superseded/cancelled task fails its URL check and is ignored,
    // matching the old completion handler's stale-result guard.

    func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard downloadTask.originalRequest?.url == prefetchingURL,
              totalBytesExpectedToWrite > 0 else { return }
        publishPrefetchProgress(Double(totalBytesWritten) /
                                Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The temp file is deleted the moment this callback returns —
        // the move below is the only chance to keep it.
        guard let remote = downloadTask.originalRequest?.url,
              remote == prefetchingURL else { return }
        let http = downloadTask.response as? HTTPURLResponse
        if let status = http?.statusCode, status != 200 {
            try? FileManager.default.removeItem(at: location)
            return
        }
        // The destination name must carry a media file extension:
        // AVURLAsset picks the format from the extension for local
        // files, and an extensionless name fails to open ("Cannot
        // open", issue #49). Derive it from the remote URL, falling
        // back to the response's content type; without either, skip
        // the prefetch and let play(url:) stream instead.
        guard let ext = Self.mediaExtension(for: remote,
                                            mimeType: http?.mimeType)
        else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        let dest = prefetchDir.appendingPathComponent(
            UUID().uuidString + "." + ext)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: location)
            return
        }
        prefetched = (remote: remote, local: dest)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let url = task.originalRequest?.url,
              url == prefetchingURL else { return }
        prefetchingURL = nil
        prefetchTask = nil
        prefetchProgress = nil   // download over — plain Next tile again
        if error != nil, let p = prefetched, p.remote == url {
            // Body arrived but the transfer ended badly — don't trust it.
            try? FileManager.default.removeItem(at: p.local)
            prefetched = nil
        }
    }

    // MARK: Now Playing support

    /// Elapsed playback time of the current item (0 if none/unknown).
    var elapsed: Double {
        let t = player?.currentTime() ?? .zero
        let s = t.seconds
        return s.isFinite ? max(0, s) : 0
    }

    /// Duration of the current item (0 if not yet known).
    var duration: Double {
        guard let d = player?.currentItem?.duration, d.seconds.isFinite,
              d.seconds > 0 else { return 0 }
        return d.seconds
    }

    /// True only when AVPlayer is *actually* producing audio right now
    /// (not just when we asked it to). Drives the Now Playing transport
    /// icon: publishing `playbackRate` from intent instead of reality is
    /// what made the Control Center icon flicker while the stream buffered.
    var isActivelyPlaying: Bool {
        player?.timeControlStatus == .playing
    }

    /// A song is loaded that can be resumed (not yet finished, and we
    /// haven't torn the player down). Lets the model resume from a
    /// lock-screen/Control-Center Play instead of restarting from 0:00.
    var canResume: Bool {
        guard let p = player, !itemFinished else { return false }
        return p.currentItem != nil
    }

    /// Resume the current item (used by media-session auto-resume).
    func resume() {
        guard let player else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        if playbackSpeed != 1.0 {
            player.rate = playbackSpeed
        }
        isPlaying = true
    }

    /// `PlayerLike` conformance: (re)start the current item.
    func play() {
        resume()
    }

    // MARK: Volume

    func setVolume(_ v: Float) {
        volume = min(max(0, v), 1)
        player?.volume = volume
    }

    func nudgeVolume(_ delta: Float) {
        setVolume(volume + delta)
    }

    // MARK: Playback speed

    /// Set the rate multiplier (clamped to 0.5x-2.0x like the Windows
    /// build), persist it, and apply it to the player if something is
    /// loaded. Only applied while actually playing — setting `rate` on a
    /// paused AVPlayer *starts* it, which would surprise a paused user.
    func setPlaybackSpeed(_ v: Float) {
        playbackSpeed = min(max(v, Self.speedMin), Self.speedMax)
        UserDefaults.standard.set(playbackSpeed, forKey: Self.speedKey)
        if let player, isPlaying {
            player.rate = playbackSpeed
        }
    }

    func resetVolume() {
        setVolume(0.8)
    }
}

// The URLSession prefetch delegate methods (issue #75) live in the class
// above; the protocol conformance is declared here. NSObject inheritance
// gives them the ObjC entry points URLSession dispatches through.
extension Player: URLSessionDataDelegate {}
