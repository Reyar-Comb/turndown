import AppKit
import CoreAudio
import Foundation
import UniformTypeIdentifiers

struct AudioAppInfo: Identifiable, Hashable, Sendable {
    let id: String // bundleID or "pid:<pid>"
    let name: String
    let bundleIdentifier: String?
    let pid: pid_t
    let processObjectIDs: [AudioObjectID]
    let isPlayingAudio: Bool

    var icon: NSImage {
        if let app = NSRunningApplication(processIdentifier: pid), let img = app.icon {
            return img
        }
        if let bundleID = bundleIdentifier,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }
}

enum AudioAppDiscovery {
    private struct RawAudioProcess {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String?
        let isRunningOutput: Bool
    }

    /// Lists audio-capable applications, grouping Electron/Browser helper processes
    /// under their parent application so tapping Chrome or Bilibili Desktop captures all audio.
    static func fetchAudioApps() -> [AudioAppInfo] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let rawProcesses = fetchCoreAudioProcesses().filter { $0.pid != myPID }

        let runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != myPID }

        var appsByPID: [pid_t: NSRunningApplication] = [:]
        var appsByBundle: [String: NSRunningApplication] = [:]
        for app in runningApps {
            appsByPID[app.processIdentifier] = app
            if let bid = app.bundleIdentifier, !bid.isEmpty {
                if appsByBundle[bid] == nil || app.activationPolicy == .regular {
                    appsByBundle[bid] = app
                }
            }
        }

        // Group Core Audio process objects by their owning user-facing app
        var groupedObjects: [String: (app: NSRunningApplication?, fallbackName: String, fallbackPID: pid_t, bundleID: String?, objectIDs: [AudioObjectID], isPlaying: Bool)] = [:]

        for proc in rawProcesses {
            let owner = resolveOwnerApp(for: proc, appsByPID: appsByPID, appsByBundle: appsByBundle)
            let key: String
            let name: String
            let bundleID: String?
            let pid: pid_t

            if let owner {
                bundleID = owner.bundleIdentifier
                key = owner.bundleIdentifier ?? "pid:\(owner.processIdentifier)"
                name = owner.localizedName ?? owner.bundleIdentifier ?? "PID \(owner.processIdentifier)"
                pid = owner.processIdentifier
            } else if let bid = proc.bundleID, !bid.isEmpty {
                bundleID = bid
                key = bid
                name = bid.components(separatedBy: ".").last ?? bid
                pid = proc.pid
            } else {
                continue
            }

            if var existing = groupedObjects[key] {
                existing.objectIDs.append(proc.objectID)
                existing.isPlaying = existing.isPlaying || proc.isRunningOutput
                groupedObjects[key] = existing
            } else {
                groupedObjects[key] = (
                    app: owner,
                    fallbackName: name,
                    fallbackPID: pid,
                    bundleID: bundleID,
                    objectIDs: [proc.objectID],
                    isPlaying: proc.isRunningOutput
                )
            }
        }

        var results: [AudioAppInfo] = groupedObjects.map { (key, val) in
            AudioAppInfo(
                id: key,
                name: val.fallbackName,
                bundleIdentifier: val.bundleID,
                pid: val.fallbackPID,
                processObjectIDs: val.objectIDs,
                isPlayingAudio: val.isPlaying
            )
        }

        // Sort: currently playing first, then Bilibili/browsers prioritized, then alphabetical
        results.sort { a, b in
            if a.isPlayingAudio != b.isPlayingAudio {
                return a.isPlayingAudio && !b.isPlayingAudio
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        return results
    }

    private static func resolveOwnerApp(
        for proc: RawAudioProcess,
        appsByPID: [pid_t: NSRunningApplication],
        appsByBundle: [String: NSRunningApplication]
    ) -> NSRunningApplication? {
        // 1. Direct PID match
        if let direct = appsByPID[proc.pid], direct.activationPolicy == .regular {
            return direct
        }

        // 2. Walk parent PIDs up to find the owning regular application
        var currentPID = proc.pid
        for _ in 0..<6 {
            guard let ppid = parentPID(of: currentPID), ppid > 1, ppid != currentPID else { break }
            if let parentApp = appsByPID[ppid], parentApp.activationPolicy == .regular {
                return parentApp
            }
            currentPID = ppid
        }

        // 3. Match by bundle ID prefix
        if let bid = proc.bundleID, !bid.isEmpty {
            if let exact = appsByBundle[bid] {
                return exact
            }
            // Check if any regular app's bundle ID is a prefix of this helper's bundle ID
            var bestMatch: NSRunningApplication?
            var bestLen = 0
            for (appBid, app) in appsByBundle where app.activationPolicy == .regular {
                if bid.hasPrefix(appBid + ".") && appBid.count > bestLen {
                    bestMatch = app
                    bestLen = appBid.count
                }
            }
            if let bestMatch {
                return bestMatch
            }
        }

        return appsByPID[proc.pid]
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard result == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func fetchCoreAudioProcesses() -> [RawAudioProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &objectIDs
        ) == noErr else {
            return []
        }

        return objectIDs.compactMap { objID in
            guard let pid = readPID(objID) else { return nil }
            let bundleID = readBundleID(objID)
            let isRunning = readIsRunningOutput(objID)
            return RawAudioProcess(
                objectID: objID,
                pid: pid,
                bundleID: bundleID,
                isRunningOutput: isRunning
            )
        }
    }

    private static func readPID(_ objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.stride)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    private static func readBundleID(_ objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.stride)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    private static func readIsRunningOutput(_ objectID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.stride)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}
