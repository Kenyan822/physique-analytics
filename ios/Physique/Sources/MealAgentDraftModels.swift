import Foundation

// 食事の下書き（要件 N-06 / ADR-0019）。`openapi.yaml` の /v1/meal-drafts と一対一で対応する。
//
// **API の `MealDraft` は Swift では `MealAgentDraft` と呼ぶ。** `MealDraft` は既に
// 「入力中の1件」（MealModel.swift）の名前で使っていて、そちらは画面のあちこちが触っている。

/// 下書きの状態。
///
/// **知らない値は `unknown` に倒す**（`MealSource` と同じ）。サーバが先に値を増やしたとき、
/// 一覧が丸ごと読めなくなるより、1件の状態が分からない方がまし。
enum MealDraftStatus: String, Codable, Sendable {
    case pending, running, proposed, failed, confirmed, discarded
    /// サーバだけが知っている値
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealDraftStatus(rawValue: raw) ?? .unknown
    }

    /// エージェントが推定している最中か。**この間だけ取り直す**
    var isEstimating: Bool { self == .pending || self == .running }
}

/// エージェントが付けた写真の役割。
enum MealDraftPhotoRole: String, Codable, Sendable {
    case dish, leftover, receipt, label, menu, other
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealDraftPhotoRole(rawValue: raw) ?? .unknown
    }

    var label: String {
        switch self {
        case .dish: "料理"
        case .leftover: "食後"
        case .receipt: "レシート"
        case .label: "成分表示"
        case .menu: "メニュー"
        case .other: "その他"
        case .unknown: "不明"
        }
    }
}

/// 提案の確からしさ。
enum MealProposalConfidence: String, Codable, Sendable {
    case high, medium, low
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealProposalConfidence(rawValue: raw) ?? .unknown
    }

    var label: String {
        switch self {
        case .high: "確度 高"
        case .medium: "確度 中"
        case .low: "確度 低"
        case .unknown: "確度 不明"
        }
    }
}

/// 提案の1品。確定するときもこの形で送る。
struct MealDraftItem: Codable, Hashable, Sendable {
    var name: String
    var qty: String?
    var kcal: Int?
    var proteinG: Double?
    var fatG: Double?
    var carbG: Double?
    /// 反映したオプション（「大盛り」「生卵」）。**記録には残らない**
    var options: [String]

    init(
        name: String, qty: String? = nil, kcal: Int? = nil,
        proteinG: Double? = nil, fatG: Double? = nil, carbG: Double? = nil,
        options: [String] = []
    ) {
        self.name = name
        self.qty = qty
        self.kcal = kcal
        self.proteinG = proteinG
        self.fatG = fatG
        self.carbG = carbG
        self.options = options
    }

    /// **`options` は省かれることがある。** 合成の init だと無いときに落ちる
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        qty = try c.decodeIfPresent(String.self, forKey: .qty)
        kcal = try c.decodeIfPresent(Int.self, forKey: .kcal)
        proteinG = try c.decodeIfPresent(Double.self, forKey: .proteinG)
        fatG = try c.decodeIfPresent(Double.self, forKey: .fatG)
        carbG = try c.decodeIfPresent(Double.self, forKey: .carbG)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
    }
}

/// 写真ごとの解釈。外れていれば利用者がその場で気付ける
struct MealProposalPhoto: Codable, Hashable, Sendable {
    let position: Int
    let role: MealDraftPhotoRole
    let reading: String
}

/// エージェントの提案。**記録されていない**
struct MealProposal: Codable, Sendable {
    var place: String?
    let items: [MealDraftItem]
    let photos: [MealProposalPhoto]
    /// 根拠。どの表のどの行を使ったか
    let summary: String
    var sources: [String]?
    var confidence: MealProposalConfidence?
    /// エージェントからの質問（サイズ・カスタマイズなど）。**提案は標準の内容で出ている**ので、
    /// 答えなくても記録できる。古いサーバは返さないので省略可
    var questions: [MealProposalQuestion]?
}

/// エージェントからの質問。選択肢は公式のメニューの名前
struct MealProposalQuestion: Codable, Hashable, Sendable {
    let text: String
    var choices: [String]?
}

struct MealDraftPhoto: Codable, Hashable, Sendable {
    let position: Int
    let mimeType: String
    /// 短期の署名付きURL（ADR-0008）。置き場が未設定なら無い
    var url: URL?
}

struct MealDraftMessage: Codable, Hashable, Sendable {
    let body: String
    let createdAt: String
}

/// 下書き。API の `MealDraft`。
struct MealAgentDraft: Codable, Identifiable, Sendable {
    let id: UUID
    let date: String
    /// 食べた時刻 "HH:MM"（JST）
    var at: String?
    var status: MealDraftStatus
    let placeCandidates: [String]
    var proposal: MealProposal?
    var error: String?
    let photos: [MealDraftPhoto]
    let messages: [MealDraftMessage]
    let createdAt: String
    let updatedAt: String
}

/// 下書きを作るときに送るもの。
///
/// **緯度経度を持たない。** 店は名前の候補だけを送る（N-08）。
/// 型に置き場が無ければ、うっかり送ることもできない。
struct MealDraftUpload: Sendable {
    /// **JPEG に直したもの**を入れる（HEIC はサーバが弾く）。送った順が写真の番号になる
    var photos: [Data]
    /// 食べた時刻。写真の EXIF から取る
    var takenAt: Date
    /// 周辺の店の候補（近い順）
    var places: [String]
    var note: String
}
