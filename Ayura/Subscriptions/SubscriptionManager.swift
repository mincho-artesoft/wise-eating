import SwiftUI
import StoreKit
import UIKit

typealias StoreTransaction = StoreKit.Transaction

enum SubscriptionProductID {
    static let noAds = "ayurveda.asana.yoga.noads"
    static let advanced = "ayurveda.asana.yoga.advanced"
    static let premium = "ayurveda.asana.yoga.premium"

    static let noAdsYearly = noAds + ".yearly"
    static let advancedYearly = advanced + ".yearly"
    static let premiumYearly = premium + ".yearly"
    static let all = [noAdsYearly, noAds, advancedYearly, advanced, premiumYearly, premium]
}

private enum SubscriptionTier: Int {
    case noAds = 1
    case advanced = 2
    case premium = 3

    init?(productID: String) {
        switch productID {
        case SubscriptionProductID.noAds, SubscriptionProductID.noAdsYearly:
            self = .noAds
        case SubscriptionProductID.advanced, SubscriptionProductID.advancedYearly:
            self = .advanced
        case SubscriptionProductID.premium, SubscriptionProductID.premiumYearly:
            self = .premium
        default:
            return nil
        }
    }
}

@MainActor
class SubscriptionManager: ObservableObject {
    @AppStorage("subscriptionStatus") private var subscriptionStatusRaw: String = SubscriptionStatus.base.rawValue
    @Published var restorationAlertMessage: String?

    // --- НОВО: Състояние за банера, валидно само за текущата сесия ---
    @Published var isPlanBannerDismissed: Bool = false
    // --- КРАЙ НА НОВОТО ---

    static let promoEndDate: Date = {
               var comps = DateComponents()
               comps.year = 2021
               comps.month = 4  // Април
               comps.day = 1    // 1-ви
               comps.hour = 23
               comps.minute = 59
               return Calendar.current.date(from: comps) ?? Date.distantFuture
           }()
        
        // Помощна променлива
        var isPromoActive: Bool {
            return Date() < Self.promoEndDate
        }

        // ✅ 2. ПРОМЕНИ GETTER-А НА subscriptionStatus
        var subscriptionStatus: SubscriptionStatus {
            get {
                // UI tests that exercise profile CRUD need a second unlocked
                // profile while still suppressing advertising. This override
                // is process-local and never changes the persisted purchase.
                if ProcessInfo.processInfo.arguments.contains("-uiTestPremium") {
                    return .premium
                }
                // UI-test support: processes launched with -uiTestNoAds behave as
                // Remove Ads plan (disables all ad paths). Never persisted; only
                // affects that launch. Used by simulator automation (D8 gates).
                if ProcessInfo.processInfo.arguments.contains("-uiTestNoAds") {
                    return .removeAds
                }
                // Взимаме реалния статус от базата/покупките
                let realStatus = SubscriptionStatus(rawValue: subscriptionStatusRaw) ?? .base
                
                // Ако потребителят вече си е платил за Advanced или Premium, не го "понижаваме" до Remove Ads.
                if realStatus == .advance || realStatus == .premium {
                    return realStatus
                }
                
                // Ако е на Base план, но промоцията е активна -> даваме му Remove Ads безплатно
                if isPromoActive {
                    return .removeAds
                }
                
                return realStatus
            }
            set {
                subscriptionStatusRaw = newValue.rawValue
                objectWillChange.send()
            }
        }

    @Published var products: [Product] = []
    @Published private(set) var eligibleTrialIDs: Set<String> = []
    @Published private(set) var eligibleIntroOfferIDs: Set<String> = []
    @Published var purchasedProductIDs: Set<String> = [] {
        didSet { updateSubscriptionStatus() }
    }
    @Published var expirationDates: [String: Date] = [:]
    @Published var isLoading = false

    private var updatesTask: Task<Void, Never>?
    var hasActiveSubscription: Bool { !purchasedProductIDs.isEmpty }

    static let shared = SubscriptionManager()
    private init() {
        Task {
            await loadProducts()
            await updatePurchasedStatus()
        }
        startListeningForUpdates()
    }

    deinit { updatesTask?.cancel() }

    // MARK: - Products
    @MainActor
    func loadProducts() async {
        if isLoading {
            print("🟦 [StoreKit] loadProducts() called while already loading – ignoring")
            return
        }

        isLoading = true
        defer { isLoading = false }

        let ids = SubscriptionProductID.all

        print("🟦 [StoreKit] loadProducts() starting. IDs =\n   \(ids.joined(separator: ", "))")

        do {
            print("🟦 [StoreKit] calling Product.products(for:)")
            let fetched: [Product]

            do {
                fetched = try await Product.products(for: ids)
                print("🟩 [StoreKit] Product.products(for:) finished normally, count = \(fetched.count)")
            } catch {
                print("🟥 [StoreKit] Product.products(for:) threw error: \(error)")
                throw error
            }

            for product in fetched {
                print("   → id=\(product.id), name=\(product.displayName)")
            }

            var trials = Set<String>()
            var introOffers = Set<String>()
            for product in fetched {
                if let subscription = product.subscription,
                   let intro = subscription.introductoryOffer,
                   await subscription.isEligibleForIntroOffer {
                    introOffers.insert(product.id)
                    if intro.paymentMode == .freeTrial {
                        trials.insert(product.id)
                    }
                }
            }
            eligibleTrialIDs = trials
            eligibleIntroOfferIDs = introOffers
            self.products = ids.compactMap { id in
                fetched.first(where: { $0.id == id })
            }

            print("🟩 [StoreKit] products array now contains \(self.products.count) products (ordered)")
        } catch {
            print("🟥 [StoreKit] loadProducts() FAILED with error: \(error)")
        }
    }


    /// Human-readable label for an eligible introductory offer (free trial, pay-up-front, or pay-as-you-go).
    func introOfferLabel(for product: Product) -> String? {
        guard eligibleIntroOfferIDs.contains(product.id),
              let offer = product.subscription?.introductoryOffer else { return nil }
        switch offer.paymentMode {
        case .freeTrial:
            let plural = offer.period.value > 1
            let unit = offer.period.unit.noun(plural: plural).lowercased()
            return "\(offer.period.value) \(unit) free"
        case .payUpFront, .payAsYouGo:
            if offer.periodCount == 1, offer.period.value == 1 {
                switch offer.period.unit {
                case .year:
                    return String(localized: "First year: \(offer.displayPrice)")
                case .month:
                    return String(localized: "First month: \(offer.displayPrice)")
                case .week:
                    return String(localized: "First week: \(offer.displayPrice)")
                case .day:
                    return String(localized: "First day: \(offer.displayPrice)")
                @unknown default:
                    break
                }
            }
            if offer.paymentMode == .payAsYouGo {
                let totalPeriods = offer.periodCount * offer.period.value
                let unitSingular = offer.period.unit.noun(plural: false).lowercased()
                let unitPlural = offer.period.unit.noun(plural: totalPeriods > 1).lowercased()
                return "\(offer.displayPrice)/\(unitSingular) for \(totalPeriods) \(unitPlural)"
            } else {
                let plural = offer.period.value > 1
                let unit = offer.period.unit.noun(plural: plural).lowercased()
                return "\(offer.displayPrice) for \(offer.period.value) \(unit)"
            }
        default:
            return nil
        }
    }

    // MARK: - Offer Code Redemption
    @MainActor
    func completeOfferRedemption(_ verification: VerificationResult<StoreTransaction>) async {
        do {
            let tx = try checkVerified(verification)
            register(transaction: tx)
            let reported = await AssistantCreditsStore.report(productID: tx.productID, jws: verification.jwsRepresentation)
            if reported {
                await tx.finish()
            }
        } catch {
            print("Offer code verification failed: \(error)")
        }
        await refreshAfterOfferRedemption()
    }

    @MainActor
    func refreshAfterOfferRedemption() async {
        for await verification in StoreTransaction.unfinished {
            do {
                let tx = try checkVerified(verification)
                register(transaction: tx)
                guard await AssistantCreditsStore.report(productID: tx.productID, jws: verification.jwsRepresentation) else { continue }
                await tx.finish()
            } catch {
                print("Unfinished transaction verification failed: \(error)")
            }
        }
        await updatePurchasedStatus()
        await loadProducts()
        if AssistantBackendClient.isOpenAIAvailable {
            _ = try? await AssistantBackendClient.shared.refreshWallet()
        }
    }

    // MARK: - Purchase
    func canPurchase(_ newProduct: Product) -> Bool {
        guard hasActiveSubscription else { return true }
        if purchasedProductIDs.contains(newProduct.id) { return false }
        return isUpgradeable(to: newProduct)
    }

    private func isUpgradeable(to newProduct: Product) -> Bool {
        guard let currentID = purchasedProductIDs.first,
              let currentTier = SubscriptionTier(productID: currentID),
              let newTier = SubscriptionTier(productID: newProduct.id)
        else { return false }

        return newTier.rawValue > currentTier.rawValue
            || (newTier == currentTier && newProduct.id.hasSuffix(".yearly") && !currentID.hasSuffix(".yearly"))
    }

    func purchase(_ product: Product) async {
        if !canPurchase(product) {
            print("Cannot purchase – already have non-upgradeable subscription.")
            return
        }

        do {
            var options: Set<Product.PurchaseOption> = []
            if AssistantBackendClient.isConfigured {
                try? await AssistantBackendClient.shared.ensureRegistered()
                if let token = AssistantBackendClient.shared.appAccountToken {
                    options.insert(.appAccountToken(token))
                }
            }
            let result = try await product.purchase(options: options)
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await MainActor.run { register(transaction: transaction) }
                // All paid plans include AI credits; the server adds them (best effort here,
                // renewals come through App Store Server Notifications).
                _ = await AssistantCreditsStore.report(productID: transaction.productID, jws: verification.jwsRepresentation)
                await transaction.finish()
                await updatePurchasedStatus()
            case .userCancelled, .pending: break
            @unknown default: break
            }
        } catch {
            print("Purchase failed: \(error)")
        }
    }

    // MARK: - Updates listener
    private func startListeningForUpdates() {
        updatesTask = Task.detached(priority: .background) { [weak self] in
            guard let self else { return }
            for await verification in StoreTransaction.updates {
                do {
                    let tx = try await self.checkVerified(verification)
                    await MainActor.run { self.register(transaction: tx) }
                    // AI credits are added by our server; a credit pack stays
                    // unfinished until it has been reported, so it comes back.
                    guard await AssistantCreditsStore.report(productID: tx.productID, jws: verification.jwsRepresentation) else { continue }
                    await tx.finish()
                    await self.updatePurchasedStatus()
                } catch {
                    print("Update verification failed: \(error)")
                }
            }
        }
    }

    // MARK: - Entitlements
    func updatePurchasedStatus() async {
        var activeIDs = Set<String>()
        var expiryDates = [String: Date]()

        for await verification in StoreTransaction.currentEntitlements {
            do {
                let tx = try checkVerified(verification)
                if SubscriptionProductID.all.contains(tx.productID),
                   tx.revocationDate == nil, !tx.isUpgraded,
                   let expiry = tx.expirationDate,
                   expiry > Date() {
                    activeIDs.insert(tx.productID)
                    expiryDates[tx.productID] = expiry
                }
            } catch {
                print("Entitlement verification failed: \(error)")
            }
        }

        if let highestTierProductID = activeIDs.max(by: { lhs, rhs in
            let lhsTier = SubscriptionTier(productID: lhs)?.rawValue ?? 0
            let rhsTier = SubscriptionTier(productID: rhs)?.rawValue ?? 0
            if lhsTier != rhsTier { return lhsTier < rhsTier }
            return !lhs.hasSuffix(".yearly") && rhs.hasSuffix(".yearly")
        }) {
            activeIDs = [highestTierProductID]
        }
        
        expiryDates = expiryDates.filter { activeIDs.contains($0.key) }

        await MainActor.run {
            self.purchasedProductIDs = activeIDs
            self.expirationDates = expiryDates
        }
    }

    private func register(transaction: StoreTransaction) {
        guard transaction.revocationDate == nil else { return }
        guard products.contains(where: { $0.id == transaction.productID }) else { return }
        purchasedProductIDs.insert(transaction.productID)
        if let expiry = transaction.expirationDate {
            expirationDates[transaction.productID] = expiry
        }
    }

    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error): throw error
        case .verified(let safe): return safe
        }
    }
    
    var sortedProducts: [Product] {
        products.sorted {
            let lhsTier = SubscriptionTier(productID: $0.id)?.rawValue ?? 0
            let rhsTier = SubscriptionTier(productID: $1.id)?.rawValue ?? 0
            if lhsTier != rhsTier { return lhsTier < rhsTier }
            return $0.id.hasSuffix(".yearly") && !$1.id.hasSuffix(".yearly")
        }
    }

    private func updateSubscriptionStatus() {
          guard !purchasedProductIDs.isEmpty else {
              subscriptionStatus = .base
              print("💎 [SubscriptionManager] Status updated: BASE (No active purchases)")
              return
          }
          
          if !purchasedProductIDs.isDisjoint(with: [SubscriptionProductID.premium, SubscriptionProductID.premiumYearly]) {
              subscriptionStatus = .premium
              print("💎 [SubscriptionManager] Status updated: PREMIUM")
          } else if !purchasedProductIDs.isDisjoint(with: [SubscriptionProductID.advanced, SubscriptionProductID.advancedYearly]) {
              subscriptionStatus = .advance
              print("💎 [SubscriptionManager] Status updated: ADVANCED")
          } else if !purchasedProductIDs.isDisjoint(with: [SubscriptionProductID.noAds, SubscriptionProductID.noAdsYearly]) {
              subscriptionStatus = .removeAds
              print("💎 [SubscriptionManager] Status updated: REMOVE ADS")
          } else {
              subscriptionStatus = .base
              print("💎 [SubscriptionManager] Status updated: BASE (Fallback)")
          }
      }
    
    @MainActor
        func openManageSubscriptions() async {
            // 📱 iOS/iPadOS: Използваме native StoreKit API
            guard let windowScene = UIApplication.shared.connectedScenes
                .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
            else { return }

            do {
                try await AppStore.showManageSubscriptions(in: windowScene)
                await updatePurchasedStatus()
            } catch {
                print("Failed to show subscription management: \(error)")
            }
        }

    @MainActor
    func restorePurchases() async {
        do {
            try await AppStore.sync()
            await updatePurchasedStatus()
            await MainActor.run {
                if hasActiveSubscription {
                    restorationAlertMessage = "Your previous purchases have been successfully restored."
                } else {
                    restorationAlertMessage = "No active subscriptions found to restore."
                }
            }
        } catch {
            await MainActor.run {
                restorationAlertMessage = "Failed to restore purchases. Please try again later. (\(error.localizedDescription))"
            }
        }
    }
    
    var maxProfilesAllowed: Int {
          switch subscriptionStatus {
          case .base, .removeAds:
              return 1
          case .advance:
              return 4
          case .premium:
              return 12
          }
      }

      var nextTierForProfileLimit: SubscriptionCategory? {
          switch subscriptionStatus {
          case .base, .removeAds:
              return .advance
          case .advance:
              return .premium
          case .premium:
              return nil
          }
      }

      func activeProfileIDs(from profiles: [Profile]) -> Set<UUID> {
          guard !profiles.isEmpty else { return [] }

          let sorted = profiles.sorted { lhs, rhs in
              if lhs.createdAt == rhs.createdAt {
                  return lhs.updatedAt < rhs.updatedAt
              }
              return lhs.createdAt < rhs.createdAt
          }

          return Set(sorted.prefix(maxProfilesAllowed).map { $0.id })
      }
}
