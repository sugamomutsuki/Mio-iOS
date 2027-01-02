import Foundation
import CryptoKit

enum SubtitleFiles {
    static let formats: Set<String> = ["srt", "vtt", "ass", "ssa"]

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func key(for movie: Movie) -> String {
        versionKey(movie, path: movie.storageID)
    }

    private static func versionKey(_ movie: Movie, path: String) -> String {
        // The same file can be reached through more than one mount. A replacement
        // at that path must not inherit the previous movie's tracks or delay.
        let stamp = movie.modified.timeIntervalSinceReferenceDate.bitPattern
        return digest("v2\0\(path)\0\(movie.size)\0\(stamp)")
    }

    // Keep a revision-specific pointer keyed by mount UUID and relative path.
    // It survives a folder rename, a cleared history, and imports made before
    // the playback clock starts. No filename or external URL is stored.
    static func locationKey(_ movie: Movie, id: String) -> String {
        "subtitle.location." + versionKey(movie, path: id)
    }

    private static func hasRevision(_ movie: Movie) -> Bool {
        movie.rootID != LibraryFolder.localID && movie.size > 0 && movie.modified != .distantPast
    }

    static func rememberPreviousLocation(_ path: String, for movie: Movie) {
        guard hasRevision(movie) else { return }
        let pointer = locationKey(movie, id: movie.id)
        if UserDefaults.standard.string(forKey: pointer) == nil {
            UserDefaults.standard.set(versionKey(movie, path: path), forKey: pointer)
        }
    }

    static func rememberLocation(for movie: Movie) {
        guard hasRevision(movie) else { return }
        let current = key(for: movie)
        for id in [movie.id] + movie.subtitleAliases {
            let pointer = locationKey(movie, id: id)
            if UserDefaults.standard.string(forKey: pointer) != current {
                UserDefaults.standard.set(current, forKey: pointer)
            }
        }
    }

    static func migrationKeys(for movie: Movie) -> [String] {
        var sources: [String] = []
        if hasRevision(movie) {
            let current = key(for: movie)
            for id in [movie.id] + movie.subtitleAliases {
                if let old = UserDefaults.standard.string(forKey: locationKey(movie, id: id)),
                   old.count == 64, old.allSatisfy(\.isHexDigit), old != current, !sources.contains(old) {
                    sources.append(old)
                }
            }
        }
        return sources + movie.migratableSubtitleIDs.map(digest)
    }

    static let root = URL.applicationSupportDirectory.appendingPathComponent("Subtitles", isDirectory: true)

    static func folder(_ key: String) -> URL {
        root.appendingPathComponent(key, isDirectory: true)
    }

    struct Copy: Identifiable, Equatable, Sendable {
        let url: URL
        let date: Date
        let size: Int
        var id: URL { url }
        var key: String { url.deletingLastPathComponent().lastPathComponent }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private static func copy(at url: URL) -> Copy? {
        guard formats.contains(url.pathExtension.lowercased()),
              let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular,
              let date = info[.modificationDate] as? Date, let size = info[.size] as? NSNumber else { return nil }
        return Copy(url: url, date: date, size: size.intValue)
    }

    // A missing film may have been temporarily moved. Only offer individual
    // copies for review. Never automatically delete anything after a scan.
    static func unmatched(for movies: [Movie], in base: URL = root) async throws -> [Copy] {
        guard isDirectory(base) else { return [] }
        let manager = FileManager.default
        var remaining = Set(try manager.contentsOfDirectory(atPath: base.path).filter {
            $0.count == 64 && $0.allSatisfy(\.isHexDigit)
        })
        for movie in movies {
            if remaining.isEmpty { return [] }
            try Task.checkCancellation()
            remaining.remove(key(for: movie))
            remaining.remove(digest(movie.id))
            for key in migrationKeys(for: movie) { remaining.remove(key) }
        }
        var copies: [Copy] = []
        for key in remaining {
            try Task.checkCancellation()
            let directory = base.appendingPathComponent(key, isDirectory: true)
            guard isDirectory(directory) else { continue }
            for name in try manager.contentsOfDirectory(atPath: directory.path) where !name.hasPrefix(".") {
                let url = directory.appendingPathComponent(name, isDirectory: false)
                if let item = copy(at: url) { copies.append(item) }
            }
        }
        return copies.sorted { $0.date > $1.date }
    }

    static func removeImport(_ url: URL, key: String, matching expected: Copy? = nil, in base: URL = root) throws {
        let directory = base.appendingPathComponent(key, isDirectory: true)
        let file = directory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        guard key.count == 64, key.allSatisfy(\.isHexDigit),
              file.standardizedFileURL == url.standardizedFileURL,
              isDirectory(base), isDirectory(directory), let actual = copy(at: file),
              expected == nil || expected == actual else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: file)
    }
}

extension SubtitleFiles {
    /// Call on the playback queue before loadfile. libass opens the fonts lazily
    /// when the first subtitle decoder for this movie is initialized.
    static func fontsDirectory(for video: URL) -> URL? {
        let parent = video.deletingLastPathComponent()
        for name in ["Fonts", "fonts", "FONTS", "字体", "字體"] {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            guard isDirectory(url) else { continue }
            // libass scans every file in this directory. Never point it at a
            // general-purpose movie folder or follow links to unrelated files.
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)),
                  !files.isEmpty, files.count <= 512 else { continue }
            var total = 0
            var hasFont = false
            var unsafe = false
            for file in files {
                guard let flags = try? file.resourceValues(forKeys: keys),
                      flags.isSymbolicLink != true, flags.isRegularFile == true,
                      let size = flags.fileSize, size >= 0, size <= 128 * 1024 * 1024 - total else {
                    unsafe = true
                    break
                }
                total += size
                if ["ttf", "otf", "ttc", "otc"].contains(file.pathExtension.lowercased()) { hasFont = true }
            }
            if !unsafe && hasFont { return url }
        }
        return nil
    }
}

/// libass accepts a single font directory. Point it straight at the application
/// resources unless this movie also has a validated local font pack. The merged
/// view is private to one playback core and lasts through lazy subtitle changes.
final class SubtitleFontDirectory {
    static let family = "Noto Sans CJK SC"
    static let fileName = "NotoSansCJKsc-Regular.otf"

    private let temporary: URL?
    let url: URL?

    init(video: URL, fallback: URL? = Bundle.main.url(forResource: SubtitleFontDirectory.fileName, withExtension: nil,
                                                       subdirectory: "MioFonts")) {
        let local = SubtitleFiles.fontsDirectory(for: video)
        guard let fallback else {
            temporary = nil
            url = local
            return
        }
        let files = FileManager.default
        guard let local, let entries = try? files.contentsOfDirectory(at: local, includingPropertiesForKeys: nil) else {
            temporary = nil
            url = fallback.deletingLastPathComponent()
            return
        }

        let scratch = files.temporaryDirectory.appendingPathComponent("MioFonts-" + UUID().uuidString,
                                                                      isDirectory: true)
        do {
            try files.createDirectory(at: scratch, withIntermediateDirectories: false)
            // Links stay inside the temporary directory. No font is ever written
            // into the movie folder, which may be read-only or security scoped.
            try files.createSymbolicLink(at: scratch.appendingPathComponent(Self.fileName),
                                         withDestinationURL: fallback)
            for (index, file) in entries.enumerated() {
                let ext = file.pathExtension.lowercased()
                guard ["ttf", "otf", "ttc", "otc"].contains(ext) else { continue }
                try files.createSymbolicLink(at: scratch.appendingPathComponent("font-\(index).\(ext)"),
                                             withDestinationURL: file)
            }
            temporary = scratch
            url = scratch
        } catch {
            try? files.removeItem(at: scratch)
            temporary = nil
            url = fallback.deletingLastPathComponent()
        }
    }

    deinit {
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
    }
}
