// While a lock is running, takes a screenshot of the main display every 15 seconds and saves it as JPEG.
// Layout: ~/Movies/FocusLock/YYYY-MM-DD_session-NN/HH-mm-ss.jpg (one folder per lock).
// Files older than 7 days are deleted.

import AppKit
import ScreenCaptureKit

enum RecSettings {
    static let outDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/FocusLock")
    static let interval: TimeInterval = 15     // 4 images per minute
    static let keepDays: Double = 7            // delete images older than this
    static let width = 1280                    // pixels; height follows the screen's aspect ratio
    static let jpegQuality = 0.6
}

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FocusLock.log")

func recLog(_ s: String) {
    let line = "\(Date()) [rec] \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if !FileManager.default.fileExists(atPath: logURL.path) {
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
    }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    }
}

final class Recorder {
    private var timer: Timer?
    private var busy = false
    private var lastError: String?
    private var savedCount = 0
    private var sessionDir: URL?

    private let dayFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()
    private let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH-mm-ss"; return f }()

    /// Next free folder for today: 2026-11-28_session-01, _session-02, …
    func newSessionDir() -> URL {
        let day = dayFormat.string(from: Date())
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: RecSettings.outDir.path)) ?? []
        let numbers = existing.compactMap { name -> Int? in
            guard name.hasPrefix(day + "_session-") else { return nil }
            return Int(name.dropFirst(day.count + "_session-".count))
        }
        let next = (numbers.max() ?? 0) + 1
        return RecSettings.outDir.appendingPathComponent(String(format: "%@_session-%02d", day, next))
    }

    /// Starts screenshots into `dir` (a resumed lock keeps its existing folder).
    func start(in dir: URL? = nil) {
        guard timer == nil else { return }
        sessionDir = dir ?? newSessionDir()
        savedCount = 0
        recLog("\(dir == nil ? "Lock started" : "Screenshots started"), saving to \(sessionDir!.path)")
        if !CGPreflightScreenCaptureAccess() {
            recLog("No Screen Recording permission yet — asking.")
            CGRequestScreenCaptureAccess()
        }
        let t = Timer(timeInterval: RecSettings.interval, repeats: true) { [weak self] _ in self?.capture() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        cleanupOld()
        capture()
    }

    /// Called after wake or a display change: take a fresh shot right away.
    func restart() { capture() }

    func stop(completion: @escaping () -> Void) {
        if timer != nil { recLog("Lock ended, \(savedCount) screenshots saved") }
        timer?.invalidate()
        timer = nil
        sessionDir = nil
        DispatchQueue.main.async { completion() }
    }

    private func capture() {
        guard timer != nil, !busy, CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        busy = true
        Task {
            defer { DispatchQueue.main.async { self.busy = false } }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                        ?? content.displays.first else { throw NSError(domain: "FocusLock", code: 1) }
                let cfg = SCStreamConfiguration()
                let scale = Double(RecSettings.width) / Double(display.width)
                cfg.width = RecSettings.width
                cfg.height = Int(Double(display.height) * scale) & ~1
                cfg.showsCursor = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
                if lastError != nil { recLog("Screenshots working again") }
                try await MainActor.run { try self.save(image) }
                lastError = nil
            } catch {
                let msg = error.localizedDescription
                if msg != lastError { recLog("Screenshot failed: \(msg)") }   // log each new error once
                lastError = msg
            }
        }
    }

    private func save(_ image: CGImage) throws {
        guard let dir = sessionDir else { return }   // lock ended while this shot was being taken
        let now = Date()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = NSBitmapImageRep(cgImage: image)
                .representation(using: .jpeg, properties: [.compressionFactor: RecSettings.jpegQuality])
        else { throw NSError(domain: "FocusLock", code: 2) }
        try data.write(to: dir.appendingPathComponent(timeFormat.string(from: now) + ".jpg"), options: .atomic)
        savedCount += 1
        if savedCount % 240 == 0 { cleanupOld() }   // about once an hour
    }

    private func cleanupOld() {
        let cutoff = Date().addingTimeInterval(-RecSettings.keepDays * 86400)
        let fm = FileManager.default
        guard let items = fm.enumerator(at: RecSettings.outDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let f as URL in items where ["jpg", "mp4"].contains(f.pathExtension) {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < cutoff {
                try? fm.removeItem(at: f)
            }
        }
        // Remove day folders that are now empty.
        for dir in (try? fm.contentsOfDirectory(at: RecSettings.outDir, includingPropertiesForKeys: nil)) ?? []
        where (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? fm.removeItem(at: dir)
        }
    }
}
