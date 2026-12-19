import Foundation

/// Decodes numeric-only native progress; no device IDs, paths or server replies.
struct DeveloperPreparationDiagnostic {
    let rawValue: UInt64
    var stage: Int { Int(rawValue & 255) }
    var category: Int { Int((rawValue >> 8) & 255) }
    var subcode: Int { Int((rawValue >> 16) & 65535) }
    var osCode: Int { Int((rawValue >> 32) & 65535) }
    var ioKind: Int { Int((rawValue >> 48) & 255) }

    var operation: String {
        switch stage {
        case 1: "取得済みファイルの再検証"
        case 2: "導入用ファイルの読み込み"
        case 3: "iPhone の署名用情報の取得"
        case 4: "iPhone の署名用データの取得"
        case 5: "Apple への署名依頼の作成"
        case 6: "Apple からの署名の取得"
        case 7: "Apple の署名応答の確認"
        case 8: "iPhone への転送・導入"
        case 9: "導入結果の確認"
        default: "開発者用ファイルの準備"
        }
    }

    var progressMessage: String { "\(operation)を進めています。この画面を開いておいてください。" }
    var failureMessage: String {
        let reason: String
        if let tlsReason {
            reason = tlsReason
        } else {
            switch category {
            case 1:
                switch ioKind {
                case 1: reason = "応答の受信が途中で終了しました。"
                case 2: reason = "通信データの検証に失敗しました。"
                case 3: reason = "通信の制限時間を超えました。"
                default: reason = "通信が完了しませんでした。"
                }
            case 3, 4: reason = "暗号化した通信を確立できませんでした。"
            case 12: reason = "署名サーバーとの通信でエラーが発生しました。"
            case 13: reason = "必要な応答を受け取れませんでした。"
            case 109: reason = "制限時間を超えました。"
            case 110: reason = "導入サービスからエラーが返りました。"
            default: reason = "準備は完了していません。"
            }
        }
        let detail = ioKind == 0 ? "" : "-I\(ioKind)"
        return "\(operation)で停止しました。\(reason)\n診断コード：D\(stage)-E\(category)-S\(subcode)-O\(osCode)\(detail)"
    }

    private var tlsReason: String? {
        guard stage == 6, category == 1 || category == 3 else { return nil }
        switch subcode {
        case 1001: return "署名サーバーの証明書の発行元を確認できませんでした。"
        case 1002: return "署名サーバーの証明書の有効期限が切れています。"
        case 1003: return "署名サーバーの証明書が有効になる時刻より前です。iPhone の日時も確認してください。"
        case 1004: return "接続先とサーバーの証明書が一致しませんでした。"
        case 1005, 1006: return "署名サーバーの証明書を検証できませんでした。"
        case 1007: return "署名サーバーとの暗号化した通信を確立できませんでした。"
        default: return nil
        }
    }
}
