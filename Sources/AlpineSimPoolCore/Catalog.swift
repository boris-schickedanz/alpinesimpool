import Foundation

public struct AlwaysEnabledService: Codable, Sendable, Equatable {
    public var label: String
    public var reason: String
}

/// One simslim slimming category. Labels may appear in more than one category.
/// ApproxMemoryMB is not additive. See NOTICE for the simslim attribution.
public struct DaemonCategory: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var summary: String
    public var downside: String
    public var approxMemoryMB: Int
    public var labels: [String]
    public var alwaysEnabled: [AlwaysEnabledService]

    enum CodingKeys: String, CodingKey {
        case id, name, downside, labels, alwaysEnabled
        case summary = "description"
        case approxMemoryMB
    }
}

public enum DaemonCatalog {
    public static var categories: [DaemonCategory] { CatalogData.categories }

    public static func category(id: String) -> DaemonCategory? {
        categories.first { $0.id == id }
    }

    public static func description(for label: String) -> String {
        if let text = CatalogData.serviceDescriptions[label], !text.isEmpty {
            return text
        }
        for category in categories {
            if let service = category.alwaysEnabled.first(where: { $0.label == label }) {
                return service.reason
            }
        }
        return ""
    }

    /// Every label a profile may disable. Shared labels are stored once.
    public static var slimmableLabels: Set<String> {
        var set = Set<String>()
        for category in categories {
            set.formUnion(category.labels)
        }
        return set
    }

    /// Slimmable labels plus always-enabled labels. Always-enabled labels are
    /// only here so a legacy disable can be repaired back to enabled.
    public static var managedLabels: Set<String> {
        var set = slimmableLabels
        for category in categories {
            for service in category.alwaysEnabled {
                set.insert(service.label)
            }
        }
        return set
    }

    /// Labels that should be disabled. A label shared by two categories stays
    /// enabled when any excepted category lists it. watchOS keeps homed.
    /// visionOS keeps mobileassetd.
    public static func desired(except: Set<String>, keep: Set<String>, platform: String) -> Set<String> {
        var set = slimmableLabels
        for category in categories where except.contains(category.id) {
            for label in category.labels {
                set.remove(label)
            }
        }
        for label in keep {
            set.remove(label)
        }
        if platform == "watchOS" {
            set.remove("com.apple.homed")
        }
        if platform == "visionOS" {
            set.remove("com.apple.mobileassetd")
        }
        return set
    }

    /// Launchd transitions from the labels disabled now to the labels that
    /// should be disabled. Labels outside the managed set are never touched.
    public static func delta(currentDisabled: Set<String>, desiredDisabled: Set<String>) -> (disable: [String], enable: [String]) {
        let managed = managedLabels
        let disable = desiredDisabled.filter { managed.contains($0) && !currentDisabled.contains($0) }.sorted()
        let enable = currentDisabled.filter { managed.contains($0) && !desiredDisabled.contains($0) }.sorted()
        return (disable, enable)
    }

    public static func grid(for profile: SlimProfile) -> DaemonGrid {
        let labels = slimmableLabels.sorted()
        let disabled = profile.desiredLabels()
        var cells = ""
        var stripped = 0
        for label in labels {
            if disabled.contains(label) {
                cells.append("0")
                stripped += 1
            } else {
                cells.append("1")
            }
        }
        return DaemonGrid(
            total: labels.count,
            stripped: stripped,
            running: labels.count - stripped,
            delivery: profile.mode == "off" ? "enabled" : "disabled",
            cells: cells
        )
    }

    public static func partition(_ profile: SlimProfile) -> (enabled: [String], stripped: [String]) {
        let kept = profile.effectiveExcept()
        let enabled = categories.map(\.id).filter { profile.mode == "off" || kept.contains($0) }
        return (enabled, categories.map(\.id).filter { !enabled.contains($0) })
    }
}

public struct SlimProfile: Codable, Sendable, Equatable {
    public var name: String
    public var mode: String
    public var except: [String]
    public var keep: [String]
    public var platform: String

    public init(name: String = "", mode: String, except: [String] = [], keep: [String] = [], platform: String = "iOS") {
        self.name = name
        self.mode = mode
        self.except = except
        self.keep = keep
        self.platform = platform
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        mode = try container.decode(String.self, forKey: .mode)
        except = try container.decodeIfPresent([String].self, forKey: .except) ?? []
        keep = try container.decodeIfPresent([String].self, forKey: .keep) ?? []
        platform = try container.decodeIfPresent(String.self, forKey: .platform) ?? "iOS"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(mode, forKey: .mode)
        try container.encode(except, forKey: .except)
        try container.encode(keep, forKey: .keep)
        try container.encode(platform, forKey: .platform)
    }

    private enum CodingKeys: String, CodingKey {
        case name, mode, except, keep, platform
    }

    public func validate() throws {
        guard mode == "on" || mode == "auto" || mode == "off" else {
            throw PoolError.invalid("invalid slim mode \(mode)")
        }
        for id in except where DaemonCatalog.category(id: id) == nil {
            throw PoolError.invalid("unknown category \(id)")
        }
        let managed = DaemonCatalog.managedLabels
        for label in keep where !managed.contains(label) {
            throw PoolError.invalid("unknown keep label \(label)")
        }
    }

    /// Categories whose labels must stay enabled. `auto` always keeps widgets.
    public func effectiveExcept() -> Set<String> {
        var set = Set(except)
        if mode == "auto" {
            set.insert("widgets")
        }
        return set
    }

    public func desiredLabels() -> Set<String> {
        if mode == "off" {
            return []
        }
        return DaemonCatalog.desired(except: effectiveExcept(), keep: Set(keep), platform: platform)
    }

    /// The profile with one category switched, everything else staying as it is
    /// now. Switching is always explicit, so `off` and `auto` become `on`.
    public func toggling(_ category: String) -> SlimProfile {
        var kept = mode == "off" ? Set(DaemonCatalog.categories.map(\.id)) : effectiveExcept()
        if kept.remove(category) == nil { kept.insert(category) }
        return SlimProfile(name: name, mode: "on", except: kept.sorted(), keep: keep, platform: platform)
    }

    public func allowsWidgets() -> Bool {
        if mode == "auto" || mode == "off" {
            return true
        }
        if except.contains("widgets") || keep.contains("com.apple.chronod") {
            return true
        }
        return false
    }
}

public enum AlpineSimPool {
    public static let version = "0.4.1"
    public static let benchmarkNote = "iOS 27.3 phys_footprint medians: stock 2646 MB, slim on 688 MB, slim auto 491 MB."
}
