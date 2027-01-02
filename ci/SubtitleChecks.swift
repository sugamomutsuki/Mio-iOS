import Foundation

@main
@MainActor
struct SubtitleChecks {
    static func main() async throws {
        try checkLimits()
        let opening = #"""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, OutlineColour, Alignment
        Style: Signs,Anime Bold,60,&H00FFFFFF,&H00000000,7
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 1,0:00:00.10,0:00:02.00,Signs,,0,0,0,,{\an8\move(30,30,120,270)\fad(120,120)}{\kf40}早安\NGood morning, Mio
        Dialogue: 0,0:00:00.20,0:00:04.00,Signs,,0,0,0,,{\an7\p1}m 0 0 l 10 20{\pbo3\pos(10,20)} l 30 40
        """#
        let drawing = #"""
        [Events]
        Dialogue: 0,0:00:00.10,0:00:04.00,Default,,0,0,0,,{\an7\p1}m 0 0 l 10 20 l 30 40
        """#
        for ext in ["ass", "ssa"] {
            for script in [opening, drawing, opening.replacingOccurrences(of: "\n", with: "\r\n")] {
                for encoding: String.Encoding in [.utf8, .utf16, .utf32] {
                    let output = try SubtitleScript.prepare(script.data(using: encoding)!, extension: ext)
                    precondition(output == Data(script.utf8), "ASS formatting changed")
                }
            }
        }

        let sample = "00:00.000 --> 00:03.000 align:start\nA --> B\n-->\n00:01 --> 右边\n再见"
        let legacy = Data("1\n00:00:00,000 --> 00:00:01,000\n".utf8) + Data([0xc4, 0xe3, 0xba, 0xc3])
        let decoded = try SubtitleScript.prepare(legacy, extension: "SRT")
        precondition(String(decoding: decoded, as: UTF8.self).hasSuffix("你好"))
        let legacySamples: [([UInt8], String)] = [
            ([0xc1, 0x63, 0xc5, 0xe9, 0xa4, 0xa4, 0xa4, 0xe5], "繁體中文"),
            ([0x82, 0xb1, 0x82, 0xf1, 0x82, 0xc9, 0x82, 0xbf, 0x82, 0xcd], "こんにちは")
        ]
        for (bytes, text) in legacySamples {
            let line = Data("1\n00:00:00,000 --> 00:00:01,000\n".utf8) + Data(bytes)
            let result = try SubtitleScript.prepare(line, extension: "srt")
            precondition(String(decoding: result, as: UTF8.self).hasSuffix(text))
        }
        for ext in ["vtt", "srt"] {
            let output = try SubtitleScript.prepare(Data(sample.utf8), extension: ext)
            precondition(output == Data(sample.utf8))
        }
        for (input, ext) in [("00:90:00,000 --> 00:00:01,000\nBad", "srt"),
                             ("[Events]\nComment: ignored", "ass"), (sample, "ass"), (drawing, "txt")] {
            precondition((try? SubtitleScript.prepare(Data(input.utf8), extension: ext)) == nil)
        }
        try await checkSelection(script: opening)
        print("Verified subtitle read limits, encoding conversion and intact ASS styles, karaoke, movement and drawings")
    }

    private static func checkLimits() throws {
        let manager = FileManager.default
        let url = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(SubtitleScript.byteLimit))
        let count = try SubtitleScript.readData(from: url).count
        precondition(count == SubtitleScript.byteLimit)
        try file.truncate(atOffset: UInt64(SubtitleScript.byteLimit + 1))
        do {
            _ = try SubtitleScript.readData(from: url)
            preconditionFailure("Accepted more than 16 MiB")
        } catch SubtitleReadError.oversized {}
    }
}

// Host-side control-path checks. A small in-memory track list verifies the exact
// commands and files sent to the renderer, independent of iPhone GPU availability.
@MainActor
final class MPVPlayer {
    private var entries = [
        ["type": "video", "id": "1"],
        ["type": "audio", "id": "1"],
        ["type": "sub", "id": "3", "codec": "subrip", "lang": "eng"],
        ["type": "sub", "id": "7", "codec": "ass", "lang": "chs", "default": "yes"]
    ]
    private var nextID = 20
    private(set) var settings: [String: String] = [:]
    private(set) var lastScript: Data?
    private(set) var lastFile: URL?

    private(set) var selections: [String] = []
    func set(_ name: String, _ value: String) {
        settings[name] = value
        if name == "sid" { selections.append(value) }
    }
    func command(_ args: [String]) {
        precondition(args.count == 2 && args[0] == "sub-remove")
        entries.removeAll { $0["external"] == "yes" && $0["id"] == args[1] }
    }

    func run(_ args: [String]) async -> Bool {
        guard args.count == 4, args[0] == "sub-add", args[2] == "auto" else { return false }
        let url = URL(fileURLWithPath: args[1])
        guard let bytes = try? Data(contentsOf: url) else { return false }
        lastScript = bytes
        lastFile = url
        entries.append(["type": "sub", "id": String(nextID), "external": "yes", "external-filename": args[1]])
        nextID += 1
        return true
    }

    func read(_ names: [String]) async -> [String: String] {
        var result = ["track-list/count": String(entries.count)]
        for (index, track) in entries.enumerated() {
            for (name, value) in track { result["track-list/\(index)/\(name)"] = value }
        }
        return result.filter { names.contains($0.key) }
    }
}

private extension SubtitleChecks {
    static func checkSelection(script: String) async throws {
        let files = FileManager.default
        let id = UUID().uuidString
        let root = files.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let movie = Movie(id: id, url: root.appendingPathComponent("Film.mkv"),
                          size: 1, modified: Date(), rootID: id, parentID: id)
        let key = "subtitle.movie." + SubtitleFiles.key(for: movie)
        let defaults = UserDefaults.standard
        let oldStyle = defaults.data(forKey: "subtitle.style")
        defaults.removeObject(forKey: "subtitle.style")
        let controller = SubtitleController()
        let player = MPVPlayer()
        defer {
            controller.detach()
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: SubtitleFiles.locationKey(movie, id: movie.id))
            defaults.set(oldStyle, forKey: "subtitle.style")
            try? files.removeItem(at: root)
            try? files.removeItem(at: SubtitleFiles.folder(SubtitleFiles.key(for: movie)))
        }

        @MainActor func waitForLoad() async throws {
            for _ in 0..<500 {
                if !controller.loading && !controller.discovering {
                    precondition(controller.errorText == nil, controller.errorText ?? "Subtitle error")
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            fatalError("Timed out loading test subtitles")
        }

        let fonts = root.appendingPathComponent("Fonts", isDirectory: true)
        try files.createDirectory(at: fonts, withIntermediateDirectories: true)
        try Data([0]).write(to: fonts.appendingPathComponent("fake.ttf"))
        precondition(SubtitleFiles.fontsDirectory(for: movie.url) != nil)
        let fallbackRoot = root.appendingPathComponent("MioFonts", isDirectory: true)
        try files.createDirectory(at: fallbackRoot, withIntermediateDirectories: true)
        let fallback = fallbackRoot.appendingPathComponent(SubtitleFontDirectory.fileName)
        try Data([1]).write(to: fallback)
        var temporary: URL?
        do {
            let collection = SubtitleFontDirectory(video: movie.url, fallback: fallback)
            guard let directory = collection.url else { fatalError("Missing font directory") }
            temporary = directory
            try withExtendedLifetime(collection) {
                let items = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                let values = try items.compactMap { try Data(contentsOf: $0).first }.sorted()
                precondition(values == [0, 1])
            }
        }
        if let temporary { precondition(!files.fileExists(atPath: temporary.path)) }
        let alias = fonts.appendingPathComponent("linked.ttf")
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        precondition(SubtitleFiles.fontsDirectory(for: movie.url) == nil)
        let onlyFallback = SubtitleFontDirectory(video: movie.url, fallback: fallback)
        precondition(onlyFallback.url?.path == fallbackRoot.path)
        print("PASS • Sidecar fonts coexist with bundled fallback, unsafe packs are skipped")

        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.tracks.count == 2 && player.settings["sid"] == "7")
        let other = controller.tracks.first { $0.nativeID == "3" }
        controller.select(controller.primary, second: other?.id)
        try await waitForLoad()
        precondition(player.settings["secondary-sid"] == "3")
        controller.delay = -0.4
        precondition(player.settings["sub-delay"] == "-0.4" && player.settings["secondary-sub-delay"] == "-0.4")
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.delay == -0.4 && player.settings["secondary-sid"] == "3")

        defaults.removeObject(forKey: key)
        let sub = root.appendingPathComponent("Film.chs&jpn.ass")
        try Data(script.utf8).write(to: sub)
        try Data(script.utf8).write(to: root.appendingPathComponent("Film.2.ass"))
        let before = player.selections.count
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.tracks.count == 3 && player.settings["sid"] == "20")
        precondition(player.selections.dropFirst(before).filter { $0 != "no" } == ["7", "20"])
        precondition(player.lastScript == Data(script.utf8) && player.settings["sub-ass-override"] == "no")
        controller.style.includeInPNG.toggle()
        precondition(player.settings["sub-ass-override"] == "no")
        controller.style.lift = 0.24
        precondition(player.settings["sub-ass-override"] == "yes")
        controller.style.lift = 0.06
        precondition(player.settings["sub-ass-override"] == "no")
        controller.style.size = 1.35
        precondition(player.settings["sub-ass-override"] == "force")
        controller.resetPreferences()
        precondition(player.settings["sub-ass-override"] == "no")
        controller.select(controller.primary, second: other?.id)
        try await waitForLoad()
        controller.select("track/7/chs")
        try await waitForLoad()
        precondition(player.settings["sid"] == "7" && player.settings["secondary-sid"] == "3")
        controller.importFile(sub)
        try await waitForLoad()
        precondition(controller.primary.hasPrefix("import/") && player.settings["secondary-sid"] == "3")
        controller.select("")
        let off = player.selections.count
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(!controller.isEnabled && player.settings["sid"] == "no")
        precondition(player.selections.dropFirst(off).allSatisfy { $0 == "no" })
        precondition(player.lastFile.map { !files.fileExists(atPath: $0.path) } == true)
        defaults.removeObject(forKey: key)
        try files.removeItem(at: SubtitleFiles.folder(SubtitleFiles.key(for: movie)))
        try Data().write(to: sub)
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.primary == "track/7/chs" && player.settings["sid"] == "7")
        print("PASS • Native startup, automatic subtitle fallback, dual tracks and ASS positioning")

        let previous = Movie(id: movie.id, url: movie.url, size: movie.size, modified: movie.modified,
                             rootID: id, parentID: id, storageID: "previous/" + id)
        let previousKey = SubtitleFiles.key(for: previous)
        let previousFolder = SubtitleFiles.folder(previousKey)
        defer {
            defaults.removeObject(forKey: "subtitle.movie." + previousKey)
            try? files.removeItem(at: previousFolder)
        }
        try files.createDirectory(at: previousFolder, withIntermediateDirectories: true)
        try Data("1\n00:00:00,000 --> 00:00:02,000\nHello".utf8).write(to: previousFolder.appendingPathComponent("Saved.srt"))
        defaults.set(Data(#"{"primary":"import/Saved.srt","delay":0.9}"#.utf8), forKey: "subtitle.movie." + previousKey)
        SubtitleFiles.rememberLocation(for: previous)
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.primary == "import/Saved.srt" && controller.delay == 0.9)
        precondition(defaults.string(forKey: SubtitleFiles.locationKey(movie, id: movie.id)) == SubtitleFiles.key(for: movie))
        print("PASS • A renamed mount preserves imported subtitle selection and delay")
        print("Verified MPV subtitle track routing, external files, font folder, style reset and preferences")
    }
}
