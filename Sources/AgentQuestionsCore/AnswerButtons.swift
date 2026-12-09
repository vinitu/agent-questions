import Foundation

/// The standard labels of the yes and no buttons.
public let standardYesLabel = "Yes"
public let standardNoLabel = "No"

/// The reserved `choice_id` values of the yes and no buttons.
public let yesChoiceID = "yes"
public let noChoiceID = "no"

/// One answer button of a question, in display order: yes, no, then up to
/// four choices. Keys 1…6 select them in this order.
public struct AnswerButton: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case yes
        case no
        case choice
    }

    /// The value exported as `choice_id`: `yes`, `no` or the choice id.
    public let id: String
    public let label: String
    public let kind: Kind

    public init(id: String, label: String, kind: Kind) {
        self.id = id
        self.label = label
        self.kind = kind
    }
}

/// Answer buttons of a question in display order.
public func answerButtons(for question: Question) -> [AnswerButton] {
    var buttons: [AnswerButton] = []
    if let yes = question.yes {
        buttons.append(AnswerButton(id: yesChoiceID, label: yes.label(standard: standardYesLabel), kind: .yes))
    }
    if let no = question.no {
        buttons.append(AnswerButton(id: noChoiceID, label: no.label(standard: standardNoLabel), kind: .no))
    }
    for choice in (question.choices ?? []).prefix(maxAnswerChoices) {
        buttons.append(AnswerButton(id: choice.id, label: choice.label, kind: .choice))
    }
    return buttons
}

/// Spoken words that pick the yes or the no button. Russian stays: the user
/// answers by voice in Russian.
let spokenYesWords: Set<String> = ["yes", "да"]
let spokenNoWords: Set<String> = ["no", "нет"]

/// Lowercased words without punctuation; the Cyrillic "yo" letter is folded
/// into "ye" because the dictation engine normalizes it.
func spokenWords(_ text: String) -> [String] {
    text.lowercased()
        .replacingOccurrences(of: "ё", with: "е")
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .map(String.init)
}

/// The button a spoken answer points at, or nil when none or more than one
/// fits. A yes or no button matches when the answer starts with a spoken yes or
/// no word in English or Russian, the language of the interviews.
/// Any button matches when a spoken word starts with the first four letters of
/// a label word of four or more letters ("on wednesday" → "Wednesday"). This only
/// highlights a button; the spoken text stays the answer.
public func spokenButtonIndex(in text: String, buttons: [AnswerButton]) -> Int? {
    let words = spokenWords(text)
    guard let first = words.first else { return nil }
    if let index = buttons.firstIndex(where: { $0.kind == .yes }), spokenYesWords.contains(first) { return index }
    if let index = buttons.firstIndex(where: { $0.kind == .no }), spokenNoWords.contains(first) { return index }

    var matches: [Int] = []
    for (index, button) in buttons.enumerated() {
        let stems = spokenWords(button.label).filter { $0.count >= 4 }.map { String($0.prefix(4)) }
        if stems.contains(where: { stem in words.contains { $0.hasPrefix(stem) } }) {
            matches.append(index)
        }
    }
    return matches.count == 1 ? matches[0] : nil
}
