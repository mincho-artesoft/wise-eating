import StoreKit
import SwiftUI

/// Product ids for AI credits, prepared for App Store Connect (not created
/// there yet). The server's catalogue (server/assistant-backend/src/config.ts)
/// lists the same ids and the credits each grants.
enum AssistantCreditProductID {
    /// Consumable packs.
    static let small = "ayurveda.asana.yoga.credits.small"
    static let large = "ayurveda.asana.yoga.credits.large"
    static let packs = [small, large]
    /// All paid subscription plans include AI credits each period (server side).
    static let subscriptionsWithCredits = SubscriptionProductID.all
}

/// Buys credit packs and reports every credit-bearing transaction to our
/// backend, which verifies it with Apple and adds the credits once.
@MainActor
final class AssistantCreditsStore: ObservableObject {
    static let shared = AssistantCreditsStore()

    @Published private(set) var packs: [Product] = []
    @Published private(set) var isBuying = false
    @Published var message: String?

    func load() async {
        guard packs.isEmpty else { return }
        packs = ((try? await Product.products(for: AssistantCreditProductID.packs)) ?? [])
            .sorted { $0.price < $1.price }
    }

    func buy(_ product: Product) async {
        isBuying = true
        defer { isBuying = false }
        do {
            let backend = AssistantBackendClient.shared
            try await backend.ensureRegistered()
            var options: Set<Product.PurchaseOption> = []
            if let token = backend.appAccountToken { options.insert(.appAccountToken(token)) }
            switch try await product.purchase(options: options) {
            case let .success(verification):
                guard case let .verified(transaction) = verification else {
                    message = String(localized: "The purchase could not be verified.")
                    return
                }
                // Credits are added on our server; only then is the purchase finished,
                // so an interrupted report is retried from Transaction.updates.
                try await backend.recordTransaction(verification.jwsRepresentation)
                await transaction.finish()
                message = String(localized: "Credits added.")
            case .pending:
                message = String(localized: "The purchase is waiting for approval.")
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            message = error.localizedDescription
        }
    }

    /// Called by `SubscriptionManager` for every transaction update before it is
    /// finished. Returns false when a credit pack could not be reported yet, so
    /// the transaction stays unfinished and comes back later.
    static func report(productID: String, jws: String) async -> Bool {
        let isPack = AssistantCreditProductID.packs.contains(productID)
        let isPlan = AssistantCreditProductID.subscriptionsWithCredits.contains(productID)
        guard isPack || isPlan else { return true }
        let sent = await recordOnMain(jws)
        // A plan is still a plan when the credit report fails; a pack waits.
        return isPack ? sent : true
    }

    private static func recordOnMain(_ jws: String) async -> Bool {
        guard AssistantBackendClient.isConfigured else { return false }
        return (try? await AssistantBackendClient.shared.recordTransaction(jws)) != nil
    }
}

/// Credits for the online assistant: the balance, what they pay for, the packs.
struct AssistantCreditsView: View {
    @ObservedObject private var backend = AssistantBackendClient.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    AssistantCreditsPurchasesSection()

                    VStack(spacing: 12) {
                        OfferCodeRedeemButton()
                    }
                    .padding()
                    .glassCardStyle(cornerRadius: 20)
                }
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background { ThemeBackgroundView().ignoresSafeArea() }
            .navigationTitle(Text("AI credits"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Close") }
                }
            }
            .task {
                _ = try? await backend.refreshWallet()
            }
        }
    }
}

/// Inline AI credit packs section shown directly in the Plans view,
/// styled after Realtime-GPT-Assistant's CommerceCatalogRow cards.
struct AssistantCreditsPurchasesSection: View {
    @ObservedObject private var store = AssistantCreditsStore.shared
    @ObservedObject private var backend = AssistantBackendClient.shared
    @ObservedObject private var effectManager = EffectManager.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedPackID: String?

    private var columns: [GridItem] {
        if horizontalSizeClass == .regular && store.packs.count >= 2 {
            return [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        }
        return [GridItem(.flexible())]
    }

    private func creditBadgeLabel(for product: Product) -> String {
        switch product.id {
        case AssistantCreditProductID.small:
            return String(localized: "+300 credits")
        case AssistantCreditProductID.large:
            return String(localized: "+1,500 credits")
        default:
            return product.displayName
        }
    }

    var body: some View {
        if AssistantBackendClient.isOpenAIAvailable {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title3.weight(.semibold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI Credits")
                            .font(.title3.bold())
                        Text("One-time packs for the online AI assistant")
                            .font(.caption)
                            .opacity(0.8)
                    }
                    Spacer()
                    AssistantCreditsBadge(credits: backend.wallet?.exactCredits)
                }

                if store.packs.isEmpty {
                    Text("Credit packs are loading or not available yet.")
                        .font(.footnote)
                        .opacity(0.75)
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(store.packs, id: \.id) { product in
                            let isSelected = (selectedPackID ?? store.packs.first?.id) == product.id
                            Button {
                                selectedPackID = product.id
                            } label: {
                                VStack(alignment: .leading, spacing: 14) {
                                    HStack(alignment: .top, spacing: 10) {
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .fill(Color.green.opacity(0.16))
                                            .frame(width: 40, height: 40)
                                            .overlay {
                                                Image(systemName: "plus")
                                                    .font(.system(size: 18, weight: .bold))
                                                    .foregroundStyle(.green)
                                            }

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(product.displayName)
                                                .font(.headline.weight(.semibold))
                                                .foregroundStyle(effectManager.currentGlobalAccentColor)
                                                .lineLimit(2)
                                                .minimumScaleFactor(0.82)

                                            Text("One-time credit pack")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(effectManager.currentGlobalAccentColor.opacity(0.68))
                                        }

                                        Spacer(minLength: 0)

                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.headline.weight(.semibold))
                                            .foregroundStyle(isSelected ? Color.green : effectManager.currentGlobalAccentColor.opacity(0.4))
                                    }

                                    Text(product.description)
                                        .font(.footnote)
                                        .foregroundStyle(effectManager.currentGlobalAccentColor.opacity(0.75))
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Spacer(minLength: 0)

                                    HStack(alignment: .lastTextBaseline) {
                                        Text(product.displayPrice)
                                            .font(.title3.monospacedDigit().weight(.bold))
                                            .foregroundStyle(effectManager.currentGlobalAccentColor)

                                        Spacer(minLength: 8)

                                        Text(creditBadgeLabel(for: product))
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 5)
                                            .background(Color.green.opacity(0.14), in: Capsule())
                                    }
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, minHeight: 152, alignment: .topLeading)
                                .glassCardStyle(cornerRadius: 14)
                                .background(
                                    isSelected ? Color.green.opacity(0.10) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? Color.green.opacity(0.75) : effectManager.currentGlobalAccentColor.opacity(0.16),
                                            lineWidth: isSelected ? 2 : 1
                                        )
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isBuying)
                            .opacity(store.isBuying ? 0.6 : 1.0)
                        }
                    }

                    if let selected = store.packs.first(where: { $0.id == (selectedPackID ?? store.packs.first?.id) }) {
                        Button {
                            Task { await store.buy(selected) }
                        } label: {
                            HStack(spacing: 8) {
                                if store.isBuying {
                                    ProgressView()
                                        .tint(effectManager.isLightRowTextColor ? .black : .white)
                                }
                                Text(String(localized: "Buy \(selected.displayName) — \(selected.displayPrice)"))
                                    .font(.headline.weight(.semibold))
                            }
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                            .foregroundColor(effectManager.isLightRowTextColor ? .black : .white)
                            .background(effectManager.currentGlobalAccentColor)
                            .cornerRadius(10)
                        }
                        .disabled(store.isBuying)
                    }
                }

                if let message = store.message {
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .opacity(0.9)
                }

                Text("One-time purchases. Paid plans also include AI credits every month.")
                    .font(.caption)
                    .opacity(0.75)
            }
            .foregroundColor(effectManager.currentGlobalAccentColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .glassCardStyle(cornerRadius: 20)
            .task {
                await store.load()
                if selectedPackID == nil { selectedPackID = store.packs.first?.id }
                _ = try? await backend.refreshWallet()
            }
        }
    }
}

/// The plan screen's line about AI credits, shown when the online assistant exists.
struct AssistantCreditsPaywallSection: View {
    @ObservedObject private var backend = AssistantBackendClient.shared
    @State private var showCredits = false

    var body: some View {
        if AssistantBackendClient.isOpenAIAvailable {
            HStack(spacing: 12) {
                Image(systemName: "sparkles").frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI assistant credits").font(.subheadline.weight(.semibold))
                    Text("For voice, plans and photos with the online assistant.").font(.caption).opacity(0.8)
                }
                Spacer()
                Button { showCredits = true } label: {
                    AssistantCreditsBadge(credits: backend.wallet?.exactCredits)
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .glassCardStyle(cornerRadius: 20)
            .task { _ = try? await backend.refreshWallet() }
            .sheet(isPresented: $showCredits) { AssistantCreditsView() }
        }
    }
}
