import Foundation
import SwiftUI

/// The first profile while the assistant and the person put it together. The
/// tools fill it in as the person talks; the card on screen shows each change
/// at once; nothing is saved until the person taps Create my profile.
@MainActor
final class AssistantOnboardingProfile: ObservableObject {
    enum Field: String, CaseIterable, Hashable {
        case name, birthday, sex, height, weight, allergens, constitution
    }

    @Published var name: String?
    @Published var birthday: Date?
    @Published var birthdayFromAge = false
    @Published var sex: String?
    @Published var heightCm: Double?
    @Published var weightKg: Double?
    /// nil until the person has answered; empty means no allergies.
    @Published var allergens: [Allergen]?
    @Published private(set) var answers: [AyurvedaDosha?]
    /// Fields that just changed, shown highlighted for a moment.
    @Published private(set) var highlighted: Set<Field> = []
    /// The person asked for a first day plan in the conversation.
    @Published var wantsFirstPlan = false

    var now: () -> Date = { Date() }
    var calendar: Calendar = .current

    init() {
        answers = Array(repeating: nil, count: AyurvedaConstitutionQuestion.all.count)
    }

    static let required: [Field] = [.name, .birthday, .sex, .height, .weight]

    func has(_ field: Field) -> Bool {
        switch field {
        case .name: name != nil
        case .birthday: birthday != nil
        case .sex: sex != nil
        case .height: heightCm != nil
        case .weight: weightKg != nil
        case .allergens: allergens != nil
        case .constitution: answeredCount == answers.count
        }
    }

    var missing: [Field] { Self.required.filter { !has($0) } }
    var canCreate: Bool { missing.isEmpty }
    var answeredCount: Int { answers.compactMap { $0 }.count }

    var age: Int? {
        birthday.flatMap { calendar.dateComponents([.year], from: $0, to: now()).year }
    }

    /// Answers so far as shares of vata, pitta and kapha (zeros before the first).
    var partialShares: (vata: Double, pitta: Double, kapha: Double) {
        let given = answers.compactMap { $0 }
        guard !given.isEmpty else { return (0, 0, 0) }
        let n = Double(answers.count)
        func share(_ d: AyurvedaDosha) -> Double { Double(given.filter { $0 == d }.count) / n }
        return (share(.vata), share(.pitta), share(.kapha))
    }

    var constitutionResult: AyurvedaConstitutionResult? {
        let given = answers.compactMap { $0 }
        return given.count == answers.count ? .from(answers: given) : nil
    }

    var constitutionDraft: AyurvedaConstitutionDraft? {
        guard let result = constitutionResult else { return nil }
        return AyurvedaConstitutionDraft(
            source: .questionnaire, prakriti: result.distribution,
            declaredTypeID: nil, questionnaireAnswers: answers.compactMap { $0 })
    }

    // MARK: - Tools

    func apply(_ fields: AssistantProfileFields) -> [String: Any] {
        var changed: Set<Field> = []
        if let v = fields.name, v != name { name = v; changed.insert(.name) }
        if let v = fields.birthday, v != birthday {
            birthday = v
            birthdayFromAge = fields.birthdayFromAge
            changed.insert(.birthday)
        }
        if let v = fields.sex, v != sex { sex = v; changed.insert(.sex) }
        if let v = fields.heightCm, v != heightCm { heightCm = v; changed.insert(.height) }
        if let v = fields.weightKg, v != weightKg { weightKg = v; changed.insert(.weight) }
        if let v = fields.allergens, v != allergens { allergens = v; changed.insert(.allergens) }
        flash(changed)
        return state(status: "on_screen")
    }

    func answer(question: Int, answer: AyurvedaDosha) -> [String: Any] {
        let index = question - 1
        guard answers.indices.contains(index) else { return ["error": "no question \(question)"] }
        answers[index] = answer
        flash([.constitution])
        var result = state(status: "on_screen")
        result["answered"] = answeredCount
        if let next = answers.firstIndex(where: { $0 == nil }) {
            result["next_question"] = next + 1
        } else if let done = constitutionResult {
            result["constitution"] = done.label
            if let note = done.uncertaintyNote { result["constitution_note"] = note }
        }
        return result
    }

    /// The profile as the model sees it, with what is still missing.
    func state(status: String) -> [String: Any] {
        var profile: [String: Any] = [:]
        if let name { profile["name"] = name }
        if let age { profile["age"] = age }
        if let sex { profile["sex"] = sex }
        if let heightCm { profile["height_cm"] = heightCm }
        if let weightKg { profile["weight_kg"] = weightKg }
        if let allergens { profile["allergens"] = allergens.map(\.rawValue) }
        profile["constitution_answers"] = answeredCount
        var keys = missing.map(\.toolKey)
        if allergens == nil { keys.append("allergens (optional)") }
        return ["status": status, "profile": profile, "missing": keys]
    }

    private func flash(_ fields: Set<Field>) {
        guard !fields.isEmpty else { return }
        withAnimation(.spring(duration: 0.4)) { highlighted.formUnion(fields) }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation(.easeOut(duration: 0.6)) { self?.highlighted.subtract(fields) }
        }
    }
}

private extension AssistantOnboardingProfile.Field {
    var toolKey: String {
        switch self {
        case .name: "name"
        case .birthday: "birth_date or age"
        case .sex: "sex"
        case .height: "height_cm"
        case .weight: "weight_kg"
        case .allergens: "allergens"
        case .constitution: "constitution"
        }
    }
}

/// The tools' view while the first profile is made: the profile card is the
/// only thing they can write to.
@MainActor
final class AssistantProfileOnboardingDataSource: AssistantDataSource {
    let draft: AssistantOnboardingProfile
    let profile: AssistantProfileSnapshot

    init(draft: AssistantOnboardingProfile) {
        self.draft = draft
        self.profile = AssistantProfileSnapshot(
            profileID: UUID(), age: 0, sex: "", heightCm: 0, weightKg: 0, allergens: [],
            constitutionLabel: nil, constitution: nil, priorityNutrients: [], mealNames: [])
    }

    func fillProfile(_ fields: AssistantProfileFields) -> [String: Any]? { draft.apply(fields) }
    func answerConstitution(question: Int, answer: AyurvedaDosha) -> [String: Any]? {
        draft.answer(question: question, answer: answer)
    }

    var canGeneratePlans: Bool { true }
    func searchFoods(_ query: String, limit: Int) async -> [CompactFoodItem] { [] }
    func food(id: UUID) async -> CompactFoodItem? { nil }
    func food(named name: String) async -> CompactFoodItem? { nil }
    func meals(on day: Date) async -> [AssistantMealRecord] { [] }
    func save(_ meal: AssistantMealRecord, on day: Date) async -> AssistantMealRecord? { nil }
    func constraints() -> [DietaryConstraint] { [] }
    func mergeConstraints(_ constraints: [DietaryConstraint]) {}
    func saveConstitution(answers: [AyurvedaDosha]) {
        for (i, a) in answers.enumerated() { _ = draft.answer(question: i + 1, answer: a) }
    }
    func startRecipe(named name: String) -> Bool { false }
    func startFood(named name: String) -> Bool { false }
    /// The plan is made by the app right after the profile is created.
    func startMealPlan(days: Int, notes: [String]) -> Bool {
        draft.wantsFirstPlan = true
        return true
    }
    func findPractices(_ query: String, limit: Int) -> [AssistantPracticeHit] { [] }
    func findPoses(_ query: String, limit: Int) -> [AssistantPoseHit] { [] }
}
