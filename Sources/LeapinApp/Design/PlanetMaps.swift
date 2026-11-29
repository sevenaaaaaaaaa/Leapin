import SwiftUI
import LeapinRuntime

// MARK: - 星球内部模型：净化（行星大气层）与融合（汇流）
//
// 净化星球：行星地平线横跨底部（这台 Mac 所在的世界），上方是三层立体大气层。
// 外部网络请求如流星群从深空坠入：广告/追踪/遥测/攻击在大气层里摩擦灼烧汽化，
// 洁净流量穿过大气层化作柔光落到地表。用户一眼感知总访问、拦截占比与各类侵害。

@MainActor
struct LPPurifyMap: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var packets: [LPPurifyPacket] = []
    @State private var lastBlocked = 0
    @State private var lastAllowed = 0
    @State private var settled = false
    @State private var showPackImporter = false
    /// 盾成形 / 消散的那一刻：拨盾上开关的动画从它推。
    @State private var toggleAt: Date?
    /// 最近几次大气层撞击点：用来在撞击瞬间让外层电离发光并短暂浮出被拦域名。
    @State private var impacts: [LPPurifyImpact] = []
    @State private var mouse: CGPoint?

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
                atmosphereHUD(g)
                shieldSwitch(g)
                recentList(g)
                packChips(g)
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
        !reduceMotion && (running || !settled || !packets.isEmpty || !impacts.isEmpty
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
        let parallax = mouse.map { pt in
            CGSize(width: (pt.x / max(g.size.width, 1) - 0.5) * 16,
                   height: (pt.y / max(g.size.height, 1) - 0.5) * 10)
        } ?? .zero

        // 1. 深空星云 + 3D 视差星尘
        for (center, radius, color, alpha) in [
            (CGPoint(x: g.size.width * 0.24 + parallax.width * 0.4, y: g.size.height * 0.24), 260.0, LP.mint, 0.06),
            (CGPoint(x: g.size.width * 0.78 + parallax.width * 0.6, y: g.size.height * 0.36), 240.0, LP.accent, status.blocked > 0 ? 0.06 : 0.03),
        ] {
            context.fill(circle(center, radius), with: .radialGradient(
                Gradient(colors: [color.opacity(alpha), .clear]), center: center, startRadius: 0, endRadius: radius))
        }
        for index in 0..<85 {
            let far = index < 45
            let seed = Double(index)
            let x = (seed * 127.1).truncatingRemainder(dividingBy: max(g.size.width, 1))
                + (far ? parallax.width * 0.35 : parallax.width * 0.9)
            let y = (seed * 311.7).truncatingRemainder(dividingBy: max(g.size.height * 0.68, 1))
                + (far ? parallax.height * 0.3 : parallax.height * 0.8)
            let twinkle: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 0.9 + seed * 1.7)
            context.fill(circle(CGPoint(x: x, y: y), index % 11 == 0 ? 1.4 : 0.9),
                         with: .color(ink.opacity((far ? 0.025 : 0.045) + 0.055 * twinkle)))
        }

        // 2. 开关成形 / 消散系数
        var trimStart = 0.0
        var trimEnd = 1.0
        var alphaMul = 1.0
        if let toggleAt {
            let age = now.timeIntervalSince(toggleAt)
            if enabled {
                trimEnd = LPMapMath.easeOut(min(1, max(0, age / 0.6)))
                alphaMul = min(1, max(0, age / 0.3))
            } else {
                trimStart = LPMapMath.easeOut(min(1, max(0, age / 0.5)))
                alphaMul = max(0, 1 - min(1, max(0, age / 0.5)))
            }
        }

        // 3. 行星地平线（底部大曲率球面）——这台 Mac 所在的世界
        let planetPath = circle(g.planetCenter, g.planetRadius)
        context.fill(planetPath, with: .radialGradient(
            Gradient(colors: [
                (enabled ? LP.mint : ink).opacity(0.11),
                LP.paper.opacity(0.92),
                LP.paper,
            ]),
            center: CGPoint(x: g.planetCenter.x, y: g.planetCenter.y - g.planetRadius * 0.92),
            startRadius: 0,
            endRadius: g.planetRadius * 0.55))
        // 地平线上的微弱经纬弧，建立 3D 球体曲面感
        context.drawLayer { layer in
            layer.clip(to: planetPath)
            let horizonY = g.planetCenter.y - g.planetRadius
            for step in 1...4 {
                let r = g.planetRadius - CGFloat(step) * 34
                if r > 40 {
                    layer.stroke(circle(g.planetCenter, r), with: .color(ink.opacity(0.05)), lineWidth: 1)
                }
            }
            for offset in [-2.0, -1.0, 0.0, 1.0, 2.0] {
                var meridian = Path()
                meridian.move(to: CGPoint(x: g.planetCenter.x + CGFloat(offset) * 120, y: horizonY - 10))
                meridian.addQuadCurve(
                    to: CGPoint(x: g.planetCenter.x + CGFloat(offset) * 260, y: g.size.height + 20),
                    control: CGPoint(x: g.planetCenter.x + CGFloat(offset) * 190, y: horizonY + 120))
                layer.stroke(meridian, with: .color(ink.opacity(0.045)), lineWidth: 1)
            }
        }
        context.stroke(planetPath, with: .color(ink.opacity(0.22)), lineWidth: 1.2)

        // 4. 三层立体大气层（外层：攻击/遥测电离层；中层：广告/追踪主过滤层；内层：洁净对流层）
        let breath = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 1.5)
        let loadBoost = min(1.0, status.filteredRate * 2.2) // 过滤率越高，大气层能量带越厚重
        let outerArc = g.atmosphereArc(layer: .outer).trimmedPath(from: trimStart, to: trimEnd)
        let midArc = g.atmosphereArc(layer: .middle).trimmedPath(from: trimStart, to: trimEnd)
        let innerArc = g.atmosphereArc(layer: .inner).trimmedPath(from: trimStart, to: trimEnd)

        if enabled {
            // 外大气层体积散射带（薄荷→淡橙微电离）
            let bandColor = status.blocked > 0 ? LP.mint : LP.mint
            context.stroke(outerArc, with: .color(bandColor.opacity((0.06 + 0.05 * breath + 0.06 * loadBoost) * alphaMul)),
                           style: StrokeStyle(lineWidth: 28, lineCap: .round))
            context.stroke(outerArc, with: .color(bandColor.opacity((0.30 + 0.12 * loadBoost) * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [4, 7],
                                              dashPhase: reduceMotion ? 0 : -CGFloat(clock * 12).truncatingRemainder(dividingBy: 11)))

            // 中大气层主护盾（带真实过滤率能量弧：从中心向两侧铺开）
            context.stroke(midArc, with: .color(LP.mint.opacity((0.16 + 0.14 * breath) * alphaMul)),
                           style: StrokeStyle(lineWidth: 12 + 4 * breath, lineCap: .round))
            context.stroke(midArc, with: .color(LP.mint.opacity(0.85 * alphaMul)),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            if status.inspected > 0, status.filteredRate > 0 {
                let halfSpan = max(0.06, min(0.46, status.filteredRate * 0.48))
                let meterArc = g.atmosphereArc(layer: .middle).trimmedPath(from: 0.5 - halfSpan, to: 0.5 + halfSpan)
                context.stroke(meterArc, with: .color(LP.accent.opacity(0.88 * alphaMul)),
                               style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
            }

            // 内大气层（洁净区）
            context.stroke(innerArc, with: .color(LP.mint.opacity(0.24 * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        } else {
            context.stroke(outerArc, with: .color(ink.opacity(0.14 * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.0, dash: [3, 8]))
            context.stroke(midArc, with: .color(ink.opacity(0.32 * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.5, dash: [5, 7]))
            context.stroke(innerArc, with: .color(ink.opacity(0.12 * alphaMul)),
                           style: StrokeStyle(lineWidth: 1.0, dash: [2, 8]))
        }

        // 三层大气的极简侧标，点明每一层的作用
        let leftEdge = g.atmospherePoint(layer: .outer, lane: 0.10)
        text(context, "外层 · 攻击与遥测", at: CGPoint(x: leftEdge.x + 12, y: leftEdge.y - 10),
             anchor: .leading, size: 10, weight: .medium, color: LP.textTertiary.opacity(0.85))
        let midEdge = g.atmospherePoint(layer: .middle, lane: 0.08)
        text(context, "主大气层 · 广告与追踪", at: CGPoint(x: midEdge.x + 12, y: midEdge.y - 10),
             anchor: .leading, size: 10, weight: .semibold, color: (enabled ? LP.mint : LP.textTertiary).opacity(0.9))
        let innerEdge = g.atmospherePoint(layer: .inner, lane: 0.12)
        text(context, "内层 · 洁净到达", at: CGPoint(x: innerEdge.x + 12, y: innerEdge.y + 12),
             anchor: .leading, size: 10, weight: .medium, color: LP.textTertiary.opacity(0.8))

        // 层上的守卫节点（中间留给开关）
        let guards = min(9, max(5, engine.adblockRuleCount / 400 + 3))
        for index in 0..<guards {
            let t = 0.14 + (Double(index) + 0.5) / Double(guards) * 0.72
            if abs(t - 0.5) < 0.06 { continue }
            let point = g.atmospherePoint(layer: .middle, lane: t)
            let pulse: Double = reduceMotion ? 1 : 1 + 0.22 * sin(clock * 2.0 + Double(index) * 1.3)
            let shade = enabled ? LP.mint : ink.opacity(0.5)
            context.fill(circle(point, enabled ? 3.8 * pulse : 2.6),
                         with: .color(shade.opacity(alphaMul)))
        }

        // 地表上的这台 Mac 锚点
        context.fill(circle(g.mac, 14), with: .radialGradient(
            Gradient(colors: [(enabled ? LP.mint : ink).opacity(0.24), .clear]),
            center: g.mac, startRadius: 0, endRadius: 14))
        context.fill(circle(g.mac, 5.5), with: .color(ink.opacity(0.9)))
        text(context, "这台 Mac · 洁净地表", at: CGPoint(x: g.mac.x, y: g.mac.y + 18),
             size: 11, weight: .medium, color: LP.textSecondary)

        // 5. 流星般的流量包：脏包撞进外/中大气层摩擦灼烧，干净包穿层而过落到地表
        for packet in packets {
            let progress = now.timeIntervalSince(packet.start) / packet.duration
            if progress < 0 || progress > 1 { continue }
            if packet.dirty, progress > g.hitT {
                let burn = min(1, (progress - g.hitT) / (1 - g.hitT))
                let hit = g.atmospherePoint(layer: packet.layer, lane: packet.lane)
                let eased = LPMapMath.easeOut(burn)
                // 大气层局部电离辉光 + 扩散冲击环 + 沿切线弹开的灼烧火星
                context.fill(circle(hit, 12 + 16 * eased), with: .radialGradient(
                    Gradient(colors: [packet.color.opacity(0.42 * (1 - burn)), .clear]),
                    center: hit, startRadius: 0, endRadius: 12 + 16 * eased))
                context.stroke(circle(hit, 4 + 22 * eased),
                               with: .color(packet.color.opacity(0.8 * (1 - burn))), lineWidth: 1.6)
                let fly = LPMapMath.lerp(hit, g.deflect(layer: packet.layer, lane: packet.lane), eased)
                context.fill(circle(fly, 2.8 * (1 - burn)), with: .color(packet.color.opacity(0.95 * (1 - burn))))
                continue
            }
            let point = packet.position(g, progress: progress)
            for step in 1...4 {
                let tail = progress - Double(step) * 0.028
                if tail > 0 {
                    context.fill(circle(packet.position(g, progress: tail), 3.1 - Double(step) * 0.55),
                                 with: .color(packet.color.opacity(0.26 - Double(step) * 0.05)))
                }
            }
            context.fill(circle(point, packet.dirty ? 3.5 : 2.8), with: .color(packet.color))
        }

        // 6. 撞击点短暂浮现的真实被拦域名与分类（让用户看见大气层刚刚烧掉了谁）
        for impact in impacts {
            let age = now.timeIntervalSince(impact.at)
            if age < 0 || age > 2.6 { continue }
            let alpha = age < 0.25 ? age / 0.25 : max(0, 1 - (age - 1.6) / 1.0)
            let hit = g.atmospherePoint(layer: impact.layer, lane: impact.lane)
            let driftY = CGFloat(age) * 8
            text(context, "\(impact.host) · \(impact.category)",
                 at: CGPoint(x: hit.x, y: hit.y - 16 - driftY),
                 size: 10, weight: .semibold, color: impact.color.opacity(0.88 * alpha))
        }
    }

    /// 盾上的开关：净化层本身就是开关。拨它，三层大气当场成形或消散。
    private func shieldSwitch(_ g: LPPurifyGeometry) -> some View {
        let apex = g.atmospherePoint(layer: .middle, lane: 0.5)
        return VStack(spacing: 4) {
            LPSwitch(isOn: Binding(
                get: { enabled },
                set: { on in
                    toggleAt = Date()
                    engine.setAdBlockEnabled(on)
                }
            ), width: 46)
            Text(enabled ? "大气层守护中" : "大气层未开启")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(enabled ? LP.mint : LP.textTertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(LP.paper.opacity(0.88)))
        .position(x: apex.x, y: apex.y)
        .help(running ? "开启或关闭净化大气层" : "本地服务未运行，先在 Leapin 星球接管网络")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("净化大气层开关")
        .accessibilityValue(enabled ? "守护中" : "未开启")
    }

    /// 大气层核心感知 HUD：真实过滤占比 + 总访问/拦下/放行三数 + 分类占比条。
    private func atmosphereHUD(_ g: LPPurifyGeometry) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(status.filteredRateText)
                    .font(.system(size: 42, weight: .semibold, design: .monospaced))
                    .foregroundStyle(status.blocked > 0 ? LP.accent : (enabled ? LP.mint : LP.textTertiary))
                    .contentTransition(.numericText())
                    .monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    Text("大气层过滤占比")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LP.text)
                    Text(atmosphereSummaryLine)
                        .font(.system(size: 12))
                        .foregroundStyle(LP.textSecondary)
                        .monospacedDigit()
                }
            }
            categoryRow
        }
        .frame(maxWidth: min(680, g.size.width - 64))
        .position(x: g.size.width / 2, y: 112)
        .allowsHitTesting(false)
    }

    private var atmosphereSummaryLine: String {
        guard status.inspected > 0 else {
            return enabled
                ? "正在监听系统访问 · \(engine.adblockRuleCount) 条规则在守"
                : "开启大气层后，广告、追踪与异常回传会在这里被过滤"
        }
        return "系统访问 \(status.inspected) 次 · 大气层拦下 \(status.blocked) · 洁净放行 \(status.allowed) · \(engine.adblockRuleCount) 条规则"
    }

    /// 分类占比 chips：真实展示每一类侵害被过滤了多少、占总拦截的几成。
    @ViewBuilder private var categoryRow: some View {
        let categories = status.blockedByCategory
            .sorted { $0.value > $1.value }
            .prefix(6)
        if !categories.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(categories), id: \.key) { name, count in
                    let tint = categoryColor(name)
                    let share = status.blocked > 0 ? Int((Double(count) / Double(status.blocked) * 100).rounded()) : 0
                    HStack(spacing: 5) {
                        Circle().fill(tint).frame(width: 6, height: 6)
                        Text(name)
                            .font(.system(size: 12, weight: .semibold))
                        Text("\(count)")
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                        Text("\(share)%")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(tint.opacity(0.75))
                            .monospacedDigit()
                    }
                    .foregroundStyle(tint)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                    .background(Capsule().fill(tint.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
                }
            }
        }
    }

    private func categoryColor(_ name: String) -> Color {
        switch name {
        case "攻击": return LP.danger
        case "广告": return LP.accent
        case "遥测": return LP.amber
        case "追踪": return LP.mint
        default: return LP.textSecondary
        }
    }

    /// 右侧：最近在大气层灼烧的域名——净化的真实证据。
    @ViewBuilder private func recentList(_ g: LPPurifyGeometry) -> some View {
        let recent = Array(recentBlocked.prefix(6))
        if !recent.isEmpty, g.size.width >= 980 {
            VStack(alignment: .trailing, spacing: 3) {
                LPLabel("刚刚在大气层拦截")
                ForEach(recent) { flow in
                    HStack(spacing: 6) {
                        Text(flow.host)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(LP.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(flow.category ?? "拦截")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(categoryColor(flow.category ?? ""))
                    }
                }
            }
            .frame(width: 280, alignment: .topTrailing)
            .position(x: g.size.width - 20 - 140, y: 120)
            .allowsHitTesting(false)
        }
    }

    /// 底部三枚浮空的包管理 chips。开关已经住在大气层上了。
    private func packChips(_ g: LPPurifyGeometry) -> some View {
        HStack(spacing: 8) {
            packChip(app.purifyPackCount == 0 ? "导入净化包" : "导入净化包（+\(app.purifyPackCount)）",
                     icon: "square.and.arrow.down", disabled: false,
                     help: "导入 JSON 净化包：自定义拦截分类与 URL 清理参数") {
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
        .position(x: g.size.width / 2, y: g.size.height - 34)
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
            .background(Capsule().fill(LP.sheet.opacity(0.92)))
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
        lastAllowed = status.allowed
        resident.update(from: engine)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            resident.update(from: engine)
            spawn()
        }
    }

    /// 包的投放：脏包按真实拦截增量投放，干净包按真实放行增量与速率投放。
    private func spawn() {
        let now = Date()
        packets.removeAll { now.timeIntervalSince($0.start) > $0.duration + 0.5 }
        impacts.removeAll { now.timeIntervalSince($0.at) > 2.8 }
        guard running, !reduceMotion else { return }

        let blockedDelta = max(0, status.blocked - lastBlocked)
        lastBlocked = status.blocked
        let latestBlocked = recentBlocked.first
        for i in 0..<min(blockedDelta, 8) {
            let category = latestBlocked?.category ?? "拦截"
            let layer: LPPurifyLayer = (category == "攻击" || category == "遥测") ? .outer : .middle
            let lane = Double.random(in: 0.16...0.84)
            let duration = Double.random(in: 0.85...1.15)
            packets.append(LPPurifyPacket(dirty: true, layer: layer, category: category,
                                          lane: lane, start: now.addingTimeInterval(Double(i) * 0.05),
                                          duration: duration))
            if i == 0, let host = latestBlocked?.host {
                impacts.append(LPPurifyImpact(host: host, category: category, layer: layer,
                                              lane: lane, at: now.addingTimeInterval(duration * 0.70)))
            }
        }

        let allowedDelta = max(0, status.allowed - lastAllowed)
        lastAllowed = status.allowed
        let rate = status.rates.down + status.rates.up
        let cleanCount = min(5, max(allowedDelta > 0 ? 1 : 0, Int(log2(1 + rate / 900))))
        for i in 0..<cleanCount where Double.random(in: 0...1) < 0.85 {
            packets.append(LPPurifyPacket(dirty: false, layer: .inner, category: "",
                                          lane: .random(in: 0.18...0.82),
                                          start: now.addingTimeInterval(Double(i) * 0.06),
                                          duration: .random(in: 1.2...1.6)))
        }
        if packets.count > 75 { packets.removeFirst(packets.count - 75) }
        if impacts.count > 6 { impacts.removeFirst(impacts.count - 6) }
    }
}

enum LPPurifyLayer {
    case outer, middle, inner
}

private struct LPPurifyImpact: Identifiable {
    let id = UUID()
    let host: String
    let category: String
    let layer: LPPurifyLayer
    let lane: Double
    let at: Date

    var color: Color {
        switch category {
        case "攻击": return LP.danger
        case "广告": return LP.accent
        case "遥测": return LP.amber
        default: return LP.mint
        }
    }
}

/// 一个从深空坠向大气层的包：脏的撞进外/中层灼烧，干净的穿过三层落到地表。
private struct LPPurifyPacket: Identifiable {
    let id = UUID()
    let dirty: Bool
    let layer: LPPurifyLayer
    let category: String
    let lane: Double
    let start: Date
    let duration: Double

    var color: Color {
        guard dirty else { return LP.mint }
        switch category {
        case "攻击": return LP.danger
        case "广告": return LP.accent
        case "遥测": return LP.amber
        default: return LP.danger.opacity(0.95)
        }
    }

    func position(_ g: LPPurifyGeometry, progress: Double) -> CGPoint {
        let end = dirty ? g.atmospherePoint(layer: layer, lane: lane) : g.mac
        return LPMapMath.lerp(g.source(lane), end, progress)
    }
}

struct LPPurifyGeometry {
    let size: CGSize
    /// 底部大曲率行星球心与半径。
    let planetCenter: CGPoint
    let planetRadius: CGFloat
    let mac: CGPoint
    /// 脏包撞击大气层的进度点。
    let hitT: Double = 0.70

    init(size: CGSize) {
        self.size = size
        planetRadius = max(size.width * 0.78, size.height * 0.85)
        let surfaceTopY = size.height * 0.74
        planetCenter = CGPoint(x: size.width / 2, y: surfaceTopY + planetRadius)
        mac = CGPoint(x: size.width / 2, y: surfaceTopY + 28)
    }

    private func radius(for layer: LPPurifyLayer) -> CGFloat {
        switch layer {
        case .outer: return planetRadius + 168
        case .middle: return planetRadius + 112
        case .inner: return planetRadius + 58
        }
    }

    /// 大气层弧线（从左上方扫到右上方，围绕行星球心）。
    func atmosphereArc(layer: LPPurifyLayer) -> Path {
        let r = radius(for: layer)
        let halfSpan = min(0.62, Double((size.width * 0.56) / max(r, 1)))
        var path = Path()
        let steps = 64
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let theta = -Double.pi / 2 - halfSpan + halfSpan * 2 * t
            let pt = CGPoint(x: planetCenter.x + r * CGFloat(cos(theta)),
                             y: planetCenter.y + r * CGFloat(sin(theta)))
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        return path
    }

    func atmospherePoint(layer: LPPurifyLayer, lane: Double) -> CGPoint {
        let r = radius(for: layer)
        let halfSpan = min(0.62, Double((size.width * 0.56) / max(r, 1)))
        let theta = -Double.pi / 2 - halfSpan + halfSpan * 2 * lane
        return CGPoint(x: planetCenter.x + r * CGFloat(cos(theta)),
                       y: planetCenter.y + r * CGFloat(sin(theta)))
    }

    func source(_ lane: Double) -> CGPoint {
        CGPoint(x: size.width * CGFloat(lane), y: -18)
    }

    func deflect(layer: LPPurifyLayer, lane: Double) -> CGPoint {
        let hit = atmospherePoint(layer: layer, lane: lane)
        let outward = lane < 0.5 ? -1.0 : 1.0
        return CGPoint(x: hit.x + outward * 64, y: hit.y - 44)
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
