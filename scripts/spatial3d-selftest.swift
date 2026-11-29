import Foundation
import CoreGraphics

// 3D 空间引擎纯逻辑自测。跑法：
//   swiftc -O Sources/LeapinApp/Design/Spatial3D.swift scripts/spatial3d-selftest.swift \
//     -o /tmp/spatial3d_selftest && /tmp/spatial3d_selftest

@main
struct Spatial3DSelfTest {
    static var pass = 0
    static var failures: [String] = []

    static func check(_ name: String, _ cond: Bool, _ note: String = "") {
        if cond { pass += 1 } else { failures.append(note.isEmpty ? name : "\(name) — \(note)") }
    }

    static func main() {
        let cam = Camera3D(center: CGPoint(x: 600, y: 400), focal: 700, distance: 760, yaw: 0, pitch: 0.42)

        // 原点落在屏幕中心
        let origin = cam.project(.zero)
        check("原点投影居中", abs(origin.point.x - 600) < 0.01 && abs(origin.point.y - 400) < 0.01)

        // 近大远小：+Z 比 -Z 缩放更大、雾化更低（更清晰）
        let near = cam.project(Vec3(0, 0, 200))
        let far = cam.project(Vec3(0, 0, -200))
        check("近处比远处大", near.scale > far.scale, "near=\(near.scale) far=\(far.scale)")
        check("近处比远处更清晰", near.fog > far.fog, "near=\(near.fog) far=\(far.fog)")
        check("近处深度为正", near.depth > far.depth)

        // 俯视角度下，轨道上 90°（远处 -Z）屏幕 Y 更靠上，270°（近处 +Z）屏幕 Y 更靠下
        let orbit = Orbit3D(radius: 240, tiltX: 0.14, tiltZ: -0.05, yOffset: 16)
        let topP = cam.project(orbit.point(degrees: 90))
        let botP = cam.project(orbit.point(degrees: 270))
        check("90° 在上方，270° 在下方", topP.point.y < botP.point.y, "topY=\(topP.point.y) botY=\(botP.point.y)")
        check("270° 在核心前方，90° 在核心后方", botP.depth > 0 && topP.depth < 0)

        // 偏航旋转让空间真正转向
        let rotatedCam = Camera3D(center: CGPoint(x: 600, y: 400), focal: 700, distance: 760, yaw: 0.5, pitch: 0.42)
        let shifted = rotatedCam.project(Vec3(0, 0, -200))
        check("偏航改变屏幕 X", abs(shifted.point.x - far.point.x) > 40)

        // 黄金螺旋球面分布保持等半径
        let pts = (0..<60).map { Spatial3D.fibonacciPoint(index: $0, total: 60, radius: 300) }
        check("球壳星尘半径一致", pts.allSatisfy { abs($0.length - 300) < 0.001 })

        for line in failures { print("FAIL \(line)") }
        print("SPATIAL3D \(failures.isEmpty ? "PASS" : "FAIL") \(pass)/\(pass + failures.count)")
        if !failures.isEmpty { exit(1) }
    }
}
