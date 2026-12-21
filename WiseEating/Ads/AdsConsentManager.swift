import SwiftUI
#if !targetEnvironment(macCatalyst) && canImport(GoogleMobileAds) && canImport(UserMessagingPlatform)
import GoogleMobileAds
import UserMessagingPlatform
#endif

@MainActor
final class AdsConsentManager: ObservableObject {
    static let shared = AdsConsentManager()

    @Published private(set) var canRequestAds = false
    @Published private(set) var isPrivacyOptionsRequired = false
    @Published private(set) var isPreparing = false
    @Published private(set) var generation = 0

    private var readyForForms = false
    private var didGatherConsent = false
    private var didStartSDK = false

    private init() {}

    static var shouldShowAds: Bool {
        #if !targetEnvironment(macCatalyst) && canImport(GoogleMobileAds)
        SubscriptionManager.shared.hasVerifiedAdAccess && SubscriptionManager.shared.subscriptionStatus == .base
        #else
        false
        #endif
    }

    func permissionsFinished() async {
        readyForForms = true
        await prepareAds()
    }

    func prepareAds() async {
        #if !targetEnvironment(macCatalyst) && canImport(GoogleMobileAds) && canImport(UserMessagingPlatform)
        guard readyForForms, !isPreparing, UIApplication.shared.applicationState == .active else { return }
        isPreparing = true
        defer { isPreparing = false }

        if !didGatherConsent {
            do {
                try await ConsentInformation.shared.requestConsentInfoUpdate(with: RequestParameters())
                updateOptions()
                guard UIApplication.shared.applicationState == .active else { return }
                if Self.shouldShowAds {
                    try await ConsentForm.loadAndPresentIfRequired(from: UIApplication.shared.topMostViewController)
                    updateOptions()
                    didGatherConsent = true
                    print("AdPrivacy: UMP check complete")
                }
            } catch {
                invalidateAds()
                print("AdPrivacy: UMP check failed, ads paused")
                return
            }
        }
        await startAdsIfAllowed()
        #endif
    }

    func subscriptionDidChange() async {
        if Self.shouldShowAds {
            await prepareAds()
        } else {
            invalidateAds()
        }
    }

    private func invalidateAds() {
        canRequestAds = false
        generation &+= 1
        #if !targetEnvironment(macCatalyst)
        AppOpenAdManager.shared.reset()
        InterstitialAdManager.shared.reset()
        RewardedAdManager.shared.reset()
        #endif
    }

    #if !targetEnvironment(macCatalyst) && canImport(GoogleMobileAds) && canImport(UserMessagingPlatform)
    private func updateOptions() {
        isPrivacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
    }

    func showOptions() async throws {
        guard !isPreparing, isPrivacyOptionsRequired else { return }
        isPreparing = true
        defer { isPreparing = false }
        invalidateAds()
        didGatherConsent = false
        try await ConsentForm.presentPrivacyOptionsForm(from: UIApplication.shared.topMostViewController)
        updateOptions()
        didGatherConsent = true
        print("AdPrivacy: privacy settings completed")
        await startAdsIfAllowed()
    }

    private var eligible: Bool {
        didGatherConsent && Self.shouldShowAds && ConsentInformation.shared.canRequestAds
    }

    private func startAdsIfAllowed() async {
        guard eligible else {
            if canRequestAds { invalidateAds() }
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        if !didStartSDK {
            let config = MobileAds.shared.requestConfiguration
            config.publisherPrivacyPersonalizationState = .disabled
            config.setPublisherFirstPartyIDEnabled(false)
            print("AdPrivacy: base plan verified, UMP allows ads, personalization and publisher ID off")
            await MobileAds.shared.start()
            didStartSDK = true
        }
        guard eligible, UIApplication.shared.applicationState == .active else { return }
        canRequestAds = true
        Task { await AppOpenAdManager.shared.loadAd() }
        Task { await InterstitialAdManager.shared.loadAd() }
        Task { await RewardedAdManager.shared.loadAd() }
    }
    #endif
}

#if !targetEnvironment(macCatalyst) && canImport(GoogleMobileAds) && canImport(UserMessagingPlatform)
struct AdPrivacyButton: View {
    @ObservedObject private var ads = AdsConsentManager.shared
    @State private var failed = false

    var body: some View {
        VStack(spacing: 5) {
            if ads.isPrivacyOptionsRequired {
                Button {
                    Task {
                        do { try await ads.showOptions() }
                        catch { failed = true }
                    }
                } label: {
                    Label("Ad Privacy Settings", systemImage: "hand.raised")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(ads.isPreparing)
            } else {
                Link(destination: URL(string: "https://www.wise-eating.com/privacy")!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            Text("Ad personalization is off in Wise Eating.")
                .font(.footnote)
                .multilineTextAlignment(.center)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .glassCardStyle(cornerRadius: 20)
        .alert("Couldn’t open ad privacy settings", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again. Ads are paused.")
        }
    }
}
#endif
