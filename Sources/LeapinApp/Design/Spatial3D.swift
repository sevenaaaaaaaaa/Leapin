import Foundation
import CoreGraphics

// MARK: - 真 3D 空间投影引擎（不 import SwiftUI，命令行可直接单测）
//
// 告别二维椭圆压扁：所有星球、轨道、出口节点与数据包都活在右手 3D 坐标系里
// （+X 向右，+Y 向上，+Z 朝向观察者）。经过 yaw/pitch 相机旋转与透视投影
// `focal / (distance - z)` 落到屏幕，带真实 Z 深度排序、前后遮挡与大气雾化。

public struct Vec3: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double

    public static let zero = Vec3(0, 0, 0)

    public init(_ x: Double, _ y: Double, _ z: Double) {
        self.x = x; self.y = y; self.z = z
    }

    public static func + (lhs: Vec3, rhs: Vec3) -> Vec3 {
        Vec3(lhs.x + rhs.x, lhs.y + rhs.y, lhs.z + rhs.z)
    }

    public static func - (lhs: Vec3, rhs: Vec3) -> Vec3 {
        Vec3(lhs.x - rhs.x, lhs.y - rhs.y, lhs.z - rhs.z)
    }

    public static func * (lhs: Vec3, rhs: Double) -> Vec3 {
        Vec3(lhs.x * rhs, lhs.y * rhs, lhs.z * rhs)
    }

    public var length: Double {
        (x * x + y * y + z * z).squareRoot()
    }

    public static func lerp(_ a: Vec3, _ b: Vec3, _ t: Double) -> Vec3 {
        Vec3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)
    }

    public static func quad(_ a: Vec3, _ c: Vec3, _ b: Vec3, _ t: Double) -> Vec3 {
        let mt = 1 - t
        return Vec3(
            mt * mt * a.x + 2 * mt * t * c.x + t * t * b.x,
            mt * mt * a.y + 2 * mt * t * c.y + t * t * b.y,
            mt * mt * a.z + 2 * mt * t * c.z + t * t * b.z)
    }

    /// 绕 Y 轴偏航旋转（弧度）。
    public func rotatedY(_ radians: Double) -> Vec3 {
        let c = cos(radians), s = sin(radians)
        return Vec3(x * c + z * s, y, -x * s + z * c)
    }

    /// 绕 X 轴俯仰旋转（弧度）：正值让前方下压、形成俯瞰深空感。
    public func rotatedX(_ radians: Double) -> Vec3 {
        let c = cos(radians), s = sin(radians)
        return Vec3(x, y * c - z * s, y * s + z * c)
    }

    /// 绕 Z 轴翻滚旋转（弧度）。
    public func rotatedZ(_ radians: Double) -> Vec3 {
        let c = cos(radians), s = sin(radians)
        return Vec3(x * c - y * s, x * s + y * c, z)
    }
}

/// 投影后的屏幕落点与深度信息。
public struct Projected3D: Equatable, Sendable {
    public let point: CGPoint
    /// 透视缩放比（近大远小，原点处为 focal / distance）。
    public let scale: Double
    /// 旋转后的 Z 深度（> 0 在核心前方，< 0 在核心后方）。
    public let depth: Double
    /// 大气深度透明度系数（0.35…1.0，远处微雾化、近处清晰）。
    public let fog: Double
}

/// 透视相机：负责把 3D 坐标投射到画布，并给出真实的近大远小与深度雾化。
public struct Camera3D: Equatable, Sendable {
    public var center: CGPoint
    public var focal: Double
    public var distance: Double
    /// 偏航角（弧度），拖拽左右旋转视角。
    public var yaw: Double
    /// 俯仰角（弧度），正值为俯视轨道平面。
    public var pitch: Double

    public init(center: CGPoint, focal: Double, distance: Double, yaw: Double = 0, pitch: Double = 0.42) {
        self.center = center
        self.focal = focal
        self.distance = distance
        self.yaw = yaw
        self.pitch = pitch
    }

    public func transform(_ world: Vec3) -> Vec3 {
        world.rotatedY(yaw).rotatedX(pitch)
    }

    public func project(_ world: Vec3) -> Projected3D {
        let local = transform(world)
        let denom = max(120, distance - local.z)
        let scale = focal / denom
        let screen = CGPoint(x: center.x + local.x * scale,
                             y: center.y - local.y * scale)
        // depth ∈ [-360, +360] 映射到 fog ∈ [0.38, 1.0]
        let normalized = min(1, max(0, (local.z + distance * 0.45) / (distance * 0.9)))
        let fog = 0.38 + 0.62 * normalized
        return Projected3D(point: screen, scale: scale, depth: local.z, fog: fog)
    }
}

/// 3D 空间里的一条真实倾斜轨道：先在 XZ 平面画圆，再按倾角 tiltX/tiltZ 倾斜并可沿 Y 轴抬升。
public struct Orbit3D: Equatable, Sendable {
    public var radius: Double
    public var tiltX: Double
    public var tiltZ: Double
    public var yOffset: Double

    public init(radius: Double, tiltX: Double = 0, tiltZ: Double = 0, yOffset: Double = 0) {
        self.radius = radius
        self.tiltX = tiltX
        self.tiltZ = tiltZ
        self.yOffset = yOffset
    }

    /// 轨道上某角度（度）的 3D 坐标。
    /// 角度 90° 放在最远端 (-Z) 或最高处，0° 在右侧 (+X)，180° 在左侧 (-X)，270° 在近端 (+Z)。
    public func point(degrees: Double) -> Vec3 {
        let rad = degrees * .pi / 180
        // 让 90° 落在后上方（-Z）、270° 落在前下方（+Z），与俯视角自然契合。
        let flat = Vec3(radius * cos(rad), 0, -radius * sin(rad))
        let tilted = flat.rotatedX(tiltX).rotatedZ(tiltZ)
        return Vec3(tilted.x, tilted.y + yOffset, tilted.z)
    }

    /// 采样整条轨道的 3D 点序列，方便按深度拆成「后半段（被球遮挡）」和「前半段（在球前方）」。
    public func sample(steps: Int = 96, startDegrees: Double = 0, endDegrees: Double = 360) -> [Vec3] {
        guard steps > 0 else { return [] }
        return (0...steps).map { i in
            let t = Double(i) / Double(steps)
            return point(degrees: startDegrees + (endDegrees - startDegrees) * t)
        }
    }
}

/// 3D 球面上的星辰/经纬点生成工具：把平面节点或星尘放进三维球壳。
public enum Spatial3D {
    /// 黄金螺旋球面分布（Fibonacci sphere），用于三维深空星尘与大气层颗粒。
    public static func fibonacciPoint(index: Int, total: Int, radius: Double) -> Vec3 {
        guard total > 1 else { return Vec3(0, 0, radius) }
        let goldenAngle = Double.pi * (3 - 5.0.squareRoot())
        let y = 1 - (Double(index) / Double(total - 1)) * 2
        let r = max(0, 1 - y * y).squareRoot()
        let theta = goldenAngle * Double(index)
        return Vec3(cos(theta) * r * radius, y * radius, sin(theta) * r * radius)
    }
}
