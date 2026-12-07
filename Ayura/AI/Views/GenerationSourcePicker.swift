import SwiftUI
import os

enum GenerationSource: String, Codable, Sendable {
    case onDevice, openAI

    @TaskLocal static var current: GenerationSource = .onDevice

    // A planner may recover from a local model error. A failed paid request must
    // reach the job UI and must stop further requests in the same generation.
    @TaskLocal static var onlineFailure: OSAllocatedUnfairLock<Error?>?

    static func runJob(_ source: Self, operation: () async -> Result<Data, Error>) async -> Result<Data, Error> {
        await $current.withValue(source) {
            guard source == .openAI else { return await operation() }
            let failure = OSAllocatedUnfairLock(initialState: Optional<Error>.none)
            return await $onlineFailure.withValue(failure) {
                let result = await operation()
                if let error = failure.withLock({ $0 }) { return .failure(error) }
                return result
            }
        }
    }

    @MainActor static var onlineAvailable: Bool {
        if #available(iOS 26.0, *) { return AssistantBackendClient.isOpenAIAvailable }
        return false
    }
}

extension View {
    func generationSourcePicker(isPresented: Binding<Bool>, run: @escaping @MainActor () -> Void) -> some View {
        confirmationDialog(Text("Generate"), isPresented: isPresented, titleVisibility: .visible) {
            Button { GenerationSource.$current.withValue(.onDevice, operation: run) } label: { Text("On device · free") }
                .disabled(!GlobalState.isAppleIntelligenceAvailable)
            Button { GenerationSource.$current.withValue(.openAI, operation: run) } label: { Text("OpenAI · credits") }
                .disabled(!GenerationSource.onlineAvailable)
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            Text("OpenAI receives the details needed for this generation and uses AI credits.")
        }
    }
}

/// Allows an assistant tool or the first-plan workflow to await the person's choice.
@MainActor
final class GenerationSourceRequest: ObservableObject {
    @Published var isPresented = false
    private var pending: CheckedContinuation<GenerationSource?, Never>?

    func choose() async -> GenerationSource? {
        guard pending == nil, !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            pending = continuation
            isPresented = true
        }
    }

    func finish(_ source: GenerationSource?) {
        pending?.resume(returning: source)
        pending = nil
    }
}

extension View {
    func generationSourceRequest(_ request: GenerationSourceRequest) -> some View {
        modifier(GenerationSourceRequestModifier(request: request))
    }
}

private struct GenerationSourceRequestModifier: ViewModifier {
    @ObservedObject var request: GenerationSourceRequest

    func body(content: Content) -> some View {
        content
            .generationSourcePicker(isPresented: $request.isPresented) {
                request.finish(GenerationSource.current)
            }
            .onChange(of: request.isPresented) { _, shown in
                if !shown { request.finish(nil) }
            }
            .onDisappear { request.finish(nil) }
    }
}
