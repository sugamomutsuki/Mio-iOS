import Foundation
import CoreFoundation

enum SubtitleReadError: LocalizedError {
    case oversized, invalid

    var errorDescription: String? {
        switch self {
        case .oversized: "字幕文件过大，请选择不超过 16 MB 的文本字幕。"
        case .invalid: "未找到可用字幕，请检查文件格式、时间码或字符编码。"
        }
    }
}

/// Recognize a local text track and, if necessary, transcode its *whole* contents.
/// libmpv and libass handle timing, animation, layout, karaoke and vector drawing.
/// Do not turn ASS into plain-text cues, even for an all-drawing track.
enum SubtitleScript {
    static let byteLimit = 16 * 1024 * 1024

    // File providers can report stale sizes. Read at most one byte beyond the limit.
    static func readData(from url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let remaining = byteLimit - data.count
            let count = min(64 * 1024, remaining + 1)
            guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { return data }
            guard chunk.count <= remaining else { throw SubtitleReadError.oversized }
            data.append(chunk)
        }
    }

    static func prepare(_ data: Data, `extension` ext: String) throws -> Data {
        guard data.count <= byteLimit else { throw SubtitleReadError.oversized }
        guard let content = decode(data), !content.utf8.contains(0) else { throw SubtitleReadError.invalid }
        let input = content.utf8.starts(with: [0xef, 0xbb, 0xbf]) ? String(content.dropFirst()) : content
        let format = ext.lowercased()
        let styled = format == "ass" || format == "ssa"
        guard styled || format == "srt" || format == "vtt" else { throw SubtitleReadError.invalid }
        var inEvents = false
        var valid = false
        input.enumerateLines { line, stop in
            if Task.isCancelled { stop = true; return }
            if styled {
                let prefix = line.drop(while: { $0 == " " || $0 == "\t" }).prefix(10)
                let header = String(prefix).lowercased()
                if header.hasPrefix("[") { inEvents = header.hasPrefix("[events]") }
                if inEvents && header.hasPrefix("dialogue:") { valid = true }
            } else if let arrow = line.range(of: "-->"),
                      let start = timestamp(line[..<arrow.lowerBound]),
                      let endText = line[arrow.upperBound...].split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first,
                      let end = timestamp(endText), end > start {
                valid = true
            }
            if valid { stop = true }
        }
        try Task.checkCancellation()
        guard valid else { throw SubtitleReadError.invalid }
        // Keep every override, style, font attachment and line break in the original script.
        return Data(input.utf8)
    }

    private static func timestamp(_ value: Substring) -> Double? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let minutes = Int(parts[parts.count - 2]), (0..<60).contains(minutes),
              let seconds = Double(parts[parts.count - 1].replacingOccurrences(of: ",", with: ".")),
              seconds.isFinite, seconds >= 0, seconds < 60 else { return nil }
        let hours: Int? = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, hours >= 0, hours < 100_000 else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) {
            return String(data: data, encoding: .utf32)
        }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        let sample = data.prefix(256)
        if sample.contains(0) {
            var even = 0, odd = 0
            for (index, value) in sample.enumerated() where value == 0 {
                if index.isMultiple(of: 2) { even += 1 } else { odd += 1 }
            }
            if max(even, odd) >= 4 && min(even, odd) * 3 < max(even, odd) {
                return String(data: data, encoding: odd > even ? .utf16LittleEndian : .utf16BigEndian)
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let big5 = CFStringConvertIANACharSetNameToEncoding("Big5" as CFString)
        // Most Big5 and Shift-JIS byte sequences also decode as GB18030. Prefer
        // a strict, readable decode and retain GB18030 when evidence is tied.
        let encodings = [gb, big5].map {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding($0))
        } + [.shiftJIS]
        var best: String?
        var score = Int.min
        for encoding in encodings {
            guard let decoded = String(data: data, encoding: encoding) else { continue }
            let candidate = readability(decoded, japanese: encoding == .shiftJIS)
            if candidate > score {
                best = decoded
                score = candidate
            }
        }
        return best
    }

    // Ignore ASCII timing, drawing commands and style names. Score only a
    // bounded sample of dialogue. Half-width kana alone can be misread GB text.
    private static let frequent = Set((
        "的了我你他她它們们是不在有這这那來来要就也會会到說说和都好看去還还對对嗎吗吧啊呢麼么什沒没" +
        "如能為为很想知道可讓让給给一二三個个大人時时候後后再見见世界愛爱早安日月本語语文中簡简繁體体字幕測测試试，。！？、…「」"
    ).unicodeScalars)

    private static func readability(_ text: String, japanese: Bool) -> Int {
        var result = 0, count = 0
        for scalar in text.unicodeScalars where !scalar.isASCII {
            switch scalar.value {
            case 0xFFFD, 0x80...0x9F, 0xE000...0xF8FF: result -= 8
            case 0xFF61...0xFF9F: result -= 2
            case 0x3041...0x30FF where japanese: result += 3
            default: if frequent.contains(scalar) { result += 3 }
            }
            count += 1
            if count == 4096 { break }
        }
        return result
    }
}
