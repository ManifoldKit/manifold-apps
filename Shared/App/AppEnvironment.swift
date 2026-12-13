import Foundation
import SwiftData
import ManifoldKit
import ManifoldTools
import ManifoldMLX
import ManifoldLlama

/// The composition root shared by `Manifold` (iOS and macOS)
/// (macOS): owns the bootstrapped ManifoldKit stack (inference, persistence,
/// session management) plus the one piece of cross-feature UI state every
/// feature can read — the active theme.
///
/// `bootstrap` is exposed (not just `viewModel`/`sessionManager`) because
/// some ``ManifoldBootstrap`` members — `ragService`, `benchmarkCache`,
/// `samplerPresetStore`, `personaStore`, `endpointStore` — live on
/// `ManifoldBootstrap` itself, not on `ChatViewModel` (confirmed against
/// core's own source during tonight's W0 probe). Later features (Cloud,
/// Scenarios, …) reach them through `env.bootstrap`, not by growing this
/// type's own stored-property surface.
///
/// `toolRegistry` is likewise exposed directly rather than reachable only
/// through `viewModel.inferenceService` (which is `internal` and can't be
/// widened per AGENTS.md's "Service sharing" convention): at v0.75.0,
/// `InferenceService.toolRegistry` is a get-only computed property backed by
/// an init-time-only `ToolRegistry?`, and `ChatViewModel.toolApprovalGate`
/// is a `let` — so a feature confined to `Shared/Features/<Name>/` can never
/// register a dispatchable tool unless the registry (and the gate) are
/// constructed here, before `InferenceService`, and threaded through both
/// initializers. Mirrors core's own `Example/Advanced/ManifoldDemoApp.swift`
/// `init()`, which builds `registry`/`approvalGate` before the service for
/// exactly this reason (lines 88–93).
@MainActor
@Observable
final class AppEnvironment {
    let bootstrap: ManifoldBootstrap
    let viewModel: ChatViewModel
    let sessionManager: SessionManagerViewModel
    let toolRegistry: ToolRegistry
    let toolApprovalGate: UIToolApprovalGate
    let backgroundIntentHandlerConfiguredAtStartup: Bool
    var themePreset: ThemingPreset = .standard
    var sampleToolsEnabled = false

    // The published controller can write its captured session back after an
    // awaited save. Keep this host's saves and switches in the same queue.
    private let sessionStateQueue = SessionStateQueue()
    private var isSwitchingSession = false
    private var sessionTransitionGeneration: UInt = 0
    private var handledModelID: UUID?
    private var handledEndpointID: UUID?

    var theme: ManifoldTheme {
        themePreset.theme
    }

    private init(
        bootstrap: ManifoldBootstrap,
        viewModel: ChatViewModel,
        sessionManager: SessionManagerViewModel,
        toolRegistry: ToolRegistry,
        toolApprovalGate: UIToolApprovalGate,
        backgroundIntentHandlerConfiguredAtStartup: Bool
    ) {
        self.bootstrap = bootstrap
        self.viewModel = viewModel
        self.sessionManager = sessionManager
        self.toolRegistry = toolRegistry
        self.toolApprovalGate = toolApprovalGate
        self.backgroundIntentHandlerConfiguredAtStartup = backgroundIntentHandlerConfiguredAtStartup
        handledModelID = viewModel.selectedModel?.id
        handledEndpointID = viewModel.selectedEndpoint?.id
    }

    /// Builds the composition root.
    ///
    /// Under `--uitesting` (``LaunchArguments/isUITesting``) this swaps in a
    /// deterministic test backend and an in-memory SwiftData store instead of
    /// live backends + on-disk persistence —
    /// mirrors core's `Example/Advanced/ManifoldDemoApp.swift` `init()`
    /// wiring (lines 96–119). The fixed-backend
    /// `InferenceService` initializer marks the model loaded immediately (no
    /// `loadModel` step), so the composer is enabled as soon as bootstrap
    /// finishes — no `dispatchSelectedLoad()` call is needed on that path,
    /// unlike the live-backend path below. `--mac-real-model-test` is the
    /// explicit exception: it uses the same in-memory store for isolation but
    /// always constructs and registers the production backends.
    /// `MANIFOLD_UI_TEST_STORE_ID` under `--uitesting` is a separate opt-in:
    /// a UUID names a test-only on-disk store and session preferences so UI
    /// tests can prove relaunch restoration without opening production data.
    ///
    /// - Parameters:
    ///   - storeName: SwiftData configuration name for the in-memory store
    ///     used under `--uitesting`. Ignored otherwise — the live path uses
    ///     `ModelContainerFactory`'s default on-disk store derived from
    ///     `configuration`.
    ///   - appName: Passed straight through to `ManifoldConfiguration`.
    ///   - bundleIdentifier: Passed straight through to
    ///     `ManifoldConfiguration` — must be distinct per app so the two
    ///     products don't collide on a shared SwiftData store path.
    static func bootstrap(
        storeName: String,
        appName: String,
        bundleIdentifier: String,
        userDefaults: UserDefaults = .standard
    ) async throws -> AppEnvironment {
        let isUITesting = LaunchArguments.isUITesting
        let runsMacRealModelTest = LaunchArguments.runsMacRealModelTest
        let runsIOSRealFoundationTest = LaunchArguments.runsIOSRealFoundationTest
        let runsMacPersistedLocalModelTest = LaunchArguments.runsMacPersistedLocalModelTest
        let usesEphemeralStore = isUITesting || runsMacRealModelTest
        let persistenceTestRunID = try LaunchArguments.persistenceTestRunID()
        let configuration = ManifoldConfiguration(appName: appName, bundleIdentifier: bundleIdentifier)

        // Consume the cross-process App Group slot before bootstrap work. Its
        // payload stays buffered until the readiness-driven delivery installed
        // below observes a loaded model.
        await AppIntentsFeature.stageInboundPayloadDuringStartup()

        // Constructed before InferenceService, on both paths below, so a
        // feature confined to Shared/Features/<Name>/ has something to
        // register a tool onto — see the type doc comment above for why
        // this can't be wired after the fact. Empty registry + the default
        // policy change no existing behavior: GenerationQueue treats a
        // zero-tool registry identically to no registry (no tools are ever
        // offered to the model either way), and `.askOncePerSession` only
        // matters once a feature actually registers a tool that gets
        // called.
        let toolRegistry = ToolRegistry()
        let toolApprovalGate = UIToolApprovalGate(policy: .askOncePerSession)

        let inferenceService: InferenceService
        if LaunchArguments.showsNoModelWelcome {
            inferenceService = InferenceService(
                toolRegistry: toolRegistry,
                toolApprovalGate: toolApprovalGate
            )
        } else if isUITesting
            && !LaunchArguments.runsMacLocalModelTest
            && !runsMacRealModelTest
            && !runsMacPersistedLocalModelTest
            && !runsIOSRealFoundationTest {
            let backend: any InferenceBackend
            let backendName: String
            if LaunchArguments.runsToolApprovalFlow {
                backend = ToolApprovalTestBackend(
                    root: ManifoldToolRoot.resolve(),
                    forceUnadvertisedCall: LaunchArguments.runsDisabledToolCallTest
                )
                backendName = BackendName.ollama.rawValue
            } else if LaunchArguments.runsTurnLoopRegenerationTest {
                backend = TurnLoopActionTestBackend(flow: .regenerate)
                backendName = "TurnLoopUITest"
            } else if LaunchArguments.runsTurnLoopEditTest {
                backend = TurnLoopActionTestBackend(flow: .edit)
                backendName = "TurnLoopUITest"
            } else if let mode = LaunchArguments.turnLoopStopMode {
                backend = TurnLoopActionTestBackend(flow: .stop(mode))
                backendName = "TurnLoopUITest"
            } else {
                backend = ScriptedBackend(turns: uiTestTurns)
                backendName = LaunchArguments.showsCloudToolCatalog
                    ? APIProvider.openAIResponses.rawValue
                    : "ScriptedUITest"
            }
            inferenceService = InferenceService(
                backend: backend,
                name: backendName,
                modelName: "scripted-ui",
                toolRegistry: toolRegistry,
                toolApprovalGate: toolApprovalGate
            )
        } else {
            inferenceService = InferenceService(
                toolRegistry: toolRegistry,
                toolApprovalGate: toolApprovalGate
            )
        }

        // AskManifoldIntent runs in the background (`openAppWhenRun == false`)
        // and may be invoked without RootView ever appearing. Configure its
        // process-global handler at the earliest point its service exists.
        let backgroundIntentHandlerConfiguredAtStartup = await AppIntentsFeature.configureBackgroundIntentHandler(
            inferenceService: inferenceService
        )

        // A ternary between two closure literals here (rather than an
        // if/else assigning to an explicitly-typed local) trips Swift 6's
        // Sendable inference for the `@MainActor @Sendable` parameter type —
        // the two branches' closures don't reliably unify to the same
        // inferred type under strict concurrency checking.
        let makeModelContainer: @MainActor () throws -> ModelContainer
        if let persistenceTestRunID {
            let storeDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ManifoldRelaunchTests", isDirectory: true)
                .appendingPathComponent(persistenceTestRunID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
            makeModelContainer = {
                let config = ModelConfiguration(
                    storeName,
                    url: storeDirectory.appendingPathComponent("store.sqlite"),
                    cloudKitDatabase: .none
                )
                return try ModelContainerFactory.makeContainer(configurations: [config])
            }
        } else if usesEphemeralStore {
            makeModelContainer = {
                let config = ModelConfiguration(storeName, isStoredInMemoryOnly: true)
                return try ModelContainerFactory.makeContainer(configurations: [config])
            }
        } else {
            makeModelContainer = { try ModelContainerFactory.makeContainer() }
        }

        let bootstrap = try ManifoldBootstrap(
            configuration: configuration,
            inferenceService: inferenceService,
            makeModelContainer: makeModelContainer
        )

        if !isUITesting
            || LaunchArguments.runsMacLocalModelTest
            || runsMacRealModelTest
            || runsMacPersistedLocalModelTest
            || runsIOSRealFoundationTest {
            OllamaBackends.register(with: inferenceService)
            CloudSaaSBackends.register(with: inferenceService)
            FoundationBackends.register(with: inferenceService)
            #if os(macOS)
            // Keep this factory ahead of the companion registrars. The core
            // lifecycle asks factories in registration order, so the Mac UI
            // suite drives its normal local-model load path with a deterministic
            // ScriptedBackend rather than constructing MLX/llama engines or
            // touching fixture paths. The real registrars still follow, proving
            // the production companion wiring can coexist with that test seam.
            if LaunchArguments.runsMacLocalModelTest || runsMacPersistedLocalModelTest {
                inferenceService.registerBackendFactory { modelType in
                    switch modelType {
                    case .mlx, .gguf:
                        ScriptedBackend(turns: uiTestTurns)
                    default:
                        nil
                    }
                }
            }
            #endif
            MLXBackends.register(with: inferenceService)
            LlamaBackends.register(with: inferenceService)
        }

        let modelStorage: ModelStorageService
        let persistedLocalFixture: ModelInfo?
        if runsMacPersistedLocalModelTest {
            guard let persistenceTestRunID else {
                throw PersistenceTestConfigurationError.invalidRunID
            }
            let models = FileManager.default.temporaryDirectory
                .appendingPathComponent("ManifoldRelaunchTests", isDirectory: true)
                .appendingPathComponent(persistenceTestRunID.uuidString, isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
            let fixture = models.appendingPathComponent("Mac-Persisted-MLX", isDirectory: true)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            try Data(#"{"model_type":"llama","hidden_size":64,"num_hidden_layers":2,"num_attention_heads":2,"num_key_value_heads":1,"max_position_embeddings":4096}"#.utf8)
                .write(to: fixture.appendingPathComponent("config.json"))
            // Use the public directory parser on real files, without scanning
            // the maintainer's Documents fallback during this isolated test.
            try Data(repeating: 0, count: 16).write(to: fixture.appendingPathComponent("model.safetensors"))
            modelStorage = ModelStorageService(baseDirectory: models)
            persistedLocalFixture = ModelInfo(mlxDirectory: fixture)
        } else {
            modelStorage = ModelStorageService()
            persistedLocalFixture = nil
        }

        let sessionPreferences: UserDefaults
        if let persistenceTestRunID {
            guard let testDefaults = UserDefaults(
                suiteName: "com.manifoldkit.UITestSessions.\(persistenceTestRunID.uuidString)"
            ) else { throw PersistenceTestConfigurationError.unavailableDefaults }
            sessionPreferences = testDefaults
        } else {
            sessionPreferences = userDefaults
        }

        let viewModel = ChatViewModel(
            inferenceService: inferenceService,
            modelStorage: modelStorage,
            toolApprovalGate: toolApprovalGate,
            userDefaults: sessionPreferences,
            conversationRuntime: bootstrap.conversationRuntime
        )
        viewModel.configure(bootstrap: bootstrap)

        // Manual bootstrap does not seed the OS-resident Foundation model.
        // Without this provider the registry cannot discover Foundation at
        // all, even on a supported device with Apple Intelligence enabled.
        #if canImport(FoundationModels)
        if (!isUITesting || runsMacRealModelTest || runsIOSRealFoundationTest),
           #available(macOS 26, iOS 26, *) {
            viewModel.modelRegistry.foundationModelProvider = {
                FoundationBackend.isAvailable
            }
        }
        #endif

        if runsMacRealModelTest {
            // Read only the staged models so the hardware gate uses the GGUF
            // file's native template without scanning the normal model library.
            do {
                let discovered = try await Self.macRealModelInfos(
                    mlxURL: LaunchArguments.macRealMLXModelURL,
                    ggufURL: LaunchArguments.macRealGGUFModelURL,
                    mlxBytes: LaunchArguments.macRealMLXModelBytes,
                    ggufBytes: LaunchArguments.macRealGGUFModelBytes
                )
                viewModel.modelRegistry.availableModels = discovered
            } catch {
                Log.inference.error("Manifold Mac real-model discovery failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        } else if LaunchArguments.runsMacLocalModelTest {
            // The fixture lives only in the test registry; no files are created
            // and `ScriptedBackend.loadModel` deliberately ignores these URLs.
            // Both formats must be visibly compatible before the UI can prove
            // that RootView dispatches a real load rather than only selecting a
            // switcher row.
            viewModel.modelRegistry.availableModels = Self.macLocalModelFixtures
        }

        // Session restoration resolves saved model IDs against the catalogue.
        // Discover first so a local selection survives cold launch instead of
        // disappearing before the first-run Foundation fallback is considered.
        if !isUITesting || runsIOSRealFoundationTest || runsMacPersistedLocalModelTest {
            do {
                if let persistedLocalFixture {
                    viewModel.modelRegistry.availableModels = [persistedLocalFixture]
                } else {
                    try await viewModel.modelRegistry.refreshAsync()
                }
            } catch {
                viewModel.errorMessage = "Could not discover installed models: \(error.localizedDescription)"
                Log.inference.error("Startup model discovery failed: \(String(describing: error), privacy: .public)")
            }
        }

        // `ChatViewModel` does not fetch the consumer-owned EndpointStore
        // automatically. Populate it before session restoration so a saved
        // endpoint ID can resolve, and before first-run loading so the model
        // switcher is truthful on the first rendered frame.
        do {
            viewModel.setAvailableEndpoints(try await bootstrap.endpointStore.fetchEndpoints())
        } catch {
            Log.persistence.error("Failed to load cloud endpoints: \(String(describing: error), privacy: .public)")
        }

        let sessionManager = SessionManagerViewModel(userDefaults: sessionPreferences)
        await sessionManager.configureAndLoad(bootstrap: bootstrap)

        if let restored = await sessionManager.selectInitialSession() {
            sessionManager.activeSession = restored
            await viewModel.switchToSession(restored)
        } else {
            // do/catch + Log — not `try?` — so a session-creation failure is
            // visible instead of silently leaving the app with no active
            // session (core's own AGENTS.md bootstrap recipe uses `try?`
            // here too; that's a known flaw in the recipe, not a pattern to
            // inherit — see Principle 6, "Errors are visible").
            do {
                let title = LaunchArguments.runsToolApprovalFlow
                    ? "Tool Approval Test"
                    : "New Chat"
                let fresh = try await sessionManager.createSession(title: title)
                sessionManager.activeSession = fresh
                await viewModel.switchToSession(fresh)
            } catch {
                Log.persistence.error("Failed to create the initial session: \(String(describing: error), privacy: .public)")
            }
        }

        let restoredSelection = viewModel.selectedModel != nil || viewModel.selectedEndpoint != nil
        if (!isUITesting || runsIOSRealFoundationTest || runsMacPersistedLocalModelTest), !restoredSelection {
            viewModel.autoSelectFirstRunModel()

            // switchToSession dispatches a restored selection's load itself.
            // Only newly selected first-run/default models need loading here.
            if viewModel.selectedEndpoint != nil {
                await viewModel.loadSelectedEndpoint()
            } else if viewModel.selectedModel != nil {
                await viewModel.loadSelectedModel()
            } else if !runsMacPersistedLocalModelTest {
                // `autoSelectFirstRunModel()` is deliberately one-shot. A
                // previous broken launch may already have consumed its flag,
                // so explicitly retry Foundation when no persisted selection
                // was restored.
                viewModel.loadFoundationModelIfAvailable()
            }
        }

        if LaunchArguments.showsAPIKeyRecovery {
            viewModel.activeError = ChatError(
                kind: .configuration,
                message: "UI test: verify the configured cloud endpoint.",
                recovery: .configureAPIKey
            )
        }

        let environment = AppEnvironment(
            bootstrap: bootstrap,
            viewModel: viewModel,
            sessionManager: sessionManager,
            toolRegistry: toolRegistry,
            toolApprovalGate: toolApprovalGate,
            backgroundIntentHandlerConfiguredAtStartup: backgroundIntentHandlerConfiguredAtStartup
        )
        // Install before returning the composition root to SwiftUI. The
        // readiness stream immediately yields `.ready` for the scripted path,
        // and holds production payloads through idle/loading until a later
        // successful model selection.
        AppIntentsFeature.install(into: environment)
        return environment
    }

    /// Refreshes the model switcher's cloud rows after the endpoint manager
    /// has added, edited, or deleted a record.
    func refreshAvailableEndpoints() async {
        do {
            viewModel.setAvailableEndpoints(try await bootstrap.endpointStore.fetchEndpoints())
        } catch {
            Log.persistence.error("Failed to refresh cloud endpoints: \(String(describing: error), privacy: .public)")
        }
    }

    /// Persists the selected model/endpoint without racing a queued switch.
    func saveSessionState() {
        guard !isSwitchingSession,
              let sessionID = viewModel.activeSession?.id,
              sessionManager.activeSession?.id == sessionID else { return }
        let modelID = viewModel.selectedModel?.id
        let endpointID = viewModel.selectedEndpoint?.id
        sessionStateQueue.enqueue { [self] in
            guard viewModel.activeSession?.id == sessionID,
                  sessionManager.activeSession?.id == sessionID,
                  viewModel.selectedModel?.id == modelID,
                  viewModel.selectedEndpoint?.id == endpointID else { return }
            await viewModel.saveState()
        }
    }

    /// Restores publish their own load intent. The root's selection observer
    /// must only dispatch a new load for a user-originated selection.
    func selectedLoadDidChange() {
        guard !isSwitchingSession else { return }
        let modelID = viewModel.selectedModel?.id
        let endpointID = viewModel.selectedEndpoint?.id
        guard modelID != handledModelID || endpointID != handledEndpointID else { return }
        handledModelID = modelID
        handledEndpointID = endpointID
        if modelID != nil || endpointID != nil { viewModel.dispatchSelectedLoad() }
        saveSessionState()
    }

    func switchToSession(_ session: ChatSession) {
        sessionTransitionGeneration &+= 1
        let generation = sessionTransitionGeneration
        isSwitchingSession = true
        sessionStateQueue.enqueue { [self] in
            guard generation == sessionTransitionGeneration else { return }
            defer {
                if generation == sessionTransitionGeneration { isSwitchingSession = false }
            }
            guard sessionManager.activeSession?.id == session.id else { return }
            await viewModel.saveState()
            guard generation == sessionTransitionGeneration,
                  sessionManager.activeSession?.id == session.id else { return }
            do {
                guard let latest = try await bootstrap.persistenceStores.fetchSession(id: session.id) else {
                    throw ChatPersistenceError.sessionNotFound(session.id)
                }
                guard generation == sessionTransitionGeneration else { return }
                let restoresSelection = viewModel.availableModels.contains { $0.id == latest.selectedModelID }
                    || viewModel.availableEndpoints.contains { $0.id == latest.selectedEndpointID }
                await viewModel.switchToSession(latest)
                guard generation == sessionTransitionGeneration else { return }
                handledModelID = viewModel.selectedModel?.id
                handledEndpointID = viewModel.selectedEndpoint?.id
                // An empty/unresolvable session has no core restoration load;
                // preserve a user choice made while its messages were loading.
                if !restoresSelection, handledModelID != nil || handledEndpointID != nil {
                    viewModel.dispatchSelectedLoad()
                }
            } catch {
                viewModel.errorMessage = "Could not switch conversations: \(error.localizedDescription)"
                Log.persistence.error("Session switch failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Default deterministic turns for ordinary `--uitesting` runs. The
    /// edit/regenerate flows use a separate backend that validates the actual
    /// prompt and history before returning their distinct responses.
    private static var uiTestTurns: [ScriptedBackend.Turn] {
        if LaunchArguments.runsAppIntentToolTurn {
            return [
                .toolCall(
                    name: "set_reminder_intent",
                    arguments: #"{"text":"review the live registry"}"#
                ),
                .tokens(["Reminder", " completed", " through", " the", " live", " registry", "."]),
            ]
        }
        return [
            .tokens(["Hello", " from", " the", " scripted", " UI-test", " backend", "."]),
            .tokens(["Sure", ",", " happy", " to", " help", "."]),
            .tokens(["Got", " it", "."]),
        ]
    }

    /// Small, deterministic local-model catalogue used exclusively by the
    /// macOS UI target. Tiny declared sizes keep the genuine load-plan
    /// path in its allowed state while never requiring an actual model asset.
    private static var macLocalModelFixtures: [ModelInfo] {
        [
            ModelInfo(
                name: "Mac Fixture MLX",
                fileName: "mac-fixture-mlx",
                url: URL(fileURLWithPath: "/tmp/manifold-mac-fixture-mlx"),
                fileSize: 1,
                modelType: .mlx
            ),
            ModelInfo(
                name: "Mac Fixture GGUF",
                fileName: "mac-fixture-gguf.gguf",
                url: URL(fileURLWithPath: "/tmp/manifold-mac-fixture-gguf.gguf"),
                fileSize: 1,
                modelType: .gguf
            ),
        ]
    }

    /// Reads the staged GGUF header without blocking the main actor.
    @concurrent
    private nonisolated static func macRealModelInfos(
        mlxURL: URL,
        ggufURL: URL,
        mlxBytes: UInt64?,
        ggufBytes: UInt64?
    ) async throws -> [ModelInfo] {
        guard let mlxBytes, let ggufBytes else {
            throw MacRealModelDiscoveryError.missingValidatedSizes
        }
        let mlx = ModelInfo(
            name: mlxURL.lastPathComponent
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " "),
            fileName: mlxURL.lastPathComponent,
            url: mlxURL,
            fileSize: mlxBytes,
            modelType: .mlx
        )
        let gguf = try ModelInfo.load(ggufURL: ggufURL)
        guard gguf.fileSize == ggufBytes else {
            throw MacRealModelDiscoveryError.unexpectedGGUFSize
        }
        guard let template = gguf.chatTemplateRaw, !template.isEmpty else {
            throw MacRealModelDiscoveryError.missingGGUFChatTemplate
        }
        return [mlx, gguf]
    }
}

private enum MacRealModelDiscoveryError: LocalizedError {
    case missingValidatedSizes
    case unexpectedGGUFSize
    case missingGGUFChatTemplate

    var errorDescription: String? {
        switch self {
        case .missingValidatedSizes:
            "The Manifold Mac real-model gate did not provide validated model byte sizes."
        case .unexpectedGGUFSize:
            "The staged GGUF size differs from the size validated by the Manifold Mac real-model gate."
        case .missingGGUFChatTemplate:
            "The staged GGUF did not provide a readable embedded chat template."
        }
    }
}
