import SwiftUI

/// "Set up by talking": the online assistant asks for the profile and the
/// twelve constitution questions while the card above fills in, field by
/// field. Nothing is asked twice and nothing waits for a confirmation; the
/// profile is made when the person taps Create my profile.
struct AssistantProfileOnboardingView: View {
    let onCreate: (AssistantOnboardingProfile) -> Void
    /// Leave the conversation and go on with the screens, keeping what was said.
    let onManual: (AssistantOnboardingProfile) -> Void

    @StateObject private var draft = AssistantOnboardingProfile()
    @StateObject private var voice = AssistantVoiceSession()
    @StateObject private var holder = Holder()
    @State private var status: String?
    @State private var started = false
    @State private var typed = ""
    @FocusState private var typing: Bool
    @ObservedObject private var effectManager = EffectManager.shared

    @MainActor
    final class Holder: ObservableObject {
        var session: AssistantSession?
    }

    private var accent: Color { effectManager.currentGlobalAccentColor }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                ScrollView {
                    VStack(spacing: 12) {
                        AssistantProfileCard(draft: draft, accent: accent)
                        if let session = holder.session {
                            AssistantOnboardingTranscript(session: session)
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollDismissesKeyboard(.interactively)

                if let status {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                }
                bottomBar
            }
            .navigationTitle(Text("Set up by talking"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        Task { await voice.stop() }
                        onManual(draft)
                    } label: { Text("Fill in on screen") }
                }
                ToolbarItem(placement: .primaryAction) {
                    AssistantCreditsBadge(credits: voice.credits)
                }
            }
        }
        .tint(accent)
        .task { await begin() }
        .onDisappear { Task { await voice.stop() } }
        .onChange(of: voice.state) { _, new in
            if case let .ended(reason) = new {
                status = reason ?? String(localized: "The conversation ended. You can start it again or fill in the rest on screen.")
            }
        }
    }

    @ViewBuilder private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                listeningIndicator
                TextField("Type instead", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .focused($typing)
                    .submitLabel(.send)
                    .onSubmit(sendTyped)
                    .disabled(voice.state != .live)
                Button(action: sendTyped) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .disabled(voice.state != .live || typed.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel(Text("Send"))
            }

            Button {
                Task { await voice.stop() }
                onCreate(draft)
            } label: {
                Label { Text("Create my profile") } icon: { Image(systemName: "checkmark") }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!draft.canCreate)
            .accessibilityIdentifier("assistant-onboarding-create")

            if !draft.canCreate {
                Text("Still needed: \(draft.missing.map(\.title).joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("This conversation uses OpenAI and your AI credits. A wellness tool, not medical advice.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var listeningIndicator: some View {
        switch voice.state {
        case .connecting:
            ProgressView().frame(width: 32)
        case .live:
            Image(systemName: "waveform")
                .font(.title3)
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(accent)
                .frame(width: 32)
                .accessibilityLabel(Text("Listening"))
        case .idle, .ended:
            Button {
                status = nil
                Task { await startVoice() }
            } label: {
                Image(systemName: "mic.circle.fill").font(.title2)
            }
            .frame(width: 32)
            .accessibilityLabel(Text("Start the conversation again"))
        }
    }

    private func sendTyped() {
        let text = typed
        typed = ""
        voice.send(text: text)
    }

    private func begin() async {
        guard !started else { return }
        started = true
        let session = AssistantSession(
            toolbox: AssistantToolbox(data: AssistantProfileOnboardingDataSource(draft: draft)),
            engine: OnDeviceEngine())
        holder.session = session
        holder.objectWillChange.send()

        let backend = AssistantBackendClient.shared
        if backend.grantState == .available {
            do {
                let granted = try await backend.claimOnboardingGrant()
                status = String(localized: "\(granted) free credits added.")
            } catch {
                // Without the welcome credits the person's own credits are used.
                status = nil
            }
        }
        await startVoice()
    }

    private func startVoice() async {
        guard let session = holder.session else { return }
        await voice.start(purpose: "onboarding", session: session, speaksFirst: true)
    }
}

extension AssistantOnboardingProfile.Field {
    var title: String {
        switch self {
        case .name: String(localized: "Name")
        case .birthday: String(localized: "Age")
        case .sex: String(localized: "Sex")
        case .height: String(localized: "Height")
        case .weight: String(localized: "Weight")
        case .allergens: String(localized: "Allergies")
        case .constitution: String(localized: "Constitution")
        }
    }

    var symbol: String {
        switch self {
        case .name: "person.fill"
        case .birthday: "birthday.cake.fill"
        case .sex: "figure.stand"
        case .height: "ruler.fill"
        case .weight: "scalemass.fill"
        case .allergens: "allergens"
        case .constitution: "leaf.fill"
        }
    }
}

/// The profile as it is being made: empty rows wait dimmed, a row lights up
/// when the assistant fills it in, and the dosha bars grow with each answer.
struct AssistantProfileCard: View {
    @ObservedObject var draft: AssistantOnboardingProfile
    let accent: Color

    private var isImperial: Bool { GlobalState.measurementSystem == "Imperial" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your profile").font(.headline).padding(.bottom, 2)
            row(.name, draft.name)
            row(.birthday, birthdayText)
            row(.sex, sexText)
            row(.height, heightText)
            row(.weight, weightText)
            row(.allergens, allergensText)
            constitution
        }
        .padding()
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
    }

    private func row(_ field: AssistantOnboardingProfile.Field, _ value: String?) -> some View {
        let lit = draft.highlighted.contains(field)
        return HStack(spacing: 10) {
            Image(systemName: field.symbol)
                .frame(width: 24)
                .foregroundStyle(value == nil ? Color.secondary : accent)
            Text(field.title).font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.trailing)
                    .contentTransition(.numericText())
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                Text(verbatim: "—").foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(lit ? accent.opacity(0.16) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(lit ? accent.opacity(0.5) : .clear, lineWidth: 1))
        .animation(.spring(duration: 0.4), value: value)
    }

    @ViewBuilder private var constitution: some View {
        let lit = draft.highlighted.contains(.constitution)
        let shares = draft.partialShares
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: AssistantOnboardingProfile.Field.constitution.symbol)
                    .frame(width: 24)
                    .foregroundStyle(draft.answeredCount == 0 ? Color.secondary : accent)
                Text("Constitution").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if let result = draft.constitutionResult {
                    Text(result.label).font(.subheadline.weight(.semibold))
                } else {
                    Text("\(draft.answeredCount) of \(draft.answers.count)")
                        .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(draft.answeredCount)))
                }
            }
            if draft.answeredCount > 0 {
                doshaBar("Vata", shares.vata)
                doshaBar("Pitta", shares.pitta)
                doshaBar("Kapha", shares.kapha)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(lit ? accent.opacity(0.16) : .clear))
        .animation(.spring(duration: 0.5), value: draft.answeredCount)
    }

    private func doshaBar(_ name: String, _ share: Double) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption).frame(width: 44, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(accent.opacity(0.12))
                    Capsule().fill(accent).frame(width: max(0, geo.size.width * share))
                }
            }
            .frame(height: 8)
        }
        .padding(.leading, 34)
    }

    private var birthdayText: String? {
        guard let birthday = draft.birthday, let age = draft.age else { return nil }
        if draft.birthdayFromAge { return String(localized: "\(age) years") }
        return "\(birthday.formatted(date: .abbreviated, time: .omitted)) · \(String(localized: "\(age) years"))"
    }

    private var sexText: String? {
        draft.sex.map { $0 == "female" ? String(localized: "Female") : String(localized: "Male") }
    }

    private var heightText: String? {
        draft.heightCm.map { cm in
            isImperial
                ? "\(DietaryUnits.format((UnitConversion.cmToInches(cm) * 10).rounded() / 10)) in"
                : "\(DietaryUnits.format(cm)) cm"
        }
    }

    private var weightText: String? {
        draft.weightKg.map { kg in
            isImperial
                ? "\(DietaryUnits.format((UnitConversion.kgToLbs(kg) * 10).rounded() / 10)) lbs"
                : "\(DietaryUnits.format(kg)) kg"
        }
    }

    private var allergensText: String? {
        draft.allergens.map { list in
            list.isEmpty ? String(localized: "None") : list.map(\.displayName).joined(separator: ", ")
        }
    }
}

/// The last few lines of the conversation under the card.
private struct AssistantOnboardingTranscript: View {
    @ObservedObject var session: AssistantSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(session.messages.suffix(6)) { AssistantMessageRow(message: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.default, value: session.messages.count)
    }
}
