import Foundation

/// Which language the dictation is actually in, decided from the text itself.
///
/// Ukrainian and Russian share an alphabet, so the script check that stops the
/// model from answering in English is blind to the more common failure: a
/// Ukrainian sentence coming back with Russian words in it. The two languages do
/// differ in letters that exist in only one of them and in a short list of
/// everyday words, and that is enough to tell them apart on a single sentence.
enum LanguageProfile {

    enum Language: String, Equatable {
        case ukrainian = "uk"
        case russian = "ru"
        /// Cyrillic, but neither of the two: Bulgarian, Serbian, Macedonian,
        /// Belarusian. Named on purpose - claiming one of these is Ukrainian is
        /// how the corrector ends up ordered to rewrite it into Ukrainian.
        case otherCyrillic
        case latin
        case unknown
    }

    /// Letters that exist in one alphabet and not in the other.
    static let ukrainianLetters: Set<Character> = ["і", "ї", "є", "ґ"]
    static let russianLetters: Set<Character> = ["ы", "э", "ъ", "ё"]

    /// Letters that exist in neither. One of these settles the question on its
    /// own: no amount of shared vocabulary makes a text with "ў" or "џ" in it
    /// Ukrainian or Russian.
    static let neighbourLetters: Set<Character> = [
        "ў", "ђ", "ћ", "џ", "њ", "љ", "ј", "ѕ", "ѓ", "ќ", "ѝ", "ѐ", "ѣ"
    ]

    /// Everyday words that belong to a neighbour and to neither uk nor ru.
    /// Bulgarian in particular shares enough with both to tie the vote.
    /// Only words that belong to a neighbour and to neither uk nor ru. Anything
    /// shared - "ще", "треба", "може", "нема" - is left out on purpose: a word
    /// both languages use is evidence of nothing.
    static let neighbourWords: Set<String> = [
        "трябва", "днес", "съм", "според", "който", "която", "нещо", "изпратим",
        "тоа", "дека", "направиме", "рече",
        "јер", "али", "урадити",
        "гэта", "таксама", "цяпер", "трэба", "сёння", "адправіць"
    ]

    /// Everyday words. Cheap, and they carry most sentences that happen to avoid
    /// the marker letters entirely.
    static let ukrainianWords: Set<String> = [
        "що", "це", "або", "треба", "ще", "як", "так", "він", "вона", "ми", "вони",
        "тут", "там", "зараз", "потім", "може", "тільки", "дуже", "має", "буде", "жодного"
    ]
    static let russianWords: Set<String> = [
        "что", "это", "или", "надо", "ещё", "еще", "как", "так", "он", "она", "мы", "они",
        "здесь", "там", "сейчас", "потом", "может", "только", "очень", "будет", "нужно", "если"
    ]

    /// The opening of a dictation decides the language for the whole of it: a
    /// person does not switch language mid-sentence, and a stray borrowed word
    /// later on must not drag the verdict with it.
    static let openingWordCount = 12

    static func detect(_ text: String) -> Language {
        let lowered = text.lowercased()
        let cyrillic = lowered.filter { ("а"..."я").contains($0) || ukrainianLetters.contains($0) || russianLetters.contains($0) }
        let latin = lowered.filter { ("a"..."z").contains($0) }
        guard cyrillic.count >= max(4, latin.count / 2) else {
            return latin.isEmpty ? .unknown : .latin
        }

        let words = lowered
            .split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" })
            .map(String.init)
        let opening = Array(words.prefix(openingWordCount))

        // A letter that exists in neither alphabet settles it immediately.
        if lowered.contains(where: { neighbourLetters.contains($0) }) { return .otherCyrillic }

        var ukrainian = 0
        var russian = 0
        var neighbour = 0
        for character in lowered {
            if ukrainianLetters.contains(character) { ukrainian += 2 }
            if russianLetters.contains(character) { russian += 2 }
        }
        for word in words where neighbourWords.contains(word) { neighbour += 3 }
        for word in opening {
            if ukrainianWords.contains(word) { ukrainian += 3 }
            if russianWords.contains(word) { russian += 3 }
        }
        // Later words still count, just less: the opening decides, the rest votes.
        for word in words.dropFirst(openingWordCount) {
            if ukrainianWords.contains(word) { ukrainian += 1 }
            if russianWords.contains(word) { russian += 1 }
        }

        if ukrainian == 0 && russian == 0 { return neighbour > 0 ? .otherCyrillic : .unknown }
        // A neighbour that speaks at least as loudly as the winner wins: shared
        // vocabulary is exactly how Bulgarian used to be read as Ukrainian.
        if neighbour >= max(ukrainian, russian) { return .otherCyrillic }
        // The winner has to actually lead. A tie is two languages voting once
        // each on a borrowed word, which is not evidence of anything.
        guard abs(ukrainian - russian) >= 2 else { return .otherCyrillic }
        return ukrainian > russian ? .ukrainian : .russian
    }

    /// Words and letters from the other language that the output introduced and
    /// the dictation never contained. This is the whole guard: the speaker is
    /// allowed to quote a foreign word, the corrector is not allowed to add one.
    static func foreignIntrusions(input: String, output: String) -> [String] {
        let language = detect(input)
        guard language == .ukrainian || language == .russian else { return [] }

        let foreignLetters = language == .ukrainian ? russianLetters : ukrainianLetters
        let foreignWords = language == .ukrainian ? russianWords : ukrainianWords
        let inputLower = input.lowercased()
        let outputLower = output.lowercased()

        var intrusions: [String] = []
        for letter in foreignLetters where outputLower.contains(letter) && !inputLower.contains(letter) {
            intrusions.append(String(letter))
        }
        let inputWords = Set(
            inputLower.split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }).map(String.init)
        )
        for word in outputLower.split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }).map(String.init)
        where foreignWords.contains(word) && !inputWords.contains(word) {
            intrusions.append(word)
        }
        return Array(Set(intrusions)).sorted()
    }

    /// The line the model is given so it does not have to guess.
    static func promptName(for language: Language) -> String? {
        switch language {
        case .ukrainian: return "Ukrainian"
        case .russian: return "Russian"
        case .otherCyrillic, .latin, .unknown: return nil
        }
    }
}
