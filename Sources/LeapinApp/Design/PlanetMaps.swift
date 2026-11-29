import SwiftUI
import LeapinRuntime

// MARK: - 星球内部模型：净化与融合
//
// 净化星球：使用者的视角是信息流——所有请求从上方涌向净化层，脏的（广告/追踪/遥测）
// 撞在层上弹开烧毁，干净的穿过去落到这台 Mac。层的强度就是去广告开关与规则数。
// 融合星球：内网、公司、回家、NAS、外网订阅绕着核运行，一条通路一颗星；
// 点谁去谁的页面，一键动作直接融合。

@MainActor
struct LPPurifyMap: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var packets: [LPPurifyPacket] = []
    @State private var lastBlocked = 0
    @State private var burst: [UUID: Date] = [:]
    @State private var settled = false
    @State private var showPackImporter = false

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }
    private var enabled: Bool { engine.profile.adblock.enabled }
    private var recentBlocked: [ResidentFlowBrief] {
        status.recent.filter { $0.kind == .blocked }
    }

    var body: some View {
        GeometryReader { geo in
            let g = LPPurifyGeometry(size: geo.size)
            ZStack(alignment: .topLeading) {
                canvas(g)
                shieldLabel(g)
                stats(g)
                recentList(g)
                controls(g)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .fileImporter(isPresented: $showPackImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    _ = url.startAccessingSecurityScopedResource()
                    defer { url.stopAccessingSecurityScopedResource() }
                    app.importPurifyPack(url: url)
                }
            }
        }
        .task(id: engine.state) { await drive() }
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            settled = true
        }
    }

    private var animating: Bool { !reduceMotion && (running || !settled || !packets.isEmpty) }

    private func canvas(_ g: LPPurifyGeometry) -> some View {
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
                      size: CGFloat = 11, weight: Font.Weight = .medium, color: Color) {
        context.draw(Text(string).font(.system(size: size, weight: weight)).foregroundColor(color), at: point, anchor: anchor)
    }

    private func draw(_ context: GraphicsContext, geometry g: LPPurifyGeometry, now: Date) {
        let clock = now.timeIntervalSinceReferenceDate
        let ink = LP.text

        // 星云两层，星球内部和星域是同一个空间。
        for (center, radius, alpha) in [(CGPoint(x: g.size.width * 0.3, y: g.size.height * 0.3), 220.0, 0.05),
                                        (CGPoint(x: g.size.width * 0.74, y: g.size.height * 0.6), 240.0, 0.04)] {
            context.fill(circle(center, radius), with: .radialGradient(
                Gradient(colors: [LP.mint.opacity(alpha + 0.02), .clear]), center: center, startRadius: 0, endRadius: radius))
        }

        // 星尘一层，安静。
        for index in 0..<70 {
            let seed = Double(index)
            let x = (seed * 127.1).truncatingRemainder(dividingBy: max(g.size.width, 1))
            let y = (seed * 311.7).truncatingRemainder(dividingBy: max(g.size.height, 1))
            let twinkle: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 0.9 + seed * 1.7)
            context.fill(circle(CGPoint(x: x, y: y), index % 11 == 0 ? 1.3 : 0.9),
                         with: .color(ink.opacity(0.03 + 0.05 * twinkle)))
        }

        // 净化层：一道横贯的弧形护盾。开着时薄荷绿呼吸，关着时墨色虚线。
        var shield = Path()
        shield.move(to: CGPoint(x: 0, y: g.shieldY))
        shield.addQuadCurve(to: CGPoint(x: g.size.width, y: g.shieldY),
                            control: CGPoint(x: g.size.width / 2, y: g.shieldY - 56))
        if enabled {
            context.stroke(shield, with: .color(LP.mint.opacity(0.85)), lineWidth: 2.2)
            if !reduceMotion {
                let breath = 0.5 + 0.5 * sin(clock * 1.6)
                context.stroke(shield, with: .color(LP.mint.opacity(0.20 + 0.18 * breath)),
                               style: StrokeStyle(lineWidth: 6 + 3 * breath, lineCap: .round))
            }
        } else {
            context.stroke(shield, with: .color(ink.opacity(0.3)),
                           style: StrokeStyle(lineWidth: 1.4, dash: [4, 6]))
        }
        // 层上的守卫节点：一颗节点一份规则组，都是真的（内置列表 + 自加列表合并成节点数）。
        let guards = min(9, max(3, engine.adblockRuleCount / 400 + 3))
        for index in 0..<guards {
            let t = (Double(index) + 0.5) / Double(guards)
            let point = g.shieldPoint(t)
            let pulse: Double = reduceMotion ? 1 : 1 + 0.2 * sin(clock * 2.0 + Double(index) * 1.3)
            context.fill(circle(point, enabled ? 4.2 * pulse : 3),
                         with: .color(enabled ? LP.mint : ink.opacity(0.5)))
        }

        // 这台 Mac 在下方接住干净的流量。
        context.fill(circle(g.mac, 6), with: .color(ink.opacity(0.9)))

        // 包：从上方涌来，脏的撞层弹开烧毁，干净的穿过去落到 Mac。
        for packet in packets {
            let progress = now.timeIntervalSince(packet.start) / packet.duration
            if progress < 0 || progress > 1 { continue }
            if packet.dirty, progress > g.hitT {
                // 撞层：一枚扩散的红环 + 向外弹开的残渣。
                let age = now.timeIntervalSince(packet.start) - g.hitT * packet.duration
                let t = min(1, age / 0.5)
                let hit = g.shieldPoint(packet.lane)
                context.stroke(circle(hit, 4 + 18 * LPMapMath.easeOut(t)),
                               with: .color(LP.danger.opacity(0.75 * (1 - t))), lineWidth: 1.6)
                let fly = LPMapMath.lerp(hit, g.deflect(packet.lane), LPMapMath.easeOut(t))
                context.fill(circle(fly, 2.6 * (1 - t)), with: .color(LP.danger.opacity(0.9 * (1 - t))))
                continue
            }
            let point = packet.position(g, progress: progress)
            for step in 1...3 {
                let tail = progress - Double(step) * 0.03
                if tail > 0 {
                    context.fill(circle(packet.position(g, progress: tail), 2.8 - Double(step) * 0.6),
                                 with: .color(packet.color.opacity(0.2 - Double(step) * 0.05)))
                }
            }
            context.fill(circle(point, 3.0), with: .color(packet.color))
        }
    }

    private func shieldLabel(_ g: LPPurifyGeometry) -> some View {
        Text(enabled ? "净化层 · 守护中" : "净化层 · 未开启")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(enabled ? LP.mint : LP.textSecondary)
            .fixedSize()
            .position(x: 26 + 54, y: g.shieldY - 16)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("净化层，\(enabled ? "守护中" : "未开启")")
    }

    /// 上半：两个大数字 + 拦截分类。分类来自净化包（内置 + 导入），不是编出来的口号。
    private func stats(_ g: LPPurifyGeometry) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 0) {
                stat("\(status.blocked)", "次拦截", color: LP.danger)
                Rectangle().fill(LP.line).frame(width: 1, height: 46)
                stat("\(engine.adblockRuleCount)", "条净化规则", color: LP.mint)
                Rectangle().fill(LP.line).frame(width: 1, height: 46)
                stat("\(recentBlocked.count)", "条最近拦截", color: LP.text)
            }
            .frame(width: 460, height: 60)
            categoryRow
        }
        .position(x: g.size.width / 2, y: 104)
        .allowsHitTesting(false)
    }

    /// 分类 chips：拦截都拦在哪一类。空的分类不出现。
    @ViewBuilder private var categoryRow: some View {
        let categories = status.blockedByCategory
            .sorted { $0.value > $1.value }
            .prefix(6)
        if categories.isEmpty {
            Text("还没有拦截记录 · 开启净化层后，脏流量会在这里被分类")
                .font(.system(size: 12))
                .foregroundStyle(LP.textTertiary)
        } else {
            HStack(spacing: 8) {
                ForEach(Array(categories), id: \.key) { name, count in
                    HStack(spacing: 5) {
                        Text(name)
                            .font(.system(size: 12, weight: .semibold))
                        Text("\(count)")
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                    }
                    .foregroundStyle(name == "攻击" ? LP.danger : (name == "广告" ? LP.accent : LP.mint))
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(LP.mint.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(LP.mint.opacity(0.35), lineWidth: 1))
                }
            }
        }
    }

    private func stat(_ value: String, _ label: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .monospacedDigit()
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(LP.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    /// 右侧：最近被拦下的域名——净化的证据，不是口号。
    @ViewBuilder private func recentList(_ g: LPPurifyGeometry) -> some View {
        let recent = Array(recentBlocked.prefix(6))
        if !recent.isEmpty {
            VStack(alignment: .trailing, spacing: 3) {
                LPLabel("刚刚拦下")
                ForEach(recent) { flow in
                    Text(flow.host)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(LP.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(width: 260, alignment: .topTrailing)
            .position(x: g.size.width - 16 - 130, y: 150)
        }
    }

    /// 底部指挥台：总开关 + 净化包 + 管理入口。
    private func controls(_ g: LPPurifyGeometry) -> some View {
        HStack(spacing: 14) {
            Toggle("去广告", isOn: Binding(
                get: { enabled },
                set: { engine.setAdBlockEnabled($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!running)
            .help(running ? "开启或关闭净化层" : "本地服务未运行，先在 Leapin 星球接管网络")

            Button {
                showPackImporter = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                    Text("导入净化包")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(LP.accent)
            }
            .buttonStyle(.plain)
            .help("导入 JSON 净化包：自定义拦截分类与 URL 清理参数")

            Button {
                app.resetPurifyPacks()
            } label: {
                Text("恢复内置")
                    .font(.system(size: 12))
                    .foregroundStyle(LP.textSecondary)
            }
            .buttonStyle(.plain)
            .disabled(app.purifyPackCount == 0)
            .help("移除导入的净化包，回到内置分类")

            Text(app.purifyPackCount == 0 ? "净化包：内置" : "净化包：内置 + \(app.purifyPackCount) 个导入")
                .font(.system(size: 12))
                .foregroundStyle(LP.textSecondary)

            Button("管理规则与白名单") { app.go(to: .adblock) }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LP.accent)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: LPRadius.control, style: .continuous).fill(LP.sheet))
        .overlay(RoundedRectangle(cornerRadius: LPRadius.control, style: .continuous).strokeBorder(LP.line, lineWidth: 1))
        .position(x: g.size.width / 2, y: g.size.height - 40)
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

    /// 包的投放：脏包（真实拦截增量）与干净包（速率）从上方涌来。
    private func spawn() {
        packets.removeAll { Date().timeIntervalSince($0.start) > $0.duration + 0.5 }
        guard running, !reduceMotion else { return }
        let rate = status.rates.down + status.rates.up
        let delta = max(0, status.blocked - lastBlocked)
        lastBlocked = status.blocked
        for _ in 0..<min(delta, 6) {
            packets.append(LPPurifyPacket(dirty: true, lane: .random(in: 0.12...0.88),
                                           start: Date(), duration: .random(in: 0.9...1.2)))
        }
        let clean = min(4, Int(log2(1 + rate / 900)))
        if enabled || clean > 0 {
            for _ in 0..<clean where Double.random(in: 0...1) < 0.8 {
                packets.append(LPPurifyPacket(dirty: false, lane: .random(in: 0.1...0.9),
                                              start: Date(), duration: .random(in: 1.2...1.6)))
            }
        }
        if packets.count > 60 { packets.removeFirst(packets.count - 60) }
    }
}

/// 一个涌向净化层的包：脏的撞层，干净的穿透。
private struct LPPurifyPacket: Identifiable {
    let id = UUID()
    let dirty: Bool
    let lane: Double
    let start: Date
    let duration: Double

    var color: Color { dirty ? LP.danger.opacity(0.95) : LP.mint }
    func position(_ g: LPPurifyGeometry, progress: Double) -> CGPoint {
        let end = dirty ? g.shieldPoint(lane) : g.mac
        return LPMapMath.lerp(g.source(lane), end, progress)
    }
}

struct LPPurifyGeometry {
    let size: CGSize
    /// 净化层的基线高度。
    let shieldY: CGFloat
    let mac: CGPoint
    /// 脏包撞层的进度点。
    let hitT: Double = 0.72

    init(size: CGSize) {
        self.size = size
        shieldY = size.height * 0.44
        mac = CGPoint(x: size.width / 2, y: size.height - 88)
    }

    func shieldPoint(_ lane: Double) -> CGPoint {
        // 二次曲线上的点：与 draw 里的护盾曲线同参数。
        let a = CGPoint(x: 0, y: shieldY)
        let c = CGPoint(x: size.width / 2, y: shieldY - 56)
        let b = CGPoint(x: size.width, y: shieldY)
        return LPMapMath.quad(a, c, b, lane)
    }

    func source(_ lane: Double) -> CGPoint {
        CGPoint(x: size.width * CGFloat(lane), y: -20)
    }

    func deflect(_ lane: Double) -> CGPoint {
        let hit = shieldPoint(lane)
        let outward = lane < 0.5 ? -1.0 : 1.0
        return CGPoint(x: hit.x + outward * 60, y: hit.y - 50)
    }
}

// MARK: - 融合星球内部

@MainActor
struct LPFuseMap: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }

    /// 一条通路：绕着核运行的恒星。点它就是去定制它。
    private struct Lane: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let color: Color
        let angle: Double
        let section: AppModel.Section
        let lit: Bool
    }

    private var lanes: [Lane] {
        [
            Lane(id: "web", title: "外网 · 订阅", subtitle: engine.profile.name.isEmpty ? "没有配置" : engine.profile.name,
                 icon: "globe", color: LP.accent, angle: 90,
                 section: .profiles, lit: !engine.profile.outbounds.isEmpty),
            Lane(id: "company", title: "公司内网", subtitle: app.company.active.map { "已启用 · \($0.name)" } ?? "未启用",
                 icon: "building.2", color: LP.amber, angle: 162,
                 section: .company, lit: app.company.active != nil),
            Lane(id: "home", title: "回家", subtitle: app.home.saved.map { "已绑定 · \($0.peerName)" } ?? "未绑定",
                 icon: "house", color: LP.mint, angle: 234,
                 section: .home, lit: app.home.saved != nil),
            Lane(id: "nas", title: "NAS 与分享", subtitle: "文件、调试与服务器",
                 icon: "externaldrive.connected.to.line.below", color: LP.text, angle: 306,
                 section: .nas, lit: false),
        ]
    }

    var body: some View {
        GeometryReader { geo in
            let g = LPFuseGeometry(size: geo.size)
            ZStack {
                orbitCanvas(g)
                coreLabel(g)
                laneButtons(g, geometry: g)
                actions(g)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    private func orbitCanvas(_ g: LPFuseGeometry) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            Canvas { context, _ in
                let clock = timeline.date.timeIntervalSinceReferenceDate
                let ink = LP.text
                for index in 0..<60 {
                    let seed = Double(index)
                    let x = (seed * 127.1).truncatingRemainder(dividingBy: max(g.size.width, 1))
                    let y = (seed * 311.7).truncatingRemainder(dividingBy: max(g.size.height, 1))
                    context.fill(Path(ellipseIn: CGRect(center: CGPoint(x: x, y: y), radius: 0.9)),
                                 with: .color(ink.opacity(0.04)))
                }
                // 两条轨道 + 核。
                for factor in [g.laneOrbit, g.laneOrbit * 1.35] {
                    context.stroke(circle(g.center, g.radius * factor), with: .color(ink.opacity(0.12)),
                                   style: StrokeStyle(lineWidth: 1.2, dash: [1, 6]))
                }
                // 融合核：琥珀色的反应堆——两层弧反向旋转 + 呼吸光。
                let breath: CGFloat = reduceMotion ? 16 : 16 + 3 * sin(clock * 2.2)
                context.fill(circle(g.center, breath), with: .radialGradient(
                    Gradient(colors: [LP.amber.opacity(0.30), .clear]), center: g.center, startRadius: 0, endRadius: breath))
                if !reduceMotion {
                    let spin = clock * 0.5
                    for (ring, width, speed) in [(10.5, 1.6, 1.0), (14.5, 1.0, -1.0)] {
                        var rotor = Path()
                        rotor.addArc(center: g.center, radius: ring,
                                     startAngle: .degrees(spin * speed * 60), endAngle: .degrees(spin * speed * 60 + 290),
                                     clockwise: speed < 0)
                        context.stroke(rotor, with: .color(LP.amber.opacity(0.8)), lineWidth: width)
                    }
                }
                context.fill(circle(g.center, 6), with: .color(ink.opacity(0.9)))
                // 通路：绕核的小星球 + 向外弯的弧线航线。亮的是已融合的。
                for lane in lanes {
                    let point = g.point(lane.angle)
                    let mid = LPMapMath.lerp(g.center, point, 0.5)
                    let control = CGPoint(x: g.center.x + (mid.x - g.center.x) * 1.6,
                                          y: g.center.y + (mid.y - g.center.y) * 1.6)
                    var link = Path()
                    link.move(to: g.center)
                    link.addQuadCurve(to: point, control: control)
                    context.stroke(link, with: .color(lane.lit ? lane.color.opacity(0.55) : ink.opacity(0.18)),
                                   style: StrokeStyle(lineWidth: lane.lit ? 1.6 : 1.1, lineCap: .round))
                    if lane.lit, !reduceMotion {
                        let twinkle = 0.5 + 0.5 * sin(clock * 1.8 + lane.angle)
                        context.fill(circle(point, 20 + 3 * twinkle), with: .color(lane.color.opacity(0.16)))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func circle(_ point: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(center: point, radius: radius))
    }

    private func coreLabel(_ g: LPFuseGeometry) -> some View {
        Text("这台 Mac · 融合核")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(LP.text)
            .fixedSize()
            .position(x: g.center.x, y: g.center.y + 30)
            .allowsHitTesting(false)
    }

    private func laneButtons(_ g: LPFuseGeometry, geometry: LPFuseGeometry) -> some View {
        ForEach(lanes) { lane in
            let point = g.point(lane.angle)
            Button { app.go(to: lane.section) } label: {
                VStack(spacing: 6) {
                    ZStack {
                        // 小行星：球体质感 + 大气辉光；已融合的带一圈星环。
                        Circle()
                            .fill(RadialGradient(
                                gradient: Gradient(colors: [lane.color.opacity(lane.lit ? 0.34 : 0.14),
                                                            lane.color.opacity(0.05), .clear]),
                                center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: 46))
                            .frame(width: 56, height: 56)
                        if lane.lit {
                            Ellipse()
                                .strokeBorder(lane.color.opacity(0.55), lineWidth: 1.4)
                                .frame(width: 78, height: 28)
                                .rotationEffect(.degrees(-12))
                        }
                        Circle()
                            .strokeBorder(lane.lit ? lane.color.opacity(0.75) : LP.text.opacity(0.30), lineWidth: 1.3)
                            .frame(width: 40, height: 40)
                        Image(systemName: lane.icon)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(lane.lit ? lane.color : LP.textSecondary)
                    }
                    .frame(width: 56, height: 56)
                    Text(lane.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LP.text)
                        .lineLimit(1)
                    Text(lane.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(lane.lit ? lane.color : LP.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .position(point)
            .help("去定制\(lane.title)")
            .accessibilityLabel("\(lane.title)，\(lane.subtitle)")
        }
    }

    /// 融合星球的一键：把能点的通路一次办完（与星域同一套真实调用）。
    private func actions(_ g: LPFuseGeometry) -> some View {
        HStack(spacing: 10) {
            Button("启用公司内网") {
                if let first = app.company.configuration.companies.first {
                    do {
                        try app.company.activate(first.id, apply: { try engine.refreshHomeRouting() })
                        app.showToast("公司内网已启用", kind: .success)
                    } catch {
                        app.showToast("内网启用失败：\(error.localizedDescription)", kind: .error)
                    }
                } else {
                    app.go(to: .company)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(LP.text)

            Button(app.home.saved == nil ? "绑定回家" : "重连回家") {
                if app.home.saved != nil {
                    Task {
                        await app.home.reconnect()
                        app.showToast(app.home.failed ? (app.home.message ?? "回家没有连上") : "回家已连接",
                                      kind: app.home.failed ? .error : .success)
                    }
                } else {
                    app.go(to: .home)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(LP.text)

            Button("线路与订阅") { app.go(to: .profiles) }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LP.accent)
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: LPRadius.control, style: .continuous).fill(LP.sheet))
        .overlay(RoundedRectangle(cornerRadius: LPRadius.control, style: .continuous).strokeBorder(LP.line, lineWidth: 1))
        .position(x: g.size.width / 2, y: g.size.height - 40)
    }
}

struct LPFuseGeometry {
    let size: CGSize
    let center: CGPoint
    let radius: CGFloat
    let laneOrbit: CGFloat

    init(size: CGSize) {
        self.size = size
        center = CGPoint(x: size.width / 2, y: size.height * 0.44)
        radius = min(size.width, size.height) * 0.09
        laneOrbit = min(size.width * 0.30, size.height * 0.30)
    }

    func point(_ angle: Double, _ factor: CGFloat = 1) -> CGPoint {
        LPWorldLayout.point(center: center, radius: laneOrbit, angle: angle, factor: factor)
    }
}
