import Foundation
@testable import irisin
import Testing

struct DepictionTranslationTests {
    private final class LegacyTextRequest: NSObject {
        @objc var textTranslationHandler: AnyObject?
        @objc var translationHandler: AnyObject?
    }

    private final class ModernTextRequest: NSObject {
        @objc var completionHandler: AnyObject?
        @objc var textTranslationHandler: AnyObject?
    }

    private final class FakeCombinedResult: NSObject {
        @objc let translatedText: NSAttributedString
        init(_ string: String) {
            translatedText = NSAttributedString(string: string)
        }
    }

    private final class FakeCandidate: NSObject {
        @objc let formattedString: String
        init(_ string: String) {
            formattedString = string
        }
    }

    private final class FakeTranslationResult: NSObject {
        @objc let translations: [NSObject]
        init(_ string: String) {
            translations = [FakeCandidate(string)]
        }
    }

    /// Stands in for the engine: what it was handed comes back marked.
    private func marked(_ markdown: String) -> String {
        DepictionTranslation.rewrite(markdown: markdown) { "«\($0)»" }
    }

    @Test
    func markdownSyntaxNeverReachesTheEngine() {
        #expect(marked("## Features") == "## «Features»")
        #expect(marked("- one\n  2. two") == "- «one»\n  2. «two»")
        #expect(marked("> quoted") == "> «quoted»")
        #expect(marked("See [the guide](https://example.com/a_b) now") == "«See» [«the guide»](https://example.com/a_b) «now»")
        #expect(marked("Run `apt update` first") == "«Run» `apt update` «first»")
        #expect(marked("<b>Bold</b> https://example.com") == "<b>«Bold»</b> https://example.com")
    }

    @Test
    func codeFencesAndLinesWithoutWordsStayAsWritten() {
        let markdown = "Before\n```\nlet x = 1\n```\n---\n1.0.2\nAfter"
        #expect(marked(markdown) == "«Before»\n```\nlet x = 1\n```\n---\n1.0.2\n«After»")
    }

    /// An engine returns `** very **`, which prints its asterisks.
    @Test
    func aTranslatedLineGivesItsEmphasisUp() {
        #expect(marked("This is **very** good, ~~not~~ *really*") == "«This is very good, not really»")
        #expect(marked("2 * 3 * 4 apples") == "«2 * 3 * 4 apples»")
    }

    @Test
    func comparingPutsTheTranslationUnderWhatWasWritten() {
        let compared = DepictionTranslation.rewrite(markdown: "# Title\nA **bold** claim\n- item\n1.0", comparing: true) {
            "«\($0)»"
        }
        #expect(compared == "# Title\n# «Title»\nA **bold** claim\n\n«A bold claim»\n- item\n- «item»\n1.0")
    }

    @Test
    func onlyProseIsTakenFromADepiction() {
        let depiction: [String: Any] = [
            "class": "DepictionTabView",
            "tabs": [[
                "class": "DepictionStackView",
                "tabname": "Details",
                "views": [
                    ["class": "DepictionHeaderView", "title": "Header"],
                    ["class": "DepictionMarkdownView", "markdown": "Body\n\nBody"],
                    ["class": "DepictionMarkdownView", "markdown": "<p>html</p>", "useRawFormat": true],
                    ["class": "DepictionTableTextView", "title": "Version", "text": "1.0"],
                    ["class": "DepictionLabelView", "text": "Label"],
                ],
            ]],
        ]
        #expect(DepictionTranslation.texts(in: depiction) == ["Details", "Header", "Body", "Label"])

        let answer = DepictionTranslation.replacing(depiction, with: ["Body": "Corps", "Label": "Étiquette"])
        let views = (answer["tabs"] as? [[String: Any]])?.first?["views"] as? [[String: Any]]
        #expect(views?[0]["title"] as? String == "Header")
        #expect(views?[1]["markdown"] as? String == "Corps\n\nCorps")
        #expect(views?[3]["text"] as? String == "1.0")
        #expect(views?[4]["text"] as? String == "Étiquette")
    }

    @Test
    func systemTranslatorHooksLegacyTextTranslationHandlerAndModernCompletionHandler() throws {
        typealias LegacyBlock = @convention(block) (AnyObject?, AnyObject?, AnyObject?) -> Void
        typealias ModernBlock = @convention(block) (AnyObject?, AnyObject?) -> Void

        let legacy = LegacyTextRequest()
        let legacyOutcome = LockedState<Result<String, SystemTranslator.Failure>?>(initialState: nil)
        SystemTranslator.attachHandlers(to: legacy) { result in
            legacyOutcome.withLock { $0 = result }
        }
        let legacyBlock = unsafeBitCast(try #require(legacy.textTranslationHandler), to: LegacyBlock.self)
        legacyBlock(NSAttributedString(string: "你好"), nil, nil)
        #expect(legacyOutcome.withLock { $0 } == .success("你好"))

        legacyOutcome.withLock { $0 = nil }
        legacyBlock(NSAttributedString(string: ""), FakeTranslationResult("回退译文"), nil)
        #expect(legacyOutcome.withLock { $0 } == .success("回退译文"))

        legacyOutcome.withLock { $0 = nil }
        let failure = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "offline unavailable"])
        legacyBlock(NSAttributedString(string: ""), nil, failure)
        #expect(legacyOutcome.withLock { $0 } == .failure(.failed("offline unavailable")))

        let modern = ModernTextRequest()
        let modernOutcome = LockedState<Result<String, SystemTranslator.Failure>?>(initialState: nil)
        SystemTranslator.attachHandlers(to: modern) { result in
            modernOutcome.withLock { $0 = result }
        }
        let completion = unsafeBitCast(try #require(modern.completionHandler), to: ModernBlock.self)
        completion(FakeCombinedResult("现代译文"), nil)
        #expect(modernOutcome.withLock { $0 } == .success("现代译文"))
    }
}
