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

    func set(_ name: String, _ value: String) { settings[name] = value }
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
            defaults.set(oldStyle, forKey: "subtitle.style")
            try? files.removeItem(at: root)
        }

        @MainActor func waitForLoad() async throws {
            for _ in 0..<500 {
                if !controller.loading {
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
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(controller.tracks.count == 3 && player.settings["sid"] == "20")
        precondition(player.lastScript == Data(script.utf8) && player.settings["sub-ass-override"] == "no")
        controller.style.includeInPNG.toggle()
        precondition(player.settings["sub-ass-override"] == "no")
        controller.style.size = 1.35
        precondition(player.settings["sub-ass-override"] == "force")
        controller.resetPreferences()
        precondition(player.settings["sub-ass-override"] == "no")
        controller.select("")
        controller.attach(to: player, movie: movie)
        try await waitForLoad()
        precondition(!controller.isEnabled && player.settings["sid"] == "no")
        precondition(player.lastFile.map { !files.fileExists(atPath: $0.path) } == true)
        print("Verified MPV subtitle track routing, external files, font folder, style reset and preferences")
    }
}
