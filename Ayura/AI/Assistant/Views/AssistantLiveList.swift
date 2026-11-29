import SwiftData
import SwiftUI

/// The live list: what the assistant is putting together for a meal, row by
/// row as the conversation goes. New foods slide in, foods taken out stay
/// struck through (with Undo) so the person sees each change, and nothing goes
/// into the diary until they tap Add to diary.
struct AssistantLiveList: View {
    let action: AssistantPendingAction
    @ObservedObject var session: AssistantSession
    @ObservedObject private var effectManager = EffectManager.shared

    private var items: [AssistantProposedItem] { action.listItems }
    private var kcal: Double { items.reduce(0) { $0 + $1.kcal } }
    private var protein: Double { items.reduce(0) { $0 + $1.proteinG } }
    private var accent: Color { effectManager.currentGlobalAccentColor }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !action.existing.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Already in your diary").font(.caption).foregroundStyle(.secondary)
                    ForEach(action.existing) { item in
                        HStack {
                            Text(item.name).font(.footnote).lineLimit(1)
                            Spacer()
                            Text("\(DietaryUnits.format(item.grams)) g").font(.footnote).monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 2)
            }

            ForEach(items) { item in
                AssistantLiveRow(item: item, isDropped: false, accent: accent,
                                 onGrams: { grams in
                                     Task { await session.updateGrams(actionID: action.id, foodID: item.foodID, grams: grams) }
                                 },
                                 onToggle: {
                                     Task { await session.drop(actionID: action.id, foodID: item.foodID) }
                                 })
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            }
            ForEach(action.dropped) { item in
                AssistantLiveRow(item: item, isDropped: true, accent: accent, onGrams: { _ in },
                                 onToggle: {
                                     Task { await session.restore(actionID: action.id, foodID: item.foodID) }
                                 })
                    .transition(.opacity)
            }

            if let report = action.report, !report.violations.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(report.violations) { v in
                        Label { Text(v.message) } icon: {
                            Image(systemName: v.isBlocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        }
                        .font(.footnote)
                        .foregroundStyle(v.isBlocking ? .red : .orange)
                    }
                }
            }

            HStack {
                Button(role: .destructive) {
                    session.discard(action.id)
                } label: {
                    Label { Text("Discard") } icon: { Image(systemName: "trash") }
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    Task { await session.confirm(action.id) }
                } label: {
                    Label {
                        if action.needsSecondConfirmation { Text("Add anyway") } else { Text("Add to diary") }
                    } icon: { Image(systemName: "checkmark") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(items.isEmpty || (action.report?.isBlocked ?? false))
            }
            .padding(.top, 4)
        }
        .padding()
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .animation(.spring(duration: 0.35), value: items)
        .animation(.spring(duration: 0.35), value: action.dropped)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(action.title).font(.headline)
                if case let .logFoods(day, _, _) = action.payload {
                    Text(day.formatted(.dateTime.weekday(.wide).day().month()))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(DietaryUnits.format(kcal.rounded())) kcal")
                    .font(.headline).monospacedDigit()
                    .contentTransition(.numericText(value: kcal))
                Text("\(DietaryUnits.format((protein * 10).rounded() / 10)) g protein")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .contentTransition(.numericText(value: protein))
            }
            .animation(.default, value: kcal)
        }
    }
}

/// One food in the live list, in the same style as a food in a meal: photo
/// inside the macro ring, name, energy, grams to edit.
private struct AssistantLiveRow: View {
    let item: AssistantProposedItem
    let isDropped: Bool
    let accent: Color
    let onGrams: (Double) -> Void
    let onToggle: () -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var food: FoodItem?
    @State private var text = ""
    @FocusState private var focused: Bool

    private let central: CGFloat = 40

    var body: some View {
        HStack(spacing: 10) {
            ring
                .frame(width: central + 16, height: central + 16)
                .opacity(isDropped ? 0.35 : 1)
                .saturation(isDropped ? 0 : 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .strikethrough(isDropped, color: .secondary)
                    if item.isNew && !isDropped {
                        Text("NEW")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(accent.opacity(0.18)))
                            .foregroundStyle(accent)
                    }
                }
                Text("\(DietaryUnits.format(item.kcal.rounded())) kcal · \(DietaryUnits.format((item.proteinG * 10).rounded() / 10)) g protein")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .strikethrough(isDropped, color: .secondary)
            }
            .foregroundStyle(isDropped ? .secondary : .primary)

            Spacer(minLength: 6)

            if isDropped {
                Text("\(DietaryUnits.format(item.grams)) g")
                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                    .strikethrough(true, color: .secondary)
                Button(action: onToggle) {
                    Image(systemName: "arrow.uturn.backward.circle.fill").font(.title3)
                }
                .accessibilityLabel(Text("Undo"))
            } else {
                TextField("g", text: $text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 58)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .focused($focused)
                    .onSubmit(commit)
                    .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                Text("g").font(.footnote).foregroundStyle(.secondary)
                Button(action: onToggle) {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text("Remove"))
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(item.isNew && !isDropped ? accent.opacity(0.10) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(item.isNew && !isDropped ? accent.opacity(0.45) : .clear, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .swipeToRemove(enabled: !isDropped, action: onToggle)
        .onAppear { text = DietaryUnits.format(item.grams) }
        .onChange(of: item.grams) { _, g in text = DietaryUnits.format(g) }
        .task(id: item.foodID) { food = Self.fetch(item.foodID, in: modelContext) }
    }

    @ViewBuilder private var ring: some View {
        let slices = macroSlices
        NutrientProportionDonutChartView(
            proportions: slices,
            centralImageUIImage: food?.foodImage(variant: "480"),
            imagePlaceholderSystemName: "fork.knife.circle.fill",
            centralContentDiameter: central,
            donutRingThickness: 4,
            canalRingThickness: 4,
            adaptiveTextColor: accent,
            ringTrackColor: accent.opacity(0.1),
            totalEnergyKcal: nil,
            totalReferenceValue: nil
        )
        .foregroundStyle(accent)
    }

    private var macroSlices: [NutrientProportionData] {
        guard let food, food.referenceWeightG > 0 else { return [] }
        let factor = item.grams / food.referenceWeightG
        var slices: [NutrientProportionData] = []
        let p = food.macro(\.protein), f = food.macro(\.fat), c = food.macro(\.carbohydrates)
        if p > 0 { slices.append(.init(name: "Protein", value: p * factor, color: MacroNutrientPalette.protein)) }
        if f > 0 { slices.append(.init(name: "Fat", value: f * factor, color: MacroNutrientPalette.fat)) }
        if c > 0 { slices.append(.init(name: "Carbs", value: c * factor, color: MacroNutrientPalette.carbohydrates)) }
        return slices.sorted { $0.value > $1.value }
    }

    private func commit() {
        guard let grams = GlobalState.double(from: text) ?? Double(text), grams != item.grams else { return }
        onGrams(grams)
    }

    private static func fetch(_ id: UUID, in context: ModelContext) -> FoodItem? {
        var descriptor = FetchDescriptor<FoodItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}

private extension View {
    /// A left swipe takes the row out of the list (the rows are not in a List,
    /// so there are no system swipe actions).
    func swipeToRemove(enabled: Bool, action: @escaping () -> Void) -> some View {
        gesture(
            DragGesture(minimumDistance: 30)
                .onEnded { value in
                    guard enabled, value.translation.width < -80, abs(value.translation.height) < 40 else { return }
                    action()
                }
        )
    }
}
