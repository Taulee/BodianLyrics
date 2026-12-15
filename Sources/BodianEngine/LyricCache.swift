import BodianCore
import Darwin
import Foundation

final class LyricCache {
    private struct SourceMeta: Equatable {
        let seconds: Int
        let nanos: Int
        let size: Int64
    }

    private let source: URL
    private let destination: URL
    private let queue = DispatchQueue(label: "BodianLyrics.cache")
    private var watcher: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    private var currentTimerIntervalSeconds: Int?
    private var active = false
    private var known: [String: SourceMeta] = [:]

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    deinit {
        watcher?.cancel()
        timer?.cancel()
    }

    func start() {
        queue.async { [self] in
            self.scan()
        }
    }

    func setActive(_ isActive: Bool) {
        queue.async { [self] in
            guard active != isActive else { return }
            active = isActive
            if isActive {
                scan()
            } else {
                timer?.cancel()
                timer = nil
                currentTimerIntervalSeconds = nil
            }
        }
    }

    private func watch() {
        let descriptor = open(source.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            updateTimerSchedule()
            return
        }
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                              eventMask: [.write, .delete, .rename], queue: queue)
        watch.setEventHandler { [weak self] in
            guard let self, let watcher else { return }
            if !watcher.data.intersection([.delete, .rename]).isEmpty {
                watcher.cancel()
                self.watcher = nil
            }
            scan()
        }
        watch.setCancelHandler { close(descriptor) }
        watcher = watch
        watch.resume()
        updateTimerSchedule()
    }

    private func updateTimerSchedule() {
        guard active else {
            timer?.cancel()
            timer = nil
            currentTimerIntervalSeconds = nil
            return
        }
        let intervalSeconds = watcher != nil ? 15 : 5
        let leewaySeconds = watcher != nil ? 3 : 1
        guard currentTimerIntervalSeconds != intervalSeconds || timer == nil else { return }
        currentTimerIntervalSeconds = intervalSeconds

        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.scan() }
            timer = source
            source.schedule(deadline: .now() + .seconds(intervalSeconds),
                            repeating: .seconds(intervalSeconds),
                            leeway: .seconds(leewaySeconds))
            source.resume()
        } else {
            timer?.schedule(deadline: .now() + .seconds(intervalSeconds),
                            repeating: .seconds(intervalSeconds),
                            leeway: .seconds(leewaySeconds))
        }
    }

    private func scan() {
        if watcher == nil { watch() } else { updateTimerSchedule() }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            var seenIDs = Set<String>()
            for file in files where file.pathExtension == "lrc" {
                let id = file.deletingPathExtension().lastPathComponent
                guard Int64(id) != nil, !file.hasDirectoryPath else { continue }
                seenIDs.insert(id)
                do {
                    try refresh(file, destination.appendingPathComponent(id + ".json"), id: id)
                } catch {
                    NSLog("Lyric cache %@: %@", file.lastPathComponent, error.localizedDescription)
                }
            }
            if known.count > seenIDs.count {
                known = known.filter { seenIDs.contains($0.key) }
            }
        } catch CocoaError.fileReadNoSuchFile {
            // 波点尚未写入歌词时，缓存目录可能还不存在。
        } catch {
            NSLog("Lyric cache: %@", error.localizedDescription)
        }
    }

    private func refresh(_ file: URL, _ output: URL, id: String) throws {
        var info = stat()
        guard stat(file.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let meta = SourceMeta(seconds: info.st_mtimespec.tv_sec,
                              nanos: info.st_mtimespec.tv_nsec,
                              size: info.st_size)
        if known[id] == meta, access(output.path, F_OK) == 0 {
            return
        }

        let whole = Date(timeIntervalSince1970: Double(meta.seconds)).formatted(.iso8601)
        let fraction = String(format: "%09d", Int32(meta.nanos))
        let trimmed = String(fraction.reversed().drop(while: { $0 == "0" }).reversed())
        let modified = trimmed.isEmpty ? whole : String(whole.dropLast()) + "." + trimmed + "Z"
        do {
            let old = try JSONDecoder().decode(ParsedLyrics.self, from: Data(contentsOf: output))
            if old.size == meta.size, old.modified == modified {
                known[id] = meta
                return
            }
        } catch CocoaError.fileReadNoSuchFile {
            // 第一次解析这个歌曲 ID。
        } catch is DecodingError {
            // 缓存不可读时用源歌词重建。
        }
        let raw = try Data(contentsOf: file)
        let parsed = ParsedLyrics(modified: modified, size: meta.size,
                                  lines: LRCX.parse(String(decoding: raw, as: UTF8.self)))
        try JSONEncoder().encode(parsed).write(to: output, options: .atomic)
        known[id] = meta
    }
}
