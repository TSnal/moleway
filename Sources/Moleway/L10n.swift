import Foundation

/// 本地化辅助：所有界面字符串走 Localizable.strings（zh-Hans / en）。
/// 可通过环境变量 MOLEWAY_LANG（如 zh-Hans / en）强制语言，用于截图与测试。
enum L10n {
    private static let forcedBundle: Bundle? = {
        guard let language = ProcessInfo.processInfo.environment["MOLEWAY_LANG"],
              !language.isEmpty else {
            return nil
        }
        if let path = Bundle.module.path(forResource: language, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return nil
    }()

    static var bundle: Bundle {
        forcedBundle ?? Bundle.module
    }

    static func t(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }

    static func f(_ key: String, _ arguments: CVarArg...) -> String {
        let format = t(key)
        return String(format: format, locale: Locale.current, arguments: arguments)
    }
}

extension String {
    var localized: String {
        L10n.t(self)
    }
}
