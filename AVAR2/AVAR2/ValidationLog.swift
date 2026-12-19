//
//  ValidationLog.swift
//  AVAR2
//
//  Machine-readable timing log for the TRL 4 lab validation (Startup CTCI 2027).
//
//  Off unless the app is launched with `-AVARValidationLog YES`. When off, every call returns
//  immediately and nothing is written. When on, each event is one JSON line in
//  `Documents/validation/<run_id>.jsonl`:
//
//      {"event":"scene.built","run_id":"…","seq":12,"t_mono_ns":…,"t_wall":"…","req_id":"a1-003",…}
//
//  `t_mono_ns` is a monotonic clock (DispatchTime, nanoseconds since boot). Latencies are always
//  differences of `t_mono_ns` taken on the same device, so the Mac and headset clocks never need
//  to agree.
//
//  Launch arguments (they land in UserDefaults' argument domain):
//    -AVARValidationLog YES       turn the log on
//    -AVARValidationRunId <id>    name the run (default: launch timestamp)
//    -AVARAutostartHTTP YES       start the HTTP server without tapping (see PlatformApp)
//
//  Request correlation: clients send `X-AVAR-Req-Id`. The server tags its events with it, and
//  hands it to the scene by diagram `id` (the JSON root id). A diagram without an id is matched
//  first-in, first-out, which is exact for sequential sends and approximate for concurrent ones.
//

import Foundation
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif

final class ValidationLog: @unchecked Sendable {
    static let shared = ValidationLog()

    let isEnabled: Bool
    let runId: String

    private let queue = DispatchQueue(label: "ValidationLog", qos: .utility)
    private let lock = NSLock()
    private var handle: FileHandle?
    private var seq = 0
    private var reqByDiagramId: [Int: String] = [:]
    private var reqWithoutId: [String] = []
    private var memoryTimer: DispatchSourceTimer?
    private var frameSampler: FrameSampler?
    private var started = false

    private static let wallFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: "AVARValidationLog")
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "")
        runId = defaults.string(forKey: "AVARValidationRunId") ?? stamp
        guard isEnabled else { return }

        do {
            let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let dir = docs.appendingPathComponent("validation", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("\(runId).jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        } catch {
            print("ValidationLog: cannot open log file: \(error)")
        }
    }

    /// Call once at launch. Writes the run header and starts the periodic samplers.
    func start() {
        guard isEnabled else { return }
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        var fields: [String: Any] = [
            "app_version": info["CFBundleShortVersionString"] as? String ?? "",
            "app_build": info["CFBundleVersion"] as? String ?? "",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "arguments": ProcessInfo.processInfo.arguments.dropFirst().joined(separator: " "),
        ]
        #if targetEnvironment(simulator)
        fields["environment"] = "simulator"
        #else
        fields["environment"] = "device"
        #endif
        #if canImport(UIKit)
        fields["device_model"] = UIDevice.current.model
        #endif
        event("run.start", fields)
        startMemorySampler()
        DispatchQueue.main.async { self.frameSampler = FrameSampler(log: self) }
    }

    /// Append one event. Safe from any thread.
    func event(_ name: String, _ fields: [String: Any] = [:]) {
        guard isEnabled else { return }
        let mono = DispatchTime.now().uptimeNanoseconds
        let wall = Date()
        queue.async {
            self.seq += 1
            var record = fields
            record["event"] = name
            record["run_id"] = self.runId
            record["seq"] = self.seq
            record["t_mono_ns"] = mono
            record["t_wall"] = Self.wallFormatter.string(from: wall)
            guard JSONSerialization.isValidJSONObject(record),
                  var line = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            else { return }
            line.append(0x0A)
            self.handle?.write(line)
        }
    }

    // MARK: Request correlation

    /// Server side: a decoded diagram is about to be handed to the scene.
    func expect(diagramId: Int?, reqId: String) {
        guard isEnabled else { return }
        lock.lock(); defer { lock.unlock() }
        if let diagramId { reqByDiagramId[diagramId] = reqId } else { reqWithoutId.append(reqId) }
    }

    /// Scene side: claim the request id for a diagram loaded from an HTTP upload.
    func take(diagramId: Int?, filename: String) -> String? {
        guard isEnabled, filename.hasPrefix("http_diagram") else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let diagramId, let req = reqByDiagramId.removeValue(forKey: diagramId) { return req }
        return reqWithoutId.isEmpty ? nil : reqWithoutId.removeFirst()
    }

    // MARK: Samplers

    private func startMemorySampler() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, let bytes = Self.physicalFootprint() else { return }
            self.event("mem.sample", ["phys_footprint_bytes": bytes])
        }
        timer.resume()
        memoryTimer = timer
    }

    private static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Counts main-thread display-link callbacks and logs one `fps.sample` per second.
    /// This is the app's own frame cadence, a proxy for rendering rate: RealityKit renders in the
    /// system compositor, so B1 should cross-check it with Instruments (RealityKit Trace).
    private final class FrameSampler: NSObject {
        private weak var log: ValidationLog?
        private var link: CADisplayLink?
        private var windowStart: CFTimeInterval = 0
        private var frames = 0
        private var maxGap: CFTimeInterval = 0
        private var last: CFTimeInterval = 0

        init(log: ValidationLog) {
            self.log = log
            super.init()
            link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link?.add(to: .main, forMode: .common)
        }

        @objc private func tick(_ link: CADisplayLink) {
            let now = link.timestamp
            if windowStart == 0 { windowStart = now; last = now; return }
            frames += 1
            maxGap = max(maxGap, now - last)
            last = now
            let elapsed = now - windowStart
            if elapsed >= 1.0 {
                log?.event("fps.sample", [
                    "fps": Double(frames) / elapsed,
                    "frames": frames,
                    "window_s": elapsed,
                    "max_frame_gap_ms": maxGap * 1000,
                ])
                frames = 0; maxGap = 0; windowStart = now
            }
        }
    }
}
