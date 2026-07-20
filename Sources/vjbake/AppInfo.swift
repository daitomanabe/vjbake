import Foundation

/// バージョンの単一の管理元 (表示・JSON メタ・リリースで共有)
enum AppInfo {
    static let version = "0.2.0"
    static var display: String { "v\(version)" }
}
