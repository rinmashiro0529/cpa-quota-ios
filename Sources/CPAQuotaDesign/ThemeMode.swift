import Foundation

public enum CPAThemeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色羊皮纸"
        case .dark: "深色曜石"
        }
    }

    public var subtitle: String {
        switch self {
        case .system: "自动匹配系统的浅色或深色外观"
        case .light: "暖调羊皮纸背景，搭配原生系统控件"
        case .dark: "暖曜石背景与柔和赤陶强调色"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon.stars"
        }
    }
}
