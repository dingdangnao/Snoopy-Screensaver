import Foundation

/// Executed from a signed sandboxed test app that, like the wallpaper
/// extension, may read one shared preference domain and write nothing
/// outside its container. The runner owns that domain; an unsandboxed copy
/// of this program saves settings in it as the companion does ("write").
@main
enum WallpaperSandboxSmoke {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 4, args[1].hasPrefix("com.dingdangnao.snoopy.test.wallpaper.") else { exit(2) }
        setenv("SNOOPY_PREFERENCES_SUITE", args[1], 1)
        emit(["kind": "environment",
              "container": ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] ?? "",
              "sharedDomain": String(describing: SnoopyPreferences.sharedDomain),
              "memoryFile": SnoopyPreferences.selectionMemoryFile?.path ?? ""])
        switch args[2] {
        case "memory": remember(args[3])
        case "watch": watch(seconds: Double(args[3]) ?? 5)
        case "write": write()
        default: exit(2)
        }
    }

    static func emit(_ value: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }

    /// What a playing view does: start from what was played before, record
    /// a scene and save.
    static func remember(_ id: String) {
        var memory = SnoopyPreferences.selectionMemory() ?? SelectionMemory()
        emit(["kind": "loaded", "recent": memory.recentIDs(in: "smoke", limit: 10)])
        memory.record(id, in: "smoke", recentLimit: 10)
        SnoopyPreferences.save(selectionMemory: memory)
        // The shared domain itself must stay as the companion saved it.
        SnoopyPreferences.defaults.set(id, forKey: "SnoopySmokeWrite")
        SnoopyPreferences.defaults.synchronize()
        emit(["kind": "saved", "recent": memory.recentIDs(in: "smoke", limit: 10)])
    }

    /// Saves each volume read from standard input, from one process that
    /// keeps running: the preference file then follows seconds later.
    static func write() {
        while let line = readLine(), let volume = Double(line) {
            SnoopyPreferences.soundVolume = volume
            SnoopyPreferences.defaults.synchronize()
            emit(["kind": "written", "volume": volume, "time": Date().timeIntervalSince1970])
        }
    }

    /// Reports each change of a setting with the time it was seen.
    static func watch(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        var last: Double?
        while Date() < deadline {
            let volume = SnoopyPreferences.soundVolume
            if volume != last {
                emit(["kind": "setting", "volume": volume, "time": Date().timeIntervalSince1970])
                last = volume
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
