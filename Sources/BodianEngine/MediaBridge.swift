import BodianCore
import Darwin
import Foundation

final class MediaBridge {
    private static let queryTimeoutNs: UInt64 = 2_000_000_000

    let resources: URL
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var readBuffer = Data()

    struct Snapshot: Decodable {
        let title: String?
        let artist: String?
        let album: String?
        let duration: Double?
        let anchorElapsedTime: Double?
        let timestamp: Double?
        let playbackRate: Double?
        let playing: Bool?

        var track: Track {
            Track(title: Self.clean(title), artist: Self.clean(artist), album: Self.clean(album),
                  duration: duration ?? 0, anchorElapsedTime: anchorElapsedTime ?? 0,
                  timestamp: timestamp ?? 0, playbackRate: playbackRate ?? 0, playing: playing ?? false)
        }

        private static func clean(_ text: String?) -> String {
            String(String.UnicodeScalarView((text ?? "").unicodeScalars.filter {
                $0.properties.generalCategory != .format
            })).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    init(resources: URL) {
        self.resources = resources
    }

    deinit {
        stop()
    }

    func read() throws -> Snapshot? {
        try startIfNeeded()
        guard let stdinHandle, let stdoutHandle else {
            throw bridgeError(code: Int(EPIPE), message: "MediaRemote bridge is not running.")
        }
        do {
            try stdinHandle.write(contentsOf: Data([0x0A]))
        } catch {
            stop()
            throw error
        }

        let lineData = try readLine(from: stdoutHandle.fileDescriptor)
        return try JSONDecoder().decode(Snapshot?.self, from: lineData)
    }

    func stop() {
        try? stdinHandle?.close()
        stdinHandle = nil
        try? stdoutHandle?.close()
        stdoutHandle = nil
        readBuffer.removeAll(keepingCapacity: false)

        if let process {
            self.process = nil
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }
    }

    private func startIfNeeded() throws {
        if let process, process.isRunning, stdinHandle != nil, stdoutHandle != nil {
            return
        }
        stop()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [
            resources.appendingPathComponent("nowplaying.pl").path,
            resources.appendingPathComponent("libnowplaying.dylib").path,
            "--serve"
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        try process.run()

        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        let stdinHandle = stdinPipe.fileHandleForWriting
        _ = fcntl(stdinHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        self.process = process
        self.stdinHandle = stdinHandle
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.readBuffer.removeAll(keepingCapacity: true)
    }

    private func readLine(from fd: Int32) throws -> Data {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.queryTimeoutNs
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            if let newline = readBuffer.firstIndex(of: 0x0A) {
                let line = Data(readBuffer[..<newline])
                readBuffer.removeSubrange(...newline)
                return line
            }

            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                stop()
                throw bridgeError(code: Int(ETIMEDOUT), message: "MediaRemote bridge timed out.")
            }
            let remainingMs = Int32(min(Int64(Int32.max), Int64((deadline - now + 999_999) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                let code = Int(errno)
                stop()
                throw bridgeError(code: code, message: "MediaRemote bridge poll failed.")
            }
            if ready == 0 {
                stop()
                throw bridgeError(code: Int(ETIMEDOUT), message: "MediaRemote bridge timed out.")
            }

            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                let code = Int(errno)
                stop()
                throw bridgeError(code: code, message: "MediaRemote bridge read failed.")
            }
            if count == 0 {
                stop()
                throw bridgeError(code: Int(EPIPE), message: "MediaRemote bridge exited unexpectedly.")
            }
            readBuffer.append(contentsOf: chunk[..<count])
        }
    }

    private func bridgeError(code: Int, message: String) -> NSError {
        NSError(domain: "MediaRemote", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
