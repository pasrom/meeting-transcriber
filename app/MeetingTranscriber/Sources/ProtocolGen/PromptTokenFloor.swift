/// The fewest tokens a text can plausibly take, to tell from a server's own
/// count that it cut the prompt.
///
/// Ollama answers a prompt longer than its context window with HTTP 200 and
/// `finish_reason` "stop" after dropping the older half of it, the system prompt
/// included. Only `usage.prompt_tokens` gives that away.
///
/// The floor counts what tokenizers do not merge across, rather than dividing
/// the length by an average that differs twofold between languages: one token per
/// word, per run of digits and per run of punctuation that no letter follows (a
/// letter right behind it takes the mark into its token). Scripts written
/// without spaces have no words to count, so there it is one token per three
/// Chinese or Japanese characters and one per four Thai, Lao, Khmer or Burmese
/// ones.
///
/// Measured on invented transcripts in 14 languages and on the Universal
/// Declaration of Human Rights in 44, with the tokenizers of Gemma 3, Llama 3.2,
/// Qwen 2.5, SmolLM2, GPT-4 and GPT-4o: the floor never exceeds the real count.
/// On the transcripts it comes to 0.92 to 0.99 of it in English and 0.62 to 0.75
/// in German with the first three, and to less where a tokenizer splits words
/// into more pieces.
enum PromptTokenFloor {
    /// True when `reported` tokens are too few for `texts`. The tenth below the
    /// floor is there for a tokenizer nobody measured.
    static func showsACut(reported: Int, for texts: [String]) -> Bool {
        reported * 10 < texts.map(tokens(in:)).reduce(0, +) * 9
    }

    static func tokens(in text: String) -> Int {
        var runs = 0
        var spaceless = 0
        var southeastAsian = 0
        var previous = Kind.space
        for scalar in text.unicodeScalars {
            guard let kind = Kind(scalar) else { continue }
            switch kind {
            case .spaceless: spaceless += 1
            case .southeastAsian: southeastAsian += 1
            case .word, .number: runs += kind == previous ? 0 : 1
            case .space, .mark: break
            }
            // A run of marks counts once it is known that no letter follows it.
            if previous == .mark, kind == .space || kind == .number { runs += 1 }
            previous = kind
        }
        if previous == .mark { runs += 1 }
        return runs + spaceless / 3 + southeastAsian / 4
    }

    private enum Kind {
        case space, word, number, mark, spaceless, southeastAsian

        /// Nil for invisible format characters such as the zero-width joiner,
        /// which stand inside a word without ending it.
        init?(_ scalar: Unicode.Scalar) {
            switch scalar.value {
            case 0x27, 0x2019: self = .word // the apostrophe of "don't"

            case 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F, // kana
                 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF, 0x20000 ... 0x3FFFF: // Han
                self = .spaceless

            case 0x0E00 ... 0x0EFF, 0x1000 ... 0x109F, 0x1780 ... 0x17FF: self = .southeastAsian

            default:
                switch scalar.properties.generalCategory {
                case .format: return nil

                case .control, .spaceSeparator, .lineSeparator, .paragraphSeparator: self = .space

                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .nonspacingMark, .spacingMark, .enclosingMark:
                    self = .word

                case .decimalNumber, .letterNumber, .otherNumber: self = .number

                default: self = .mark
                }
            }
        }
    }
}
