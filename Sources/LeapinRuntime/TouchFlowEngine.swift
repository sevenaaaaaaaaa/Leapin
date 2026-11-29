import Foundation
import LeapinScript
import Combine
import LeapinCore
import LeapinPolicy
import LeapinNet
import LeapinIntegrations
import LeapinControl

public enum EngineState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case failed(String)

    public var label: String {
        switch self {
        case .stopped: return "已停止"
        case .starting: return "启动中"
        case .running: return "运行中"
        case .failed(let m): return "错误：\(m)"
        }
    }
}

public struct EngineStats: Sendable, Equatable {
    public var bytesIn: Int = 0
    public var bytesOut: Int = 0
    public var connections: Int = 0
    public var blocked: Int = 0
    /// 经过大气层判定的请求总数（放行建立 + 拦截 + 拨号失败，每条连接只记一次）。
    public var inspected: Int = 0
    /// 拦截按净化分类的累计数（"广告" / "追踪" / "遥测" / "攻击" / 自定义 / "其它拦截"）。
    public var blockedByCategory: [String: Int] = [:]
    public var captures: Int = 0
    public var requests: Int = 0
    public var startedAt: Date?
}

/// Glue layer: builds the policy + proxy + DNS stack for the active profile.
@MainActor
public final class LeapinEngine: ObservableObject {
    public static let shared = LeapinEngine()

    @Published public private(set) var state: EngineState = .stopped
    @Published public private(set) var profile: Profile
    @Published public private(set) var flows: [FlowEvent] = []
    @Published public private(set) var captures: [CapturedRequest] = []
    @Published public private(set) var logs: [LogEntry] = []
    @Published public private(set) var stats = EngineStats()
    @Published public private(set) var ruleTraceCount: Int = 0
    @Published public var lastError: String?
    @Published public var systemProxyActive: Bool = false
    @Published public var adblockActive: Bool = false
    @Published public var mitmActive: Bool = false

    @Published public private(set) var executionKernel: ExecutionKernel = .native
    @Published public private(set) var configurationBusy = false
    public let managedKernel = ManagedMihomo()
    private var startGeneration = UUID()

    public let store: ProfileStore
    /// P2 device identity + content-addressed version history for this store.
    public let syncService: ProfileSyncService
    /// Version recording runs off the control/UI path: the first identity
    /// access may touch the Keychain (or its 0600 file fallback), and a save
    /// must never wait on that.
    private let syncRecordQueue = DispatchQueue(label: "com.leapin.sync.record", qos: .utility)
    private var proxies: [ProxyServer] = []
    /// The primary mixed-port listener (kept for introspection helpers).
    private var proxy: ProxyServer? { proxies.first }
    private var dnsServer: DNSServer?
    private var resolver: DNSResolver?
    private var ruleEngine: RuleEngine?
    /// Rule-set members from the last successful load. Kept after a stop so the
    /// editor and /v1/explain can still resolve references while the engine is down.
    private var loadedRuleSets: [String: [Rule]]?
    /// Rules added from a connection or a capture row. Evaluated ahead of the profile's
    /// rules, never written to the profile, dropped when the app quits.
    public private(set) var temporaryRules: [Rule] = []
    private var adblock: AdBlockEngine?
    /// Compiled HTTP rewrite rules for the running profile. The box lets the UI swap
    /// them without restarting the proxy.
    public private(set) var rewriteBox: RewriteBox?
    /// Scripts for the running profile. Swapped in place, like the rewrite rules.
    public private(set) var scriptBox: ScriptBox?
    private lazy var scriptHost = EngineScriptHost()
    private var ca: CertificateAuthority?
    private var healthProber: HealthProber?
    /// Serializes bandwidth tests: one node saturated at a time, everything else
    /// gets a clear 503 instead of contending for the same pipe. MainActor-isolated.
    private var speedTestRunning = false
    private let sink = EngineSink()
    private var logObserverInstalled = false

    // MARK: - Control plane (P1)

    private var controlServer: ControlServer?
    private var controlStartedAt: Date?
    private var controlEventSeq = 0
    /// Set while a control-triggered restart runs so the HTTP response is not cut
    /// by tearing down the listener that is serving it.
    private var keepControlServerOnTeardown = false
    private var routerBox: RouterBox?
    private var resolverBox: ResolverBox?
    private var blockerBox: BlockerBox?

    public init(store: ProfileStore = .shared) {
        self.store = store
        self.syncService = ProfileSyncService(root: store.root, profileStore: store)
        self.profile = store.activeProfile()
        sink.engine = self
        installLogObserver()
        executionKernel = (try? store.kernelSource(for: profile.id))?.kernel ?? .native
        managedKernel.onUnexpectedExit = { [weak self] message in
            guard let self, self.executionKernel == .mihomo,
                  self.state == .running || self.state == .starting else { return }
            self.lastError = message
            self.rollbackSystemProxyIfNeeded()
            self.teardown()
            self.state = .failed(message)
        }
    }

    private func installLogObserver() {
        guard !logObserverInstalled else { return }
        logObserverInstalled = true
        LPLog.shared.addObserver { [weak self] entry in
            Task { @MainActor in
                guard let self else { return }
                self.logs.append(entry)
                // Hysteresis: trimming on every append meant an O(n) memmove per line.
                if self.logs.count > 1800 { self.logs.removeFirst(self.logs.count - 1500) }
            }
        }
    }

    // MARK: - Lifecycle

    public func start() async {
        guard state != .running, state != .starting else { return }
        state = .starting
        let generation = UUID()
        startGeneration = generation
        lastError = nil
        do {
            let source = try store.kernelSource(for: profile.id)
            executionKernel = source?.kernel ?? .native
            // A port already held by someone else has to stop the start with a name.
            // Binding on top of another listener is how "it started but nothing
            // works" happens, so this runs before any kernel is spawned.
            let requested = Self.portRequests(for: profile, kernel: executionKernel)
            let own = Self.ownPIDs(managedKernel.childPID)
            let audit = await Task.detached(priority: .userInitiated) { PortAudit.report(requested, excluding: own) }.value
            if let summary = audit.summary { throw LeapinError.connectionFailed(summary) }
            var routingProfile = profile
            if let source, source.kernel == .mihomo {
                guard !profile.general.mitmEnabled else {
                    throw LeapinError.unsupported("Mihomo 模式暂不支持 HTTPS 解密；请关闭解密后启动")
                }
                let port = try await managedKernel.start(source: source.clash,
                    directory: store.root.appendingPathComponent("kernel-runtime/\(UUID().uuidString)"))
                guard startGeneration == generation, state == .starting else { throw CancellationError() }
                for (group, member) in source.selections ?? [:] {
                    try await selectManagedPolicy(group: group, member: member, persist: false)
                }
                routingProfile.outbounds = [.direct, .reject,
                    OutboundConfig(name: "Mihomo", type: .socks5, host: "127.0.0.1", port: port)]
                routingProfile.groups = []
                routingProfile.rules = [Rule(kind: .match, value: "", policy: "Mihomo")]
            }
            let ruleSets = executionKernel == .native
                ? await RuleSetLoader.load(sources: ruleSetSources(for: profile), cacheDirectory: store.cacheDirectory) : [:]
            guard startGeneration == generation, state == .starting else { throw CancellationError() }
            loadedRuleSets = ruleSets
            // Temporary rules live ahead of the profile's own list while the app runs.
            var effectiveRouting = routingProfile
            if executionKernel == .native, !temporaryRules.isEmpty {
                effectiveRouting.rules = temporaryRules + effectiveRouting.rules
            }
            let engine = RuleEngine(profile: try homeRouting(effectiveRouting), ruleSets: ruleSets)
            ruleEngine = engine
            let routerBox = RouterBox(engine)
            self.routerBox = routerBox

            let listDir = store.ensureBundledLists()
            var listPaths = profile.adblock.blockLists
            let bundled = listDir.appendingPathComponent("leapin-ads.txt").path
            if profile.adblock.enabled, !listPaths.contains(bundled) { listPaths.append(bundled) }
            let blocker: AdBlockEngine? = profile.adblock.enabled
                ? (try? AdBlockEngine.load(listPaths: listPaths, allowList: profile.adblock.allowList))
                : nil
            adblock = blocker
            adblockActive = (blocker?.ruleCount ?? 0) > 0
            let blockerBox = BlockerBox(blocker)
            self.blockerBox = blockerBox

            // Rewrite rules compile once per start; bad lines are reported, not fatal.
            let compiledRewrites = RewriteEngine(lines: profile.rewrites)
            Self.reportRewriteIssues(compiledRewrites)
            let rewriteBox = RewriteBox(compiledRewrites)
            self.rewriteBox = rewriteBox

            // Scripts: compile-on-run model, so there is nothing to prepare beyond
            // mapping stored records into the runtime's vocabulary.
            let runtime = ScriptRuntime(scripts: Self.scriptSources(from: profile.scripts),
                                        persistentStoreURL: store.root.appendingPathComponent("scripts-store.json"))
            scriptHost.update(configName: profile.name, mixedPort: Int(profile.general.mixedPort))
            runtime.host = scriptHost
            let scriptBox = ScriptBox(runtime)
            self.scriptBox = scriptBox

            let dnsResolver = DNSResolver(config: homeDNS(profile.dns), blocker: blocker)
            resolver = dnsResolver
            let resolverBox = ResolverBox(companyResolver(dnsResolver))
            self.resolverBox = resolverBox
            if profile.general.dnsHijack, executionKernel == .native {
                let server = DNSServer(port: profile.dns.listenPort, resolver: dnsResolver,
                                       blocker: blockerBox,
                                       fakeIP: profile.dns.mode == .fakeIP ? FakeIPPool(range: profile.dns.fakeIPRange) : nil)
                do {
                    try server.start()
                    dnsServer = server
                } catch {
                    // A busy DNS port must not take the whole proxy down: the mixed port
                    // keeps working, only DNS hijack is skipped (audit DNS-01).
                    dnsServer = nil
                    LPLog.shared.warn("engine", "DNS 端口 \(profile.dns.listenPort) 未启动：\(error.localizedDescription)")
                }
            }

            if profile.general.mitmEnabled {
                let authority = try CertificateAuthority(directory: store.root.appendingPathComponent("ca", isDirectory: true))
                ca = authority
                mitmActive = true
            } else {
                ca = nil
                mitmActive = false
            }

            sink.reset()
            resetRecordings()
            let general = profile.general
            let sinkCapture: CaptureSink? = general.captureEnabled ? sink : nil
            func makeServer(_ port: UInt16, http: Bool, socks: Bool) -> ProxyServer {
                let options = ProxyServer.Options(port: port,
                                                  allowLAN: general.allowLAN,
                                                  enableSOCKS5: socks, enableHTTP: http,
                                                  mitm: general.mitmEnabled,
                                                  mitmHosts: general.mitmHosts,
                                                  socksUDPUpstreamPort: executionKernel == .mihomo ? managedKernel.proxyPort : nil)
                return ProxyServer(options: options, router: routerBox, resolver: resolverBox,
                                   blocker: blockerBox, rewrites: rewriteBox, scripts: scriptBox,
                                   flows: sink, capture: sinkCapture, ca: ca)
            }

            // Mixed port is required; the dedicated HTTP/SOCKS ports are best-effort so a
            // port clash there never prevents the main listener from coming up.
            let mixed = makeServer(general.mixedPort, http: true, socks: true)
            try mixed.start()
            proxies = [mixed]
            if general.httpPort != 0, general.httpPort != general.mixedPort {
                let http = makeServer(general.httpPort, http: true, socks: false)
                do { try http.start(); proxies.append(http) }
                catch { LPLog.shared.warn("engine", "HTTP 端口 \(general.httpPort) 未启动：\(error.localizedDescription)") }
            }
            if general.socksPort != 0, general.socksPort != general.httpPort, general.socksPort != general.mixedPort {
                let socks = makeServer(general.socksPort, http: false, socks: true)
                do { try socks.start(); proxies.append(socks) }
                catch { LPLog.shared.warn("engine", "SOCKS 端口 \(general.socksPort) 未启动：\(error.localizedDescription)") }
            }
            startControlPlane()
            let probes = executionKernel == .native ? Self.probeTargets(for: profile) : []
            if !probes.isEmpty {
                let prober = HealthProber(dialer: OutboundDialer(resolver: dnsResolver), probes: probes)
                prober.start()
                healthProber = prober
            }
            stats.startedAt = Date()
            state = .running
            LPLog.shared.info("engine", "代理已启动 127.0.0.1:\(profile.general.mixedPort)，规则 \(profile.rules.count) 条")
        } catch {
            guard startGeneration == generation else { return }
            teardown()
            state = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            LPLog.shared.error("engine", "启动失败：\(error.localizedDescription)")
        }
    }

    public func stop() {
        // Roll the system proxy back *before* the listeners disappear. Otherwise every
        // app on the machine keeps pointing at a port that is about to close, which
        // looks exactly like "the network is down".
        guard rollbackSystemProxyIfNeeded() else { return }
        startGeneration = UUID()
        teardown()
        state = .stopped
        stats.startedAt = nil
        LPLog.shared.info("engine", "代理已停止")
    }

    /// Disables the system proxy when Leapin enabled it. Safe to call from every
    /// stop path: explicit stop, profile switch, failed start and app termination.
    /// Returns false when the rollback failed, in which case `systemProxyActive`
    /// stays true so the UI can still offer a retry.
    @discardableResult
    private func rollbackSystemProxyIfNeeded() -> Bool {
        guard systemProxyActive else { return true }
        do {
            // Bounded: quitting or stopping must never sit in a wedged networksetup
            // for a minute. The rollback gets 3 s; anything left behind is reported.
            try SystemProxy.disable(deadline: 3)
            systemProxyActive = false
            LPLog.shared.info("system", "已回滚系统代理")
            return true
        } catch {
            lastError = error.localizedDescription
            LPLog.shared.error("system", "系统代理回滚失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Members of url-test / fallback groups, one probe per distinct outbound.
    /// The probe uses the group's own test URL when it has one, so latency matches
    /// what the config author intended to measure.
    private static func probeTargets(for profile: Profile) -> [HealthProber.Probe] {
        var probes: [HealthProber.Probe] = []
        var seen = Set<String>()
        for group in profile.groups where group.type == .urlTest || group.type == .fallback {
            let target = probeEndpoint(group.url)
            for member in group.proxies {
                guard let outbound = profile.outbound(named: member), outbound.type.isDialable else { continue }
                let key = outbound.name.lowercased()
                guard seen.insert(key).inserted else { continue }
                probes.append(.init(name: outbound.name, outbound: outbound,
                                    host: target.host, port: target.port))
            }
        }
        return probes
    }

    /// host/port for a group test URL; 443 gstatic is the sane default when the
    /// config has no url (or one we cannot parse).
    private static func probeEndpoint(_ url: String?) -> (host: String, port: UInt16) {
        if let url, let components = URLComponents(string: url), let host = components.host, !host.isEmpty {
            let port = components.port.map { UInt16(clamping: $0) } ?? (components.scheme == "http" ? 80 : 443)
            return (host, port)
        }
        return ("www.gstatic.com", 443)
    }

    /// Latest measured latency for an outbound, for the UI.
    public func latency(for outbound: String) -> Int? {
        LPHealth.shared.freshHealth(for: outbound, maxAge: 600)?.latencyMs
    }

    /// Member an automatic group (url-test / fallback) is using right now.
    /// Nil for select groups (their selection is the answer) and while stopped.
    public func effectiveMember(group: String) -> String? {
        ruleEngine?.policies.effectiveMember(group: group)
    }

    private func teardown() {
        managedKernel.stop()
        healthProber?.stop()
        healthProber = nil
        LPHealth.shared.reset()
        proxies.forEach { $0.stop() }
        proxies.removeAll()
        dnsServer?.stop(); dnsServer = nil
        resolver = nil
        ruleEngine = nil
        adblock = nil
        rewriteBox = nil
        scriptBox = nil
        ca = nil
        adblockActive = false
        mitmActive = false
        routerBox = nil
        resolverBox = nil
        blockerBox = nil
        if !keepControlServerOnTeardown {
            controlServer?.stop()
            controlServer = nil
            controlStartedAt = nil
        }
    }

    // MARK: - Profile

    /// Applies the active profile. While running this goes through the same local
    /// reload path as POST /v1/reload, so a rules-only edit keeps listeners and
    /// established connections alive instead of dropping every socket.
    public func reloadProfile() async {
        let loaded = store.activeProfile()
        if executionKernel == .mihomo || ((try? store.kernelSource(for: loaded.id))?.kernel == .mihomo) {
            await activate(loaded.id)
            return
        }
        guard state == .running else {
            profile = loaded
            return
        }
        do {
            _ = try await applyReload(loaded)
        } catch {
            lastError = error.localizedDescription
            LPLog.shared.warn("engine", "配置重载失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    // MARK: - Phone pairing

    /// What the phone needs to pair, and why it cannot right now.
    public func phonePairing() -> PhonePairing? {
        let tokenFile = store.root.appendingPathComponent("control-token")
        guard let raw = try? String(contentsOf: tokenFile, encoding: .utf8) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let host = PhonePairing.lanAddress() ?? "127.0.0.1"
        let running = controlServer?.isRunning == true
        var blockers: [String] = []
        if !profile.general.controlEnabled {
            blockers.append("控制面已在设置里关闭")
        } else if !running {
            blockers.append("控制面没有启动")
        }
        if !profile.general.controlAllowLAN {
            blockers.append("只允许本机访问，手机连不上")
        }
        if PhonePairing.lanAddress() == nil {
            blockers.append("这台 Mac 现在没有局域网 IPv4 地址")
        }
        return PhonePairing(host: host, port: Int(profile.general.controlPort), token: token,
                            lanEnabled: profile.general.controlAllowLAN,
                            controlRunning: running, blockers: blockers)
    }

    /// Turns LAN access on or off and rebinds the control plane, so the QR code the
    /// phone just scanned either works immediately or never appears to work.
    public func setControlLAN(_ enabled: Bool) {
        guard profile.general.controlAllowLAN != enabled else { return }
        var next = profile
        next.general.controlAllowLAN = enabled
        profile = next
        _ = saveProfile()
        controlServer?.stop()
        controlServer = nil
        controlStartedAt = nil
        startControlPlane()
        LPLog.shared.info("system", "控制面局域网访问：\(enabled ? "开" : "关")")
    }

    public func saveProfile() -> Bool {
        do {
            _ = try store.save(profile)
            // P2: every manual save becomes an immutable, content-addressed
            // version so it can be synced to other devices. Recording is
            // queued: the first call may open the Keychain, and a control
            // request must not block on it. Failure never breaks the save.
            let service = syncService
            syncRecordQueue.async {
                _ = try? service.recordActiveProfile()
            }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Commit an already-previewed rules-only edit atomically. Uses the loaded
    /// rule sets and swaps only the router: no listener restart or proxy rollback.
    public func commitTaskRules(expected: Profile, rules: [Rule]) throws {
        guard executionKernel == .native else {
            throw LeapinError.unsupported("Mihomo 规则由原始配置管理，请重新导入修改后的配置")
        }
        guard profile == expected, state != .starting else {
            throw LeapinError.invalidConfiguration("配置已变化，请重新预览后再应用")
        }
        var next = profile
        next.rules = rules
        _ = try store.save(next)
        let router = RuleEngine(profile: try homeRouting(next), ruleSets: loadedRuleSets ?? [:])
        ruleEngine = router
        routerBox?.swap(router)
        profile = next
        let service = syncService
        syncRecordQueue.async { _ = try? service.recordActiveProfile() }
    }

    public func activate(_ id: UUID) async {
        do {
            lastError = nil
            let loaded = try store.load(id: id)
            let source = try store.kernelSource(for: id)
            try await activatePreparedProfile(loaded, source: source, startService: state == .running,
                                              connectSystem: systemProxyActive)
        } catch { lastError = error.localizedDescription }
    }

    /// Save and activate only after preflight. Failed starts restore the previous
    /// profile, kernel and system-proxy intention. No subscription is activated while parsing.
    public func commitImport(_ preparation: ImportPreparation, kernel: ExecutionKernel,
                             connectSystem: Bool = false) async throws {
        guard kernel != .native || preparation.nativeBlockers.isEmpty else {
            throw LeapinError.unsupported("原生内核不兼容，请选择 Mihomo 或更换配置")
        }
        guard kernel != .mihomo || preparation.externalConversionBlockers.isEmpty else {
            throw LeapinError.unsupported("来源转换存在信息损失，请提供原始 Clash / Mihomo 配置或先处理解析报告")
        }
        var next = preparation.outcome.profile
        // Imported files do not get to widen listeners or replace host-owned ports.
        next.general = profile.general
        next.general.allowLAN = false
        next.general.controlAllowLAN = false
        next.general.mitmEnabled = false
        next.general.dnsHijack = false
        let source = kernel == .mihomo ? KernelSource(kernel: .mihomo, clash: preparation.clashSource) : nil
        try await activatePreparedProfile(next, source: source, startService: true, connectSystem: connectSystem)
    }

    private func activatePreparedProfile(_ next: Profile, source: KernelSource?,
                                        startService: Bool, connectSystem: Bool) async throws {
        guard state != .starting, !configurationBusy else { throw LeapinError.invalidConfiguration("正在启用配置，请稍后再操作") }
        configurationBusy = true
        defer { configurationBusy = false }
        let previous = profile
        let previousState = state
        let previousGeneration = startGeneration
        let previousSource = try store.kernelSource(for: previous.id)
        let wasRunning = state == .running
        let wasSystem = systemProxyActive
        if let source, source.kernel == .mihomo {
            let checkDirectory = store.root.appendingPathComponent("kernel-preflight/\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: checkDirectory) }
            try await managedKernel.validate(source: source.clash, directory: checkDirectory)
            guard profile == previous, state == previousState, startGeneration == previousGeneration else {
                throw LeapinError.invalidConfiguration("预检期间配置已改变，请重新操作")
            }
        }
        try store.saveKernelSource(source, for: next.id)
        _ = try store.save(next)
        if wasRunning || wasSystem { stop() }
        guard state != .running else { throw LeapinError.connectionFailed("无法安全暂停旧配置：\(lastError ?? "系统代理未恢复")") }
        profile = next
        executionKernel = source?.kernel ?? .native
        state = .stopped
        store.activeProfileID = next.id
        do {
            if startService || wasRunning { await start() }
            guard !(startService || wasRunning) || state == .running else {
                throw LeapinError.connectionFailed(lastError ?? "新配置未启动")
            }
            if connectSystem || wasSystem {
                lastError = nil
                await toggleSystemProxy(true)
                guard lastError == nil, systemProxyActive else {
                    throw LeapinError.connectionFailed(lastError ?? "系统代理未接入")
                }
            }
        } catch {
            let failure = error.localizedDescription
            stop()
            guard state != .running else { throw LeapinError.connectionFailed("启用失败，且系统代理恢复失败，请保留服务并重试暂停") }
            profile = previous
            executionKernel = previousSource?.kernel ?? .native
            store.activeProfileID = previous.id
            if wasRunning { await start() }
            if wasSystem, state == .running { await toggleSystemProxy(true) }
            let restored = (!wasRunning || state == .running) && (!wasSystem || systemProxyActive)
            lastError = "\(failure)；\(restored ? "已恢复原配置" : "原配置恢复未完成，请检查连接状态")"
            throw LeapinError.connectionFailed(lastError!)
        }
    }

    public func importProfile(from url: URL) async throws -> Profile {
        try await importProfileDetailed(from: url).profile
    }

    /// Same as importProfile(from:) but also returns per-item diagnostics so the
    /// UI can tell the user what was dropped instead of silently losing nodes.
    @discardableResult
    public func importProfileDetailed(from url: URL) async throws -> ProfileImportOutcome {
        let outcome = try store.importFileDetailed(at: url)
        let imported = outcome.profile
        store.activeProfileID = imported.id
        let wasRunning = state == .running
        if wasRunning { stop() }
        profile = imported
        if wasRunning { await start() }
        return outcome
    }

    /// Imports a remote subscription link (http/https) and keeps the engine
    /// running across the swap, mirroring importProfileDetailed(from:).
    @discardableResult
    public func importRemoteProfile(_ link: String) async throws -> ProfileImportOutcome {
        let outcome = try await store.importRemote(link)
        let imported = outcome.profile
        store.activeProfileID = imported.id
        let wasRunning = state == .running
        if wasRunning { stop() }
        profile = imported
        if wasRunning { await start() }
        return outcome
    }

    public func exportProfile(_ format: ProfileFormat) throws -> String {
        if let source = try store.kernelSource(for: profile.id), source.kernel == .mihomo {
            guard format == .clash else {
                throw LeapinError.unsupported("Mihomo 来源请导出原始 Clash 配置；其他格式请在导入与转换中先检查兼容性")
            }
            return source.clash
        }
        return try store.export(profile, format: format)
    }

    public var profiles: [ProfileMeta] { store.list() }

    // MARK: - Rule / adblock inspection

    public func explain(host: String, port: UInt16 = 443) -> RuleMatch? {
        guard let engine = ruleEngine else { return nil }
        return engine.explain(ConnectionMeta(host: host, port: port))
    }

    public func adblockVerdict(domain: String, path: String? = nil) -> BlockVerdict {
        adblock?.verdict(for: domain, path: path, thirdParty: false) ?? .allow
    }

    private func ruleSetSources(for profile: Profile) -> [String] {
        // RuleSetLoader accepts local paths and URLs; names resolve against the profile directory.
        profile.rules.filter { $0.kind == .ruleSet }.map { $0.value }
    }

    // MARK: - System proxy

    /// Async on purpose: every networksetup call waits off the main thread, so a
    /// slow or wedged tool can no longer freeze the window.
    public func toggleSystemProxy(_ enabled: Bool) async {
        do {
            if enabled {
                try await enableSystemProxy()
            } else {
                try await SystemProxy.disableAsync()
            }
            // A zero exit code is not the fact: read the system back, let the flag
            // follow what the OS reports, and say why when it is not ours. A
            // command that did work still clears the previous attempt's error.
            await refreshSystemProxyStatus()
            lastError = Self.systemProxyReadbackMessage(enabled: enabled,
                                                        nowOurs: systemProxyActive,
                                                        ourPort: systemProxyExpectedPort)
        } catch {
            lastError = error.localizedDescription
            LPLog.shared.error("system", "系统代理设置失败：\(error.localizedDescription)")
        }
    }

    /// Whether the proxy the OS reports is the one this engine bound.
    ///
    /// `SystemProxy.statusAsync()` answers "the service's first enabled proxy", not
    /// "ours": a corporate proxy already in place, or a `networksetup` that exited 0
    /// without taking effect, both look enabled. Coverage is only true when we are
    /// running, it is on, it points at loopback, and it points at our own port.
    /// Pure, so the matrix is testable without running `networksetup`.
    static func systemProxyIsOurs(running: Bool, enabled: Bool,
                                  host: String, port: Int, ourPort: Int) -> Bool {
        running && enabled
            && ["127.0.0.1", "localhost"].contains(host)
            && port == ourPort
    }

    /// What the panel should say after a command that exited 0 but did not take
    /// effect; nil means "nothing to report". Turning the proxy off needs no
    /// explanation, and a readback that agrees with us needs none either.
    static func systemProxyReadbackMessage(enabled: Bool, nowOurs: Bool, ourPort: Int) -> String? {
        guard enabled, !nowOurs else { return nil }
        return "系统代理已指向其他地址，未接管（期望 127.0.0.1:\(ourPort)）"
    }

    /// Test seam only: `toggleSystemProxy` no longer writes the flag from its own
    /// parameter — a zero exit code is not the fact. Kept so `SystemProxyErrorTests`
    /// can still pin "a success clears the previous failure" without running
    /// `networksetup`. Nothing in the engine calls it.
    func applySystemProxySuccess(_ active: Bool) {
        systemProxyActive = active
        lastError = nil
    }

    /// Points the system proxy at the mixed listener that is actually bound.
    ///
    /// The dedicated HTTP/SOCKS ports are best-effort (see `start()`), so writing
    /// `general.httpPort`/`general.socksPort` could aim the whole machine at a port
    /// that never came up. The mixed port speaks both protocols and is mandatory.
    private func enableSystemProxy() async throws {
        guard state == .running, let proxy, proxy.isRunning else {
            throw LeapinError.invalidConfiguration("代理尚未运行，无法开启系统代理")
        }
        let port = Int(proxy.listeningPort)
        guard (1...65535).contains(port) else {
            throw LeapinError.invalidConfiguration("代理监听端口不可用（\(port)）")
        }
        try await SystemProxy.enableAsync(host: "127.0.0.1", port: port, socksPort: port)
        LPLog.shared.info("system", "系统代理已指向 127.0.0.1:\(port)")
    }

    /// The bound mandatory listener; avoids probing an unbound optional port.
    public var diagnosticProxyPort: UInt16? { state == .running ? proxy?.listeningPort : nil }

    public func refreshSystemProxyStatus() async {
        let status = await SystemProxy.statusAsync()
        systemProxyActive = Self.systemProxyIsOurs(running: state == .running,
                                                   enabled: status.enabled,
                                                   host: status.host,
                                                   port: status.port,
                                                   ourPort: systemProxyExpectedPort)
    }

    /// The port the system proxy has to point at to count as ours: the mixed
    /// listener that is actually bound, or the configured one before it is up.
    private var systemProxyExpectedPort: Int { Int(proxy?.listeningPort ?? profile.general.mixedPort) }

    // MARK: - Capture

    public func clearFlows() { flows.removeAll(); captures.removeAll() }

    /// Encoding a few thousand captures builds a large JSON tree; doing it on the
    /// main actor froze the window for the whole export. The snapshot is taken
    /// here (cheap), the encoding runs off the UI thread.
    public func exportHAR() async throws -> Data {
        let snapshot = captures
        return try await Task.detached(priority: .userInitiated) {
            try HARExporter.export(snapshot, redact: true)
        }.value
    }

    // MARK: - Sink callbacks

    private static let flowLimit = 2000
    private static let captureLimit = 1000

    /// Applies one coalesced batch coming from `EngineSink`.
    fileprivate func applyBuffered(_ events: [FlowEvent], _ requests: [CapturedRequest]) {
        if !requests.isEmpty {
            stats.captures += requests.count
            captures.append(contentsOf: requests)
            Self.trim(&captures, to: Self.captureLimit)
        }
        guard !events.isEmpty else { return }
        for event in events {
            stats.requests += 1
            stats.bytesIn += event.bytesIn
            stats.bytesOut += event.bytesOut
            if event.blockedBy != nil {
                stats.blocked += 1
                stats.blockedByCategory[event.category ?? "其它拦截", default: 0] += 1
            }
            if event.phase == .opened { stats.connections += 1 }
            if event.phase == .opened || event.phase == .rejected || event.phase == .failed {
                stats.inspected += 1
            }
        }
        flows.append(contentsOf: events)
        if let server = controlServer {
            for event in events {
                controlEventSeq += 1
                server.publish(Self.controlEvent(from: event, seq: controlEventSeq))
            }
        }
        Self.trim(&flows, to: Self.flowLimit)
    }

    private static func trim<T>(_ list: inout [T], to limit: Int) {
        guard list.count > limit + limit / 4 else { return }
        list.removeFirst(list.count - limit)
    }

    /// Clears per-session recordings so restarting the engine does not keep stale
    /// flows/captures (PF-10).
    private func resetRecordings() {
        flows.removeAll(keepingCapacity: false)
        captures.removeAll(keepingCapacity: false)
        stats = EngineStats()
        ruleTraceCount = 0
    }
}

/// Buffers events from any thread and flushes them to the engine in ~16ms batches.
///
/// This used to allocate two `Task`s per event and push onto the main actor one by
/// one, so a single page load could enqueue hundreds of hops and every hop published
/// `flows` again (full SwiftUI invalidation).
private final class EngineSink: FlowRecording, CaptureSink, @unchecked Sendable {
    weak var engine: LeapinEngine?

    private let lock = NSLock()
    private var pendingFlows: [FlowEvent] = []
    private var pendingCaptures: [CapturedRequest] = []
    private var flushScheduled = false
    private static let maxPending = 4096

    func reset() {
        lock.lock()
        pendingFlows.removeAll(keepingCapacity: true)
        pendingCaptures.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func record(_ event: FlowEvent) {
        lock.lock()
        pendingFlows.append(event)
        if pendingFlows.count > Self.maxPending {
            pendingFlows.removeFirst(pendingFlows.count - Self.maxPending)
        }
        let schedule = !flushScheduled
        if schedule { flushScheduled = true }
        lock.unlock()
        if schedule { scheduleFlush() }
    }

    func capture(_ request: CapturedRequest) {
        lock.lock()
        pendingCaptures.append(request)
        if pendingCaptures.count > Self.maxPending {
            pendingCaptures.removeFirst(pendingCaptures.count - Self.maxPending)
        }
        let schedule = !flushScheduled
        if schedule { flushScheduled = true }
        lock.unlock()
        if schedule { scheduleFlush() }
    }

    private func scheduleFlush() {
        // The hop is what used to happen per event; now a whole burst shares one.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard let self else { return }
            let (events, requests) = self.drain()
            self.engine?.applyBuffered(events, requests)
        }
    }

    /// Takes the pending batch. Callable from any thread; the engine hop happens
    /// on the caller's main-actor task.
    private func drain() -> ([FlowEvent], [CapturedRequest]) {
        lock.lock()
        defer { lock.unlock() }
        flushScheduled = false
        let events = pendingFlows
        let requests = pendingCaptures
        pendingFlows.removeAll(keepingCapacity: true)
        pendingCaptures.removeAll(keepingCapacity: true)
        return (events, requests)
    }
}


// MARK: - Live editing (same file so the private(set) profile setter is reachable)

public extension LeapinEngine {
    // MARK: - Read-only introspection for the UI

    var ruleCount: Int { ruleEngine?.ruleCount ?? profile.rules.count }
    var adblockRuleCount: Int { adblock?.ruleCount ?? 0 }
    var activeConnections: Int { proxies.reduce(0) { $0 + $1.activeConnections } }

    /// Byte totals that include transfers still in flight (EngineStats only settles
    /// when a flow ends). Callers diff two samples to get a rate.
    public var liveTraffic: (bytesIn: Int, bytesOut: Int) { LiveTraffic.shared.snapshot() }

    func cosmeticSelectors(for domain: String) -> [String] {
        adblock?.cosmeticSelectors(for: domain) ?? []
    }

    /// Mutates the active profile, persists it, and optionally restarts the proxy stack.
    func updateProfile(restart: Bool = false, _ mutate: (inout Profile) -> Void) {
        var next = profile
        mutate(&next)
        if executionKernel == .mihomo {
            guard next.rules == profile.rules, next.groups == profile.groups, next.outbounds == profile.outbounds,
                  !next.general.mitmEnabled else {
                lastError = "Mihomo 分流请重新导入修改后的来源；本模式暂不支持 HTTPS 解密"
                return
            }
        }
        profile = next
        _ = saveProfile()
        if restart, state == .running {
            Task { [weak self] in
                guard let self else { return }
                self.stop()
                await self.start()
            }
        }
    }

    // MARK: - Temporary rules (this app session only)

    @discardableResult
    public func addTemporaryRule(kind: RuleKind, value: String, policy: String) -> Rule? {
        let rule = Rule(kind: kind, value: value, policy: policy,
                        raw: "\(kind.rawValue.uppercased()),\(value),\(policy)")
        temporaryRules.removeAll { $0.id == rule.id }
        temporaryRules.insert(rule, at: 0)
        return refreshRouter() ? rule : nil
    }

    public func removeTemporaryRule(id: String) {
        temporaryRules.removeAll { $0.id == id }
        _ = refreshRouter()
    }

    public func clearTemporaryRules() {
        guard !temporaryRules.isEmpty else { return }
        temporaryRules.removeAll()
        _ = refreshRouter()
    }

    /// Rebuilds the router with the current temporary rules. Only meaningful while the
    /// engine is running; the next `start()` picks them up anyway.
    @discardableResult
    private func refreshRouter() -> Bool {
        guard state == .running, executionKernel == .native else { return false }
        var next = profile
        next.rules = temporaryRules + profile.rules
        guard let routed = try? homeRouting(next) else { return false }
        let router = RuleEngine(profile: routed, ruleSets: loadedRuleSets ?? [:])
        ruleEngine = router
        routerBox?.swap(router)
        return true
    }

    /// Replaces the rewrite rule set and swaps it into the running proxy.
    /// Returns the parse issues so the editor can show them without a restart.
    @discardableResult
    public func replaceRewrites(_ lines: [String]) -> [RewriteEngine.Issue] {
        let compiled = RewriteEngine(lines: lines)
        Self.reportRewriteIssues(compiled)
        rewriteBox?.swap(compiled)
        updateProfile(restart: false) { $0.rewrites = lines }
        return compiled.issues
    }

    /// Replaces the script set and swaps it into the running proxy.
    @discardableResult
    public func replaceScripts(_ records: [ScriptRecord]) -> [String: String] {
        let runtime = scriptBox?.current ?? ScriptRuntime()
        runtime.update(Self.scriptSources(from: records))
        runtime.host = scriptHost
        scriptBox?.swap(runtime)
        updateProfile(restart: false) { $0.scripts = records }
        return runtime.disabledReasons
    }

    private static func scriptSources(from records: [ScriptRecord]) -> [ScriptSource] {
        records.compactMap { record in
            guard let phase = ScriptPhase(rawValue: record.phase) else { return nil }
            return ScriptSource(name: record.name, phase: phase, code: record.code, enabled: record.enabled)
        }
    }

    private static func reportRewriteIssues(_ engine: RewriteEngine) {
        for issue in engine.issues {
            LPLog.shared.warn("rewrite", "ignored rule: \(issue.reason) — \(issue.line)")
        }
    }

    @discardableResult
    func addRules(_ rules: [Rule], restart: Bool = true) -> Int {
        guard !rules.isEmpty else { return 0 }
        updateProfile(restart: restart) { $0.rules.append(contentsOf: rules) }
        return rules.count
    }

    /// Replaces the active profile in memory (optionally persisting it). Does not restart;
    /// call `stop()`/`start()` yourself when the engine is already running.
    func applyProfile(_ newProfile: Profile, persist: Bool = false) {
        profile = newProfile
        if persist { _ = saveProfile() }
    }

    func removeRule(id: String) {
        updateProfile(restart: false) { $0.rules.removeAll { $0.id == id } }
    }

    func moveRules(from offsets: IndexSet, to destination: Int) {
        updateProfile(restart: false) { profile in
            // SwiftUI's `move(fromOffsets:toOffset:)` is unavailable outside SwiftUI,
            // so reimplement the standard reorder here (drop-then-insert semantics).
            let moving = offsets.sorted().compactMap { (i: Int) -> Rule? in
                i >= 0 && i < profile.rules.count ? profile.rules[i] : nil
            }
            guard !moving.isEmpty else { return }
            var rest = profile.rules
            for i in offsets.sorted(by: >) where i >= 0 && i < rest.count {
                rest.remove(at: i)
            }
            let removedBefore = offsets.filter { $0 < destination }.count
            let target = max(0, min(rest.count, destination - removedBefore))
            rest.insert(contentsOf: moving, at: target)
            profile.rules = rest
        }
    }

    /// Policy-group manual selection ("Proxy" -> "HK-01").
    func selectOutbound(group: String, outbound: String) {
        updateProfile(restart: true) { profile in
            if let idx = profile.groups.firstIndex(where: { $0.name == group }) {
                profile.groups[idx].selected = outbound
            }
        }
    }

    func setAdBlockEnabled(_ enabled: Bool) {
        updateProfile(restart: true) { $0.adblock.enabled = enabled }
    }

    func setMITMEnabled(_ enabled: Bool) {
        updateProfile(restart: true) { $0.general.mitmEnabled = enabled }
    }

    func setSystemProxyBypass(_ hosts: [String]) {
        updateProfile(restart: false) { $0.general.bypass = hosts }
    }
}

// MARK: - Control-plane backend (P1)

extension LeapinEngine: ControlBackend {
    /// Rule diagnostics shown by `/v1/explain`. Uses the indexed engine while it
    /// runs, otherwise the same shared analyzer over the last loaded rule-sets.
    public func ruleDiagnostics() -> [RuleDiagnostic] {
        ruleDiagnostics(for: nil)
    }

    /// Diagnostics for an unsaved rule list (the editor previews `rules + draft`).
    /// Passing nil analyzes the current profile; that path prefers the live engine
    /// so it reports exactly what routing will do.
    public func ruleDiagnostics(for overrideRules: [Rule]? = nil) -> [RuleDiagnostic] {
        if overrideRules == nil, let engine = ruleEngine { return engine.diagnostics() }
        let rules = overrideRules ?? profile.rules
        return RuleDiagnosticsAnalyzer.analyze(rules, ruleSets: loadedRuleSets)
    }

    public func controlStatus() async -> ControlStatus {
        let stateText: String
        switch state {
        case .stopped: stateText = "stopped"
        case .starting: stateText = "starting"
        case .running: stateText = "running"
        case .failed: stateText = "failed"
        }
        return ControlStatus(
            engineState: stateText,
            mixedPort: Int(proxy?.listeningPort ?? profile.general.mixedPort),
            httpPort: Int(profile.general.httpPort),
            socksPort: Int(profile.general.socksPort),
            controlPort: controlServer?.listeningPort ?? 0,
            ruleCount: ruleEngine?.ruleCount ?? 0,
            adblockRuleCount: adblock?.ruleCount ?? 0,
            activeConnections: flows.count,
            systemProxyActive: systemProxyActive,
            uptimeSeconds: stats.startedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    public func controlConnections(limit: Int) async -> [ControlConnection] {
        let wanted = max(1, min(limit, 500))
        return flows.suffix(wanted).reversed().map(Self.controlConnection(from:))
    }

    public func controlPolicies() async -> [ControlPolicyGroup] {
        let resolver = ruleEngine?.policies
        return profile.groups.map { group in
            let selected = resolver?.selections[group.name.lowercased()] ?? group.selected ?? ""
            return ControlPolicyGroup(
                name: group.name,
                type: group.type.rawValue,
                selected: selected,
                effective: resolver?.effectiveMember(group: group.name) ?? selected,
                members: group.proxies)
        }
    }

    public func controlSelect(group: String, outbound: String) async throws -> ControlSelectionResult {
        guard executionKernel == .native else { throw ControlError.badRequest("请使用 Mihomo 策略控制接口") }
        guard let index = profile.groups.firstIndex(where: {
            $0.name.caseInsensitiveCompare(group) == .orderedSame
        }) else {
            throw ControlError.notFound("policy group \(group)")
        }
        let canonicalGroup = profile.groups[index].name
        guard let member = profile.groups[index].proxies.first(where: {
            $0.caseInsensitiveCompare(outbound) == .orderedSame
        }) else {
            throw ControlError.badRequest("outbound \(outbound) is not a member of \(canonicalGroup)")
        }

        // Swap the resolver selection in place: existing tunnels keep their sockets,
        // only connections opened afterwards see the new member.
        ruleEngine?.policies.setSelection(group: canonicalGroup, outbound: member)
        profile.groups[index].selected = member
        let persisted = saveProfile()
        let effective = ruleEngine?.policies.effectiveMember(group: canonicalGroup) ?? member
        LPLog.shared.info("control", "策略 \(canonicalGroup) → \(effective)（persisted=\(persisted)）")
        return ControlSelectionResult(group: canonicalGroup, outbound: member,
                                      effective: effective, persisted: persisted)
    }

    public func controlReload() async throws -> ControlReloadResult {
        let loaded = store.activeProfile()
        return try await applyReload(loaded)
    }

    public func controlExplain(host: String, port: Int) async throws -> ControlExplainResult {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ControlError.badRequest("host is empty") }
        guard let portValue = UInt16(exactly: port) else {
            throw ControlError.badRequest("port must be 1...65535")
        }
        guard let engine = ruleEngine else {
            throw ControlError.unavailable("engine is not running")
        }
        let meta = ConnectionMeta(host: trimmed, port: portValue)
        let explanation = engine.explain(meta)
        let decision = engine.decide(meta)
        let matchedRule = explanation.matchedRule.map(Self.ruleLabel) ?? decision.matchedRule ?? ""
        return ControlExplainResult(
            host: trimmed,
            port: port,
            policy: decision.policy,
            matchedRule: matchedRule,
            trace: explanation.trace,
            chainSummary: decision.chain?.summary ?? "",
            chainSteps: decision.chain?.steps.map { step in
                step.detail.map { "\(step.label) — \($0)" } ?? step.label
            } ?? [],
            outbound: decision.outbound.name,
            isBlocked: decision.isBlocked,
            diagnostics: ruleDiagnostics())
    }

    public func controlDNSTrace(host: String) async throws -> DNSTrace {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ControlError.badRequest("host is empty") }
        if let company = try CompanyAccessConfiguration.load(root: store.root).active,
           company.systemDNSHosts.contains(CompanyResource.normalizedHost(trimmed)) {
            return await CompanyScopedResolver.systemResolver().trace(trimmed)
        }
        if executionKernel == .mihomo, managedKernel.running,
           (try? HomeConnection.load(root: store.root))?.host != trimmed.lowercased() {
            return try await managedDNSTrace(trimmed)
        }
        guard let resolver else { throw ControlError.unavailable("DNS resolver is not running") }
        return await resolver.trace(trimmed)
    }

    public func controlHTTPProbe(url: String, timeoutMs: Int) async throws -> HTTPProbeResult {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URLComponents(string: trimmed), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https", parsed.host?.isEmpty == false else {
            throw ControlError.badRequest("url must be an absolute http(s) URL")
        }
        let timeout = timeoutMs > 0 ? min(timeoutMs, 60_000) : 8_000
        return await HTTPProbe.probe(trimmed, timeoutMs: timeout)
    }

    // MARK: Node list + on-demand latency test

    public func controlNodes() async -> [ControlNode] {
        let health = LPHealth.shared.snapshot()
        // In Mihomo mode the kernel is the authority on which nodes exist and
        // what they last measured; the profile only supplies server metadata.
        if executionKernel == .mihomo, managedKernel.running, let proxies = try? await managedKernel.proxies() {
            return Self.mergeKernelNodes(proxies: proxies, profile: profile, health: health)
        }
        var membership: [String: [String]] = [:]
        for group in profile.groups {
            for member in group.proxies {
                membership[member.lowercased(), default: []].append(group.name)
            }
        }
        return profile.outbounds.map { outbound in
            let entry = health[outbound.name.lowercased()]
            return ControlNode(
                name: outbound.name,
                type: outbound.rawType ?? outbound.type.rawValue,
                server: outbound.host,
                port: Int(outbound.port),
                // REJECT is dialable on paper (it "connects" by throwing) but a
                // latency number for it would be meaningless; DIRECT stays testable
                // as the baseline reference.
                dialable: outbound.type.isDialable && outbound.type != .reject,
                groups: membership[outbound.name.lowercased()] ?? [],
                latencyMs: entry?.latencyMs,
                checkedAtMs: entry?.checkedAt.map { $0.timeIntervalSince1970 * 1000 },
                lastError: entry?.lastError,
                consecutiveFailures: entry?.consecutiveFailures ?? 0)
        }
    }

    /// Control-plane entry point (protocol shape, no progress).
    public func controlTestNodes(names: [String]) async throws -> [ControlNodeTestResult] {
        try await controlTestNodes(names: names, onProgress: nil)
    }

    /// Same test with a (done, total) callback, for the menu bar's counter.
    public func controlTestNodes(names: [String],
                                 onProgress: ((Int, Int) -> Void)?) async throws -> [ControlNodeTestResult] {
        if executionKernel == .mihomo {
            return try await kernelTestNodes(names: names, onProgress: onProgress)
        }
        var targets: [OutboundConfig] = []
        if names.isEmpty {
            targets = profile.outbounds.filter { $0.type.isDialable && $0.type != .reject }
        } else {
            for name in names {
                guard let outbound = profile.outbound(named: name) else {
                    throw ControlError.notFound("node \(name)")
                }
                guard outbound.type.isDialable, outbound.type != .reject else {
                    throw ControlError.badRequest("\(outbound.name) 是内置策略，不参与测速")
                }
                targets.append(outbound)
            }
        }
        guard !targets.isEmpty else { return [] }

        // Dial through the live resolver while the engine runs; otherwise resolve
        // with the profile's own DNS config so nodes are testable before start.
        let dialer = resolver.map { OutboundDialer(resolver: $0) }
            ?? OutboundDialer(resolver: DNSResolver(config: homeDNS(profile.dns), blocker: nil))

        // A node in a url-test / fallback group is measured against that group's own
        // test URL, so the number matches what automatic selection sees.
        var groupTarget: [String: (host: String, port: UInt16)] = [:]
        for group in profile.groups where group.type == .urlTest || group.type == .fallback {
            let endpoint = Self.probeEndpoint(group.url)
            for member in group.proxies { groupTarget[member.lowercased()] = endpoint }
        }

        let timeout: TimeInterval = 4
        var results: [String: ControlNodeTestResult] = [:]
        var start = 0
        while start < targets.count {
            let chunk = Array(targets[start..<min(start + 4, targets.count)])
            await withTaskGroup(of: (String, Int?, String?).self) { taskGroup in
                for outbound in chunk {
                    let endpoint = groupTarget[outbound.name.lowercased()] ?? Self.probeEndpoint(nil)
                    taskGroup.addTask {
                        let outcome = await HealthProber.measure(
                            dialer: dialer, outbound: outbound,
                            host: endpoint.host, port: endpoint.port, timeout: timeout)
                        return (outbound.name, outcome.latencyMs, outcome.error)
                    }
                }
                for await (name, ms, error) in taskGroup {
                    LPHealth.shared.record(name: name, latencyMs: ms, error: error)
                    results[name.lowercased()] = ControlNodeTestResult(
                        name: name, latencyMs: ms, error: error,
                        checkedAtMs: Date().timeIntervalSince1970 * 1000)
                }
            }
            start += chunk.count
            onProgress?(min(start, targets.count), targets.count)
        }
        return targets.map { outbound in
            results[outbound.name.lowercased()] ?? ControlNodeTestResult(
                name: outbound.name, latencyMs: nil, error: "no result",
                checkedAtMs: Date().timeIntervalSince1970 * 1000)
        }
    }

    /// Mihomo mode: the kernel dials the node, because the app's own dialer cannot
    /// speak clash protocols. Written into LPHealth so the profiles page, the menu
    /// bar and the policy resolver all read the same number.
    private func kernelTestNodes(names: [String],
                                 onProgress: ((Int, Int) -> Void)?) async throws -> [ControlNodeTestResult] {
        guard managedKernel.running else {
            throw ControlError.unavailable("Mihomo 内核未运行，请先启动代理")
        }
        let proxies = try await managedKernel.proxies()
        var targets: [KernelProxy] = []
        if names.isEmpty {
            targets = proxies.filter { $0.isTestable }
        } else {
            for name in names {
                guard let proxy = proxies.first(where: { $0.name == name }) else {
                    throw ControlError.notFound("node \(name)")
                }
                guard !proxy.isGroup else {
                    throw ControlError.badRequest("\(name) 是策略组，不参与单点测速")
                }
                guard proxy.isTestable else {
                    throw ControlError.badRequest("\(name) 是内置策略，不参与测速")
                }
                targets.append(proxy)
            }
        }
        guard !targets.isEmpty else { return [] }
        var results: [String: ControlNodeTestResult] = [:]
        var start = 0
        onProgress?(0, targets.count)
        let handle = KernelHandle(managedKernel)
        let url = MenuBarKit.testURL
        while start < targets.count {
            let chunk = Array(targets[start..<min(start + 6, targets.count)])
            await withTaskGroup(of: ControlNodeTestResult.self) { group in
                for proxy in chunk {
                    group.addTask {
                        let outcome = await handle.kernel.delay(proxy.name, url: url, timeoutMs: 4_000)
                        return ControlNodeTestResult(name: proxy.name,
                                                     latencyMs: outcome.latencyMs,
                                                     error: outcome.error,
                                                     checkedAtMs: Date().timeIntervalSince1970 * 1000)
                    }
                }
                for await result in group {
                    LPHealth.shared.record(name: result.name, latencyMs: result.latencyMs, error: result.error)
                    results[result.name.lowercased()] = result
                }
            }
            start += chunk.count
            onProgress?(min(start, targets.count), targets.count)
        }
        return targets.map { proxy in
            results[proxy.name.lowercased()] ?? ControlNodeTestResult(
                name: proxy.name, latencyMs: nil, error: "no result",
                checkedAtMs: Date().timeIntervalSince1970 * 1000)
        }
    }

    /// Kernel nodes merged with the profile's server metadata. A node the kernel
    /// knows but the profile does not keeps its name and delay with an empty
    /// server, instead of disappearing from the list.
    static func mergeKernelNodes(proxies: [KernelProxy], profile: Profile,
                                 health: [String: OutboundHealth]) -> [ControlNode] {
        let known = Dictionary(profile.outbounds.map { ($0.name.lowercased(), $0) }) { first, _ in first }
        var membership: [String: [String]] = [:]
        for group in proxies where group.isGroup {
            for member in group.members { membership[member.lowercased(), default: []].append(group.name) }
        }
        return KernelProxy.ordered(proxies).filter { !$0.isGroup }.map { proxy in
            let key = proxy.name.lowercased()
            let entry = health[key]
            let outbound = known[key]
            let failed = entry.map { $0.latencyMs == nil } ?? proxy.lastTestFailed
            return ControlNode(name: proxy.name,
                               type: outbound?.rawType ?? proxy.type,
                               server: outbound?.host ?? "",
                               port: Int(outbound?.port ?? 0),
                               dialable: proxy.isTestable,
                               groups: membership[key] ?? [],
                               latencyMs: entry?.latencyMs ?? proxy.latestLatencyMs,
                               checkedAtMs: (entry?.checkedAt ?? proxy.latestSampleAt)
                                   .map { $0.timeIntervalSince1970 * 1000 },
                               lastError: entry?.lastError ?? (proxy.lastTestFailed ? "内核最近一次测速失败" : nil),
                               consecutiveFailures: entry?.consecutiveFailures ?? (proxy.lastTestFailed ? 1 : 0))
        }
    }

    // MARK: - Ports

    /// Ports a start would bind, in bind order.
    static func portRequests(for profile: Profile, kernel: ExecutionKernel) -> [PortRequest] {
        let general = profile.general
        let dns: UInt16? = (general.dnsHijack && kernel == .native) ? profile.dns.listenPort : nil
        return PortAudit.requests(mixed: general.mixedPort, http: general.httpPort, socks: general.socksPort,
                                  dns: dns, control: general.controlEnabled ? general.controlPort : nil)
    }

    public func portRequests() -> [PortRequest] {
        Self.portRequests(for: profile, kernel: executionKernel)
    }

    /// Read-only audit for the UI: who holds the ports, and is a foreign kernel
    /// running beside ours. Runs the shell tools off the main actor.
    public func portReport() async -> PortReport {
        let requests = portRequests()
        let own = Self.ownPIDs(managedKernel.childPID)
        return await Task.detached(priority: .utility) { PortAudit.report(requests, excluding: own) }.value
    }

    /// This process plus the kernel child it owns — the two listeners that are not
    /// conflicts. Anything else on those ports is.
    nonisolated static func ownPIDs(_ child: Int32?) -> Set<Int32> {
        var pids: Set<Int32> = [getpid()]
        if let child, child > 0 { pids.insert(child) }
        return pids
    }

    public func controlSpeedTestNode(name: String, url: String?, sizeMb: Int?) async throws -> ControlNodeSpeedResult {
        guard executionKernel == .native else {
            throw ControlError.badRequest("Mihomo 模式请在内核面板中测速")
        }
        guard let outbound = profile.outbound(named: name) else {
            throw ControlError.notFound("node \(name)")
        }
        guard outbound.type.isDialable, outbound.type != .reject else {
            throw ControlError.badRequest("\(outbound.name) 是内置策略，不参与测速")
        }
        guard !speedTestRunning else {
            throw ControlError.unavailable("另一个测速任务正在进行中")
        }
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawURL = (trimmed?.isEmpty == false) ? trimmed! : "http://cachefly.cachefly.net/100mb.test"
        guard let parsed = URLComponents(string: rawURL),
              parsed.scheme?.lowercased() == "http",
              let host = parsed.host, !host.isEmpty else {
            throw ControlError.badRequest("测速地址必须是 http:// 明文地址（拨号路径无法在流内叠加 TLS）")
        }
        let port = UInt16(clamping: parsed.port ?? 80)
        var path = parsed.path.isEmpty ? "/" : parsed.path
        if let query = parsed.query, !query.isEmpty { path += "?\(query)" }
        let cap = max(1, min(sizeMb ?? 10, 25)) * 1_000_000

        speedTestRunning = true
        defer { speedTestRunning = false }
        let dialer = resolver.map { OutboundDialer(resolver: $0) }
            ?? OutboundDialer(resolver: DNSResolver(config: homeDNS(profile.dns), blocker: nil))
        do {
            let result = try await NodeSpeedTest.measure(dialer: dialer, outbound: outbound,
                                                         host: host, port: port, path: path,
                                                         maxBytes: cap, timeout: 20)
            LPLog.shared.info("health", "\(outbound.name) speed: \(result.mbps) Mbps (\(result.bytes)B)")
            return ControlNodeSpeedResult(name: outbound.name, url: rawURL, bytes: result.bytes,
                                          elapsedMs: result.elapsedMs, mbps: result.mbps,
                                          checkedAtMs: Date().timeIntervalSince1970 * 1000)
        } catch {
            return ControlNodeSpeedResult(name: outbound.name, url: rawURL, bytes: 0, elapsedMs: 0,
                                          mbps: 0, error: error.localizedDescription,
                                          checkedAtMs: Date().timeIntervalSince1970 * 1000)
        }
    }

    // MARK: Reload (hot path)

    /// Applies a profile without touching listeners unless a listening port changed.
    func applyReload(_ loaded: Profile) async throws -> ControlReloadResult {
        guard executionKernel == .native else {
            throw ControlError.badRequest("Mihomo 原始配置需要重新预检并启用；原生规则编辑不会被静默应用")
        }
        let started = Date()
        var applied: [String] = []
        var skipped: [String] = []
        let previous = profile
        let oldGeneral = previous.general
        let newGeneral = loaded.general

        guard state == .running else {
            profile = loaded
            return ControlReloadResult(restarted: false, applied: ["profile"],
                                       skipped: ["engine-not-running"],
                                       ruleCount: ruleEngine?.ruleCount ?? 0,
                                       elapsedMs: Date().timeIntervalSince(started) * 1000)
        }

        let portsChanged = oldGeneral.mixedPort != newGeneral.mixedPort
            || oldGeneral.httpPort != newGeneral.httpPort
            || oldGeneral.socksPort != newGeneral.socksPort
            || oldGeneral.allowLAN != newGeneral.allowLAN

        if portsChanged {
            // Nothing can move a listening socket in place, so this is the one path
            // that restarts. The control listener survives so the HTTP response lands.
            keepControlServerOnTeardown = true
            stop()
            keepControlServerOnTeardown = false
            profile = loaded
            await start()
            guard state == .running else {
                throw ControlError.unavailable("restart failed: \(lastError ?? "unknown")")
            }
            applied.append("restart")
            return ControlReloadResult(restarted: true, applied: applied, skipped: skipped,
                                       ruleCount: ruleEngine?.ruleCount ?? 0,
                                       elapsedMs: Date().timeIntervalSince(started) * 1000)
        }

        let ruleSets = await RuleSetLoader.load(sources: ruleSetSources(for: loaded),
                                                cacheDirectory: store.cacheDirectory)
        loadedRuleSets = ruleSets
        let newEngine = RuleEngine(profile: try homeRouting(loaded), ruleSets: ruleSets)
        ruleEngine = newEngine
        if let routerBox {
            routerBox.swap(newEngine)
        } else {
            routerBox = RouterBox(newEngine)
        }
        applied.append("rules")

        let adblockChanged = previous.adblock != loaded.adblock
        if adblockChanged {
            let listDir = store.ensureBundledLists()
            var listPaths = loaded.adblock.blockLists
            let bundled = listDir.appendingPathComponent("leapin-ads.txt").path
            if loaded.adblock.enabled, !listPaths.contains(bundled) { listPaths.append(bundled) }
            let newBlocker: AdBlockEngine? = loaded.adblock.enabled
                ? (try? AdBlockEngine.load(listPaths: listPaths, allowList: loaded.adblock.allowList))
                : nil
            adblock = newBlocker
            adblockActive = (newBlocker?.ruleCount ?? 0) > 0
            if let blockerBox {
                blockerBox.swap(newBlocker)
            } else {
                blockerBox = BlockerBox(newBlocker)
            }
            applied.append("adblock")
        } else {
            skipped.append("adblock")
        }

        let dnsChanged = previous.dns != loaded.dns || adblockChanged
        let hijackToggled = oldGeneral.dnsHijack != newGeneral.dnsHijack
        if dnsChanged {
            let newResolver = DNSResolver(config: homeDNS(loaded.dns), blocker: adblock)
            resolver = newResolver
            if let resolverBox {
                resolverBox.swap(companyResolver(newResolver))
            } else {
                resolverBox = ResolverBox(companyResolver(newResolver))
            }
            applied.append("dns")
        } else {
            skipped.append("dns")
        }

        if dnsChanged || hijackToggled {
            restartDNSServer(loaded)
            refreshHealthProber(loaded)
            if hijackToggled { applied.append("dns-hijack") }
        }

        if oldGeneral.mitmEnabled != newGeneral.mitmEnabled {
            skipped.append("mitm-requires-restart")
        }
        if oldGeneral.captureEnabled != newGeneral.captureEnabled {
            skipped.append("capture-requires-restart")
        }
        if oldGeneral.bypass != newGeneral.bypass {
            skipped.append("bypass-requires-restart")
        }
        profile = loaded
        applied.append("profile")
        return ControlReloadResult(restarted: false, applied: applied, skipped: skipped,
                                   ruleCount: newEngine.ruleCount,
                                   elapsedMs: Date().timeIntervalSince(started) * 1000)
    }

    // MARK: Control-plane lifecycle

    func startControlPlane() {
        if let server = controlServer, server.isRunning { return }
        guard profile.general.controlEnabled else {
            if let server = controlServer { server.stop(); controlServer = nil }
            controlStartedAt = nil
            return
        }
        let root = store.root
        let configuration = ControlServer.Configuration(
            port: profile.general.controlPort,
            allowLAN: profile.general.controlAllowLAN,
            tokenFile: root.appendingPathComponent("control-token"),
            auditFile: root.appendingPathComponent("control-audit.jsonl"))
        do {
            let server = try ControlServer(configuration: configuration, backend: self)
            try server.start()
            controlServer = server
            controlStartedAt = Date()
            LPLog.shared.info("engine", "控制面已启动 127.0.0.1:\(server.listeningPort ?? 0)")
        } catch {
            // Remote control is a convenience: never fail the proxy because of it.
            LPLog.shared.warn("engine", "控制面未启动：\(error.localizedDescription)")
        }
    }

    // A single, exact home resource bypasses the outbound proxy. Its DNS name
    // resolves to the verified peer address instead of a public DNS upstream.
    private func homeRouting(_ base: Profile) throws -> Profile {
        let home = try HomeConnection.load(root: store.root)
        let company = try CompanyAccessConfiguration.load(root: store.root).active
        try company?.validateLoops(ports: [profile.general.mixedPort, profile.general.httpPort, profile.general.socksPort, managedKernel.proxyPort ?? 0], homeHost: home?.host)
        let routed = home?.routing(base) ?? base
        return try company?.routing(routed) ?? routed
    }
    private func companyResolver(_ base: any NameResolving) -> any NameResolving {
        let hosts = (try? CompanyAccessConfiguration.load(root: store.root))?.active?.systemDNSHosts ?? []
        return CompanyScopedResolver(base: base, hosts: hosts)
    }
    private func homeDNS(_ base: DNSConfig) -> DNSConfig {
        (try? HomeConnection.load(root: store.root))?.dns(base) ?? base
    }
    public func refreshHomeRouting() throws {
        guard !configurationBusy, state != .starting else {
            throw LeapinError.invalidConfiguration("正在切换网络方案，请完成后重试家庭资源")
        }
        let company = try CompanyAccessConfiguration.load(root: store.root).active
        try company?.validateLoops(ports: [profile.general.mixedPort, profile.general.httpPort, profile.general.socksPort, managedKernel.proxyPort ?? 0], homeHost: try HomeConnection.load(root: store.root)?.host)
        guard state == .running else { return }
        var routed = profile
        if executionKernel == .mihomo {
            guard let port = managedKernel.proxyPort, managedKernel.running else {
                throw LeapinError.connectionFailed("Mihomo 尚未就绪，请先恢复网络服务")
            }
            routed.outbounds = [.direct, .reject, OutboundConfig(name: "Mihomo", type: .socks5, host: "127.0.0.1", port: port)]
            routed.groups = []
            routed.rules = [Rule(kind: .match, value: "", policy: "Mihomo")]
        }
        let next = RuleEngine(profile: try homeRouting(routed), ruleSets: loadedRuleSets ?? [:])
        ruleEngine = next
        routerBox?.swap(next)
        let dns = DNSResolver(config: homeDNS(profile.dns), blocker: adblock)
        resolver = dns
        resolverBox?.swap(companyResolver(dns))
        if profile.general.dnsHijack, executionKernel == .native { restartDNSServer(profile) }
    }

    // MARK: Reload helpers

    private func restartDNSServer(_ loaded: Profile) {
        if let server = dnsServer {
            server.stop()
            dnsServer = nil
        }
        guard executionKernel == .native, loaded.general.dnsHijack, let resolver else { return }
        let server = DNSServer(port: loaded.dns.listenPort, resolver: resolver,
                               blocker: blockerBox,
                               fakeIP: loaded.dns.mode == .fakeIP ? FakeIPPool(range: loaded.dns.fakeIPRange) : nil)
        do {
            try server.start()
            dnsServer = server
        } catch {
            LPLog.shared.warn("engine", "DNS 端口 \(loaded.dns.listenPort) 重启失败：\(error.localizedDescription)")
        }
    }

    private func refreshHealthProber(_ loaded: Profile) {
        healthProber?.stop()
        healthProber = nil
        let probes = Self.probeTargets(for: loaded)
        guard !probes.isEmpty, let resolver else { return }
        let prober = HealthProber(dialer: OutboundDialer(resolver: resolver), probes: probes)
        prober.start()
        healthProber = prober
    }

    // MARK: FlowEvent → wire

    static func controlEvent(from event: FlowEvent, seq: Int) -> ControlEvent {
        ControlEvent(
            seq: seq,
            timestampMs: event.timestamp.timeIntervalSince1970 * 1000,
            phase: event.phase.rawValue,
            host: event.host,
            port: Int(event.port),
            policy: event.policy,
            matchedRule: event.matchedRule ?? "",
            outbound: event.outbound,
            sourceApp: event.sourceApp ?? "",
            bytesIn: Int64(event.bytesIn),
            bytesOut: Int64(event.bytesOut),
            durationMs: Double(event.durationMs),
            blockedBy: event.blockedBy ?? "")
    }

    static func controlConnection(from event: FlowEvent) -> ControlConnection {
        ControlConnection(
            id: event.id.uuidString,
            timestampMs: event.timestamp.timeIntervalSince1970 * 1000,
            phase: event.phase.rawValue,
            host: event.host,
            port: Int(event.port),
            network: event.network,
            policy: event.policy,
            matchedRule: event.matchedRule ?? "",
            outbound: event.outbound,
            sourceApp: event.sourceApp ?? "",
            sourcePID: event.sourcePID ?? 0,
            bytesIn: Int64(event.bytesIn),
            bytesOut: Int64(event.bytesOut),
            durationMs: Double(event.durationMs),
            chainSummary: event.chain?.summary ?? "")
    }

    private static func ruleLabel(_ rule: Rule) -> String {
        rule.raw.isEmpty ? "FINAL,\(rule.value),\(rule.policy)" : rule.raw
    }
}


/// Carries the kernel across a task group. ManagedMihomo is main-actor isolated;
/// the box only lets a detached task `await` it instead of reading its state.
private final class KernelHandle: @unchecked Sendable {
    let kernel: ManagedMihomo
    init(_ kernel: ManagedMihomo) { self.kernel = kernel }
}
