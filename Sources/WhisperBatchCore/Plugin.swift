import Foundation
import Observation

/// Sona の機能を後から足すための取り決め。
///
/// - 実行ファイル（SonaVantage / SonaAir）が `PluginRegistration` を渡して登録する。画面はここのプロトコルだけを使う。
/// - 利用者は設定でプラグインごとに有効・無効を切り替えられる。無効なプラグインは作らない（作ってあれば止める）。
public protocol SonaPlugin: AnyObject, Sendable {
    /// 無効にされたときや終了時に、実行中の処理と接続を片付ける
    func deactivate() async
}

/// リンク（URL）から音声・動画を取り込むプラグイン
public protocol LinkImportPlugin: SonaPlugin {
    /// 取り込みに使う外部ツールの状態
    func status() async throws -> LinkEngineStatus
    /// リンクを調べる（ダウンロードはしない）
    func analyze(_ link: String) async throws -> LinkMedia
    /// 取り込んで `file`（呼び出し元が作った空のファイル）に書く。返すのは内容の形式（拡張子）。
    func fetch(_ link: String, target: LinkTarget, into file: URL,
               progress: @escaping @Sendable (LinkProgress) -> Void) async throws -> String
}

/// 登録するプラグインの情報
public struct PluginRegistration: Sendable, Identifiable {
    public enum Kind: Sendable {
        case linkImport(@Sendable () -> any LinkImportPlugin)
    }

    public let id: String
    /// 表示名と説明の Localizable.strings のキー
    public let nameKey: String
    public let summaryKey: String
    public let kind: Kind

    public init(id: String, nameKey: String, summaryKey: String, kind: Kind) {
        self.id = id
        self.nameKey = nameKey
        self.summaryKey = summaryKey
        self.kind = kind
    }
}

/// 登録されたプラグインの有効・無効と、有効なプラグインの実体を持つ
@MainActor
@Observable
public final class PluginRegistry {
    public let registrations: [PluginRegistration]
    private(set) var disabled: Set<String>
    @ObservationIgnored private var linkImports: [String: any LinkImportPlugin] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    static let disabledKey = "disabledPlugins"

    public init(registrations: [PluginRegistration], defaults: UserDefaults = .standard) {
        self.registrations = registrations
        self.defaults = defaults
        disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
    }

    public func isEnabled(_ id: String) -> Bool { !disabled.contains(id) }

    public func setEnabled(_ id: String, _ enabled: Bool) {
        if enabled {
            disabled.remove(id)
        } else {
            disabled.insert(id)
            if let plugin = linkImports.removeValue(forKey: id) {
                Task { await plugin.deactivate() }
            }
        }
        defaults.set(disabled.sorted(), forKey: Self.disabledKey)
    }

    /// 有効なリンク取り込みプラグインがあるか（実体は作らない）
    public var hasLinkImport: Bool { enabledLinkImport != nil }

    /// 有効なリンク取り込みプラグイン。初めて使うときに作る。
    public func linkImport() -> (any LinkImportPlugin)? {
        guard let (id, make) = enabledLinkImport else { return nil }
        if let existing = linkImports[id] { return existing }
        let plugin = make()
        linkImports[id] = plugin
        return plugin
    }

    public func deactivateAll() async {
        for plugin in linkImports.values { await plugin.deactivate() }
        linkImports = [:]
    }

    private var enabledLinkImport: (String, @Sendable () -> any LinkImportPlugin)? {
        for registration in registrations where isEnabled(registration.id) {
            if case .linkImport(let make) = registration.kind { return (registration.id, make) }
        }
        return nil
    }
}
