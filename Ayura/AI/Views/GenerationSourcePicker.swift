import SwiftData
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
        modifier(GenerationSourcePickerModifier(isPresented: isPresented, run: run))
    }

    /// Unified AI entry point: opens `AssistantSheet` (just like `NutritionsDetailView`)
    /// when `FeatureFlags.voiceAssistant` is enabled, with the sheet's action button
    /// leading into `generationSourcePicker` and `run`. If `name` is provided and empty,
    /// prompts the user inline for what to generate instead of failing with "enter a name first".
    func assistantGenerationEntry(
        profile: Profile?,
        day: Date = Date(),
        actionTitle: LocalizedStringKey = "Generate",
        name: Binding<String>? = nil,
        promptPlaceholder: LocalizedStringKey = "What would you like to generate?",
        isPresented: Binding<Bool>,
        run: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(AssistantGenerationEntryModifier(
            profile: profile,
            day: day,
            actionTitle: actionTitle,
            name: name,
            promptPlaceholder: promptPlaceholder,
            isPresented: isPresented,
            run: run
        ))
    }
}

private struct AssistantGenerationEntryModifier: ViewModifier {
    let profile: Profile?
    let day: Date
    let actionTitle: LocalizedStringKey
    let name: Binding<String>?
    let promptPlaceholder: LocalizedStringKey
    @Binding var isPresented: Bool
    let run: @MainActor () -> Void

    @Query private var profiles: [Profile]
    @State private var showAssistant = false
    @State private var showSourcePicker = false
    @State private var pendingAfterAssistant = false
    @State private var pendingDirectSource: GenerationSource?
    @State private var showPromptInputAlert = false
    @State private var promptInputText = ""

    private var resolvedProfile: Profile? {
        profile ?? profiles.first
    }

    private var needsNameInput: Bool {
        guard let name else { return false }
        return name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hintText: LocalizedStringKey {
        if name != nil {
            return "Type or speak what you want to generate, and AI will create it directly in this editor."
        }
        return "Tap the button below or describe what you want to generate."
    }

    func body(content: Content) -> some View {
        content
            .generationSourcePicker(isPresented: $showSourcePicker, run: run)
            .onChange(of: isPresented) { _, triggered in
                guard triggered else { return }
                isPresented = false
                if FeatureFlags.voiceAssistant, resolvedProfile != nil {
                    showAssistant = true
                } else if needsNameInput {
                    promptInputText = ""
                    showPromptInputAlert = true
                } else {
                    showSourcePicker = true
                }
            }
            .sheet(isPresented: $showAssistant, onDismiss: {
                if let directSource = pendingDirectSource {
                    pendingDirectSource = nil
                    GenerationSource.$current.withValue(directSource, operation: run)
                    return
                }
                if pendingAfterAssistant {
                    pendingAfterAssistant = false
                    if needsNameInput {
                        promptInputText = ""
                        showPromptInputAlert = true
                    } else {
                        showSourcePicker = true
                    }
                }
            }) {
                if let activeProfile = resolvedProfile {
                    AssistantSheet(
                        profile: activeProfile,
                        day: day,
                        navigationTitle: actionTitle,
                        actionTitle: actionTitle,
                        promptPlaceholder: promptPlaceholder,
                        hintText: hintText,
                        showActionButton: !needsNameInput,
                        onSubmitDirectGeneration: { text, source in
                            if let name {
                                name.wrappedValue = text
                            }
                            pendingDirectSource = source
                            showAssistant = false
                        },
                        onMakeDayPlan: {
                            showAssistant = false
                            pendingAfterAssistant = true
                        }
                    )
                }
            }
            .alert(actionTitle, isPresented: $showPromptInputAlert) {
                TextField(promptPlaceholder, text: $promptInputText)
                Button(String(localized: "Generate")) {
                    let trimmed = promptInputText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    name?.wrappedValue = trimmed
                    showSourcePicker = true
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text("Enter a name or short description of what you want AI to generate.")
            }
    }
}

private struct GenerationSourcePickerModifier: ViewModifier {
    private static let minCreditsToStart = 2

    @Binding var isPresented: Bool
    let run: @MainActor () -> Void

    @ObservedObject private var backend = AssistantBackendClient.shared
    @State private var showNoCreditsAlert = false
    @State private var showCreditsSheet = false

    private var isKnownOutOfCredits: Bool {
        guard let wallet = backend.wallet else { return false }
        return wallet.credits < Self.minCreditsToStart
    }

    private var openAIButtonLabel: String {
        if isKnownOutOfCredits {
            return String(localized: "OpenAI · No credits (Get credits)")
        }
        if let credits = backend.wallet?.credits {
            return String(localized: "OpenAI · \(credits) credits")
        }
        return String(localized: "OpenAI · credits")
    }

    private var dialogMessage: String {
        if isKnownOutOfCredits {
            return String(localized: "You don't have enough AI credits (\(backend.wallet?.credits ?? 0) left). Get AI credits or subscribe to a plan to use OpenAI, or use On device for free.")
        }
        return String(localized: "OpenAI receives the details needed for this generation and uses AI credits.")
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(Text("Generate"), isPresented: $isPresented, titleVisibility: .visible) {
                Button {
                    GenerationSource.$current.withValue(.onDevice, operation: run)
                } label: {
                    Text("On device · free")
                }
                .disabled(!GlobalState.isAppleIntelligenceAvailable)

                Button {
                    handleOpenAITap()
                } label: {
                    Text(openAIButtonLabel)
                }
                .disabled(!GenerationSource.onlineAvailable)

                Button(role: .cancel) {} label: { Text("Cancel") }
            } message: {
                Text(dialogMessage)
            }
            .onChange(of: isPresented) { _, shown in
                if shown, GenerationSource.onlineAvailable {
                    Task { _ = try? await backend.refreshWallet() }
                }
            }
            .alert(String(localized: "Out of AI credits"), isPresented: $showNoCreditsAlert) {
                Button(String(localized: "Get AI Credits")) {
                    showCreditsSheet = true
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text("You don't have enough AI credits to start an OpenAI generation. Buy a credit pack, subscribe to a plan, or use On device for free.")
            }
            .sheet(isPresented: $showCreditsSheet) {
                AssistantCreditsView()
            }
    }

    @MainActor
    private func handleOpenAITap() {
        if isKnownOutOfCredits {
            showCreditsSheet = true
            return
        }
        if backend.wallet == nil {
            Task { @MainActor in
                let wallet = try? await backend.refreshWallet()
                if let wallet, wallet.credits < Self.minCreditsToStart {
                    showNoCreditsAlert = true
                } else {
                    GenerationSource.$current.withValue(.openAI, operation: run)
                }
            }
        } else {
            GenerationSource.$current.withValue(.openAI, operation: run)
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
