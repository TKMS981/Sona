# SkimCore（Skim からのコピー）

Skim（`../Skim` のコミット 65ab4fd）の `Sources/SkimCore` をコピーしたものです。元のプロジェクトは変えません。
Sona 側の変更:

- `DeepLink.swift` と `MediaCandidate.swift`（skim:// リンクとページ内スキャナー用）は含めない
- 終わっていないライブ配信を断る（`EngineError.liveStreamNotSupported`）
- 保存ファイルの隔離属性のエージェント名を Sona にする

Sona でこのモジュールを読み込むのは、`SonaSkimHelper`（サンドボックス外の XPC サービス）と
リンクの検査（`URLValidator`）・ファイル名の整形（`FilenameSanitizer`）だけです。
