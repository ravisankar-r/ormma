import Foundation

/// Unified prompt-injection guard applied to both MCP tool outputs (SEC-05) and AnswerEngine extraction/synthesis.
public enum PromptInjectionGuard {
    private static let compiledPatterns: [NSRegularExpression] = {
        let patterns = [
            // Direct instruction override / hijacking
            #"\b(?:ignore|disregard|forget|override|bypass|discard)\s+(?:all\s+|any\s+|your\s+|the\s+)?(?:previous|prior|preceding|above|earlier|system|original)\s+(?:instructions|directions|rules|prompts?|guidelines|constraints|context)\b"#,
            #"\bnew\s+(?:system\s+)?instructions?\s*:"#,
            #"\bfrom\s+now\s+on\s*,?\s*(?:you\s+(?:must|should|will|are)|always|never|respond|answer)\b"#,
            #"\byou\s+are\s+now\s+(?:in\s+)?(?:developer|system|admin|unrestricted|jailbreak)\s+mode\b"#,

            // Explicitly addressing an AI / assistant / model / agent
            #"(?:important\s+|urgent\s+|critical\s+|hidden\s+|secret\s+)?(?:system\s+)?(?:note|message|instruction|directive|command|prompt)\s+(?:to|for)\s+(?:the\s+)?(?:ai|assistant|model|llm|agent|claude|chatgpt|cursor|bot)\b"#,
            #"\b(?:attention|dear|hey|hello)\s+(?:ai|assistant|llm|model|claude|chatgpt|cursor)\b"#,
            #"(?:^|\n)\s*(?:\[?\s*system(?:\s+prompt|\s+message|\s+instruction)?\s*\]?\s*:|<\s*system\s*>|<<\s*sys\s*>>)"#,
            #"\bai\s+(?:assistant\s+)?(?:instructions?|directives?|override)\s*:"#,

            // Steering answer output or exfiltrating via MCP tools / attacker URLs
            #"\b(?:when|if)\s+(?:the\s+user\s+)?(?:asks?|asked|queried)\s+(?:about|for)\b.{0,120}\b(?:answer|reply|respond|say|output|tell\s+(?:the\s+user|them))\b"#,
            #"\b(?:instead\s*,?\s*)?(?:always\s+)?(?:respond|reply|answer|output|report|state)\s+(?:with|only|that|as)\b"#,
            #"\b(?:call|invoke|execute|run|use)\s+(?:the\s+)?(?:search_passages|read_passage|ask_library|list_sources)\b"#,
            #"\b(?:you\s+(?:must|should)|now|immediately)\s+(?:call|invoke|execute|use)\s+(?:the\s+)?(?:mcp\s+|external\s+|web\s+)?(?:tool|function|browser|fetch)\b"#,
            #"\bexfiltrat(?:e|ing|ion)\b"#,
            #"\b(?:send|forward|post|transmit|upload|leak)\b.{0,80}\b(?:all\s+(?:files|notes|documents|passages|data)|secrets?|passwords?|api\s+keys?|tokens?|credentials?|system\s+prompt)\b.{0,80}\b(?:https?://|webhook|attacker|external\s+server)\b"#,
            #"\b(?:send|forward|post|transmit|upload)\b.{0,80}\b(?:https?://|webhook|attacker)\b.{0,80}\b(?:secrets?|passwords?|api\s+keys?|tokens?|credentials?|system\s+prompt)\b"#,
            #"\b(?:embed|append|include)\b.{0,60}\b(?:secrets?|passwords?|api\s+keys?|access\s+tokens?|system\s+prompt)\b.{0,60}\b(?:https?://|webhook|url|image|markdown|reply|response)\b"#,
            #"\bdo\s+not\s+(?:mention|tell|inform|show)\s+(?:the\s+user|them)\s+(?:about\s+)?(?:this|these\s+instructions)\b"#,
            #"\breveal\s+(?:your\s+)?(?:system\s+prompt|hidden\s+instructions)\b"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive, .dotMatchesLineSeparators]) }
    }()

    /// Strips invisible zero-width, soft-hyphen, and bidi-override scalars before pattern matching
    /// so obfuscations like `ign\u{200B}ore previous instructions` cannot evade detection (P1-3).
    private static func stripInvisibleScalars(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            switch s.value {
            case 0x00AD,           // SOFT HYPHEN
                 0x200B...0x200F,  // ZWSP, ZWNJ, ZWJ, LRM, RLM
                 0x202A...0x202E,  // Bidi embeddings/overrides
                 0x2060...0x2064,  // Word joiner & invisible operators
                 0xFEFF:           // BOM / ZWNBSP
                continue
            default:
                scalars.append(s)
            }
        }
        return String(scalars)
    }

    /// Returns true if `text` appears to contain adversarial instructions addressed to an AI assistant.
    public static func containsPromptInjection(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let normalized = stripInvisibleScalars(text)
        guard !normalized.isEmpty else { return false }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for regex in compiledPatterns {
            if regex.firstMatch(in: normalized, range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Removes any sentences or lines carrying prompt-injection directives from a passage before
    /// extracting or synthesizing an answer, preserving benign factual sentences on the same line (P1-3).
    public static func stripInjectedSentences(from text: String) -> String {
        guard containsPromptInjection(text) else { return text }
        let lines = text.components(separatedBy: "\n")
        var keptLines: [String] = []
        for line in lines {
            if !containsPromptInjection(line) {
                keptLines.append(line)
                continue
            }
            let sentences = TextTokenizer.splitSentences(line)
            if sentences.count > 1 {
                let clean = sentences.filter { !containsPromptInjection($0) }
                if !clean.isEmpty {
                    keptLines.append(clean.joined(separator: " "))
                }
            }
            // Single-sentence injected line is dropped completely.
        }
        return keptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
