import Foundation

/// サーバの自由メモ（G-01 / #414）。
struct Memo: Codable, Sendable {
    var body: String
    /// ISO 8601。Go は小数秒つきで返す
    var updatedAt: String?
}

/// 自由メモの画面の状態（G-01 / #414）。
///
/// **書いた内容は送れるまで端末に残す。** ジムは電波が弱い。送れなかった本文を
/// 捨てると、書いたはずのメモが消える。次に開いたときにサーバより優先して送り直す。
@MainActor
@Observable
final class MemoModel {
    private(set) var text = ""
    private(set) var savedAt: Date?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var errorMessage: String?

    /// 端末に残っていて、まだサーバに届いていない本文があるか
    var hasUnsent: Bool { defaults.string(forKey: Self.unsentKey) != nil }

    private let api: APIClient
    private let defaults: UserDefaults
    /// サーバに届いている本文。これと同じなら送らない
    private var serverText: String?
    private var debounce: Task<Void, Never>?

    private static let unsentKey = "memo.unsent"

    init(api: APIClient, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
    }

    func load() async {
        loading = true
        defer { loading = false }

        if let unsent = defaults.string(forKey: Self.unsentKey) {
            text = unsent
            await flush()

            return
        }
        do {
            let m = try await api.memo()
            text = m.body
            serverText = m.body
            savedAt = m.updatedAt.flatMap(Self.parse)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 打つたびに呼ぶ。端末に残してから、1 秒止まったら送る
    func edit(_ new: String) {
        text = new
        if new == serverText {
            defaults.removeObject(forKey: Self.unsentKey)
        } else {
            defaults.set(new, forKey: Self.unsentKey)
        }

        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    /// 今すぐ送る。画面を離れるとき・アプリが裏に回るときにも呼ぶ
    func flush() async {
        debounce?.cancel()
        guard text != serverText, !saving else { return }

        let sending = text
        saving = true
        defer { saving = false }
        do {
            let m = try await api.putMemo(sending)
            serverText = m.body
            savedAt = m.updatedAt.flatMap(Self.parse) ?? Date()
            errorMessage = nil
            // 送っている間に打ち足していたら、その分はまだ残す
            if text == sending {
                defaults.removeObject(forKey: Self.unsentKey)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]

        return f.date(from: s)
    }
}
