import AppKit
import CoreAudio
import Foundation

// MARK: - AudioAppInfo

/// Metadata describing an audio-capable macOS process discovered through CoreAudio.
public struct AudioAppInfo: Identifiable, Equatable, Hashable, Sendable {
    /// Process identifier (`pid_t`).
    public let id: pid_t
    /// CoreAudio process `AudioObjectID` used for Process Tap targeting/exclusion.
    public let audioObjectID: AudioObjectID
    /// Human-readable application name (localized app name, bundle ID, or `"PID <n>"`).
    public let name: String
    /// Bundle identifier reported by CoreAudio or `NSRunningApplication`, if available.
    public let bundleIdentifier: String?
    /// `true` if the process currently has active audio output IO.
    public let isPlayingAudio: Bool

    public init(
        id: pid_t,
        audioObjectID: AudioObjectID,
        name: String,
        bundleIdentifier: String?,
        isPlayingAudio: Bool
    ) {
        self.id = id
        self.audioObjectID = audioObjectID
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.isPlayingAudio = isPlayingAudio
    }
}

// MARK: - AudioProcessList

/// Enumerates macOS audio processes and resolves `pid_t` values to CoreAudio
/// process `AudioObjectID`s for use with CoreAudio Process Taps (macOS 14.2+).
@available(macOS 14.2, *)
public enum AudioProcessList {

    /// Lists audio-registered applications on the system.
    ///
    /// - Parameter excludingSelf: When `true`, omits the current process so MeshAudio
    ///   never captures its own playback output (avoiding feedback loops).
    /// - Returns: Deduplicated list sorted with actively playing apps first, then
    ///   alphabetically by human-readable name.
    public static func listAudioApps(excludingSelf: Bool = true) -> [AudioAppInfo] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let objectIDs = allProcessObjectIDs()
        guard !objectIDs.isEmpty else { return [] }

        var byPID: [pid_t: AudioAppInfo] = [:]
        byPID.reserveCapacity(objectIDs.count)

        for objectID in objectIDs {
            guard let pid = readPID(for: objectID), pid > 0 else {
                continue
            }
            if excludingSelf && pid == selfPID {
                continue
            }

            let coreAudioBundleID = readBundleID(for: objectID)
            let runningApp = NSRunningApplication(processIdentifier: pid)
            let bundleID = nonEmpty(coreAudioBundleID) ?? nonEmpty(runningApp?.bundleIdentifier)
            let displayName = nonEmpty(runningApp?.localizedName)
                ?? bundleID
                ?? "PID \(pid)"
            let isPlaying = readIsRunningOutput(for: objectID)

            let candidate = AudioAppInfo(
                id: pid,
                audioObjectID: objectID,
                name: displayName,
                bundleIdentifier: bundleID,
                isPlayingAudio: isPlaying
            )

            if let existing = byPID[pid] {
                if !existing.isPlayingAudio && candidate.isPlayingAudio {
                    byPID[pid] = candidate
                } else if existing.isPlayingAudio == candidate.isPlayingAudio,
                          existing.bundleIdentifier == nil,
                          candidate.bundleIdentifier != nil {
                    byPID[pid] = candidate
                }
            } else {
                byPID[pid] = candidate
            }
        }

        return byPID.values.sorted { lhs, rhs in
            if lhs.isPlayingAudio != rhs.isPlayingAudio {
                return lhs.isPlayingAudio
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    /// Returns all CoreAudio process `AudioObjectID`s registered for the current MeshAudio
    /// process, or an empty array if the process is not currently registered with CoreAudio.
    public static func currentProcessAudioObjectIDs() -> [AudioObjectID] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var result: [AudioObjectID] = []
        var seen = Set<AudioObjectID>()

        if let translated = translatePIDToProcessObject(selfPID),
           seen.insert(translated).inserted {
            result.append(translated)
        }
        // Scan kAudioHardwarePropertyProcessObjectList to catch any additional objects for selfPID
        for objectID in allProcessObjectIDs() {
            if readPID(for: objectID) == selfPID,
               seen.insert(objectID).inserted {
                result.append(objectID)
            }
        }
        return result
    }

    /// Returns the CoreAudio process `AudioObjectID` for the current MeshAudio process,
    /// or `nil` if the process is not currently registered with CoreAudio.
    public static func currentProcessAudioObjectID() -> AudioObjectID? {
        currentProcessAudioObjectIDs().first
    }

    /// Resolves a set of process IDs to their CoreAudio process `AudioObjectID`s.
    ///
    /// Always excludes the current process regardless of whether its PID is in `pids`.
    public static func audioObjectIDs(forPIDs pids: Set<pid_t>) -> [AudioObjectID] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let targetPIDs = pids.subtracting([selfPID])
        guard !targetPIDs.isEmpty else { return [] }

        var result: [AudioObjectID] = []
        var seenObjects = Set<AudioObjectID>()
        var matchedPIDs = Set<pid_t>()

        for objectID in allProcessObjectIDs() {
            guard let pid = readPID(for: objectID), targetPIDs.contains(pid) else {
                continue
            }
            if seenObjects.insert(objectID).inserted {
                result.append(objectID)
            }
            matchedPIDs.insert(pid)
        }

        // Fallback translation for any target PID not yet returned in the list scan
        for pid in targetPIDs.subtracting(matchedPIDs) {
            if let objectID = translatePIDToProcessObject(pid),
               seenObjects.insert(objectID).inserted {
                result.append(objectID)
            }
        }

        return result
    }

    // MARK: - CoreAudio Property Helpers

    private static func allProcessObjectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }

        var objectIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        var actualSize = dataSize
        let status = objectIDs.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kAudioHardwareUnspecifiedError
            }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &actualSize,
                baseAddress
            )
        }
        guard status == noErr else { return [] }

        let actualCount = min(count, Int(actualSize) / MemoryLayout<AudioObjectID>.stride)
        return Array(objectIDs.prefix(actualCount)).filter { $0 != AudioObjectID(kAudioObjectUnknown) }
    }

    private static func translatePIDToProcessObject(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutablePID = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &dataSize,
            &objectID
        )
        guard status == noErr, objectID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return objectID
    }

    private static func readPID(for objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var dataSize = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &dataSize,
            &pid
        )
        return status == noErr ? pid : nil
    }

    private static func readBundleID(for objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfString: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &dataSize,
            &cfString
        )
        guard status == noErr, let retained = cfString else {
            return nil
        }
        return retained.takeRetainedValue() as String
    }

    private static func readIsRunningOutput(for objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &dataSize,
            &isRunning
        )
        return status == noErr && isRunning != 0
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
