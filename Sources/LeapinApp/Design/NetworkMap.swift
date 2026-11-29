import SwiftUI
import AppKit
import LeapinCore
import LeapinIntegrations
import LeapinPolicy
import LeapinRuntime

// MARK: - 网络星图：首页就是你的网络空间
//
// 一张满屏的图。中心是这台 Mac，外圈是按地区归簇的出口，当前出口是一颗发光的朱红星；
// 同一圈轨道的左右两端是公司内网和工具，弧以下是近处——回家、局域网 · NAS、常用网站、直连。
// 真实流量沿路飞：走出口的升向星，直连的落向地面，被拦的撞在判据环上炸红环。
// 四个动词是图上的四个地方：判据环＝怎么判，主路上的弯＝改成什么，问路框＝为什么，整张图＝走哪。
// 点一个地方就是走过去：镜头从那里推近，进入对应的页面。

/// 图上的一个「地方」：点它就是走过去。方位角 90° 在正上方，距离以世界弧半径为单位。
enum LPPlace: String, Identifiable, CaseIterable {
    case company, home, lan, bookmarks, tools

    var id: String { rawValue }

    var title: String {
        switch self {
        case .company: return "公司内网"
        case .home: return "回家"
        case .lan: return "局域网 · NAS"
        case .bookmarks: return "常用网站"
        case .tools: return "工具"
        }
    }

    var icon: String {
        switch self {
        case .company: return "building.2"
        case .home: return "house"
        case .lan: return "externaldrive.connected.to.line.below"
        case .bookmarks: return "bookmark"
        case .tools: return "wrench.and.screwdriver"
        }
    }

    /// 公司与工具坐在世界弧的同一圈轨道上，一边一个；回家、局域网、书签在轨道里面，离这台 Mac 更近。
    var angle: Double {
        switch self {
        case .company: return 168
        case .home: return 212
        case .lan: return 242
        case .bookmarks: return 298
        case .tools: return 0
        }
    }

    var distance: CGFloat {
        switch self {
        case .company, .tools: return 0.98
        case .home: return 0.72
        case .lan, .bookmarks: return 0.48
        }
    }
}

/// 星图的 3D 几何：真三维右手坐标系（+X 右，+Y 上，+Z 朝向观察者）经 Camera3D 透视投影。
/// 拖拽可自由旋转视角，轨道、节点、数据包按真实 Z 深度排序并前后遮挡中央 Mac 核心。
struct LPMapGeometry {
    let size: CGSize
    let camera: Camera3D
    let center: CGPoint
    /// 3D 空间里的世界轨道半径。
    let radius: CGFloat
    /// 3D 空间里的判据环半径。
    let shell: CGFloat
    /// 场景导轨（左上角）占多宽。
    let railWidth: CGFloat
    /// 「其他」那一簇的外层轨道倍率。
    let otherRing: CGFloat

    let worldOrbit: Orbit3D
    let otherOrbit: Orbit3D
    let judgeOrbit: Orbit3D
    let nearOrbit: Orbit3D

    init(size: CGSize, hasOther: Bool, yaw: Double = 0, pitch: Double = 0.42) {
        self.size = size
        let minDim = min(size.width, size.height)
        let focal = Double(max(620, minDim * 1.18))
        let distance = focal * 1.06
        let screenCenter = CGPoint(x: size.width / 2, y: size.height * 0.47)
        let cam = Camera3D(center: screenCenter, focal: focal, distance: distance, yaw: yaw, pitch: pitch)
        self.camera = cam
        self.center = cam.project(.zero).point

        let maxR = min(size.width * 0.34, size.height * (hasOther ? 0.31 : 0.36))
        radius = max(110, maxR)
        shell = max(56, radius * 0.34)
        railWidth = min(388, max(240, size.width - 242))
        otherRing = hasOther ? 1.24 : 1.0

        worldOrbit = Orbit3D(radius: Double(radius), tiltX: 0.14, tiltZ: -0.05, yOffset: 16)
        otherOrbit = Orbit3D(radius: Double(radius * otherRing), tiltX: -0.08, tiltZ: 0.06, yOffset: 30)
        judgeOrbit = Orbit3D(radius: Double(shell), tiltX: 0.24, tiltZ: 0.10, yOffset: 0)
        nearOrbit = Orbit3D(radius: Double(radius * 0.58), tiltX: -0.14, tiltZ: -0.06, yOffset: -22)
    }

    func worldPoint(_ angle: Double, factor: CGFloat = 1) -> Vec3 {
        let base = worldOrbit.point(degrees: angle)
        return Vec3(base.x * Double(factor), base.y, base.z * Double(factor))
    }

    func worldPoint(_ node: LPWorldNode) -> Vec3 {
        if node.region == .other {
            return otherOrbit.point(degrees: node.angle)
        }
        return worldOrbit.point(degrees: node.angle)
    }

    func worldPoint(_ place: LPPlace) -> Vec3 {
        nearOrbit.point(degrees: place.angle)
    }

    func project(_ world: Vec3) -> Projected3D {
        camera.project(world)
    }

    func point(_ angle: Double, _ factor: CGFloat = 1) -> CGPoint {
        camera.project(worldPoint(angle, factor: factor)).point
    }

    func depth(_ angle: Double) -> CGFloat {
        CGFloat(camera.project(worldPoint(angle)).scale)
    }

    func point(_ node: LPWorldNode) -> CGPoint {
        camera.project(worldPoint(node)).point
    }

    func point(_ place: LPPlace) -> CGPoint {
        camera.project(worldPoint(place)).point
    }

    /// 把一条 3D 轨道拆成「核后方 / 核前方」两批路径线段，实现真实遮挡。
    func orbitSegments(_ orbit: Orbit3D, front: Bool, startDegrees: Double = 0, endDegrees: Double = 360, steps: Int = 88) -> [Path] {
        let samples = orbit.sample(steps: steps, startDegrees: startDegrees, endDegrees: endDegrees)
        var paths: [Path] = []
        var current: Path?
        for pt in samples {
            let proj = camera.project(pt)
            let isFront = proj.depth >= 0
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

    /// 冲击波的 3D 椭圆波环。
    func wavePath(radius r: CGFloat) -> Path {
        let wave = Orbit3D(radius: Double(r), tiltX: 0.14, tiltZ: -0.05, yOffset: 8)
        let samples = wave.sample(steps: 72)
        var path = Path()
        for (i, pt) in samples.enumerated() {
            let screen = camera.project(pt).point
            if i == 0 { path.move(to: screen) } else { path.addLine(to: screen) }
        }
        path.closeSubpath()
        return path
    }

    /// 3D 二次贝塞尔曲线：在 3D 空间抬升弧度后再投影，立体感随视角自然变化。
    func curve3D(from a: Vec3, to b: Vec3, liftY: Double = 36, steps: Int = 28) -> Path {
        let mid = Vec3.lerp(a, b, 0.5)
        let ctrl = Vec3(mid.x, mid.y + liftY, mid.z)
        var path = Path()
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let screen = camera.project(Vec3.quad(a, ctrl, b, t)).point
            if i == 0 { path.move(to: screen) } else { path.addLine(to: screen) }
        }
        return path
    }

    func curvePoint3D(from a: Vec3, to b: Vec3, liftY: Double = 36, t: Double) -> Projected3D {
        let mid = Vec3.lerp(a, b, 0.5)
        let ctrl = Vec3(mid.x, mid.y + liftY, mid.z)
        return camera.project(Vec3.quad(a, ctrl, b, t))
    }

    /// 上闸（去世界）/ 下闸（去直连）的 3D 坐标与投影。
    var gateTopWorld: Vec3 { judgeOrbit.point(degrees: 90) }
    var gateBottomWorld: Vec3 { judgeOrbit.point(degrees: 270) }
    var directWorld: Vec3 { nearOrbit.point(degrees: 270) }

    var gateTop: CGPoint { camera.project(gateTopWorld).point }
    var gateBottom: CGPoint { camera.project(gateBottomWorld).point }
    var direct: CGPoint { camera.project(directWorld).point }
}

enum LPMapMath {
    static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    static func easeOut(_ t: Double) -> Double { 1 - pow(1 - t, 3) }

    /// 带过冲的缓动：先冲过目标再弹回来。机器「哐」地到位用的就是它。
    static func easeOutBack(_ t: Double) -> Double {
        let c = 1.70158
        let u = t - 1
        return 1 + (c + 1) * u * u * u + c * u * u
    }

    static func quad(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        let mt = 1 - t
        return CGPoint(x: mt * mt * a.x + 2 * mt * t * c.x + t * t * b.x,
                       y: mt * mt * a.y + 2 * mt * t * c.y + t * t * b.y)
    }

    /// 二次曲线的控制点：弦的中点沿垂直方向挪一点。挪向背离 `pivot` 的一侧，
    /// 于是路从闸向外弯，像光线散开，而不是贴着判据环走。
    static func control(_ a: CGPoint, _ b: CGPoint, bow: Double, pivot: CGPoint) -> CGPoint {
        let mid = lerp(a, b, 0.5)
        let dx = b.x - a.x, dy = b.y - a.y
        let length = max((dx * dx + dy * dy).squareRoot(), 1)
        var nx = -dy / length, ny = dx / length
        if (mid.x - pivot.x) * nx + (mid.y - pivot.y) * ny < 0 { nx = -nx; ny = -ny }
        return CGPoint(x: mid.x + nx * length * bow, y: mid.y + ny * length * bow)
    }
}

/// 一个沿路飞行的包。种类来自真实的决策。
private struct LPPacket: Identifiable {
    enum Kind { case proxy, direct, blocked }
    let id = UUID()
    let kind: Kind
    let start: Date
    let duration: Double
}

/// 画布上一帧的落点。引用类型：每帧写它不触发重绘，重排时从这里取「世界原来的样子」。
private final class LPMapCache {
    var points: [String: CGPoint] = [:]
    var star: CGPoint = .zero
}

/// 问路的探针：输入一个域名时，图上实时画出它的去向。
private struct LPProbe: Equatable {
    enum Target: Equatable { case exit, direct, blocked }
    let host: String
    let policy: String
    let target: Target
    /// 判定直接点名了一个出口时，探针落到那颗星上，而不是当前出口。
    let node: String?
}

/// 「一点就办到」：命令栏能听懂的事。域名之外，家、内网、广告、Agent、接管、全通都是一句话。
/// 这就是 Leapin 名字的含义——很多时候只要一点，所有问题都解决。
private enum LeapIntent {
    case allPass, takeover, home, company, adblock, agent
    case url(raw: String, site: SiteTarget)
}

@MainActor
struct LPNetworkMap: View {
    @ObservedObject var scenes: NetworkScenes
    @ObservedObject var bookmarks: NetworkBookmarks
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var engine = LeapinEngine.shared
    /// 常驻事实的唯一数据源：与菜单栏面板、实时浮窗是同一个对象。
    @ObservedObject private var resident = ResidentStatusStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lpWindowWidth) private var windowWidth

    @State private var appeared = Date()
    @State private var settled = false
    @State private var packets: [LPPacket] = []
    @State private var budget = 0.0
    @State private var lastBlocked = 0
    /// 星「跃」的那一刻：换路生效时弦亮一闪。
    @State private var leapAt: Date?
    /// 星跃的起点。「One leap」——换出口时星从旧位跃到新位，不是原地闪一下。
    @State private var leapFrom: CGPoint?
    /// 接通 / 断开 / 世界重排（换场景、换配置）各自的时刻。整张图的编排由它们推：
    /// 接通是从中心一路充能到星，重排是所有出口从旧位流到新位。
    @State private var igniteAt: Date?
    @State private var dimAt: Date?
    @State private var morphAt: Date?
    /// 每台局域网设备现身的那一刻：到点荡一圈涟漪。
    @State private var lanFoundAt: [String: Date] = [:]
    /// 画布上一帧的落点。引用类型：每帧写它不触发重绘，重排时从这里取「世界原来的样子」。
    @State private var cache = LPMapCache()
    /// 动效结束后的收尾信号：时间线要停下来，不能空转。
    @State private var effectEpoch = 0
    @State private var effectSettled = false
    @Namespace private var sceneNS
    @State private var firstStop: String?
    /// 出口名 → 能手动切到它的策略组。只有这些星点得动。
    @State private var selectable: [String: String] = [:]
    @State private var latencies: [String: Int] = [:]
    @State private var hoveredNode: String?
    /// 鼠标在图上的位置：星尘的视差由它推，空间跟着你的手轻轻偏。
    @State private var mouse: CGPoint?
    /// 每个地方被「办到」的那一刻：图上荡一圈涟漪，眼睛跟着话音走。
    @State private var placePulse: [String: Date] = [:]
    /// 「问路」框里的字。边打边画，回车才去「为什么」。
    @State private var ask = ""
    @State private var probe: LPProbe?
    /// URL 优化卡：一条链接的清理结果、建议线路与净化层判定。
    @State private var optimized: OptimizedURL?
    @FocusState private var askFocused: Bool
    @State private var departing: UnitPoint?
    @State private var toolsOpen = false
    @State private var lanDevices: [NASDevice] = []
    @State private var lanScanning = false
    @State private var lanHovering = false
    @State private var discovery = NASDiscovery()
    /// 拖拽自由旋转 3D 视角（双击复位）。
    @State private var dragYaw: Double = 0
    @State private var dragPitch: Double = 0
    @State private var lastDrag: CGSize = .zero

    private var status: ResidentStatus { resident.status }
    private var running: Bool { engine.state == .running }
    private var connected: Bool { running && engine.systemProxyActive }

    /// 配置里的出口：除 DIRECT / REJECT 这两个内置去向之外的全部节点。
    /// 不按 `isDialable` 筛——vmess 这些协议原生内核拨不了，但在 mihomo 内核下是正经出口。
    private var names: [String] {
        engine.profile.outbounds.filter { $0.type != .direct && $0.type != .reject }.map(\.name)
    }

    /// 运行中却没有经过任何出口：当前选的就是 DIRECT。图上不挂星，直连线亮着。
    private var exitIsDirect: Bool {
        running && (status.exit ?? "").caseInsensitiveCompare("DIRECT") == .orderedSame
    }

    /// 星：当前生效的出口。没在跑时退到候选的第一个——连上之后走的就是它。
    private var starID: String? {
        guard !exitIsDirect else { return nil }
        let all = names
        if let exit = status.exit, all.contains(exit) { return exit }
        if let first = firstStop, all.contains(first) { return first }
        return all.first
    }

    private var worldNodes: [LPWorldNode] { LPWorldLayout.nodes(names: names, current: starID, labelled: []) }
    private var starNode: LPWorldNode? { worldNodes.first(where: \.current) }
    private var hasOtherNodes: Bool {
        names.contains { LPRegion.of($0) == .other && !LPWorldLayout.isPlaceholder($0) }
    }

    private var activeScene: NetworkScene? {
        guard let active = scenes.active, scenes.profileID(for: active) == engine.profile.id else { return nil }
        return active
    }

    // MARK: 图

    var body: some View {
        GeometryReader { geo in
            let mouseYaw = mouse.map { ($0.x / max(geo.size.width, 1) - 0.5) * 0.24 } ?? 0
            let mousePitch = mouse.map { ($0.y / max(geo.size.height, 1) - 0.5) * 0.14 } ?? 0
            let g = LPMapGeometry(size: geo.size,
                                  hasOther: hasOtherNodes,
                                  yaw: reduceMotion ? 0 : dragYaw + mouseYaw,
                                  pitch: reduceMotion ? 0.42 : 0.42 + dragPitch + mousePitch)
            ZStack(alignment: .topLeading) {
                // 图上任意一处点一下，收起展开的工具；拖拽旋转 3D 视角，双击复位。
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { if toolsOpen { toggleTools() } }
                    .onTapGesture(count: 2) {
                        LPMotion.run(LPMotion.spring) { dragYaw = 0; dragPitch = 0 }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { value in
                                guard !reduceMotion else { return }
                                let dx = value.translation.width - lastDrag.width
                                let dy = value.translation.height - lastDrag.height
                                lastDrag = value.translation
                                dragYaw = min(0.95, max(-0.95, dragYaw + Double(dx) * 0.005))
                                dragPitch = min(0.45, max(-0.25, dragPitch + Double(dy) * 0.004))
                            }
                            .onEnded { _ in lastDrag = .zero }
                    )
                canvas(g)
                exitButtons(g)
                reactor(g)
                heroLabel(g)
                centerLabel(g)
                judgeLabel(g)
                bendLabel(g)
                directLabel(g)
                activeSatellites(g)
                dockBar(g)
                if toolsOpen { toolSatellites(g) }
                sceneRail(g)
                recentDecisions(g)
                probeTag(g)
                optimizerCard(g)
                askBar(g)
                cornerFacts(g)
                actions(g)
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
            // 走过去：镜头从点中的那个地方推近，再进页面。
            .scaleEffect(departing == nil ? 1 : 2.0, anchor: departing ?? .center)
            .opacity(departing == nil ? 1 : 0)
            .lpAnimation(LPMotion.emphasized, value: departing)
        }
        .task(id: engine.state) { await drive() }
        .task {
            #if DEBUG
            // 快照工具预填问路框：探针画成什么样，不靠人手敲。带 :// 的种子直接跑优化器。
            if let seed = ProcessInfo.processInfo.environment["LEAPIN_SHOT_ASK"] {
                ask = seed
                if seed.contains("://") {
                    runText(seed, geometry: LPMapGeometry(size: CGSize(width: 1200, height: 800), hasOther: false))
                }
            }
            #endif
            try? await Task.sleep(for: .milliseconds(1100))
            settled = true
        }
        // 动效都有确定的截止时刻：到点补一次重算，时间线才能停。
        .task(id: effectEpoch) {
            guard effectEpoch > 0 else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            effectSettled = true
        }
        .onChange(of: engine.profile.id) { _, _ in
            // 世界重排：先记下现在各站在哪，再让它们流到新配置的位置。
            morphAt = Date()
            bumpEffect()
            Task { await refreshExit() }
        }
        .onChange(of: status.exit) { _, _ in
            leapFrom = cache.star
            leapAt = Date()
            bumpEffect()
        }
        .onChange(of: engine.state) { old, new in
            if new == .running && old != .running { ignite() }
            if old == .running && new != .running { dim() }
        }
        .onChange(of: ask) { _, text in
            probe = resolveProbe(text)
            if text.isEmpty { withAnimation(LPMotion.quick) { optimized = nil } }
        }
        // 这一页没有列表可过滤：⌘F 落到「问路」框，而不是弹命令面板。
        .onChange(of: app.searchFocusRequest) { _, _ in askFocused = true }
        .onDisappear { discovery.stop() }
    }

    /// 快照辅助：把接通编排钉在半空（时刻恒为 0.45s 前），静帧也拍得到动的中间态。
    private static let freezeIgnite = ProcessInfo.processInfo.environment["LEAPIN_SHOT_FREEZE_IGNITE"] != nil

    /// 接通编排的参考时刻。正常就是 igniteAt；快照钉住时永远是「0.45 秒前」。
    private var igniteRef: Date? {
        Self.freezeIgnite ? Date().addingTimeInterval(-0.45) : igniteAt
    }

    /// 有动效在飞（或该动的东西在动）就保持时间线，否则停下来。
    private var animating: Bool {
        if reduceMotion { return false }
        if running || lanScanning || probe != nil || !settled { return true }
        if homeTunnelLive { return true }
        let now = Date()
        for (moment, span) in [(leapAt, 1.0), (morphAt, 0.9), (igniteAt, 0.8), (dimAt, 0.6)] {
            if let at = moment, now.timeIntervalSince(at) < span { return true }
        }
        if lanFoundAt.values.contains(where: { now.timeIntervalSince($0) < 0.9 }) { return true }
        if placePulse.values.contains(where: { now.timeIntervalSince($0) < 0.9 }) { return true }
        return !effectSettled
    }

    /// 回家的隧道是活的路：绑定过且 Tailnet 在线时，虚线一直在流。
    private var homeTunnelLive: Bool {
        app.home.saved != nil && app.home.snapshot?.state == "Running"
    }

    private func bumpEffect() {
        effectSettled = false
        effectEpoch += 1
    }

    /// 接通：整张图从中心充能——环先亮、闸张开、路长出来、星点着，然后路上立刻有包。
    private func ignite() {
        igniteAt = Date()
        dimAt = nil
        bumpEffect()
        let recent = status.recent
        let directCount = recent.filter { $0.kind == .direct }.count
        let proxyCount = recent.filter { $0.kind == .proxy }.count
        let directShare = (directCount + proxyCount) > 0
            ? Double(directCount) / Double(directCount + proxyCount) : 0.32
        // 一记齐射：接通的那一下，路上立刻有十八个包冲出去。
        for index in 0..<18 {
            let kind: LPPacket.Kind = Double.random(in: 0...1) < directShare ? .direct : .proxy
            packets.append(LPPacket(kind: kind,
                                    start: Date().addingTimeInterval(0.30 + Double(index) * 0.05 + .random(in: 0...0.03)),
                                    duration: .random(in: 1.0...1.35)))
        }
    }

    /// 断开：路上的包散掉，光从星一路收回中心。
    private func dim() {
        dimAt = Date()
        igniteAt = nil
        bumpEffect()
    }

    private func canvas(_ g: LPMapGeometry) -> some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !animating)) { timeline in
            Canvas { context, _ in
                draw(context, geometry: g, now: timeline.date)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: 画

    private func circle(_ point: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(center: point, radius: radius))
    }

    private func text(_ context: GraphicsContext, _ string: String, at point: CGPoint, anchor: UnitPoint = .center,
                      size: CGFloat = 10, weight: Font.Weight = .medium, color: Color, tracking: CGFloat = 0) {
        context.draw(Text(string).font(.system(size: size, weight: weight)).tracking(tracking).foregroundColor(color),
                     at: point, anchor: anchor)
    }

    private func draw(_ context: GraphicsContext, geometry g: LPMapGeometry, now: Date) {
        let life = now.timeIntervalSince(appeared)
        let enter: Double = reduceMotion || settled ? 1 : min(1, max(0, life / 0.7))
        let ink = LP.text
        let nodes = worldNodes
        let star = starNode
        let starWorld = star.map { g.worldPoint($0) } ?? g.worldPoint(90)
        let starProj = g.project(starWorld)
        let starPoint = starProj.point
        let gateTop = g.gateTop
        let clock = now.timeIntervalSinceReferenceDate

        // 编排进度：接通 0.55 秒充能（带过冲），断开 0.35 秒收光，重排 0.6 秒，星跃 0.5 秒。
        let igniteP = igniteRef.map { LPMapMath.easeOutBack(min(1, max(0, now.timeIntervalSince($0) / 0.55))) } ?? 1.0
        let dimQ = dimAt.map { LPMapMath.easeOut(min(1, max(0, now.timeIntervalSince($0) / 0.35))) } ?? 0.0
        let morphT = morphAt.map { LPMapMath.easeOut(min(1, max(0, now.timeIntervalSince($0) / 0.6))) } ?? 1.0
        let leapT = leapAt.map { min(1, max(0, now.timeIntervalSince($0) / 0.5)) } ?? 1.0
        var leapHome = starPoint
        if let leapFrom {
            let lift = LPMapMath.control(leapFrom, starPoint, bow: 0.16, pivot: g.center)
            leapHome = LPMapMath.quad(leapFrom, lift, starPoint, LPMapMath.easeOutBack(leapT))
        }

        // 1. 3D 深空星云 + 黄金螺旋球壳星尘（随相机自由旋转）
        for (world, radius, alpha) in [(Vec3(-260, 130, -260), 260.0, 0.05),
                                       (Vec3(270, -70, -220), 280.0, 0.04)] {
            let p = g.project(world)
            context.fill(circle(p.point, radius * p.scale), with: .radialGradient(
                Gradient(colors: [LP.text.opacity(alpha), .clear]),
                center: p.point, startRadius: 0, endRadius: radius * p.scale))
        }
        let drift = reduceMotion ? 0 : clock * 0.02
        for index in 0..<130 {
            let base = Spatial3D.fibonacciPoint(index: index, total: 130, radius: index % 2 == 0 ? 520 : 370)
            let p = g.project(base.rotatedY(drift))
            let twinkle: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(clock * 0.9 + Double(index) * 1.7)
            let radius = CGFloat(max(0.6, (index % 11 == 0 ? 1.7 : 0.95) * p.scale))
            context.fill(circle(p.point, radius),
                         with: .color(ink.opacity((0.03 + 0.06 * twinkle) * p.fog)))
        }

        // 2. 后半轨道（Z < 0，被中央 Mac 核心遮挡）
        let span = (LPWorldLayout.arcEnd - LPWorldLayout.arcStart) * enter
        for seg in g.orbitSegments(g.worldOrbit, front: false) {
            context.stroke(seg, with: .color(ink.opacity(0.05)), lineWidth: 12)
            context.stroke(seg, with: .color(ink.opacity(0.11)), lineWidth: 1.1)
        }
        for seg in g.orbitSegments(g.worldOrbit, front: false, startDegrees: 90 - span / 2, endDegrees: 90 + span / 2) {
            context.stroke(seg, with: .color(ink.opacity(0.40)),
                           style: StrokeStyle(lineWidth: 2.0, lineCap: .round, dash: [0.1, 5.4]))
        }
        if nodes.contains(where: { $0.region == .other }) {
            for seg in g.orbitSegments(g.otherOrbit, front: false) {
                context.stroke(seg, with: .color(ink.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [0.1, 6]))
            }
        }
        for seg in g.orbitSegments(g.judgeOrbit, front: false) {
            context.stroke(seg, with: .color(running ? LP.accent.opacity(0.09) : ink.opacity(0.05)), lineWidth: 8)
            context.stroke(seg, with: .color(ink.opacity(0.32)),
                           style: StrokeStyle(lineWidth: 1.1, dash: [3, 5],
                                              dashPhase: reduceMotion ? 0 : -CGFloat(min(2, igniteP) * 90)))
        }
        // 近地卫星轨道（仅在有真实已绑定通路时亮起）
        let hasActiveSatellite = app.company.active != nil || app.home.saved != nil || !lanDevices.isEmpty || lanScanning
        if hasActiveSatellite {
            for seg in g.orbitSegments(g.nearOrbit, front: false) {
                context.stroke(seg, with: .color(ink.opacity(0.10)),
                               style: StrokeStyle(lineWidth: 1.0, dash: [2, 6]))
            }
        }

        // 3. 地区名（按 3D 深度缩放与雾化）
        for region in LPRegion.allCases where region != .other && region != star?.region {
            let p = g.project(g.worldPoint(region.angle, factor: 0.80))
            text(context, region.title, at: p.point, size: CGFloat(11.5 * p.scale),
                 weight: .semibold, color: LP.textTertiary.opacity(enter * p.fog), tracking: 1.5)
        }
        if nodes.contains(where: { $0.region == .other }) {
            let p = g.project(g.otherOrbit.point(degrees: 90) + Vec3(0, 22, 0))
            text(context, LPRegion.other.title, at: p.point, size: CGFloat(11.5 * p.scale),
                 weight: .semibold, color: LP.textTertiary.opacity(enter * p.fog), tracking: 1.5)
        }

        // 4. 3D 路由连线：这台 Mac -> 两道闸 -> 出口星 / 直连星
        for gate in [gateTop, g.gateBottom] {
            var approach = Path()
            approach.move(to: g.center)
            approach.addLine(to: gate)
            context.stroke(approach, with: .color(ink.opacity(0.45)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        for node in nodes where !node.current {
            let nodeWorld = g.worldPoint(node)
            let p = g.project(nodeWorld)
            context.stroke(g.curve3D(from: g.gateTopWorld, to: nodeWorld, liftY: 28, steps: 20),
                           with: .color(ink.opacity(0.08 * enter * p.fog)),
                           style: StrokeStyle(lineWidth: 1, lineCap: .round))
        }
        let main = g.curve3D(from: g.gateTopWorld, to: starWorld, liftY: 42, steps: 32)
        let grown = main.trimmedPath(from: 0, to: min(1, max(0, igniteP)))
        if running {
            if exitIsDirect {
                context.stroke(grown, with: .color(ink.opacity(0.12)),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [2, 7]))
            } else {
                context.stroke(grown, with: .color(LP.accent.opacity(0.92)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            }
        } else {
            context.stroke(main, with: .color(ink.opacity(0.32)),
                           style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 6]))
        }

        let down = g.curve3D(from: g.gateBottomWorld, to: g.directWorld, liftY: -14, steps: 18)
        if running && exitIsDirect {
            context.stroke(down, with: .color(LP.mint.opacity(0.95)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        } else {
            context.stroke(down, with: .color(running ? LP.mint.opacity(0.72) : ink.opacity(0.30)),
                           style: running ? StrokeStyle(lineWidth: 1.8, lineCap: .round)
                                          : StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 6]))
        }

        // 回家的 3D 隧道（仅当真实绑定过时画出）
        if app.home.saved != nil {
            let homeWorld = g.worldPoint(.home)
            let homePoint = g.project(homeWorld).point
            let ringEndWorld = g.judgeOrbit.point(degrees: LPPlace.home.angle)
            let online = app.home.snapshot?.state == "Running"
            let tunnel = g.curve3D(from: ringEndWorld, to: homeWorld, liftY: -12, steps: 20)
            context.stroke(tunnel, with: .color(online ? LP.mint.opacity(0.78) : ink.opacity(0.28)),
                           style: StrokeStyle(lineWidth: online ? 1.6 : 1.2, lineCap: .round, dash: [2, 5],
                                              dashPhase: online && !reduceMotion
                                                  ? -CGFloat(clock * 12).truncatingRemainder(dividingBy: 7) : 0))
            if online {
                context.fill(circle(homePoint, 16), with: .radialGradient(
                    Gradient(colors: [LP.mint.opacity(0.28), .clear]), center: homePoint, startRadius: 0, endRadius: 16))
                if !reduceMotion {
                    for step in 0..<3 {
                        let t = (clock * 0.45 + Double(step) / 3).truncatingRemainder(dividingBy: 1)
                        let pt = g.curvePoint3D(from: ringEndWorld, to: homeWorld, liftY: -12, t: t)
                        context.fill(circle(pt.point, CGFloat(2.4 * pt.scale)), with: .color(LP.mint.opacity(0.88)))
                    }
                }
            }
        }

        // 公司内网 3D 链路（仅当已启用时画出）
        if app.company.active != nil {
            let companyWorld = g.worldPoint(.company)
            let ringEndWorld = g.judgeOrbit.point(degrees: LPPlace.company.angle)
            let link = g.curve3D(from: ringEndWorld, to: companyWorld, liftY: 10, steps: 20)
            context.stroke(link, with: .color(LP.amber.opacity(0.72)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 5],
                                              dashPhase: reduceMotion ? 0 : -CGFloat(clock * 10).truncatingRemainder(dividingBy: 8)))
        }

        // 5. 后半出口节点（在核心之后，先画）
        var seen: [LPRegion: Int] = [:]
        let counts = Dictionary(grouping: nodes, by: \.region).mapValues(\.count)
        let sortedNodes = nodes.enumerated().sorted { g.project(g.worldPoint($0.element)).depth < g.project(g.worldPoint($1.element)).depth }

        func drawNode(_ index: Int, _ node: LPWorldNode) {
            let proj = g.project(g.worldPoint(node))
            var point = proj.point
            var trailFrom: CGPoint?
            if morphT < 1, let previous = cache.points[node.id] {
                point = LPMapMath.lerp(previous, proj.point, morphT)
                trailFrom = LPMapMath.lerp(previous, proj.point, max(0, morphT - 0.22))
            }
            let near = CGFloat(proj.scale)
            let fade: Double = reduceMotion || settled ? 1 : min(1, max(0, (life - 0.2 - Double(index % 14) * 0.035) / 0.45))
            let twinkle: Double = reduceMotion || !running ? 0 : 0.14 * sin(clock * 1.3 + Double(index) * 1.9)
            if node.current {
                let pulse: Double = reduceMotion ? 1 : 1 + 0.10 * sin(clock * 2.4)
                let pop = reduceMotion ? 1 : 0.75 + 0.25 * Double(leapT)
                if running {
                    let glow = CGFloat((24 + 18 * Double(min(1, max(0, igniteP)))) * pulse) * near
                    context.fill(circle(leapHome, glow), with: .radialGradient(
                        Gradient(colors: [LP.accent.opacity(0.52), .clear]), center: leapHome, startRadius: 0, endRadius: glow))
                    context.fill(circle(leapHome, CGFloat(7.5 * pop) * near), with: .color(LP.accent))
                    context.stroke(circle(leapHome, CGFloat(13.5 * pulse) * near), with: .color(LP.accent.opacity(0.58)), lineWidth: 1.2)
                } else {
                    context.stroke(circle(leapHome, CGFloat(7 * pop) * near), with: .color(LP.accent.opacity(0.9)), lineWidth: 1.8)
                    context.fill(circle(leapHome, 2.8 * near), with: .color(LP.accent))
                }
                return
            }
            let highlighted = hoveredNode == node.id
            if let trailFrom {
                var trail = Path()
                trail.move(to: trailFrom)
                trail.addLine(to: point)
                context.stroke(trail, with: .color(LP.text.opacity(0.22 * proj.fog)),
                               style: StrokeStyle(lineWidth: 1.4 * near, lineCap: .round))
            }
            context.fill(circle(point, (highlighted ? 4.8 : 3.4) * near),
                         with: .color((highlighted ? LP.text : ink).opacity((highlighted ? 0.96 : 0.58 + twinkle) * fade * proj.fog)))
            let order = seen[node.region, default: 0]
            seen[node.region] = order + 1
            let stride = labelStride(count: counts[node.region] ?? 1, radius: g.radius)
            guard node.labelled && order % stride == 0 || highlighted else { return }
            let label = highlighted ? (latencies[node.id].map { "\(node.id) · \($0) ms" } ?? node.id) : node.id
            var at = CGPoint(x: point.x, y: point.y - 9 * near)
            var anchor = UnitPoint.bottom
            if node.region == .other {
                at = CGPoint(x: point.x, y: point.y + 9 * near)
                anchor = .top
            } else if node.angle < 50 {
                at = CGPoint(x: point.x + 9 * near, y: point.y)
                anchor = .leading
            } else if node.angle > 130 {
                at = CGPoint(x: point.x - 9 * near, y: point.y)
                anchor = .trailing
            }
            text(context, label, at: at, anchor: anchor, size: max(9.5, 10.5 * near),
                 weight: highlighted ? .semibold : .medium,
                 color: (highlighted ? LP.text : LP.textSecondary).opacity(fade * proj.fog))
        }

        for (index, node) in sortedNodes where g.project(g.worldPoint(node)).depth < 0 {
            drawNode(index, node)
        }

        // 6. 中央 3D Mac 反应堆星球（球体渐变 + 纬线 + 双层反向旋转弧）
        let coreR: CGFloat = running ? 17 : 13
        let coreGlow: CGFloat = running ? (reduceMotion ? 34 : 34 + 6 * sin(clock * 2.6)) : 20
        context.fill(circle(g.center, coreGlow), with: .radialGradient(
            Gradient(colors: [(running ? LP.accent : ink).opacity(running ? 0.34 : 0.14), .clear]),
            center: g.center, startRadius: 0, endRadius: coreGlow))
        context.fill(circle(g.center, coreR), with: .radialGradient(
            Gradient(colors: [(running ? LP.accent : ink).opacity(running ? 0.42 : 0.22),
                              (running ? LP.accent : ink).opacity(0.08), LP.paper.opacity(0.9)]),
            center: CGPoint(x: g.center.x - coreR * 0.35, y: g.center.y - coreR * 0.4),
            startRadius: 0, endRadius: coreR * 1.5))
        context.stroke(circle(g.center, coreR), with: .color((running ? LP.accent : ink).opacity(running ? 0.85 : 0.48)), lineWidth: 1.4)
        context.fill(circle(g.center, 4.5), with: .color(running ? LP.accent : ink.opacity(0.85)))
        if running, !reduceMotion {
            let spinUp = 1 + (1 - min(1, max(0, igniteP))) * 5
            let spin = clock * 0.9 * spinUp
            for (ring, width, speed) in [(22.0, 1.8, 1.0), (27.0, 1.1, -1.0)] {
                var rotor = Path()
                rotor.addArc(center: g.center, radius: ring,
                             startAngle: .degrees(spin * speed * 60), endAngle: .degrees(spin * speed * 60 + 275),
                             clockwise: speed < 0)
                context.stroke(rotor, with: .color(LP.accent.opacity(0.75)), lineWidth: width)
            }
        }

        // 7. 前半轨道（Z >= 0，穿过中央 Mac 球体前方，建立真实 3D 遮挡）
        for seg in g.orbitSegments(g.judgeOrbit, front: true) {
            context.stroke(seg, with: .color(running ? LP.accent.opacity(0.12) : ink.opacity(0.07)), lineWidth: 9)
            context.stroke(seg, with: .color(ink.opacity(0.46)),
                           style: StrokeStyle(lineWidth: 1.3, dash: [3, 5],
                                              dashPhase: reduceMotion ? 0 : -CGFloat(min(2, igniteP) * 90)))
        }
        for seg in g.orbitSegments(g.worldOrbit, front: true) {
            context.stroke(seg, with: .color(ink.opacity(0.07)), lineWidth: 14)
            context.stroke(seg, with: .color(ink.opacity(0.14)), lineWidth: 1.3)
        }
        for seg in g.orbitSegments(g.worldOrbit, front: true, startDegrees: 90 - span / 2, endDegrees: 90 + span / 2) {
            context.stroke(seg, with: .color(ink.opacity(0.55)),
                           style: StrokeStyle(lineWidth: 2.3, lineCap: .round, dash: [0.1, 5.4]))
        }
        if nodes.contains(where: { $0.region == .other }) {
            for seg in g.orbitSegments(g.otherOrbit, front: true) {
                context.stroke(seg, with: .color(ink.opacity(0.24)),
                               style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [0.1, 6]))
            }
        }
        if hasActiveSatellite {
            for seg in g.orbitSegments(g.nearOrbit, front: true) {
                context.stroke(seg, with: .color(ink.opacity(0.14)),
                               style: StrokeStyle(lineWidth: 1.1, dash: [2, 6]))
            }
        }

        // 两道闸（上闸去世界，下闸去直连）
        for gateWorld in [g.gateTopWorld, g.gateBottomWorld] {
            let gp = g.project(gateWorld)
            if running {
                context.fill(circle(gp.point, 11 * CGFloat(gp.scale)), with: .radialGradient(
                    Gradient(colors: [LP.accent.opacity(0.32), .clear]),
                    center: gp.point, startRadius: 0, endRadius: 11 * CGFloat(gp.scale)))
            }
            let half = CGFloat(6.5 * min(1.25, 0.3 + 0.95 * Double(max(0, igniteP))) * gp.scale)
            var tick = Path()
            tick.move(to: CGPoint(x: gp.point.x, y: gp.point.y - half))
            tick.addLine(to: CGPoint(x: gp.point.x, y: gp.point.y + half))
            context.stroke(tick, with: .color(running ? LP.accent : ink.opacity(0.65)),
                           style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }

        // 8. 3D 接通冲击波 / 断开收光波
        if let igniteRef, !reduceMotion {
            let age = now.timeIntervalSince(igniteRef)
            for (delay, reach) in [(0.0, 1.55), (0.10, 1.28), (0.20, 1.05)] {
                let wave = age - delay
                if wave >= 0, wave < 0.5 {
                    let t = wave / 0.5
                    let r = g.shell + (g.radius * reach - g.shell) * LPMapMath.easeOut(t)
                    context.stroke(g.wavePath(radius: r),
                                   with: .color(LP.accent.opacity(0.55 * (1 - t))), lineWidth: 2.2)
                }
            }
        }
        if let dimAt, !reduceMotion {
            let age = now.timeIntervalSince(dimAt)
            if age >= 0, age < 0.35 {
                let t = age / 0.35
                let r = g.shell + (g.radius - g.shell) * (1 - LPMapMath.easeOut(t))
                context.stroke(g.wavePath(radius: r),
                               with: .color(ink.opacity(0.55 * (1 - t))), lineWidth: 1.8)
            }
        }

        // 悬停预览：停在一颗星上，从闸到它的 3D 弧线先亮起来
        if let hovered = hoveredNode, running, let node = nodes.first(where: { $0.id == hovered }),
           !node.current, selectable[node.id] != nil {
            context.stroke(g.curve3D(from: g.gateTopWorld, to: g.worldPoint(node), liftY: 40, steps: 28),
                           with: .color(LP.accent.opacity(0.60)),
                           style: StrokeStyle(lineWidth: 1.9, lineCap: .round, dash: [6, 5],
                                              dashPhase: -CGFloat(clock * 20).truncatingRemainder(dividingBy: 11)))
        }

        // 「跃」：星沿大弧从旧位跃到新位，落地三连环
        if let leapAt, let leapFrom, star != nil {
            let age = now.timeIntervalSince(leapAt)
            if age >= 0, age < 0.9, !reduceMotion {
                let lift = LPMapMath.control(leapFrom, starPoint, bow: 0.16, pivot: g.center)
                var flight = Path()
                flight.move(to: leapFrom)
                flight.addQuadCurve(to: starPoint, control: lift)
                context.stroke(flight.trimmedPath(from: 0, to: leapT),
                               with: .color(LP.accent.opacity(0.7)), lineWidth: 1.6)
                for step in 1...5 {
                    let back = leapT - Double(step) * 0.09
                    if back > 0 {
                        context.fill(circle(LPMapMath.quad(leapFrom, lift, starPoint, back), 4.4 - Double(step) * 0.6),
                                     with: .color(LP.accent.opacity(0.30 * (1 - Double(step) / 5))))
                    }
                }
                context.stroke(main, with: .color(LP.accent.opacity(0.9 * (1 - age / 0.9))),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
                let landed = age - 0.5
                if landed >= 0 {
                    for (delay, spread) in [(0.0, 1.0), (0.08, 0.72), (0.16, 0.46)] {
                        let w = landed - delay
                        if w >= 0, w < 0.4 {
                            let q = w / 0.4
                            context.stroke(circle(starPoint, 10 + 30 * spread * LPMapMath.easeOut(q)),
                                           with: .color(LP.accent.opacity(0.75 * spread * (1 - q))), lineWidth: 1.8)
                        }
                    }
                }
            }
        }

        // 弯与直连星
        let bend = bendPoint(g, star: starPoint)
        context.fill(circle(bend, 8), with: .color(LP.paper))
        context.stroke(circle(bend, 5), with: .color(ink.opacity(0.8)), lineWidth: 1.8)
        let directProj = g.project(g.directWorld)
        context.fill(circle(directProj.point, CGFloat(4.2 * directProj.scale)),
                     with: .color(running ? LP.mint : LP.mint.opacity(0.7)))

        // 局域网雷达（仅当扫描中或有已发现设备时在近地卫星位出现）
        if lanScanning || !lanDevices.isEmpty {
            let lanPoint = g.point(.lan)
            if lanScanning, !reduceMotion {
                let sweep = (clock / 0.6).truncatingRemainder(dividingBy: 1) * 360
                var lead = Path()
                lead.addArc(center: lanPoint, radius: 34, startAngle: .degrees(sweep - 3), endAngle: .degrees(sweep + 3), clockwise: false)
                context.stroke(lead, with: .color(LP.mint.opacity(0.9)), lineWidth: 2.4)
                for step in 1...5 {
                    var wedge = Path()
                    wedge.addArc(center: lanPoint, radius: 34,
                                 startAngle: .degrees(sweep - CGFloat(step) * 9), endAngle: .degrees(sweep - CGFloat(step) * 9 - 9),
                                 clockwise: true)
                    context.stroke(wedge, with: .color(LP.mint.opacity(0.42 * (1 - Double(step) / 5))), lineWidth: 2.2)
                }
                let ping = (clock / 0.6).truncatingRemainder(dividingBy: 1)
                context.stroke(circle(lanPoint, 8 + 30 * ping), with: .color(LP.mint.opacity(0.35 * (1 - ping))), lineWidth: 1.4)
            }
            for device in lanDevices {
                guard let found = lanFoundAt[device.id] else { continue }
                let age = now.timeIntervalSince(found)
                guard age >= 0, age < 0.8, !reduceMotion else { continue }
                let t = age / 0.8
                context.stroke(circle(lanPoint, 8 + 26 * t), with: .color(LP.mint.opacity(0.6 * (1 - t))), lineWidth: 1.6)
            }
        }

        // 「办到了」的涟漪
        for (key, at) in placePulse {
            guard let point = pulsePoint(key, g) else { continue }
            let age = now.timeIntervalSince(at)
            if age >= 0, age < 0.7 {
                let t = age / 0.7
                context.stroke(circle(point, 12 + 30 * LPMapMath.easeOut(t)),
                               with: .color(LP.accent.opacity(0.6 * (1 - t))), lineWidth: 2)
            }
        }

        // 9. 前半出口节点（Z >= 0，画在前景）
        for (index, node) in sortedNodes where g.project(g.worldPoint(node)).depth >= 0 {
            drawNode(index, node)
        }

        // 10. 3D 飞行的数据包（沿 3D 弧线穿行，带透视缩放）
        let packetFade = 1 - dimQ
        for packet in packets {
            let progress = now.timeIntervalSince(packet.start) / packet.duration
            if progress < 0 || progress > 1 || packetFade <= 0 { continue }
            let color: Color
            switch packet.kind {
            case .proxy: color = LP.accent
            case .direct: color = LP.mint
            case .blocked: color = LP.danger.opacity(0.95)
            }
            if packet.kind == .blocked, progress > 0.62 {
                let burst = (progress - 0.62) / 0.38
                context.stroke(circle(gateTop, 5 + burst * 18), with: .color(color.opacity((1 - burst) * packetFade)), lineWidth: 1.8)
                continue
            }
            let proj = position3D(packet, progress: progress, geometry: g, starWorld: starWorld)
            let s = CGFloat(proj.scale)
            for step in 1...4 {
                let tail = progress - Double(step) * 0.022
                if tail > 0 {
                    let tp = position3D(packet, progress: tail, geometry: g, starWorld: starWorld)
                    context.fill(circle(tp.point, CGFloat(3.4 - Double(step) * 0.55) * CGFloat(tp.scale)),
                                 with: .color(color.opacity((0.22 - Double(step) * 0.04) * packetFade * tp.fog)))
                }
            }
            context.fill(circle(proj.point, (packet.kind == .blocked ? 3.8 : 3.4) * s),
                         with: .color(color.opacity(packetFade * proj.fog)))
        }

        // 11. 探针
        if let probe {
            let endWorld = probeWorldPoint(probe, geometry: g, starWorld: starWorld)
            let end = g.project(endWorld).point
            var path = Path()
            switch probe.target {
            case .direct:
                path.move(to: g.center)
                path.addLine(to: g.gateBottom)
                path.addLine(to: end)
            case .blocked:
                path.move(to: g.center)
                path.addLine(to: end)
            case .exit:
                path.move(to: g.center)
                path.addLine(to: gateTop)
                let arcPath = g.curve3D(from: g.gateTopWorld, to: endWorld, liftY: 42, steps: 24)
                path.addPath(arcPath)
            }
            let color = probe.target == .blocked ? LP.danger : ink
            context.stroke(path, with: .color(color.opacity(0.78)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 4]))
            if !reduceMotion {
                let phase = (clock / 1.1).truncatingRemainder(dividingBy: 1)
                for offset in [0.0, 0.5] {
                    let t = (phase + offset).truncatingRemainder(dividingBy: 1)
                    let pp = probePosition3D(probe, t, geometry: g, starWorld: starWorld)
                    context.stroke(circle(pp.point, CGFloat(4.5 * pp.scale)),
                                   with: .color(color.opacity((0.9 - t * 0.4) * pp.fog)), lineWidth: 1.5)
                }
            }
            if probe.target == .blocked {
                var cross = Path()
                cross.move(to: CGPoint(x: end.x - 5, y: end.y - 5))
                cross.addLine(to: CGPoint(x: end.x + 5, y: end.y + 5))
                cross.move(to: CGPoint(x: end.x + 5, y: end.y - 5))
                cross.addLine(to: CGPoint(x: end.x - 5, y: end.y + 5))
                context.stroke(cross, with: .color(LP.danger), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            } else {
                context.stroke(circle(end, 10), with: .color(color.opacity(0.8)), lineWidth: 1.5)
            }
        }

        // 记下这一帧的落点：换场景重排时，从这里取「世界原来的样子」。
        cache.star = starPoint
        cache.points = Dictionary(nodes.map { ($0.id, g.point($0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// 一个地区里隔几个点写一个名字：相邻两个名字之间至少隔 46pt。
    private func labelStride(count: Int, radius: CGFloat) -> Int {
        guard count > 1 else { return 1 }
        let spacing = min(12.0, 36.0 / Double(count)) * Double(radius) * Double.pi / 180
        return max(1, Int((46 / spacing).rounded(.up)))
    }

    /// 弯在 3D 主路上的位置：刚出闸不远的那一段。
    private func bendPoint(_ g: LPMapGeometry, star: CGPoint) -> CGPoint {
        let starWorld = starNode.map { g.worldPoint($0) } ?? g.worldPoint(90)
        return g.curvePoint3D(from: g.gateTopWorld, to: starWorld, liftY: 42, t: 0.24).point
    }

    private func position3D(_ packet: LPPacket, progress: Double, geometry g: LPMapGeometry, starWorld: Vec3) -> Projected3D {
        let approachEnd = packet.kind == .blocked ? 0.62 : 0.40
        let gateWorld = packet.kind == .direct ? g.gateBottomWorld : g.gateTopWorld
        if progress <= approachEnd {
            return g.project(Vec3.lerp(.zero, gateWorld, progress / approachEnd))
        }
        let rest = (progress - approachEnd) / (1 - approachEnd)
        switch packet.kind {
        case .direct:
            return g.curvePoint3D(from: gateWorld, to: g.directWorld, liftY: -14, t: rest)
        case .blocked:
            return g.project(gateWorld)
        case .proxy:
            return g.curvePoint3D(from: gateWorld, to: starWorld, liftY: 42, t: rest)
        }
    }

    private func probePosition3D(_ probe: LPProbe, _ t: Double, geometry g: LPMapGeometry, starWorld: Vec3) -> Projected3D {
        let endWorld = probeWorldPoint(probe, geometry: g, starWorld: starWorld)
        switch probe.target {
        case .direct:
            if t < 0.4 { return g.project(Vec3.lerp(.zero, g.gateBottomWorld, t / 0.4)) }
            return g.curvePoint3D(from: g.gateBottomWorld, to: endWorld, liftY: -14, t: (t - 0.4) / 0.6)
        case .blocked:
            return g.project(Vec3.lerp(.zero, g.gateTopWorld, t))
        case .exit:
            if t < 0.4 { return g.project(Vec3.lerp(.zero, g.gateTopWorld, t / 0.4)) }
            return g.curvePoint3D(from: g.gateTopWorld, to: endWorld, liftY: 42, t: (t - 0.4) / 0.6)
        }
    }

    private func probeWorldPoint(_ probe: LPProbe, geometry g: LPMapGeometry, starWorld: Vec3) -> Vec3 {
        switch probe.target {
        case .direct: return g.directWorld
        case .blocked: return g.gateTopWorld
        case .exit:
            if let node = probe.node, let placed = worldNodes.first(where: { $0.id == node }) { return g.worldPoint(placed) }
            return starWorld
        }
    }

    /// 探针的终点：直连星、上闸，或判定点名的那颗出口——没点名就是当前出口。
    private func probePoint(_ probe: LPProbe, geometry g: LPMapGeometry, star: CGPoint) -> CGPoint {
        let starWorld = starNode.map { g.worldPoint($0) } ?? g.worldPoint(90)
        return g.project(probeWorldPoint(probe, geometry: g, starWorld: starWorld)).point
    }

    // MARK: 喂数据（与舞台同一模式）

    private func drive() async {
        await refreshExit()
        lastBlocked = status.blocked
        // 启动时服务就在跑（自动启动）：把接通的编排也放一遍，地图是「亮起来」的。
        if running, igniteAt == nil, !reduceMotion { igniteAt = appeared }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return }
            resident.update(from: engine)
            spawn()
        }
    }

    private func refreshExit() async {
        let latest = await engine.menuBarSnapshot()
        resident.update(from: engine, snapshot: latest)
        let groups = latest.nodeMenuGroups
        guard let group = groups.first(where: { $0.name == latest.currentGroup }) ?? groups.first else {
            firstStop = nil
            selectable = [:]
            latencies = [:]
            return
        }
        firstStop = group.members.first?.name
        var pickable: [String: String] = [:]
        var ping: [String: Int] = [:]
        for entry in groups {
            for node in entry.members {
                if let ms = node.latencyMs { ping[node.name] = ms }
                // 同一个节点在几个组里都出现时，优先记当前组：切它才真的换路。
                if pickable[node.name] == nil || entry.name == latest.currentGroup { pickable[node.name] = entry.name }
            }
        }
        selectable = pickable
        latencies = ping
    }

    /// 放飞包：速率越高每秒越多；拦截数每涨一个就放一个撞闸的包；
    /// 走出口与直连的比例取自最近的真实决策。没在跑或开了「减弱动态效果」就一个都不放。
    private func spawn() {
        packets.removeAll { Date().timeIntervalSince($0.start) > $0.duration + 0.4 }
        let cooling = dimAt.map { Date().timeIntervalSince($0) < 0.8 } ?? false
        guard running, !reduceMotion else {
            // 断开的头一瞬间包还留在图上淡出，别急着清场。
            if !packets.isEmpty, !cooling { packets.removeAll() }
            return
        }
        let rate = status.rates.down + status.rates.up
        budget += min(16, log2(1 + rate / 1200)) * 0.2

        let delta = max(0, status.blocked - lastBlocked)
        lastBlocked = status.blocked
        for _ in 0..<min(delta, 6) {
            packets.append(LPPacket(kind: .blocked, start: Date().addingTimeInterval(.random(in: 0...0.2)), duration: 1.0))
        }

        let recent = status.recent
        let directCount = recent.filter { $0.kind == .direct }.count
        let proxyCount = recent.filter { $0.kind == .proxy }.count
        let directShare = (directCount + proxyCount) > 0
            ? Double(directCount) / Double(directCount + proxyCount) : 0.32
        while budget >= 1 {
            budget -= 1
            let kind: LPPacket.Kind = Double.random(in: 0...1) < directShare ? .direct : .proxy
            packets.append(LPPacket(kind: kind,
                                    start: Date().addingTimeInterval(.random(in: 0...0.15)),
                                    duration: .random(in: 1.25...1.8)))
        }
        if packets.count > 90 { packets.removeFirst(packets.count - 90) }
    }

    private func resolveProbe(_ text: String) -> LPProbe? {
        guard let site = SiteTarget(text) else { return nil }
        // 没在跑时用保存的配置预估：连接之前也能先看它会走哪条路。
        let match = engine.explain(host: site.host)
            ?? RuleEngine(profile: engine.profile).explain(ConnectionMeta(host: site.host, port: site.port))
        let policy = match.policy
        switch policy.lowercased() {
        case "direct":
            return LPProbe(host: site.host, policy: policy, target: .direct, node: nil)
        case "reject":
            return LPProbe(host: site.host, policy: policy, target: .blocked, node: nil)
        default:
            return LPProbe(host: site.host, policy: policy, target: .exit, node: names.contains(policy) ? policy : nil)
        }
    }

    /// 意图识别：一句话里先找「要办的事」，找不到再看是不是域名。
    private func resolveIntent(_ raw: String) -> LeapIntent? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let t = text.lowercased()
        if t.contains("全") && (t.contains("通") || t.contains("开")) || t.contains("all") { return .allPass }
        if t.contains("内网") || t.contains("公司") { return .company }
        if t.contains("家") || t.contains("nas") { return .home }
        if t.contains("广告") { return .adblock }
        if t.contains("agent") || t.contains("gemini") || t.contains("claude") || t.contains("dia")
            || t == "ai" || t.hasPrefix("ai ") || t.contains("ai加速") { return .agent }
        if t.contains("接管") || t.contains("外网") || t.contains("代理") || t.contains("连接") || t.contains("启动") { return .takeover }
        return SiteTarget(text).map { .url(raw: text, site: $0) }
    }

    private func pulse(_ place: LPPlace) {
        placePulse[place.rawValue] = Date()
        bumpEffect()
    }

    private func pulseBend() {
        placePulse["bend"] = Date()
        bumpEffect()
    }

    private func pulsePoint(_ key: String, _ g: LPMapGeometry) -> CGPoint? {
        if key == "bend" { return bendPoint(g, star: starPoint(g)) }
        return LPPlace(rawValue: key).map { g.point($0) }
    }

    /// 把一句话办成事实。办到的在图上荡涟漪，办不到的告诉你去哪补配置——绝不假装办到了。
    private func run(_ intent: LeapIntent, geometry g: LPMapGeometry) {
        switch intent {
        case .takeover:
            if connected { Task { await app.pauseNetwork() } } else { app.connectNetwork() }
        case .home:
            pulse(.home)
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
                app.showToast("还没绑定回家，先去把它连上", kind: .info)
                depart(.home, from: g.point(.home), in: g.size)
            }
        case .company:
            pulse(.company)
            if let active = app.company.active {
                app.showToast("公司内网已启用：\(active.name)", kind: .success)
            } else if let first = app.company.configuration.companies.first {
                do {
                    try app.company.activate(first.id, apply: { try engine.refreshHomeRouting() })
                    app.showToast("公司内网已启用：\(first.name)", kind: .success)
                } catch {
                    app.showToast("内网启用失败：\(error.localizedDescription)", kind: .error)
                }
            } else {
                app.showToast("还没有公司内网的配置，先去加一条", kind: .info)
                depart(.company, from: g.point(.company), in: g.size)
            }
        case .adblock:
            pulseBend()
            if engine.profile.adblock.enabled {
                app.showToast("广告清理开着呢（\(engine.adblockRuleCount) 条规则）", kind: .info)
            } else {
                engine.setAdBlockEnabled(true)
                app.showToast("广告清理已开启", kind: .success)
            }
        case .agent:
            // 海外 Agent 场景：Gemini / Claude Code / Dia 这类对网络苛刻的软件都吃这份分流。
            // 没绑配置会先弹绑定表单，绑过就直接切——底层是真实的场景切换，不是口号。
            app.switchScene(.agent)
            if !running { app.connectNetwork() }
        case .allPass:
            Task { await allPass(geometry: g) }
        case .url(let raw, let site):
            ask = ""
            // URL 优化：清参数 + 判线路 + 净化层判定，全部离线算出，不发任何请求。
            let match = engine.explain(host: site.host)
                ?? RuleEngine(profile: engine.profile).explain(ConnectionMeta(host: site.host, port: site.port))
            if let result = URLOptimizer.optimize(raw,
                    cleanParams: PurifyClassifier.shared.cleanParams(),
                    rulePolicy: match.policy,
                    purifyBlocked: engine.adblockVerdict(domain: site.host).blocked) {
                withAnimation(LPMotion.standard) { optimized = result }
                bumpEffect()
            } else {
                app.showToast("本地或内网地址不进优化器，它们不经过净化层", kind: .info)
            }
        }
    }

    /// 一键全通：外网接管、回家、公司内网、广告清理，一次办完，各自报告。
    /// 没配置的项如实说「缺什么」，不悄悄跳过。
    private func allPass(geometry g: LPMapGeometry) async {
        var done: [String] = []
        var missing: [String] = []
        if connected {
            done.append("外网已接管")
        } else {
            app.connectNetwork()
            done.append("外网接管中")
        }
        if app.home.saved != nil {
            pulse(.home)
            await app.home.reconnect()
            done.append(app.home.failed ? "回家失败" : "回家已连")
            if app.home.failed { missing.append("回家") }
        } else {
            missing.append("回家未绑定")
        }
        if app.company.active != nil {
            done.append("内网已启用")
        } else if let first = app.company.configuration.companies.first {
            pulse(.company)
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
            pulseBend()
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

    /// 命令栏的入口：一句话先当意图办，办不了再当域名问。URL 保留在框里——优化卡就钉在它上方。
    private func runText(_ raw: String, geometry g: LPMapGeometry) {
        guard let intent = resolveIntent(raw) else {
            app.showToast("请输入域名或一句话：全通、回家、内网、广告清理、Agent 加速", kind: .info)
            return
        }
        if case .url = intent {
            run(intent, geometry: g)
        } else {
            ask = ""
            run(intent, geometry: g)
        }
    }

    // MARK: 走过去

    private func depart(_ section: AppModel.Section, from point: CGPoint, in size: CGSize) {
        guard !reduceMotion else { app.go(to: section); return }
        withAnimation(LPMotion.emphasized) {
            departing = UnitPoint(x: point.x / max(size.width, 1), y: point.y / max(size.height, 1))
        }
        Task {
            try? await Task.sleep(for: .milliseconds(260))
            app.go(to: section)
        }
    }

    private func askWhy(_ text: String, geometry g: LPMapGeometry) {
        guard let target = SiteTarget(text) else {
            app.showToast("请输入域名或完整网址，例如 github.com", kind: .info)
            return
        }
        ask = ""
        app.routes.focus(RouteSubject(host: target.host, port: Int(target.port), source: .dashboard))
        // 镜头从探针的终点推近：去的正是它在图上的去向。
        if let probe {
            depart(.why, from: probePoint(probe, geometry: g, star: starPoint(g)), in: g.size)
        } else {
            app.go(to: .why)
        }
    }

    /// 点一颗星就是走这条路。只有能手动切的节点才点得动；其余的只报名字。
    private func pick(_ name: String) {
        guard running, name != starID, let group = selectable[name] else { return }
        Task {
            do {
                try await engine.menuBarSelect(group: group, member: name)
                await refreshExit()
            } catch {
                app.showToast(error.localizedDescription, kind: .error)
            }
        }
    }

    private func toggleTools() {
        LPMotion.run(LPMotion.spring) { toolsOpen.toggle() }
    }

    private func scanLAN() {
        if lanScanning {
            discovery.stop()
            lanScanning = false
            return
        }
        lanScanning = true
        // 结果从私有队列回来：回主线程再落到图上。
        discovery.start { list in
            Task { @MainActor in
                lanDevices = Array(list.prefix(8))
                lanScanning = false
            }
        }
    }

    // MARK: 出口

    /// 中央反应堆就是总开关：点它接管 / 暂停。页头的开关保留——那是习惯入口，这是场景里的那台机器。
    private func reactor(_ g: LPMapGeometry) -> some View {
        Button {
            if connected { Task { await app.pauseNetwork() } } else { app.connectNetwork() }
        } label: {
            Circle()
                .fill(Color.clear)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(app.networkBusy || engine.configurationBusy || engine.state == .starting)
        .position(g.center)
        .help(connected ? "暂停接管" : (running ? "接管网络" : "连接网络"))
        .accessibilityLabel(connected ? "暂停接管" : "接管网络")
    }

    private func starPoint(_ g: LPMapGeometry) -> CGPoint {
        starNode.map { g.point($0) } ?? g.point(90)
    }

    @ViewBuilder private func exitButtons(_ g: LPMapGeometry) -> some View {
        ForEach(worldNodes) { node in
            let point = g.point(node)
            let pickable = running && node.current == false && selectable[node.id] != nil
            Button { pick(node.id) } label: {
                Circle().fill(Color.clear).frame(width: 22, height: 22).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .position(point)
            .onHover { value in hoveredNode = value ? node.id : nil }
            .help(pickable ? "走 \(node.id)" : node.id)
            .accessibilityLabel(pickable ? "出口 \(node.id)，点此切换" : "出口 \(node.id)")
        }
    }

    /// 星的大字：出口名 + 地区与延迟。悬在当前 3D 出口星正上方。
    private func heroLabel(_ g: LPMapGeometry) -> some View {
        let node = starNode
        let star = starPoint(g)
        let clampedY = max(56, star.y - 42)
        let left = g.size.width < 920 ? (16 + g.railWidth + 118) : 132
        let x = min(max(star.x, left), max(left, g.size.width - 132))
        let title: String
        let detail: String
        if exitIsDirect {
            title = "直连出去"
            detail = "走代理的流量不经过任何出口"
        } else if case .failed = engine.state {
            title = node?.id ?? "没能启动"
            detail = status.issues.first?.text ?? engine.lastError ?? "启动失败。"
        } else if let node {
            title = node.id
            var parts = [node.region.title]
            if let group = status.exitGroup, !group.isEmpty { parts.append(group) }
            if let latency = latencies[node.id] { parts.append("\(latency) ms") }
            detail = parts.joined(separator: " · ")
        } else {
            title = "还没有出口"
            detail = names.isEmpty ? "导入一份配置，出口会落在 3D 星轨上" : "连上之后，每个请求走哪条路都从这里经过。"
        }
        return Button { depart(.profiles, from: star, in: g.size) } label: {
            VStack(spacing: 1) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(running && (node != nil || exitIsDirect) ? LP.text : LP.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(LP.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(width: 236)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LP.paper.opacity(0.92)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: x, y: clampedY)
        .help("当前出口 · 点开看线路与订阅")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前出口")
        .accessibilityValue(title)
    }

    // MARK: 四个地方

    private var stateText: String {
        if connected { return "已接管" }
        if running { return "运行中 · 未接管" }
        if case .failed = engine.state { return "没能启动" }
        return "尚未接管"
    }

    private var stateColor: Color {
        if case .failed = engine.state { return LP.danger }
        if connected { return LP.mint }
        if running { return LP.amber }
        return LP.textTertiary
    }

    private func centerLabel(_ g: LPMapGeometry) -> some View {
        HStack(spacing: 6) {
            StatusDot(color: stateColor, pulsing: connected, size: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text("这台 Mac")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LP.text)
                Text(stateText)
                    .font(.system(size: 10))
                    .foregroundStyle(LP.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .frame(width: 130, height: 34, alignment: .leading)
        .position(x: g.center.x + 14 + 65, y: g.center.y)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("这台 Mac，\(stateText)")
    }

    private var judgeTitle: String {
        if running { return activeScene?.title ?? "规则模式" }
        if case .failed = engine.state { return "没能启动" }
        return "尚未接管"
    }

    /// 判据环：环沿上贴着的名字就是「怎么判」的入口。
    private func judgeLabel(_ g: LPMapGeometry) -> some View {
        let anchor = g.project(g.judgeOrbit.point(degrees: 150)).point
        return Button { depart(.rules, from: anchor, in: g.size) } label: {
            VStack(alignment: .trailing, spacing: 1) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .semibold))
                    Text(judgeTitle)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text("\(engine.ruleCount) 条规则")
                    .font(.system(size: 10))
                    .foregroundStyle(LP.textTertiary)
            }
            .foregroundStyle(LP.text)
            .frame(width: 132, height: 34, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(LPHoverLabelStyle())
        .position(x: anchor.x - 74, y: anchor.y)
        .help("打开「怎么判」")
        .accessibilityLabel("判据，\(judgeTitle)，\(engine.ruleCount) 条规则，打开怎么判")
    }

    /// 弯：主路上的「改成什么」。星换了地方，弯跟着走。
    private func bendLabel(_ g: LPMapGeometry) -> some View {
        let bend = bendPoint(g, star: starPoint(g))
        // 名字写在弯的靠中心那一侧：那一半是空的。
        let onRight = bend.x < g.center.x
        let width: CGFloat = 132
        return Button { depart(.rewrite, from: bend, in: g.size) } label: {
            VStack(alignment: onRight ? .leading : .trailing, spacing: 1) {
                Text("改成什么")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(engine.profile.rewrites.count) 条重写 · 去广告 \(engine.adblockRuleCount) 条")
                    .font(.system(size: 10))
                    .foregroundStyle(LP.textTertiary)
                    .lineLimit(1)
            }
            .foregroundStyle(LP.text)
            .frame(width: width, height: 34, alignment: onRight ? .leading : .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(LPHoverLabelStyle())
        .position(x: onRight ? bend.x + 12 + width / 2 : bend.x - 12 - width / 2, y: bend.y)
        .help("打开「改成什么」")
        .accessibilityLabel("改路，\(engine.profile.rewrites.count) 条重写，去广告 \(engine.adblockRuleCount) 条，打开改成什么")
    }

    private func directLabel(_ g: LPMapGeometry) -> some View {
        Text("直连")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(LP.mint)
            .fixedSize()
            .position(x: g.direct.x + 16, y: g.direct.y)
            .allowsHitTesting(false)
    }

    // MARK: 3D 活跃卫星 + 边角浮舱
    //
    // 不再把未绑定的「回家 / 公司 / NAS / 书签 / 工具」硬塞在星图中央当二维占位圆：
    // 只有真正已启用 / 已绑定 / 正在扫描的通路才会化为 3D 卫星绕行核心；
    // 工具、书签与未配置入口收进右侧边角浮舱，把舞台全部还给 3D 星轨。

    @ViewBuilder private func activeSatellites(_ g: LPMapGeometry) -> some View {
        LPObservedActiveSatellites(company: app.company, home: app.home, g: g) { section, pt in
            depart(section, from: pt, in: g.size)
        }

        if lanScanning || !lanDevices.isEmpty {
            let proj = g.project(g.worldPoint(.lan))
            lanOrbit(proj.point)
            LPPlaceButton(place: .lan, tint: LP.mint, status: lanStatus, active: !lanDevices.isEmpty) {
                depart(.nas, from: proj.point, in: g.size)
            }
            .frame(width: 120)
            .scaleEffect(CGFloat(proj.scale), anchor: .center)
            .opacity(proj.fog)
            .position(x: proj.point.x, y: proj.point.y + 14)
            .onHover { value in LPMotion.run(LPMotion.quick) { lanHovering = value } }
            if lanHovering || lanScanning {
                scanChip(proj.point)
            }
        }
    }

    /// 右侧边角浮舱：工具、书签、融合/NAS 快捷入口与视角复位。
    /// 它们不再挤占中央 3D 舞台，但一步可达。
    private func dockBar(_ g: LPMapGeometry) -> some View {
        let origin = dockOrigin(g)
        return VStack(spacing: 6) {
            dockButton(icon: "wrench.and.screwdriver", label: "工具", active: toolsOpen,
                       help: "工具舱（服务器 / 抓包 / 排障 / 内核能力 / 设置）") {
                toggleTools()
            }
            dockButton(icon: "bookmark", label: bookmarks.items.isEmpty ? "书签" : "\(bookmarks.items.count)",
                       active: !bookmarks.items.isEmpty, help: "常用网站") {
                app.showBookmarks = true
            }
            dockButton(icon: "externaldrive.connected.to.line.below", label: lanScanning ? "扫描中" : "NAS",
                       active: lanScanning || !lanDevices.isEmpty, help: "扫描局域网 NAS（双击进入 NAS 页）") {
                if lanDevices.isEmpty && !lanScanning { scanLAN() } else { depart(.nas, from: origin, in: g.size) }
            }
            dockButton(icon: "arrow.triangle.merge", label: "融合",
                       active: app.company.active != nil || app.home.saved != nil, help: "融合星球（公司内网 / 回家 / NAS）") {
                depart(.fuse, from: origin, in: g.size)
            }
            if abs(dragYaw) > 0.02 || abs(dragPitch) > 0.02 {
                dockButton(icon: "view.3d", label: "复位", active: true, help: "重置 3D 视角（也可双击空白处）") {
                    LPMotion.run(LPMotion.spring) { dragYaw = 0; dragPitch = 0 }
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LP.sheet.opacity(0.86)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(LP.line, lineWidth: 1))
        .position(origin)
    }

    private func dockOrigin(_ g: LPMapGeometry) -> CGPoint {
        CGPoint(x: g.size.width - 38, y: g.size.height * 0.46)
    }

    private func dockButton(icon: String, label: String, active: Bool, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(active ? LP.accent : LP.textSecondary)
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(active ? LP.text : LP.textTertiary)
                    .lineLimit(1)
            }
            .frame(width: 42, height: 38)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? LP.accent.opacity(0.10) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var lanStatus: String {
        if lanScanning { return "扫描中…" }
        if !lanDevices.isEmpty { return "\(lanDevices.count) 台设备" }
        return "看设备"
    }

    /// 扫到的设备贴在局域网这一站的旁边，各占轨道上的一个位置；名字在悬停提示里，清单在 NAS 页。
    @ViewBuilder private func lanOrbit(_ point: CGPoint) -> some View {
        ForEach(Array(lanDevices.prefix(8).enumerated()), id: \.element.id) { index, device in
            let radians = (Double(index) * 45 - 90) * Double.pi / 180
            Circle()
                .fill(LP.mint)
                .frame(width: 5, height: 5)
                .overlay(Circle().strokeBorder(LP.paper, lineWidth: 1.5).frame(width: 8, height: 8))
                .position(x: point.x + CGFloat(cos(radians)) * 25, y: point.y + CGFloat(sin(radians)) * 25)
                .help("\(device.name) · \(device.host)")
                .accessibilityLabel("局域网设备 \(device.name)")
        }
    }

    private func scanChip(_ point: CGPoint) -> some View {
        Button { scanLAN() } label: {
            Text(lanScanning ? "停止" : "扫描")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(LP.text)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(LP.sheet))
                .overlay(Capsule().strokeBorder(LP.lineStrong, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .position(x: point.x, y: point.y - 36)
        .help("在局域网里找 NAS")
        .accessibilityLabel(lanScanning ? "停止扫描局域网" : "扫描局域网里的 NAS")
    }

    // MARK: 工具

    private struct ToolItem {
        let title: String
        let icon: String
        let action: () -> Void
    }

    private func toolItems(_ g: LPMapGeometry) -> [ToolItem] {
        [
            ToolItem(title: "连接服务器", icon: "terminal") { depart(.ssh, from: g.point(.tools), in: g.size) },
            ToolItem(title: "分享与调试", icon: "link") { depart(.tools, from: g.point(.tools), in: g.size) },
            ToolItem(title: "抓包", icon: "waveform.path.ecg") { depart(.capture, from: g.point(.tools), in: g.size) },
            ToolItem(title: "排障", icon: "stethoscope") { depart(.diagnostics, from: g.point(.tools), in: g.size) },
            ToolItem(title: "App 分流", icon: "brain") { depart(.learn, from: g.point(.tools), in: g.size) },
            ToolItem(title: "内核能力", icon: "cpu") { app.showCapabilities = true },
            ToolItem(title: "复制终端代理", icon: "doc.on.clipboard") { copyTerminalProxy() },
            ToolItem(title: engine.state == .running ? "停止本地服务" : "启动本地服务", icon: "power") { app.toggle() },
            ToolItem(title: "设置", icon: "gearshape") { depart(.settings, from: g.point(.tools), in: g.size) },
            ToolItem(title: "导入配置", icon: "square.and.arrow.down") { app.beginImport() },
        ]
    }

    /// 老总览的一键：把本机混合端口的代理环境变量放进剪贴板。
    private func copyTerminalProxy() {
        let port = engine.profile.general.mixedPort
        LPClipboard.copy("export http_proxy=http://127.0.0.1:\(port) https_proxy=http://127.0.0.1:\(port) all_proxy=socks5h://127.0.0.1:\(port) no_proxy=localhost,127.0.0.1,::1")
        app.showToast(running ? "已复制终端代理环境命令" : "已复制；使用前请先启动网络服务", kind: .info)
    }

    /// 工具的卫星：从右侧浮舱向左展开一列，不再跑到屏幕外面去。
    private func toolSatellites(_ g: LPMapGeometry) -> some View {
        let origin = dockOrigin(g)
        let items = toolItems(g)
        let width: CGFloat = 122
        return ForEach(Array(items.enumerated()), id: \.offset) { index, item in
            let y = origin.y + (Double(index) - Double(items.count - 1) / 2) * 28
            toolChip(item, iconOnly: false)
                .frame(width: width, height: 26, alignment: .trailing)
                .position(x: origin.x - 36 - width / 2, y: y)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }

    private func toolChip(_ item: ToolItem, iconOnly: Bool) -> some View {
        Button(action: item.action) {
            LPHoverChip(icon: item.icon, title: item.title, iconOnly: iconOnly)
        }
        .buttonStyle(.plain)
        .help(item.title)
        .accessibilityLabel(item.title)
    }

    // MARK: 场景导轨

    /// 场景导轨：六段模式选择浮在空间里，没有表单框、没有说明行——选中态自己会说话。
    private func sceneRail(_ g: LPMapGeometry) -> some View {
        let all = Array(NetworkScene.allCases)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 0) {
                ForEach(Array(all.enumerated()), id: \.offset) { offset, scene in
                    sceneSegment(scene)
                    if offset < all.count - 1,
                       activeScene != scene, offset + 1 < all.count, activeScene != all[offset + 1] {
                        Rectangle().fill(LP.line).frame(width: 1, height: 16)
                    }
                }
            }
            // 切场景时，实心墨底从一段滑到另一段。
            .lpAnimation(LPMotion.spring, value: activeScene)
        }
        .frame(width: g.railWidth, alignment: .leading)
        .position(x: 16 + g.railWidth / 2, y: 20)
    }

    private func sceneSegment(_ scene: NetworkScene) -> some View {
        let active = activeScene == scene
        let bound = scenes.profileID(for: scene) != nil
        let boundName = scenes.profileID(for: scene).flatMap { id in
            app.engine.profiles.first(where: { $0.id == id })?.name
        }
        return Button { app.switchScene(scene) } label: {
            HStack(spacing: 6) {
                Circle()
                    .strokeBorder(active ? LP.accentOnInk : LP.textTertiary.opacity(0.7), lineWidth: 1)
                    .background(Circle().fill(active ? LP.accentOnInk : (bound ? LP.text.opacity(0.6) : Color.clear)))
                    .frame(width: 7, height: 7)
                Text(scene.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(active ? LP.onInk : (bound ? LP.text : LP.textSecondary))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(height: 36)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(LP.ink)
                        .matchedGeometryEffect(id: "scene-active", in: sceneNS)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(app.networkBusy)
        .help(boundName.map { "\(scene.detail)\n绑定：\($0)" } ?? "\(scene.detail)\n还没绑定配置，点了先选一份")
        .accessibilityLabel("\(scene.title)，\(bound ? "切换场景" : "未绑定方案")")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: 最近决策

    private func decisionColor(_ kind: ResidentFlowKind) -> Color {
        switch kind {
        case .blocked: return LP.danger
        case .direct: return LP.mint
        case .proxy: return LP.accent
        case .other: return LP.textTertiary
        }
    }

    @ViewBuilder private func recentDecisions(_ g: LPMapGeometry) -> some View {
        let recent = status.recent.prefix(3)
        if running, !recent.isEmpty, g.size.width >= 900 {
            VStack(alignment: .trailing, spacing: 3) {
                LPLabel("最近决策")
                ForEach(Array(recent)) { flow in
                    Button {
                        askWhy(flow.host, geometry: g)
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(decisionColor(flow.kind))
                                .frame(width: 6, height: 6)
                            Text(flow.host)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(LP.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(flow.label)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(decisionColor(flow.kind))
                                .lineLimit(1)
                        }
                        .frame(height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("带着 \(flow.host) 去「为什么」看它为什么这样走")
                    .accessibilityLabel("\(flow.host)，\(flow.label)，去为什么页查看")
                }
            }
            .frame(width: 300, height: 76, alignment: .topTrailing)
            .position(x: g.size.width - 16 - 150, y: 12 + 38)
        }
    }

    // MARK: 问路

    /// 探针的牌子钉在哪：写在终点旁边，去向直接点名了一颗星时跟着那颗星走。
    private func probeAnchor(_ probe: LPProbe, _ g: LPMapGeometry) -> (destination: String, color: Color, point: CGPoint) {
        let star = starPoint(g)
        let end = probePoint(probe, geometry: g, star: star)
        switch probe.target {
        case .direct:
            // 下闸右侧、贴着直连的路：挂在直连星底下会压到旁边的「常用网站」。
            return ("直连", LP.mint, CGPoint(x: g.gateBottom.x + 16 + 110, y: g.gateBottom.y + 18))
        case .blocked:
            return ("拦截", LP.danger, CGPoint(x: end.x + 16 + 110, y: end.y - 18))
        case .exit:
            let node = probe.node.flatMap { name in worldNodes.first { $0.id == name } } ?? starNode
            // 牌子挂在星的里侧：外侧近处是星自己的大字。
            let ring = node?.region == .other ? g.otherRing : (node?.radius ?? 1)
            let inward = g.point(node?.angle ?? 90, max(0.3, ring - 34 / g.radius))
            return (probe.node ?? starNode?.id ?? probe.policy, LP.accent,
                    CGPoint(x: node?.region == .other ? star.x : inward.x, y: inward.y))
        }
    }

    /// 探针的牌子：域名 → 去向。
    @ViewBuilder private func probeTag(_ g: LPMapGeometry) -> some View {
        if let probe {
            let anchor = probeAnchor(probe, g)
            HStack(spacing: 6) {
                Circle().fill(anchor.color).frame(width: 6, height: 6)
                Text(probe.host)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 190, alignment: .leading)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .bold))
                Text(anchor.destination)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 120, alignment: .leading)
            }
            .fixedSize()
            .foregroundStyle(LP.onInk)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(LP.ink))
            .position(anchor.point)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(probe.host) 走 \(anchor.destination)")
        }
    }

    /// 底部指挥台：四枚「一点办到」的跨越 chips + 命令栏。一句话先当意图办，办不了再当域名问。
    /// URL 优化卡：一条链接进来，给出清干净的地址、去掉的参数、建议线路与净化层判定。
    /// 全部离线算出——「现有 URL 的优化」不靠联网，靠净化包与本机规则。
    @ViewBuilder private func optimizerCard(_ g: LPMapGeometry) -> some View {
        if let result = optimized {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(LP.accent)
                    Text("URL 优化")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(LP.text)
                    Spacer()
                    Button {
                        withAnimation(LPMotion.quick) { optimized = nil }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(LP.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭优化结果")
                }
                HStack(spacing: 8) {
                    Text(result.cleaned)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(LP.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        LPClipboard.copy(result.cleaned)
                        app.showToast("已复制优化后的链接", kind: .success)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LP.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("复制优化后的链接")
                    Button {
                        if let url = URL(string: result.cleaned) { NSWorkspace.shared.open(url) }
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LP.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("用优化后的链接打开")
                }
                HStack(spacing: 8) {
                    optimizerChip("去除参数 \(result.removed.count)",
                                  tint: result.removed.isEmpty ? LP.textTertiary : LP.accent)
                    optimizerChip(result.route, tint: result.purifyBlocked ? LP.danger : LP.mint)
                    Button {
                        app.routes.focus(RouteSubject(host: result.host, port: 443, source: .dashboard))
                        depart(.why, from: starPoint(g), in: g.size)
                    } label: {
                        Text("去为什么")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LP.accent)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
            .padding(12)
            .frame(width: 520)
            .background(RoundedRectangle(cornerRadius: LPRadius.panel, style: .continuous).fill(LP.sheet.opacity(0.97)))
            .overlay(RoundedRectangle(cornerRadius: LPRadius.panel, style: .continuous).strokeBorder(LP.lineStrong, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
            .position(x: g.size.width / 2, y: g.size.height - 126)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("URL 优化：\(result.cleaned)，\(result.route)，去除 \(result.removed.count) 个参数")
        }
    }

    private func optimizerChip(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(Capsule().fill(tint.opacity(0.10)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 1))
    }

    private func askBar(_ g: LPMapGeometry) -> some View {
        VStack(spacing: 8) {
            leapChips(g)
            LPAskField(text: $ask, placeholder: "一句话办到，或输入域名看它走哪", focus: $askFocused) { text in
                runText(text, geometry: g)
            }
            .frame(width: min(420, g.size.width - 2 * (factsWidth(g) + 12)))
        }
        .position(x: g.size.width / 2, y: g.size.height - 50)
    }

    private func leapChips(_ g: LPMapGeometry) -> some View {
        HStack(spacing: 8) {
            leapChip("一键全通", icon: "bolt.fill") { run(.allPass, geometry: g) }
            leapChip("回家", icon: "house") { run(.home, geometry: g) }
            leapChip("广告清理", icon: "hand.raised") { run(.adblock, geometry: g) }
            leapChip("Agent 加速", icon: "sparkles") { run(.agent, geometry: g) }
        }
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

    // MARK: 角上的事实与主操作

    private func rate(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(LP.accent)
            Text(text)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(LP.text)
                .monospacedDigit()
        }
    }

    /// 左下角：实时的上下行与拦截数，下面一行是接管范围。这是图上唯一「此刻」的事实。
    @ViewBuilder private func cornerFacts(_ g: LPMapGeometry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if running {
                HStack(spacing: 12) {
                    rate("arrow.down", status.rates.downText)
                    rate("arrow.up", status.rates.upText)
                    if g.size.width >= 860 {
                        Text(status.inspected > 0
                             ? "大气层过滤 \(status.filteredRateText)（\(status.blocked)/\(status.inspected)）"
                             : "拦截 \(status.blocked)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(LP.textTertiary)
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: status.coverage.isCoveringTraffic ? "checkmark.shield" : "exclamationmark.shield")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(status.coverage.isCoveringTraffic ? LP.mint : LP.accent)
                if windowWidth >= 1100 {
                    Text(status.coverage.declaration)
                        .font(.system(size: 11))
                        .foregroundStyle(LP.textTertiary)
                        .lineLimit(1)
                }
            }
            .help(status.coverage.declaration)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.coverage.declaration)
        }
        .frame(width: factsWidth(g), height: running ? 40 : 18, alignment: .bottomLeading)
        .position(x: 16 + factsWidth(g) / 2, y: g.size.height - 14 - (running ? 20 : 9))
    }

    /// 窄窗口里这一栏只放得下速率一行。
    private func factsWidth(_ g: LPMapGeometry) -> CGFloat { g.size.width < 860 ? 176 : 250 }

    /// 右下角的主操作。窄窗口里省掉「导入配置」——侧栏和工具卫星里都有它。
    @ViewBuilder private func actions(_ g: LPMapGeometry) -> some View {
        let compact = g.size.width < 860
        HStack(spacing: 8) {
            if !connected, !compact {
                Button("导入配置") { app.beginImport() }
                    .buttonStyle(LPGhostButtonStyle())
            }
            if connected {
                Button("暂停接管") { Task { await app.pauseNetwork() } }
                    .buttonStyle(LPGhostButtonStyle())
            } else {
                Button(app.networkBusy ? "准备中…" : (running ? "接管网络" : "连接网络")) { app.connectNetwork() }
                    .buttonStyle(LPPrimaryButtonStyle())
                    .disabled(app.networkBusy || engine.configurationBusy || engine.state == .starting)
            }
        }
        .frame(width: compact ? 104 : 250, height: 28, alignment: .trailing)
        .position(x: g.size.width - 16 - (compact ? 52 : 125), y: g.size.height - 30)
    }
}

// MARK: - 小件

/// 一个地方：一颗小行星——球体质感、大气辉光、图标住在球心。
/// 状态写在球下方：亮了就是这路通着。
private struct LPPlaceButton: View {
    let place: LPPlace
    let tint: Color
    let status: String
    let active: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(RadialGradient(
                            gradient: Gradient(colors: [tint.opacity(hovering || active ? 0.32 : 0.15),
                                                        tint.opacity(0.05), .clear]),
                            center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: 44))
                        .frame(width: 50, height: 50)
                    Circle()
                        .strokeBorder(hovering ? LP.accent : tint.opacity(hovering ? 0.8 : 0.45), lineWidth: 1.3)
                        .frame(width: 36, height: 36)
                    Image(systemName: place.icon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(hovering ? LP.accent : (active ? tint : LP.text))
                }
                .frame(width: 50, height: 50)
                Text(place.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LP.text)
                    .lineLimit(1)
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(active ? tint : LP.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .scaleEffect(hovering ? 1.08 : 1)
        .lpAnimation(LPMotion.quick, value: hovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(place.title)，\(status)")
    }
}

/// 订阅公司内网与回家两个可观察对象：只有真实启用 / 绑定时，才在 3D 近地轨道浮现卫星，
/// 未绑定时零占位，且状态变化立刻触发出现 / 消失而不拖累整张画布重绘。
private struct LPObservedActiveSatellites: View {
    @ObservedObject var company: CompanyAccess
    @ObservedObject var home: HomeConnections
    let g: LPMapGeometry
    let onDepart: (AppModel.Section, CGPoint) -> Void

    var body: some View {
        if let activeCompany = company.active {
            let proj = g.project(g.worldPoint(.company))
            LPPlaceButton(place: .company, tint: LP.amber, status: activeCompany.name, active: true) {
                onDepart(.company, proj.point)
            }
            .frame(width: 120)
            .scaleEffect(CGFloat(proj.scale), anchor: .center)
            .opacity(proj.fog)
            .position(x: proj.point.x, y: proj.point.y + 14)
        }

        if let savedHome = home.saved {
            let proj = g.project(g.worldPoint(.home))
            LPPlaceButton(place: .home, tint: LP.mint, status: savedHome.peerName, active: true) {
                onDepart(.home, proj.point)
            }
            .frame(width: 120)
            .scaleEffect(CGFloat(proj.scale), anchor: .center)
            .opacity(proj.fog)
            .position(x: proj.point.x, y: proj.point.y + 14)
        }
    }
}

/// 图上的一处名字：平时是墨色，悬停转朱红。
private struct LPHoverLabelStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LPHoverLabel(configuration: configuration)
    }

    private struct LPHoverLabel: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering || configuration.isPressed ? LP.accent : LP.text)
                .onHover { value in LPMotion.run(LPMotion.quick) { hovering = value } }
                .scaleEffect(hovering ? 1.04 : 1)
                .contentShape(Rectangle())
        }
    }
}

private struct LPHoverChip: View {
    let icon: String
    let title: String
    let iconOnly: Bool

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            if !iconOnly {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .foregroundStyle(hovering ? LP.accent : LP.text)
        .padding(.horizontal, iconOnly ? 0 : 9)
        .frame(minWidth: 24, minHeight: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LP.sheet))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(hovering ? LP.accent : LP.lineStrong, lineWidth: 1))
        .contentShape(Rectangle())
        .scaleEffect(hovering ? 1.05 : 1)
        .onHover { value in LPMotion.run(LPMotion.quick) { hovering = value } }
    }
}
