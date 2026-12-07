import Foundation
import FoundationModels
import os

/// Both engines produce the same Generable values for the existing catalog and form logic.
@available(iOS 26.0, *)
final class GenerationModelSession: Sendable {
    struct Answer<Value> { let content: Value }
    private let session: LanguageModelSession
    private let previous = OSAllocatedUnfairLock(initialState: Optional<(prompt: String, response: String)>.none)

    init(instructions: Instructions? = nil) {
        session = LanguageModelSession(instructions: instructions)
    }

    convenience init(instructions: String) { self.init(instructions: Instructions(instructions)) }

    func prewarm() { session.prewarm() }

    func respond<T: Generable>(
        to prompt: String, generating: T.Type, includeSchemaInPrompt: Bool = true,
        options: GenerationOptions = GenerationOptions()
    ) async throws -> Answer<T> {
        guard GenerationSource.current == .openAI else {
            let answer = try await session.respond(to: prompt, generating: T.self,
                includeSchemaInPrompt: includeSchemaInPrompt, options: options)
            return Answer(content: answer.content)
        }

        try Task.checkCancellation()
        if let error = GenerationSource.onlineFailure?.withLock({ $0 }) { throw error }
        let rules = session.transcript.flatMap { entry -> [String] in
            guard case let .instructions(instructions) = entry else { return [] }
            return instructions.segments.compactMap { segment in
                guard case let .text(text) = segment else { return nil }
                return text.content
            }
        }.joined(separator: "\n")
        let schema = String(decoding: try JSONEncoder().encode(T.generationSchema), as: UTF8.self)
        let prior = previous.withLock { $0 }
        let output: String
        do {
            output = try await AssistantBackendClient.shared.generate(
                instructions: rules, prompt: prompt, schema: schema,
                previousPrompt: prior?.prompt, previousResponse: prior?.response)
        } catch {
            GenerationSource.onlineFailure?.withLock { $0 = error }
            throw error
        }
        let json = try GeneratedContent(json: output)
        let result = try T(json)
        previous.withLock { $0 = (prompt, output) }
        return Answer(content: result)
    }
}
