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
    /// 拖拽轻微旋转星域 3D 相机视角（双击复位）。
    @State private var dragYaw: Double = 0
    @State private var dragPitch: Double = 0
    @State private var lastDrag: CGSize = .zero

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }
    private var connected: Bool { running && engine.systemProxyActive }

    // MARK: 图

    var body: some View {
        GeometryReader { geo in
            let mouseYaw = mouse.map { ($0.x / max(geo.size.width, 1) - 0.5) * 0.22 } ?? 0
            let mousePitch = mouse.map { ($0.y / max(geo.size.height, 1) - 0.5) * 0.14 } ?? 0
            let g = LPPlanetGeometry(size: geo.size,
                                     yaw: reduceMotion ? 0 : dragYaw + mouseYaw,
                                     pitch: reduceMotion ? 0.24 : 0.24 + dragPitch + mousePitch)
            ZStack(alignment: .topLeading) {
                canvas(g)
                planetButtons(g)
                macLabel(g)
                commandPost(g)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard !reduceMotion else { return }
                        let dx = value.translation.width - lastDrag.width
                        let dy = value.translation.height - lastDrag.height
                        lastDrag = value.translation
                        dragYaw = min(0.65, max(-0.65, dragYaw + Double(dx) * 0.0045))
                        dragPitch = min(0.38, max(-0.22, dragPitch + Double(dy) * 0.0035))
                    }
                    .onEnded { _ in lastDrag = .zero }
            )
            .onTapGesture(count: 2) {
                LPMotion.run(LPMotion.spring) { dragYaw = 0; dragPitch = 0 }
            }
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

        // 深空星云 + 真 3D 球壳星尘（随相机转动呈现立体视差）。
        for (world, radius, alpha) in [(Vec3(-260, 140, -280), 280.0, 0.055),
                                       (Vec3(280, -80, -240), 310.0, 0.045)] {
            let p = g.camera.project(world)
            context.fill(circle(p.point, radius * p.scale), with: .radialGradient(
                Gradient(colors: [LP.text.opacity(alpha), .clear]),
                center: p.point, startRadius: 0, endRadius: radius * p.scale))
        }
        let drift = reduceMotion ? 0 : clock * 0.025
        for index in 0..<140 {
            let base = Spatial3D.fibonacciPoint(index: index, total: 140, radius: index % 2 == 0 ? 520 : 380)
            let p = g.camera.project(base.rotatedY(drift))
            let twinkle: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 0.9 + Double(index) * 1.7)
            let radius = CGFloat(max(0.6, (index % 11 == 0 ? 1.8 : 1.0) * p.scale))
            context.fill(circle(p.point, radius),
                         with: .color(ink.opacity((0.035 + 0.065 * twinkle) * p.fog)))
        }

        // 3D 航线：从这台 Mac 弧向三颗星球的立体曲线。接通才亮。
        for planet in LPPlanet.allCases {
            var route = Path()
            let steps = 36
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let pt = g.routePoint(planet, t: t)
                if i == 0 { route.move(to: pt) } else { route.addLine(to: pt) }
            }
            let lit = running && (planet == .leapin || planetIsEngaged(planet))
            if lit {
                context.stroke(route, with: .color(planet.color.opacity(0.32)),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 7],
                                                  dashPhase: reduceMotion ? 0 : -CGFloat(clock * 12).truncatingRemainder(dividingBy: 9)))
            } else {
                context.stroke(route, with: .color(ink.opacity(0.14)),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [2, 7]))
            }
        }

        // 三颗星球按 3D 深度从远到近画（真遮挡关系）。
        let sortedPlanets = LPPlanet.allCases.sorted { g.target($0).depth < g.target($1).depth }
        for planet in sortedPlanets {
            drawPlanet(context, planet: planet, geometry: g, now: now, clock: clock)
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

        // 大气辉光（净化星球多一层厚重电离大气层，随真实过滤率增强）。
        let haloFactor: CGFloat = planet == .purify
            ? (alive ? 1.56 + CGFloat(status.filteredRate) * 0.25 : 1.28)
            : (alive ? 1.42 : 1.22)
        let halo: CGFloat = target.radius * haloFactor
        context.fill(circle(target.center, halo), with: .radialGradient(
            Gradient(colors: [color.opacity(alive ? 0.25 : 0.10), .clear]),
            center: target.center, startRadius: target.radius * 0.58, endRadius: halo))

        // 净化星球的双层大气层外壳 + 真实过滤率电离能量弧。
        if planet == .purify {
            let outerAtmo = target.radius * 1.24
            let innerAtmo = target.radius * 1.12
            context.stroke(circle(target.center, outerAtmo),
                           with: .color(color.opacity(alive ? 0.34 : 0.16)),
                           style: StrokeStyle(lineWidth: 1.2, dash: [3, 6],
                                              dashPhase: reduceMotion ? 0 : -CGFloat(clock * 8).truncatingRemainder(dividingBy: 9)))
            context.stroke(circle(target.center, innerAtmo),
                           with: .color(color.opacity(alive ? 0.55 : 0.22)), lineWidth: 1.6)
            if status.inspected > 0, status.filteredRate > 0 {
                var arc = Path()
                let sweep = max(18, min(330, status.filteredRate * 360))
                arc.addArc(center: target.center, radius: innerAtmo,
                           startAngle: .degrees(-90 - sweep / 2), endAngle: .degrees(-90 + sweep / 2), clockwise: false)
                context.stroke(arc, with: .color(LP.accent.opacity(0.92)),
                               style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
            }
        }

        // 星环的远半（3D 真实 Z 深度在星球后面的部分）。
        if planet == .leapin {
            for seg in g.planetRingSegments(planet, front: false) {
                context.stroke(seg, with: .color(color.opacity(0.32)),
                               style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
        }

        // 球体：受光面朝上的双层渐变 + 3D 纬线网格（建立球体体积感）。
        context.fill(circle(target.center, target.radius), with: .radialGradient(
            Gradient(colors: [color.opacity(alive ? 0.34 : 0.15), color.opacity(0.05), .clear]),
            center: CGPoint(x: target.center.x - target.radius * 0.35, y: target.center.y - target.radius * 0.45),
            startRadius: 0, endRadius: target.radius * 1.6))
        context.fill(circle(target.center, target.radius), with: .radialGradient(
            Gradient(colors: [LP.text.opacity(0.11), .clear]),
            center: CGPoint(x: target.center.x + target.radius * 0.5, y: target.center.y + target.radius * 0.55),
            startRadius: 0, endRadius: target.radius * 1.35))

        // 表面 3D 经纬线 + 流动光带：贴着球面，在图层副本里裁剪。
        context.drawLayer { layer in
            layer.clip(to: circle(target.center, target.radius - 1.2))
            for frac in [-0.45, 0.0, 0.45] {
                let ry = target.radius * 0.24
                let cy = target.center.y + target.radius * CGFloat(frac)
                let rx = target.radius * CGFloat(max(0.2, (1 - frac * frac).squareRoot()))
                layer.stroke(Path(ellipseIn: CGRect(x: target.center.x - rx, y: cy - ry, width: rx * 2, height: ry * 2)),
                             with: .color(color.opacity(alive ? 0.14 : 0.08)), lineWidth: 0.9)
            }
            if alive, !reduceMotion {
                for (offset, speed, width) in [(0.0, 0.06, 2.0), (2.1, -0.045, 1.4), (4.2, 0.05, 1.0)] {
                    let phase = clock * speed + offset
                    var band = Path()
                    band.addArc(center: target.center, radius: target.radius * (0.55 + 0.16 * abs(sin(phase * 0.7))),
                                startAngle: .degrees(phase * 57 + 20), endAngle: .degrees(phase * 57 + 150), clockwise: false)
                    layer.stroke(band, with: .color(color.opacity(0.45)), lineWidth: width)
                }
            }
        }

        // 星环的近半（3D 真实 Z 深度在星球前方的部分，盖在球体上面）。
        if planet == .leapin {
            for seg in g.planetRingSegments(planet, front: true) {
                context.stroke(seg, with: .color(color.opacity(0.82)),
                               style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
            }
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
            if engine.profile.adblock.enabled {
                if status.inspected > 0 {
                    return "大气层已过滤 \(status.filteredRateText) · 拦 \(status.blocked)/访 \(status.inspected)"
                }
                return "大气层守护中 · \(engine.adblockRuleCount) 条在守"
            }
            return status.blocked > 0 ? "大气层未开启 · 历史拦 \(status.blocked) 次" : "大气层未开启"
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
        if packet.kind == .blocked {
            return g.routePoint(packet.planet, t: progress * 0.88)
        }
        return g.routePoint(packet.planet, t: progress)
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

/// 星域的 3D 几何：三颗星球与出发点活在真实 3D 坐标系里，经 Camera3D 透视投影。
struct LPPlanetGeometry {
    let size: CGSize
    let camera: Camera3D
    let macWorld: Vec3
    let mac: CGPoint

    init(size: CGSize, yaw: Double = 0, pitch: Double = 0.24) {
        self.size = size
        let minDim = Double(min(size.width, size.height))
        let focal = max(560, minDim * 1.15)
        let distance = focal * 1.05
        let cam = Camera3D(center: CGPoint(x: size.width / 2, y: size.height * 0.48),
                           focal: focal, distance: distance, yaw: yaw, pitch: pitch)
        self.camera = cam
        self.macWorld = Vec3(0, -Double(size.height) * 0.34, 150)
        self.mac = cam.project(macWorld).point
    }

    private func worldCenter(_ planet: LPPlanet) -> Vec3 {
        let spreadX = Double(min(size.width * 0.25, 310))
        let spreadY = Double(min(size.height * 0.16, 130))
        switch planet {
        case .leapin: return Vec3(0, spreadY, -70)
        case .purify: return Vec3(-spreadX, -spreadY * 0.22, 60)
        case .fuse: return Vec3(spreadX, -spreadY * 0.22, 40)
        }
    }

    private func baseRadius(_ planet: LPPlanet) -> Double {
        let base = Double(min(size.width, size.height))
        switch planet {
        case .leapin: return base * 0.118
        case .purify, .fuse: return base * 0.080
        }
    }

    /// 星球投影结果：带真实 3D 缩放半径、深度与大气边缘撞击点。
    func target(_ planet: LPPlanet) -> (center: CGPoint, radius: CGFloat, edge: CGPoint, impact: CGPoint, depth: Double) {
        let world = worldCenter(planet)
        let proj = camera.project(world)
        let r = CGFloat(baseRadius(planet) * proj.scale)
        let edge = CGPoint(x: proj.point.x + (planet == .purify ? -r * 1.12 : r * 1.12),
                           y: proj.point.y - r * 0.36)
        let impact = CGPoint(x: edge.x + (planet == .purify ? -24 : 24), y: edge.y - 18)
        return (proj.point, r, edge, impact, proj.depth)
    }

    /// 3D 航线采样点：从 Mac 到星球的立体弧线。
    func routePoint(_ planet: LPPlanet, t: Double) -> CGPoint {
        let end = worldCenter(planet)
        let mid = Vec3.lerp(macWorld, end, 0.5)
        let control = Vec3(mid.x * 1.18, mid.y + 42, mid.z + 65)
        return camera.project(Vec3.quad(macWorld, control, end, t)).point
    }

    /// Leapin 星球的 3D 倾斜星环：采样 3D 轨道点并按变换后的 Z 深度分成「球后 / 球前」两批线段。
    func planetRingSegments(_ planet: LPPlanet, front: Bool) -> [Path] {
        let centerWorld = worldCenter(planet)
        let centerDepth = camera.transform(centerWorld).z
        let orbit = Orbit3D(radius: baseRadius(planet) * 1.78, tiltX: 0.36, tiltZ: -0.22, yOffset: 0)
        let samples = orbit.sample(steps: 96)
        var paths: [Path] = []
        var current: Path?
        for worldOffset in samples {
            let worldPt = centerWorld + worldOffset
            let proj = camera.project(worldPt)
            let isFront = proj.depth >= centerDepth
            if isFront == front {
                if current == nil {
                    var p = Path()
                    p.move(to: proj.point)
                    current = p
                } else {
                    current?.addLine(to: proj.point)
                }
            } else if let finished = current {
                paths.append(finished)
                current = nil
            }
        }
        if let finished = current { paths.append(finished) }
        return paths
    }
}
