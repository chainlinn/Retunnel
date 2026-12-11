import Combine
import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case en
    case zhHans = "zh-Hans"

    public var id: String { rawValue }

    public var menuLabel: String {
        switch self {
        case .system: return L10n.isEnglish ? "Follow System" : "跟随系统"
        case .en: return "English"
        case .zhHans: return "简体中文"
        }
    }

    public var shortChip: String {
        switch self {
        case .system: return L10n.isEnglish ? "EN" : "中"
        case .en: return "EN"
        case .zhHans: return "中"
        }
    }

    public func resolvedIsEnglish(preferredLanguages: [String] = Locale.preferredLanguages) -> Bool {
        switch self {
        case .en:
            return true
        case .zhHans:
            return false
        case .system:
            guard let first = preferredLanguages.first?.lowercased() else { return true }
            return !first.hasPrefix("zh")
        }
    }
}

public final class LocalizationStore: ObservableObject, @unchecked Sendable {
    public static let shared = LocalizationStore()
    private static let defaultsKey = "retunnel.language"

    private let lock = NSLock()
    private var _preference: AppLanguage
    private var _resolvedEnglish: Bool

    public let objectWillChange = ObservableObjectPublisher()

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppLanguage.system.rawValue
        let pref = AppLanguage(rawValue: raw) ?? .system
        self._preference = pref
        self._resolvedEnglish = pref.resolvedIsEnglish()
    }

    public var preference: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return _preference
    }

    public var isEnglish: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _resolvedEnglish
    }

    public func setLanguage(_ next: AppLanguage) {
        lock.lock()
        _preference = next
        _resolvedEnglish = next.resolvedIsEnglish()
        lock.unlock()

        UserDefaults.standard.set(next.rawValue, forKey: Self.defaultsKey)
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async {
                self.objectWillChange.send()
            }
        }
    }

    /// Toggles cleanly between English and Simplified Chinese for instant previews & screenshots.
    public func toggleQuickLanguage() {
        setLanguage(isEnglish ? .zhHans : .en)
    }
}

public enum L10n {
    public static var isEnglish: Bool {
        LocalizationStore.shared.isEnglish
    }

    public static func tr(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
