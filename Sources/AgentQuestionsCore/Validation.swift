import Foundation

/// At most four choices besides the yes and no buttons, so keys 1…6 cover every button.
public let maxAnswerChoices = 4

/// Input limits in schema version 1. Every boundary is a named constant and is
/// covered by tests so the launcher fails fast before opening the app.
public struct InputLimits: Sendable, Equatable {
    public let maxInputBytes: Int
    public let minQuestions: Int
    public let maxQuestions: Int
    public let maxIDBytes: Int
    public let maxTitleBytes: Int
    public let maxPromptBytes: Int
    public let maxContextBytes: Int
    public let maxChoicesPerQuestion: Int
    public let maxChoiceIDBytes: Int
    public let maxChoiceLabelBytes: Int
    public let maxSourceRefBytes: Int

    public init(
        maxInputBytes: Int = 512_000,
        minQuestions: Int = 1,
        maxQuestions: Int = 200,
        maxIDBytes: Int = 2_000,
        maxTitleBytes: Int = 200,
        maxPromptBytes: Int = 10_000,
        maxContextBytes: Int = 10_000,
        maxChoicesPerQuestion: Int = maxAnswerChoices,
        maxChoiceIDBytes: Int = 500,
        maxChoiceLabelBytes: Int = 2_000,
        maxSourceRefBytes: Int = 2_000
    ) {
        self.maxInputBytes = maxInputBytes
        self.minQuestions = minQuestions
        self.maxQuestions = maxQuestions
        self.maxIDBytes = maxIDBytes
        self.maxTitleBytes = maxTitleBytes
        self.maxPromptBytes = maxPromptBytes
        self.maxContextBytes = maxContextBytes
        self.maxChoicesPerQuestion = maxChoicesPerQuestion
        self.maxChoiceIDBytes = maxChoiceIDBytes
        self.maxChoiceLabelBytes = maxChoiceLabelBytes
        self.maxSourceRefBytes = maxSourceRefBytes
    }

    public static let standard = InputLimits()
}

/// A structured validation failure. The launcher maps these to distinct CLI
/// outcomes, so every case stays distinguishable.
public enum ValidationError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyFile
    case tooLarge(actualBytes: Int, limitBytes: Int)
    case malformedJSON(String)
    case unsupportedSchemaVersion(Int)
    case unsupportedLocale(String)
    case noQuestions
    case tooManyQuestions(actual: Int, limit: Int)
    case duplicateQuestionID(String)
    case emptyQuestionID
    case emptyPrompt
    case emptyTitle(questionID: String)
    case limitExceeded(field: String, actualBytes: Int, limitBytes: Int)
    case invalidChoice(questionID: String, reason: String)
    case tooManyChoices(questionID: String, actual: Int, limit: Int)
    case duplicateChoiceID(questionID: String, choiceID: String)
    case invalidButton(questionID: String, reason: String)

    public var description: String {
        switch self {
        case .emptyFile:
            return "Input file is empty."
        case .tooLarge(let actualBytes, let limitBytes):
            return "Input file is \(actualBytes) bytes, the limit is \(limitBytes)."
        case .malformedJSON(let detail):
            return "Input is not valid JSON: \(detail)"
        case .unsupportedSchemaVersion(let version):
            return "Unsupported schema_version \(version); this build supports version 1."
        case .unsupportedLocale(let locale):
            return "Unsupported locale \(locale); this build supports \(supportedLocale)."
        case .noQuestions:
            return "The questions array is empty."
        case .tooManyQuestions(let actual, let limit):
            return "The batch holds \(actual) questions, the limit is \(limit)."
        case .duplicateQuestionID(let id):
            return "Question id '\(id)' appears twice; all ids must be unique."
        case .emptyQuestionID:
            return "A question has an empty id."
        case .emptyPrompt:
            return "A question has an empty prompt."
        case .emptyTitle(let questionID):
            return "Question '\(questionID)' has an empty title; omit the field instead."
        case .limitExceeded(let field, let actualBytes, let limitBytes):
            return "Field \(field) is \(actualBytes) bytes, the limit is \(limitBytes)."
        case .invalidChoice(let questionID, let reason):
            return "Question '\(questionID)' has an invalid choice: \(reason)"
        case .tooManyChoices(let questionID, let actual, let limit):
            return "Question '\(questionID)' lists \(actual) choices, the limit is \(limit)."
        case .duplicateChoiceID(let questionID, let choiceID):
            return "Question '\(questionID)' repeats choice id '\(choiceID)'."
        case .invalidButton(let questionID, let reason):
            return "Question '\(questionID)' has an invalid button: \(reason)"
        }
    }
}

/// Checks the decoded input against schema version 1 rules and limits.
public func validateSessionInput(_ input: SessionInput, limits: InputLimits = .standard,
                                 allowStoredDefaults: Bool = false,
                                 onQuestion: (Int) -> Void = { _ in }) throws {
    guard input.schemaVersion == exchangeSchemaVersion else {
        throw ValidationError.unsupportedSchemaVersion(input.schemaVersion)
    }
    guard input.locale.caseInsensitiveCompare(supportedLocale) == .orderedSame else {
        throw ValidationError.unsupportedLocale(input.locale)
    }
    guard !input.questions.isEmpty else {
        throw ValidationError.noQuestions
    }
    guard input.questions.count <= limits.maxQuestions else {
        throw ValidationError.tooManyQuestions(
            actual: input.questions.count, limit: limits.maxQuestions)
    }

    var seenIDs = Set<String>()
    for (index, question) in input.questions.enumerated() {
        onQuestion(index + 1)
        let idBytes = question.id.utf8.count
        guard !question.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyQuestionID
        }
        guard idBytes <= limits.maxIDBytes else {
            throw ValidationError.limitExceeded(
                field: "id", actualBytes: idBytes, limitBytes: limits.maxIDBytes)
        }
        guard !seenIDs.contains(question.id) else {
            throw ValidationError.duplicateQuestionID(question.id)
        }
        seenIDs.insert(question.id)

        if let title = question.title {
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.emptyTitle(questionID: question.id)
            }
            let titleBytes = title.utf8.count
            guard titleBytes <= limits.maxTitleBytes else {
                throw ValidationError.limitExceeded(
                    field: "title", actualBytes: titleBytes, limitBytes: limits.maxTitleBytes)
            }
        }

        let promptBytes = question.prompt.utf8.count
        guard !question.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.emptyPrompt
        }
        guard promptBytes <= limits.maxPromptBytes else {
            throw ValidationError.limitExceeded(
                field: "prompt", actualBytes: promptBytes, limitBytes: limits.maxPromptBytes)
        }

        guard allowStoredDefaults || question.withdraw != false else {
            throw ValidationError.invalidButton(questionID: question.id, reason: "omit withdraw instead of false")
        }
        if let context = question.context {
            guard allowStoredDefaults || !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.malformedJSON("Blank context")
            }
            let contextBytes = context.utf8.count
            guard contextBytes <= limits.maxContextBytes else {
                throw ValidationError.limitExceeded(
                    field: "context", actualBytes: contextBytes, limitBytes: limits.maxContextBytes)
            }
        }

        for (key, button) in [("yes", question.yes), ("no", question.no)] {
            guard case .custom(let label) = button else { continue }
            guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  label.utf8.count <= limits.maxChoiceLabelBytes
            else {
                throw ValidationError.invalidButton(
                    questionID: question.id, reason: "the \(key) label is empty or too long")
            }
        }

        if let choices = question.choices {
            guard allowStoredDefaults || !choices.isEmpty else {
                throw ValidationError.invalidChoice(questionID: question.id, reason: "empty choices")
            }
            guard choices.count <= limits.maxChoicesPerQuestion else {
                throw ValidationError.tooManyChoices(
                    questionID: question.id,
                    actual: choices.count,
                    limit: limits.maxChoicesPerQuestion)
            }
            var seenChoiceIDs = Set<String>()
            for choice in choices {
                let choiceIDBytes = choice.id.utf8.count
                let labelBytes = choice.label.utf8.count
                guard !choice.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      choiceIDBytes <= limits.maxChoiceIDBytes
                else {
                    throw ValidationError.invalidChoice(
                        questionID: question.id, reason: "an id is empty or too long")
                }
                guard !choice.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      labelBytes <= limits.maxChoiceLabelBytes
                else {
                    throw ValidationError.invalidChoice(
                        questionID: question.id, reason: "a label is empty or too long")
                }
                guard !(choice.id == yesChoiceID && question.yes != nil),
                      !(choice.id == noChoiceID && question.no != nil)
                else {
                    throw ValidationError.invalidChoice(
                        questionID: question.id,
                        reason: "the id '\(choice.id)' is reserved for the \(choice.id) button")
                }
                guard !seenChoiceIDs.contains(choice.id) else {
                    throw ValidationError.duplicateChoiceID(
                        questionID: question.id, choiceID: choice.id)
                }
                seenChoiceIDs.insert(choice.id)
            }
        }

        if let sourceRef = question.sourceRef {
            guard allowStoredDefaults || !sourceRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.malformedJSON("Blank source reference")
            }
            let sourceRefBytes = sourceRef.utf8.count
            guard sourceRefBytes <= limits.maxSourceRefBytes else {
                throw ValidationError.limitExceeded(
                    field: "source_ref",
                    actualBytes: sourceRefBytes,
                    limitBytes: limits.maxSourceRefBytes)
            }
        }
    }
}

/// Swift String equality folds canonically equivalent Unicode. Opaque
/// references and reviewed text must retain their exact decoded bytes.
func sameDocument<T: Encodable>(_ lhs: T, _ rhs: T) throws -> Bool {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(lhs) == encoder.encode(rhs)
}

/// Foundation accepts repeated keys. Check decoded names per object before
/// decoding, including escaped spellings, so other readers see the same data.
/// JSONDecoder remains responsible for validating the JSON grammar.
func decodeDocument<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    let bytes = Array(data)
    var objects: [Set<String>] = []
    var i = 0
    let decoder = JSONDecoder()
    while i < bytes.count {
        let start = i
        let byte = bytes[i]
        i += 1
        switch byte {
        case 0:
            throw ValidationError.malformedJSON("Expected UTF-8")
        case 44:
            while i < bytes.count && [9, 10, 13, 32].contains(bytes[i]) { i += 1 }
            if i < bytes.count && (bytes[i] == 125 || bytes[i] == 93) {
                throw ValidationError.malformedJSON("Trailing comma")
            }
        case 123: objects.append([])
        case 125: _ = objects.popLast()
        case 34:
            while i < bytes.count && bytes[i] != 34 {
                if bytes[i] == 92 { i += 1 }
                i += 1
            }
            guard i < bytes.count else { throw ValidationError.malformedJSON("Unclosed string") }
            i += 1
            let end = i
            while i < bytes.count && [9, 10, 13, 32].contains(bytes[i]) { i += 1 }
            if i < bytes.count, bytes[i] == 58, !objects.isEmpty {
                let key = try decoder.decode(String.self, from: Data(bytes[start..<end]))
                if objects.count == 1 && key == "schema_version" {
                    var j = i + 1
                    while j < bytes.count && [9, 10, 13, 32].contains(bytes[j]) { j += 1 }
                    while j < bytes.count && (48...57).contains(bytes[j]) { j += 1 }
                    if j < bytes.count && [46, 69, 101].contains(bytes[j]) {
                        throw ValidationError.malformedJSON("Expected integer schema version")
                    }
                }
                guard objects[objects.count - 1].insert(key).inserted else {
                    throw ValidationError.malformedJSON("Duplicate object key")
                }
            }
        default: break
        }
    }
    return try decoder.decode(type, from: data)
}

/// Read at most one byte past the limit, including on short reads.
public func loadSessionInput(from url: URL, limits: InputLimits = .standard,
                             onQuestion: (Int) -> Void = { _ in }) throws -> SessionInput {
    do {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while data.count <= limits.maxInputBytes {
            let count = min(65535, limits.maxInputBytes - data.count) + 1
            guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard !data.isEmpty else {
            throw ValidationError.emptyFile
        }
        guard data.count <= limits.maxInputBytes else {
            throw ValidationError.tooLarge(actualBytes: data.count, limitBytes: limits.maxInputBytes)
        }
        let input: SessionInput
        do {
            input = try decodeDocument(SessionInput.self, from: data)
        } catch let error as DecodingError {
            throw ValidationError.malformedJSON(String(describing: error))
        }
        try validateSessionInput(input, limits: limits, onQuestion: onQuestion)
        return input
    } catch let error as ValidationError {
        throw error
    } catch {
        throw ValidationError.malformedJSON(String(describing: error))
    }
}

/// Checks that a result belongs to its session and preserves the source order.
public func validateSessionResult(
    _ result: SessionResult, against input: SessionInput,
    allowLegacySubmittedUnanswered: Bool = false
) throws {
    guard result.schemaVersion == exchangeSchemaVersion else {
        throw ValidationError.unsupportedSchemaVersion(result.schemaVersion)
    }
    guard result.sessionID == input.sessionID else {
        throw SessionError.resultSessionMismatch(
            resultID: result.sessionID.uuidString, inputID: input.sessionID.uuidString)
    }
    guard result.items.count == input.questions.count else {
        throw SessionError.resultShapeMismatch(
            detail: "the result holds \(result.items.count) items, the input has "
                + "\(input.questions.count) questions")
    }
    for (item, question) in zip(result.items, input.questions) {
        guard item.question.id == question.id else {
            throw SessionError.resultShapeMismatch(
                detail: "the result item for '\(question.id)' carries "
                    + "the question id '\(item.question.id)'")
        }
        guard try sameDocument(item.question, question) else {
            throw SessionError.resultShapeMismatch(detail: "source question '\(question.id)' changed")
        }
        if item.answerState == .answered {
            guard let text = item.answerText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw SessionError.resultShapeMismatch(
                    detail: "the answered item '\(question.id)' has no answer text")
            }
        } else if item.answerText != nil {
            throw SessionError.resultShapeMismatch(
                detail: "the \(item.answerState.rawValue) item '\(question.id)' carries text")
        }
        if item.answerState == .withdrawn, !question.canWithdraw {
            throw SessionError.resultShapeMismatch(
                detail: "the question '\(question.id)' cannot be withdrawn")
        }
        if let choice = item.choiceID {
            guard item.answerState == .answered,
                  let button = answerButtons(for: question).first(where: { $0.id.utf8.elementsEqual(choice.utf8) }),
                  item.answerText?.utf8.elementsEqual(button.label.utf8) == true
            else {
                throw SessionError.resultShapeMismatch(
                    detail: "the item '\(question.id)' names choice '\(choice)' that does not "
                        + "match a button of the question and the answer text")
            }
        }
    }

    let hasUnanswered = result.items.contains { $0.answerState == .unanswered }
    switch result.status {
    case .submitted where hasUnanswered && !allowLegacySubmittedUnanswered:
        throw SessionError.resultShapeMismatch(
            detail: "a submitted result cannot contain unanswered items")
    case .partial where !hasUnanswered:
        throw SessionError.resultShapeMismatch(
            detail: "a partial result must contain at least one unanswered item")
    default:
        break
    }
}
