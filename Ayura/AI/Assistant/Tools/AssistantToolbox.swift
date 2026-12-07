import Foundation

/// The only things the assistant can do. Each tool is a plain function over the
/// app's data; `call(_:arguments:)` is the single entry used by both engines, so
/// the on-device model and the OpenAI model behave the same and only the brain
/// differs. Read tools answer at once; write tools return a preview and queue an
/// `AssistantPendingAction` that the person confirms.
@MainActor
final class AssistantToolbox {
    enum Tool: String, CaseIterable, Sendable {
        case searchFoods = "search_foods"
        case getDay = "get_day"
        case logFood = "log_food"
        case removeLoggedFood = "remove_logged_food"
        case dropFood = "drop_food"
        case setFoodGrams = "set_food_grams"
        case getProfile = "get_profile"
        case getDietaryConstraints = "get_dietary_constraints"
        case setDietaryConstraints = "set_dietary_constraints"
        case createRecipe = "create_recipe"
        case createFood = "create_food"
        case createMealPlan = "create_meal_plan"
        case setConstitution = "set_constitution"
        case setProfile = "set_profile"
        case setConstitutionAnswer = "set_constitution_answer"
        case findPractice = "find_practice"
        case findPose = "find_pose"

        var isWrite: Bool {
            switch self {
            // Recipes, foods and plans are drafts in the Generate tab: they start at once.
            case .logFood, .removeLoggedFood, .setDietaryConstraints, .setConstitution: true
            default: false
            }
        }
    }

    let data: AssistantDataSource
    private(set) var pending: [AssistantPendingAction] = []
    private(set) var lastUndo: AssistantUndo?
    var chooseGenerationSource: (() async -> GenerationSource?)?
    var now: () -> Date = { Date() }
    var calendar: Calendar = .current

    init(data: AssistantDataSource) {
        self.data = data
    }

    // MARK: - Entry point

    /// Runs a tool with JSON arguments and returns a JSON string for the model.
    /// Unknown tools and bad arguments come back as `{"error": …}`, never a throw.
    func call(_ name: String, arguments: String) async -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        guard let tool = Tool(rawValue: name) else {
            return Self.json(["error": "unknown tool \(name)"])
        }
        let result: [String: Any]
        switch tool {
        case .searchFoods: result = await searchFoods(args)
        case .getDay: result = await getDay(args)
        case .logFood: result = await logFood(args)
        case .removeLoggedFood: result = await removeLoggedFood(args)
        case .dropFood: result = await dropFood(args)
        case .setFoodGrams: result = await setFoodGrams(args)
        case .getProfile: result = getProfile()
        case .getDietaryConstraints: result = ["constraints": data.constraints().map(Self.constraintJSON)]
        case .setDietaryConstraints: result = setDietaryConstraints(args)
        case .createRecipe, .createFood, .createMealPlan:
            let source: GenerationSource
            if let chooseGenerationSource {
                guard let chosen = await chooseGenerationSource(), !Task.isCancelled else {
                    return Self.json(["status": "cancelled", "note": "The person cancelled generation. Stop here."])
                }
                source = chosen
            } else {
                // Onboarding records a plan request. Its picker appears when the profile is saved.
                guard !(data is AssistantLiveDataSource) else { return Self.json(["status": "cancelled"]) }
                source = .onDevice
            }
            result = GenerationSource.$current.withValue(source) {
                if tool == .createMealPlan { return createMealPlan(args) }
                return createNamed(args, kind: tool == .createRecipe ? .recipe : .food)
            }
        case .setConstitution: result = setConstitution(args)
        case .setProfile: result = setProfile(args)
        case .setConstitutionAnswer: result = setConstitutionAnswer(args)
        case .findPractice: result = findPractice(args)
        case .findPose: result = findPose(args)
        }
        return Self.json(result)
    }

    // MARK: - Read tools

    func searchFoods(_ args: [String: Any]) async -> [String: Any] {
        let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ["error": "query is required"] }
        let limit = min(max(Self.int(args["limit"]) ?? 8, 1), 20)
        let filters = args["filters"] as? [String: Any] ?? [:]
        let excludeAllergens = filters["exclude_allergens"] as? Bool ?? true
        let maxPer100 = (filters["max_per_100g"] as? [String: Any] ?? [:])
            .compactMapValues(Self.double)

        let found = await data.searchFoods(query, limit: limit * 3)
        let constraints = data.constraints()
        var rows: [[String: Any]] = []
        for food in found where food.isEdible {
            let allergyHit = allergenHit(food)
            if excludeAllergens, allergyHit != nil { continue }
            let per100 = food.per100g
            let tooHigh = maxPer100.contains { key, limit in
                NutrientType(rawValue: key).map { (per100[$0] ?? 0) > limit } ?? false
            }
            if tooHigh { continue }
            var row = Self.foodJSON(food)
            if let allergyHit { row["allergy"] = allergyHit }
            if let rule = constraints.first(where: { $0.kind == .excludeFood && DietaryConstraintChecker.matches(foodName: food.name, term: $0.foodTerm ?? "") }) {
                row["avoided"] = rule.summary
            }
            rows.append(row)
            if rows.count >= limit { break }
        }
        return ["query": query, "results": rows]
    }

    func getDay(_ args: [String: Any]) async -> [String: Any] {
        let day = parseDay(args["date"])
        let meals = await data.meals(on: day)
        var allFoods: [CheckedFood] = []
        var mealRows: [[String: Any]] = []
        for meal in meals {
            var itemRows: [[String: Any]] = []
            for item in meal.items {
                let food = await data.food(named: item.name)
                if let food { allFoods.append(food.checked(grams: item.grams, meal: meal.name)) }
                itemRows.append([
                    "name": item.name,
                    "grams": Self.round(item.grams),
                    "kcal": Self.round(food.map { ($0.per100g[.energy] ?? 0) * item.grams / 100 } ?? 0),
                    "protein_g": Self.round(food.map { ($0.per100g[.protein] ?? 0) * item.grams / 100 } ?? 0),
                ])
            }
            mealRows.append(["meal": meal.name, "items": itemRows])
        }
        let report = DietaryConstraintChecker.check(
            foods: allFoods, constraints: data.constraints(),
            allergens: data.profile.allergens, isCompleteDay: false)
        return [
            "date": Self.dayString(day, calendar: calendar),
            "meals": mealRows,
            "totals": Self.totalsJSON(report.totals),
            "warnings": report.violations.map(\.message),
        ]
    }

    func getProfile() -> [String: Any] {
        let p = data.profile
        var row: [String: Any] = [
            "age": p.age,
            "sex": p.sex,
            "height_cm": Self.round(p.heightCm),
            "weight_kg": Self.round(p.weightKg),
            "allergens": p.allergens.map(\.rawValue),
            "meals": p.mealNames,
            "priority_nutrients": p.priorityNutrients,
            "dietary_constraints": data.constraints().map(\.summary),
        ]
        if let label = p.constitutionLabel { row["constitution"] = label }
        if let d = p.constitution {
            row["constitution_distribution"] = ["vata": Self.round(d.vata), "pitta": Self.round(d.pitta), "kapha": Self.round(d.kapha)]
        }
        return row
    }

    func findPractice(_ args: [String: Any]) -> [String: Any] {
        let query = args["query"] as? String ?? ""
        let rows = data.findPractices(query, limit: min(Self.int(args["limit"]) ?? 5, 10)).map {
            ["id": $0.id.uuidString, "title": $0.title, "kind": $0.kind, "minutes": $0.minutes, "goals": $0.goals, "dosha": $0.dosha] as [String: Any]
        }
        return ["results": rows]
    }

    func findPose(_ args: [String: Any]) -> [String: Any] {
        let query = args["query"] as? String ?? ""
        let rows = data.findPoses(query, limit: min(Self.int(args["limit"]) ?? 5, 10)).map {
            var r: [String: Any] = ["id": $0.id.uuidString, "name": $0.name, "contraindications": $0.contraindications]
            if let s = $0.sanskrit { r["sanskrit"] = s }
            if let l = $0.level { r["level"] = l }
            return r
        }
        return ["results": rows]
    }

    // MARK: - Write tools (previews)

    /// Adds foods to the live list of a meal (or changes their grams). The
    /// list grows during the conversation; nothing is written until the person
    /// taps Add to diary.
    func logFood(_ args: [String: Any]) async -> [String: Any] {
        var rawItems = args["items"] as? [[String: Any]] ?? []
        if rawItems.isEmpty, args["food_id"] != nil {
            rawItems = [["food_id": args["food_id"] as Any, "grams": args["grams"] as Any]]
        }
        guard !rawItems.isEmpty else { return ["error": "items are required"] }
        let day = parseDay(args["date"])
        let meals = await data.meals(on: day)
        guard let mealName = resolveMeal(args["meal"] as? String, in: meals, day: day) else {
            return ["error": "no meal found; meals are \(meals.map(\.name))"]
        }

        var incoming: [AssistantProposedItem] = []
        for raw in rawItems {
            guard let idString = raw["food_id"] as? String, let id = UUID(uuidString: idString),
                  let food = await data.food(id: id) else {
                return ["error": "unknown food_id \(raw["food_id"] ?? ""); call search_foods first"]
            }
            guard let grams = Self.double(raw["grams"]), grams > 0, grams <= 3000 else {
                return ["error": "grams must be between 1 and 3000 for \(food.name)"]
            }
            incoming.append(Self.item(food, grams: grams))
        }

        let index = draftIndex(day: day, meal: mealName)
        var items = index.map { draftItems(pending[$0]) } ?? []
        var dropped = index.map { pending[$0].dropped } ?? []
        for item in incoming {
            dropped.removeAll { $0.foodID == item.foodID }
            if let i = items.firstIndex(where: { $0.foodID == item.foodID }) {
                items[i] = item
            } else {
                items.append(item)
            }
        }

        let report = await checkLog(day: day, meal: mealName, items: items)
        if report.isBlocked {
            return [
                "status": "blocked",
                "reasons": report.violations.filter(\.isBlocking).map(\.message),
                "note": "Nothing was added to the list. Tell the person why in one sentence.",
            ]
        }

        let action: AssistantPendingAction
        if let index {
            pending[index].payload = .logFoods(day: day, meal: mealName, items: items)
            pending[index].dropped = dropped
            pending[index].report = report
            pending[index].lines = Self.lines(items)
            action = pending[index]
        } else {
            var made = AssistantPendingAction(
                payload: .logFoods(day: day, meal: mealName, items: items),
                title: String(localized: "Add to \(mealName)"),
                lines: Self.lines(items),
                report: report)
            made.existing = await existingItems(of: meals.first { $0.name == mealName })
            pending.append(made)
            action = made
        }
        return draftResult(action, note: "Shown to the person as a live list. They can remove or change foods; they add it to the diary with one tap. Do not say it is logged.")
    }

    /// Takes a food out of the live list; it stays struck through so the
    /// person sees what changed and can bring it back.
    func dropFood(_ args: [String: Any]) async -> [String: Any] {
        guard let (index, foodID) = draftFood(args) else {
            return ["error": "that food is not in the list", "list": pending.flatMap { draftItems($0).map(\.name) }]
        }
        await drop(actionID: pending[index].id, foodID: foodID)
        guard let action = pending.first(where: { $0.id == pending[index].id }) else { return ["status": "dropped"] }
        return draftResult(action, note: "The food is struck through in the list.")
    }

    /// Changes the grams of a food in the live list.
    func setFoodGrams(_ args: [String: Any]) async -> [String: Any] {
        guard let grams = Self.double(args["grams"]), grams > 0, grams <= 3000 else {
            return ["error": "grams must be between 1 and 3000"]
        }
        guard let (index, foodID) = draftFood(args) else {
            return ["error": "that food is not in the list", "list": pending.flatMap { draftItems($0).map(\.name) }]
        }
        let id = pending[index].id
        await updateGrams(actionID: id, foodID: foodID, grams: grams)
        guard let action = pending.first(where: { $0.id == id }) else { return ["status": "changed"] }
        return draftResult(action, note: "The grams are changed in the list.")
    }

    // MARK: Live list helpers

    private static func item(_ food: CompactFoodItem, grams: Double) -> AssistantProposedItem {
        let per100 = food.per100g
        return .init(foodID: food.id, name: food.name, grams: grams,
                     kcal: (per100[.energy] ?? 0) * grams / 100,
                     proteinG: (per100[.protein] ?? 0) * grams / 100)
    }

    private static func lines(_ items: [AssistantProposedItem]) -> [String] {
        items.map { String(localized: "\($0.name) – \(DietaryUnits.format($0.grams)) g") }
    }

    private func draftItems(_ action: AssistantPendingAction) -> [AssistantProposedItem] {
        if case let .logFoods(_, _, items) = action.payload { return items }
        return []
    }

    private func draftIndex(day: Date, meal: String) -> Int? {
        pending.firstIndex {
            if case let .logFoods(d, m, _) = $0.payload { return d == day && m == meal }
            return false
        }
    }

    /// The newest list holding the food named by food_id or food_name.
    private func draftFood(_ args: [String: Any]) -> (Int, UUID)? {
        let id = (args["food_id"] as? String).flatMap(UUID.init(uuidString:))
        let name = (args["food_name"] as? String ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        for index in pending.indices.reversed() {
            let items = draftItems(pending[index])
            if let id, items.contains(where: { $0.foodID == id }) { return (index, id) }
            guard !name.isEmpty else { continue }
            if let hit = items.first(where: { $0.name.lowercased() == name })
                ?? items.first(where: { $0.name.lowercased().contains(name) || name.contains($0.name.lowercased()) }) {
                return (index, hit.foodID)
            }
        }
        return nil
    }

    private func existingItems(of meal: AssistantMealRecord?) async -> [AssistantProposedItem] {
        guard let meal else { return [] }
        var out: [AssistantProposedItem] = []
        for entry in meal.items {
            if let food = await data.food(named: entry.name) {
                var item = Self.item(food, grams: entry.grams)
                item.isNew = false
                out.append(item)
            }
        }
        return out
    }

    private func draftResult(_ action: AssistantPendingAction, note: String) -> [String: Any] {
        guard case let .logFoods(day, meal, items) = action.payload else { return ["status": "changed"] }
        return [
            "status": "in_list",
            "action_id": action.id.uuidString,
            "meal": meal,
            "date": Self.dayString(day, calendar: calendar),
            "items": items.map { ["food_id": $0.foodID.uuidString, "name": $0.name, "grams": Self.round($0.grams), "kcal": Self.round($0.kcal)] },
            "removed": action.dropped.map(\.name),
            "warnings": action.report?.violations.map(\.message) ?? [],
            "note": note,
        ]
    }

    func removeLoggedFood(_ args: [String: Any]) async -> [String: Any] {
        // "Not the bread" while the bread is only in the live list: strike it there.
        if draftFood(args) != nil { return await dropFood(args) }
        let day = parseDay(args["date"])
        let meals = await data.meals(on: day)
        guard let mealName = resolveMeal(args["meal"] as? String, in: meals, day: day),
              let meal = meals.first(where: { $0.name == mealName }) else {
            return ["error": "meal not found"]
        }
        let wanted = (args["food_name"] as? String ?? "").lowercased()
        var name: String?
        if let idString = args["food_id"] as? String, let id = UUID(uuidString: idString), let food = await data.food(id: id) {
            name = meal.items.first { $0.name == food.name }?.name
        }
        if name == nil, !wanted.isEmpty {
            name = meal.items.first { $0.name.lowercased() == wanted }?.name
                ?? meal.items.first { $0.name.lowercased().contains(wanted) }?.name
        }
        guard let foodName = name else {
            return ["error": "that food is not logged in \(mealName)", "logged": meal.items.map(\.name)]
        }
        let action = AssistantPendingAction(
            payload: .removeFood(day: day, meal: mealName, foodName: foodName),
            title: String(localized: "Remove from \(mealName)"),
            lines: [foodName])
        enqueue(action)
        return ["status": "needs_confirmation", "action_id": action.id.uuidString, "meal": mealName, "food": foodName]
    }

    func setDietaryConstraints(_ args: [String: Any]) -> [String: Any] {
        let raw = args["constraints"] as? [[String: Any]] ?? []
        let parsed = raw.compactMap(Self.parseConstraint)
        guard !parsed.isEmpty else {
            return ["error": "no valid constraints; each needs kind and either nutrient+amount+unit or food"]
        }
        let action = AssistantPendingAction(
            payload: .constraints(parsed),
            title: String(localized: "Save food preferences"),
            lines: parsed.map { c in
                c.source == .selfReported ? c.summary : "\(c.summary) (\(c.source.displayName))"
            })
        enqueue(action)
        return [
            "status": "needs_confirmation",
            "action_id": action.id.uuidString,
            "constraints": parsed.map(Self.constraintJSON),
            "note": "These are the person's own constraints; the app records them, it does not judge them medically.",
        ]
    }

    private enum NamedKind { case recipe, food }

    private func createNamed(_ args: [String: Any], kind: NamedKind) -> [String: Any] {
        guard data.canGeneratePlans else {
            return ["error": "The app's own generator needs Apple Intelligence, which this device does not have."]
        }
        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120 else { return ["error": "name is required"] }
        // Generating only makes a draft in the Generate tab (nothing is written
        // to the person's day), so it starts at once without a confirmation.
        let ok = kind == .recipe ? data.startRecipe(named: name) : data.startFood(named: name)
        guard ok else { return ["error": kind == .recipe ? "The recipe could not be started." : "The food could not be started."] }
        return ["status": "started", "name": name,
                "note": "It is being generated now and will appear in the app's Generate tab. Tell the person; do not ask them to confirm."]
    }

    func createMealPlan(_ args: [String: Any]) -> [String: Any] {
        guard data.canGeneratePlans else {
            return ["error": "The app's own plan generator needs Apple Intelligence, which this device does not have. Build the plan instead: for each day and meal, search_foods and propose it with log_food and that date."]
        }
        let days = min(max(Self.int(args["days"]) ?? 1, 1), 7)
        var notes = (args["notes"] as? [String] ?? []).map { String($0.prefix(200)) }
        if let note = args["note"] as? String, !note.isEmpty { notes.append(String(note.prefix(200))) }
        // The app's own generator gets the stored constraints as prompts too.
        notes.append(contentsOf: data.constraints().map(\.summary))
        // A plan is a draft in the Generate tab until the person applies it
        // there, so it starts at once without a confirmation.
        guard data.startMealPlan(days: days, notes: notes) else {
            return ["error": "The plan could not be started. The person may need to add meals to their profile first."]
        }
        return ["status": "started", "days": days,
                "note": "The plan is being generated now in the app's Generate tab and checked against the constraints. Tell the person; do not ask them to confirm."]
    }

    func setConstitution(_ args: [String: Any]) -> [String: Any] {
        let raw = args["answers"] as? [String] ?? []
        let answers = raw.compactMap { AyurvedaDosha(rawValue: $0.lowercased()) }
        let count = AyurvedaConstitutionQuestion.all.count
        guard raw.count == count, answers.count == count else {
            return ["error": "answers must be \(count) values, one of vata/pitta/kapha per question in order"]
        }
        let result = AyurvedaConstitutionResult.from(answers: answers)
        let action = AssistantPendingAction(
            payload: .constitution(answers: answers),
            title: String(localized: "Save your constitution"),
            lines: [result.label] + (result.uncertaintyNote.map { [$0] } ?? []))
        enqueue(action)
        return ["status": "needs_confirmation", "action_id": action.id.uuidString, "result": result.label]
    }

    /// Onboarding: what the person said goes straight onto the profile card;
    /// the profile itself is made when they tap Create my profile.
    func setProfile(_ args: [String: Any]) -> [String: Any] {
        var fields = AssistantProfileFields()
        if let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            fields.name = String(name.prefix(60))
        }
        if let text = args["birth_date"] as? String, let date = Self.birthDate(text, calendar: calendar), date < now() {
            fields.birthday = date
        } else if let age = Self.int(args["age"]), (1...120).contains(age) {
            fields.birthday = calendar.date(byAdding: .year, value: -age, to: calendar.startOfDay(for: now()))
            fields.birthdayFromAge = true
        }
        if let sex = (args["sex"] as? String)?.lowercased(), ["male", "female"].contains(sex) {
            fields.sex = sex
        }
        if let h = Self.double(args["height_cm"]), (50...250).contains(h) { fields.heightCm = (h * 10).rounded() / 10 }
        if let w = Self.double(args["weight_kg"]), (10...300).contains(w) { fields.weightKg = (w * 10).rounded() / 10 }
        if let list = args["allergens"] as? [String] {
            fields.allergens = list.compactMap { raw in
                Allergen(rawValue: raw) ?? Allergen.allCases.first { $0.rawValue.lowercased() == raw.lowercased() }
            }
        }
        guard let state = data.fillProfile(fields) else {
            return ["error": "set_profile is only available while the first profile is made"]
        }
        return state
    }

    func setConstitutionAnswer(_ args: [String: Any]) -> [String: Any] {
        let count = AyurvedaConstitutionQuestion.all.count
        guard let question = Self.int(args["question"]), (1...count).contains(question),
              let answer = (args["answer"] as? String).flatMap({ AyurvedaDosha(rawValue: $0.lowercased()) }) else {
            return ["error": "question must be 1...\(count) and answer one of vata/pitta/kapha"]
        }
        guard let state = data.answerConstitution(question: question, answer: answer) else {
            return ["error": "set_constitution_answer is only available while the first profile is made"]
        }
        return state
    }

    static func birthDate(_ text: String, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    // MARK: - Confirm, discard, undo

    private func enqueue(_ action: AssistantPendingAction) {
        pending.append(action)
    }

    /// A new turn began: what was added so far is no longer new.
    func settleList() {
        for i in pending.indices {
            guard case let .logFoods(day, meal, items) = pending[i].payload, items.contains(where: \.isNew) else { continue }
            pending[i].payload = .logFoods(day: day, meal: meal, items: items.map { var x = $0; x.isNew = false; return x })
        }
    }

    /// The person (or the assistant) takes a food out of the list.
    func drop(actionID: UUID, foodID: UUID) async {
        guard let index = pending.firstIndex(where: { $0.id == actionID }),
              case let .logFoods(day, meal, items) = pending[index].payload,
              let i = items.firstIndex(where: { $0.foodID == foodID }) else { return }
        var kept = items
        var gone = kept.remove(at: i)
        gone.isNew = false
        pending[index].dropped.removeAll { $0.foodID == foodID }
        pending[index].dropped.append(gone)
        pending[index].payload = .logFoods(day: day, meal: meal, items: kept)
        pending[index].lines = Self.lines(kept)
        pending[index].report = await checkLog(day: day, meal: meal, items: kept)
        screenNotes.append("removed \(gone.name) from the \(meal) list")
    }

    /// Brings a struck-through food back into the list.
    func restore(actionID: UUID, foodID: UUID) async {
        guard let index = pending.firstIndex(where: { $0.id == actionID }),
              case let .logFoods(day, meal, items) = pending[index].payload,
              let i = pending[index].dropped.firstIndex(where: { $0.foodID == foodID }) else { return }
        let back = pending[index].dropped.remove(at: i)
        let kept = items + [back]
        pending[index].payload = .logFoods(day: day, meal: meal, items: kept)
        pending[index].lines = Self.lines(kept)
        pending[index].report = await checkLog(day: day, meal: meal, items: kept)
        screenNotes.append("put \(back.name) back into the \(meal) list")
    }

    /// What the person changed on screen since the model last heard about it.
    private(set) var screenNotes: [String] = []

    func takeScreenNotes() -> String? {
        guard !screenNotes.isEmpty else { return nil }
        defer { screenNotes.removeAll() }
        return "(App: on screen the person " + screenNotes.joined(separator: "; ") + ".)"
    }

    /// The person changed the grams on the card (0 removes the food); the
    /// check runs again on the new amounts.
    func updateGrams(actionID: UUID, foodID: UUID, grams: Double) async {
        guard let index = pending.firstIndex(where: { $0.id == actionID }),
              case let .logFoods(day, meal, items) = pending[index].payload,
              let i = items.firstIndex(where: { $0.foodID == foodID }) else { return }
        if grams <= 0 {
            await drop(actionID: actionID, foodID: foodID)
            return
        }
        var updated = items
        if let food = await data.food(id: foodID) {
            let g = min(grams, 3000)
            updated[i].grams = g
            updated[i].kcal = (food.per100g[.energy] ?? 0) * g / 100
            updated[i].proteinG = (food.per100g[.protein] ?? 0) * g / 100
        }
        let report = await checkLog(day: day, meal: meal, items: updated)
        pending[index].payload = .logFoods(day: day, meal: meal, items: updated)
        pending[index].lines = updated.map { String(localized: "\($0.name) – \(DietaryUnits.format($0.grams)) g") }
        pending[index].report = report
    }

    /// The whole day as it would be, checked against constraints and allergies.
    func checkLog(day: Date, meal: String, items: [AssistantProposedItem]) async -> ConstraintReport {
        var foods: [CheckedFood] = []
        for record in await data.meals(on: day) {
            for item in record.items {
                if let f = await data.food(named: item.name) { foods.append(f.checked(grams: item.grams, meal: record.name)) }
            }
        }
        for item in items {
            if let f = await data.food(id: item.foodID) { foods.append(f.checked(grams: item.grams, meal: meal)) }
        }
        return DietaryConstraintChecker.check(
            foods: foods, constraints: data.constraints(),
            allergens: data.profile.allergens, isCompleteDay: false)
    }

    /// The person unticked one extracted constraint before saving.
    func removeConstraint(actionID: UUID, constraintID: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == actionID }),
              case let .constraints(list) = pending[index].payload else { return }
        let kept = list.filter { $0.id != constraintID }
        if kept.isEmpty { pending.remove(at: index); return }
        pending[index].payload = .constraints(kept)
        pending[index].lines = kept.map { c in c.source == .selfReported ? c.summary : "\(c.summary) (\(c.source.displayName))" }
    }

    func discard(_ id: UUID) {
        pending.removeAll { $0.id == id }
    }

    func discardAll() {
        pending.removeAll()
    }

    /// Applies a confirmed action. Only actions the app itself queued can be applied.
    func confirm(_ id: UUID) async -> AssistantApplyResult? {
        guard let action = pending.first(where: { $0.id == id }) else { return nil }
        pending.removeAll { $0.id == id }
        switch action.payload {
        case let .logFoods(day, mealName, items):
            guard !items.isEmpty else {
                return .init(message: String(localized: "Nothing was added: the list is empty."), undo: nil)
            }
            let meals = await data.meals(on: day)
            guard var meal = meals.first(where: { $0.name == mealName }) else {
                return .init(message: String(localized: "That meal is no longer in your day."), undo: nil)
            }
            let before = meal
            for item in items {
                if let i = meal.items.firstIndex(where: { $0.name == item.name }) {
                    meal.items[i].grams += item.grams
                } else {
                    meal.items.append(.init(name: item.name, grams: item.grams))
                }
            }
            guard let saved = await data.save(meal, on: day) else {
                return .init(message: String(localized: "The meal could not be saved. Check calendar access in Settings."), undo: nil)
            }
            var restorable = before
            restorable.eventID = saved.eventID
            let undo = AssistantUndo(day: day, before: restorable, message: String(localized: "Added to \(mealName)."))
            lastUndo = undo
            return .init(message: undo.message, undo: undo)

        case let .removeFood(day, mealName, foodName):
            let meals = await data.meals(on: day)
            guard var meal = meals.first(where: { $0.name == mealName }) else {
                return .init(message: String(localized: "That meal is no longer in your day."), undo: nil)
            }
            let before = meal
            meal.items.removeAll { $0.name == foodName }
            _ = await data.save(meal, on: day)
            let undo = AssistantUndo(day: day, before: before, message: String(localized: "Removed from \(mealName)."))
            lastUndo = undo
            return .init(message: undo.message, undo: undo)

        case let .constraints(list):
            data.mergeConstraints(list)
            return .init(message: String(localized: "Saved."), undo: nil)

        case let .constitution(answers):
            data.saveConstitution(answers: answers)
            return .init(message: String(localized: "Your constitution is saved."), undo: nil)

        case let .recipe(name):
            let ok = data.startRecipe(named: name)
            return .init(message: ok ? String(localized: "Creating \(name). It will appear in the Generate tab.")
                                     : String(localized: "The recipe could not be started."), undo: nil)

        case let .food(name):
            let ok = data.startFood(named: name)
            return .init(message: ok ? String(localized: "Creating \(name). It will appear in the Generate tab.")
                                     : String(localized: "The food could not be started."), undo: nil)

        case let .mealPlan(days, notes):
            let ok = data.startMealPlan(days: days, notes: notes)
            return .init(message: ok ? String(localized: "Your plan is being made. It will appear in the Generate tab.")
                                     : String(localized: "The plan could not be started."), undo: nil)
        }
    }

    /// Puts the meal back exactly as it was before the last confirmed log.
    func undo(_ undo: AssistantUndo) async -> Bool {
        let ok = await data.save(undo.before, on: undo.day) != nil
        if ok, lastUndo == undo { lastUndo = nil }
        return ok
    }

    // MARK: - Allergy

    private func allergenHit(_ food: CompactFoodItem) -> String? {
        let expanded = Allergen.expanded(from: Set(data.profile.allergens))
        return expanded.sorted { $0.rawValue < $1.rawValue }
            .first { food.contains(allergen: $0.rawValue) }?.displayName
    }

    // MARK: - Days and meals

    /// "today", "yesterday", "tomorrow" or "YYYY-MM-DD"; anything else is today.
    func parseDay(_ value: Any?) -> Date {
        let today = calendar.startOfDay(for: now())
        guard let text = (value as? String)?.lowercased().trimmingCharacters(in: .whitespaces), !text.isEmpty else { return today }
        switch text {
        case "today": return today
        case "yesterday": return calendar.date(byAdding: .day, value: -1, to: today) ?? today
        case "tomorrow": return calendar.date(byAdding: .day, value: 1, to: today) ?? today
        default:
            let f = DateFormatter()
            f.calendar = Calendar(identifier: .gregorian)
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = calendar.timeZone
            f.dateFormat = "yyyy-MM-dd"
            guard let d = f.date(from: text) else { return today }
            // Logging is for recent days only.
            let distance = abs(calendar.dateComponents([.day], from: today, to: d).day ?? 0)
            return distance <= 31 ? calendar.startOfDay(for: d) : today
        }
    }

    /// Finds the profile meal the person means: its own name, a common word for
    /// it in English or Bulgarian, or the meal closest to now.
    func resolveMeal(_ requested: String?, in meals: [AssistantMealRecord], day: Date) -> String? {
        guard !meals.isEmpty else { return nil }
        let ordered = meals.sorted { $0.start < $1.start }
        let text = (requested ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        if !text.isEmpty {
            if let exact = ordered.first(where: { $0.name.lowercased() == text }) { return exact.name }
            if let localized = ordered.first(where: {
                String(localized: String.LocalizationValue($0.name)).lowercased() == text
            }) { return localized.name }
            if let named = ordered.first(where: { $0.name.lowercased().contains(text) || text.contains($0.name.lowercased()) }) {
                return named.name
            }
            let breakfast = ["breakfast", "закуска", "morning", "сутрин"]
            let lunch = ["lunch", "обяд", "noon", "midday"]
            let dinner = ["dinner", "supper", "вечеря", "evening", "вечер"]
            if breakfast.contains(where: { text.contains($0) }) { return ordered.first?.name }
            if dinner.contains(where: { text.contains($0) }) { return ordered.last?.name }
            if lunch.contains(where: { text.contains($0) }) { return closest(to: 13, in: ordered, day: day)?.name }
        }
        let hour = calendar.isDate(day, inSameDayAs: now())
            ? Double(calendar.component(.hour, from: now())) + Double(calendar.component(.minute, from: now())) / 60
            : 13
        return closest(to: hour, in: ordered, day: day)?.name
    }

    private func closest(to hour: Double, in meals: [AssistantMealRecord], day: Date) -> AssistantMealRecord? {
        meals.min { a, b in
            abs(hourOf(a.start) - hour) < abs(hourOf(b.start) - hour)
        }
    }

    private func hourOf(_ date: Date) -> Double {
        Double(calendar.component(.hour, from: date)) + Double(calendar.component(.minute, from: date)) / 60
    }

    // MARK: - JSON helpers

    static func parseConstraint(_ raw: [String: Any]) -> DietaryConstraint? {
        guard let kindText = raw["kind"] as? String else { return nil }
        let kind: DietaryConstraint.Kind
        switch kindText {
        case "nutrient_max", "nutrientMax", "max", "limit": kind = .nutrientMax
        case "nutrient_min", "nutrientMin", "min", "target": kind = .nutrientMin
        case "exclude_food", "excludeFood", "exclude": kind = .excludeFood
        case "prefer_food", "preferFood", "prefer": kind = .preferFood
        default: return nil
        }
        let sourceText = (raw["source"] as? String ?? "self").lowercased()
        let source: DietaryConstraint.Source = switch sourceText {
        case "doctor": .doctor
        case "prescription": .prescription
        case "lab_report", "labreport", "lab": .labReport
        default: .selfReported
        }
        let period: DietaryConstraint.Period = (raw["period"] as? String) == "meal" ? .meal : .day
        let note = (raw["note"] as? String).map { String($0.prefix(300)) }
        let c = DietaryConstraint(
            kind: kind,
            nutrient: raw["nutrient"] as? String,
            amount: double(raw["amount"]),
            unit: (raw["unit"] as? String).map(DietaryUnits.normalized),
            period: period,
            foodTerm: (raw["food"] as? String).map { String($0.prefix(60)) },
            source: source,
            note: note)
        return c.isValid ? c : nil
    }

    static func constraintJSON(_ c: DietaryConstraint) -> [String: Any] {
        var r: [String: Any] = ["id": c.id.uuidString, "kind": c.kind.rawValue, "period": c.period.rawValue,
                                "source": c.source.rawValue, "summary": c.summary]
        if let n = c.nutrient { r["nutrient"] = n }
        if let a = c.amount { r["amount"] = a }
        if let u = c.unit { r["unit"] = u }
        if let f = c.foodTerm { r["food"] = f }
        if let n = c.note { r["note"] = n }
        return r
    }

    static func foodJSON(_ food: CompactFoodItem) -> [String: Any] {
        let p = food.per100g
        var row: [String: Any] = [
            "food_id": food.id.uuidString,
            "name": food.displayNameForAssistant,
            "per_100g": [
                "kcal": round(p[.energy] ?? 0),
                "protein_g": round(p[.protein] ?? 0),
                "fat_g": round(p[.totalFat] ?? 0),
                "carbs_g": round(p[.carbs] ?? 0),
                "fiber_g": round(p[.fiber] ?? 0),
                "sugar_g": round(p[.totalSugar] ?? 0),
                "sodium_mg": round(p[.sodium] ?? 0),
            ],
        ]
        if food.isRecipe { row["recipe"] = true }
        if let a = food.ayurvedaMetadata {
            var ay: [String: Any] = ["vata": a.doshaVata, "pitta": a.doshaPitta, "kapha": a.doshaKapha, "rasa": a.rasa]
            if let v = a.virya { ay["virya"] = v }
            if a.isInferred { ay["estimated"] = true }
            row["ayurveda"] = ay
        }
        return row
    }

    static func totalsJSON(_ totals: [NutrientType: Double]) -> [String: Any] {
        [
            "kcal": round(totals[.energy] ?? 0),
            "protein_g": round(totals[.protein] ?? 0),
            "fat_g": round(totals[.totalFat] ?? 0),
            "carbs_g": round(totals[.carbs] ?? 0),
            "fiber_g": round(totals[.fiber] ?? 0),
            "sodium_mg": round(totals[.sodium] ?? 0),
        ]
    }

    static func dayString(_ day: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func round(_ v: Double) -> Double { (v * 10).rounded() / 10 }

    static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d) }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func double(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s.replacingOccurrences(of: ",", with: ".")) }
        return nil
    }

    static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return "{\"error\":\"internal\"}" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension CompactFoodItem {
    /// The localized name when the app shows localized food names, else the catalogue name.
    var displayNameForAssistant: String {
        FoodNameLocalizer.active?.localizedName(name) ?? name
    }
}
