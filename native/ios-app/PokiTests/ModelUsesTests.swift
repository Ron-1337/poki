@testable import Poki
import PiSwiftAI
import XCTest
import SwiftUI
import UIKit

/// The Models page's pickers and the providers' tick lists.
@MainActor
final class ModelUsesTests: XCTestCase {
    private var defaultsSnapshot: DefaultsSnapshot?
    private let keys = [
        "custom.providers", "chat.customProvider", "chat.provider", "chat.model.custom", "models.enabled.custom",
        "models.enabled.openai", "models.listed.openai", "decisions.offered.openai", "decisions.offered.custom",
        "senses.model", "local.offered.senses", "local.offered.decision", "quickFixes.choice",
        "quickFixes.account.provider", "quickFixes.account.model",
    ]

    override func setUp() {
        super.setUp()
        defaultsSnapshot = DefaultsSnapshot(keys: keys, clear: true)
    }

    override func tearDown() {
        for provider in CustomProviders.all { CustomProviders.remove(provider.id) }
        defaultsSnapshot?.restore()
        defaultsSnapshot = nil
        super.tearDown()
    }

    func testRecommendedModelsAreTheEverydayOnes() {
        XCTAssertTrue(ModelCatalog.recommended("gpt-6.1-terra"))
        XCTAssertTrue(ModelCatalog.recommended("anthropic/claude-sonnet-5.5"))
        XCTAssertTrue(ModelCatalog.recommended(CustomProviders.choiceID(UUID(), "google/gemini-3.8-flash")))
        XCTAssertFalse(ModelCatalog.recommended("gpt-6.1-sol"))
        XCTAssertFalse(ModelCatalog.recommended("gemini-3.8-flash-preview"))
        XCTAssertFalse(ModelCatalog.recommended("claude-haiku-5-5-20261101"))
    }

    func testListedRecommendedModelsStartTicked() {
        UserDefaults.standard.set(["gpt-6.1-terra-mini", "gpt-6.1-sol"], forKey: "models.listed.openai")
        let on = ModelCatalog.enabled(.openai)
        XCTAssertTrue(on.contains("gpt-6.1-terra"))
        XCTAssertTrue(on.contains("gpt-6.1-terra-mini"))
        XCTAssertFalse(on.contains("gpt-6.1-sol"))
    }

    func testChatPickerHasOneSectionPerCustomProvider() throws {
        let first = CustomProviders.upsert(CustomProvider(name: "One", endpoints: [CustomEndpoint(url: "https://one.test/v1")], model: "a"))
        let second = CustomProviders.upsert(CustomProvider(name: "Two", endpoints: [CustomEndpoint(url: "https://two.test/v1")], model: "b"))
        let groups = ModelPicks.groups(.chat).filter { $0.id.hasPrefix("custom.") }
        XCTAssertEqual(groups.map(\.name), ["One", "Two"])
        XCTAssertEqual(groups.map { $0.items.map(\.name) }, [["a"], ["b"]])

        ModelPicks.pick(.account(.custom, CustomProviders.choiceID(second.id, "b")), for: .chat)
        XCTAssertEqual(ModelKeys.selectedProvider, .custom)
        XCTAssertEqual(CustomProviders.current?.id, second.id)
        XCTAssertEqual(ModelPicks.current(.chat), .account(.custom, CustomProviders.choiceID(second.id, "b")))
        XCTAssertNotEqual(first.id, second.id)
    }

    func testSensesOffersOnlyLocalModels() {
        XCTAssertTrue(ModelPicks.groups(.senses).allSatisfy { $0.id == "local" })
        XCTAssertFalse(ProviderRef.account(.openai).uses.contains(.senses))
        XCTAssertEqual(ProviderRef.local.uses, [.decision, .senses])
        SensesLocalModel.set(nil)
        XCTAssertNil(SensesLocalModel.current)
        XCTAssertEqual(ModelPicks.current(.senses), .off)
    }

    func testLocalIsAlwaysListedFirst() {
        XCTAssertEqual(ProviderRef.all.first, .local)
    }

    func testChatGPTLiveVoiceFollowsTheSignedInChatAccountWithoutAVoicePicker() throws {
        let fixture = try IsolatedTestStorage()
        defer { XCTAssertNoThrow(try fixture.tearDown()) }
        let storage = fixture.storage
        fixture.defaults.set(ModelProvider.chatgpt.rawValue, forKey: "chat.provider")
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .signInAgain)

        try fixture.seedCodexCredential()
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .active)

        fixture.defaults.set(ModelProvider.openai.rawValue, forKey: "chat.provider")
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .off)
        XCTAssertFalse(ProviderRef.account(.chatgpt).uses.contains(.voice))
    }

    func testSIWCOnlySignInMarksTextReadyWhileLiveVoiceRemainsUnauthorized() throws {
        let fixture = try IsolatedTestStorage(prefix: "siwc-ui-status")
        defer { XCTAssertNoThrow(try fixture.tearDown()) }
        let storage = fixture.storage

        try ChatGPTAccount.save(
            OAuthCredentials(
                refresh: "siwc-only-refresh",
                access: "siwc-only-access",
                expires: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000,
                clientId: "oaiapp_siwc_only"
            ),
            service: storage.keychainService
        )
        ModelKeys.setSelectedProvider(.chatgpt, in: storage)

        XCTAssertTrue(ChatGPTAccount.isSignedIn(storage: storage))
        XCTAssertTrue(ChatGPTAccount.hasSIWCCredential(storage: storage))
        XCTAssertFalse(ChatGPTAccount.hasCodexVoiceCredential(storage: storage))
        XCTAssertTrue(ModelAccounts.isSetUp(.chatgpt, storage: storage))
        XCTAssertTrue(ModelKeys.hasUsableKey(in: storage))

        // Live Voice must NOT report active when only SIWC is signed in.
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .signInAgain)
        XCTAssertEqual(
            ChatGPTLiveVoiceFeature.statusText(activeLabel: "Cove", storage: storage),
            AppLocalization.text(LocalizedStringResource("Not Authorized"))
        )
        XCTAssertFalse(
            ModelPicks.groups(.voice, storage: storage).flatMap(\.items).contains { $0.pick == .chatgptVoice }
        )
        XCTAssertNotEqual(ModelPicks.current(.voice, storage: storage), .chatgptVoice)

        let voiceModel = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            codex: CodexVoice(storage: storage),
            storage: storage
        )
        XCTAssertFalse(voiceModel.usesChatGPTSubscription)

        // Authorizing Codex Live Voice activates native Live Voice without breaking SIWC text.
        try fixture.seedCodexCredential()
        XCTAssertTrue(ChatGPTAccount.hasSIWCCredential(storage: storage))
        XCTAssertTrue(ChatGPTAccount.hasCodexVoiceCredential(storage: storage))
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .active)
        XCTAssertEqual(ChatGPTLiveVoiceFeature.statusText(activeLabel: "Cove", storage: storage), "Cove")
        XCTAssertTrue(voiceModel.usesChatGPTSubscription)
    }

    /// Custom decisions were retired when custom providers gained their own pages.
    /// A persisted selection must agree with the executor, which cannot run it.
    func testRetiredCustomDecisionSelectionReadsAsOff() {
        let custom = CustomProviders.upsert(CustomProvider(name: "One", endpoints: [CustomEndpoint(url: "https://one.test/v1")], model: "fast-flash"))
        let id = CustomProviders.choiceID(custom.id, "fast-flash")
        QuickFixes.pickAccount(.custom, model: id)
        XCTAssertNil(QuickFixes.decider)
        XCTAssertEqual(ModelPicks.current(.decision), .off)
        XCTAssertNil(ModelPicks.name(.decision))
        XCTAssertFalse(ModelPicks.groups(.decision).contains { $0.id == ProviderRef.custom(custom.id).id })
    }
    func testSupportedDecisionSelectionAndOff() {
        ModelPicks.pick(.account(.openai, AccountDecisions.luna), for: .decision)
        XCTAssertEqual(ModelPicks.current(.decision), .account(.openai, AccountDecisions.luna))
        XCTAssertTrue(AccountDecisions.canDecide(.openai))
        DecisionOffers.set(AccountDecisions.luna, on: false, for: .openai)
        XCTAssertEqual(ModelPicks.current(.decision), .off)
    }

    /// Native Settings row with a persisted selection from before custom decisions were retired.
    func testRetiredDecisionPickerScreenshots() async throws {
        let custom = CustomProviders.upsert(CustomProvider(name: "Example Service", endpoints: [CustomEndpoint(url: "https://example.test/v1")], model: "example-model"))
        QuickFixes.pickAccount(.custom, model: CustomProviders.choiceID(custom.id, "example-model"))
        try await attachLightAndDarkScreenshots(prefix: "retired-decision") {
            NavigationStack {
                Form { ModelUsePicker(use: .decision, version: ModelKeys.saved) }
                    .navigationTitle("Models")
            }
        }
    }

    func testProviderCapabilitiesMatchSupportedDecisions() {
        XCTAssertEqual(AddAccount.capabilities(.custom), AppLocalization.text(LocalizedStringResource("Chat and voice")))
        XCTAssertEqual(AddAccount.capabilities(.openai), AppLocalization.text(LocalizedStringResource("Chat, voice and decisions")))
        XCTAssertEqual(AddAccount.capabilities(.anthropic), AppLocalization.text(LocalizedStringResource("Chat and decisions")))
    }

    func testAddProviderScreenshots() async throws {
        try await attachLightAndDarkScreenshots(prefix: "provider-capabilities") {
            AddAccount()
        }
    }

    private func attachLightAndDarkScreenshots<V: View>(prefix: String, @ViewBuilder content: () -> V) async throws {
        let host = TestWindowHost()
        defer { host.hide() }
        for style in [UIUserInterfaceStyle.light, .dark] {
            let window = try host.show(content(), style: style, accessibilityEnabled: false)
            try await Task.sleep(for: .milliseconds(300))
            let attachment = XCTAttachment(image: TestWindowHost.renderImage(of: window))
            attachment.name = "\(prefix)-" + (style == .dark ? "dark" : "light")
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
