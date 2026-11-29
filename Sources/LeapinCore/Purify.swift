import Foundation

// MARK: - 净化分类与 URL 优化
//
// 引擎只回答「拦没拦」，这里回答「拦的是什么」以及「一条 URL 还能怎么更好」。
// 两件事都建立在同一份可导入的净化包上：内置一份默认包，用户可以导入自己的
// JSON 包扩展分类（追踪/遥测/广告/攻击的判定模式）与 URL 清理参数——
// 不需要改代码就能让净化层变聪明。

/// 净化包：一份可导入的 JSON。`categories` 扩展拦截分类，`clean` 扩展 URL 清理参数。
public struct PurifyPack: Codable, Sendable, Equatable {
    public struct Category: Codable, Sendable, Equatable {
        public var name: String
        /// 匹配模式：`*.doubleclick.net` 后缀、`analytics` 关键词、`ads*` 前缀。
        public var patterns: [String]

        public init(name: String, patterns: [String]) {
            self.name = name; self.patterns = patterns
        }
    }

    public struct Clean: Codable, Sendable, Equatable {
        /// 要从 URL 里摘掉的参数名。以 `_` 结尾的条目按前缀匹配（如 `utm_`）。
        public var params: [String]

        public init(params: [String]) {
            self.params = params
        }
    }

    public var name: String
    public var categories: [Category]
    public var clean: Clean?

    public init(name: String, categories: [Category], clean: Clean? = nil) {
        self.name = name; self.categories = categories; self.clean = clean
    }
}

/// 把主机名归到净化分类。内置一份默认包，导入的包优先于内置。
/// 匹配不出分类不硬造：返回 nil，界面归到「其它拦截」。
public final class PurifyClassifier: @unchecked Sendable {
    public static let shared = PurifyClassifier()
    private let lock = NSLock()
    private var imported: [PurifyPack] = []
    private var importedCountValue = 0

    /// 内置默认包：一份克制的起步清单，覆盖最常见的广告 / 追踪 / 遥测 / 攻击。
    public static let builtIn = PurifyPack(
        name: "内置净化包",
        categories: [
            PurifyPack.Category(name: "攻击", patterns: [
                "phish", "malware", "botnet", "exploit", "c2server", "ransomware",
            ]),
            PurifyPack.Category(name: "追踪", patterns: [
                "tracker", "google-analytics.com", "googletagmanager.com", "googletagservices.com",
                "*.clarity.ms", "mixpanel.com", "segment.io", "segment.com", "amplitude.com",
                "appsflyer.com", "adjust.com", "branch.io", "umeng.com", "sensorsdata", "growingio",
                "hotjar.com", "fullstory.com", "ptengine", "graph.facebook.com",
            ]),
            PurifyPack.Category(name: "遥测", patterns: [
                "telemetry", "sentry", "crashlytics", "bugly", "talkingdata",
                "*.metrics.", "report.bing", "browser.pipe", "beacon",
            ]),
            PurifyPack.Category(name: "广告", patterns: [
                "ads.", "adserver", "adservice", "doubleclick", "googlesyndication", "googleadservices",
                "adnxs.com", "criteo", "taboola", "outbrain", "pubmatic", "rubiconproject",
                "openx.net", "unityads", "applovin", "vungle", "ironsrc", "mintegral",
                "toponad", "admaster", "tanx.com", "aliyun-ads", "bcebos-ads",
            ]),
        ],
        clean: PurifyPack.Clean(params: [
            "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id",
            "utm_cid", "utm_reader", "utm_social", "utm_vc", "utm_", "fbclid", "gclid", "dclid",
            "gbraid", "wbraid", "msclkid", "twclid", "igshid", "irclickid", "yclid", "spm",
            "scm", "idc", "pvid", "clickid", "mc_eid", "vero_id", "_ga",
        ]))

    public init() {}

    /// 从配置根目录的 `purify/*.json` 读导入包。
    public func reload(root: URL) {
        let directory = root.appendingPathComponent("purify", isDirectory: true)
        var packs: [PurifyPack] = []
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension.lowercased() == "json" {
                if let data = try? Data(contentsOf: file), let pack = try? JSONDecoder().decode(PurifyPack.self, from: data) {
                    packs.append(pack)
                }
            }
        }
        lock.lock(); defer { lock.unlock() }
        imported = packs
        importedCountValue = packs.count
    }

    public var importedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return importedCountValue
    }

    /// URL 清理参数全集：导入包的在前，内置的在后。
    public func cleanParams() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return imported.flatMap { $0.clean?.params ?? [] } + (Self.builtIn.clean?.params ?? [])
    }

    /// 主机名 → 分类名。导入包先查，再查内置；都没中返回 nil。
    public func classify(host raw: String) -> String? {
        let host = raw.lowercased()
        guard !host.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        for pack in imported {
            for category in pack.categories where Self.matches(host: host, patterns: category.patterns) {
                return category.name
            }
        }
        for category in Self.builtIn.categories where Self.matches(host: host, patterns: category.patterns) {
            return category.name
        }
        return nil
    }

    /// 模式匹配：`*.x.com` 后缀（含裸 `x.com`）、`x*` 前缀、其余按关键词包含。
    public static func matches(host: String, patterns: [String]) -> Bool {
        patterns.contains { pattern in
            let p = pattern.lowercased()
            if p.hasPrefix("*.") {
                let suffix = String(p.dropFirst(2))
                return host == suffix || host.hasSuffix("." + suffix)
            }
            if p.hasSuffix("*") {
                let prefix = String(p.dropLast())
                return host.hasPrefix(prefix)
            }
            if p.contains(".") {
                return host == p || host.hasSuffix("." + p)
            }
            return host.contains(p)
        }
    }
}

/// 优化过的 URL：清理结果 + 路由判定 + 净化层会怎么处理它。全部离线算出，不发请求。
public struct OptimizedURL: Sendable, Equatable {
    public let original: String
    public let cleaned: String
    /// 被摘掉的参数名。
    public let removed: [String]
    /// 路由判定：「直连」/ 出口名 / 「净化层拦截」。
    public let route: String
    /// 净化层会不会拦下它。
    public let purifyBlocked: Bool
    public let host: String
}

public enum URLOptimizer {
    /// 把一条 URL 清理干净并判定去向。
    /// 只接受 http/https；本地、内网与保留地址不做优化（返回 nil），它们不经过净化层。
    public static func optimize(_ raw: String,
                                cleanParams: [String],
                                rulePolicy: String?,
                                purifyBlocked: Bool) -> OptimizedURL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = text.contains("://") ? text : "https://" + text
        guard var parts = URLComponents(string: candidate),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        guard !isLocalOrPrivate(host) else { return nil }

        // 摘参数：精确名或前缀（模式以 `_` 结尾，如 `utm_`）。
        var removed: [String] = []
        if var items = parts.queryItems, !items.isEmpty {
            items.removeAll { item in
                let name = item.name.lowercased()
                let hit = cleanParams.contains { pattern in
                    pattern.hasSuffix("_") ? name.hasPrefix(pattern) : name == pattern.lowercased()
                }
                if hit { removed.append(item.name) }
                return hit
            }
            parts.queryItems = items.isEmpty ? nil : items
        }
        parts.fragment = nil
        let cleaned = parts.url?.absoluteString ?? candidate

        let policy = rulePolicy?.lowercased() ?? ""
        let route: String
        if purifyBlocked || policy == "reject" {
            route = "净化层拦截"
        } else if policy.isEmpty || policy == "direct" {
            route = "直连"
        } else {
            route = "走 \(rulePolicy ?? policy)"
        }
        return OptimizedURL(original: candidate, cleaned: cleaned, removed: removed,
                            route: route, purifyBlocked: purifyBlocked, host: host)
    }

    /// 本地、内网与保留地址不进优化器。
    public static func isLocalOrPrivate(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".home.arpa") || host.hasSuffix(".internal") { return true }
        if host == "::1" || host.hasPrefix("[::1]") || host.hasPrefix("0.0.0.0") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) {
            if parts[0] == 127 || parts[0] == 10 || parts[0] == 0 { return true }
            if parts[0] == 192, parts[1] == 168 { return true }
            if parts[0] == 172, (16...31).contains(parts[1]) { return true }
            if parts[0] == 169, parts[1] == 254 { return true }
        }
        return false
    }
}
