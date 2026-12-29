import Foundation

/// One application-support location for the archive, preferences-backed
/// runtime paths, model folders and spending ledger. The historical AURA
/// bundle identifier and storage can remain in service without moving or
/// duplicating multi-gigabyte assets. No files are read or created here.
public enum DonetStorage {
    public static var root: URL { root(in: URL.applicationSupportDirectory) }

    public static func root(in base: URL) -> URL {
        let legacy = base.appending(path: "AURA", directoryHint: .isDirectory)
        let fresh = base.appending(path: "Donet", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey]
        guard let directory = try? legacy.resourceValues(forKeys: keys),
              directory.isDirectory == true, directory.isSymbolicLink != true,
              directory.volumeIsLocal == true else { return fresh }
        // Do not adopt an unrelated or empty eponymous directory. Select the
        // original installation when actual AURA-format storage is present.
        let markers: [(name: String, directory: Bool)] = [
            ("archive.sqlite", false), ("Models", true), ("Runtime", true),
            ("agent-v1.json", false), ("spending-v1.json", false),
            ("tasks-v1.json", false), ("jobs-v1.json", false)
        ]
        let recognized = markers.contains { marker in
            let url = legacy.appending(path: marker.name)
            guard let info = try? url.resourceValues(forKeys: keys),
                  info.isSymbolicLink != true, info.volumeIsLocal == true else { return false }
            return marker.directory ? info.isDirectory == true : info.isRegularFile == true
        }
        return recognized ? legacy : fresh
    }
}
