import AppKit
import BodianCore
import Foundation

final class Engine {
    private static let playerBundle = "cn.wenyu.bodian.bodianPc"
    private static let lyricsBundle = "me.taulee.bodianlyrics"
    private let workspace = NSWorkspace.shared
    private let queue = DispatchQueue(label: "BodianLyrics.playback")
    private let app: URL
    private let library: BodianLibrary
    private let cache: LyricCache
    private let media: MediaBridge
    private var observation: NSKeyValueObservation?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var currentPollIntervalMs: Int?
    private var displayAsleep = false
    private var pid: pid_t?
    private var previousTrack: Track?
    private var songID = ""
    private var lastLibraryStamp: Date?
    private var lastLibraryCheckedAt = Date.distantPast
    private var lastState: Playback?
    private var lastWriteAt = Date.distantPast

    init() throws {
        let contents = Bundle.main.executableURL!.deletingLastPathComponent().deletingLastPathComponent()
        app = contents.deletingLastPathComponent()
        media = MediaBridge(resources: contents.appendingPathComponent("Resources"))
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/\(Self.playerBundle)", isDirectory: true)
        library = BodianLibrary(database: directory.appendingPathComponent("database/songDB.db"))
        cache = LyricCache(source: directory.appendingPathComponent("cache/lyric", isDirectory: true),
                           destination: BodianFiles.parsed)
        try FileManager.default.createDirectory(at: BodianFiles.parsed, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit {
        timer?.cancel()
        let center = workspace.notificationCenter
        for observer in workspaceObservers { center.removeObserver(observer) }
    }

    func start() {
        cache.start()
        let center = workspace.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.displayAsleep = true
                self.updatePollSchedule()
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.displayAsleep = false
                guard self.pid != nil else { return }
                self.updatePollSchedule()
                self.poll()
            }
        })
        observation = workspace.observe(\.runningApplications, options: [.initial, .new]) { [weak self] workspace, _ in
            let pid = workspace.runningApplications.first { $0.bundleIdentifier == Self.playerBundle }?.processIdentifier
            self?.queue.async { [weak self] in self?.playerChanged(pid) }
        }
    }

    private func playerChanged(_ next: pid_t?) {
        guard next != pid || lastState == nil else { return }
        timer?.cancel()
        timer = nil
        currentPollIntervalMs = nil
        pid = next
        previousTrack = nil
        songID = ""
        lastLibraryStamp = nil
        lastLibraryCheckedAt = .distantPast
        guard next != nil else {
            media.stop()
            cache.setActive(false)
            write(Playback(running: false, track: nil, id: ""))
            return
        }
        cache.setActive(true)
        if followsPlayer() {
            DispatchQueue.main.async {
                guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.lyricsBundle).isEmpty else { return }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                self.workspace.openApplication(at: self.app, configuration: configuration) { _, error in
                    if let error { NSLog("Open Bodian Lyrics: %@", error.localizedDescription) }
                }
            }
        }
        updatePollSchedule()
        poll()
    }

    private func updatePollSchedule() {
        guard pid != nil else {
            timer?.cancel()
            timer = nil
            currentPollIntervalMs = nil
            return
        }
        let intervalMs: Int
        let leewayMs: Int
        if displayAsleep {
            intervalMs = 5_000
            leewayMs = 500
        } else if previousTrack?.playing == true {
            intervalMs = 750
            leewayMs = 100
        } else {
            intervalMs = 1_500
            leewayMs = 250
        }
        guard currentPollIntervalMs != intervalMs || timer == nil else { return }
        currentPollIntervalMs = intervalMs

        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.poll() }
            timer = source
            source.schedule(deadline: .now() + .milliseconds(intervalMs),
                            repeating: .milliseconds(intervalMs),
                            leeway: .milliseconds(leewayMs))
            source.resume()
        } else {
            timer?.schedule(deadline: .now() + .milliseconds(intervalMs),
                            repeating: .milliseconds(intervalMs),
                            leeway: .milliseconds(leewayMs))
        }
    }

    private func followsPlayer() -> Bool {
        do {
            return try String(contentsOf: BodianFiles.followLaunch, encoding: .utf8) == "true"
        } catch CocoaError.fileReadNoSuchFile {
            return true
        } catch {
            NSLog("Follow launch: %@", error.localizedDescription)
            return false
        }
    }

    private func poll() {
        var current: Track?
        do {
            current = try media.read()?.track
        } catch {
            NSLog("Now playing: %@", error.localizedDescription)
        }
        guard let track = current, !track.title.isEmpty else {
            previousTrack = nil
            songID = ""
            write(Playback(running: true, track: nil, id: ""))
            updatePollSchedule()
            return
        }
        let songChanged = !track.matchesSong(previousTrack)
        let now = Date()
        let shouldLookupSongID: Bool
        if songChanged {
            shouldLookupSongID = true
        } else if songID.isEmpty {
            let stamp = library.modificationStamp()
            shouldLookupSongID = stamp != lastLibraryStamp || now.timeIntervalSince(lastLibraryCheckedAt) >= 5
        } else {
            shouldLookupSongID = false
        }
        if shouldLookupSongID {
            lastLibraryStamp = library.modificationStamp()
            lastLibraryCheckedAt = now
            do {
                songID = try library.songID(for: track)
            } catch {
                songID = ""
                NSLog("Song history: %@", error.localizedDescription)
            }
        }
        previousTrack = track
        write(Playback(running: true, track: track, id: songID))
        updatePollSchedule()
    }

    private func write(_ state: Playback) {
        let now = Date()
        if let lastState, !state.shouldPublish(after: lastState, writtenAt: lastWriteAt, now: now) { return }
        do {
            try JSONEncoder().encode(state).write(to: BodianFiles.playback, options: .atomic)
            lastState = state
            lastWriteAt = now
        } catch {
            NSLog("Playback state: %@", error.localizedDescription)
        }
    }
}

do {
    let engine = try Engine()
    engine.start()
    withExtendedLifetime(engine) { RunLoop.main.run() }
} catch {
    NSLog("Bodian Lyrics engine: %@", error.localizedDescription)
    exit(EXIT_FAILURE)
}
