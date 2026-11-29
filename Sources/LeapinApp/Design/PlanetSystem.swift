import SwiftUI
import LeapinRuntime

// MARK: - 星域（god 视角）：三颗星球
//
// 使用者的视角是「信息在网络中传递」：这台 Mac 在画面下缘，真实流量按决策飞向对应的
// 星球——走代理的飞向 Leapin 星球，被拦的飞向净化星球（撞上大气层弹开烧毁），
// 回家/内网的飞向融合星球，直连的落向本地的地面。
// 三颗星球就是全部一级导航：点谁，镜头就推近谁，进入它的内部模型（宇航员视角）。

/// 星域里的三颗星球。顺序即飞行顺序：先体验，再净化，再融合。
enum LPPlanet: String, CaseIterable, Identifiable {
    case leapin, purify, fuse

    var id: String { rawValue }

    var title: String {
        switch self {
        case .leapin: return "Leapin"
        case .purify: return "净化"
        case .fuse: return "融合"
        }
    }

    var role: String {
        switch self {
        case .leapin: return "网络体验"
        case .purify: return "净化层"
        case .fuse: return "融合网络"
        }
    }

    var section: AppModel.Section {
        switch self {
        case .leapin: return .leapin
        case .purify: return .purify
        case .fuse: return .fuse
        }
    }

    var icon: String {
        switch self {
        case .leapin: return "network"
        case .purify: return "leaf"
        case .fuse: return "arrow.triangle.merge"
        }
    }

    var color: Color {
        switch self {
        case .leapin: return LP.accent
        case .purify: return LP.mint
        case .fuse: return LP.amber
        }
    }
}

@MainActor
struct LPPlanetSystem: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lpWindowWidth) private var windowWidth

    @State private var packets: [LPSpacePacket] = []
    @State private var budget = 0.0
    @State private var lastBlocked = 0
    @State private var planetPulse: [String: Date] = [:]
    @State private var ask = ""
    @FocusState private var askFocused: Bool
    @State private var departing: UnitPoint?
    @State private var mouse: CGPoint?
    @State private var settled = false

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }
    private var connected: Bool { running && engine.systemProxyActive }

    // MARK: 图

    var body: some View {
        GeometryReader { geo in
            let g = LPPlanetGeometry(size: geo.size)
            ZStack(alignment: .topLeading) {
                canvas(g)
                planetButtons(g)
                macLabel(g)
                commandPost(g)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): mouse = location
                case .ended: mouse = nil
                @unknown default: break
                }
            }
            .scaleEffect(departing == nil ? 1 : 2.2, anchor: departing ?? .center)
            .opacity(departing == nil ? 1 : 0)
            .lpAnimation(LPMotion.emphasized, value: departing)
        }
        .task(id: engine.state) { await drive() }
        .task {
            try? await Task.sleep(for: .milliseconds(900))
            settled = true
        }
        .onChange(of: app.searchFocusRequest) { _, _ in askFocused = true }
    }

    private var animating: Bool {
        !reduceMotion && (running || !settled || !packets.isEmpty || !planetPulse.isEmpty || ask != "")
    }

    private func canvas(_ g: LPPlanetGeometry) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !animating)) { timeline in
            Canvas { context, _ in
                draw(context, geometry: g, now: timeline.date)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func circle(_ point: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(center: point, radius: radius))
    }

    private func text(_ context: GraphicsContext, _ string: String, at point: CGPoint, anchor: UnitPoint = .center,
                      size: CGFloat = 11, weight: Font.Weight = .medium, color: Color, tracking: CGFloat = 0) {
        context.draw(Text(string).font(.system(size: size, weight: weight)).tracking(tracking).foregroundColor(color),
                     at: point, anchor: anchor)
    }

    // MARK: 画

    private func draw(_ context: GraphicsContext, geometry g: LPPlanetGeometry, now: Date) {
        let clock = now.timeIntervalSinceReferenceDate
        let ink = LP.text

        // 深空的底：两团极淡的星云让空间有远近，星尘三层视差。
        for (center, radius, alpha) in [(CGPoint(x: g.size.width * 0.24, y: g.size.height * 0.2), 260.0, 0.05),
                                        (CGPoint(x: g.size.width * 0.82, y: g.size.height * 0.68), 300.0, 0.04)] {
            context.fill(circle(center, radius), with: .radialGradient(
                Gradient(colors: [LP.text.opacity(alpha), .clear]), center: center, startRadius: 0, endRadius: radius))
        }
        let parallax = mouse.map { point in
            CGSize(width: point.x / max(g.size.width, 1) - 0.5, height: point.y / max(g.size.height, 1) - 0.5)
        } ?? .zero
        for index in 0..<130 {
            let far = index < 70
            let seed = Double(index)
            let x = (seed * 127.1).truncatingRemainder(dividingBy: max(g.size.width, 1))
                + (far ? parallax.width * 8 : parallax.width * 22)
            let y = (seed * 311.7).truncatingRemainder(dividingBy: max(g.size.height, 1))
                + (far ? parallax.height * 6 : parallax.height * 15)
            let twinkle: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 0.9 + seed * 1.7)
            let radius: CGFloat = (far ? 0.8 : 1.3) + (index % 13 == 0 ? 0.7 : 0)
            context.fill(circle(CGPoint(x: x, y: y), radius),
                         with: .color(ink.opacity((far ? 0.03 : 0.05) + 0.06 * twinkle)))
        }

        // 三颗星球，各配各的质感与状态。
        for planet in LPPlanet.allCases {
            drawPlanet(context, planet: planet, geometry: g, now: now, clock: clock)
        }

        // 航线：从这台 Mac 到每颗星球的淡淡的弧。接通才亮。
        for planet in LPPlanet.allCases {
            var route = Path()
            route.move(to: g.mac)
            route.addQuadCurve(to: g.target(planet).center,
                               control: g.routeControl(planet))
            let lit = running && (planet == .leapin || planetIsEngaged(planet))
            if lit {
                context.stroke(route, with: .color(planet.color.opacity(0.30)),
                               style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [1, 7],
                                                  dashPhase: reduceMotion ? 0 : -CGFloat(clock * 10).truncatingRemainder(dividingBy: 8)))
            } else {
                context.stroke(route, with: .color(ink.opacity(0.14)),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [2, 7]))
            }
        }

        // 包：信息在网络中传递。种类来自真实决策，去向就是星球的方位。
        let fade = 1.0
        for packet in packets {
            let progress = now.timeIntervalSince(packet.start) / packet.duration
            if progress < 0 || progress > 1 { continue }
            let target = g.target(packet.planet)
            if packet.kind == .blocked, progress > 0.82 {
                // 撞上净化星球的大气层：弹开、烧毁。
                let burst = (progress - 0.82) / 0.18
                let bounce = LPMapMath.lerp(target.edge, target.impact, burst)
                context.fill(circle(bounce, 3.6 * (1 - burst)), with: .color(LP.danger.opacity(fade * (1 - burst))))
                context.stroke(circle(target.center, target.radius + 6 + 16 * burst),
                               with: .color(LP.danger.opacity(fade * 0.5 * (1 - burst))), lineWidth: 1.6)
                continue
            }
            let point = packetPosition(packet, geometry: g, progress: progress)
            for step in 1...4 {
                let tail = progress - Double(step) * 0.026
                if tail > 0 {
                    context.fill(circle(packetPosition(packet, geometry: g, progress: tail), 3.2 - Double(step) * 0.55),
                                 with: .color(packet.color.opacity(fade * (0.22 - Double(step) * 0.04))))
                }
            }
            context.fill(circle(point, 3.4), with: .color(packet.color.opacity(fade)))
        }

        // 「办到了」的涟漪：指挥台每办完一件事，对应的星球就荡一圈。
        for (key, at) in planetPulse {
            guard let planet = LPPlanet(rawValue: key) else { continue }
            let target = g.target(planet)
            let age = now.timeIntervalSince(at)
            if age >= 0, age < 0.8 {
                let t = age / 0.8
                context.stroke(circle(target.center, target.radius + 8 + 40 * LPMapMath.easeOut(t)),
                               with: .color(planet.color.opacity(0.6 * (1 - t))), lineWidth: 2)
            }
        }

        // 这台 Mac：一切信息的出发点。
        context.fill(circle(g.mac, 6), with: .color(ink.opacity(0.9)))
        if running {
            let breath: CGFloat = reduceMotion ? 14 : 14 + 3 * sin(clock * 2.6)
            context.fill(circle(g.mac, breath), with: .radialGradient(
                Gradient(colors: [LP.text.opacity(0.25), .clear]), center: g.mac, startRadius: 0, endRadius: breath))
        }
    }

    private func planetIsEngaged(_ planet: LPPlanet) -> Bool {
        switch planet {
        case .leapin: return true
        case .purify: return engine.profile.adblock.enabled || status.blocked > 0
        case .fuse: return app.home.saved != nil || app.company.active != nil
        }
    }

    /// 星球本体：球体渐变（受光面朝上）+ 大气辉光 + 表面光带（运行时流动）+ 星环 + 卫星。
    private func drawPlanet(_ context: GraphicsContext, planet: LPPlanet, geometry g: LPPlanetGeometry,
                            now: Date, clock: Double) {
        let target = g.target(planet)
        let color = planet.color
        let alive = running && planetIsEngaged(planet)

        // 大气辉光。
        let halo: CGFloat = target.radius * (alive ? 1.42 : 1.22)
        context.fill(circle(target.center, halo), with: .radialGradient(
            Gradient(colors: [color.opacity(alive ? 0.22 : 0.10), .clear]),
            center: target.center, startRadius: target.radius * 0.6, endRadius: halo))

        // 星环的远半（画在球体后面）。
        if planet == .leapin {
            context.stroke(g.planetRing(planet, front: false), with: .color(color.opacity(0.35)),
                           style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 5]))
        }

        // 球体：受光面朝上的双层渐变。
        context.fill(circle(target.center, target.radius), with: .radialGradient(
            Gradient(colors: [color.opacity(alive ? 0.30 : 0.14), color.opacity(0.04), .clear]),
            center: CGPoint(x: target.center.x - target.radius * 0.35, y: target.center.y - target.radius * 0.45),
            startRadius: 0, endRadius: target.radius * 1.6))
        context.fill(circle(target.center, target.radius), with: .radialGradient(
            Gradient(colors: [LP.text.opacity(0.10), .clear]),
            center: CGPoint(x: target.center.x + target.radius * 0.5, y: target.center.y + target.radius * 0.55),
            startRadius: 0, endRadius: target.radius * 1.35))

        // 表面光带：贴着球面的几条弧，运行时缓慢流动——星球活着的样子。
        // 在图层副本里裁剪，不污染外面的绘制状态。
        if alive, !reduceMotion {
            context.drawLayer { layer in
                layer.clip(to: circle(target.center, target.radius - 1.5))
                for (offset, speed, width) in [(0.0, 0.06, 2.0), (2.1, -0.045, 1.4), (4.2, 0.05, 1.0)] {
                    let phase = clock * speed + offset
                    var band = Path()
                    band.addArc(center: target.center, radius: target.radius * (0.55 + 0.16 * abs(sin(phase * 0.7))),
                                startAngle: .degrees(phase * 57 + 20), endAngle: .degrees(phase * 57 + 150), clockwise: false)
                    layer.stroke(band, with: .color(color.opacity(0.45)), lineWidth: width)
                }
            }
        }

        // 星环的近半（盖在球体上面）。
        if planet == .leapin {
            context.stroke(g.planetRing(planet, front: true), with: .color(color.opacity(0.75)), lineWidth: 2.2)
        }

        // 轮廓线。
        context.stroke(circle(target.center, target.radius), with: .color(color.opacity(alive ? 0.7 : 0.4)),
                       lineWidth: 1.4)

        // 卫星：融合星球上，一颗卫星就是一条已融合的通路。
        let satellites = planetSatellites(planet)
        for (index, lit) in satellites.enumerated() where lit != nil {
            let angle = (clock * (planet == .fuse ? 0.16 : 0.24) + Double(index) * 2.2).truncatingRemainder(dividingBy: .pi * 2)
            let orbit = target.radius + CGFloat(9 + index * 4)
            let point = CGPoint(x: target.center.x + CGFloat(cos(angle)) * orbit,
                                y: target.center.y + CGFloat(sin(angle)) * orbit * 0.72)
            context.fill(circle(point, 2.6), with: .color((lit ?? LP.textSecondary)))
        }

        // 星球名与角色：贴在星球外侧下方。
        text(context, planet.title, at: CGPoint(x: target.center.x, y: target.center.y + target.radius + 26),
             size: 19, weight: .semibold, color: LP.text, tracking: 1.5)
        text(context, planet.role, at: CGPoint(x: target.center.x, y: target.center.y + target.radius + 44),
             size: 11, weight: .medium, color: LP.textTertiary, tracking: 2)
        text(context, planetStatus(planet), at: CGPoint(x: target.center.x, y: target.center.y + target.radius + 60),
             size: 11, weight: .medium, color: planet.color.opacity(0.9))
    }

    /// 星球的卫星：Leapin 三颗（代理、抓包、观察），净化看开关，融合看已绑定几条通路。
    private func planetSatellites(_ planet: LPPlanet) -> [Color?] {
        switch planet {
        case .leapin:
            return running ? [LP.accent, LP.textSecondary, LP.textSecondary] : [nil, nil, nil]
        case .purify:
            return engine.profile.adblock.enabled ? [LP.mint, LP.mint.opacity(0.5)] : [nil]
        case .fuse:
            var result: [Color?] = []
            if app.home.saved != nil { result.append(app.home.snapshot?.state == "Running" ? LP.mint : LP.textSecondary) }
            if app.company.active != nil { result.append(LP.amber) }
            if !engine.profile.outbounds.isEmpty { result.append(LP.textSecondary) }
            return result
        }
    }

    private func planetStatus(_ planet: LPPlanet) -> String {
        switch planet {
        case .leapin:
            if case .failed = engine.state { return "没能启动" }
            if connected { return "已接管 · \(status.rates.downText)" }
            if running { return "运行中 · 未接管" }
            return "待命"
        case .purify:
            if engine.profile.adblock.enabled { return "已拦 \(status.blocked) · \(engine.adblockRuleCount) 条在守" }
            return "尚未开启 · \(status.blocked) 次拦截记录"
        case .fuse:
            var count = 0
            var total = 0
            if app.home.saved != nil { count += 1 }; total += 1
            if app.company.active != nil { count += 1 }; total += 1
            if !engine.profile.outbounds.isEmpty { count += 1 }; total += 1
            return count == 0 ? "未融合 · 点进去定制" : "\(count)/\(total) 条通路已融合"
        }
    }

    // MARK: 包

    private func packetPosition(_ packet: LPSpacePacket, geometry g: LPPlanetGeometry, progress: Double) -> CGPoint {
        let target = g.target(packet.planet)
        let end = packet.kind == .blocked ? target.edge : target.center
        return LPMapMath.quad(g.mac, g.routeControl(packet.planet), end, progress)
    }

    // MARK: 喂数据

    private func drive() async {
        lastBlocked = status.blocked
        resident.update(from: engine)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            resident.update(from: engine)
            spawn()
        }
    }

    /// 包的投放：种类取自最近的真实决策，去向就是星球的方位。没在跑就不放。
    private func spawn() {
        packets.removeAll { Date().timeIntervalSince($0.start) > $0.duration + 0.4 }
        guard running, !reduceMotion else { return }
        let rate = status.rates.down + status.rates.up
        budget += min(14, log2(1 + rate / 1200)) * 0.2

        let delta = max(0, status.blocked - lastBlocked)
        lastBlocked = status.blocked
        for _ in 0..<min(delta, 5) {
            packets.append(LPSpacePacket(kind: .blocked, planet: .purify,
                                         start: Date().addingTimeInterval(.random(in: 0...0.2)),
                                         duration: .random(in: 1.0...1.3)))
        }

        let recent = status.recent
        _ = recent
        while budget >= 1 {
            budget -= 1
            // god 视角只画「被接住的」流量：走代理的飞 Leapin 星球；直连留在本地，不上航线。
            packets.append(LPSpacePacket(kind: .proxy, planet: .leapin,
                                         start: Date().addingTimeInterval(.random(in: 0...0.15)),
                                         duration: .random(in: 1.1...1.5)))
        }
        // 融合的通路有它自己的心跳：绑了回家/公司，就有包在飞。
        if app.home.saved != nil || app.company.active != nil {
            if Double.random(in: 0...1) < 0.14 {
                packets.append(LPSpacePacket(kind: .fuse, planet: .fuse,
                                             start: Date(), duration: .random(in: 1.2...1.6)))
            }
        }
        if packets.count > 80 { packets.removeFirst(packets.count - 80) }
    }

    // MARK: 走过去

    private func depart(_ planet: LPPlanet, geometry g: LPPlanetGeometry? = nil) {
        guard !reduceMotion, let g else {
            app.go(to: planet.section)
            return
        }
        let point = g.target(planet).center
        withAnimation(LPMotion.emphasized) {
            departing = UnitPoint(x: point.x / max(g.size.width, 1), y: point.y / max(g.size.height, 1))
        }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            app.go(to: planet.section)
        }
    }

    // MARK: 覆盖层

    private func planetButtons(_ g: LPPlanetGeometry) -> some View {
        ForEach(LPPlanet.allCases) { planet in
            let target = g.target(planet)
            Button { depart(planet, geometry: g) } label: {
                Circle()
                    .fill(Color.clear)
                    .frame(width: target.radius * 2 + 20, height: target.radius * 2 + 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .position(target.center)
            .help("进入 \(planet.title) · \(planet.role)")
            .accessibilityLabel("\(planet.title)星球，\(planetStatus(planet))，点按进入")
        }
    }

    private func macLabel(_ g: LPPlanetGeometry) -> some View {
        Text("这台 Mac")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(LP.textSecondary)
            .fixedSize()
            .position(x: g.mac.x, y: g.mac.y - 20)
            .allowsHitTesting(false)
    }

    // MARK: 指挥台

    /// god 视角的指挥台：跨越 chips + 命令栏。办到的在星球上荡涟漪，缺配置的如实说。
    private func commandPost(_ g: LPPlanetGeometry) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                leapChip("一键全通", icon: "bolt.fill") { run(.allPass) }
                leapChip("回家", icon: "house") { run(.home) }
                leapChip("广告清理", icon: "hand.raised") { run(.adblock) }
                leapChip("Agent 加速", icon: "sparkles") { run(.agent) }
            }
            LPAskField(text: $ask, placeholder: "一句话办到，或输入域名看它走哪", focus: $askFocused) { text in
                runText(text)
            }
            .frame(width: min(420, g.size.width - 2 * 60))
        }
        .position(x: g.size.width / 2, y: g.size.height - 50)
    }

    private func leapChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(LP.onInk)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(LP.ink))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    // MARK: 意图（与星图同一套真实引擎调用）

    private enum Intent {
        case allPass, home, adblock, agent
        case url(SiteTarget)
    }

    private func resolveIntent(_ raw: String) -> Intent? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let t = text.lowercased()
        if t.contains("全") && (t.contains("通") || t.contains("开")) || t.contains("all") { return .allPass }
        if t.contains("内网") || t.contains("公司") || t.contains("融合") { return .allPass }
        if t.contains("家") || t.contains("nas") { return .home }
        if t.contains("广告") || t.contains("净化") { return .adblock }
        if t.contains("agent") || t.contains("gemini") || t.contains("claude") || t.contains("dia")
            || t == "ai" || t.hasPrefix("ai ") || t.contains("ai加速") { return .agent }
        return SiteTarget(text).map { .url($0) }
    }

    private func pulse(_ planet: LPPlanet) {
        planetPulse[planet.rawValue] = Date()
    }

    private func run(_ intent: Intent) {
        switch intent {
        case .allPass:
            pulse(.leapin); pulse(.purify); pulse(.fuse)
            Task { await allPass() }
        case .home:
            pulse(.fuse)
            if app.home.saved != nil {
                Task {
                    await app.home.reconnect()
                    if app.home.failed {
                        app.showToast(app.home.message ?? "回家没有连上", kind: .error)
                    } else {
                        app.showToast("回家已连接 · \(app.home.saved?.peerName ?? "")", kind: .success)
                    }
                }
            } else {
                app.showToast("还没绑定回家，先去融合星球把它连上", kind: .info)
                depart(.fuse)
            }
        case .adblock:
            pulse(.purify)
            if engine.profile.adblock.enabled {
                app.showToast("广告清理开着呢（\(engine.adblockRuleCount) 条规则）", kind: .info)
            } else {
                engine.setAdBlockEnabled(true)
                app.showToast("广告清理已开启，净化星球已点亮", kind: .success)
            }
        case .agent:
            pulse(.leapin)
            app.switchScene(.agent)
            if !running { app.connectNetwork() }
        case .url(let site):
            ask = ""
            app.routes.focus(RouteSubject(host: site.host, port: Int(site.port), source: .dashboard))
            app.go(to: .why)
        }
    }

    private func allPass() async {
        var done: [String] = []
        var missing: [String] = []
        if connected {
            done.append("外网已接管")
        } else {
            app.connectNetwork()
            done.append("外网接管中")
        }
        if app.home.saved != nil {
            pulse(.fuse)
            await app.home.reconnect()
            done.append(app.home.failed ? "回家失败" : "回家已连")
            if app.home.failed { missing.append("回家") }
        } else {
            missing.append("回家未绑定")
        }
        if app.company.active != nil {
            done.append("内网已启用")
        } else if let first = app.company.configuration.companies.first {
            pulse(.fuse)
            do {
                try app.company.activate(first.id, apply: { try engine.refreshHomeRouting() })
                done.append("内网已启用")
            } catch {
                missing.append("内网启用失败")
            }
        } else {
            missing.append("内网未配置")
        }
        if engine.profile.adblock.enabled {
            done.append("广告清理开着")
        } else {
            pulse(.purify)
            engine.setAdBlockEnabled(true)
            done.append("广告清理已开")
        }
        let summary = done.joined(separator: " · ")
        if missing.isEmpty {
            app.showToast("一步到位：\(summary)", kind: .success)
        } else {
            app.showToast("\(summary)｜还差：\(missing.joined(separator: "、"))", kind: .info)
        }
    }

    private func runText(_ raw: String) {
        guard let intent = resolveIntent(raw) else {
            app.showToast("请输入域名或一句话：全通、回家、广告清理、Agent 加速", kind: .info)
            return
        }
        ask = ""
        run(intent)
    }
}

/// 一个飞向星球的包：种类来自真实决策。
private struct LPSpacePacket: Identifiable {
    enum Kind { case proxy, direct, blocked, fuse }
    let id = UUID()
    let kind: Kind
    let planet: LPPlanet
    let start: Date
    let duration: Double

    var color: Color {
        switch kind {
        case .proxy, .fuse: return LP.accent
        case .direct: return LP.mint
        case .blocked: return LP.danger.opacity(0.95)
        }
    }
}

/// 星域的几何：三颗星球与出发点。
struct LPPlanetGeometry {
    let size: CGSize
    let mac: CGPoint

    init(size: CGSize) {
        self.size = size
        mac = CGPoint(x: size.width / 2, y: size.height - 96)
    }

    /// 星球的落位与大小：Leapin 最大在上，净化在左下，融合在右下——信息的去处一眼可读。
    func target(_ planet: LPPlanet) -> (center: CGPoint, radius: CGFloat, edge: CGPoint, impact: CGPoint) {
        switch planet {
        case .leapin:
            let center = CGPoint(x: size.width / 2, y: size.height * 0.34)
            let radius = min(size.width, size.height) * 0.115
            return (center, radius, CGPoint(x: center.x, y: center.y - radius), center)
        case .purify:
            let center = CGPoint(x: size.width * 0.26, y: size.height * 0.52)
            let radius = min(size.width, size.height) * 0.082
            return (center, radius, CGPoint(x: center.x - radius, y: center.y - radius * 0.4), center)
        case .fuse:
            let center = CGPoint(x: size.width * 0.74, y: size.height * 0.52)
            let radius = min(size.width, size.height) * 0.082
            return (center, radius, CGPoint(x: center.x + radius, y: center.y - radius * 0.4), center)
        }
    }

    /// 航线的控制点：从 Mac 出发向上散开，弧度朝星球一侧弯。
    func routeControl(_ planet: LPPlanet) -> CGPoint {
        let target = target(planet).center
        let mid = LPMapMath.lerp(mac, target, 0.5)
        let dx = target.x - mac.x
        return CGPoint(x: mid.x + dx * 0.22, y: mid.y - 26)
    }

    /// Leapin 星球的环：椭圆的前后两半分开画，穿过星球。
    /// 椭圆路径的遍历从右缘出发逆时针（上半先走），所以后半是 0…0.5、前半是 0.5…1；
    /// 视觉上错了就对调两半的区间。
    func planetRing(_ planet: LPPlanet, front: Bool) -> Path {
        let target = target(planet)
        var full = Path()
        let rx = target.radius * 1.75
        let ry = target.radius * 0.5
        full.addEllipse(in: CGRect(x: target.center.x - rx, y: target.center.y - ry,
                                   width: rx * 2, height: ry * 2))
        return front ? full.trimmedPath(from: 0.5, to: 1.0) : full.trimmedPath(from: 0, to: 0.5)
    }
}
