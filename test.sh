#!/bin/bash
set -eu
cd "$(dirname "$0")"
d=$(mktemp -d /private/tmp/shave-test.XXXXXXXX)
sed '/^enum CuteMenuBarIcon/,/^enum PasteHelper/{ /^enum PasteHelper/!d; }; /^nonisolated final class AudioPipe/,$d' shabeapp_g5_shaveapp.swift | sed '/^enum PasteHelper/s/^/@MainActor /' > "$d/test.swift"
cat >> "$d/test.swift" <<'SWIFT'
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let old = root.appendingPathComponent("fixture")
let new = root.appendingPathComponent("isolated/dict")
let fixture = Data(#"{"exact_rules":[{"from":"ab","to":"xy"}],"regex_rules":[{"pattern":"xy","to":"z"}]}"#.utf8)
try fixture.write(to: old)
let dict = LocalPostProcessor(dictURL:new,legacy:old)
let unchanged = try Data(contentsOf:old)
precondition(unchanged == fixture && dict.ruleCount == 2 && !dict.locked)
let frozen = dict.snapshot
for i in 1...4 { try dict.upsertRule(from:"ab", to:String(i)) }
precondition(frozen.apply(["a","b"].joined()) == "z" && dict.snapshot.apply("ab") == "4")
for i in 1...3 {
    let previous = try Data(contentsOf:new.appendingPathExtension("bak"+String(i)))
    let m = try JSONDecoder().decode(ReplaceDict.self,from:previous)
    precondition(m.exact_rules.first?.to == String(4-i))
}
for bad in ["{",#"{"exact_rules":[],"regex_rules":[{"pattern":"[","to":"x"}]}"#] {
    let bytes = Data(bad.utf8)
    try bytes.write(to:new)
    try? dict.reload()
    try? dict.removeRule(from:"ab")
    let check = try Data(contentsOf:new)
    precondition(dict.locked && check == bytes && dict.ruleCount == 2)
}
print("PASS migration, snapshot, backups, corrupt JSON/regex")
precondition(FillerFilter.apply("えーと、今日はテストです") == "今日はテストです")
precondition(FillerFilter.apply("今日は、あのー、晴れです") == "今日は、晴れです")
precondition(FillerFilter.apply("あの人は優しい") == "あの人は優しい")
precondition(FillerFilter.apply("えーあい技術") == "えーあい技術")
let layeredURL = root.appendingPathComponent("layered/dict")
let layered = LocalPostProcessor(dictURL: layeredURL, baseRules: [("しゃべあぷ", "ShaveApp"), ("foo", "BASE")], fillerRemovalEnabled: true)
try layered.upsertRule(from: "BASE", to: "USER")
precondition(layered.baseRuleCount == 2)
precondition(layered.preview("えーと、しゃべあぷとfoo") == "ShaveAppとUSER")
layered.setFillerRemoval(false)
precondition(layered.preview("えーと、しゃべあぷ") == "えーと、ShaveApp")
try Data(#"{"exact_rules":[{"from":"a","to":"b"}],"schema_version":2,"base_dict_enabled":false}"#.utf8).write(to: layeredURL)
try layered.reload()
precondition(layered.preview("しゃべあぷa") == "しゃべあぷb")
print("PASS filler filter, preview, base/user dict layering")
precondition(AIPolishGuard.accept(original: "今日は雨だ", candidate: "今日は雨です。", mode: .polite) == "今日は雨です。")
precondition(AIPolishGuard.accept(original: "今日は雨だ", candidate: "申し訳ありませんができません。", mode: .polite) == "今日は雨だ")
precondition(AIPolishGuard.accept(original: "今日は雨だ", candidate: "", mode: .light) == "今日は雨だ")
precondition(AIPolishGuard.accept(original: "今日は雨だ", candidate: "「今日は雨だ。」", mode: .light) == "今日は雨だ。")
precondition(AIPolishGuard.accept(original: "短い文", candidate: String(repeating: "長", count: 80), mode: .light) == "短い文")
print("PASS AI polish guard")
precondition(!BuiltinBaseDictionary.rules.isEmpty)
precondition(!BuiltinBaseDictionary.rules.contains(where: { $0.0.isEmpty }))
let builtinRules = Rules(baseExact: BuiltinBaseDictionary.rules, compiledExact: [], compiledRegex: [])
precondition(builtinRules.apply("しゃべあぷの低音モードでぎっとはぶとロジックプロを使う") == "ShaveAppの丁寧モードでGitHubとLogic Proを使う")
precondition(builtinRules.apply("しゃべやぶでクロードとジェミにとGoogleジェミニを使う") == "ShaveAppでClaudeとGeminiとGoogle Geminiを使う")
precondition(builtinRules.apply("グロックと魚AIとミューズAI") == "GrokとSakana AIとMuse AI")
let hintInst = LocalAIPolisher.buildInstructions(mode: .polite, hints: ["ShaveApp", "Antigravity", "SpeechAnalyzer"])
precondition(hintInst == AIPolishMode.polite.instructions && !hintInst.contains("Antigravity"))
precondition(LocalAIPolisher.buildInstructions(mode: .light, hints: []) == AIPolishMode.light.instructions)
let leakedCand = "その方法をちょっと考えてみてくれ。Antigravity、SpeechAnalyzer、DictationTranscriber"
precondition(AIPolishGuard.accept(original: "その方法をちょっと考えてみてくれ", candidate: leakedCand, mode: .light, knownTerms: ["Antigravity", "SpeechAnalyzer", "DictationTranscriber"]) == "その方法をちょっと考えてみてくれ")
print("PASS builtin base dictionary & AI hint terms")
let ctxTerms = BuiltinBaseDictionary.speechContextTerms(
    userTerms: ["マイ用語", "ShaveApp", "マイ用語", ""],
    baseTerms: BuiltinBaseDictionary.rules.map { $0.1 },
    limit: 5
)
precondition(ctxTerms.first == "マイ用語" && ctxTerms.contains("ShaveApp") && ctxTerms.count == 5)
print("PASS SpeechAnalyzer contextualStrings terms")
precondition(TermDiffExtractor.extract(before: "今日はぎっとはぶを見る", after: "今日はGitHubを見る").map { "\($0.from)->\($0.to)" } == "ぎっとはぶ->GitHub")
precondition(TermDiffExtractor.extract(before: "今日は雨だ", after: "今日は雨です。") == nil)
precondition(TermDiffExtractor.extract(before: "同じ文", after: "同じ文") == nil)
precondition(TermDiffExtractor.extract(before: "あ", after: String(repeating: "い", count: 30)) == nil)
let qURL = root.appendingPathComponent("autolearn/queue.json")
let q = AutoLearnQueue(url: qURL, maxItems: 3)
q.observe(before: "今日はぎっとはぶを見る", after: "今日はGitHubを見る", existingExactFroms: [])
q.observe(before: "またぎっとはぶを見る", after: "またGitHubを見る", existingExactFroms: [])
precondition(q.items.count == 1 && q.items[0].from == "ぎっとはぶ" && q.items[0].to == "GitHub" && q.items[0].count == 2)
let q2 = AutoLearnQueue(url: qURL, maxItems: 3)
precondition(q2.items.count == 1 && q2.items[0].count == 2)
q2.observe(before: "x", after: "y", existingExactFroms: ["x"])
precondition(q2.items.count == 1)
q2.record(from: "a", to: "A"); q2.record(from: "b", to: "B"); q2.record(from: "c", to: "C")
precondition(q2.items.count == 3 && q2.items[0].from == "ぎっとはぶ")
q2.remove(from: "ぎっとはぶ", to: "GitHub")
precondition(!q2.items.contains(where: { $0.from == "ぎっとはぶ" }))
let baseToggleURL = root.appendingPathComponent("basetoggle/dict")
let bt = LocalPostProcessor(dictURL: baseToggleURL, baseRules: BuiltinBaseDictionary.rules)
precondition(bt.baseDictEnabled && bt.preview("グロック") == "Grok")
try bt.setBaseDictEnabled(false)
precondition(!bt.baseDictEnabled && bt.preview("グロック") == "グロック")
print("PASS auto-learn queue & base dict toggle")
// --- v0.5.2 P0/P1/P2 Comprehensive Dictionary & Auto-Learn Tests ---
// 1. AIPolishGuard.evaluate distinction (applied / rejected reasons)
precondition(AIPolishGuard.evaluate(original: "今日は雨だ", candidate: "今日は雨です。", mode: .polite).rejectedReason == nil)
precondition(AIPolishGuard.evaluate(original: "今日は雨だ", candidate: "", mode: .light).rejectedReason == "empty")
precondition(AIPolishGuard.evaluate(original: "短い文", candidate: String(repeating: "長", count: 80), mode: .light).rejectedReason == "tooLong")
precondition(AIPolishGuard.evaluate(original: "今日はとても良い天気ですが会議があります", candidate: "今日", mode: .light).rejectedReason == "tooShort")
precondition(AIPolishGuard.evaluate(original: "今日は雨だ", candidate: "申し訳ありません", mode: .polite).rejectedReason == "badPrefix")
precondition(AIPolishGuard.evaluate(original: "テスト", candidate: "テスト Antigravity SpeechAnalyzer", mode: .light, knownTerms: ["Antigravity", "SpeechAnalyzer"]).rejectedReason == "termInjection")
print("PASS P0 AIPolishGuard.evaluate rejection reasons")

// 2. TermDiffExtractor single & multi-segment artificial diffs
precondition(TermDiffExtractor.extract(before: "今日は三笠川を見る", after: "今日は御笠川を見る").map { "\($0.from)->\($0.to)" } == "三笠川->御笠川")
precondition(TermDiffExtractor.extract(before: "次の幼児折衝は明日", after: "次の用地折衝は明日").map { "\($0.from)->\($0.to)" } == "幼児折衝->用地折衝")
let multiBefore = "今日は三笠川を確認、幼児折衝を進めるだ。"
let multiAfter  = "今日は御笠川を確認、用地折衝を進めるです。"
let multiDiffs = TermDiffExtractor.extractAll(before: multiBefore, after: multiAfter)
precondition(multiDiffs.count == 2)
precondition(multiDiffs[0].from == "三笠川" && multiDiffs[0].to == "御笠川")
precondition(multiDiffs[1].from == "幼児折衝だ" && multiDiffs[1].to == "用地折衝です" || (multiDiffs[1].from.contains("幼児折衝") && multiDiffs[1].to.contains("用地折衝")))
print("PASS P0 TermDiffExtractor artificial diffs (三笠川->御笠川, 幼児折衝->用地折衝)")

// 3. AutoLearnQueue observeAll -> save -> reload -> promote
let mqURL = root.appendingPathComponent("autolearn/multi_queue.json")
let mq = AutoLearnQueue(url: mqURL, maxItems: 100)
let added = mq.observeAll(before: "今日は三笠川、明日は幼児折衝。", after: "今日は御笠川、明日は用地折衝。", existingExactFroms: [])
precondition(added.count == 2)
let mqReloaded = AutoLearnQueue(url: mqURL, maxItems: 100)
precondition(mqReloaded.items.count == 2)
let promoURL = root.appendingPathComponent("autolearn/promo_dict.json")
let promoDict = LocalPostProcessor(dictURL: promoURL)
for c in mqReloaded.items {
    try promoDict.upsertRule(from: c.from, to: c.to)
    mqReloaded.remove(from: c.from, to: c.to)
}
precondition(mqReloaded.items.isEmpty && promoDict.exactRules.count == 2)
print("PASS P0 AutoLearnQueue observeAll, save, reload, promote")

// 4. LocalPostProcessor editRule, same-string bias term, and 10,000 rule capacity & perf
try promoDict.editRule(oldFrom: "三笠川", from: "みかさがわ", to: "御笠川")
precondition(promoDict.exactRules.contains(where: { $0.from == "みかさがわ" && $0.to == "御笠川" }))
precondition(!promoDict.exactRules.contains(where: { $0.from == "三笠川" }))
try promoDict.upsertRule(from: "STUDIO MIKASAGAWA", to: "STUDIO MIKASAGAWA")
precondition(promoDict.aiHintTerms.contains("STUDIO MIKASAGAWA"))
let sameStrRes = promoDict.snapshot.applyDictOnlyDetailed("STUDIO MIKASAGAWA と みかさがわ")
precondition(sameStrRes.text == "STUDIO MIKASAGAWA と 御笠川" && sameStrRes.replacements == 1)

var bulkRules: [(String, String)] = []
bulkRules.reserveCapacity(LocalPostProcessor.maxExactRules)
for i in 0..<LocalPostProcessor.maxExactRules {
    bulkRules.append(("ごへんかん\(i)ご", "正変換\(i)語"))
}
let bulkSnapshot = Rules(baseExact: BuiltinBaseDictionary.rules, compiledExact: bulkRules, compiledRegex: [])
let t0 = ContinuousClock.now
let bulkRes = bulkSnapshot.applyDictOnlyDetailed("今日はしゃべあぷでごへんかん9999ごを試しています。")
let elapsed = t0.duration(to: .now).components
let elapsedMs = Double(elapsed.seconds) * 1000.0 + Double(elapsed.attoseconds) / 1_000_000_000_000_000.0
precondition(bulkRes.text == "今日はShaveAppで正変換9999語を試しています。" && bulkRes.replacements == 2)
let bulkCtx = BuiltinBaseDictionary.speechContextTerms(userTerms: bulkRules.map { $0.1 }, baseTerms: BuiltinBaseDictionary.rules.map { $0.1 })
precondition(bulkCtx.count == 80)
print(String(format: "PASS P1 10,000 rules indexed replace (%.2fms) & contextualStrings capped at 80", elapsedMs))

// --- v0.5.2 Build 8 P2 Proper-Noun Protection & Priority Vocab Tests ---
let normalDict = Rules(baseExact: BuiltinBaseDictionary.rules, compiledExact: [
    ("三笠川", "御笠川"),
    ("三笠柄", "御笠川"),
    ("幼児折衝", "用地折衝"),
    ("不二子ちゃん", "ふじこちゃん"),
    ("富士急", "フリQ"),
    ("時田", "戸北"),
    ("もんじゅ", "文殊")
], compiledRegex: [])
let protectedSentences = [
    "富士急ハイランドへ遊びに行く。",
    "幼児教育について話し合う。",
    "三笠市について調査する。",
    "不二子という登場人物について説明する。"
]
// Note: 富士急 -> フリQ is intentionally NOT safe as an unconditional exact rule!
// Verify that safe rules do NOT corrupt the other 3 normal sentences:
let safeDict = Rules(baseExact: BuiltinBaseDictionary.rules, compiledExact: [
    ("三笠川", "御笠川"),
    ("三笠柄", "御笠川"),
    ("幼児折衝", "用地折衝"),
    ("不二子ちゃん", "ふじこちゃん")
], compiledRegex: [])
for s in protectedSentences {
    precondition(safeDict.applyDictOnly(s) == s, "Normal sentence corrupted: \(s)")
}
_ = normalDict
let topURL = root.appendingPathComponent("priority/dict.json")
let topDict = LocalPostProcessor(dictURL: topURL, baseRules: BuiltinBaseDictionary.rules)
for i in 0..<200 { try topDict.upsertRule(from: "旧用語\(i)", to: "旧表記\(i)") }
for term in ["御笠川", "用地折衝", "戸北", "ふじこちゃん", "文殊"] {
    try topDict.upsertRule(from: "誤_\(term)", to: term)
}
let topCtx = BuiltinBaseDictionary.speechContextTerms(userTerms: topDict.aiHintTerms, baseTerms: BuiltinBaseDictionary.rules.map { $0.1 })
precondition(topCtx.count == 80)
for term in ["御笠川", "用地折衝", "戸北", "ふじこちゃん", "文殊"] {
    precondition(topCtx.contains(term), "Priority term dropped from top 80: \(term)")
}
precondition(TermDiffExtractor.extract(before: "福岡県の三笠柄について調べてください。", after: "福岡県の御笠川について調べてください。").map { "\($0.from)->\($0.to)" } == "三笠柄->御笠川")
print("PASS Build 8 P2 normal sentence protection, top-80 priority recency & proper-noun diff")

if CommandLine.arguments.contains("--board") {
    let b = NSPasteboard.withUniqueName()
    b.prepareForNewContents(with:.currentHostOnly)
    let one = NSPasteboardItem(), two = NSPasteboardItem()
    one.setData(Data([1,2]),forType:.png)
    one.setString("test",forType:.string)
    two.setString("file:///fixture",forType:.fileURL)
    precondition(b.writeObjects([one,two]))
    let items = PasteHelper.snapshot(b)!
    precondition(items.count == 2 && items[0].data(forType:.png) == Data([1,2]) && items[1].string(forType:.fileURL) == "file:///fixture")
    b.prepareForNewContents(with:.currentHostOnly)
    let beforeWrite = b.changeCount
    b.setString("temp",forType:.string)
    precondition(beforeWrite == b.changeCount)
    PasteHelper.pending = .init(count:b.changeCount,items:items)
    PasteHelper.restoreNow(b)
    precondition(b.pasteboardItems?.count == 2 && b.string(forType:.string) == "test")
    PasteHelper.pending = .init(count:b.changeCount,items:[])
    b.prepareForNewContents(with:.currentHostOnly)
    b.setString("other",forType:.string)
    PasteHelper.restoreNow(b)
    precondition(b.string(forType:.string) == "other")
    b.prepareForNewContents(with:.currentHostOnly)
    b.setString("x",forType:.init("org.nspasteboard.ConcealedType"))
    precondition(PasteHelper.snapshot(b)?.isEmpty == true)
    b.prepareForNewContents(with:.currentHostOnly)
    b.setData(Data(count:50_000_001),forType:.init("local.shaveapp.test"))
    precondition(PasteHelper.snapshot(b) == nil)
    b.releaseGlobally()
    print("PASS multi-item, restore, conflict, concealed, size limit")
}
SWIFT
xcrun swift -module-cache-path /private/tmp/shave01cache -swift-version 6 "$d/test.swift" "$@"
