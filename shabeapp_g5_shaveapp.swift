import AppKit
import ApplicationServices
import AVFAudio
import Carbon
import Combine
import CoreGraphics
import CoreMedia
import Foundation
import FoundationModels
import ServiceManagement
import Speech
import SwiftUI

// MARK: - Debug Log

import AVFoundation

enum DebugLog {
    static let base = URL.applicationSupportDirectory.appendingPathComponent("local.shaveapp.app")
    enum Event: String { case launch, accessibility, loginFailure, noFinal, partialOnly, emptyAfterRules, analysisFailed, timedOut, pasteEvent, copyOnly, clipboardBlocked, sessionReleased, sessionRetained }
    static func memorySample(used: Int, reserved: Int) {
        let path = base.appendingPathComponent("memory-samples.tsv")
        let line = Data(("\(used)\t\(reserved)\n").utf8)
        if !FileManager.default.fileExists(atPath: path.path) {
            try? line.write(to: path, options: .atomic)
            return
        }
        guard let file = try? FileHandle(forWritingTo: path) else { return }
        defer { try? file.close() }
        do {
            let size = try file.seekToEnd()
            if size >= 65536 { return }
            try file.write(contentsOf: line)
        } catch {}
    }

    static func diag(_ fields: [String: String]) {
        let url = base.appendingPathComponent("events-diag.tsv")
        let ordered = ["seq", "stage", "trigger", "axTrusted", "pidPresent", "initAX", "initRole", "currAX", "currRole", "sameWin", "sameRole", "cfEq", "hudInterim", "hudFinal", "lenBucket", "pressMs", "stopMs", "result", "outcome", "restore"]
        let line = ordered.map { k in "\(k)=\(fields[k] ?? "-")" }.joined(separator: "\t") + "\n"
        let data = Data(line.utf8)
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
                return
            }
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            if try h.seekToEnd() + UInt64(data.count) > 131072 {
                try Data(contentsOf: url).write(to: url.appendingPathExtension("1"), options: .atomic)
                try h.truncate(atOffset: 0)
                try h.seek(toOffset: 0)
            }
            try h.write(contentsOf: data)
        } catch {}
    }

    static func write(_ event: Event) {
        let url = base.appendingPathComponent("events.log")
        let data = Data((event.rawValue + "\n").utf8)
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
                return
            }
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            if try h.seekToEnd() + UInt64(data.count) > 65536 {
                try Data(contentsOf: url).write(to: url.appendingPathExtension("1"), options: .atomic)
                try h.truncate(atOffset: 0)
                try h.seek(toOffset: 0)
            }
            try h.write(contentsOf: data)
        } catch {}
    }
}

struct ExactRule: Codable, Identifiable, Equatable {
    var id: String { "\(from)=>\(to)" }
    let from: String
    let to: String

    enum CodingKeys: String, CodingKey {
        case from, to
    }
}

struct RegexRule: Codable {
    let pattern: String
    let to: String
}

struct ReplaceDict: Codable {
    var exact_rules: [ExactRule]
    var regex_rules: [RegexRule]?
    var schema_version: Int? = nil
    var base_dict_enabled: Bool? = nil
}

@MainActor
final class LocalPostProcessor {
    static let maxExactRules = 10_000
    let dictURL: URL
    private let legacy: URL?
    private let baseRules: [(String,String)]
    private(set) var fillerRemovalEnabled: Bool
    private(set) var locked = true
    private var original: Data?
    private var model = ReplaceDict(exact_rules: [])
    var exactRules: [ExactRule] { model.exact_rules }
    var regexRuleCount: Int { model.regex_rules?.count ?? 0 }
    var ruleCount: Int { exactRules.count + regexRuleCount }
    var baseRuleCount: Int { (model.base_dict_enabled ?? true) ? baseRules.count : 0 }
    var baseDictEnabled: Bool { model.base_dict_enabled ?? true }
    var aiHintTerms: [String] { exactRules.map { $0.to } }
    private(set) var snapshot = Rules.empty

    init(dictURL: URL, legacy: URL? = nil, baseRules: [(String,String)] = [], fillerRemovalEnabled: Bool = false) {
        self.dictURL = dictURL
        self.legacy = legacy
        self.baseRules = baseRules.sorted { $0.0.count > $1.0.count }
        self.fillerRemovalEnabled = fillerRemovalEnabled
        try? reload()
    }

    func setFillerRemoval(_ enabled: Bool) {
        fillerRemovalEnabled = enabled
        if !locked, let compiled = try? compile(model) {
            snapshot = compiled
        } else {
            snapshot = Rules(baseExact: snapshot.baseExact,
                             compiledExact: snapshot.compiledExact,
                             compiledRegex: snapshot.compiledRegex,
                             removeFillers: enabled)
        }
    }

    func setBaseDictEnabled(_ enabled: Bool) throws {
        guard !locked else { throw CocoaError(.fileWriteNoPermission) }
        var next = model
        next.base_dict_enabled = enabled
        try save(next)
    }

    func preview(_ text: String) -> String {
        snapshot.apply(text)
    }

    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
    }

    private func compile(_ m: ReplaceDict) throws -> Rules {
        guard !m.exact_rules.contains(where: { $0.from.isEmpty }) else { throw CocoaError(.fileReadCorruptFile) }
        return Rules(baseExact: (m.base_dict_enabled ?? true) ? baseRules : [],
                     compiledExact: m.exact_rules.sorted { $0.from.count > $1.from.count }.map { ($0.from,$0.to) },
                     compiledRegex: try (m.regex_rules ?? []).map { (try NSRegularExpression(pattern: $0.pattern),$0.to) },
                     removeFillers: fillerRemovalEnabled)
    }

    func reload() throws {
        locked = true
        try FileManager.default.createDirectory(at: dictURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try read(dictURL)
        if data == nil, let legacy, let old = try read(legacy) {
            let before = try JSONDecoder().decode(ReplaceDict.self, from: old)
            _ = try compile(before)
            try old.write(to: dictURL, options: .withoutOverwriting)
            let copy = try Data(contentsOf: dictURL)
            let after = try JSONDecoder().decode(ReplaceDict.self, from: copy)
            guard copy == old, after.exact_rules.count == before.exact_rules.count,
                  after.regex_rules?.count == before.regex_rules?.count else { throw CocoaError(.fileReadCorruptFile) }
            data = copy
        }
        guard data != nil || original == nil else { throw CocoaError(.fileReadNoSuchFile) }
        let m = try data.map { try JSONDecoder().decode(ReplaceDict.self, from: $0) } ?? ReplaceDict(exact_rules: [])
        snapshot = try compile(m)
        original = data
        model = m
        locked = false
    }

    private func save(_ next: ReplaceDict) throws {
        guard !locked else { throw CocoaError(.fileWriteNoPermission) }
        locked = true
        let rules = try compile(next)
        guard try read(dictURL) == original else { throw CocoaError(.fileReadCorruptFile) }
        if let original {
            func backup(_ i: Int) -> URL { dictURL.appendingPathExtension("bak"+String(i)) }
            for i in [3,2] { try read(backup(i-1))?.write(to: backup(i), options: .atomic) }
            try original.write(to: backup(1), options: .atomic)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let data = try encoder.encode(next)
        try data.write(to: dictURL, options: original == nil ? .withoutOverwriting : .atomic)
        original = data
        model = next
        snapshot = rules
        locked = false
    }

    func upsertRule(from: String, to: String) throws {
        let f = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !t.isEmpty else { return }
        var next = model
        if let idx = next.exact_rules.firstIndex(where: { $0.from == f }) {
            next.exact_rules[idx] = ExactRule(from: f, to: t)
        } else {
            guard next.exact_rules.count < Self.maxExactRules else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            next.exact_rules.insert(ExactRule(from: f, to: t), at: 0)
        }
        try save(next)
    }

    func editRule(oldFrom: String, from: String, to: String) throws {
        let f = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !t.isEmpty else { return }
        var next = model
        if oldFrom == f {
            if let idx = next.exact_rules.firstIndex(where: { $0.from == f }) {
                next.exact_rules[idx] = ExactRule(from: f, to: t)
            } else {
                guard next.exact_rules.count < Self.maxExactRules else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                next.exact_rules.insert(ExactRule(from: f, to: t), at: 0)
            }
        } else {
            next.exact_rules.removeAll { $0.from == oldFrom }
            if let existingIdx = next.exact_rules.firstIndex(where: { $0.from == f }) {
                next.exact_rules[existingIdx] = ExactRule(from: f, to: t)
            } else {
                guard next.exact_rules.count < Self.maxExactRules else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                next.exact_rules.insert(ExactRule(from: f, to: t), at: 0)
            }
        }
        try save(next)
    }

    func removeRule(from: String) throws {
        var next = model
        next.exact_rules.removeAll { $0.from == from }
        try save(next)
    }

}

enum FillerFilter {
    private static let leadingPattern = try! NSRegularExpression(
        pattern: #"(^|[、。！？\s])(?:えーっと|えーと|えっと|あのー|あのぅ|うーんと|うーん|そのー|えー|あー|まー)(?=[、。！？\s]|$)"#
    )
    private static let dupCommaPattern = try! NSRegularExpression(pattern: #"、{2,}"#)
    private static let leadPunctPattern = try! NSRegularExpression(pattern: #"^[、,\s]+"#)
    private static let multiSpacePattern = try! NSRegularExpression(pattern: #"[ \t]{2,}"#)

    static func apply(_ text: String) -> String {
        var out = text
        let range1 = NSRange(out.startIndex..<out.endIndex, in: out)
        out = leadingPattern.stringByReplacingMatches(in: out, range: range1, withTemplate: "$1")
        let range2 = NSRange(out.startIndex..<out.endIndex, in: out)
        out = dupCommaPattern.stringByReplacingMatches(in: out, range: range2, withTemplate: "、")
        let range3 = NSRange(out.startIndex..<out.endIndex, in: out)
        out = leadPunctPattern.stringByReplacingMatches(in: out, range: range3, withTemplate: "")
        let range4 = NSRange(out.startIndex..<out.endIndex, in: out)
        out = multiSpacePattern.stringByReplacingMatches(in: out, range: range4, withTemplate: " ")
        return out
    }
}

struct Rules: Sendable {
    static let empty = Rules(compiledExact: [], compiledRegex: [])
    let baseExact: [(String,String)]
    let compiledExact: [(String,String)]
    let compiledRegex: [(NSRegularExpression,String)]
    let removeFillers: Bool
    private let baseIndex: [Character: [(String, String)]]
    private let exactIndex: [Character: [(String, String)]]

    private static func buildIndex(_ pairs: [(String, String)]) -> [Character: [(String, String)]] {
        var map: [Character: [(String, String)]] = [:]
        for pair in pairs {
            guard let ch = pair.0.first else { continue }
            map[ch, default: []].append(pair)
        }
        for key in map.keys {
            map[key]?.sort { $0.0.count > $1.0.count }
        }
        return map
    }

    init(baseExact: [(String,String)] = [],
         compiledExact: [(String,String)],
         compiledRegex: [(NSRegularExpression,String)],
         removeFillers: Bool = false) {
        self.baseExact = baseExact
        self.compiledExact = compiledExact
        self.compiledRegex = compiledRegex
        self.removeFillers = removeFillers
        self.baseIndex = Self.buildIndex(baseExact)
        self.exactIndex = Self.buildIndex(compiledExact)
    }

    func apply(_ text: String) -> String {
        let cleaned = removeFillers ? FillerFilter.apply(text) : text
        return applyDictOnly(cleaned)
    }

    private func applyIndexed(_ text: String, index: [Character: [(String, String)]]) -> (text: String, count: Int) {
        guard !index.isEmpty, !text.isEmpty else { return (text, 0) }
        var result = ""
        result.reserveCapacity(text.count)
        var replacements = 0
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if let bucket = index[ch] {
                var matched = false
                for (src, dst) in bucket {
                    if text[i...].hasPrefix(src) {
                        result.append(dst)
                        if src != dst { replacements += 1 }
                        i = text.index(i, offsetBy: src.count)
                        matched = true
                        break
                    }
                }
                if matched { continue }
            }
            result.append(ch)
            i = text.index(after: i)
        }
        return (result, replacements)
    }

    func applyDictOnly(_ text: String) -> String {
        applyDictOnlyDetailed(text).text
    }

    func applyDictOnlyDetailed(_ text: String) -> (text: String, replacements: Int) {
        var out = text
        var total = 0
        if !baseIndex.isEmpty {
            let r = applyIndexed(out, index: baseIndex)
            out = r.text
            total += r.count
        }
        if !exactIndex.isEmpty {
            let r = applyIndexed(out, index: exactIndex)
            out = r.text
            total += r.count
        }
        for (re, dst) in compiledRegex {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            let n = re.numberOfMatches(in: out, range: range)
            if n > 0 {
                out = re.stringByReplacingMatches(in: out, range: range, withTemplate: dst)
                total += n
            }
        }
        return (out, total)
    }
}

enum BuiltinBaseDictionary: Sendable {
    static let rules: [(String, String)] = [
        // ShaveApp / mode
        ("しゃべあぷ", "ShaveApp"),
        ("しゃべアプ", "ShaveApp"),
        ("シャベアプ", "ShaveApp"),
        ("しゃべやぶ", "ShaveApp"),
        ("しゃべやぷ", "ShaveApp"),
        ("シャベヤプ", "ShaveApp"),
        ("喋アプ", "ShaveApp"),
        ("低音モード", "丁寧モード"),
        // Apple / Mac
        ("マックブックプロ", "MacBook Pro"),
        ("まっくぶっくぷろ", "MacBook Pro"),
        ("マックブック", "MacBook"),
        ("アップルシリコン", "Apple Silicon"),
        ("アップルインテリジェンス", "Apple Intelligence"),
        ("まくおーえす", "macOS"),
        ("えっくすこーど", "Xcode"),
        ("すいふとゆーあい", "SwiftUI"),
        ("あいふぉん", "iPhone"),
        ("アイフォーン", "iPhone"),
        ("あいぱっど", "iPad"),
        ("エアポッズ", "AirPods"),
        ("アップルウォッチ", "Apple Watch"),
        // Dev / AI
        ("ぎっとはぶ", "GitHub"),
        ("ギットハブ", "GitHub"),
        ("ぷるりくえすと", "Pull Request"),
        ("プルリクエスト", "Pull Request"),
        ("Googleジェミニ", "Google Gemini"),
        ("Googleジェミに", "Google Gemini"),
        ("グーグルジェミニ", "Google Gemini"),
        ("グーグルジェミに", "Google Gemini"),
        ("ぐーぐるじぇみに", "Google Gemini"),
        ("ジェミに", "Gemini"),
        ("ジェミニ", "Gemini"),
        ("じぇみに", "Gemini"),
        ("クロード", "Claude"),
        ("くろーど", "Claude"),
        ("アンソロピック", "Anthropic"),
        ("あんそろぴっく", "Anthropic"),
        ("コーデックス", "Codex"),
        ("こーでっくす", "Codex"),
        ("ちゃっとじーぴーてぃー", "ChatGPT"),
        ("チャットGPT", "ChatGPT"),
        ("オープンAI", "OpenAI"),
        ("おーぷんえーあい", "OpenAI"),
        ("グロック", "Grok"),
        ("ぐろっく", "Grok"),
        ("魚AI", "Sakana AI"),
        ("さかなAI", "Sakana AI"),
        ("サカナAI", "Sakana AI"),
        ("さかなえーあい", "Sakana AI"),
        ("ミューズAI", "Muse AI"),
        ("みゅーずAI", "Muse AI"),
        ("ミューズえーあい", "Muse AI"),
        ("おーんりー", "オンリー"),
        // Music production
        ("ろじっくぷろ", "Logic Pro"),
        ("ロジックプロ", "Logic Pro"),
        ("がれーじばんど", "GarageBand"),
        ("ガレージバンド", "GarageBand"),
        ("えーぶるとん", "Ableton")
    ]

    static func speechContextTerms(userTerms: [String], baseTerms: [String], limit: Int = 80) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in userTerms + baseTerms {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.count <= 32, !seen.contains(t) else { continue }
            seen.insert(t)
            out.append(t)
            if out.count >= limit { break }
        }
        return out
    }
}

enum AIPolishMode: String, Sendable {
    case light
    case polite

    var label: String {
        switch self {
        case .light: return "ライト"
        case .polite: return "丁寧"
        }
    }

    var instructions: String {
        switch self {
        case .light:
            return "音声認識文の句読点と誤変換だけ修正。意味・語尾は変えず本文のみ返す。"
        case .polite:
            return "音声認識文を自然な「です・ます」調に整える。追加・要約なし、本文のみ返す。"
        }
    }
}

enum AIPolishOutcome: Sendable, Equatable {
    case skipped
    case unchanged
    case applied
    case rejected(String)
}

struct AIProcessingMetrics: Equatable, Sendable {
    var aiAttempts: Int = 0
    var aiSuccesses: Int = 0
    var aiCorrections: Int = 0
    var aiUnchanged: Int = 0
    var aiRejected: Int = 0
    var learnCandidatesDetected: Int = 0
    var dictReplacements: Int = 0
    var lastAIMs: Int = 0
    var lastOutcomeLabel: String = "-"
}

enum AIPolishGuard: Sendable {
    private static let badPrefixes = [
        "申し訳", "以下は", "以下の", "修正後", "補正後", "整形後", "出力:", "出力：", "結果:", "結果：", "はい、", "承知", "了解"
    ]

    static func evaluate(original: String, candidate: String, mode: AIPolishMode, knownTerms: [String] = []) -> (text: String, rejectedReason: String?) {
        let orig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orig.isEmpty else { return (original, nil) }
        var cand = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if (cand.hasPrefix("「") && cand.hasSuffix("」") && !(orig.hasPrefix("「") && orig.hasSuffix("」"))) ||
           (cand.hasPrefix("\"") && cand.hasSuffix("\"") && !(orig.hasPrefix("\"") && orig.hasSuffix("\""))) {
            cand = String(cand.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cand.isEmpty else { return (original, "empty") }
        let maxLen: Int = mode == .light
            ? max(Int(Double(orig.count) * 1.45) + 12, 40)
            : max(Int(Double(orig.count) * 1.8) + 20, 60)
        if cand.count > maxLen { return (original, "tooLong") }
        let minRatio: Double = mode == .light ? 0.5 : 0.4
        if cand.count < max(Int(Double(orig.count) * minRatio), 1) { return (original, "tooShort") }
        for prefix in badPrefixes where cand.hasPrefix(prefix) && !orig.hasPrefix(prefix) {
            return (original, "badPrefix")
        }
        if !knownTerms.isEmpty {
            let origLower = orig.lowercased()
            let candLower = cand.lowercased()
            var seen = Set<String>()
            var injected = 0
            for raw in knownTerms {
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard term.count >= 3, seen.insert(term).inserted else { continue }
                if !origLower.contains(term) && candLower.contains(term) {
                    injected += 1
                    if injected >= 2 { return (original, "termInjection") }
                }
            }
        }
        return (cand, nil)
    }

    static func accept(original: String, candidate: String, mode: AIPolishMode, knownTerms: [String] = []) -> String {
        evaluate(original: original, candidate: candidate, mode: mode, knownTerms: knownTerms).text
    }
}

enum LocalAIPolisher {
    static var isAvailable: Bool {
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        return false
    }

    static var availabilityMessage: String {
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "利用可能"
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Apple Intelligence オフ"
            case .unavailable(.modelNotReady):
                return "モデル準備中"
            case .unavailable(.deviceNotEligible):
                return "非対応のMac"
            @unknown default:
                return "現在利用不可"
            }
        }
        return "macOS 26未満"
    }

    @MainActor private static var warmLight: AnyObject?
    @MainActor private static var warmPolite: AnyObject?

    static func buildInstructions(mode: AIPolishMode, hints: [String] = []) -> String {
        // Keep on-device LLM instructions minimal and free of raw glossary dumps
        // to prevent prompt leakage and reduce prefill latency.
        // Dictionary biasing is handled by SpeechAnalyzer contextualStrings
        // and deterministic post-processing via applyDictOnly.
        _ = hints
        return mode.instructions
    }

    @MainActor static func prewarm(mode: AIPolishMode, hints: [String] = []) {
        guard isAvailable else { return }
        if #available(macOS 26.0, *) {
            let inst = buildInstructions(mode: mode, hints: hints)
            let session = LanguageModelSession(instructions: inst)
            session.prewarm()
            if mode == .light { warmLight = session } else { warmPolite = session }
        }
    }

    @MainActor private static func takeSession(mode: AIPolishMode) -> AnyObject? {
        if mode == .light {
            let s = warmLight; warmLight = nil; return s
        } else {
            let s = warmPolite; warmPolite = nil; return s
        }
    }

    static func polish(_ text: String, mode: AIPolishMode, hints: [String] = [], timeoutSeconds: Double = 3.0) async -> (text: String, usedAI: Bool) {
        let r = await polishDetailed(text, mode: mode, hints: hints, timeoutSeconds: timeoutSeconds)
        return (r.text, r.usedAI)
    }

    static func polishDetailed(_ text: String, mode: AIPolishMode, hints: [String] = [], timeoutSeconds: Double = 3.0) async -> (text: String, usedAI: Bool, outcome: AIPolishOutcome, elapsedMs: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isAvailable else { return (text, false, .skipped, 0) }
        guard #available(macOS 26.0, *) else { return (text, false, .skipped, 0) }
        let began = ContinuousClock.now
        let inst = buildInstructions(mode: mode, hints: hints)
        let prewarmed = await MainActor.run { takeSession(mode: mode) as? LanguageModelSession }
        let maxTokens = min(max(trimmed.count * 2 + 16, 48), 512)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maxTokens)
        let result: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                do {
                    let session = prewarmed ?? LanguageModelSession(instructions: inst)
                    let response = try await session.respond(to: trimmed, options: options)
                    return response.content
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let d = began.duration(to: .now).components
        let elapsedMs = Int(Int64(d.seconds) * 1000 + d.attoseconds / 1_000_000_000_000_000)
        guard let raw = result else { return (text, false, .rejected("timeoutOrError"), elapsedMs) }
        let eval = AIPolishGuard.evaluate(original: text, candidate: raw, mode: mode, knownTerms: hints)
        if let reason = eval.rejectedReason {
            return (text, false, .rejected(reason), elapsedMs)
        }
        if eval.text != text {
            return (eval.text, true, .applied, elapsedMs)
        }
        return (eval.text, false, .unchanged, elapsedMs)
    }
}

// MARK: - Auto-Learn Candidate Queue

struct AutoLearnCandidate: Codable, Identifiable, Equatable, Sendable {
    var from: String
    var to: String
    var count: Int
    var lastSeen: TimeInterval
    var id: String { "\(from)->\(to)" }
}

enum TermDiffExtractor: Sendable {
    private static let trimChars = CharacterSet(charactersIn: "、。，．,.！？!?・ 　\t\n")
    private static let ignoredEndings: Set<String> = [
        "だ->です", "だ->でした", "る->ます", "た->ました", "ない->ません",
        "だった->でした", "する->します", "した->しました", "いく->いきます",
        "いる->います", "ある->あります", "いい->よいです", "いい->いいです"
    ]

    private static let segmentSeparators = CharacterSet(charactersIn: "、。，．！？!?\n")

    private static func isKanji(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value) || s.value == 0x3005
        }
    }

    private static func isKatakana(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            (0x30A0...0x30FF).contains(s.value) || s.value == 0x30FC
        }
    }

    private static func sameScript(_ x: Character, _ y: Character) -> Bool {
        (isKanji(x) && isKanji(y)) || (isKatakana(x) && isKatakana(y))
    }

    static func extract(before: String, after: String) -> (from: String, to: String)? {
        let a = Array(before.trimmingCharacters(in: .whitespacesAndNewlines))
        let b = Array(after.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !a.isEmpty, !b.isEmpty, a != b else { return nil }
        var pre = 0
        while pre < a.count && pre < b.count && a[pre] == b[pre] { pre += 1 }
        var suf = 0
        while suf < (a.count - pre) && suf < (b.count - pre) && a[a.count - 1 - suf] == b[b.count - 1 - suf] {
            suf += 1
        }
        var left = pre
        var rightA = a.count - suf
        var rightB = b.count - suf
        // Expand minimal diffs over contiguous Kanji/Katakana runs so compound words
        // like "三笠川->御笠川" or "幼児折衝->用地折衝" are preserved instead of "三->御".
        while left > 0 && left < rightA && left < rightB &&
              a[left - 1] == b[left - 1] &&
              sameScript(a[left - 1], a[left]) && sameScript(b[left - 1], b[left]) {
            left -= 1
        }
        while rightA < a.count && rightB < b.count && rightA > left && rightB > left &&
              a[rightA] == b[rightB] &&
              sameScript(a[rightA], a[rightA - 1]) && sameScript(b[rightB], b[rightB - 1]) {
            rightA += 1
            rightB += 1
        }
        let fromRaw = String(a[left..<rightA]).trimmingCharacters(in: trimChars)
        let toRaw = String(b[left..<rightB]).trimmingCharacters(in: trimChars)
        guard !fromRaw.isEmpty, !toRaw.isEmpty, fromRaw != toRaw else { return nil }
        guard fromRaw.count <= 14, toRaw.count <= 18 else { return nil }
        if ignoredEndings.contains("\(fromRaw)->\(toRaw)") { return nil }
        return (fromRaw, toRaw)
    }

    static func extractAll(before: String, after: String) -> [(from: String, to: String)] {
        // Prefer 1-to-1 punctuation-segmented extraction so multiple short corrections
        // across clauses do not collapse into a single long span.
        let segA = before.components(separatedBy: segmentSeparators)
            .map { $0.trimmingCharacters(in: trimChars) }
            .filter { !$0.isEmpty }
        let segB = after.components(separatedBy: segmentSeparators)
            .map { $0.trimmingCharacters(in: trimChars) }
            .filter { !$0.isEmpty }
        if segA.count == segB.count, segA.count > 1 {
            var out: [(from: String, to: String)] = []
            var seen = Set<String>()
            for (sa, sb) in zip(segA, segB) {
                if let d = extract(before: sa, after: sb) {
                    let key = "\(d.from)->\(d.to)"
                    if seen.insert(key).inserted {
                        out.append(d)
                    }
                }
            }
            if !out.isEmpty { return out }
        }
        if let single = extract(before: before, after: after) {
            return [single]
        }
        return []
    }
}

@MainActor
final class AutoLearnQueue {
    let url: URL
    private let maxItems: Int
    private(set) var items: [AutoLearnCandidate] = []

    init(url: URL, maxItems: Int = 100) {
        self.url = url
        self.maxItems = maxItems
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([AutoLearnCandidate].self, from: data) else {
            items = []
            return
        }
        items = sortItems(decoded)
    }

    private func sortItems(_ list: [AutoLearnCandidate]) -> [AutoLearnCandidate] {
        list.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.lastSeen > $1.lastSeen
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: url, options: .atomic)
        } catch {
            // Keep queue non-fatal; never disrupt voice input delivery.
        }
    }

    @discardableResult
    func observe(before: String, after: String, existingExactFroms: Set<String>) -> AutoLearnCandidate? {
        guard let diff = TermDiffExtractor.extract(before: before, after: after) else { return nil }
        guard !existingExactFroms.contains(diff.from) else { return nil }
        return record(from: diff.from, to: diff.to)
    }

    @discardableResult
    func observeAll(before: String, after: String, existingExactFroms: Set<String>) -> [AutoLearnCandidate] {
        let diffs = TermDiffExtractor.extractAll(before: before, after: after)
        var added: [AutoLearnCandidate] = []
        for diff in diffs where !existingExactFroms.contains(diff.from) {
            if let c = record(from: diff.from, to: diff.to) {
                added.append(c)
            }
        }
        return added
    }

    @discardableResult
    func record(from: String, to: String, now: TimeInterval = Date().timeIntervalSince1970) -> AutoLearnCandidate? {
        let f = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !t.isEmpty, f != t else { return nil }
        if let idx = items.firstIndex(where: { $0.from == f && $0.to == t }) {
            items[idx].count += 1
            items[idx].lastSeen = now
            let updated = items[idx]
            items = sortItems(items)
            save()
            return updated
        } else {
            let candidate = AutoLearnCandidate(from: f, to: t, count: 1, lastSeen: now)
            items.append(candidate)
            items = Array(sortItems(items).prefix(maxItems))
            save()
            return candidate
        }
    }

    func remove(from: String, to: String) {
        items.removeAll { $0.from == from && $0.to == to }
        save()
    }
}

// MARK: - Cute Menu Bar Icon Generator

enum CuteMenuBarIcon {
    static func makeImage(recording: Bool, paused: Bool) -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let img = NSImage(size: size)
        img.lockFocus()

        let strokeColor: NSColor
        if recording {
            strokeColor = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.37, alpha: 1.0)
        } else if paused {
            strokeColor = NSColor.labelColor.withAlphaComponent(0.40)
        } else {
            strokeColor = NSColor.labelColor
        }

        // Cute rounded mic capsule
        let bodyRect = NSRect(x: 5.5, y: 5.5, width: 9.0, height: 10.5)
        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 4.5, yRadius: 4.5)
        strokeColor.setStroke()
        bodyPath.lineWidth = 1.4
        bodyPath.stroke()

        // Cute happy eyes (^ ^)
        let eyeL = NSBezierPath()
        eyeL.move(to: NSPoint(x: 7.4, y: 11.4))
        eyeL.curve(to: NSPoint(x: 9.0, y: 11.4), controlPoint1: NSPoint(x: 7.9, y: 12.2), controlPoint2: NSPoint(x: 8.5, y: 12.2))
        eyeL.lineWidth = 1.05
        eyeL.lineCapStyle = .round
        eyeL.stroke()

        let eyeR = NSBezierPath()
        eyeR.move(to: NSPoint(x: 11.0, y: 11.4))
        eyeR.curve(to: NSPoint(x: 12.6, y: 11.4), controlPoint1: NSPoint(x: 11.5, y: 12.2), controlPoint2: NSPoint(x: 12.1, y: 12.2))
        eyeR.lineWidth = 1.05
        eyeR.lineCapStyle = .round
        eyeR.stroke()

        // Cute tiny smile
        let smile = NSBezierPath()
        smile.move(to: NSPoint(x: 8.8, y: 9.0))
        smile.curve(to: NSPoint(x: 11.2, y: 9.0), controlPoint1: NSPoint(x: 9.5, y: 8.2), controlPoint2: NSPoint(x: 10.5, y: 8.2))
        smile.lineWidth = 1.05
        smile.lineCapStyle = .round
        smile.stroke()

        // Cradle arc & stand
        let cradle = NSBezierPath()
        cradle.appendArc(withCenter: NSPoint(x: 10.0, y: 7.4), radius: 6.2, startAngle: 205, endAngle: 335, clockwise: false)
        cradle.lineWidth = 1.25
        cradle.lineCapStyle = .round
        cradle.stroke()

        let stand = NSBezierPath()
        stand.move(to: NSPoint(x: 10.0, y: 3.4))
        stand.line(to: NSPoint(x: 10.0, y: 1.8))
        stand.move(to: NSPoint(x: 7.4, y: 1.8))
        stand.line(to: NSPoint(x: 12.6, y: 1.8))
        stand.lineWidth = 1.25
        stand.lineCapStyle = .round
        stand.stroke()

        // Tiny glowing dot when recording
        if recording {
            let dot = NSBezierPath(ovalIn: NSRect(x: 14.5, y: 12.5, width: 5.0, height: 5.0))
            NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.37, alpha: 1.0).setFill()
            dot.fill()
        }

        img.unlockFocus()
        img.isTemplate = !recording
        return img
    }
}

// MARK: - Trigger Key Configuration

struct TriggerKeyConfig: Codable, Equatable {
    var keyCode: UInt16
    var isModifier: Bool
    var displayName: String

    static let leftControl = TriggerKeyConfig(keyCode: 59, isModifier: true, displayName: "左 Control (⌃)")
    static let rightControl = TriggerKeyConfig(keyCode: 62, isModifier: true, displayName: "右 Control (⌃)")
    static let fnGlobe = TriggerKeyConfig(keyCode: 63, isModifier: true, displayName: "Fn / Globe")
    static let rightCommand = TriggerKeyConfig(keyCode: 54, isModifier: true, displayName: "右 Command (⌘)")
    static let rightOption = TriggerKeyConfig(keyCode: 61, isModifier: true, displayName: "右 Option (⌥)")
    static let leftOption = TriggerKeyConfig(keyCode: 58, isModifier: true, displayName: "左 Option (⌥)")

    static let presets: [TriggerKeyConfig] = [
        .leftControl, .rightControl, .fnGlobe, .rightCommand, .rightOption, .leftOption
    ]

    static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 58, 61: return .option
        case 54, 55: return .command
        case 56, 60: return .shift
        case 59, 62: return .control
        case 63: return .function
        case 57: return .capsLock
        default: return nil
        }
    }

    static func humanName(keyCode: UInt16, characters: String?) -> String {
        switch keyCode {
        case 61: return "右 Option (⌥)"
        case 58: return "左 Option (⌥)"
        case 54: return "右 Command (⌘)"
        case 55: return "左 Command (⌘)"
        case 62: return "右 Control (⌃)"
        case 59: return "左 Control (⌃)"
        case 60: return "右 Shift (⇧)"
        case 56: return "左 Shift (⇧)"
        case 63: return "Fn / Globe"
        case 57: return "Caps Lock"
        case 49: return "Space"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 106: return "F16"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 90: return "F20"
        case 102: return "英数"
        case 104: return "かな"
        default:
            if let c = characters?.uppercased(), !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(c) (code:\(keyCode))"
            }
            return "Key (code:\(keyCode))"
        }
    }
}

enum TriggerMode: String, CaseIterable {
    case hold = "hold"
    case toggle = "toggle"
}

enum EngineKind: String, CaseIterable {
    case dt = "DT"
    case st = "ST"
}

enum SettingsStore {
    private static let keyConfigKey = "shaveapp.triggerKeyConfig.v2"
    private static let politeKeyConfigKey = "shaveapp.politeTriggerKeyConfig.v1"
    private static let aiPolishEnabledKey = "shaveapp.aiPolishEnabled"
    private static let triggerModeKey = "shaveapp.triggerMode"
    private static let engineKindKey = "shaveapp.engineKind"
    private static let restoreClipboardKey = "shaveapp.restoreClipboard"
    private static let hudEnabledKey = "shaveapp.hudEnabled"
    private static let hudOriginXKey = "shaveapp.hudOriginX"
    private static let hudOriginYKey = "shaveapp.hudOriginY"

    static func loadTriggerKey() -> TriggerKeyConfig {
        guard let data = UserDefaults.standard.data(forKey: keyConfigKey),
              let cfg = try? JSONDecoder().decode(TriggerKeyConfig.self, from: data) else {
            return .leftControl
        }
        return cfg
    }

    static func saveTriggerKey(_ cfg: TriggerKeyConfig) {
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: keyConfigKey)
        }
    }

    static func loadPoliteTriggerKey() -> TriggerKeyConfig {
        guard let data = UserDefaults.standard.data(forKey: politeKeyConfigKey),
              let cfg = try? JSONDecoder().decode(TriggerKeyConfig.self, from: data) else {
            return .rightOption
        }
        return cfg
    }

    static func savePoliteTriggerKey(_ cfg: TriggerKeyConfig) {
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: politeKeyConfigKey)
        }
    }

    static func loadAIPolishEnabled() -> Bool {
        if UserDefaults.standard.object(forKey: aiPolishEnabledKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: aiPolishEnabledKey)
    }

    static func saveAIPolishEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: aiPolishEnabledKey)
    }

    static func loadTriggerMode() -> TriggerMode {
        guard let raw = UserDefaults.standard.string(forKey: triggerModeKey),
              let mode = TriggerMode(rawValue: raw) else {
            return .hold
        }
        return mode
    }

    static func saveTriggerMode(_ mode: TriggerMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: triggerModeKey)
    }

    static func loadEngineKind() -> EngineKind {
        guard let raw = UserDefaults.standard.string(forKey: engineKindKey),
              let kind = EngineKind(rawValue: raw) else {
            return .dt
        }
        return kind
    }

    static func saveEngineKind(_ kind: EngineKind) {
        UserDefaults.standard.set(kind.rawValue, forKey: engineKindKey)
    }

    static func loadRestoreClipboard() -> Bool {
        if UserDefaults.standard.object(forKey: restoreClipboardKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: restoreClipboardKey)
    }

    static func saveRestoreClipboard(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: restoreClipboardKey)
    }

    static func loadHUDEnabled() -> Bool {
        if UserDefaults.standard.object(forKey: hudEnabledKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: hudEnabledKey)
    }

    static func saveHUDEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: hudEnabledKey)
    }

    static func loadHUDOrigin() -> NSPoint? {
        let ud = UserDefaults.standard
        guard ud.object(forKey: hudOriginXKey) != nil, ud.object(forKey: hudOriginYKey) != nil else {
            return nil
        }
        return NSPoint(x: ud.double(forKey: hudOriginXKey), y: ud.double(forKey: hudOriginYKey))
    }

    static func saveHUDOrigin(_ origin: NSPoint) {
        UserDefaults.standard.set(Double(origin.x), forKey: hudOriginXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: hudOriginYKey)
    }

    static func clearHUDOrigin() {
        UserDefaults.standard.removeObject(forKey: hudOriginXKey)
        UserDefaults.standard.removeObject(forKey: hudOriginYKey)
    }
}

// MARK: - Launch at Login (SMAppService)

enum LaunchAtLoginHelper {
    enum Status: Equatable, Sendable {
        case enabled
        case requiresApproval
        case notRegistered
        case notFound
    }

    static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notRegistered
        }
    }

    static var isEnabled: Bool {
        status == .enabled
    }

    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func setEnabled(_ enabled: Bool) -> Result<Status, Error> {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            return .success(status)
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - Clipboard & Auto-Paste

@MainActor
enum PasteHelper {
    static func isAccessibilityTrusted() -> Bool {
        return AXIsProcessTrusted()
    }

    static func promptAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    static func sendCmdV() -> Bool {
        guard let src = CGEventSource(stateID: .privateState) else { return false }
        let keyV: CGKeyCode = 9
        guard
            let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
            let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = []
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    struct Pending {
        let count: Int
        let items: [NSPasteboardItem]
    }
    static var pending: Pending?
    static var timer: Task<Void,Never>?

    static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem]? {
        guard let items = board.pasteboardItems else { return board.types?.isEmpty == true ? [] : nil }
        var remaining = 50_000_000
        var copies = [NSPasteboardItem]()
        var concealed = false
        for item in items {
            let copy = NSPasteboardItem()
            guard !item.types.isEmpty else { return nil }
            for type in item.types {
                if type.rawValue.hasSuffix("ConcealedType") { concealed = true }
                guard let data = item.data(forType: type), data.count <= remaining,
                      copy.setData(data, forType: type) else { return nil }
                remaining -= data.count
            }
            copies.append(copy)
        }
        return concealed ? [] : copies
    }

    static func restoreNow(_ board: NSPasteboard = .general) {
        timer?.cancel()
        timer = nil
        defer { pending = nil }
        guard let saved = pending, saved.count == board.changeCount else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !saved.items.isEmpty { _ = board.writeObjects(saved.items) }
    }

    struct FocusProbe {
        let element: AXUIElement?
        let window: AXUIElement?
        let reason: String
        let role: String
        let noValue: Bool
    }

    struct DeliverReport {
        let message: String
        let outcome: String
        let sentCmdV: Bool
        let initAX: String
        let currAX: String
        let currRole: String
        let sameWin: String
        let sameRole: String
        let cfEq: String
        let restore: String
    }

    static func safeRole(_ el: AXUIElement?) -> String {
        guard let el else { return "none" }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &ref) == .success,
              let role = ref as? String else { return "unknown" }
        switch role {
        case "AXTextArea", "AXTextField", "AXWebArea", "AXComboBox", "AXSearchField", "AXGroup", "AXWindow", "AXScrollArea":
            return role
        default:
            return "other"
        }
    }

    static func windowElement(_ el: AXUIElement?) -> AXUIElement? {
        guard let el else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    static func focusedWindow(_ pid: pid_t?) -> (AXUIElement?, String) {
        guard let pid, isAccessibilityTrusted() else { return (nil, "untrusted") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var winRef: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef)
        guard winErr == .success, let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else {
            return (nil, "winErr_\(winErr.rawValue)")
        }
        return ((winRef as! AXUIElement), "winOk")
    }

    static func focusProbe(_ pid: pid_t?, allowEnableManualAX: Bool = true) -> FocusProbe {
        guard let pid else { return FocusProbe(element: nil, window: nil, reason: "noPid", role: "none", noValue: false) }
        guard isAccessibilityTrusted() else { return FocusProbe(element: nil, window: nil, reason: "axUntrusted", role: "none", noValue: false) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var ref: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref)
        var usedManualAX = false
        if allowEnableManualAX && (err == .noValue || err == .cannotComplete) {
            if AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                usedManualAX = true
                ref = nil
                Thread.sleep(forTimeInterval: 0.03)
                err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref)
            }
        }
        if err != .success {
            let (winEl, winTag) = focusedWindow(pid)
            let prefix = usedManualAX ? "manualAX_" : ""
            return FocusProbe(
                element: nil,
                window: winEl,
                reason: "\(prefix)axErr_\(err.rawValue)_\(winTag)",
                role: "none",
                noValue: (err == .noValue && winEl != nil)
            )
        }
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return FocusProbe(element: nil, window: nil, reason: usedManualAX ? "manualAX_notElement" : "notElement", role: "none", noValue: false)
        }
        let el = (ref as! AXUIElement)
        AXUIElementSetMessagingTimeout(el, 0.08)
        return FocusProbe(element: el, window: windowElement(el), reason: usedManualAX ? "ok_manualAX" : "ok", role: safeRole(el), noValue: false)
    }

    static func focus(_ pid: pid_t?) -> AXUIElement? {
        focusProbe(pid).element
    }

    static func deliverDetailed(_ text: String, restore: Bool, pid: pid_t?, initial: AXUIElement?, initialWindow: AXUIElement? = nil, initialNoValue: Bool = false, initialReason: String, initialRole: String, valid: () -> Bool) -> DeliverReport {
        let board = NSPasteboard.general
        let count = board.changeCount
        func abort(_ reason: String, _ label: String) -> DeliverReport {
            DeliverReport(
                message: "貼付中止・アプリ内に保持（\(label)）",
                outcome: reason, sentCmdV: false,
                initAX: initialReason, currAX: "-", currRole: "-",
                sameWin: "-", sameRole: "-", cfEq: "-", restore: "notNeeded"
            )
        }
        var items = [NSPasteboardItem]()
        var concealed = false
        if restore {
            if let saved = pending, saved.count == count { items = saved.items }
            else if let copy = snapshot(board) {
                items = copy
                if copy.isEmpty { concealed = true }
            } else { return abort("abort_snapshotNil", "復元データ超過/取得不可") }
        }
        guard valid() else { return abort("abort_invalidPreWrite", "状態変更/期限切れ") }
        guard board.changeCount == count else { return abort("abort_boardRacePreWrite", "クリップボード競合") }
        timer?.cancel()
        pending = nil
        let cleared = board.prepareForNewContents(with: .currentHostOnly)
        guard board.changeCount == cleared, board.setString(text, forType: .string) else {
            if board.changeCount == cleared && !items.isEmpty { _ = board.writeObjects(items) }
            return abort("abort_setStringFailed", "クリップボード書込失敗")
        }
        let written = cleared
        func copyOnly(_ outcome: String, _ label: String, currAX: String = "-", currRole: String = "-", sameWin: String = "-", sameRole: String = "-", cfEq: String = "-") -> DeliverReport {
            DeliverReport(
                message: "コピー済み（\(label)）— ⌘Vで貼付可",
                outcome: outcome, sentCmdV: false,
                initAX: initialReason, currAX: currAX, currRole: currRole,
                sameWin: sameWin, sameRole: sameRole, cfEq: cfEq, restore: "skippedCopyOnly"
            )
        }
        guard let pid else { return copyOnly("copy_noPid", "対象PID取得不可") }
        let currProbe = focusProbe(pid, allowEnableManualAX: false)
        let sameWin: String
        let sameRole: String
        let cfEqFlag: String
        let outcomeTag: String
        if let initial {
            guard let current = currProbe.element else {
                return copyOnly("copy_currentFocusNil", "貼付時フォーカス未取得: \(currProbe.reason)", currAX: currProbe.reason, currRole: currProbe.role)
            }
            let initWin = initialWindow ?? windowElement(initial)
            let currWin = currProbe.window ?? windowElement(current)
            sameWin = (initWin != nil && currWin != nil) ? (CFEqual(initWin!, currWin!) ? "1" : "0") : "na"
            sameRole = (initialRole == currProbe.role) ? "1" : "0"
            guard CFEqual(initial, current) else {
                return copyOnly("copy_cfNotEqual", "入力欄が変化/再生成", currAX: currProbe.reason, currRole: currProbe.role, sameWin: sameWin, sameRole: sameRole, cfEq: "0")
            }
            cfEqFlag = "1"
            outcomeTag = "paste_cmdVSent"
        } else if initialNoValue, let initWin = initialWindow, currProbe.element == nil, currProbe.noValue, let currWin = currProbe.window {
            // Scoped fallback: app reports kAXErrorNoValue (-25212) for kAXFocusedUIElementAttribute at both begin and deliver.
            // Still enforce exact same PID + exact same AXFocusedWindow (CFEqual) + valid() + clipboard changeCount match.
            guard CFEqual(initWin, currWin) else {
                return copyOnly("copy_windowChanged", "ウィンドウが変化", currAX: currProbe.reason, currRole: currProbe.role, sameWin: "0", sameRole: "na", cfEq: "win0")
            }
            sameWin = "1"
            sameRole = "na"
            cfEqFlag = "win1"
            outcomeTag = "paste_cmdVSent_winMatch"
        } else {
            return copyOnly("copy_initialFocusNil", "開始時フォーカス未取得: \(initialReason)", currAX: currProbe.reason, currRole: currProbe.role)
        }
        guard valid() else {
            return copyOnly("copy_invalidPostWrite", "状態変更/期限切れ", currAX: currProbe.reason, currRole: currProbe.role, sameWin: sameWin, sameRole: sameRole, cfEq: cfEqFlag)
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return copyOnly("copy_pidChanged", "前面アプリが変化", currAX: currProbe.reason, currRole: currProbe.role, sameWin: sameWin, sameRole: sameRole, cfEq: cfEqFlag)
        }
        guard board.changeCount == written else {
            return copyOnly("copy_boardRacePostWrite", "クリップボード競合", currAX: currProbe.reason, currRole: currProbe.role, sameWin: sameWin, sameRole: sameRole, cfEq: cfEqFlag)
        }
        guard sendCmdV() else {
            return copyOnly("copy_sendCmdVFailed", "貼付キー送信失敗", currAX: currProbe.reason, currRole: currProbe.role, sameWin: sameWin, sameRole: sameRole, cfEq: cfEqFlag)
        }
        let restoreTag: String
        if restore {
            pending = Pending(count: written, items: items)
            timer = Task {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                restoreNow()
            }
            restoreTag = concealed ? "concealed" : "scheduled"
        } else {
            restoreTag = "disabled"
        }
        return DeliverReport(
            message: "貼付キー送信済み",
            outcome: outcomeTag, sentCmdV: true,
            initAX: initialReason, currAX: currProbe.reason, currRole: currProbe.role,
            sameWin: sameWin, sameRole: sameRole, cfEq: cfEqFlag, restore: restoreTag
        )
    }

    static func deliver(_ text: String, restore: Bool, pid: pid_t?, initial: AXUIElement?, valid: () -> Bool) -> String {
        let probe = initial != nil ? FocusProbe(element: initial, window: windowElement(initial), reason: "ok", role: safeRole(initial), noValue: false) : FocusProbe(element: nil, window: nil, reason: "unknown", role: "none", noValue: false)
        return deliverDetailed(text, restore: restore, pid: pid, initial: probe.element, initialWindow: probe.window, initialNoValue: probe.noValue, initialReason: probe.reason, initialRole: probe.role, valid: valid).message
    }
}

nonisolated final class AudioPipe: @unchecked Sendable {
    // One converter per tap. Only the tap invokes convert, under this lock.
    private let lock = NSLock()
    let converter: AVAudioConverter
    init?(_ from: AVAudioFormat, _ to: AVAudioFormat) {
        guard let c = AVAudioConverter(from: from, to: to) else { return nil }
        converter = c
    }
    func tap(_ input: AsyncStream<AnalyzerInput>.Continuation,
             level: @escaping @Sendable (Float) -> Void) -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            lock.lock()
            defer { lock.unlock() }
            autoreleasepool {
                level(computeNormalizedLevel(buffer))
                if let out = convertBuffer(buffer, using: converter, targetFormat: converter.outputFormat) {
                    input.yield(AnalyzerInput(buffer: out))
                }
            }
        }
    }
}

func convertBuffer(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
    let ratio = targetFormat.sampleRate / buffer.format.sampleRate
    let outFrames = AVAudioFrameCount(max(1, Int(Double(buffer.frameLength) * ratio + 16)))
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
        return nil
    }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
        if supplied {
            outStatus.pointee = .noDataNow
            return nil
        }
        supplied = true
        outStatus.pointee = .haveData
        return buffer
    }
    if status == .error || error != nil || outBuffer.frameLength == 0 {
        return nil
    }
    return outBuffer
}

func computeNormalizedLevel(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let data = buffer.floatChannelData?[0] else { return 0 }
    let count = Int(buffer.frameLength)
    guard count > 0 else { return 0 }
    var sum: Float = 0
    let step = max(1, count / 256)
    var n = 0
    var i = 0
    while i < count {
        let s = data[i]
        sum += s * s
        n += 1
        i += step
    }
    let rms = sqrt(sum / Float(max(1, n)))
    let db = 20 * log10(max(rms, 1e-6))
    let normalized = (db + 55) / 50
    return max(0, min(1, normalized))
}

// MARK: - Floating Non-Activating HUD

private final class HUDContentView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class HUDPassThroughScrollView: NSScrollView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class HUDPassThroughTextView: NSTextView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class FloatingHUD {
    private let panel: NSPanel
    private let dotView: NSView
    private let scrollView: NSScrollView
    private let textView: NSTextView
    nonisolated(unsafe) private var moveObserver: NSObjectProtocol?
    private var isProgrammaticMove = false
    var isEnabled: Bool = SettingsStore.loadHUDEnabled()

    static func clampedOrigin(_ origin: NSPoint, size: NSSize, visibleFrames: [NSRect]) -> NSPoint {
        guard !visibleFrames.isEmpty else { return origin }
        let rect = NSRect(origin: origin, size: size)
        let target = visibleFrames.max(by: { a, b in
            let ia = a.intersection(rect)
            let ib = b.intersection(rect)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        }) ?? visibleFrames[0]
        let minX = target.minX
        let maxX = max(target.minX, target.maxX - size.width)
        let minY = target.minY
        let maxY = max(target.minY, target.maxY - size.height)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    init() {
        let rect = NSRect(x: 0, y: 0, width: 620, height: 84)
        panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = NSColor(calibratedRed: 0.075, green: 0.088, blue: 0.115, alpha: 0.90)
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = HUDContentView(frame: rect)
        content.wantsLayer = true
        content.layer?.cornerRadius = 14
        content.layer?.borderWidth = 1.0
        content.layer?.borderColor = NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 0.45).cgColor
        panel.contentView = content

        dotView = NSView(frame: NSRect(x: 18, y: 37, width: 10, height: 10))
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 5
        dotView.layer?.backgroundColor = NSColor(calibratedRed: 1.0, green: 0.35, blue: 0.37, alpha: 1.0).cgColor
        content.addSubview(dotView)

        let textFrame = NSRect(x: 36, y: 12, width: 566, height: 60)
        scrollView = HUDPassThroughScrollView(frame: textFrame)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true

        textView = HUDPassThroughTextView(frame: NSRect(x: 0, y: 0, width: textFrame.width, height: textFrame.height))
        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(width: textFrame.width, height: CGFloat.greatestFiniteMagnitude)
        textView.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        textView.textColor = NSColor(white: 0.96, alpha: 1.0)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium),
            .foregroundColor: NSColor(white: 0.96, alpha: 1.0),
            .paragraphStyle: paragraph
        ]

        scrollView.documentView = textView
        content.addSubview(scrollView)

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isProgrammaticMove else { return }
                SettingsStore.saveHUDOrigin(self.panel.frame.origin)
            }
        }
    }

    deinit {
        if let obs = moveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func containsEvent(_ event: NSEvent) -> Bool {
        guard panel.isVisible else { return false }
        if event.window === panel { return true }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            hideTask?.cancel()
            panel.orderOut(nil)
        }
    }

    func resetPosition() {
        SettingsStore.clearHUDOrigin()
        applyOrigin()
        if isEnabled {
            preview(durationMs: 2500)
        }
    }

    func preview(durationMs: Int = 5000) {
        guard isEnabled else { return }
        show("HUDプレビュー — ドラッグして好きな位置へ移動できます。", accent: NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0), autoHideMs: durationMs)
    }

    private func applyOrigin() {
        let frames = NSScreen.screens.map { $0.visibleFrame }
        let target: NSPoint
        if let saved = SettingsStore.loadHUDOrigin() {
            target = Self.clampedOrigin(saved, size: panel.frame.size, visibleFrames: frames)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let sf = screen.visibleFrame
            target = NSPoint(x: sf.midX - panel.frame.width / 2, y: sf.minY + 48)
        } else {
            return
        }
        isProgrammaticMove = true
        panel.setFrameOrigin(target)
        isProgrammaticMove = false
    }

    func show(_ text: String, accent: NSColor = NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0), autoHideMs: Int? = nil) {
        hideTask?.cancel()
        guard isEnabled else {
            panel.orderOut(nil)
            return
        }
        do {
            applyOrigin()
            self.dotView.layer?.backgroundColor = accent.cgColor
            self.panel.contentView?.layer?.borderColor = accent.withAlphaComponent(0.55).cgColor

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            paragraph.lineBreakMode = .byWordWrapping
            let attr = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor(white: 0.96, alpha: 1.0),
                .paragraphStyle: paragraph
            ])
            self.textView.textStorage?.setAttributedString(attr)

            // Layout and auto-scroll to bottom so older lines scroll upward out of view
            if let layout = self.textView.layoutManager, let container = self.textView.textContainer {
                layout.ensureLayout(for: container)
                let usedHeight = layout.usedRect(for: container).height + 4
                let targetHeight = max(self.scrollView.contentSize.height, usedHeight)
                self.textView.setFrameSize(NSSize(width: self.scrollView.contentSize.width, height: targetHeight))
                let maxY = max(0, targetHeight - self.scrollView.contentSize.height)
                self.scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            }

            self.panel.orderFrontRegardless()
            if let autoHideMs {
                dismiss(afterMs: autoHideMs)
            }
        }
    }

    private var hideTask: Task<Void,Never>?
    func dismiss(afterMs: Int = 1500) {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(afterMs)) } catch { return }
            self?.panel.orderOut(nil)
        }
    }
}

@MainActor
final class Session {
    enum Phase { case idle, starting, recording, stopping, finalizing, delivering, cancelling, failed }
    static var nextSeq = 0
    let seq: Int
    let id = UUID()
    let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var isSelfTarget: Bool { pid == ProcessInfo.processInfo.processIdentifier }
    weak var selfTextView: NSTextView?
    var initial: AXUIElement?
    var initialWindow: AXUIElement?
    var initialNoValue = false
    var initialReason = "unknown"
    var initialRole = "none"
    var hudInterimShown = false
    var hudFinalShown = false
    var stopBegan: ContinuousClock.Instant?
    let began = ContinuousClock.now
    let engine = AVAudioEngine()
    let (stream,input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(128))
    weak var pipe: AudioPipe?
    weak var converter: AVAudioConverter?
    var analyzer: SpeechAnalyzer?
    var collector: Task<Void,Error>?
    var work: Task<Void,Never>?
    var timeout: Task<Void,Never>?
    var deadline = ContinuousClock.now
    var tapped = false
    var finals = ""
    var partial = ""
    let rules: Rules
    let mode: AIPolishMode
    let aiHints: [String]
    init(_ rules: Rules, mode: AIPolishMode = .light, aiHints: [String] = []) {
        Self.nextSeq += 1
        self.seq = Self.nextSeq
        self.rules = rules
        self.mode = mode
        self.aiHints = aiHints
    }
    // Once detached, no other operation on this engine is allowed.
    private struct Stop: @unchecked Sendable {
        let engine: AVAudioEngine
        let input: AsyncStream<AnalyzerInput>.Continuation
        func run() {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            input.finish()
        }
    }
    @discardableResult func silence() -> Task<Void,Never>? {
        if tapped {
            tapped = false
            let stop = Stop(engine: engine, input: input)
            return Task.detached(priority: .userInitiated) { stop.run() }
        }
        input.finish()
        return nil
    }
}

@MainActor
final class ShaveAppController: ObservableObject {
    @Published var isListeningEnabled: Bool = true { didSet { if !isListeningEnabled { cancel() }; onStateChange?() } }
    @Published var isRecording: Bool = false
    @Published var isFinalizing: Bool = false
    enum KeyCaptureTarget { case main, polite }
    @Published var isCapturingKey: Bool = false
    @Published var captureTarget: KeyCaptureTarget = .main
    @Published var axTrusted: Bool = PasteHelper.isAccessibilityTrusted()
    @Published var micAuthorized: Bool = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    @Published var launchAtLogin: Bool = LaunchAtLoginHelper.isEnabled
    @Published var launchAtLoginStatus: LaunchAtLoginHelper.Status = LaunchAtLoginHelper.status
    @Published var launchAtLoginError: String? = nil
    @Published var showDictionarySheet: Bool = false
    @Published var dictFromText: String = ""
    @Published var dictToText: String = ""
    @Published var dictFilterText: String = ""
    @Published var dictPreviewText: String = ""
    @Published var autoLearnFilterText: String = ""
    @Published var editingOriginalFrom: String? = nil
    @Published var fillerRemovalEnabled: Bool = UserDefaults.standard.bool(forKey: "shaveapp.fillerRemovalEnabled")

    @Published var politeTriggerKey: TriggerKeyConfig = SettingsStore.loadPoliteTriggerKey() {
        didSet {
            cancel()
            SettingsStore.savePoliteTriggerKey(politeTriggerKey)
            onStateChange?()
        }
    }
    @Published var aiPolishEnabled: Bool = SettingsStore.loadAIPolishEnabled() {
        didSet {
            SettingsStore.saveAIPolishEnabled(aiPolishEnabled)
            onStateChange?()
        }
    }
    @Published var activeMode: AIPolishMode = .light
    private var activeTriggerKey: TriggerKeyConfig?
    @Published var triggerKey: TriggerKeyConfig = SettingsStore.loadTriggerKey() {
        didSet {
            cancel()
            SettingsStore.saveTriggerKey(triggerKey)
            onStateChange?()
        }
    }
    @Published var triggerMode: TriggerMode = SettingsStore.loadTriggerMode() {
        didSet {
            cancel()
            SettingsStore.saveTriggerMode(triggerMode)
            onStateChange?()
        }
    }
    @Published var engineKind: EngineKind = SettingsStore.loadEngineKind() {
        didSet {
            cancel()
            SettingsStore.saveEngineKind(engineKind)
            onStateChange?()
        }
    }
    @Published var restoreClipboard: Bool = SettingsStore.loadRestoreClipboard() {
        didSet {
            cancel()
            SettingsStore.saveRestoreClipboard(restoreClipboard)
            onStateChange?()
        }
    }
    @Published var hudEnabled: Bool = SettingsStore.loadHUDEnabled() {
        didSet {
            SettingsStore.saveHUDEnabled(hudEnabled)
            hud.setEnabled(hudEnabled)
            statusMessage = hudEnabled ? "入力中HUD: オン" : "入力中HUD: オフ"
            onStateChange?()
        }
    }

    @Published var liveText: String = ""
    @Published var lastDeliveredText: String = ""
    @Published var statusMessage: String = "待機中"
    @Published var ruleCount: Int = 0
    @Published var regexRuleCount: Int = 0
    @Published var baseRuleCount: Int = BuiltinBaseDictionary.rules.count
    @Published var baseDictEnabled: Bool = true
    @Published var exactRules: [ExactRule] = []
    @Published var autoLearnCandidates: [AutoLearnCandidate] = []
    @Published var aiMetrics = AIProcessingMetrics()
    @Published var meterHistory: [CGFloat] = Array(repeating: 0.04, count: 96)

    let dictURL: URL
    lazy var hud = FloatingHUD()
    var onStateChange: (() -> Void)?

    private let postProcessor: LocalPostProcessor
    private let autoLearnQueue: AutoLearnQueue
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var captureMonitor: Any?
    private var axTimer: Timer?
    private var triggerKeyHeld = false


    private var session: Session?
    private var phase: Session.Phase = .idle

    init() {
        let old = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/shabeapp-g0-test/replace_dict.json")
        dictURL = DebugLog.base.appendingPathComponent("replace_dict.json")
        let filler = UserDefaults.standard.bool(forKey: "shaveapp.fillerRemovalEnabled")
        fillerRemovalEnabled = filler
        postProcessor = LocalPostProcessor(dictURL: dictURL, legacy: old, baseRules: BuiltinBaseDictionary.rules, fillerRemovalEnabled: filler)
        autoLearnQueue = AutoLearnQueue(url: DebugLog.base.appendingPathComponent("auto_learn_queue.json"))
        syncDictState()
        if postProcessor.locked { statusMessage = "辞書読込失敗・保存ロック中" }
    }

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            nc.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(interrupted),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(deviceChanged),
            name: .AVAudioEngineConfigurationChange, object: nil)
        installEventMonitors()
        refreshAXStatus()
        launchAtLogin = LaunchAtLoginHelper.isEnabled
        DebugLog.write(.launch)
        axTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAXStatus() }
        }
    }

    func stop() {
        cancel()
        PasteHelper.restoreNow()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        axTimer?.invalidate()
        axTimer = nil
        if let gm = globalMonitor { NSEvent.removeMonitor(gm) }
        if let lm = localMonitor { NSEvent.removeMonitor(lm) }
        stopKeyCapture()
    }

    func refreshLaunchAtLoginStatus() {
        let st = LaunchAtLoginHelper.status
        let enabled = (st == .enabled)
        if st != launchAtLoginStatus || enabled != launchAtLogin {
            launchAtLoginStatus = st
            launchAtLogin = enabled
            if st == .enabled || st == .notRegistered {
                launchAtLoginError = nil
            }
            onStateChange?()
        }
    }

    func refreshAXStatus() {
        let trusted = PasteHelper.isAccessibilityTrusted()
        let micOK = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        let loginSt = LaunchAtLoginHelper.status
        if trusted != axTrusted || micOK != micAuthorized || loginSt != launchAtLoginStatus {
            DispatchQueue.main.async {
                let axChanged = (trusted != self.axTrusted)
                self.axTrusted = trusted
                self.micAuthorized = micOK
                self.launchAtLoginStatus = loginSt
                self.launchAtLogin = (loginSt == .enabled)
                self.onStateChange?()
                if axChanged { DebugLog.write(.accessibility) }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let res = LaunchAtLoginHelper.setEnabled(enabled)
        switch res {
        case .success(let st):
            launchAtLoginStatus = st
            launchAtLogin = (st == .enabled)
            switch st {
            case .enabled:
                launchAtLoginError = nil
                statusMessage = "ログイン時起動: オン"
            case .requiresApproval:
                launchAtLoginError = "システム設定で許可が必要です"
                statusMessage = "ログイン時起動: システム設定で許可が必要です"
            case .notRegistered:
                launchAtLoginError = nil
                statusMessage = enabled ? "ログイン時起動: 未登録（署名・配置場所を確認）" : "ログイン時起動: オフ"
            case .notFound:
                launchAtLoginError = "ログイン項目サービスが見つかりません"
                statusMessage = "ログイン時起動: アプリ配置場所を確認してください"
            }
        case .failure(let err):
            let st = LaunchAtLoginHelper.status
            launchAtLoginStatus = st
            launchAtLogin = (st == .enabled)
            launchAtLoginError = err.localizedDescription
            statusMessage = "ログイン時起動の設定に失敗: \(err.localizedDescription)"
            DebugLog.write(.loginFailure)
        }
        onStateChange?()
    }

    func requestAccessibility() {
        PasteHelper.promptAccessibility()
        PasteHelper.openAccessibilitySettings()
    }

    func requestMicrophone() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            Task { @MainActor in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                self.micAuthorized = granted
                self.onStateChange?()
            }
        } else {
            PasteHelper.openMicrophoneSettings()
        }
    }

    private func syncDictState() {
        exactRules = postProcessor.exactRules
        regexRuleCount = postProcessor.regexRuleCount
        ruleCount = postProcessor.ruleCount
        baseRuleCount = postProcessor.baseRuleCount
        baseDictEnabled = postProcessor.baseDictEnabled
        autoLearnCandidates = autoLearnQueue.items
    }

    func setFillerRemoval(_ enabled: Bool) {
        fillerRemovalEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "shaveapp.fillerRemovalEnabled")
        postProcessor.setFillerRemoval(enabled)
        statusMessage = enabled ? "フィラー除去: オン" : "フィラー除去: オフ"
    }

    func previewHUD() {
        guard hudEnabled else {
            statusMessage = "HUDがオフのためプレビューできません"
            return
        }
        hud.preview(durationMs: 6000)
        statusMessage = "HUDを表示中（ドラッグで移動可）"
    }

    func resetHUDPosition() {
        hud.resetPosition()
        statusMessage = "HUD位置を画面下中央へリセットしました"
    }

    func setBaseDictEnabled(_ enabled: Bool) {
        do {
            try postProcessor.setBaseDictEnabled(enabled)
            syncDictState()
            statusMessage = enabled ? "内蔵基礎辞書: オン" : "内蔵基礎辞書: オフ"
        } catch {
            statusMessage = "保存ロック中・基礎辞書切替エラー: \(error.localizedDescription)"
        }
    }

    func promoteAutoLearnCandidate(_ candidate: AutoLearnCandidate) {
        addDictRule(from: candidate.from, to: candidate.to)
        autoLearnQueue.remove(from: candidate.from, to: candidate.to)
        autoLearnCandidates = autoLearnQueue.items
    }

    func dismissAutoLearnCandidate(_ candidate: AutoLearnCandidate) {
        autoLearnQueue.remove(from: candidate.from, to: candidate.to)
        autoLearnCandidates = autoLearnQueue.items
    }

    func previewDictText(_ text: String) -> String {
        postProcessor.preview(text)
    }

    func reloadDict() {
        do {
            try postProcessor.reload()
            syncDictState()
            statusMessage = "辞書を再読み込みしました（\(ruleCount) ルール）"
        } catch {
            statusMessage = "保存ロック中・辞書読込エラー: \(error.localizedDescription)"
        }
    }

    func addDictRule(from: String, to: String) {
        do {
            try postProcessor.upsertRule(from: from, to: to)
            syncDictState()
            statusMessage = "辞書に登録しました: 「\(from)」→「\(to)」"
        } catch {
            statusMessage = "保存ロック中・辞書登録エラー: \(error.localizedDescription)"
        }
    }

    func beginEditDictRule(_ rule: ExactRule) {
        editingOriginalFrom = rule.from
        dictFromText = rule.from
        dictToText = rule.to
    }

    func cancelEditDictRule() {
        editingOriginalFrom = nil
        dictFromText = ""
        dictToText = ""
    }

    func saveEditedDictRule(oldFrom: String, from: String, to: String) {
        do {
            try postProcessor.editRule(oldFrom: oldFrom, from: from, to: to)
            editingOriginalFrom = nil
            syncDictState()
            statusMessage = "辞書を更新しました: 「\(from)」→「\(to)」"
        } catch {
            statusMessage = "保存ロック中・辞書更新エラー: \(error.localizedDescription)"
        }
    }

    func deleteDictRule(from: String) {
        do {
            try postProcessor.removeRule(from: from)
            if editingOriginalFrom == from { cancelEditDictRule() }
            syncDictState()
            statusMessage = "辞書から削除しました: 「\(from)」"
        } catch {
            statusMessage = "保存ロック中・辞書削除エラー: \(error.localizedDescription)"
        }
    }

    func openDictFile() {
        NSWorkspace.shared.open(dictURL)
    }

    func toggleKeyCapture(target: KeyCaptureTarget = .main) {
        if isCapturingKey && captureTarget == target {
            stopKeyCapture()
        } else {
            stopKeyCapture()
            startKeyCapture(target: target)
        }
    }

    func beginKeyCapture(target: KeyCaptureTarget = .main) {
        if !isCapturingKey || captureTarget != target {
            stopKeyCapture()
            startKeyCapture(target: target)
        }
    }

    private func startKeyCapture(target: KeyCaptureTarget = .main) {
        cancel()
        captureTarget = target
        isCapturingKey = true
        captureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self = self, self.isCapturingKey else { return event }
            let code = event.keyCode
            if event.type == .flagsChanged {
                let name = TriggerKeyConfig.humanName(keyCode: code, characters: nil)
                let cfg = TriggerKeyConfig(keyCode: code, isModifier: true, displayName: name)
                if self.captureTarget == .polite { self.politeTriggerKey = cfg } else { self.triggerKey = cfg }
                self.stopKeyCapture()
                return nil
            } else if event.type == .keyDown {
                if code == 53 {
                    self.stopKeyCapture()
                    return nil
                }
                let name = TriggerKeyConfig.humanName(keyCode: code, characters: event.charactersIgnoringModifiers)
                let cfg = TriggerKeyConfig(keyCode: code, isModifier: false, displayName: name)
                if self.captureTarget == .polite { self.politeTriggerKey = cfg } else { self.triggerKey = cfg }
                self.stopKeyCapture()
                return nil
            }
            return event
        }
    }

    private func stopKeyCapture() {
        isCapturingKey = false
        if let m = captureMonitor {
            NSEvent.removeMonitor(m)
            captureMonitor = nil
        }
    }

    private func installEventMonitors() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged,.keyDown,.keyUp,.leftMouseDown,.rightMouseDown,.otherMouseDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleKeyEvent(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleKeyEvent(event)
            return event
        }
    }

    @objc nonisolated private func interrupted(_ note: Notification) {
        Task { @MainActor in self.cancel() }
    }
    @objc nonisolated private func deviceChanged(_ note: Notification) {
        guard let engine = note.object as? AVAudioEngine else { return }
        let identity = ObjectIdentifier(engine)
        Task { @MainActor in
            if let s = self.session, ObjectIdentifier(s.engine) == identity { self.cancel() }
        }
    }

    static let bits: [UInt16:UInt] = [59:1,56:2,60:4,55:8,54:16,58:32,61:64,62:8192,
                                    63:NSEvent.ModifierFlags.function.rawValue,57:NSEvent.ModifierFlags.capsLock.rawValue]
    private func handleKeyEvent(_ event: NSEvent) {
        guard isListeningEnabled, !isCapturingKey else { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type), hud.containsEvent(event) {
            return
        }
        let isMainKey = [.keyUp,.keyDown,.flagsChanged].contains(event.type) &&
            event.keyCode == triggerKey.keyCode && triggerKey.isModifier == (event.type == .flagsChanged)
        let isPoliteKey = [.keyUp,.keyDown,.flagsChanged].contains(event.type) &&
            event.keyCode == politeTriggerKey.keyCode && politeTriggerKey.isModifier == (event.type == .flagsChanged) &&
            politeTriggerKey.keyCode != triggerKey.keyCode
        let matchedKey: TriggerKeyConfig?
        let matchedMode: AIPolishMode
        if let active = activeTriggerKey, session != nil {
            if event.keyCode == active.keyCode && active.isModifier == (event.type == .flagsChanged) &&
               [.keyUp,.keyDown,.flagsChanged].contains(event.type) {
                matchedKey = active
                matchedMode = activeMode
            } else {
                matchedKey = nil
                matchedMode = activeMode
            }
        } else if isMainKey {
            matchedKey = triggerKey
            matchedMode = .light
        } else if isPoliteKey {
            matchedKey = politeTriggerKey
            matchedMode = .polite
        } else {
            matchedKey = nil
            matchedMode = .light
        }
        guard let key = matchedKey else {
            if (event.type == .keyDown && event.keyCode == 53) || phase == .starting || phase == .recording {
                cancel()
            }
            return
        }
        let flags = event.modifierFlags
        let bit = Self.bits[event.keyCode] ?? 0
        let down = key.isModifier ? flags.rawValue & bit != 0 : event.type == .keyDown
        if down {
            guard !triggerKeyHeld, event.type != .keyDown || !event.isARepeat else { return }
            let extra = flags.intersection([.shift,.control,.option,.command,.function])
                .subtracting(TriggerKeyConfig.modifierFlag(for: event.keyCode) ?? [])
            guard extra.isEmpty, flags.rawValue & 0x207f & ~bit == 0 else { cancel(); return }
            triggerKeyHeld = true
            if session == nil { begin(mode: matchedMode, key: key) }
            else if triggerMode == .toggle { finish() }
            else { cancel() }
        } else if triggerKeyHeld {
            triggerKeyHeld = false
            if triggerMode == .hold { finish() }
        }
    }

    private func valid(_ s: Session, _ expected: Session.Phase) -> Bool {
        guard session?.id == s.id, phase == expected, isListeningEnabled, !Task.isCancelled,
              ContinuousClock.now < s.deadline else { return false }
        if triggerMode == .hold && (expected == .starting || expected == .recording) {
            let code = activeTriggerKey?.keyCode ?? triggerKey.keyCode
            return triggerKeyHeld && CGEventSource.keyState(.combinedSessionState, key: code)
        }
        return true
    }

    private func enter(_ s: Session, _ next: Session.Phase, _ seconds: Int) {
        phase = next
        s.timeout?.cancel()
        s.deadline = next == .recording ? s.began + .seconds(300) : .now + .seconds(seconds)
        let limit = s.deadline
        s.timeout = Task { [weak self, weak s] in
            do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
            guard let s, self?.session?.id == s.id, self?.phase == next else { return }
            DebugLog.write(.timedOut)
            self?.cancel("時間切れ・貼付中止", failed: true)
        }
    }

    private func cancel(_ message: String = "取消", failed: Bool = false) {
        triggerKeyHeld = false
        guard let s = session else { return }
        phase = failed ? .failed : .cancelling
        s.work?.cancel()
        s.collector?.cancel()
        s.silence()
        if let az = s.analyzer { Task { await az.cancelAndFinishNow() } }
        reset(s,message)
    }

    private func reset(_ s: Session, _ message: String, warning: Bool = false) {
        guard session?.id == s.id else { return }
        if ProcessInfo.processInfo.environment["SHAVEAPP_MEMORY_CHECK"] == "1" {
            Task { [weak s, weak engine = s.engine, weak analyzer = s.analyzer, weak pipe = s.pipe, weak converter = s.converter] in
                try? await Task.sleep(for: .milliseconds(1400))
                DebugLog.write(s == nil && engine == nil && analyzer == nil && pipe == nil && converter == nil
                    ? .sessionReleased : .sessionRetained)
                var heap = malloc_statistics_t()
                malloc_zone_statistics(nil, &heap)
                DebugLog.memorySample(used: heap.size_in_use, reserved: heap.size_allocated)
            }
        }
        s.timeout?.cancel()
        s.timeout = nil
        s.work = nil
        s.collector = nil
        s.analyzer = nil
        let phaseWasCancelled = phase == .cancelling || phase == .failed
        session = nil
        phase = .idle
        isRecording = false
        isFinalizing = false
        meterHistory = Array(repeating: 0.04, count: 96)
        statusMessage = message
        if liveText.isEmpty || phaseWasCancelled || warning {
            let accent = warning ? NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.05, alpha: 1.0) : NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0)
            hud.show(message, accent: accent)
        }
        hud.dismiss()
        onStateChange?()
    }

    private func lenBucket(_ count: Int) -> String {
        if count == 0 { return "0" }
        if count <= 10 { return "1-10" }
        if count <= 50 { return "11-50" }
        return "50+"
    }

    private func msBetween(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> String {
        let d = from.duration(to: to).components
        let ms = Int64(d.seconds) * 1000 + d.attoseconds / 1_000_000_000_000_000
        return String(ms)
    }

    private func receive(_ s: Session, _ text: String, _ final: Bool) {
        guard session?.id == s.id, [.starting,.recording,.stopping,.finalizing].contains(phase) else { return }
        if final { s.finals += text; s.partial = ""; s.hudFinalShown = true } else { s.partial = text; s.hudInterimShown = true }
        let display = s.rules.apply(s.finals + s.partial)
        let hudAccent = s.mode == .polite ? NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.25, alpha: 1.0) : NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0)
        if display != liveText { liveText = display; hud.show("[\(s.mode.label)] \(display)", accent: hudAccent) }
    }

    private func begin(mode: AIPolishMode = .light, key: TriggerKeyConfig? = nil) {
        activeMode = mode
        activeTriggerKey = key ?? triggerKey
        let hints = postProcessor.aiHintTerms
        let s = Session(postProcessor.snapshot, mode: mode, aiHints: hints)
        if s.isSelfTarget {
            s.selfTextView = NSApp.keyWindow?.firstResponder as? NSTextView
            s.initialReason = s.selfTextView != nil ? "selfTextView" : "selfNoTextView"
            s.initialRole = s.selfTextView != nil ? "AXTextField" : "none"
        } else {
            let probe = PasteHelper.focusProbe(s.pid)
            s.initial = probe.element
            s.initialWindow = probe.window
            s.initialNoValue = probe.noValue
            s.initialReason = probe.reason
            s.initialRole = probe.role
        }
        DebugLog.diag([
            "seq": String(s.seq), "stage": "begin",
            "trigger": triggerMode.rawValue,
            "mode": mode.rawValue,
            "axTrusted": PasteHelper.isAccessibilityTrusted() ? "1" : "0",
            "pidPresent": s.pid != nil ? "1" : "0",
            "initAX": s.initialReason, "initRole": s.initialRole
        ])
        session = s
        enter(s,.starting,5)
        liveText = ""
        statusMessage = "準備中（\(mode.label)）"
        if mode == .polite || aiPolishEnabled {
            LocalAIPolisher.prewarm(mode: mode, hints: hints)
        }
        let hudAccent = mode == .polite ? NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.25, alpha: 1.0) : NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0)
        hud.show(statusMessage, accent: hudAccent)
        let kind = engineKind
        s.work = Task { [self, s] in
            do {
                guard self.valid(s,.starting) else { throw CancellationError() }
                let permission = AVCaptureDevice.authorizationStatus(for: .audio)
                if permission == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                }
                guard self.valid(s,.starting) else { throw CancellationError() }
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    self.cancel("マイク権限が必要です", failed: true); return
                }
                let locale = Locale(identifier: "ja-JP")
                let modules: [any SpeechModule]
                if kind == .st {
                    let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
                    guard self.valid(s,.starting) else { throw CancellationError() }
                    guard let supported else { self.cancel("日本語非対応", failed: true); return }
                    let module = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
                    modules = [module]
                    s.collector = Task { [weak self, weak s] in
                        for try await result in module.results {
                            guard let s, !Task.isCancelled, self?.session?.id == s.id else { return }
                            self?.receive(s, String(result.text.characters), result.isFinal)
                        }
                    }
                } else {
                    let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale)
                    guard self.valid(s,.starting) else { throw CancellationError() }
                    guard let supported else { self.cancel("日本語非対応", failed: true); return }
                    let module = DictationTranscriber(locale: supported, preset: .progressiveLongDictation)
                    modules = [module]
                    s.collector = Task { [weak self, weak s] in
                        for try await result in module.results {
                            guard let s, !Task.isCancelled, self?.session?.id == s.id else { return }
                            self?.receive(s, String(result.text.characters), result.isFinal)
                        }
                    }
                }
                let status = await AssetInventory.status(forModules: modules)
                guard self.valid(s,.starting) else { throw CancellationError() }
                var ready = status == .installed
                if !ready && kind == .dt && status == .supported {
                    let installed = await DictationTranscriber.installedLocales
                    guard self.valid(s,.starting) else { throw CancellationError() }
                    ready = installed.contains { $0.identifier == "ja_JP" || $0.identifier == "ja-JP" }
                }
                guard ready else { self.cancel("日本語モデルを確認してください", failed: true); return }
                let node = s.engine.inputNode
                let hw = node.outputFormat(forBus: 0)
                let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: hw)
                guard self.valid(s,.starting) else { throw CancellationError() }
                guard hw.sampleRate > 0, hw.channelCount > 0, let format, let pipe = AudioPipe(hw,format) else {
                    self.cancel("入力形式エラー",failed: true); return
                }
                let az = SpeechAnalyzer(modules: modules)
                let contextTerms = BuiltinBaseDictionary.speechContextTerms(
                    userTerms: s.aiHints,
                    baseTerms: BuiltinBaseDictionary.rules.map { $0.1 }
                )
                if !contextTerms.isEmpty {
                    let ctx = AnalysisContext()
                    ctx.contextualStrings[.general] = contextTerms
                    try? await az.setContext(ctx)
                    guard self.valid(s,.starting) else { throw CancellationError() }
                }
                s.analyzer = az
                s.pipe = pipe
                s.converter = pipe.converter
                let id = s.id
                node.installTap(onBus: 0, bufferSize: 2048, format: hw, block: pipe.tap(s.input) { [weak self] level in
                    Task { @MainActor in
                        guard let self, self.session?.id == id, self.phase == .recording else { return }
                        self.meterHistory.removeFirst()
                        self.meterHistory.append(CGFloat(max(0.04,min(1,level))))
                    }
                })
                s.tapped = true
                s.engine.prepare()
                guard self.valid(s,.starting) else { throw CancellationError() }
                try s.engine.start()
                guard self.valid(s,.starting) else { throw CancellationError() }
                try await az.prepareToAnalyze(in: format)
                guard self.valid(s,.starting) else { throw CancellationError() }
                try await az.start(inputSequence: s.stream)
                guard self.valid(s,.starting) else { throw CancellationError() }
                self.enter(s,.recording,300)
                self.isRecording = true
                self.statusMessage = "録音中 (" + kind.rawValue + ")"
                if self.liveText.isEmpty { self.hud.show(self.statusMessage) }
                self.onStateChange?()
            } catch {
                if self.session?.id == s.id { self.cancel("開始中止",failed: true) }
            }
        }
    }

    private func finish() {
        guard let s = session else { return }
        guard phase == .recording, ContinuousClock.now < s.deadline,
              s.began.duration(to: .now) >= .milliseconds(250),
              let az = s.analyzer, let collector = s.collector else { cancel(); return }
        s.stopBegan = ContinuousClock.now
        let pressMs = msBetween(s.began, s.stopBegan!)
        enter(s,.stopping,2)
        isRecording = false
        isFinalizing = true
        statusMessage = "確定中"
        onStateChange?()
        let stopping = s.silence()
        s.work = Task { [self, s] in
            guard self.valid(s,.stopping) else { return }
            await stopping?.value
            guard self.valid(s,.stopping) else { return }
            self.enter(s,.finalizing,10)
            do {
                guard self.valid(s,.finalizing) else { return }
                try await az.finalizeAndFinishThroughEndOfInput()
                guard self.valid(s,.finalizing) else { return }
                try await collector.value
                guard self.valid(s,.finalizing) else { return }
                let preText = s.rules.removeFillers ? FillerFilter.apply(s.finals) : s.finals
                let shouldAI = (s.mode == .polite || self.aiPolishEnabled) && LocalAIPolisher.isAvailable
                let aiInput: String
                if shouldAI && !preText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let hudAccent = s.mode == .polite ? NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.25, alpha: 1.0) : NSColor(calibratedRed: 0.16, green: 0.83, blue: 1.0, alpha: 1.0)
                    self.hud.show("[\(s.mode.label)] AI整文中…", accent: hudAccent)
                    self.aiMetrics.aiAttempts += 1
                    let polished = await LocalAIPolisher.polishDetailed(preText, mode: s.mode, hints: s.aiHints)
                    guard self.valid(s,.finalizing) else { return }
                    self.aiMetrics.lastAIMs = polished.elapsedMs
                    switch polished.outcome {
                    case .applied:
                        self.aiMetrics.aiSuccesses += 1
                        self.aiMetrics.aiCorrections += 1
                        self.aiMetrics.lastOutcomeLabel = "補正"
                    case .unchanged:
                        self.aiMetrics.aiSuccesses += 1
                        self.aiMetrics.aiUnchanged += 1
                        self.aiMetrics.lastOutcomeLabel = "変更なし"
                    case .rejected(let reason):
                        self.aiMetrics.aiRejected += 1
                        self.aiMetrics.lastOutcomeLabel = "棄却(\(reason))"
                    case .skipped:
                        self.aiMetrics.lastOutcomeLabel = "スキップ"
                    }
                    aiInput = polished.text
                    if polished.usedAI && !s.isSelfTarget {
                        let detected = self.autoLearnQueue.observeAll(
                            before: preText,
                            after: polished.text,
                            existingExactFroms: Set(self.exactRules.map { $0.from })
                        )
                        self.aiMetrics.learnCandidatesDetected += detected.count
                        self.autoLearnCandidates = self.autoLearnQueue.items
                    }
                } else {
                    aiInput = preText
                }
                let dictResult = s.rules.applyDictOnlyDetailed(aiInput)
                self.aiMetrics.dictReplacements += dictResult.replacements
                let text = dictResult.text
                let stopMs = s.stopBegan.map { self.msBetween($0, .now) } ?? "-"
                guard !s.finals.isEmpty, !text.isEmpty else {
                    let res: String
                    if !s.finals.isEmpty {
                        DebugLog.write(.emptyAfterRules)
                        res = "emptyAfterRules"
                    } else if s.partial.isEmpty {
                        DebugLog.write(.noFinal)
                        res = "noFinal"
                    } else {
                        DebugLog.write(.partialOnly)
                        res = "partialOnly"
                    }
                    DebugLog.diag([
                        "seq": String(s.seq), "stage": "finish",
                        "trigger": self.triggerMode.rawValue,
                        "axTrusted": PasteHelper.isAccessibilityTrusted() ? "1" : "0",
                        "initAX": s.initialReason, "initRole": s.initialRole,
                        "hudInterim": s.hudInterimShown ? "1" : "0",
                        "hudFinal": s.hudFinalShown ? "1" : "0",
                        "lenBucket": "0",
                        "pressMs": pressMs, "stopMs": stopMs,
                        "result": res, "outcome": "noDeliver"
                    ])
                    self.reset(s,"確定文なし（\(res)）", warning: true)
                    return
                }
                self.enter(s,.delivering,2)
                self.liveText = text
                self.lastDeliveredText = text
                self.hud.show(text)
                let report: PasteHelper.DeliverReport
                if s.isSelfTarget {
                    if NSApp.isActive,
                       let editor = s.selfTextView,
                       NSApp.keyWindow?.firstResponder === editor,
                       self.valid(s, .delivering) {
                        editor.insertText(text, replacementRange: editor.selectedRange())
                        report = PasteHelper.DeliverReport(
                            message: "アプリ内入力欄へ直接入力済み",
                            outcome: "self_directInsert", sentCmdV: false,
                            initAX: s.initialReason, currAX: "selfTextView", currRole: "AXTextField",
                            sameWin: "1", sameRole: "1", cfEq: "self1", restore: "notNeeded"
                        )
                    } else {
                        report = PasteHelper.DeliverReport(
                            message: "アプリ内に保持（入力欄のフォーカスが移動）",
                            outcome: "copy_selfFocusChanged", sentCmdV: false,
                            initAX: s.initialReason, currAX: "selfChanged", currRole: "none",
                            sameWin: "na", sameRole: "na", cfEq: "self0", restore: "notNeeded"
                        )
                    }
                } else {
                    report = PasteHelper.deliverDetailed(text, restore: self.restoreClipboard, pid: s.pid, initial: s.initial, initialWindow: s.initialWindow, initialNoValue: s.initialNoValue, initialReason: s.initialReason, initialRole: s.initialRole) {
                        self.valid(s,.delivering)
                    }
                }
                DebugLog.diag([
                    "seq": String(s.seq), "stage": "deliver",
                    "trigger": self.triggerMode.rawValue,
                    "axTrusted": PasteHelper.isAccessibilityTrusted() ? "1" : "0",
                    "pidPresent": s.pid != nil ? "1" : "0",
                    "initAX": report.initAX, "initRole": s.initialRole,
                    "currAX": report.currAX, "currRole": report.currRole,
                    "sameWin": report.sameWin, "sameRole": report.sameRole, "cfEq": report.cfEq,
                    "hudInterim": s.hudInterimShown ? "1" : "0",
                    "hudFinal": s.hudFinalShown ? "1" : "0",
                    "lenBucket": self.lenBucket(text.count),
                    "pressMs": pressMs, "stopMs": stopMs,
                    "result": "final", "outcome": report.outcome, "restore": report.restore
                ])
                let deliveredOK = report.sentCmdV || report.outcome == "self_directInsert"
                if report.sentCmdV { DebugLog.write(.pasteEvent) }
                else if report.outcome.hasPrefix("copy_") { DebugLog.write(.copyOnly) }
                else if !deliveredOK { DebugLog.write(.clipboardBlocked) }
                self.reset(s, report.message, warning: !deliveredOK)
            } catch {
                if self.session?.id == s.id {
                    DebugLog.write(.analysisFailed)
                    let stopMs = s.stopBegan.map { self.msBetween($0, .now) } ?? "-"
                    DebugLog.diag([
                        "seq": String(s.seq), "stage": "finish",
                        "trigger": self.triggerMode.rawValue,
                        "axTrusted": PasteHelper.isAccessibilityTrusted() ? "1" : "0",
                        "initAX": s.initialReason, "initRole": s.initialRole,
                        "hudInterim": s.hudInterimShown ? "1" : "0",
                        "hudFinal": s.hudFinalShown ? "1" : "0",
                        "pressMs": pressMs, "stopMs": stopMs,
                        "result": "analysisFailed", "outcome": "aborted"
                    ])
                    self.cancel("確定失敗",failed: true)
                }
            }
        }
    }
}

// MARK: - App Metadata

private enum AppInfo {
    static let studioName = "スタジオみかさがわ"
    static let studioEnglish = "STUDIO MIKASAGAWA"
    static var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.2"
    }
    static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "8"
    }
    static var versionLabel: String {
        "v\(shortVersion) (\(buildNumber))"
    }
}

// MARK: - FabFilter-Inspired Theme & Dictionary Sheet

private enum FFTheme {
    static let bg = Color(red: 0.075, green: 0.088, blue: 0.115)
    static let panel = Color(red: 0.105, green: 0.122, blue: 0.157)
    static let panelElevated = Color(red: 0.135, green: 0.156, blue: 0.200)
    static let border = Color(red: 0.20, green: 0.23, blue: 0.29)
    static let cyan = Color(red: 0.16, green: 0.83, blue: 1.0)
    static let amber = Color(red: 1.0, green: 0.70, blue: 0.05)
    static let emerald = Color(red: 0.18, green: 0.90, blue: 0.62)
    static let coral = Color(red: 1.0, green: 0.35, blue: 0.37)
    static let textPrimary = Color(white: 0.95)
    static let textSecondary = Color(red: 0.62, green: 0.67, blue: 0.75)
}

private struct CyberToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: compact ? 6 : 8) {
                configuration.label
                    .opacity(isEnabled ? 1.0 : 0.45)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Text(on ? "ON" : "OFF")
                        .font(.system(size: compact ? 8.5 : 9, weight: .bold, design: .monospaced))
                        .foregroundColor(on ? FFTheme.cyan : FFTheme.textSecondary)
                    ZStack(alignment: on ? .trailing : .leading) {
                        Capsule()
                            .fill(on ? FFTheme.cyan.opacity(isEnabled ? 0.92 : 0.38) : Color(red: 0.23, green: 0.26, blue: 0.32))
                            .overlay(
                                Capsule().stroke(on ? FFTheme.cyan : FFTheme.border, lineWidth: 1)
                            )
                            .frame(width: compact ? 28 : 32, height: compact ? 15 : 17)
                        Circle()
                            .fill(on ? Color.white : Color(white: 0.72))
                            .frame(width: compact ? 11 : 13, height: compact ? 11 : 13)
                            .padding(.horizontal, 2)
                    }
                }
                .opacity(isEnabled ? 1.0 : 0.45)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: on)
    }
}

struct DictionaryRegistrationSheet: View {
    @ObservedObject var controller: ShaveAppController

    private var filteredRules: [ExactRule] {
        let q = controller.dictFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return controller.exactRules }
        return controller.exactRules.filter {
            $0.from.localizedCaseInsensitiveContains(q) || $0.to.localizedCaseInsensitiveContains(q)
        }
    }

    private var filteredCandidates: [AutoLearnCandidate] {
        let q = controller.autoLearnFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return controller.autoLearnCandidates }
        return controller.autoLearnCandidates.filter {
            $0.from.localizedCaseInsensitiveContains(q) || $0.to.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DICTIONARY REGISTRATION")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(FFTheme.cyan)
                    Text("誤認識の置換ルールを登録・編集できます（最大10,000件 / 音声認識への優先語彙は上位80語を分離供給）")
                        .font(.system(size: 10.5))
                        .foregroundColor(FFTheme.textSecondary)
                }
                Spacer()
                Button("閉じる") {
                    controller.showDictionarySheet = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("誤認識 / 読み（置換前）")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(FFTheme.textSecondary)
                    TextField("例: しゃべあぷ", text: $controller.dictFromText)
                        .textFieldStyle(.roundedBorder)
                }
                Image(systemName: "arrow.right")
                    .foregroundColor(FFTheme.cyan)
                    .padding(.top, 16)
                VStack(alignment: .leading, spacing: 4) {
                    Text("正しい表記（置換後）")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(FFTheme.textSecondary)
                    TextField("例: ShaveApp", text: $controller.dictToText)
                        .textFieldStyle(.roundedBorder)
                }
                Button(action: register) {
                    Text(controller.editingOriginalFrom != nil ? "更新" : "登録")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(canSubmit ? (controller.editingOriginalFrom != nil ? FFTheme.amber : FFTheme.cyan) : FFTheme.border)
                        .cornerRadius(7)
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .padding(.top, 16)
                if controller.editingOriginalFrom != nil {
                    Button("取消") {
                        controller.cancelEditDictRule()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 16)
                }
            }
            .padding(12)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(controller.editingOriginalFrom != nil ? FFTheme.amber.opacity(0.6) : FFTheme.border, lineWidth: 1))
            .cornerRadius(10)

            HStack {
                Text("ユーザー辞書: \(filteredRules.count) / \(controller.exactRules.count)件（上限 10,000）\(controller.regexRuleCount > 0 ? " · 正規表現 \(controller.regexRuleCount)件" : "") · 内蔵 \(controller.baseRuleCount)語")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)
                Spacer()
                TextField("辞書を検索...", text: $controller.dictFilterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
                    .controlSize(.small)
            }

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(filteredRules) { rule in
                        HStack(spacing: 10) {
                            Text(rule.from)
                                .font(.system(size: 12))
                                .foregroundColor(FFTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10))
                                .foregroundColor(FFTheme.cyan.opacity(0.7))
                            Text(rule.to)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(FFTheme.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(action: { controller.beginEditDictRule(rule) }) {
                                Image(systemName: "pencil.circle.fill")
                                    .foregroundColor(FFTheme.cyan.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            Button(action: { controller.deleteDictRule(from: rule.from) }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(FFTheme.textSecondary.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(FFTheme.panelElevated.opacity(0.7))
                        .cornerRadius(6)
                    }
                }
            }
            .frame(height: 170)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("自動学習候補（AI補正から抽出）")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(FFTheme.amber)
                    Text("\(filteredCandidates.count) / \(controller.autoLearnCandidates.count)件")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(FFTheme.amber.opacity(controller.autoLearnCandidates.isEmpty ? 0.35 : 0.95))
                        .cornerRadius(4)
                    Spacer()
                    if !controller.autoLearnCandidates.isEmpty {
                        TextField("候補を検索...", text: $controller.autoLearnFilterText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 130)
                            .controlSize(.mini)
                    }
                }
                if controller.autoLearnCandidates.isEmpty {
                    Text("AI整文で短い語句が修正されると、ここにワンクリック登録候補が溜まります。")
                        .font(.system(size: 10))
                        .foregroundColor(FFTheme.textSecondary)
                } else if filteredCandidates.isEmpty {
                    Text("検索条件に一致する候補はありません。")
                        .font(.system(size: 10))
                        .foregroundColor(FFTheme.textSecondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(filteredCandidates) { item in
                                HStack(spacing: 8) {
                                    Text("\(item.from) → \(item.to)")
                                        .font(.system(size: 11))
                                        .foregroundColor(FFTheme.textPrimary)
                                        .lineLimit(1)
                                    Text("×\(item.count)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundColor(FFTheme.amber)
                                    Spacer()
                                    Button("登録") {
                                        controller.promoteAutoLearnCandidate(item)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(FFTheme.cyan)
                                    .controlSize(.mini)
                                    Button(action: { controller.dismissAutoLearnCandidate(item) }) {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundColor(FFTheme.textSecondary.opacity(0.75))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }
            .padding(10)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(FFTheme.amber.opacity(0.35), lineWidth: 1))
            .cornerRadius(8)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    Toggle("フィラー除去（えーと・あのー等）", isOn: Binding(
                        get: { controller.fillerRemovalEnabled },
                        set: { controller.setFillerRemoval($0) }
                    ))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(FFTheme.textPrimary)
                    .toggleStyle(CyberToggleStyle(compact: true))

                    Toggle("内蔵基礎辞書（\(BuiltinBaseDictionary.rules.count)語）", isOn: Binding(
                        get: { controller.baseDictEnabled },
                        set: { controller.setBaseDictEnabled($0) }
                    ))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(FFTheme.textPrimary)
                    .toggleStyle(CyberToggleStyle(compact: true))
                }

                TextField("プレビュー入力（例: えーと、しゃべあぷです）", text: $controller.dictPreviewText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                if !controller.dictPreviewText.isEmpty {
                    HStack(spacing: 6) {
                        Text("結果:")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(FFTheme.cyan)
                        Text(controller.previewDictText(controller.dictPreviewText))
                            .font(.system(size: 11.5))
                            .foregroundColor(FFTheme.textPrimary)
                            .lineLimit(2)
                        Spacer()
                    }
                }
            }
            .padding(10)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(FFTheme.border, lineWidth: 1))
            .cornerRadius(8)
        }
        .padding(18)
        .frame(width: 560)
        .background(FFTheme.bg)
        .preferredColorScheme(.dark)
    }

    private var canSubmit: Bool {
        !controller.dictFromText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !controller.dictToText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func register() {
        if let oldFrom = controller.editingOriginalFrom {
            controller.saveEditedDictRule(oldFrom: oldFrom, from: controller.dictFromText, to: controller.dictToText)
        } else {
            controller.addDictRule(from: controller.dictFromText, to: controller.dictToText)
        }
        controller.dictFromText = ""
        controller.dictToText = ""
    }
}

struct MainPluginView: View {
    @ObservedObject var controller: ShaveAppController

    private var accentColor: Color {
        if controller.isRecording { return FFTheme.coral }
        if controller.isFinalizing { return FFTheme.amber }
        if !controller.axTrusted { return FFTheme.amber }
        return controller.isListeningEnabled ? FFTheme.cyan : FFTheme.textSecondary
    }

    private var statusBadgeText: String {
        if controller.isRecording { return "LISTENING" }
        if controller.isFinalizing { return "FINALIZING" }
        if !controller.isListeningEnabled { return "BYPASS" }
        return "READY"
    }

    var body: some View {
        VStack(spacing: 14) {
            headerBar

            if !controller.micAuthorized {
                microphoneBanner
            }

            if !controller.axTrusted {
                accessibilityBanner
            }

            analyzerDisplay

            controlDeck

            aiControlBar

            aiMetricsBar

            hudControlBar

            footerBar
        }
        .padding(18)
        .frame(width: 680, height: 590 + (controller.micAuthorized ? 0 : 56) + (controller.axTrusted ? 0 : 56))
        .background(
            LinearGradient(
                colors: [FFTheme.bg, Color(red: 0.055, green: 0.065, blue: 0.088)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .sheet(isPresented: $controller.showDictionarySheet) {
            DictionaryRegistrationSheet(controller: controller)
        }
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(accentColor)
                .frame(width: 10, height: 10)
                .shadow(color: accentColor.opacity(0.8), radius: 6)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("SHAVEAPP")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .tracking(2.2)
                        .foregroundColor(FFTheme.textPrimary)
                    Text(AppInfo.versionLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(FFTheme.cyan.opacity(0.9))
                }
                Text("LOCAL SPEECH ANALYZER · 0 YEN / ON-DEVICE · \(AppInfo.studioEnglish)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)
            }

            Spacer()

            Text(statusBadgeText)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(accentColor.opacity(0.14))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(accentColor.opacity(0.5), lineWidth: 1))
                .cornerRadius(6)

            Button(action: { controller.isListeningEnabled.toggle() }) {
                HStack(spacing: 5) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .bold))
                    Text(controller.isListeningEnabled ? "ON" : "OFF")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                }
                .foregroundColor(controller.isListeningEnabled ? FFTheme.emerald : FFTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(FFTheme.panelElevated)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(controller.isListeningEnabled ? FFTheme.emerald.opacity(0.55) : FFTheme.border, lineWidth: 1)
                )
                .cornerRadius(7)
            }
            .buttonStyle(.plain)
        }
    }

    private var microphoneBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.slash.fill")
                .foregroundColor(FFTheme.cyan)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text("マイクの権限がオフです")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(FFTheme.textPrimary)
                Text("「設定を開く」から プライバシーとセキュリティ → マイク で ShaveApp をオンにしてください。")
                    .font(.system(size: 10.5))
                    .foregroundColor(FFTheme.textSecondary)
            }
            Spacer()
            Button(action: { controller.requestMicrophone() }) {
                Text("設定を開く")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(FFTheme.cyan)
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(FFTheme.cyan.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.cyan.opacity(0.5), lineWidth: 1))
        .cornerRadius(10)
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(FFTheme.amber)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text("自動貼り付けの権限（アクセシビリティ）がオフです")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(FFTheme.textPrimary)
                Text("システム設定で ShaveApp をオンにすると、キーを離すだけで自動入力されます。")
                    .font(.system(size: 10.5))
                    .foregroundColor(FFTheme.textSecondary)
            }
            Spacer()
            Button(action: { controller.requestAccessibility() }) {
                Text("設定を開く")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(FFTheme.amber)
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(FFTheme.amber.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.amber.opacity(0.5), lineWidth: 1))
        .cornerRadius(10)
    }

    private var analyzerDisplay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(red: 0.055, green: 0.068, blue: 0.092))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(accentColor.opacity(controller.isRecording ? 0.65 : 0.28), lineWidth: 1)
                )

            VStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { _ in
                    Spacer()
                    Rectangle()
                        .fill(Color.white.opacity(0.04))
                        .frame(height: 1)
                }
                Spacer()
            }
            .padding(.vertical, 12)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 1.5) {
                    ForEach(Array(controller.meterHistory.enumerated()), id: \.offset) { idx, val in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(
                                LinearGradient(
                                    colors: controller.isRecording
                                        ? [FFTheme.amber, FFTheme.coral]
                                        : [accentColor.opacity(0.38), accentColor.opacity(0.14)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: max(2.5, val * 74))
                            .animation(.easeOut(duration: 0.06), value: val)
                            .id(idx)
                    }
                }
                .frame(height: 78)

                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(controller.isRecording ? "LIVE TRANSCRIPT" : "LAST OUTPUT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(accentColor.opacity(0.9))
                        Spacer()
                        Text("\(controller.triggerKey.displayName) · \(controller.triggerMode == .hold ? "長押し" : "トグル")")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(FFTheme.textSecondary)
                    }

                    Text(
                        !controller.liveText.isEmpty
                            ? controller.liveText
                            : "\(controller.triggerKey.displayName) を押したまま話して、離すとアクティブなアプリへ自動入力されます。"
                    )
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(!controller.liveText.isEmpty ? FFTheme.textPrimary : FFTheme.textSecondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
        }
        .frame(height: 170)
    }

    private var controlDeck: some View {
        HStack(spacing: 12) {
            // Module 1: Trigger Key
            VStack(alignment: .leading, spacing: 8) {
                Text("TRIGGER KEY")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)

                Menu {
                    ForEach(TriggerKeyConfig.presets, id: \.keyCode) { preset in
                        Button {
                            controller.triggerKey = preset
                        } label: {
                            HStack {
                                Text(preset.displayName)
                                if controller.triggerKey == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("カスタムキーを設定…") {
                        controller.beginKeyCapture()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(controller.triggerKey.displayName)
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .foregroundColor(FFTheme.cyan)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(FFTheme.textSecondary)
                    }
                }
                .menuStyle(.borderlessButton)

                Button(action: { controller.toggleKeyCapture(target: .main) }) {
                    let capturingMain = controller.isCapturingKey && controller.captureTarget == .main
                    Text(capturingMain ? "キーを押してください…" : "キーを変更（任意キー）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(capturingMain ? .black : FFTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(capturingMain ? FFTheme.amber : FFTheme.panelElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(capturingMain ? FFTheme.amber : FFTheme.border, lineWidth: 1)
                        )
                        .cornerRadius(7)
                }
                .buttonStyle(.plain)

                Picker("", selection: $controller.triggerMode) {
                    Text("長押し").tag(TriggerMode.hold)
                    Text("トグル").tag(TriggerMode.toggle)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.border, lineWidth: 1))
            .cornerRadius(10)

            // Module 2: Engine & Startup
            VStack(alignment: .leading, spacing: 9) {
                Text("ENGINE & STARTUP")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)

                Picker("", selection: $controller.engineKind) {
                    Text("DT (高精度)").tag(EngineKind.dt)
                    Text("ST (超高速)").tag(EngineKind.st)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Toggle(isOn: $controller.restoreClipboard) {
                    Text("クリップボード復元")
                        .font(.system(size: 11))
                        .foregroundColor(FFTheme.textPrimary)
                        .lineLimit(1)
                }
                .toggleStyle(CyberToggleStyle(compact: true))

                Toggle(isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                )) {
                    Text("ログイン時に起動")
                        .font(.system(size: 11))
                        .foregroundColor(FFTheme.textPrimary)
                        .lineLimit(1)
                }
                .toggleStyle(CyberToggleStyle(compact: true))

                if controller.launchAtLoginStatus == .requiresApproval {
                    Button("システム設定で許可…") {
                        LaunchAtLoginHelper.openLoginItemsSettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(FFTheme.amber)
                } else if let err = controller.launchAtLoginError {
                    Text(err)
                        .font(.system(size: 9))
                        .foregroundColor(FFTheme.coral)
                        .lineLimit(1)
                        .help(err)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.border, lineWidth: 1))
            .cornerRadius(10)

            // Module 3: Dictionary & System
            VStack(alignment: .leading, spacing: 9) {
                Text("DICTIONARY & SYSTEM")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)

                HStack {
                    Text("辞書ルール")
                        .font(.system(size: 11.5))
                        .foregroundColor(FFTheme.textSecondary)
                    Spacer()
                    Text("\(controller.ruleCount)")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(FFTheme.textPrimary)
                }

                Button(action: { controller.showDictionarySheet = true }) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus.circle.fill")
                        Text("辞書登録・管理")
                        if !controller.autoLearnCandidates.isEmpty {
                            Text("\(controller.autoLearnCandidates.count)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundColor(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(FFTheme.amber)
                                .cornerRadius(4)
                        }
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(FFTheme.cyan)
                    .cornerRadius(7)
                }
                .buttonStyle(.plain)

                HStack(spacing: 8) {
                    Button(action: { controller.reloadDict() }) {
                        Text("再読込")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(FFTheme.panelElevated)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(FFTheme.border, lineWidth: 1))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)

                    Button(action: { controller.openDictFile() }) {
                        Text("JSON")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(FFTheme.panelElevated)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(FFTheme.border, lineWidth: 1))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.axTrusted ? FFTheme.emerald : FFTheme.amber)
                        .frame(width: 7, height: 7)
                    Text(controller.axTrusted ? "自動貼付: 許可済み" : "自動貼付: 未許可")
                        .font(.system(size: 10.5))
                        .foregroundColor(controller.axTrusted ? FFTheme.emerald : FFTheme.amber)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(FFTheme.panel)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.border, lineWidth: 1))
            .cornerRadius(10)
        }
        .frame(height: 152)
    }

    private var aiControlBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("AI POLISH")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)
                Text(LocalAIPolisher.availabilityMessage)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(LocalAIPolisher.isAvailable ? FFTheme.cyan : FFTheme.amber)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((LocalAIPolisher.isAvailable ? FFTheme.cyan : FFTheme.amber).opacity(0.14))
                    .cornerRadius(4)
            }

            Divider().frame(height: 16).opacity(0.35)

            Toggle("ライトAI整文", isOn: $controller.aiPolishEnabled)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(FFTheme.textPrimary)
                .toggleStyle(CyberToggleStyle(compact: true))
                .frame(width: 155)

            Spacer()

            HStack(spacing: 8) {
                Text("丁寧キー")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(FFTheme.amber)

                Menu {
                    ForEach(TriggerKeyConfig.presets, id: \.keyCode) { preset in
                        Button {
                            controller.politeTriggerKey = preset
                        } label: {
                            HStack {
                                Text(preset.displayName)
                                if controller.politeTriggerKey == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("カスタムキーを設定…") {
                        controller.beginKeyCapture(target: .polite)
                    }
                } label: {
                    Text(controller.politeTriggerKey.displayName)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(FFTheme.amber)
                        .fixedSize()
                }
                .menuStyle(.borderlessButton)

                Button(action: { controller.toggleKeyCapture(target: .polite) }) {
                    let capturingPolite = controller.isCapturingKey && controller.captureTarget == .polite
                    Text(capturingPolite ? "キーを押す…" : "変更")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(capturingPolite ? .black : FFTheme.amber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(capturingPolite ? FFTheme.amber : FFTheme.panelElevated)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(FFTheme.amber.opacity(0.45), lineWidth: 1))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FFTheme.panel)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.border, lineWidth: 1))
        .cornerRadius(10)
    }

    private var aiMetricsBar: some View {
        let m = controller.aiMetrics
        return HStack(spacing: 10) {
            Text("累計")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(FFTheme.textSecondary)
            metricChip("AI実行", "\(m.aiAttempts)", FFTheme.textPrimary)
                .help("起動後のAI整文の試行回数（累計）")
            metricChip("成功", "\(m.aiSuccesses)", FFTheme.emerald)
                .help("ガードを通過した回数（補正＋変更なしの累計）")
            metricChip("補正", "\(m.aiCorrections)", FFTheme.cyan)
                .help("AI整文で文章が実際に変化した回数（累計）")
            metricChip("候補", "\(m.learnCandidatesDetected)", FFTheme.amber)
                .help("AI補正から抽出した自動学習候補の累計件数")
            metricChip("置換", "\(m.dictReplacements)", FFTheme.cyan)
                .help("内蔵辞書・ユーザー辞書・正規表現による置換回数の累計")
            Spacer()
            Text("直近 \(m.lastAIMs)ms · \(m.lastOutcomeLabel)")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundColor(FFTheme.textSecondary)
                .lineLimit(1)
                .help("直近1回のAI処理時間と結果（補正 / 変更なし / 棄却理由: empty, tooLong, tooShort, badPrefix, termInjection, timeoutOrError）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(FFTheme.panel.opacity(0.85))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(FFTheme.border.opacity(0.8), lineWidth: 1))
        .cornerRadius(8)
    }

    private func metricChip(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9.5))
                .foregroundColor(FFTheme.textSecondary)
            Text(value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(color)
        }
    }

    private var hudControlBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text("HUD")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(FFTheme.textSecondary)
                Toggle("入力中HUDを表示", isOn: $controller.hudEnabled)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(FFTheme.textPrimary)
                    .toggleStyle(CyberToggleStyle(compact: true))
                    .frame(width: 190)
            }

            Text("ドラッグで位置移動可")
                .font(.system(size: 10))
                .foregroundColor(FFTheme.textSecondary)

            Spacer()

            Button(action: { controller.previewHUD() }) {
                Text("表示テスト")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(controller.hudEnabled ? FFTheme.cyan : FFTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(FFTheme.panelElevated)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke((controller.hudEnabled ? FFTheme.cyan : FFTheme.border).opacity(0.45), lineWidth: 1))
                    .cornerRadius(5)
            }
            .buttonStyle(.plain)
            .disabled(!controller.hudEnabled)

            Button(action: { controller.resetHUDPosition() }) {
                Text("位置リセット")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(FFTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(FFTheme.panelElevated)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(FFTheme.border, lineWidth: 1))
                    .cornerRadius(5)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(FFTheme.panel)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FFTheme.border, lineWidth: 1))
        .cornerRadius(10)
    }

    private var footerBar: some View {
        HStack {
            Text(controller.statusMessage)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(FFTheme.textSecondary)
                .lineLimit(1)

            Spacer()

            Text("制作: \(AppInfo.studioName) · \(AppInfo.versionLabel)")
                .font(.system(size: 10))
                .foregroundColor(FFTheme.textSecondary.opacity(0.85))
                .padding(.trailing, 6)

            Button(action: { NSApp.terminate(nil) }) {
                Text("終了")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(FFTheme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(FFTheme.panel)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(FFTheme.border, lineWidth: 1))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - AppDelegate (Menu Bar First, Hidden Window on Launch)

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var mainWindow: NSWindow?
    private let controller = ShaveAppController()

    private var statusMenuItem: NSMenuItem!
    private var toggleEnableMenuItem: NSMenuItem!
    private var loginMenuItem: NSMenuItem!
    private var axMenuItem: NSMenuItem!
    private var triggerKeyMenuItems: [UInt16: NSMenuItem] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.onStateChange = { [weak self] in
            DispatchQueue.main.async {
                self?.updateMenuBarUI()
            }
        }
        setupStatusBar()
        controller.start()
        updateMenuBarUI()
        // On first launch (when required permissions aren't granted yet), open the guided panel automatically.
        if !controller.micAuthorized || !controller.axTrusted {
            showMainWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func menuWillOpen(_ menu: NSMenu) {
        controller.refreshAXStatus()
        controller.launchAtLogin = LaunchAtLoginHelper.isEnabled
        updateMenuBarUI()
    }

    func windowWillClose(_ notification: Notification) {
        // Return cleanly to menu bar mode when window is closed
        NSApp.setActivationPolicy(.accessory)
    }

    private func buildMainWindow() {
        let hosting = NSHostingController(rootView: MainPluginView(controller: controller))
        let w = NSWindow(contentViewController: hosting)
        w.title = "ShaveApp — Local Speech Analyzer"
        w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.backgroundColor = NSColor(calibratedRed: 0.075, green: 0.088, blue: 0.115, alpha: 1.0)
        w.center()
        w.isReleasedWhenClosed = false
        w.delegate = self
        self.mainWindow = w
    }

    @objc private func showMainWindow() {
        if mainWindow == nil {
            buildMainWindow()
        }
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openDictionaryFromMenu() {
        showMainWindow()
        controller.showDictionarySheet = true
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = CuteMenuBarIcon.makeImage(recording: false, paused: false)
        statusItem.button?.toolTip = "ShaveApp"

        let menu = NSMenu()
        menu.delegate = self

        statusMenuItem = NSMenuItem(title: "ShaveApp — 待機中", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        let openItem = NSMenuItem(title: "コントロールパネルを開く", action: #selector(showMainWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let dictItem = NSMenuItem(title: "辞書登録・管理...", action: #selector(openDictionaryFromMenu), keyEquivalent: "d")
        dictItem.target = self
        menu.addItem(dictItem)

        toggleEnableMenuItem = NSMenuItem(title: "音声入力を一時停止", action: #selector(toggleEnabled), keyEquivalent: "")
        toggleEnableMenuItem.target = self
        menu.addItem(toggleEnableMenuItem)

        let triggerMenuItem = NSMenuItem(title: "トリガーキー", action: nil, keyEquivalent: "")
        let triggerSubmenu = NSMenu()
        for preset in TriggerKeyConfig.presets {
            let item = NSMenuItem(title: preset.displayName, action: #selector(selectPresetTriggerKey(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(preset.keyCode)
            triggerSubmenu.addItem(item)
            triggerKeyMenuItems[preset.keyCode] = item
        }
        triggerSubmenu.addItem(.separator())
        let customKeyItem = NSMenuItem(title: "カスタムキーを設定…", action: #selector(openCustomKeyCapture), keyEquivalent: "")
        customKeyItem.target = self
        triggerSubmenu.addItem(customKeyItem)
        triggerMenuItem.submenu = triggerSubmenu
        menu.addItem(triggerMenuItem)

        menu.addItem(.separator())

        loginMenuItem = NSMenuItem(title: "ログイン時に起動", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        axMenuItem = NSMenuItem(title: "アクセシビリティ: 確認中...", action: #selector(openAX), keyEquivalent: "")
        axMenuItem.target = self
        menu.addItem(axMenuItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "ShaveApp を終了", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateMenuBarUI() {
        statusItem.button?.image = CuteMenuBarIcon.makeImage(
            recording: controller.isRecording,
            paused: !controller.isListeningEnabled
        )
        let prefix = "ShaveApp \(AppInfo.versionLabel) (\(AppInfo.studioName))"
        if controller.isRecording {
            statusMenuItem.title = "\(prefix) — 録音中 (\(controller.engineKind.rawValue))"
        } else if !controller.isListeningEnabled {
            statusMenuItem.title = "\(prefix) — 一時停止中"
        } else {
            statusMenuItem.title = "\(prefix) — 待機中 (\(controller.triggerKey.displayName))"
        }
        toggleEnableMenuItem.title = controller.isListeningEnabled ? "音声入力を一時停止" : "音声入力を有効化"
        for (code, item) in triggerKeyMenuItems {
            item.state = (controller.triggerKey.keyCode == code && controller.triggerKey.isModifier) ? .on : .off
        }
        loginMenuItem.state = controller.launchAtLogin ? .on : .off
        axMenuItem.title = controller.axTrusted
            ? "自動貼付 (アクセシビリティ): ✅ 許可済み"
            : "自動貼付 (アクセシビリティ): ⚠️ 未許可（クリックで設定）"
    }

    @objc private func toggleEnabled() {
        controller.isListeningEnabled.toggle()
        updateMenuBarUI()
    }

    @objc private func toggleLaunchAtLogin() {
        controller.setLaunchAtLogin(!controller.launchAtLogin)
    }

    @objc private func openAX() {
        controller.requestAccessibility()
    }

    @objc private func selectPresetTriggerKey(_ sender: NSMenuItem) {
        let code = UInt16(sender.tag)
        if let preset = TriggerKeyConfig.presets.first(where: { $0.keyCode == code }) {
            controller.triggerKey = preset
            updateMenuBarUI()
        }
    }

    @objc private func openCustomKeyCapture() {
        showMainWindow()
        controller.beginKeyCapture()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
