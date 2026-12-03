import Foundation

/// 轻量级中英文切换，支持跟随系统、手动设置与 `--lang en/zh` 命令行覆盖。
enum AppLanguage: String, CaseIterable {
    case auto
    case zh
    case en

    private static let key = "toolboxLanguage"

    static var preference: AppLanguage {
        get {
            if let raw = UserDefaults.standard.string(forKey: key),
               let value = AppLanguage(rawValue: raw) {
                return value
            }
            return .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    static var isEnglish: Bool {
        if let idx = CommandLine.arguments.firstIndex(of: "--lang"),
           idx + 1 < CommandLine.arguments.count {
            let arg = CommandLine.arguments[idx + 1].lowercased()
            if arg.hasPrefix("en") { return true }
            if arg.hasPrefix("zh") { return false }
        }
        if CommandLine.arguments.contains("--check") {
            return false
        }
        switch preference {
        case .zh: return false
        case .en: return true
        case .auto:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "zh"
            return !preferred.hasPrefix("zh")
        }
    }
}

func L(_ zh: String, _ en: String) -> String {
    AppLanguage.isEnglish ? en : zh
}
