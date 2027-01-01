import Foundation
import UIKit

/// On-device spell checking with UITextChecker. No network, no AI API.
/// Focus: correct spelling of the word being typed only —
/// never next-word prediction.
enum SpellChecker {
    private static let checker = UITextChecker()
    // availableLanguages scan was repeated inside every
    // isCorrect/guesses call (twice per guess, per word in
    // Fix all). The list does not change while running.
    private static var availableCache: [String: Bool] = [:]
    // Fix all asks per word; without this cache it re-ran the
    // checker for every word on every tap.
    private static var guessesCache: [String: [String]] = [:]
    static func checkerAvailable(_ language: String) -> Bool {
        if let cached = availableCache[language] { return cached }
        let available = UITextChecker.availableLanguages.contains {
            $0.hasPrefix(String(language.prefix(2)))
        }
        availableCache[language] = available
        return available
    }

    /// True when the word is spelled correctly (or is not checkable,
    /// e.g. a number or a single letter).
    static func isCorrect(_ word: String, language: String = "en_US") -> Bool {
        guard checkerAvailable(language) else { return true }
        guard word.count > 1, word.rangeOfCharacter(from: .letters) != nil else { return true }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let misspelled = checker.rangeOfMisspelledWord(
            in: word, range: range, startingAt: 0, wrap: false, language: language)
        return misspelled.location == NSNotFound
    }

    /// Correction guesses for a misspelled word, best first,
    /// with the original capitalisation pattern applied.
    static func guesses(for word: String, limit: Int = 3, language: String = "en_US",
                        assumeMisspelled: Bool = false) -> [String] {
        // assumeMisspelled: caller already ran isCorrect, so do
        // not pay for the same checker call again on the space key.
        guard word.count > 1, checkerAvailable(language),
              assumeMisspelled || !isCorrect(word, language: language) else { return [] }
        let cacheKey = language + "|" + word
        if let cached = guessesCache[cacheKey] {
            return Array(cached.prefix(limit))
        }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let raw = checker.guesses(forWordRange: range, in: word, language: language) ?? []
        var seen = Set<String>()
        var result: [String] = []
        for guess in raw {
            let cased = applyCase(of: word, to: guess)
            let key = cased.lowercased()
            if key != word.lowercased(), !seen.contains(key) {
                seen.insert(key)
                result.append(cased)
            }
            if result.count >= max(limit, 3) { break }
        }
        if guessesCache.count > 300 { guessesCache.removeAll() }
        guessesCache[cacheKey] = result
        return Array(result.prefix(limit))
    }

    static func bestCorrection(for word: String, language: String = "en_US") -> String? {
        guesses(for: word, limit: 1, language: language).first
    }

    /// Spell-corrects every word in a block of text ("Fix all").
    /// Capitalised words that look like names are left alone unless
    /// the checker is confident (a guess exists and differs only in
    /// spelling, which is exactly what guesses provide).
    static func correctText(_ text: String, language: String = "en_US") -> String {
        guard language.hasPrefix("en") else { return text }
        guard let regex = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z']*") else { return text }
        let ns = text as NSString
        let result = NSMutableString(string: text)
        // Replace from the end so earlier ranges stay valid.
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let word = ns.substring(with: match.range)
            guard word.count > 1, word != word.uppercased() else { continue }
            // Never "fix" inside emails/URLs/code: a letter run
            // touching @ . / _ or a digit on either side is part
            // of a larger token (gmail.com, harit@gmail, abc123).
            // A sentence-ending dot (dot + space/end) still fixes.
            guard let range = Range(match.range, in: text) else { continue }
            let before: Character? = range.lowerBound > text.startIndex
                ? text[text.index(before: range.lowerBound)] : nil
            let after: Character? = range.upperBound < text.endIndex
                ? text[range.upperBound] : nil
            if let before,
               "@._/\\#~".contains(before) || before.isNumber {
                continue
            }
            if let after {
                if "@_/\\#~".contains(after) || after.isNumber { continue }
                if after == "." {
                    let nextIndex = text.index(after: range.upperBound)
                    if nextIndex < text.endIndex {
                        let next = text[nextIndex]
                        if next.isLetter || next.isNumber { continue }
                    }
                }
            }
            if let fix = bestCorrection(for: word, language: language) {
                result.replaceCharacters(in: match.range, with: fix)
            }
        }
        return result as String
    }

    private static func applyCase(of original: String, to guess: String) -> String {
        if original == original.uppercased(), original.count > 1 {
            return guess.uppercased()
        }
        if let first = original.first, first.isUppercase {
            return guess.prefix(1).uppercased() + guess.dropFirst()
        }
        return guess
    }
}
