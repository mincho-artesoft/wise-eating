import SwiftData
import Foundation

@Model
public final class Mineral: Identifiable, Hashable, SelectableItem {
    @Attribute(.unique) public var id: UUID
    @Attribute(.unique) public var key: String
    @Attribute(.unique) public var name: String
    public var unit: String
    public var symbol: String
    public var colorHex: String

    @Relationship(deleteRule: .cascade)
    public var requirements: [Requirement] = []

    @Relationship(inverse: \Profile.persistedPriorityMinerals)
    public var profiles: [Profile] = []
    
    public init(id: String, name: String, unit: String, symbol: String, colorHex: String, requirements: [Requirement] = []) {
        let identity = SeedReferenceIDs.entity(kind: "mineral", key: id)
        guard identity.requirementIds.count == requirements.count else {
            fatalError("Requirement UUID count mismatch for mineral \(id)")
        }
        self.id = identity.id
        self.key = identity.key
        self.name = name
        self.unit = unit
        self.symbol = symbol
        self.colorHex = colorHex
        for (requirement, requirementID) in zip(
            requirements,
            identity.requirementIds
        ) {
            requirement.id = requirementID
        }
        self.requirements = requirements
    }

    // MARK: - SelectableItem Conformance
    public var displayName: String { NSLocalizedString(name, comment: "Nutrient name") }
    public var iconName: String? { nil }
    public var iconText: String? { self.symbol }
}

extension Mineral: ColorSelectableItem {
    public var displayText: String? { symbol }         // или: symbol
}
