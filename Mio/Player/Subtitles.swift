import Foundation
import Combine

private struct SubtitlePreference: Codable {
    var primary: String
    var secondary: String?
    var delay: Double
    var customized: [String]? = nil
}

struct SubtitleStyle: Equatable, Codable, Sendable {
    enum Ink: String, CaseIterable, Codable, Sendable {
        case white = "白色", warm = "浅黄", blue = "浅蓝", green = "浅绿"
    }
    var ink = Ink.white
    var outline = true
    var size = 1.0
    var lift = 0.06
    var includeInPNG = false

    var usesDefaultAppearance: Bool {
        var appearance = self
        appearance.includeInPNG = false
        return appearance == SubtitleStyle()
    }
}

private extension SubtitleFiles {
    static let languages = [
        "zh": "中文", "chi": "中文", "zho": "中文", "zh-cn": "简体中文", "zh-hans": "简体中文",
        "chs": "简体中文", "zh-tw": "繁體中文", "zh-hant": "繁體中文", "cht": "繁體中文",
        "ja": "日本語", "jp": "日本語", "jpn": "日本語", "en": "English", "eng": "English", "ko": "한국어"
    ]
    private static let variants: Set<String> = [
        "简体", "繁体", "繁體", "简中", "繁中", "中文", "简体中文", "繁體中文", "繁体中文",
        "简日", "簡日", "繁日", "日语", "日文", "日本語", "英语", "英文", "双语", "中英", "中日",
        "sdh", "cc", "forced", "default", "signs", "foreign", "full", "hi", "简", "繁"
    ]

    struct File: Sendable {
        let url: URL
        let imported: Bool
        var id: String { (imported ? "import/" : "file/") + url.lastPathComponent }
        var base: String { url.deletingPathExtension().lastPathComponent }
    }

    // Strip only subtitle qualifiers. A longer sibling movie name takes precedence,
    // even when its final component could itself be a language (e.g. Movie.en.mp4).
    private static func matches(_ base: String, stem: String, titles: Set<String>) -> Bool {
        if base == stem { return true }
        guard base.hasPrefix(stem + ".") else { return false }
        var prefix = base
        while prefix != stem {
            guard !titles.contains(prefix), let dot = prefix.lastIndex(of: ".") else { return false }
            let tag = String(prefix[prefix.index(after: dot)...]).replacingOccurrences(of: "_", with: "-")
            let tags = tag.split(whereSeparator: { "&+-".contains($0) })
            let bilingual = tags.count == 2 && tags.allSatisfy { languages[String($0)] != nil }
            guard bilingual || languages[tag] != nil || variants.contains(tag)
                    || tag.range(of: #"^[a-z]{2,3}(-[a-z]{2,4}){0,2}$"#, options: .regularExpression) != nil
            else { return false }
            prefix.removeSubrange(dot...)
        }
        return true
    }

    static func discover(_ movie: Movie, key: String) async -> [File] {
        let stem = movie.name.lowercased()
        // Only history entries verified against this file's size and timestamp qualify.
        // Preserve the most recent selection and merge copies from all verified mounts.
        for id in movie.migratableSubtitleIDs {
            if Task.isCancelled { return [] }
            do { try migrate(from: digest(id), to: key) }
            catch { break } // Leave the old data intact for another attempt.
        }
        func list(_ directory: URL, imported: Bool) -> [File] {
            var result: [File] = []
            NSFileCoordinator().coordinate(readingItemAt: directory, options: .withoutChanges, error: nil) { url in
                guard let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                               options: [.skipsHiddenFiles]) else { return }
                let titles = Set(files.compactMap { file -> String? in
                    guard !imported, file.lastPathComponent.lowercased().hasPrefix(stem + "."),
                          !formats.contains(file.pathExtension.lowercased()),
                          Movie.isVideoURL(file) else { return nil }
                    return file.deletingPathExtension().lastPathComponent.lowercased()
                })
                for file in files where formats.contains(file.pathExtension.lowercased()) {
                    let candidate = File(url: file, imported: imported)
                    let base = candidate.base.lowercased()
                    guard imported || matches(base, stem: stem, titles: titles) else { continue }
                    let flags = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    if flags?.isRegularFile == true, flags?.isSymbolicLink != true {
                        result.append(File(url: directory.appendingPathComponent(file.lastPathComponent), imported: imported))
                    }
                }
            }
            return result
        }
        let siblings = list(movie.url.deletingLastPathComponent(), imported: false)
        let local = folder(key)
        let prior = FileManager.default.fileExists(atPath: local.path) ? list(local, imported: true) : []
        let ordered = siblings.sorted {
            func priority(_ file: File) -> Int {
                if file.base.lowercased() == stem { return 0 }
                let lang = file.base.lowercased().dropFirst(stem.count + 1)
                if ["zh", "chs", "cht", "chi", "中", "简", "繁"].contains(where: { lang.hasPrefix($0) }) { return 1 }
                return 2
            }
            let a = priority($0), b = priority($1)
            return a == b ? $0.id < $1.id : a < b
        }
        return ordered + prior.sorted { $0.id < $1.id }
    }

    private static func store(_ data: Data, named source: URL, for key: String) throws -> File {
        let directory = folder(key)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let stem = source.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let name = index == 1 ? source.lastPathComponent : "\(stem) \(index).\(ext)"
            let destination = directory.appendingPathComponent(name)
            if !manager.fileExists(atPath: destination.path) {
                // Never replace a different import, even if another writer raced us.
                try data.write(to: destination, options: .withoutOverwriting)
                return File(url: destination, imported: true)
            }
            let info = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            if info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == data.count,
               try SubtitleScript.readData(from: destination) == data {
                return File(url: destination, imported: true)
            }
            index += 1
        }
    }

    private static func migrate(from oldKey: String, to key: String) throws {
        let manager = FileManager.default
        let defaults = UserDefaults.standard
        let oldFolder = folder(oldKey)
        let oldPreference = "subtitle.movie." + oldKey
        let preference = "subtitle.movie." + key
        var renamed: [String: String] = [:]
        let hasFolder = manager.fileExists(atPath: oldFolder.path)
        if hasFolder {
            let contents = try manager.contentsOfDirectory(at: oldFolder, includingPropertiesForKeys: nil)
            for source in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      (info.fileSize ?? 0) <= SubtitleScript.byteLimit, formats.contains(source.pathExtension.lowercased())
                else { throw Failure.format }
                let stored = try store(SubtitleScript.readData(from: source), named: source, for: key)
                renamed[File(url: source, imported: true).id] = stored.id
            }
        }
        if defaults.data(forKey: preference) == nil, let data = defaults.data(forKey: oldPreference) {
            var value = try JSONDecoder().decode(SubtitlePreference.self, from: data)
            value.primary = renamed[value.primary] ?? value.primary
            value.secondary = value.secondary.map { renamed[$0] ?? $0 }
            defaults.set(try JSONEncoder().encode(value), forKey: preference)
        }
        // Retire the path-only data only after the new copies and preference are in place.
        if hasFolder { try manager.removeItem(at: oldFolder) }
        defaults.removeObject(forKey: oldPreference)
    }

    // The picker grants temporary access. Keep only a validated subtitle copy in
    // Application Support, never in Documents or in the mounted source folder.
    static func read(_ url: URL, importingFor key: String? = nil) async throws -> (Data, File) {
        let ext = url.pathExtension.lowercased()
        guard formats.contains(ext) else { throw Failure.format }
        let scoped = key != nil && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error>?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { actual in
            result = Result {
                let metadata = try actual.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { throw Failure.format }
                guard (metadata.fileSize ?? 0) <= SubtitleScript.byteLimit else { throw Failure.large }
                return try SubtitleScript.readData(from: actual)
            }
        }
        if let error { throw error }
        guard let result else { throw Failure.unreadable }
        let data = try result.get()
        try Task.checkCancellation()
        let script = try SubtitleScript.prepare(data, extension: ext)
        try Task.checkCancellation()
        if let key { return (script, try store(data, named: url, for: key)) }
        return (script, File(url: url, imported: false))
    }

    enum Failure: LocalizedError {
        case large, format, unreadable
        var errorDescription: String? {
            switch self {
            case .large: "字幕文件不能超过 16 MB。"
            case .format: "请选择 SRT、VTT、ASS 或 SSA 字幕文件。"
            case .unreadable: "无法读取字幕文件。"
            }
        }
    }
}

/// A selected sidecar gets a private, short-lived file. This avoids depending on
/// a file provider's URL once its coordinated-read block has returned, and keeps
/// non-UTF8 scripts usable without ever changing the source or the imported copy.
private final class SubtitleInput: Sendable {
    let url: URL
    init(_ bytes: Data, ext: String) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try bytes.write(to: url, options: .withoutOverwriting)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    static func make(_ url: URL, importingFor key: String? = nil) async throws -> (SubtitleInput, SubtitleFiles.File) {
        let (bytes, file) = try await SubtitleFiles.read(url, importingFor: key)
        try Task.checkCancellation()
        return (try SubtitleInput(bytes, ext: url.pathExtension.lowercased()), file)
    }
}

@MainActor
final class SubtitleController: ObservableObject {
    struct Track: Identifiable {
        let id: String
        let title: String
        let detail: String
        let url: URL?
        let nativeID: String?
        let isDefault: Bool
        let isStyled: Bool
        var isImported: Bool { id.hasPrefix("import/") }

        fileprivate init(_ file: SubtitleFiles.File, movie: Movie) {
            id = file.id
            url = file.url
            nativeID = nil
            isDefault = false
            isStyled = ["ass", "ssa"].contains(file.url.pathExtension.lowercased())
            let name = file.base
            let variant = file.imported ? name : String(name.dropFirst(movie.name.count + 1))
            let tag = variant.lowercased().replacingOccurrences(of: "_", with: "-")
            title = SubtitleFiles.languages[tag] ?? (variant.isEmpty ? "同名字幕" : variant)
            detail = (file.imported ? "导入" : "外挂") + " · " + file.url.pathExtension.uppercased()
        }

        fileprivate init?(info: [String: String], prefix: String) {
            guard info[prefix + "type"] == "sub", info[prefix + "external"] != "yes",
                  let sid = info[prefix + "id"], Int(sid) != nil else { return nil }
            let lang = (info[prefix + "lang"] ?? "").lowercased()
            let label = info[prefix + "title"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let codec = info[prefix + "codec"]?.lowercased() ?? ""
            let language = SubtitleFiles.languages[lang] ?? ((lang == "" || lang == "und") ? "字幕 \(sid)" : lang)
            title = label.isEmpty ? language : label
            id = "track/\(sid)/\(lang)"
            detail = "内嵌 · \(sid)" + (codec.isEmpty ? "" : " · " + codec.uppercased())
            nativeID = sid
            isDefault = info[prefix + "default"] == "yes"
            isStyled = codec == "ass" || codec == "ssa"
            url = nil
        }
    }

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var primary = ""
    @Published private(set) var secondary: String?
    @Published private(set) var loading = false
    @Published var errorText: String?
    @Published var isPickingFile = false
    @Published var delay = 0.0 {
        didSet {
            if delay != oldValue { applyDelay() }
            if !loading { save() }
        }
    }
    @Published var style: SubtitleStyle = {
        guard let data = UserDefaults.standard.data(forKey: "subtitle.style"),
              let style = try? JSONDecoder().decode(SubtitleStyle.self, from: data) else { return SubtitleStyle() }
        return style
    }() {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(style), forKey: "subtitle.style")
            // Moving an appearance control is an explicit choice to restyle this track.
            // A saved SRT style, adjusting delay, or enabling PNG must never flatten ASS.
            var previous = oldValue
            previous.includeInPNG = style.includeInPNG
            guard previous != style else { return }
            for track in tracks where track.isStyled && (track.id == primary || track.id == secondary) {
                if style.usesDefaultAppearance { customized.remove(track.id) }
                else { customized.insert(track.id) }
            }
            applyAppearance()
            if !loading { save() }
        }
    }

    private weak var player: MPVPlayer?
    private var movie: Movie?
    private var key = ""
    private var task: Task<Void, Never>?
    private var mounted: [String: (sid: String, input: SubtitleInput)] = [:]
    private var customized = Set<String>()
    private var clearance = 0.0
    private var lastSettings: [String: String] = [:]
    var isEnabled: Bool { !primary.isEmpty }
    private var preferenceKey: String { "subtitle.movie." + key }

    func attach(to player: MPVPlayer, movie: Movie) {
        detach()
        self.player = player
        self.movie = movie
        key = SubtitleFiles.key(for: movie)
        let key = self.key
        loading = true
        delay = 0
        task = Task { [weak self, weak player] in
            guard let player, !Task.isCancelled else { return }
            async let files = SubtitleFiles.discover(movie, key: key)
            let native = await Self.embeddedTracks(player)
            let siblings = await files.map { Track($0, movie: movie) }
            guard let self, !Task.isCancelled, self.player === player, self.key == key else { return }
            self.tracks = siblings + native
            let stored = UserDefaults.standard.data(forKey: self.preferenceKey)
                .flatMap { try? JSONDecoder().decode(SubtitlePreference.self, from: $0) }
            let best = siblings.first ?? native.first(where: { $0.isDefault }) ?? native.first
            let primary: String
            if let choice = stored?.primary, choice.isEmpty || self.tracks.contains(where: { $0.id == choice }) {
                primary = choice
            } else {
                primary = best?.id ?? ""
            }
            self.delay = stored?.delay ?? 0
            self.customized = self.style.usesDefaultAppearance ? [] : Set(stored?.customized ?? [])
            self.select(primary, second: stored?.secondary, remember: false)
        }
    }

    private static func embeddedTracks(_ player: MPVPlayer) async -> [Track] {
        let values = await player.read(["track-list/count"])
        guard let raw = values["track-list/count"], let count = Int(raw), count > 0, !Task.isCancelled else { return [] }
        let prefixes = (0..<min(count, 512)).map { "track-list/\($0)/" }
        let fields = ["type", "external", "id", "title", "lang", "codec", "default"]
        let info = await player.read(prefixes.flatMap { prefix in fields.map { prefix + $0 } })
        return prefixes.compactMap { Track(info: info, prefix: $0) }
    }

    func detach() {
        task?.cancel()
        task = nil
        player?.set("secondary-sid", "no")
        player?.set("sid", "no")
        player = nil
        movie = nil
        key = ""
        tracks = []
        primary = ""
        secondary = nil
        mounted.removeAll()
        customized.removeAll()
        lastSettings.removeAll()
        loading = false
        errorText = nil
        isPickingFile = false
    }

    func importFile(_ file: URL) {
        guard let movie else { return }
        let key = self.key
        task?.cancel()
        loading = true
        errorText = nil
        task = Task { [weak self] in
            do {
                let (input, imported) = try await SubtitleInput.make(file, importingFor: key)
                guard !Task.isCancelled, let self, self.key == key else { return }
                self.tracks.removeAll { $0.id == imported.id }
                self.tracks.append(Track(imported, movie: movie))
                self.select(imported.id, prepared: input)
            } catch {
                guard !Task.isCancelled, let self, self.key == key else { return }
                self.loading = false
                self.errorText = error.localizedDescription
            }
        }
    }

    func removeImport(_ track: Track) {
        guard !loading, movie != nil, track.isImported, let url = track.url,
              tracks.contains(where: { $0.id == track.id && $0.url == url }) else { return }
        do {
            try SubtitleFiles.removeImport(url, key: key)
        } catch {
            errorText = "无法移除字幕副本，请重试。"
            return
        }
        errorText = nil
        tracks.removeAll { $0.id == track.id }
        customized.remove(track.id)
        if primary == track.id { select(secondary ?? "") }
        else if secondary == track.id { select(primary) }
        else { save() }
    }

    func select(_ id: String, second: String? = nil, remember: Bool = true) {
        select(id, second: second, remember: remember, prepared: nil)
    }

    private func select(_ id: String, second: String? = nil, remember: Bool = true, prepared: SubtitleInput?) {
        task?.cancel()
        guard let player else { return }
        errorText = nil
        let first = tracks.first { $0.id == id }
        let other = tracks.first { $0.id == second && $0.id != id && first != nil }
        let selected = [first, other].compactMap { $0 }
        player.set("secondary-sid", "no")
        if primary != id || !remember { player.set("sid", "no") }
        primary = first?.id ?? ""
        secondary = other?.id
        // Only the selected tracks may retain a demuxer and temporary file.
        for key in Array(mounted.keys) where !selected.contains(where: { $0.id == key }) {
            if let entry = mounted.removeValue(forKey: key) { player.command(["sub-remove", entry.sid]) }
        }
        applyDelay()
        applyAppearance()
        guard let first else {
            loading = false
            if remember { save() }
            return
        }
        loading = true
        task = Task { [weak self, weak player] in
            guard !Task.isCancelled, let self, let player, self.player === player else { return }
            for track in selected {
                do {
                    let sid = try await self.resolve(track, prepared: track.id == first.id ? prepared : nil, player: player)
                    guard !Task.isCancelled, self.player === player else { return }
                    player.set(track.id == first.id ? "sid" : "secondary-sid", sid)
                } catch {
                    guard !Task.isCancelled, self.player === player else { return }
                    self.errorText = error.localizedDescription
                    if track.id == self.primary { self.primary = "" }
                    self.secondary = nil
                    break
                }
            }
            guard !Task.isCancelled, self.player === player else { return }
            self.loading = false
            if remember && self.errorText == nil { self.save() }
        }
    }

    private func resolve(_ track: Track, prepared: SubtitleInput?, player: MPVPlayer) async throws -> String {
        if let sid = track.nativeID ?? mounted[track.id]?.sid { return sid }
        guard let url = track.url else { throw SubtitleFiles.Failure.unreadable }
        let input: SubtitleInput
        if let prepared { input = prepared }
        else { input = try await SubtitleInput.make(url).0 }
        try Task.checkCancellation()
        // sub-add runs on the MPV serial queue. Wait for the new track before
        // addressing it. Never assume an mpv SID equals its track-list index.
        guard await player.run(["sub-add", input.url.path, "auto", track.title]) else { throw SubtitleReadError.invalid }
        try Task.checkCancellation()
        let fields = await player.read(["track-list/count"])
        guard let raw = fields["track-list/count"], let count = Int(raw), count > 0 else { throw SubtitleReadError.invalid }
        try Task.checkCancellation()
        let base = "track-list/\(count - 1)/"
        let meta = await player.read([base + "id", base + "type", base + "external-filename"])
        try Task.checkCancellation()
        guard meta[base + "type"] == "sub", let sid = meta[base + "id"], Int(sid) != nil,
              let path = meta[base + "external-filename"], path.hasSuffix("/" + input.url.lastPathComponent)
        else { throw SubtitleReadError.invalid }
        mounted[track.id] = (sid, input)
        return sid
    }

    func resetPreferences() {
        customized.removeAll()
        style = SubtitleStyle()
        delay = 0
        applyAppearance()
    }

    private func set(_ property: String, _ value: String) {
        guard let player, lastSettings[property] != value else { return }
        lastSettings[property] = value
        player.set(property, value)
    }

    private func applyDelay() {
        set("sub-delay", String(delay))
        set("secondary-sub-delay", String(delay))
    }

    func updateClearance(_ fraction: Double) {
        guard fraction.isFinite, fraction != clearance else { return }
        clearance = fraction
        applyPosition()
    }

    private func applyPosition() {
        let lift = max(style.lift, clearance)
        set("sub-pos", String(100 * (1 - min(0.80, lift))))
    }

    private func applyAppearance() {
        set("sub-ass-override", customized.contains(primary) ? "force" : "no")
        // A second unpositioned ASS track would overlap dialogue at the bottom.
        // Allow mpv's top placement while preserving embedded styles and signs.
        set("secondary-sub-ass-override", customized.contains(secondary ?? "") ? "force" : "yes")
        set("secondary-sub-pos", "0")
        set("sub-font-size", String(34 * style.size))
        set("sub-margin-y", "0")
        set("sub-outline-size", style.outline ? "1.5" : "0")
        let color: String
        switch style.ink {
        case .white: color = "#FFFFFF"
        case .warm: color = "#FFEB94"
        case .blue: color = "#A8E3FF"
        case .green: color = "#BAFFC7"
        }
        set("sub-color", color)
        applyPosition()
    }

    private func save() {
        guard movie != nil else { return }
        let value = SubtitlePreference(primary: primary, secondary: secondary, delay: delay,
                                       customized: customized.sorted())
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: preferenceKey)
    }
}
