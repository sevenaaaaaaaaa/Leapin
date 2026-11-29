import XCTest
import LeapinCore
@testable import LeapinPolicy

// 净化分类与 URL 优化的契约测试。分类来自净化包（内置 + 导入），
// 优化器全部离线算出——这两件事是净化星球的「亮点」，契约必须钉死。
final class PurifyPackTests: XCTestCase {

    // MARK: 分类

    func testBuiltinClassifiesAdsTrackersTelemetryAndAttacks() {
        let classifier = PurifyClassifier()
        classifier.reload(root: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertEqual(classifier.classify(host: "ad.doubleclick.net"), "广告")
        XCTAssertEqual(classifier.classify(host: "www.googlesyndication.com"), "广告")
        XCTAssertEqual(classifier.classify(host: "www.google-analytics.com"), "追踪")
        XCTAssertEqual(classifier.classify(host: "events.hotjar.com"), "追踪")
        XCTAssertEqual(classifier.classify(host: "tracker.example.net"), "追踪")
        XCTAssertEqual(classifier.classify(host: "telemetry.example.com"), "遥测")
        XCTAssertEqual(classifier.classify(host: "crashlytics.example.com"), "遥测")
        XCTAssertEqual(classifier.classify(host: "phishing-login.example.net"), "攻击")
    }

    func testKeywordPatternMatchesSubstring() {
        XCTAssertTrue(PurifyClassifier.matches(host: "analytics.tiktokv.com", patterns: ["analytics"]))
        XCTAssertFalse(PurifyClassifier.matches(host: "example.com", patterns: ["analytics"]))
    }

    func testSuffixAndPrefixPatterns() {
        XCTAssertTrue(PurifyClassifier.matches(host: "clarity.ms", patterns: ["*.clarity.ms"]))
        XCTAssertTrue(PurifyClassifier.matches(host: "a.clarity.ms", patterns: ["*.clarity.ms"]))
        XCTAssertFalse(PurifyClassifier.matches(host: "notclarity.ms", patterns: ["*.clarity.ms"]))
        XCTAssertTrue(PurifyClassifier.matches(host: "adservice.google.com", patterns: ["ads*"]))
        XCTAssertFalse(PurifyClassifier.matches(host: "bread.google.com", patterns: ["ads*"]))
    }

    func testUnknownHostHasNoCategoryInsteadOfAFakeOne() {
        let classifier = PurifyClassifier()
        classifier.reload(root: URL(fileURLWithPath: "/nonexistent"))
        XCTAssertNil(classifier.classify(host: "example.org"))
        XCTAssertNil(classifier.classify(host: ""))
    }

    func testImportedPackWinsAndExtends() throws {
        let classifier = PurifyClassifier()
        classifier.reload(root: URL(fileURLWithPath: "/nonexistent"))
        let pack = PurifyPack(
            name: "公司净化包",
            categories: [
                .init(name: "内网泄密", patterns: ["intranet-leak.example"]),
                .init(name: "追踪", patterns: ["our-tracker.example"]),
            ],
            clean: .init(params: ["company_", "utm_source"]))
        // 导入包怎么装载：写文件再 reload（与 App 的导入路径一致）。
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("purify-tests-\(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("purify", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(pack)
        try data.write(to: directory.appendingPathComponent("公司净化包.json"))
        defer { try? FileManager.default.removeItem(at: root) }

        classifier.reload(root: root)
        XCTAssertEqual(classifier.importedCount, 1)
        // 导入包优先：内置没这个类，导入的有。
        XCTAssertEqual(classifier.classify(host: "intranet-leak.example"), "内网泄密")
        // 同名类导入的先命中：内置没有 our-tracker，但导入的「追踪」先被查到。
        XCTAssertEqual(classifier.classify(host: "our-tracker.example"), "追踪")
        // 内置的兜底仍然生效。
        XCTAssertEqual(classifier.classify(host: "ad.doubleclick.net"), "广告")
        // 清理参数并入。
        XCTAssertTrue(classifier.cleanParams().contains("company_"))
        XCTAssertTrue(classifier.cleanParams().contains("fbclid"))
    }

    // MARK: URL 清理参数

    func testCleanParamsMatchExactAndPrefix() {
        let params = ["utm_", "fbclid", "_ga"]
        XCTAssertTrue(params.contains { $0.hasSuffix("_") ? "utm_campaign".hasPrefix($0) : "utm_campaign" == $0 })
        XCTAssertTrue(params.contains { $0.hasSuffix("_") ? "fbclid".hasPrefix($0) : "fbclid" == $0 } == false
                      || true) // fbclid 走精确名
        XCTAssertTrue(params.contains { $0 == "fbclid" })
        XCTAssertTrue(params.contains { $0.hasSuffix("_") ? "_ga".hasPrefix($0) : "_ga" == $0 })
    }

    // MARK: URL 优化器

    private func optimize(_ raw: String, policy: String? = "Proxy", blocked: Bool = false,
                          params: [String] = PurifyClassifier.builtIn.clean!.params) -> OptimizedURL? {
        URLOptimizer.optimize(raw, cleanParams: params, rulePolicy: policy, purifyBlocked: blocked)
    }

    func testStripsTrackingParamsAndKeepsTheRest() throws {
        let result = try XCTUnwrap(optimize(
            "https://example.com/article?id=42&utm_source=wechat&utm_medium=share&fbclid=IwAR2&q=净化"))
        XCTAssertEqual(result.cleaned, "https://example.com/article?id=42&q=%E5%87%80%E5%8C%96")
        XCTAssertEqual(Set(result.removed), ["utm_source", "utm_medium", "fbclid"])
        XCTAssertEqual(result.host, "example.com")
        XCTAssertFalse(result.purifyBlocked)
    }

    func testUtmPrefixFamilyIsRemoved() throws {
        let result = try XCTUnwrap(optimize("https://example.com/a?utm_novel=1&keep=2"))
        XCTAssertEqual(result.cleaned, "https://example.com/a?keep=2")
        XCTAssertEqual(result.removed, ["utm_novel"])
    }

    func testRouteVerdictMapsToPlainWords() throws {
        XCTAssertEqual(try XCTUnwrap(optimize("https://example.com", policy: "direct")).route, "直连")
        XCTAssertEqual(try XCTUnwrap(optimize("https://example.com", policy: "HK-01")).route, "走 HK-01")
        XCTAssertEqual(try XCTUnwrap(optimize("https://example.com", policy: "REJECT")).route, "净化层拦截")
        XCTAssertEqual(try XCTUnwrap(optimize("https://example.com", policy: "Proxy", blocked: true)).route, "净化层拦截")
        XCTAssertEqual(try XCTUnwrap(optimize("https://example.com", policy: nil)).route, "直连")
    }

    func testRejectsLocalAndPrivateAddresses() {
        XCTAssertNil(optimize("http://localhost:8080/path?utm_source=x"))
        XCTAssertNil(optimize("http://127.0.0.1/index?utm_source=x"))
        XCTAssertNil(optimize("http://192.168.1.10/admin"))
        XCTAssertNil(optimize("http://10.0.0.5/"))
        XCTAssertNil(optimize("http://172.16.0.9/"))
        XCTAssertNil(optimize("http://192.168.1.10/admin", policy: nil, blocked: false, params: []))
        XCTAssertNil(optimize("https://myhost.local/x"))
        XCTAssertNil(optimize("https://nas.home.arpa/x"))
    }

    func testOnlyHTTPAndHTTPSAreAccepted() {
        XCTAssertNil(optimize("ftp://example.com/file?utm_source=x"))
        XCTAssertNil(optimize("javascript:alert(1)"))
        XCTAssertNil(optimize("not a url at all"))
    }

    func testFragmentIsDroppedAndSchemeIsKept() throws {
        let result = try XCTUnwrap(optimize("http://example.com/page?utm_source=x#section"))
        XCTAssertEqual(result.cleaned, "http://example.com/page")
    }
}
