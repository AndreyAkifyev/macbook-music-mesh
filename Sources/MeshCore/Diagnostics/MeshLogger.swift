import Darwin
import Foundation
import os

// MARK: - LogLevel

/// Severity level for structured MeshAudio diagnostics.
public enum LogLevel: String, Codable, CaseIterable, Sendable, Equatable, Comparable {
    case debug
    case info
    case warning
    case error

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Compact uppercase tag used in formatted log lines and diagnostic reports.
    public var tag: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }
}

// MARK: - LogCategory

/// Subsystem category for MeshAudio structured logging.
public enum LogCategory: String, Codable, CaseIterable, Sendable, Equatable {
    case audio
    case network
    case clock
    case calibration
    case volume
    case ui
    case perf
    case system
}

// MARK: - LogEntry

/// A single structured log entry stored in `MeshLogger`'s bounded in-memory ring buffer.
public struct LogEntry: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: LogCategory
    public let message: String
    public let formattedLine: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        category: LogCategory,
        message: String,
        formattedLine: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.formattedLine = formattedLine ?? Self.format(
            timestamp: timestamp,
            level: level,
            category: category,
            message: message
        )
    }

    /// Formats a log entry into a compact single-line diagnostic record.
    public static func format(
        timestamp: Date,
        level: LogLevel,
        category: LogCategory,
        message: String
    ) -> String {
        let ts = Self.formatTimestamp(timestamp)
        return "[\(ts)] [\(level.tag)] [\(category.rawValue)] \(message)"
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite else {
            return "1970-01-01 00:00:00.000"
        }
        // Clamp to a safe calendar range so time_t conversion and localtime_r never trap or fail.
        let clampedInterval = min(max(interval, -62_135_596_800.0), 253_402_300_799.0)
        let wholeSeconds = floor(clampedInterval)
        var epochSeconds = time_t(wholeSeconds)
        var tmValue = tm()
        guard localtime_r(&epochSeconds, &tmValue) != nil else {
            return "1970-01-01 00:00:00.000"
        }
        let fractional = clampedInterval - wholeSeconds
        let millis = min(max(Int(fractional * 1000.0), 0), 999)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
            Int(tmValue.tm_year) + 1900,
            Int(tmValue.tm_mon) + 1,
            Int(tmValue.tm_mday),
            Int(tmValue.tm_hour),
            Int(tmValue.tm_min),
            Int(tmValue.tm_sec),
            millis
        )
    }
}

// MARK: - ProcessHealthSnapshot

/// Point-in-time snapshot of live process CPU, memory, thread count, and macOS thermal state.
public struct ProcessHealthSnapshot: Equatable, Sendable {
    /// Live process CPU usage percentage summed across all active threads (Activity Monitor style).
    public let cpuUsagePercent: Double
    /// Resident physical memory footprint in megabytes (MiB).
    public let memoryResidentMB: Double
    /// Total number of Mach threads currently owned by this process.
    public let threadCount: Int
    /// Localized Russian thermal state label ("Норма" / "Тёплый" / "Горячий" / "Критический").
    public let thermalState: String
    /// Capture timestamp.
    public let timestamp: Date

    public init(
        cpuUsagePercent: Double,
        memoryResidentMB: Double,
        threadCount: Int,
        thermalState: String,
        timestamp: Date = Date()
    ) {
        self.cpuUsagePercent = cpuUsagePercent
        self.memoryResidentMB = memoryResidentMB
        self.threadCount = threadCount
        self.thermalState = thermalState
        self.timestamp = timestamp
    }
}

// MARK: - ProcessDiagnostics

/// Samples live process CPU, resident RAM, thread count, and thermal state using Mach APIs.
public enum ProcessDiagnostics {
    /// Captures a live `ProcessHealthSnapshot` for the current process.
    public static func capture() -> ProcessHealthSnapshot {
        let now = Date()
        let memoryMB = captureResidentMemoryMB()
        let (cpuPercent, threads) = captureThreadCPUAndCount()
        let thermal = localizedThermalState(ProcessInfo.processInfo.thermalState)
        return ProcessHealthSnapshot(
            cpuUsagePercent: cpuPercent,
            memoryResidentMB: memoryMB,
            threadCount: threads,
            thermalState: thermal,
            timestamp: now
        )
    }

    /// Maps `ProcessInfo.ThermalState` to its Russian UI/diagnostic label.
    public static func localizedThermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:
            return "Норма"
        case .fair:
            return "Тёплый"
        case .serious:
            return "Горячий"
        case .critical:
            return "Критический"
        @unknown default:
            return "Норма"
        }
    }

    private static func captureResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    intPtr,
                    &count
                )
            }
        }
        guard kr == KERN_SUCCESS else {
            return 0.0
        }
        let mb = Double(info.resident_size) / (1024.0 * 1024.0)
        return mb.isFinite && mb >= 0.0 ? mb : 0.0
    }

    private static func captureThreadCPUAndCount() -> (cpuPercent: Double, threadCount: Int) {
        var threadList: thread_act_array_t?
        var rawThreadCount: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &threadList, &rawThreadCount)
        guard kr == KERN_SUCCESS, let threads = threadList else {
            return (0.0, 0)
        }

        let count = Int(rawThreadCount)
        defer {
            if rawThreadCount > 0 {
                let deallocSize = vm_size_t(rawThreadCount) * vm_size_t(MemoryLayout<thread_t>.size)
                vm_deallocate(
                    mach_task_self_,
                    vm_address_t(bitPattern: threads),
                    deallocSize
                )
            }
        }

        var totalCpuPercent: Double = 0.0
        let expectedBasicCount = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size
        )

        for i in 0..<count {
            let threadPort = threads[i]
            defer {
                mach_port_deallocate(mach_task_self_, threadPort)
            }

            var basicInfo = thread_basic_info()
            var infoCount = expectedBasicCount
            let tkr = withUnsafeMutablePointer(to: &basicInfo) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(expectedBasicCount)) { intPtr in
                    thread_info(
                        threadPort,
                        thread_flavor_t(THREAD_BASIC_INFO),
                        intPtr,
                        &infoCount
                    )
                }
            }

            if tkr == KERN_SUCCESS && (basicInfo.flags & TH_FLAGS_IDLE) == 0 {
                let threadPercent = (Double(basicInfo.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
                if threadPercent.isFinite && threadPercent > 0.0 {
                    totalCpuPercent += threadPercent
                }
            }
        }

        return (totalCpuPercent, count)
    }
}

// MARK: - MeshLogger

/// Thread-safe structured logger backed by Apple Unified Logging (`os.Logger`),
/// a pre-bounded 500-entry in-memory ring buffer, and an asynchronous rolling file sink.
///
/// File I/O is dispatched exclusively onto a `.utility` serial queue so logging never
/// blocks UI, network, or audio worker threads. (Do NOT call directly inside CoreAudio
/// real-time render callbacks.)
public final class MeshLogger: @unchecked Sendable {
    public static let subsystem = "com.meshaudio.app"
    public static let defaultMaxEntries: Int = 500
    public static let defaultMaxFileSizeBytes: UInt64 = 2 * 1024 * 1024 // 2 MB
    private static let maxRateLimitKeys: Int = 256
    private static let maxPendingFileLines: Int = 2000

    /// Process-wide shared logger instance.
    public static let shared = MeshLogger()

    private struct RateLimitBucket {
        var lastLogNs: UInt64
        var suppressedCount: UInt64
    }

    private let lock = NSLock()
    private let maxEntries: Int
    private var ringBuffer: [LogEntry?]
    private var ringHead: Int = 0
    private var ringCount: Int = 0
    private var rateLimits: [String: RateLimitBucket] = [:]
    private var pendingFileLines: [String] = []
    private var fileDrainScheduled: Bool = false
    private var _fileLoggingEnabled: Bool
    private let osLogEnabled: Bool

    private let osLoggers: [LogCategory: os.Logger]
    private let fileQueue = DispatchQueue(label: "com.meshaudio.logger.file", qos: .utility)
    private let logDirectoryURL: URL
    private let primaryLogFileURL: URL
    private let rotatedLogFileURL: URL
    private let maxFileSizeBytes: UInt64

    /// Creates a structured logger instance.
    ///
    /// - Parameters:
    ///   - maxEntries: Maximum number of entries retained in the in-memory ring buffer (default: 500).
    ///   - fileLoggingEnabled: Enables asynchronous rolling log persistence to disk.
    ///   - osLogEnabled: Enables forwarding entries to `os.Logger`.
    ///   - logDirectoryURL: Custom log directory (defaults to `~/Library/Logs/MeshAudio`).
    ///   - maxFileSizeBytes: Rotation threshold in bytes (default: 2 MB).
    public init(
        maxEntries: Int = MeshLogger.defaultMaxEntries,
        fileLoggingEnabled: Bool = true,
        osLogEnabled: Bool = true,
        logDirectoryURL: URL? = nil,
        maxFileSizeBytes: UInt64 = MeshLogger.defaultMaxFileSizeBytes
    ) {
        let safeCap = max(1, maxEntries)
        self.maxEntries = safeCap
        self.ringBuffer = Array(repeating: nil, count: safeCap)
        self._fileLoggingEnabled = fileLoggingEnabled
        self.osLogEnabled = osLogEnabled
        self.maxFileSizeBytes = max(1024, maxFileSizeBytes)

        let dir = logDirectoryURL ?? Self.defaultLogDirectoryURL()
        self.logDirectoryURL = dir
        self.primaryLogFileURL = dir.appendingPathComponent("meshaudio.log", isDirectory: false)
        self.rotatedLogFileURL = dir.appendingPathComponent("meshaudio.log.1", isDirectory: false)

        var loggers: [LogCategory: os.Logger] = [:]
        for category in LogCategory.allCases {
            loggers[category] = os.Logger(subsystem: Self.subsystem, category: category.rawValue)
        }
        self.osLoggers = loggers
    }

    /// Location of the active log file (`~/Library/Logs/MeshAudio/meshaudio.log` by default).
    public var logFileURL: URL {
        primaryLogFileURL
    }

    /// Location of the rotated backup log file (`meshaudio.log.1`).
    public var backupLogFileURL: URL {
        rotatedLogFileURL
    }

    /// Enables or disables background rolling file persistence (useful to turn off in tests).
    public var fileLoggingEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _fileLoggingEnabled
        }
        set {
            lock.lock()
            _fileLoggingEnabled = newValue
            lock.unlock()
        }
    }

    /// Current number of log entries held in the in-memory ring buffer.
    public var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return ringCount
    }

    // MARK: - Core Logging API

    /// Logs a message at the specified severity level and category.
    public func log(
        _ level: LogLevel,
        category: LogCategory,
        _ message: String,
        timestamp: Date = Date()
    ) {
        let entry = LogEntry(
            timestamp: timestamp,
            level: level,
            category: category,
            message: message
        )

        let shouldScheduleFileDrain: Bool
        lock.lock()
        appendLocked(entry)
        if _fileLoggingEnabled {
            if pendingFileLines.count < Self.maxPendingFileLines {
                pendingFileLines.append(entry.formattedLine + "\n")
            }
            if !fileDrainScheduled {
                fileDrainScheduled = true
                shouldScheduleFileDrain = true
            } else {
                shouldScheduleFileDrain = false
            }
        } else {
            shouldScheduleFileDrain = false
        }
        lock.unlock()

        if osLogEnabled, let osLogger = osLoggers[category] {
            emitToOSLog(osLogger, level: level, message: message)
        }

        if shouldScheduleFileDrain {
            fileQueue.async { [weak self] in
                self?.drainPendingFileLines()
            }
        }
    }

    public func debug(category: LogCategory, _ message: String) {
        log(.debug, category: category, message)
    }

    public func info(category: LogCategory, _ message: String) {
        log(.info, category: category, message)
    }

    public func warning(category: LogCategory, _ message: String) {
        log(.warning, category: category, message)
    }

    public func error(category: LogCategory, _ message: String) {
        log(.error, category: category, message)
    }

    /// Logs a message at most once per `minIntervalSeconds` for a given `key`.
    ///
    /// Suppressed occurrences between emissions are counted and reported on the next
    /// allowed emission (`"(suppressed N)"`), preventing hot-path drop/underrun warnings
    /// from saturating CPU, memory, or disk.
    ///
    /// - Returns: `true` if the message was emitted, `false` if it was rate-limited.
    @discardableResult
    public func logRateLimited(
        key: String,
        minIntervalSeconds: Double,
        level: LogLevel = .warning,
        category: LogCategory,
        _ message: String,
        nowNs: UInt64? = nil
    ) -> Bool {
        let currentNs = nowNs ?? MonotonicClock.nowNs()
        let intervalNs: UInt64
        if minIntervalSeconds.isFinite && minIntervalSeconds > 0.0 {
            let scaled = minIntervalSeconds * 1_000_000_000.0
            intervalNs = scaled >= Double(UInt64.max) ? UInt64.max : UInt64(scaled)
        } else {
            intervalNs = 0
        }

        let suppressedToReport: UInt64?
        lock.lock()
        if var bucket = rateLimits[key] {
            let elapsed = currentNs >= bucket.lastLogNs ? (currentNs - bucket.lastLogNs) : intervalNs
            if elapsed < intervalNs {
                bucket.suppressedCount &+= 1
                rateLimits[key] = bucket
                suppressedToReport = nil
            } else {
                let suppressed = bucket.suppressedCount
                bucket.lastLogNs = currentNs
                bucket.suppressedCount = 0
                rateLimits[key] = bucket
                suppressedToReport = suppressed
            }
        } else {
            if rateLimits.count >= Self.maxRateLimitKeys {
                pruneOldestRateLimitEntryLocked()
            }
            rateLimits[key] = RateLimitBucket(lastLogNs: currentNs, suppressedCount: 0)
            suppressedToReport = 0
        }
        lock.unlock()

        guard let suppressed = suppressedToReport else {
            return false
        }

        let finalMessage = suppressed > 0
            ? "\(message) (suppressed \(suppressed))"
            : message
        log(level, category: category, finalMessage)
        return true
    }

    // MARK: - Inspection & Export

    /// Returns recent log entries in chronological order (oldest first, newest last).
    public func recentEntries(limit: Int? = nil) -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }

        guard ringCount > 0 else { return [] }
        let takeCount: Int
        if let limit {
            guard limit > 0 else { return [] }
            takeCount = min(limit, ringCount)
        } else {
            takeCount = ringCount
        }

        var result: [LogEntry] = []
        result.reserveCapacity(takeCount)

        let oldestIndex = (ringHead - ringCount + maxEntries) % maxEntries
        let startOffset = ringCount - takeCount
        for i in startOffset..<ringCount {
            let idx = (oldestIndex + i) % maxEntries
            if let entry = ringBuffer[idx] {
                result.append(entry)
            }
        }
        return result
    }

    /// Clears all in-memory log entries and rate-limiter buckets.
    public func clear() {
        lock.lock()
        ringBuffer = Array(repeating: nil, count: maxEntries)
        ringHead = 0
        ringCount = 0
        rateLimits.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// Blocks until all queued asynchronous file writes have completed.
    public func flushFileWrites() {
        fileQueue.sync {
            drainPendingFileLines()
        }
    }

    /// Builds a formatted plain-text diagnostic bundle containing system info,
    /// live process health metrics, caller-provided `extraSummary`, and the last 200 log lines.
    public func exportDiagnosticReport(extraSummary: String = "") -> String {
        let health = ProcessDiagnostics.capture()
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let modelID = DeviceClass.currentModelIdentifier()
        let productName = DeviceClass.currentProductName()
        let recent = recentEntries(limit: 200)

        var lines: [String] = []
        lines.reserveCapacity(recent.count + 20)

        lines.append("=== MeshAudio Diagnostic Report ===")
        lines.append("Generated: \(LogEntry.format(timestamp: health.timestamp, level: .info, category: .perf, message: "snapshot"))")
        lines.append("OS: macOS \(osVersion)")
        if let productName, !productName.isEmpty {
            lines.append("Hardware: \(productName) (\(modelID))")
        } else {
            lines.append("Hardware: \(modelID)")
        }
        lines.append(
            String(
                format: "Process: CPU %.1f%% | RAM %.1f MB | Threads %d | Thermal: %@",
                health.cpuUsagePercent,
                health.memoryResidentMB,
                health.threadCount,
                health.thermalState
            )
        )

        let trimmedSummary = extraSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSummary.isEmpty {
            lines.append("")
            lines.append("--- Runtime Summary ---")
            lines.append(trimmedSummary)
        }

        lines.append("")
        lines.append("--- Recent Logs (\(recent.count) entries) ---")
        if recent.isEmpty {
            lines.append("(no log entries)")
        } else {
            for entry in recent {
                lines.append(entry.formattedLine)
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Internal Helpers

    private func appendLocked(_ entry: LogEntry) {
        ringBuffer[ringHead] = entry
        ringHead = (ringHead + 1) % maxEntries
        if ringCount < maxEntries {
            ringCount += 1
        }
    }

    private func pruneOldestRateLimitEntryLocked() {
        var oldestKey: String?
        var oldestTs = UInt64.max
        for (key, bucket) in rateLimits {
            if oldestKey == nil || bucket.lastLogNs < oldestTs {
                oldestTs = bucket.lastLogNs
                oldestKey = key
            }
        }
        if let oldestKey {
            rateLimits.removeValue(forKey: oldestKey)
        }
    }

    private func emitToOSLog(_ logger: os.Logger, level: LogLevel, message: String) {
        switch level {
        case .debug:
            logger.debug("\(message, privacy: .public)")
        case .info:
            logger.info("\(message, privacy: .public)")
        case .warning:
            logger.warning("\(message, privacy: .public)")
        case .error:
            logger.error("\(message, privacy: .public)")
        }
    }

    private func drainPendingFileLines() {
        while true {
            var batch: [String] = []
            lock.lock()
            if pendingFileLines.isEmpty {
                fileDrainScheduled = false
                lock.unlock()
                return
            }
            swap(&batch, &pendingFileLines)
            lock.unlock()

            appendBatchToRollingFile(batch)
        }
    }

    private func appendBatchToRollingFile(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: logDirectoryURL.path) {
                try fm.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
            }

            var currentFileSize: UInt64 = 0
            if fm.fileExists(atPath: primaryLogFileURL.path),
               let attrs = try? fm.attributesOfItem(atPath: primaryLogFileURL.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value {
                currentFileSize = size
            }

            var chunkData = Data()
            chunkData.reserveCapacity(4096)

            func flushChunk() throws {
                guard !chunkData.isEmpty else { return }
                if !fm.fileExists(atPath: primaryLogFileURL.path) {
                    try chunkData.write(to: primaryLogFileURL, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: primaryLogFileURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: chunkData)
                }
                chunkData.removeAll(keepingCapacity: true)
            }

            func rotateIfNeeded() throws {
                guard currentFileSize >= maxFileSizeBytes,
                      fm.fileExists(atPath: primaryLogFileURL.path) else {
                    return
                }
                if fm.fileExists(atPath: rotatedLogFileURL.path) {
                    try? fm.removeItem(at: rotatedLogFileURL)
                }
                try fm.moveItem(at: primaryLogFileURL, to: rotatedLogFileURL)
                currentFileSize = 0
            }

            for line in lines {
                guard let lineData = line.data(using: .utf8), !lineData.isEmpty else {
                    continue
                }
                if currentFileSize >= maxFileSizeBytes {
                    try flushChunk()
                    try rotateIfNeeded()
                }
                chunkData.append(lineData)
                currentFileSize &+= UInt64(lineData.count)
            }

            try flushChunk()
        } catch {
            // Best-effort disk logging: never throw or recursively log on I/O failure.
        }
    }

    private static func defaultLogDirectoryURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("MeshAudio", isDirectory: true)
    }
}
