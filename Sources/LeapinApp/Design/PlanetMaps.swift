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
    /// 盾成形 / 消散的那一刻：拨盾上开关的动画从它推。
    @State private var toggleAt: Date?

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
                shieldSwitch(g)
                floatingStats(g)
                recentList(g)
                packChips(g)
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

    private var animating: Bool {
        !reduceMotion && (running || !settled || !packets.isEmpty
                          || (toggleAt.map { Date().timeIntervalSince($0) < 1.1 } ?? false))
    }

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

        // 净化层：一道横贯的弧形护盾，就是开关本身——拨盾上的开关，盾当场成形 / 消散。
        var shield = Path()
        shield.move(to: CGPoint(x: 0, y: g.shieldY))
        shield.addQuadCurve(to: CGPoint(x: g.size.width, y: g.shieldY),
                            control: CGPoint(x: g.size.width / 2, y: g.shieldY - 56))
        // 成形：从左到右长出来；消散：向右缩回去。平时薄荷绿呼吸，关着时墨色虚线。
        var shown = shield
        var alphaMul = 1.0
        if let toggleAt {
            let age = now.timeIntervalSince(toggleAt)
            if enabled {
                shown = shield.trimmedPath(from: 0, to: LPMapMath.easeOut(min(1, max(0, age / 0.6))))
                alphaMul = min(1, max(0, age / 0.3))
            } else {
                shown = shield.trimmedPath(from: LPMapMath.easeOut(min(1, max(0, age / 0.5))), to: 1)
                alphaMul = max(0, 1 - min(1, max(0, age / 0.5)))
            }
        }
        if enabled {
            context.stroke(shown, with: .color(LP.mint.opacity(0.85 * alphaMul)), lineWidth: 2.2)
            if !reduceMotion {
                let breath = 0.5 + 0.5 * sin(clock * 1.6)
                context.stroke(shown, with: .color(LP.mint.opacity((0.20 + 0.18 * breath) * alphaMul)),
                               style: StrokeStyle(lineWidth: 6 + 3 * breath, lineCap: .round))
            }
        } else {
            context.stroke(shown, with: .color(ink.opacity(0.3 * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.4, dash: [4, 6]))
        }
        // 层上的守卫节点：一颗节点一份规则组。中间那格让给盾上的开关。
        let guards = min(9, max(3, engine.adblockRuleCount / 400 + 3))
        for index in 0..<guards {
            let t = (Double(index) + 0.5) / Double(guards)
            if abs(t - 0.5) < 0.01 { continue }
            let point = g.shieldPoint(t)
            let pulse: Double = reduceMotion ? 1 : 1 + 0.2 * sin(clock * 2.0 + Double(index) * 1.3)
            let shade = enabled ? LP.mint : ink.opacity(0.5)
            context.fill(circle(point, enabled ? 4.2 * pulse : 3),
                         with: .color(shade.opacity(Double(alphaMul))))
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

    /// 盾上的开关：净化层本身就是开关。拨它，盾当场成形或消散。
    private func shieldSwitch(_ g: LPPurifyGeometry) -> some View {
        let apex = g.shieldPoint(0.5)
        return VStack(spacing: 5) {
            LPSwitch(isOn: Binding(
                get: { enabled },
                set: { on in
                    toggleAt = Date()
                    engine.setAdBlockEnabled(on)
                }
            ), width: 46)
            Text(enabled ? "守护中" : "未开启")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(enabled ? LP.mint : LP.textTertiary)
        }
        .position(x: apex.x, y: apex.y - 6)
        .help(running ? "开启或关闭净化层" : "本地服务未运行，先在 Leapin 星球接管网络")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("净化层开关")
        .accessibilityValue(enabled ? "守护中" : "未开启")
    }

    /// 大数字浮在空间里：左上是拦下的次数（有拦截才示警），右上是守着这层的规则数。
    private func floatingStats(_ g: LPPurifyGeometry) -> some View {
        ZStack {
            stat("\(status.blocked)", "次拦截", color: status.blocked > 0 ? LP.danger : LP.textTertiary)
                .position(x: 132, y: 92)
            stat("\(engine.adblockRuleCount)", "条净化规则", color: LP.mint)
                .position(x: g.size.width - 132, y: 92)
            categoryRow
                .position(x: g.size.width / 2, y: 148)
        }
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
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .monospacedDigit()
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(LP.textSecondary)
        }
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

    /// 底部三枚浮空的包管理 chips。开关已经住在盾上了。
    private func packChips(_ g: LPPurifyGeometry) -> some View {
        HStack(spacing: 8) {
            packChip("导入净化包", icon: "square.and.arrow.down", disabled: false, help: "导入 JSON 净化包：自定义拦截分类与 URL 清理参数") {
                showPackImporter = true
            }
            packChip("恢复内置", icon: "arrow.uturn.backward", disabled: app.purifyPackCount == 0,
                     help: "移除导入的净化包，回到内置分类") {
                app.resetPurifyPacks()
            }
            packChip("管理规则与白名单", icon: "slider.horizontal.3", disabled: false, help: "净化规则与例外清单") {
                app.go(to: .adblock)
            }
        }
        .position(x: g.size.width / 2, y: g.size.height - 36)
    }

    private func packChip(_ title: String, icon: String, disabled: Bool, help: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(disabled ? LP.textTertiary : LP.text)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(LP.sheet.opacity(0.9)))
            .overlay(Capsule().strokeBorder(disabled ? LP.line : LP.lineStrong, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(title)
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

// MARK: - 融合星球内部：汇流
//
// 融合不是「一个点向外伸四条岔路」——那是发散。融合是**汇流**：四股网络
// （订阅、公司、回家、NAS）从上方流下来，在汇流点并成一股，灌进这台 Mac。
// 点一条未融合的通路，它的流会延长到汇流点「啪」地并进来：一圈涟漪、
// 一枚光脉冲沿着主干打进核里。分支不再是分支，是还没有并进来的支流。

@MainActor
struct LPFuseMap: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }

    /// 一条通路：一股还没并进来的支流（或者已经并进来的那股）。
    private struct Lane: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let color: Color
        let section: AppModel.Section
        let lit: Bool
    }

    private var lanes: [Lane] {
        [
            Lane(id: "web", title: "外网 · 订阅", subtitle: engine.profile.name.isEmpty ? "没有配置" : engine.profile.name,
                 icon: "globe", color: LP.accent, section: .profiles, lit: !engine.profile.outbounds.isEmpty),
            Lane(id: "company", title: "公司内网", subtitle: app.company.active.map { "已启用 · \($0.name)" } ?? "未启用",
                 icon: "building.2", color: LP.amber, section: .company, lit: app.company.active != nil),
            Lane(id: "home", title: "回家", subtitle: app.home.saved.map { "已绑定 · \($0.peerName)" } ?? "未绑定",
                 icon: "house", color: LP.mint, section: .home, lit: app.home.saved != nil),
            Lane(id: "nas", title: "NAS 与分享", subtitle: "文件、调试与服务器",
                 icon: "externaldrive.connected.to.line.below", color: LP.text, section: .nas, lit: false),
        ]
    }

    private var litCount: Int { lanes.filter(\.lit).count }

    /// 每条通路「并进来」的那一刻：汇流动画从它开始推。
    @State private var mergeEvents: [String: Date] = [:]
    @State private var settled = false

    var body: some View {
        GeometryReader { geo in
            let g = LPFuseGeometry(size: geo.size)
            ZStack {
                streamCanvas(g)
                coreLabel(g)
                fusedLabel(g)
                laneButtons(g)
                actions(g)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            settled = true
        }
    }

    private var animating: Bool { !reduceMotion && (!settled || !mergeEvents.isEmpty || litCount > 0) }

    private func streamCanvas(_ g: LPFuseGeometry) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !animating)) { timeline in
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

    private func draw(_ context: GraphicsContext, geometry g: LPFuseGeometry, now: Date) {
        let clock = now.timeIntervalSinceReferenceDate
        let ink = LP.text

        // 星云两团，星球内部与星域是同一个空间。
        for (center, radius, alpha) in [(CGPoint(x: g.size.width * 0.28, y: g.size.height * 0.24), 220.0, 0.05),
                                        (CGPoint(x: g.size.width * 0.74, y: g.size.height * 0.55), 240.0, 0.04)] {
            context.fill(circle(center, radius), with: .radialGradient(
                Gradient(colors: [LP.amber.opacity(alpha + 0.02), .clear]), center: center, startRadius: 0, endRadius: radius))
        }
        for index in 0..<60 {
            let seed = Double(index)
            let x = (seed * 127.1).truncatingRemainder(dividingBy: max(g.size.width, 1))
            let y = (seed * 311.7).truncatingRemainder(dividingBy: max(g.size.height, 1))
            context.fill(Path(ellipseIn: CGRect(center: CGPoint(x: x, y: y), radius: 0.9)),
                         with: .color(ink.opacity(0.04)))
        }

        // 支流：从每颗源星弯下来。已融合的流到汇流点（虚线朝下游走）；没融合的只流到一半，
        // 悬在汇流点外——那就是「分支」的诚实画法。正在并进来的会当场延长并接上。
        for (index, lane) in lanes.enumerated() {
            let merge = mergeEvents[lane.id].map { now.timeIntervalSince($0) }
            let progress: Double
            if let age = merge {
                progress = age < 0.55 ? 0.55 + 0.45 * LPMapMath.easeOutBack(min(1, age / 0.55)) : 1
            } else {
                progress = lane.lit ? 1 : 0.52
            }
            var stream = Path()
            stream.move(to: g.source(index))
            stream.addQuadCurve(to: g.junction, control: g.streamControl(index))
            let show = stream.trimmedPath(from: 0, to: min(1, progress))
            if let merge, merge >= 0, merge < 0.55, !reduceMotion {
                context.stroke(show, with: .color(lane.color.opacity(0.85)),
                               style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            } else if lane.lit {
                context.stroke(show, with: .color(lane.color.opacity(0.62)),
                               style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [5, 4],
                                                  dashPhase: reduceMotion ? 0 : -CGFloat(clock * 14).truncatingRemainder(dividingBy: 9)))
            } else {
                context.stroke(show, with: .color(ink.opacity(0.22)),
                               style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [3, 5]))
            }
        }

        // 主干：汇流点 → 这台 Mac。有多少股并进来，它就有多实。
        var trunk = Path()
        trunk.move(to: g.junction)
        trunk.addLine(to: g.core)
        let trunkLit = litCount > 0
        context.stroke(trunk, with: .color(trunkLit ? ink.opacity(0.75) : ink.opacity(0.25)),
                       style: trunkLit ? StrokeStyle(lineWidth: 2.6, lineCap: .round, dash: [6, 4],
                                                    dashPhase: reduceMotion ? 0 : -CGFloat(clock * 18).truncatingRemainder(dividingBy: 10))
                                       : StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 5]))

        // 汇流点：一圈仪表环，一段弧就是一股已并进来的通路。
        let orbRadius: CGFloat = 9 + CGFloat(litCount) * 2
        let breath: CGFloat = reduceMotion ? 0 : 2 + sin(clock * 2.2)
        context.fill(circle(g.junction, orbRadius + 8 + breath), with: .radialGradient(
            Gradient(colors: [LP.amber.opacity(trunkLit ? 0.26 : 0.10), .clear]),
            center: g.junction, startRadius: 0, endRadius: orbRadius + 8 + breath))
        context.fill(circle(g.junction, orbRadius), with: .color(LP.paper))
        context.stroke(circle(g.junction, orbRadius), with: .color(ink.opacity(0.6)), lineWidth: 1.3)
        for (index, lane) in lanes.enumerated() where lane.lit {
            var gauge = Path()
            gauge.addArc(center: g.junction, radius: orbRadius + 4,
                         startAngle: .degrees(Double(index) * 90 - 115), endAngle: .degrees(Double(index) * 90 - 45),
                         clockwise: false)
            context.stroke(gauge, with: .color(lane.color.opacity(0.9)), lineWidth: 2.4)
        }

        // 汇流动画：接上那一刻在汇流点荡两圈，然后一枚光脉冲沿主干打进核里，核闪一下。
        for (laneId, at) in mergeEvents {
            guard let lane = lanes.first(where: { $0.id == laneId }), !reduceMotion else { continue }
            let age = now.timeIntervalSince(at)
            if age >= 0.5, age < 0.95 {
                let t = (age - 0.5) / 0.45
                context.stroke(circle(g.junction, orbRadius + 6 + 26 * LPMapMath.easeOut(t)),
                               with: .color(lane.color.opacity(0.6 * (1 - t))), lineWidth: 1.8)
                let t2 = min(1, (age - 0.5) / 0.3)
                context.stroke(circle(g.junction, orbRadius + 4 + 14 * LPMapMath.easeOut(t2)),
                               with: .color(lane.color.opacity(0.5 * (1 - t2))), lineWidth: 1.2)
            }
            if age >= 0.85, age < 1.35 {
                let t = (age - 0.85) / 0.5
                context.fill(circle(LPMapMath.lerp(g.junction, g.core, LPMapMath.easeOut(t)), 4.2),
                             with: .color(lane.color.opacity(0.95)))
            }
            if age >= 1.3, age < 1.7 {
                let t = (age - 1.3) / 0.4
                context.stroke(circle(g.core, 14 + 20 * LPMapMath.easeOut(t)),
                               with: .color(lane.color.opacity(0.5 * (1 - t))), lineWidth: 1.6)
            }
        }

        // 融合核：这台 Mac。琥珀反应堆——两层弧反向旋转 + 呼吸光。
        let coreBreath: CGFloat = reduceMotion ? 15 : 15 + 3 * sin(clock * 2.2)
        context.fill(circle(g.core, coreBreath), with: .radialGradient(
            Gradient(colors: [LP.amber.opacity(0.30), .clear]), center: g.core, startRadius: 0, endRadius: coreBreath))
        if !reduceMotion {
            let spin = clock * 0.5
            for (ring, width, speed) in [(9.5, 1.5, 1.0), (13.5, 1.0, -1.0)] {
                var rotor = Path()
                rotor.addArc(center: g.core, radius: ring,
                             startAngle: .degrees(spin * speed * 60), endAngle: .degrees(spin * speed * 60 + 290),
                             clockwise: speed < 0)
                context.stroke(rotor, with: .color(LP.amber.opacity(0.8)), lineWidth: width)
            }
        }
        context.fill(circle(g.core, 6), with: .color(ink.opacity(0.9)))
    }

    private func coreLabel(_ g: LPFuseGeometry) -> some View {
        Text("这台 Mac · 已融合 \(lanes.filter(\.lit).count)/\(lanes.count) 条通路")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(LP.text)
            .fixedSize()
            .position(x: g.core.x, y: g.core.y + 34)
            .allowsHitTesting(false)
            .accessibilityLabel("这台 Mac，已融合 \(lanes.filter(\.lit).count) 条通路，共 \(lanes.count) 条")
    }

    /// 汇流点旁的一句：融合是这条主干的名字。
    private func fusedLabel(_ g: LPFuseGeometry) -> some View {
        Text("融 合")
            .font(.system(size: 13, weight: .semibold))
            .tracking(4)
            .foregroundStyle(trunkLitColor)
            .fixedSize()
            .position(x: g.junction.x + 64, y: g.junction.y - 4)
            .allowsHitTesting(false)
    }

    private var trunkLitColor: Color { litCount > 0 ? LP.amber : LP.textTertiary }

    /// 点一颗源星：能融合的直接当场融合（带汇流动画），要去定制的去定制。
    private func laneButtons(_ g: LPFuseGeometry) -> some View {
        ForEach(Array(lanes.enumerated()), id: \.element.id) { index, lane in
            let point = g.source(index)
            Button { tap(lane) } label: {
                VStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(RadialGradient(
                                gradient: Gradient(colors: [lane.color.opacity(lane.lit ? 0.34 : 0.14),
                                                            lane.color.opacity(0.05), .clear]),
                                center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: 46))
                            .frame(width: 56, height: 56)
                        if lane.lit {
                            Ellipse()
                                .strokeBorder(lane.color.opacity(0.55), lineWidth: 1.4)
                                .frame(width: 76, height: 26)
                                .rotationEffect(.degrees(-10))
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
            .help(laneHint(lane))
            .accessibilityLabel("\(lane.title)，\(lane.subtitle)")
        }
    }

    private func laneHint(_ lane: Lane) -> String {
        switch lane.id {
        case "company": return app.company.active != nil ? "公司内网已融合 · 点去定制" : (app.company.configuration.companies.first != nil ? "点此融合公司内网" : "先去配置公司内网")
        case "home": return app.home.saved != nil ? "回家已融合 · 点去定制" : "先去绑定回家"
        case "web": return "点去管理线路与订阅"
        default: return "点去管理 NAS 与分享"
        }
    }

    /// 点通路的真实语义：能融合当场融合并放汇流动画；缺配置的带你去补。
    private func tap(_ lane: Lane) {
        switch lane.id {
        case "company":
            if app.company.active != nil { app.go(to: .company); return }
            guard let first = app.company.configuration.companies.first else {
                app.showToast("还没有公司内网的配置，先去加一条", kind: .info)
                app.go(to: .company)
                return
            }
            do {
                try app.company.activate(first.id, apply: { try engine.refreshHomeRouting() })
                mergeEvents[lane.id] = Date()
                app.showToast("公司内网已并进你的网络", kind: .success)
            } catch {
                app.showToast("内网启用失败：\(error.localizedDescription)", kind: .error)
            }
        case "home":
            guard app.home.saved != nil else {
                app.showToast("先去绑定回家的设备", kind: .info)
                app.go(to: .home)
                return
            }
            Task {
                await app.home.reconnect()
                if app.home.failed {
                    app.showToast(app.home.message ?? "回家没有连上", kind: .error)
                } else {
                    mergeEvents[lane.id] = Date()
                    app.showToast("回家已并进你的网络", kind: .success)
                }
            }
        default:
            app.go(to: lane.section)
        }
    }

    private func mergeFx(_ laneId: String) {
        mergeEvents[laneId] = Date()
    }

    /// 底部一键：与点源星同一套真实调用，成功同样放汇流动画。
    private func actions(_ g: LPFuseGeometry) -> some View {
        HStack(spacing: 10) {
            Button("启用公司内网") {
                if let first = app.company.configuration.companies.first {
                    do {
                        try app.company.activate(first.id, apply: { try engine.refreshHomeRouting() })
                        mergeFx("company")
                        app.showToast("公司内网已并进你的网络", kind: .success)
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
                        if app.home.failed {
                            app.showToast(app.home.message ?? "回家没有连上", kind: .error)
                        } else {
                            mergeFx("home")
                            app.showToast("回家已并进你的网络", kind: .success)
                        }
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

/// 汇流构图：源星在上 fan 开，四股支流弯下来，在汇流点并成一股主干，灌进核心。
struct LPFuseGeometry {
    let size: CGSize
    let junction: CGPoint
    let core: CGPoint

    init(size: CGSize) {
        self.size = size
        junction = CGPoint(x: size.width / 2, y: size.height * 0.47)
        core = CGPoint(x: size.width / 2, y: size.height * 0.65)
    }

    /// 源星的落位：横向 fan 开，高低交错，像山脊上的四条溪。
    func source(_ index: Int) -> CGPoint {
        CGPoint(x: size.width * (0.16 + 0.226 * Double(index)),
                y: size.height * (index % 2 == 0 ? 0.16 : 0.23))
    }

    /// 支流的控制点：先顺着源星的朝向往外带一点，再折回汇流点——溪流的弯。
    func streamControl(_ index: Int) -> CGPoint {
        let s = source(index)
        return CGPoint(x: s.x + (junction.x - s.x) * 0.18,
                       y: s.y + (junction.y - s.y) * 0.5)
    }
}
