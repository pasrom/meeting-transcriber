import Foundation

/// Whether a period in transcribed text ends the sentence. In "14.30 Uhr",
/// "24. Dezember" and "Dr. Müller" it does not, and a segment that ends there
/// cuts the number or the name in two.
///
/// Only cases the text itself settles are treated as no end. An ordinal before
/// a capitalised word that is no month ("der 3. Punkt") reads like a sentence
/// that ends in a number ("Es waren 30. Dann ..."), so it still counts as one:
/// a cut too many is easier to read than two speakers in one segment.
enum SentencePeriod {
    /// - Parameters:
    ///   - text: the text up to and including the period.
    ///   - next: the word after it, nil at the end of the recording.
    ///   - isSeparated: whether whitespace stands between the two.
    static func endsSentence(_ text: String, before next: String?, isSeparated: Bool) -> Bool {
        guard let next, let nextStart = next.first else { return true }
        // "14.30", "24.12.", "example.com", "am 24.12., also"
        if !isSeparated { return !(nextStart.isLetter || nextStart.isNumber || ",;:.".contains(nextStart)) }

        let words = text.split(whereSeparator: \.isWhitespace)
        guard let word = words.last else { return true }
        if abbreviations.contains(word.lowercased()) { return false }
        if isLetterWithPeriod(word) {
            // Both halves of "z. B.", but not "Plan B." or "Variante a."
            return !isLetterWithPeriod(next.prefix(2)) && !(words.dropLast().last.map(isLetterWithPeriod) ?? false)
        }
        if word.allSatisfy({ $0.isNumber || $0 == "." }) {
            // "am 24. um neun", "am 24. Dezember"
            if nextStart.isLowercase { return false }
            let day = Int(word.dropLast()).map { (1 ... 31).contains($0) } ?? false
            return !(day && germanMonths.contains(next.trimmingCharacters(in: .punctuationCharacters)))
        }
        return true
    }

    private static func isLetterWithPeriod(_ word: Substring) -> Bool {
        word.count == 2 && word.first?.isLetter == true && word.last == "."
    }

    /// Abbreviations that need a word after them. One that often closes a
    /// sentence ("usw.", "etc.", "p.m.", "ms." for milliseconds) is left out.
    private static let abbreviations: Set<String> = [
        "dr.", "prof.", "hr.", "fr.", "nr.", "st.", "ca.", "bzw.", "evtl.", "ggf.", "inkl.", "exkl.", "zzgl.",
        "z.b.", "d.h.", "u.a.", "mr.", "mrs.", "vs.", "e.g.", "i.e.",
    ]

    /// German only: the other languages of the model that write a day with a
    /// period write the month in lower case.
    private static let germanMonths: Set<String> = [
        "Januar", "Jänner", "Februar", "Feber", "März", "April", "Mai", "Juni", "Juli",
        "August", "September", "Oktober", "November", "Dezember",
    ]
}
