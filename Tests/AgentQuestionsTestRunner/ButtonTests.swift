import Foundation
@testable import AgentQuestionsCore

// Answer buttons (yes, no, up to four choices), withdrawing a question and the
// choice_id of a result item.

func buttonQuestion(
    id: String = "q1", yes: QuestionButtonLabel? = nil, no: QuestionButtonLabel? = nil,
    choices: [QuestionChoice]? = nil, withdraw: Bool? = nil
) -> Question {
    Question(id: id, prompt: "Question?", choices: choices, yes: yes, no: no, withdraw: withdraw)
}

func testButtonFieldsDecodeAndRoundTrip() throws {
    let json = #"""
    {"id":"q1","prompt":"Postpone?","yes":true,"no":"No, release","withdraw":true,
     "choices":[{"id":"later","label":"Decide tomorrow"}]}
    """#
    let question = try JSONDecoder().decode(Question.self, from: Data(json.utf8))
    Harness.check(question.yes == .standard, "yes: true is the standard label")
    Harness.check(question.no == .custom("No, release"), "no: a string is a custom label")
    Harness.check(question.canWithdraw, "withdraw: true allows withdrawing")

    let encoded = try JSONEncoder().encode(question)
    let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    Harness.check(object?["yes"] as? Bool == true, "yes: true is written back as true")
    Harness.check(object?["no"] as? String == "No, release", "a custom label is written back as is")
    Harness.check(object?["withdraw"] as? Bool == true, "withdraw is written back")
    Harness.check(try JSONDecoder().decode(Question.self, from: encoded) == question,
                  "a question with buttons round-trips unchanged")

    let plain = try JSONEncoder().encode(makeQuestion())
    let plainObject = try JSONSerialization.jsonObject(with: plain) as? [String: Any]
    Harness.check(plainObject?["yes"] == nil && plainObject?["no"] == nil && plainObject?["withdraw"] == nil,
                  "a question without buttons gains no keys")

    expectDecodeFailure(Question.self, #"{"id":"q1","prompt":"Q","yes":false}"#,
                        "yes: false is rejected; leave the key out instead")
    expectDecodeFailure(Question.self, #"{"id":"q1","prompt":"Q","no":3}"#, "a number is not a label")
    expectDecodeFailure(Question.self, #"{"id":"q1","prompt":"Q","withdraw":"yes"}"#,
                        "withdraw must be a boolean")
}

func testButtonValidation() {
    let four = (1...4).map { QuestionChoice(id: "c\($0)", label: "Option \($0)") }
    do {
        try validateSessionInput(makeInput([buttonQuestion(yes: .standard, no: .standard, choices: four)]))
        Harness.check(true, "")
    } catch {
        Harness.check(false, "yes, no and four choices are valid: \(error)")
    }
    Harness.check(InputLimits.standard.maxChoicesPerQuestion == 4, "the standard limit is four choices")
    do {
        let five = four + [QuestionChoice(id: "c5", label: "Option 5")]
        try validateSessionInput(makeInput([buttonQuestion(choices: five)]))
        Harness.check(false, "a fifth choice must be rejected")
    } catch let error as ValidationError {
        Harness.check(error == .tooManyChoices(questionID: "q1", actual: 5, limit: 4), "five choices: \(error)")
    } catch {
        Harness.check(false, "unexpected \(error)")
    }

    expectError(.invalidButton(questionID: "q1", reason: "the yes label is empty or too long"),
                makeInput([buttonQuestion(yes: .custom("  "))]), "empty yes label")
    expectError(.invalidButton(questionID: "q1", reason: "the no label is empty or too long"),
                makeInput([buttonQuestion(no: .custom(String(repeating: "н", count: 60)))]), "long no label")
    expectError(.invalidChoice(questionID: "q1", reason: "the id 'yes' is reserved for the yes button"),
                makeInput([buttonQuestion(yes: .standard, choices: [QuestionChoice(id: "yes", label: "Yes!")])]),
                "a choice cannot reuse the yes id")
    expectError(.invalidChoice(questionID: "q1", reason: "the id 'no' is reserved for the no button"),
                makeInput([buttonQuestion(no: .standard, choices: [QuestionChoice(id: "no", label: "No!")])]),
                "a choice cannot reuse the no id")
    do {
        try validateSessionInput(
            makeInput([buttonQuestion(choices: [QuestionChoice(id: "yes", label: "Yes")])]), limits: limits)
        Harness.check(true, "")
    } catch {
        Harness.check(false, "the id yes is free when there is no yes button: \(error)")
    }
    Harness.check(ValidationError.invalidButton(questionID: "q", reason: "r").description
        == "Question 'q' has an invalid button: r", "invalid button description")
}

func testAnswerButtonsOrderAndLabels() {
    let choices = (1...5).map { QuestionChoice(id: "c\($0)", label: "Option \($0)") }
    let buttons = answerButtons(for: buttonQuestion(yes: .standard, no: .custom("No, release"), choices: choices))
    Harness.check(buttons.map(\.id) == ["yes", "no", "c1", "c2", "c3", "c4"],
                  "yes, no, then at most four choices: \(buttons.map(\.id))")
    Harness.check(buttons[0].label == "Yes" && buttons[1].label == "No, release", "button labels")
    Harness.check(buttons[0].kind == .yes && buttons[1].kind == .no && buttons[2].kind == .choice, "button kinds")
    Harness.check(answerButtons(for: makeQuestion()).isEmpty, "no buttons by default")
}

func testSpokenButtonMatching() {
    let days = answerButtons(for: buttonQuestion(choices: [
        QuestionChoice(id: "wed", label: "Среда"), QuestionChoice(id: "thu", label: "Четверг")]))
    Harness.check(spokenButtonIndex(in: "Давай в четверг, после обеда", buttons: days) == 1, "четверг → Четверг")
    Harness.check(spokenButtonIndex(in: "лучше в среду", buttons: days) == 0, "в среду → Среда")
    Harness.check(spokenButtonIndex(in: "в среду или четверг", buttons: days) == nil, "two matches: none")
    Harness.check(spokenButtonIndex(in: "не знаю", buttons: days) == nil, "no match")
    Harness.check(spokenButtonIndex(in: "", buttons: days) == nil, "empty text")

    let yesNo = answerButtons(for: buttonQuestion(yes: .custom("Да, перенести"), no: .custom("Нет, выпускаем"),
        choices: [QuestionChoice(id: "partial", label: "Выпустить без двух задач")]))
    Harness.check(spokenButtonIndex(in: "Да, нужно", buttons: yesNo) == 0, "an answer starting with да")
    Harness.check(spokenButtonIndex(in: "Нет. Не надо", buttons: yesNo) == 1, "an answer starting with нет")
    Harness.check(spokenButtonIndex(in: "выпускаем как есть", buttons: yesNo) == nil,
                  "выпус… fits two buttons: none")
    Harness.check(spokenButtonIndex(in: "Ещё подумаю, да", buttons: yesNo) == nil, "да in the middle is not yes")
    Harness.check(spokenButtonIndex(in: "да", buttons: days) == nil, "да without a yes button")
    let video = answerButtons(for: buttonQuestion(choices: [QuestionChoice(id: "v", label: "Видеосвязь")]))
    Harness.check(spokenButtonIndex(in: "По видеосвязи, ссылку пришли", buttons: video) == 0, "видеосвязи → Видеосвязь")
    let yo = answerButtons(for: buttonQuestion(choices: [QuestionChoice(id: "e", label: "Ёлочка")]))
    Harness.check(spokenButtonIndex(in: "елочку", buttons: yo) == 0, "ё and е are the same letter")

    let english = answerButtons(for: buttonQuestion(yes: .standard, no: .standard,
        choices: [QuestionChoice(id: "thu", label: "Thursday")]))
    Harness.check(spokenButtonIndex(in: "Yes, please", buttons: english) == 0, "an answer starting with yes")
    Harness.check(spokenButtonIndex(in: "No.", buttons: english) == 1, "an answer starting with no")
    Harness.check(spokenButtonIndex(in: "maybe on thursday", buttons: english) == 2, "thursday → Thursday")
}

func testWithdrawnAndChoiceResults() throws {
    let question = buttonQuestion(yes: .standard, choices: [QuestionChoice(id: "a", label: "A")], withdraw: true)
    let plain = makeQuestion(id: "q2")
    let batch = makeInput([question, plain])

    func result(_ first: ResultItem, _ second: ResultItem, _ status: ResultStatus) -> SessionResult {
        SessionResult(schemaVersion: 1, sessionID: sessionID, status: status, items: [first, second])
    }
    let answered2 = ResultItem(question: plain, answerState: .answered, answerText: "text")

    do {
        try validateSessionResult(result(
            ResultItem(question: question, answerState: .withdrawn, answerText: nil), answered2, .submitted),
            against: batch)
        try validateSessionResult(result(
            ResultItem(question: question, answerState: .answered, answerText: "Yes", choiceID: "yes"),
            answered2, .submitted), against: batch)
        try validateSessionResult(result(
            ResultItem(question: question, answerState: .answered, answerText: "A", choiceID: "a"),
            ResultItem(question: plain, answerState: .unanswered, answerText: nil), .partial), against: batch)
        Harness.check(true, "")
    } catch {
        Harness.check(false, "valid withdrawn and choice results: \(error)")
    }

    func expectShapeFailure(_ value: SessionResult, _ why: String) {
        do {
            try validateSessionResult(value, against: batch)
            Harness.check(false, "\(why): accepted")
        } catch {
            Harness.check(error is SessionError, "\(why): \(error)")
        }
    }
    expectShapeFailure(result(answered2.with(question: question),
                              ResultItem(question: plain, answerState: .withdrawn, answerText: nil), .submitted),
                       "a question without withdraw cannot be withdrawn")
    expectShapeFailure(result(ResultItem(question: question, answerState: .withdrawn, answerText: "x"),
                              answered2, .submitted), "a withdrawn item carries no text")
    expectShapeFailure(result(ResultItem(question: question, answerState: .answered, answerText: "No",
                                         choiceID: "no"), answered2, .submitted),
                       "choice_id must name a button of the question")
    expectShapeFailure(result(ResultItem(question: question, answerState: .unanswered, answerText: nil,
                                         choiceID: "a"), answered2, .partial),
                       "choice_id only goes with an answer")
    if question.yes != nil {
        expectShapeFailure(result(ResultItem(question: question, answerState: .answered, answerText: "No",
                                             choiceID: "yes"), answered2, .submitted),
                           "choice_id must agree with the answer text")
    }

    let withChoice = ResultItem(question: question, answerState: .answered, answerText: "A", choiceID: "a")
    let data = try JSONEncoder().encode(withChoice)
    Harness.check(try JSONDecoder().decode(ResultItem.self, from: data) == withChoice, "choice_id round trip")
    let plainItem = try JSONSerialization.jsonObject(with: JSONEncoder().encode(answered2)) as? [String: Any]
    Harness.check(plainItem?.keys.contains("choice_id") == false, "no choice_id key without a button")
    let legacy = #"{"question":{"id":"q2","prompt":"Question?"},"answer_state":"answered","answer_text":"t"}"#
    Harness.check((try? JSONDecoder().decode(ResultItem.self, from: Data(legacy.utf8)))?.choiceID == nil,
                  "an older result without choice_id still decodes")
}

func testDraftEntryChoiceAndWithdrawn() throws {
    let entry = DraftEntry(state: .withdrawn, text: "old answer", updatedAtUnix: 1, choiceID: "a")
    let decoded = try JSONDecoder().decode(DraftEntry.self, from: JSONEncoder().encode(entry))
    Harness.check(decoded == entry, "a draft entry keeps withdrawn and its choice")
    let legacy = #"{"state":"draft","text":"t","updated_at_unix":1}"#
    let old = try JSONDecoder().decode(DraftEntry.self, from: Data(legacy.utf8))
    Harness.check(old.state == .draft && old.choiceID == nil, "an older draft entry still decodes")
}

extension ResultItem {
    func with(question: Question) -> ResultItem {
        ResultItem(question: question, answerState: answerState, answerText: answerText, choiceID: choiceID)
    }
}
