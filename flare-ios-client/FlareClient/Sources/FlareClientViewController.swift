import UIKit
import DivKit

public class FlareClientViewController: UIViewController, FlareDivActionCallback {

    // Flip to true to trace variable commits while debugging.
    private static let DEBUG_LOG = false

    private final class Mount {
        let region: String
        let container: UIView
        var divKitComponents: DivKitComponents?
        var channel: PhoenixChannelClient.PhoenixChannel?
        var screenName: String?
        var divView: DivView?
        var pendingActions = Set<String>()

        init(region: String, container: UIView) {
            self.region = region
            self.container = container
        }
    }

    private struct BackStackEntry {
        let screenName: String
        let params: [String: Any]?
    }

    public static var EXTRA_WS_URL = "flare_ws_url"
    public static var EXTRA_ENTRY_SCREEN = "flare_entry_screen"
    public static var EXTRA_TOKEN = "flare_token"
    public static var EXTRA_ENTRY_PARAMS = "flare_entry_params"

    private let PREF_TOKEN = "flare_auth_token"
    private let PREF_DARK_MODE = "local_dark_mode"
    public static let PENDING_VAR = "local_flare_pending"

    private static let COLOR_BG_LIGHT = UIColor(red: 244/255, green: 245/255, blue: 249/255, alpha: 1)
    private static let COLOR_BG_DARK  = UIColor(red: 14/255, green: 14/255, blue: 20/255, alpha: 1)

    private var contentMount: Mount!
    private var dockMount: Mount!
    // What the current content screen / show_dock / hide_dock asked for. Overlay errors
    // hide the dock temporarily and then restore THIS value.
    private var dockDesiredVisible = true
    // true if joining flare:dock failed; keeps the dock hidden until a later join succeeds.
    private var dockBroken = false

    private var socket: PhoenixChannelClient.PhoenixSocket?
    public var wsUrl: String = ""
    public var entryScreen: String = "home"
    public var entryParams: [String: Any]?
    public var initialToken: String?

    private var currentContentScreen: String?
    private var currentContentParams: [String: Any]?
    private var backStack = [BackStackEntry]()
    private var initializedLocalVars = Set<String>()
    private var exportedVariableNames = Set<String>()

    private var hasEverLoadedContent = false
    private var isResumingFromBackground = false
    private var reconnectFailureStreak = 0
    private var contentJoinFailureStreak = 0
    private var isClosing = false

    private var transitionOverlay = TransitionOverlayView()
    private var ambientIsland = AmbientIslandView()
        // Colour band under the home indicator so the bottom bar looks flush with the screen edge.
    private let bottomSafeAreaFill = UIView()
    private var dockHiddenObservation: NSKeyValueObservation?
    private var mainStack = UIStackView()
    private let flContent = UIView()
    private let flDock = UIView()
    private var dockBottomHeightConstraint: NSLayoutConstraint?
    private var dockSidebarWidthConstraint: NSLayoutConstraint?
    private var isWideScreen: Bool { traitCollection.horizontalSizeClass == .regular }
    private static let COLOR_BAR_LIGHT = UIColor.white                                            // matches bottom_bar.json (#ffffff)
    private static let COLOR_BAR_DARK  = UIColor(red: 28/255, green: 28/255, blue: 46/255, alpha: 1) // matches bottom_bar.json (#1c1c2e)

    private var divKitComponents: DivKitComponents!
    private var clientPluginEngine: FlareClientPluginEngine!
    private var variablesStorage: DivVariablesStorage!

    // Single source of truth for ALL DivKit global variables. We always commit the
    // whole map, so no single write can ever wipe other variables.
    private var globalVariables = [DivVariableName: DivVariableValue]()
    private var variableTypes = [String: String]()
    private var lifecycleObservers = [NSObjectProtocol]()

    private var cachedConnectionLostLayoutJson: [String: Any]?
    private var connectionLostLayoutLoadAttempted = false
    private var cachedScreenErrorLayoutJson: [String: Any]?
    private var screenErrorLayoutLoadAttempted = false

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers.removeAll()
        socket?.shutdown()
    }

    public static func launch(from presenter: UIViewController, wsUrl: String, entryScreen: String, token: String? = nil, entryParams: [String: Any]? = nil) {
        let vc = FlareClientViewController()
        vc.wsUrl = wsUrl
        vc.entryScreen = entryScreen
        vc.initialToken = token
        vc.entryParams = entryParams
        vc.modalPresentationStyle = .fullScreen
        presenter.present(vc, animated: true)
    }

    // MARK: - Lifecycle

    public override func viewDidLoad() {
        super.viewDidLoad()
        FlareScreenCache.initCache()
        setupUI()
        setupDivKit()
        setupGestures()
        setupLifecycleObservers()
        buildAndConnectSocket(entryScreen: entryScreen)
    }

    private func setupUI() {
        let isDarkMode = UserDefaults.standard.bool(forKey: PREF_DARK_MODE)
        let bgColor = isDarkMode ? Self.COLOR_BG_DARK : Self.COLOR_BG_LIGHT
        let barColor = isDarkMode ? Self.COLOR_BAR_DARK : Self.COLOR_BAR_LIGHT
        view.backgroundColor = bgColor

        flContent.backgroundColor = bgColor
        flContent.clipsToBounds = true
        flContent.setContentHuggingPriority(.defaultLow, for: .vertical)
        flContent.setContentHuggingPriority(.defaultLow, for: .horizontal)
        flContent.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        flContent.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        flDock.backgroundColor = barColor
        flDock.setContentHuggingPriority(.required, for: .vertical)
        flDock.setContentCompressionResistancePriority(.required, for: .vertical)
        // .defaultHigh (750), NOT .required: UIStackView's hiding constraint (1000) must win
        let bottomH = flDock.heightAnchor.constraint(greaterThanOrEqualToConstant: 64)
        bottomH.priority = .defaultHigh
        dockBottomHeightConstraint = bottomH
        let sideW = flDock.widthAnchor.constraint(equalToConstant: 96)
        sideW.priority = .defaultHigh
        dockSidebarWidthConstraint = sideW

        mainStack = UIStackView(arrangedSubviews: [flContent, flDock])
        mainStack.alignment = .fill
        mainStack.distribution = .fill
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mainStack)

        transitionOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transitionOverlay)

        // Island added LAST so it renders above the overlay
        ambientIsland.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(ambientIsland)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            mainStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            ambientIsland.topAnchor.constraint(equalTo: view.topAnchor),
            ambientIsland.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ambientIsland.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            ambientIsland.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            transitionOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            transitionOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            transitionOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transitionOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // Colour band under the home indicator (phone / bottom-dock mode only)
        bottomSafeAreaFill.translatesAutoresizingMaskIntoConstraints = false
        bottomSafeAreaFill.backgroundColor = barColor
        view.insertSubview(bottomSafeAreaFill, at: 0)
        NSLayoutConstraint.activate([
            bottomSafeAreaFill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            bottomSafeAreaFill.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomSafeAreaFill.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomSafeAreaFill.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        dockHiddenObservation = flDock.observe(\.isHidden, options: [.initial, .new]) { [weak self] dock, _ in
            guard let self = self else { return }
            self.bottomSafeAreaFill.isHidden = self.isWideScreen || dock.isHidden
        }

        contentMount = Mount(region: "content", container: flContent)
        dockMount = Mount(region: "dock", container: flDock)

        transitionOverlay.ambientIsland = ambientIsland
        transitionOverlay.onSignOut = { [weak self] in self?.clearStorage() }
        transitionOverlay.onErrorShown = { [weak self] in self?.suspendDock() }
        transitionOverlay.onErrorHidden = { [weak self] in self?.restoreDock() }

        updateResponsiveDockLayout()
        ambientIsland.setupInitialHeroState()
    }

    /// Phone / compact width: dock at the bottom. Regular width (iPad): dock as a left sidebar.
    private func updateResponsiveDockLayout() {
        let wide = isWideScreen
        mainStack.axis = wide ? .horizontal : .vertical

        mainStack.removeArrangedSubview(flDock)
        mainStack.removeArrangedSubview(flContent)
        if wide {
            mainStack.addArrangedSubview(flDock)
            mainStack.addArrangedSubview(flContent)
        } else {
            mainStack.addArrangedSubview(flContent)
            mainStack.addArrangedSubview(flDock)
        }

        dockBottomHeightConstraint?.isActive = !wide
        dockSidebarWidthConstraint?.isActive = wide
        bottomSafeAreaFill.isHidden = wide || flDock.isHidden

        if variablesStorage != nil, variableTypes["local_wide_screen"] != nil {
            updateVariable(name: "local_wide_screen", value: wide)
        }
    }

    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.horizontalSizeClass != traitCollection.horizontalSizeClass {
            updateResponsiveDockLayout()
        }
    }

    private func setupGestures() {
        let edgePan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleScreenEdgePan(_:)))
        edgePan.edges = .left
        view.addGestureRecognizer(edgePan)
    }

    @objc private func handleScreenEdgePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        if recognizer.state == .ended {
            handleBack()
        }
    }

    private func setupDivKit() {
        variablesStorage = DivVariablesStorage()
        let isDarkMode = UserDefaults.standard.bool(forKey: PREF_DARK_MODE)
        globalVariables[DivVariableName(rawValue: Self.PENDING_VAR)] = .bool(false)
        globalVariables[DivVariableName(rawValue: "local_dark_mode")] = .bool(isDarkMode)
        variableTypes[Self.PENDING_VAR] = "boolean"
        variableTypes["local_dark_mode"] = "boolean"
        initializedLocalVars.insert("local_dark_mode")
        globalVariables[DivVariableName(rawValue: "local_wide_screen")] = .bool(isWideScreen)
        variableTypes["local_wide_screen"] = "boolean"
        initializedLocalVars.insert("local_wide_screen")
        commitVariables(triggerUpdate: false)

        let paneContext = NativePaneContextImpl(controller: self)
        let customBlockFactory = FlareNativePaneAdapter(paneContext: paneContext)

        // One DivKitComponents per mount, ALL sharing the same variablesStorage.
        // Each has its own handler tagged with its region, so taps route deterministically.
        divKitComponents = DivKitComponents(
            divCustomBlockFactory: customBlockFactory,
            urlHandler: FlareDivActionHandler(callback: self, region: "content"),
            variablesStorage: variablesStorage
        )
        contentMount.divKitComponents = divKitComponents

        dockMount.divKitComponents = DivKitComponents(
            divCustomBlockFactory: customBlockFactory,
            urlHandler: FlareDivActionHandler(callback: self, region: "dock"),
            variablesStorage: variablesStorage
        )

        let pluginContext = PluginContextImpl(controller: self)
        clientPluginEngine = FlareClientPluginEngine(
            host: self,
            context: pluginContext,
            livenessCheck: { [weak self] screenName in
                guard let self = self else { return false }
                return screenName == self.contentMount.screenName || screenName == self.dockMount.screenName
            },
            actionFirer: { [weak self] actionName, originScreen in
                guard let self = self else { return }
                var target = self.contentMount!
                if let origin = originScreen, origin != self.contentMount.screenName, origin == self.dockMount.screenName {
                    target = self.dockMount
                }
                self.handleResolvedAction(eventType: actionName, payload: ["flare_action": actionName], sourceMount: target)
            },
            setVariable: { [weak self] name, value in
                self?.updateVariable(name: name, value: value)
            }
        )
    }

    // MARK: - Socket

    private func buildAndConnectSocket(entryScreen: String) {
        if let token = initialToken {
            UserDefaults.standard.set(token, forKey: PREF_TOKEN)
        }
        let storedToken = UserDefaults.standard.string(forKey: PREF_TOKEN)

        var builder = PhoenixChannelClient.PhoenixSocket.Builder(endpointBase: wsUrl)
            .timeout(10_000)
            .heartbeatIntervalMs(30_000)
            .decoder(FlareMessageDecoder())

        if let token = storedToken {
            builder = builder.param(key: "token", value: token)
        }

        socket = builder.build()

        _ = socket?.onOpen { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.reconnectFailureStreak = 0
                self.joinDock()
                if self.transitionOverlay.isVisible && self.hasEverLoadedContent {
                    self.retryCurrentScreen()
                } else if self.transitionOverlay.isVisible {
                    self.showLoadingOverlay()
                    self.retryCurrentScreen()
                }
            }
        }

        _ = socket?.onClose { [weak self] code, _ in
            DispatchQueue.main.async {
                self?.clearAllPendingActions()
                if code != 1000 { self?.handleConnectionFailure("Connection lost. Reconnecting…") }
            }
        }

        _ = socket?.onError { [weak self] _ in
            DispatchQueue.main.async {
                self?.clearAllPendingActions()
                self?.handleConnectionFailure("Connection error. Please check your network.")
            }
        }

        socket?.connect()
        navigateTo(screenName: entryScreen, params: entryParams)
    }

    /// Android: show(onRetry, hasEverLoadedContent ? null : noop). Before the first
    /// successful load, a higher-level fallback owns the timeout escalation.
    private func showLoadingOverlay() {
        let timeoutOverride: (() -> Void)? = hasEverLoadedContent ? nil : { }
        transitionOverlay.show(
            onRetry: { [weak self] in self?.retryCurrentScreen() },
            onTimeoutOverride: timeoutOverride
        )
    }

    // MARK: - Navigation

    public func navigateTo(screenName: String, params: [String: Any]? = nil) {
        if let currentChan = contentMount.channel {
            currentChan.leave()
            contentMount.channel = nil
        }
        clearPendingForMount(contentMount)

        transitionOverlay.resetFallback()
        showLoadingOverlay()

        if screenName != currentContentScreen {
            if let cur = currentContentScreen {
                backStack.append(BackStackEntry(screenName: cur, params: currentContentParams))
            }
            contentMount.divView = nil
        }
        currentContentScreen = screenName
        currentContentParams = params

        joinChannel(mount: contentMount, screenName: screenName, params: params)
    }

    public func handleBack() {
        if transitionOverlay.isVisible {
            transitionOverlay.hide()
        }
        if !backStack.isEmpty {
            let prev = backStack.removeLast()
            navigateBack(screenName: prev.screenName, params: prev.params)
        } else {
            closeScreen()
        }
    }

    private func navigateBack(screenName: String, params: [String: Any]?) {
        if let currentChan = contentMount.channel {
            currentChan.leave()
            contentMount.channel = nil
        }
        contentMount.divView = nil
        clearPendingForMount(contentMount)

        transitionOverlay.resetFallback()
        showLoadingOverlay()

        currentContentScreen = screenName
        currentContentParams = params
        joinChannel(mount: contentMount, screenName: screenName, params: params)
    }

    private func closeScreen() {
        if isClosing { return }
        isClosing = true
        contentMount.channel?.leave()
        contentMount.channel = nil
        dockMount.channel?.leave()
        dockMount.channel = nil
        socket?.shutdown()
        socket = nil
        dismiss(animated: true)
    }

    /// Joins "flare:dock" once per socket (and again after reconnect / token rebuild).
    private func joinDock() {
        if dockMount.channel == nil || dockMount.channel!.isClosed {
            dockBroken = false
            joinChannel(mount: dockMount, screenName: "dock", params: nil)
        }
    }

    /// Adds our cached layout hash to a COPY of the join params (never pollutes back stack / entry params).
    private func withLayoutHash(screenName: String, params: [String: Any]?) -> [String: Any]? {
        guard let hash = FlareScreenCache.getHash(screenName) else { return params }
        var copy = params ?? [:]
        copy["_layout_hash"] = hash
        return copy
    }

    private func joinChannel(mount: Mount, screenName: String, params: [String: Any]?) {
        mount.screenName = screenName
        let topic = "flare:\(screenName)"
        let chan = socket?.channel(topic, chanParams: withLayoutHash(screenName: screenName, params: params))
        mount.channel = chan

        _ = chan?.on(event: "init") { [weak self] payload, _, _ in
            DispatchQueue.main.async { self?.handleInit(envelope: payload, region: mount.region) }
        }
        _ = chan?.on(event: "patch") { [weak self] payload, _, _ in
            DispatchQueue.main.async { self?.handlePatch(envelope: payload, region: mount.region) }
        }
        _ = chan?.on(event: "layout_update") { [weak self] payload, _, _ in
            DispatchQueue.main.async { self?.handleLayoutUpdate(envelope: payload, region: mount.region) }
        }

        chan?.join()
            .receive("ok") { [weak self] _, _, _ in
                DispatchQueue.main.async {
                    if mount.region == "content" { self?.contentJoinFailureStreak = 0 }
                }
            }
            .receive("error") { [weak self] payload, _, _ in
                DispatchQueue.main.async {
                    self?.handleJoinFailure(screenName: screenName, region: mount.region, payload: payload)
                }
            }
            .receive("timeout") { [weak self] _, _, _ in
                DispatchQueue.main.async {
                    self?.handleJoinFailure(screenName: screenName, region: mount.region, payload: nil)
                }
            }
    }

    private func lookupMount(_ region: String) -> Mount? {
        switch region {
        case "content": return contentMount
        case "dock": return dockMount
        default: return nil
        }
    }

    // MARK: - Server messages

    private func handleInit(envelope: [String: Any], region: String) {
        guard let m = lookupMount(region) else { return }
        if region == "dock" && dockBroken {
            dockBroken = false
            setDockVisible(dockDesiredVisible)
        }
        var parsed = FlareEnvelope.fromInit(envelope)

        // ══ LAYOUT HASH CACHE ══
        // The server already authenticated/authorized us. Cached layout is used ONLY when the
        // server says layout_cached AND its hash equals ours. "state" is never cached.
        let cacheKey = parsed.screen.isEmpty ? (m.screenName ?? "") : parsed.screen

        if parsed.layoutCached {
            if let cached = FlareScreenCache.get(cacheKey),
               let serverHash = parsed.layoutHash,
               serverHash == cached.hash {
                parsed.layout = cached.layout
                parsed.variables = FlareEnvelope.parseVariables(cached.variables)
            } else {
                // Self-heal: rejoin once WITHOUT the hash => server sends everything.
                FlareScreenCache.invalidate(cacheKey)
                m.channel?.leave()
                m.channel = nil
                joinChannel(mount: m,
                            screenName: m.screenName ?? cacheKey,
                            params: region == "content" ? currentContentParams : nil)
                return
            }
        } else if let serverHash = parsed.layoutHash, let layout = parsed.layout {
            FlareScreenCache.put(cacheKey, hash: serverHash, layout: layout,
                                 variables: envelope["variables"] as? [[String: Any]])
        } else {
            FlareScreenCache.invalidate(cacheKey)
        }

        // Step 1: variable definitions (taken from parsed.variables so cache HITs work too)
        for def in parsed.variables {
            variableTypes[def.name] = def.type
            if def.name == Self.PENDING_VAR { continue }
            if def.name.hasPrefix("local_") && initializedLocalVars.contains(def.name) { continue }
            if def.name.hasPrefix("local_") { initializedLocalVars.insert(def.name) }
            registerVariable(name: def.name, type: def.type, value: def.value, commit: false)
            if def.exported { exportedVariableNames.insert(def.name) }
        }

        // Step 2: live server state (null = removal, ignored like Android/Web)
        if let state = parsed.state {
            for (k, v) in state where !(v is NSNull) {
                updateVariable(name: k, value: v, commit: false)
            }
        }

        guard let layout = parsed.layout else {
            commitVariables(triggerUpdate: true)
            if region == "content" {
                showScreenErrorFallback(mount: m, message: "Server sent empty layout for screen: \(currentContentScreen ?? "")", onRetry: { [weak self] in self?.retryCurrentScreen() })
            }
            return
        }

        registerActionPendingVars(layoutJson: layout, commit: false)
        commitVariables(triggerUpdate: true)

        if region == "content", let dockVisible = parsed.dock {
            setDockVisible(dockVisible)
        }

        // Step 3: render. We deliberately do NOT inject card["variables"] — that creates
        // card-scoped variables which shadow the global storage (Android/Web never do it).
        let rendered = renderLayout(layout, into: m) { [weak self] in
            guard let self = self, region == "content" else { return }
            self.hasEverLoadedContent = true
            self.isResumingFromBackground = false
            self.reconnectFailureStreak = 0
            self.contentJoinFailureStreak = 0
            self.transitionOverlay.resetFallback()
            self.transitionOverlay.hide()
            self.ambientIsland.flyToTop()
        }

        if !rendered && region == "content" {
            showScreenErrorFallback(mount: m, message: "Error rendering layout", onRetry: { [weak self] in self?.retryCurrentScreen() })
        }

        FlareServerDirectiveHandler.execute(
            envelope: envelope,
            viewController: self,
            navigate: { [weak self] s, p in self?.navigateTo(screenName: s, params: p) },
            storeToken: { [weak self] t in self?.storeToken(t) },
            clearStorage: { [weak self] in self?.clearStorage() },
            haptic: { [weak self] s in self?.triggerHaptic(s) }
        )
    }

    /// Adds the new DivView on top and removes the old views only once the new one has rendered.
    @discardableResult
    private func renderLayout(_ layout: [String: Any], into target: Mount, onReady: (() -> Void)? = nil) -> Bool {
        let components = target.divKitComponents ?? divKitComponents!
        let factory = FlareDivViewFactory(divKitComponents: components)
        let oldViews = target.container.subviews
        var created: DivView?
        do {
            let divView = try factory.createView(layoutJson: layout) {
                // Ignore if a newer view has already replaced this one.
                guard let created = created, target.divView === created else { return }
                oldViews.forEach { $0.removeFromSuperview() }
                onReady?()
            }
            created = divView

            divView.translatesAutoresizingMaskIntoConstraints = false
            target.container.addSubview(divView)
            NSLayoutConstraint.activate([
                divView.topAnchor.constraint(equalTo: target.container.topAnchor),
                divView.leadingAnchor.constraint(equalTo: target.container.leadingAnchor),
                divView.trailingAnchor.constraint(equalTo: target.container.trailingAnchor),
                divView.bottomAnchor.constraint(equalTo: target.container.bottomAnchor)
            ])
            target.divView = divView
            return true
        } catch {
            return false
        }
    }

    private func registerActionPendingVars(layoutJson: [String: Any], commit: Bool = true) {
        var actions = Set<String>()
        extractFlareActions(obj: layoutJson, found: &actions)
        for action in actions {
            let varName = "local_flare_pending_\(action)"
            variableTypes[varName] = "boolean"
            let key = DivVariableName(rawValue: varName)
            if globalVariables[key] == nil {
                globalVariables[key] = .bool(false)
            }
        }
        if commit && !actions.isEmpty {
            commitVariables(triggerUpdate: false)
        }
    }

    private func extractFlareActions(obj: Any, found: inout Set<String>) {
        if let dict = obj as? [String: Any] {
            if let action = dict["flare_action"] as? String, !action.isEmpty {
                found.insert(action)
            }
            // Current form: "url": "flare://action?flare_action=go_back&..."
            // Regex, NOT URLComponents(string:) — that returns nil when the URL contains @{...}.
            if let urlStr = dict["url"] as? String,
               urlStr.hasPrefix("flare://action"),
               let range = urlStr.range(of: #"[?&]flare_action=[^&]+"#, options: .regularExpression) {
                let matched = String(urlStr[range])
                if let eq = matched.firstIndex(of: "=") {
                    let raw = String(matched[matched.index(after: eq)...])
                    let decoded = raw.removingPercentEncoding ?? raw
                    if !decoded.isEmpty && !decoded.contains("@{") { found.insert(decoded) }
                }
            }
            for (_, value) in dict {
                extractFlareActions(obj: value, found: &found)
            }
        } else if let arr = obj as? [Any] {
            for item in arr {
                extractFlareActions(obj: item, found: &found)
            }
        }
    }

    private func handlePatch(envelope: [String: Any], region: String) {
        guard let m = lookupMount(region) else { return }

        if let state = envelope["state"] as? [String: Any] {
            for (k, v) in state where !(v is NSNull) {
                updateVariable(name: k, value: v, commit: false)
            }
            commitVariables(triggerUpdate: true)
        }
        clearPendingForMount(m)

        FlareServerDirectiveHandler.execute(
            envelope: envelope,
            viewController: self,
            navigate: { [weak self] s, p in self?.navigateTo(screenName: s, params: p) },
            storeToken: { [weak self] t in self?.storeToken(t) },
            clearStorage: { [weak self] in self?.clearStorage() },
            haptic: { [weak self] s in self?.triggerHaptic(s) }
        )
    }

    /// Hot reload: new layout, PRESERVE live variable values (Android/Web parity).
    private func handleLayoutUpdate(envelope: [String: Any], region: String) {
        guard let m = lookupMount(region) else { return }
        let parsed = FlareEnvelope.fromLayoutUpdate(envelope)

        let luKey = parsed.screen.isEmpty ? (m.screenName ?? "") : parsed.screen
        if let serverHash = parsed.layoutHash, let layout = parsed.layout {
            FlareScreenCache.put(luKey, hash: serverHash, layout: layout,
                                 variables: envelope["variables"] as? [[String: Any]])
        } else {
            FlareScreenCache.invalidate(luKey)
        }

        clearPendingForMount(m)
        globalVariables[DivVariableName(rawValue: Self.PENDING_VAR)] = .bool(false)

        // Register ONLY brand-new variables; never overwrite live values with defaults.
        for def in parsed.variables {
            variableTypes[def.name] = def.type
            if globalVariables[DivVariableName(rawValue: def.name)] == nil {
                registerVariable(name: def.name, type: def.type, value: def.value, commit: false)
            }
            if def.exported { exportedVariableNames.insert(def.name) }
        }

        guard let layout = parsed.layout else {
            commitVariables(triggerUpdate: true)
            return
        }

        registerActionPendingVars(layoutJson: layout, commit: false)
        commitVariables(triggerUpdate: true)
        renderLayout(layout, into: m)
    }

    // MARK: - Actions (FlareDivActionCallback)

    private func findMount(region: String?, view: UIView?) -> Mount {
        if let region = region {
            if region == "content" { return contentMount }
            if region == "dock" { return dockMount }
        }
        guard let view = view else { return contentMount }
        if let divView = dockMount.divView, view === divView || view.isDescendant(of: divView) { return dockMount }
        if view.isDescendant(of: dockMount.container) { return dockMount }
        return contentMount
    }

    public func onAction(actionType: String, payload: [String: Any], region: String?, view: UIView?) {
        let sourceMount = findMount(region: region, view: view)
        handleResolvedAction(eventType: actionType, payload: payload, sourceMount: sourceMount)
    }

    public func onClientTask(taskId: String, params: [String: Any]) {
        FlareClientTaskEngine.dispatch(host: self, taskId: taskId, params: params)
    }

    public func onClientPlugin(pluginId: String, invocation: [String: Any], region: String?, view: UIView?) {
        let sourceMount = findMount(region: region, view: view)
        clientPluginEngine.dispatch(
            pluginId: pluginId,
            resultVar: invocation["result_var"] as? String ?? "",
            params: invocation["params"] as? [String: Any],
            expectFields: invocation["expect_fields"] as? [String],
            onSuccess: invocation["on_success"] as? String,
            onError: invocation["on_error"] as? String,
            onCancel: invocation["on_cancel"] as? String,
            timeoutMsOverride: invocation["timeout_ms"] as? TimeInterval,
            originScreenName: sourceMount.screenName ?? currentContentScreen
        )
    }

    private func handleResolvedAction(eventType: String, payload: [String: Any], sourceMount: Mount) {
        if eventType == "toggle_dark_mode" {
            let next = !UserDefaults.standard.bool(forKey: PREF_DARK_MODE)
            UserDefaults.standard.set(next, forKey: PREF_DARK_MODE)
            updateVariable(name: "local_dark_mode", value: next)
            let newColor = next ? Self.COLOR_BG_DARK : Self.COLOR_BG_LIGHT
            view.backgroundColor = newColor
            contentMount.container.backgroundColor = newColor
            dockMount.container.backgroundColor = next ? Self.COLOR_BAR_DARK : Self.COLOR_BAR_LIGHT
            bottomSafeAreaFill.backgroundColor = next ? Self.COLOR_BAR_DARK : Self.COLOR_BAR_LIGHT
            return
        }

        // Legacy native-only actions are never sent to the server (Web parity).
        if let nativeAction = payload["local_flare_native_action"] as? String {
            print("[Flare] local_flare_native_action '\(nativeAction)' is not supported — use flare://clientplugin")
            return
        }

        if sourceMount.pendingActions.contains(eventType) { return }
        sourceMount.pendingActions.insert(eventType)
        updateVariable(name: "local_flare_pending_\(eventType)", value: true)

        // No channel => never leave the button locked forever.
        guard let channel = sourceMount.channel else {
            releasePendingAction(mount: sourceMount, eventType: eventType)
            return
        }

        let eventPayload: [String: Any] = [
            "screen": sourceMount.screenName ?? "",
            "type": eventType,
            "payload": payload
        ]

        channel.push(event: "event", payload: eventPayload)
            .receive("ok") { [weak self] _, _, _ in
                DispatchQueue.main.async { self?.releasePendingAction(mount: sourceMount, eventType: eventType) }
            }
            .receive("error") { [weak self] _, _, _ in
                DispatchQueue.main.async { self?.releasePendingAction(mount: sourceMount, eventType: eventType) }
            }
            .receive("timeout") { [weak self] _, _, _ in
                DispatchQueue.main.async { self?.releasePendingAction(mount: sourceMount, eventType: eventType) }
            }
    }

        // MARK: - Dock visibility

    /// Wanted visibility from router `dock:`, show_dock/hide_dock directives and tasks.
    public func setDockVisible(_ visible: Bool) {
        dockDesiredVisible = visible
        applyDockHidden(!visible)
    }

    public func showDock() { setDockVisible(true) }
    public func hideDock() { setDockVisible(false) }

    // Overlay error states: hide temporarily, then restore what the screen wanted.
    private func suspendDock() { applyDockHidden(true) }
    private func restoreDock() { applyDockHidden(!dockDesiredVisible) }

    private func applyDockHidden(_ hidden: Bool) {
        UIView.animate(withDuration: 0.25) {
            self.dockMount.container.isHidden = hidden || self.dockBroken
            self.view.layoutIfNeeded()
        }
    }

    // MARK: - Token / session / haptics

    public func storeToken(_ token: String) {
        let isFirstToken = UserDefaults.standard.string(forKey: PREF_TOKEN) == nil
        UserDefaults.standard.set(token, forKey: PREF_TOKEN)

        if isFirstToken {
            let screenToRejoin = currentContentScreen ?? entryScreen
            if let chan = contentMount.channel {
                chan.leave()
                contentMount.channel = nil
            }
            dockMount.channel?.leave()
            dockMount.channel = nil
            socket?.shutdown()
            socket = nil

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self, !self.isClosing else { return }
                self.buildAndConnectSocket(entryScreen: screenToRejoin)
            }
        }
    }

    public func clearStorage() {
        UserDefaults.standard.removeObject(forKey: PREF_TOKEN)
        closeScreen()
    }

    public func triggerHaptic(_ style: String) {
        switch style {
        case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "error":   UINotificationFeedbackGenerator().notificationOccurred(.error)
        case "light":   UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "heavy":   UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        case "medium":  UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        default:        UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    // MARK: - DivKit variable management

    private func registerVariable(name: String, type: String?, value: Any?, commit: Bool = true) {
        globalVariables[DivVariableName(rawValue: name)] = parseDivVariable(type: type, value: value)
        if commit { commitVariables(triggerUpdate: false) }
    }

    public func updateVariable(name: String, value: Any?, commit: Bool = true) {
        globalVariables[DivVariableName(rawValue: name)] = parseDivVariable(type: variableTypes[name], value: value)
        if commit { commitVariables(triggerUpdate: true) }

        if exportedVariableNames.contains(name) {
            FlareExportedVariables.set(name: name, value: value)
        }
    }

    /// ALWAYS commits the full map, so a write can never wipe other variables.
    private func commitVariables(triggerUpdate: Bool) {
        if Self.DEBUG_LOG {
            print("[Flare] commit \(globalVariables.count) vars, triggerUpdate=\(triggerUpdate)")
        }
        variablesStorage.set(variables: globalVariables, triggerUpdate: triggerUpdate)
    }

    private func parseDivVariable(type: String?, value: Any?) -> DivVariableValue {
        guard let value = value, !(value is NSNull) else {
            switch type?.lowercased() {
            case "integer": return .integer(0)
            case "number":  return .number(0.0)
            case "boolean": return .bool(false)
            case "dict":    return .dict([:])
            case "array":   return .array([])
            default:        return .string("")
            }
        }

        if let type = type?.lowercased() {
            switch type {
            case "integer":
                if let num = value as? NSNumber { return .integer(num.intValue) }
                if let str = value as? String, let intVal = Int(str) { return .integer(intVal) }
                return .integer(0)
            case "number":
                if let num = value as? NSNumber { return .number(num.doubleValue) }
                if let str = value as? String, let dVal = Double(str) { return .number(dVal) }
                return .number(0.0)
            case "boolean":
                if let num = value as? NSNumber { return .bool(num.boolValue) }
                if let str = value as? String { return .bool(str.lowercased() == "true") }
                return .bool(false)
            case "dict":
                if let dict = value as? [String: Any] { return .dict(toDivDictionary(dict)) }
                return .dict([:])
            case "array":
                if let arr = value as? [Any] { return .array(toDivArray(arr)) }
                return .array([])
            default:
                return .string("\(value)")
            }
        }

        if let dict = value as? [String: Any] {
            return .dict(toDivDictionary(dict))
        } else if let arr = value as? [Any] {
            return .array(toDivArray(arr))
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            } else if CFNumberIsFloatType(num as CFNumber) {
                return .number(num.doubleValue)
            } else {
                return .integer(num.intValue)
            }
        } else if let str = value as? String {
            return .string(str)
        } else {
            return .string("\(value)")
        }
    }

    private func toDivDictionary(_ dict: [String: Any]) -> [String: AnyHashable] {
        var result = [String: AnyHashable]()
        for (k, v) in dict {
            if let nestedDict = v as? [String: Any] {
                result[k] = toDivDictionary(nestedDict)
            } else if let nestedArr = v as? [Any] {
                result[k] = toDivArray(nestedArr)
            } else if let num = v as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    result[k] = num.boolValue
                } else if CFNumberIsFloatType(num as CFNumber) {
                    result[k] = num.doubleValue
                } else {
                    result[k] = num.intValue
                }
            } else if let h = v as? AnyHashable {
                result[k] = h
            } else {
                result[k] = String(describing: v)
            }
        }
        return result
    }

    private func toDivArray(_ arr: [Any]) -> [AnyHashable] {
        return arr.map { item in
            if let nestedDict = item as? [String: Any] {
                return toDivDictionary(nestedDict)
            } else if let nestedArr = item as? [Any] {
                return toDivArray(nestedArr)
            } else if let num = item as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    return num.boolValue
                } else if CFNumberIsFloatType(num as CFNumber) {
                    return num.doubleValue
                } else {
                    return num.intValue
                }
            } else if let h = item as? AnyHashable {
                return h
            } else {
                return String(describing: item)
            }
        }
    }

    // MARK: - Pending locks

    private func releasePendingAction(mount: Mount, eventType: String) {
        mount.pendingActions.remove(eventType)
        updateVariable(name: "local_flare_pending_\(eventType)", value: false)
    }

    private func clearPendingForMount(_ m: Mount) {
        let snapshot = m.pendingActions
        m.pendingActions.removeAll()
        if !snapshot.isEmpty {
            snapshot.forEach { updateVariable(name: "local_flare_pending_\($0)", value: false, commit: false) }
            commitVariables(triggerUpdate: true)
        }
    }

    private func clearAllPendingActions() {
        clearPendingForMount(contentMount)
        clearPendingForMount(dockMount)
        updateVariable(name: Self.PENDING_VAR, value: false)
    }

    // MARK: - Retry / failure handling

    public func retryCurrentScreen() {
        guard let cur = currentContentScreen else { return }
        if let existing = contentMount.channel {
            if existing.isClosed {
                contentMount.channel = nil          // dead object — discard
            } else {
                return                              // joining/errored: it self-rejoins, don't duplicate
            }
        }
        clearPendingForMount(contentMount)
        joinChannel(mount: contentMount, screenName: cur, params: currentContentParams)
    }

    public func retryConnection() {
        reconnectFailureStreak = 0
        contentJoinFailureStreak = 0
        if socket?.isConnected != true { socket?.connect() }

        if transitionOverlay.isVisible {
            showLoadingOverlay()
        } else {
            transitionOverlay.startIslandLoading()
        }
        retryCurrentScreen()
    }

    private func handleConnectionFailure(_ message: String) {
        reconnectFailureStreak += 1
        if !hasEverLoadedContent {
            if reconnectFailureStreak >= 2 {
                isResumingFromBackground = false
                showConnectionLostFallback(message: message, onRetry: { [weak self] in self?.retryCurrentScreen() })
            }
        } else if isResumingFromBackground {
            if reconnectFailureStreak >= 3 {
                isResumingFromBackground = false
                showConnectionLostFallback(message: message, onRetry: { [weak self] in self?.retryCurrentScreen() })
            }
        } else {
            if reconnectFailureStreak >= 3 {
                showConnectionLostFallback(message: message, onRetry: { [weak self] in self?.retryCurrentScreen() })
            } else {
                ambientIsland.setLoading(true)
            }
        }
    }

    private func handleJoinFailure(screenName: String, region: String, payload: [String: Any]?) {
        let reason = payload?["reason"] as? String ?? ""
        if reason == "authentication_required" || reason == "session_expired" || reason == "invalid_token" {
            clearStorage()
        } else if region == "content" {
            contentJoinFailureStreak += 1
            if !hasEverLoadedContent {
                if contentJoinFailureStreak >= 2 {
                    isResumingFromBackground = false
                    showConnectionLostFallback(message: "This screen isn't loading after several attempts.", onRetry: { [weak self] in self?.retryCurrentScreen() })
                }
            } else {
                showScreenErrorFallback(mount: contentMount, message: "Could not load screen: \(screenName)", onRetry: { [weak self] in self?.retryCurrentScreen() })
            }
        } else {
            dockBroken = true
            dockMount.container.isHidden = true
        }
    }

    private func showConnectionLostFallback(message: String?, onRetry: @escaping () -> Void) {
        guard let layoutJson = loadConnectionLostLayoutJson() else {
            ambientIsland.flyToTop()
            transitionOverlay.showError(message: message ?? "Connection problem.", onRetry: onRetry)
            return
        }

        let icon = isResumingFromBackground ? "✨" : "📡"
        let title = isResumingFromBackground ? "Welcome back" : "No internet connection"
        let desc = isResumingFromBackground ? "Resuming your session and syncing..." : (message ?? "Please check your network connection.")

        // Centered hero only before the first screen has ever loaded.
        let shouldSpin = isResumingFromBackground && hasEverLoadedContent
        if isResumingFromBackground {
            if !hasEverLoadedContent { ambientIsland.setupInitialHeroState() }
        } else {
            ambientIsland.flyToTop()
        }

        for n in ["local_connection_lost_icon", "local_connection_lost_title", "local_connection_lost_message"] {
            variableTypes[n] = "string"
        }
        updateVariable(name: "local_connection_lost_icon", value: icon, commit: false)
        updateVariable(name: "local_connection_lost_title", value: title, commit: false)
        updateVariable(name: "local_connection_lost_message", value: desc, commit: true)

        // Already showing the offline screen: text was updated via variables above.
        if transitionOverlay.isConnectionLostVisible {
            transitionOverlay.refreshConnectionLostFallback(loading: shouldSpin)
            return
        }

        let factory = FlareDivViewFactory(divKitComponents: divKitComponents)
        if let v = try? factory.createView(layoutJson: layoutJson) {
            transitionOverlay.showConnectionLostFallback(v)
            if shouldSpin { ambientIsland.setLoading(true) }
        } else {
            transitionOverlay.showError(message: desc, onRetry: onRetry)
        }
    }

    private func showScreenErrorFallback(mount target: Mount, message: String, onRetry: @escaping () -> Void) {
        if target.region == "content" {
            ambientIsland.flyToTop()
            transitionOverlay.hide()
            transitionOverlay.stopIslandLoading()
        }

        guard let layoutJson = loadScreenErrorLayoutJson() else {
            showContentInlineErrorFallback(mount: target, message: message, onRetry: onRetry)
            return
        }

        variableTypes["local_screen_error_message"] = "string"
        updateVariable(name: "local_screen_error_message", value: message)

        let components = target.divKitComponents ?? divKitComponents!
        let factory = FlareDivViewFactory(divKitComponents: components)
        if let v = try? factory.createView(layoutJson: layoutJson) {
            target.container.subviews.forEach { $0.removeFromSuperview() }
            v.translatesAutoresizingMaskIntoConstraints = false
            target.container.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: target.container.topAnchor),
                v.leadingAnchor.constraint(equalTo: target.container.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: target.container.trailingAnchor),
                v.bottomAnchor.constraint(equalTo: target.container.bottomAnchor)
            ])
            target.divView = v
        } else {
            showContentInlineErrorFallback(mount: target, message: message, onRetry: onRetry)
        }
    }

    private func showContentInlineErrorFallback(mount target: Mount, message: String, onRetry: @escaping () -> Void) {
        target.container.subviews.forEach { $0.removeFromSuperview() }
        let label = UILabel()
        label.text = "\(message)\n\n(Tap to retry)"
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .systemRed
        label.isUserInteractionEnabled = true
        label.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onInlineRetryTapped)))
        label.translatesAutoresizingMaskIntoConstraints = false
        target.container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: target.container.topAnchor),
            label.leadingAnchor.constraint(equalTo: target.container.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: target.container.trailingAnchor),
            label.bottomAnchor.constraint(equalTo: target.container.bottomAnchor)
        ])
    }

    @objc private func onInlineRetryTapped() {
        retryCurrentScreen()
    }

    // MARK: - Bundled fallback layouts

    private func loadJsonResource(_ name: String) -> [String: Any]? {
        var bundles: [Bundle] = [
            Bundle.main,
            Bundle(for: FlareClientViewController.self)
        ]
        #if SWIFT_PACKAGE
        // .process("Resources") in Package.swift puts files in the module bundle.
        bundles.insert(Bundle.module, at: 0)
        #endif

        for bundle in bundles {
            if let url = bundle.url(forResource: name, withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return json
            }
        }
        return nil
    }

    private func loadConnectionLostLayoutJson() -> [String: Any]? {
        if cachedConnectionLostLayoutJson != nil || connectionLostLayoutLoadAttempted { return cachedConnectionLostLayoutJson }
        connectionLostLayoutLoadAttempted = true
        cachedConnectionLostLayoutJson = loadJsonResource("connection_lost_screen")
        return cachedConnectionLostLayoutJson
    }

    private func loadScreenErrorLayoutJson() -> [String: Any]? {
        if cachedScreenErrorLayoutJson != nil || screenErrorLayoutLoadAttempted { return cachedScreenErrorLayoutJson }
        screenErrorLayoutLoadAttempted = true
        cachedScreenErrorLayoutJson = loadJsonResource("screen_error_screen")
        return cachedScreenErrorLayoutJson
    }

    // MARK: - App lifecycle & contexts

    private func deriveBaseHttpUrl() -> String? {
        guard !wsUrl.isEmpty else { return nil }
        var base = wsUrl
        if base.hasPrefix("wss://") {
            base = "https://" + String(base.dropFirst(6))
        } else if base.hasPrefix("ws://") {
            base = "http://" + String(base.dropFirst(5))
        }
        if let r = base.range(of: "/socket") {
            return String(base[..<r.lowerBound])
        }
        return base
    }

    private func setupLifecycleObservers() {
        let bg = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isResumingFromBackground = true
            self?.socket?.onActivityPause()
        }
        let fg = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if self.socket?.isConnected != true {
                if self.isResumingFromBackground {
                    self.showConnectionLostFallback(message: nil, onRetry: { [weak self] in self?.retryCurrentScreen() })
                }
                self.socket?.onActivityResume()
            } else {
                self.isResumingFromBackground = false
                if self.transitionOverlay.isVisible {
                    self.transitionOverlay.resetFallback()
                    self.transitionOverlay.hide()
                }
            }
        }
        lifecycleObservers = [bg, fg]
    }

    private class PluginContextImpl: FlareClientPluginContext {
        private weak var controller: FlareClientViewController?
        init(controller: FlareClientViewController) { self.controller = controller }
        func getAuthToken() -> String? { UserDefaults.standard.string(forKey: "flare_auth_token") }
        func getBaseHttpUrl() -> String? { controller?.deriveBaseHttpUrl() }
        func getScreenName() -> String? { controller?.currentContentScreen }
        func notifyAuthFailure() { controller?.clearStorage() }
    }

    private class NativePaneContextImpl: FlareNativePaneContext {
        private weak var controller: FlareClientViewController?
        init(controller: FlareClientViewController) { self.controller = controller }
        func getScreenName() -> String? { controller?.currentContentScreen }
        func getAuthToken() -> String? { UserDefaults.standard.string(forKey: "flare_auth_token") }
        func getBaseHttpUrl() -> String? { controller?.deriveBaseHttpUrl() }
        func notifyAuthFailure() { controller?.clearStorage() }
        func setVariable(name: String, value: Any) { controller?.updateVariable(name: name, value: value) }
        func fireAction(actionName: String, payload: [String: Any]?) {
            guard let c = controller else { return }
            var data = payload ?? [:]
            data["flare_action"] = actionName
            c.handleResolvedAction(eventType: actionName, payload: data, sourceMount: c.contentMount)
        }
    }
}