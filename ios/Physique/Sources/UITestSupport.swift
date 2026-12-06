#if DEBUG
import Foundation
import UIKit

/// UI テストのときだけ使う、通信もログインもしない組み立て。
///
/// **Release ビルドには入らない**（`#if DEBUG`）。本番の経路は変えず、
/// 既存の protocol（`HTTPTransport` / `SessionStore`）に偽物を挿すだけ。
///
/// 起動引数で切り替える。
///
///     app.launchArguments = ["-uiTesting"]
enum UITestSupport {
    static var isActive: Bool {
        ProcessInfo.processInfo.arguments.contains("-uiTesting")
    }

    /// ログイン済みの状態を作る。**Keychain を汚さない**ためメモリに置く
    @MainActor
    static func makeAuth() -> AuthModel {
        let store = MemorySessionStore()
        store.save(Session(
            accessToken: "test", refreshToken: "test",
            expiresAt: Date().addingTimeInterval(3600)
        ))

        return AuthModel(
            auth: AuthClient(url: URL(string: "https://test.invalid")!,
                             anonKey: "test", transport: StubTransport()),
            store: store
        )
    }

    static func makeAPI() -> APIClient {
        APIClient(baseURL: URL(string: "https://test.invalid")!,
                  token: "test", transport: StubTransport())
    }

    /// **本物の CoreLocation を挿さない。** システムのダイアログが出ると
    /// テストから押せない。決め打ちの場所を返す（要件 N-08）
    static func makeLocation() -> LocationSource { StubLocation() }

    /// **本物の HealthKit を挿さない。** 同じ理由。
    /// CI の素のシミュレータで権限ダイアログに当たり、テストが落ちた
    static func makeHealth() -> HealthSource { StubHealth() }

    /// **MapKit を叩かない。** 結果が場所と時刻で変わり、テストが安定しない。
    /// 店名は架空のもの（公開リポジトリ）
    static func makePlaceSearch() -> PlaceSearch { StubPlaceSearch() }

    /// テスト用の写真。**読める画像にする** —— 送る前に JPEG に直すので、
    /// 読めないバイト列だと「読めない」で止まる（MealDraftComposer）
    static var samplePhoto: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).jpegData(withCompressionQuality: 0.7) { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }
}

private struct StubPlaceSearch: PlaceSearch {
    func places(near here: Coordinate, radius: Double) async -> [NearbyPlace] {
        [NearbyPlace(name: "テスト食堂", meters: 20), NearbyPlace(name: "テストカフェ", meters: 80)]
    }
}

/// いつでも許可して、体重を1件返す偽物。
///
/// **取り込みの判断は `HealthSync` のテストが見ている**ので、
/// ここは「押したら結果が出る」ことを確かめるぶんだけあればよい
private struct StubHealth: HealthSource {
    func requestAuthorization() async throws {}

    func samples(for kind: HealthKind, from: Date, to: Date) async throws -> [HealthSample] {
        guard kind == .bodyMass else { return [] }

        return [HealthSample(kind: .bodyMass, date: Date(), value: 72.4)]
    }
}

/// いつでも許可して、決まった場所を返す偽物。
private final class StubLocation: LocationSource, @unchecked Sendable {
    private let lock = NSLock()
    private var granted = false

    var permission: LocationPermission {
        lock.withLock { granted ? .granted : .notDetermined }
    }

    func request() async -> LocationPermission {
        lock.withLock { granted = true }

        return .granted
    }

    /// 適当な座標。**実在の場所を書かない**（公開リポジトリ）
    func current() async -> Coordinate? {
        permission == .granted ? Coordinate(lat: 35.0, lng: 139.0) : nil
    }
}

/// メモリ上のセッション置き場。テストが Keychain を触らないようにする。
private final class MemorySessionStore: SessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var session: Session?

    func load() -> Session? {
        lock.lock(); defer { lock.unlock() }

        return session
    }

    func save(_ s: Session) {
        lock.lock(); defer { lock.unlock() }
        session = s
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        session = nil
    }
}

/// 決め打ちの応答を返す偽の通信。
///
/// **記録した内容を覚える。** 「記録したら一覧に出る」を確かめたいので、
/// 毎回同じものを返すだけでは足りない。
private final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var meals: [[String: Any]] = []
    private var manualTargets: [String: Any]?
    private var foodItems: [[String: Any]] = []
    private var sessions: [[String: Any]] = []
    private var memoBody = ""
    private var addedExercises: [[String: Any]] = []
    /// 確認待ちの下書き（N-06）。**提案と失敗を1件ずつ置く** —— 開いて確定する口と、
    /// 手入力に回す口の両方を押せるか見たい
    private var mealDrafts: [[String: Any]] = [
        StubTransport.draft(id: "dddddddd-0000-4000-8000-000000000001", status: "proposed"),
        StubTransport.draft(id: "dddddddd-0000-4000-8000-000000000002", status: "failed"),
    ]

    /// 相談（N-09）。**空で始める** —— 書き出しから送るまでを押せるか見たい
    private var mealConsults: [[String: Any]] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"

        let body = request.httpBody.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]

        // **`lock.lock()` を async の中で呼べない**（Swift 6）。
        // withLock なら同期のスコープに閉じるので通る
        let (json, status) = lock.withLock {
            respond(path: path, method: method, body: body)
        }

        return (
            try JSONSerialization.data(withJSONObject: json),
            HTTPURLResponse(url: request.url!, statusCode: status,
                            httpVersion: nil, headerFields: nil)!
        )
    }

    private func respond(
        path: String, method: String, body: [String: Any]
    ) -> ([String: Any], Int) {
        switch (method, path) {
        // MARK: 残りの PFC からの相談（N-09）。**下書きの `/messages` より前に置く**

        case ("GET", let p) where p.hasSuffix("/v1/meal-consults"):
            return (["items": mealConsults], 200)

        // **返事待ちのままにする。** 「考えています」が出ることを見たい
        case ("POST", let p) where p.hasSuffix("/v1/meal-consults"):
            let c = Self.consult(
                date: body["date"] as? String ?? JST.dateString(),
                message: body["body"] as? String ?? ""
            )
            mealConsults.insert(c, at: 0)

            return (c, 202)

        case ("POST", let p) where p.contains("/v1/meal-consults/") && p.hasSuffix("/messages"):
            let id = lastPath(p, drop: 1)
            guard let i = mealConsults.firstIndex(where: { $0["id"] as? String == id }) else { return ([:], 404) }
            var messages = mealConsults[i]["messages"] as? [[String: Any]] ?? []
            messages.append(Self.consultMessage(body["body"] as? String ?? ""))
            mealConsults[i]["messages"] = messages
            mealConsults[i]["status"] = "pending"

            return (mealConsults[i], 202)

        case ("GET", let p) where p.contains("/v1/meal-consults/"):
            guard let c = mealConsults.first(where: { $0["id"] as? String == lastPath(p) }) else { return ([:], 404) }

            return (c, 200)

        // MARK: 食事の下書き（N-06 / ADR-0019）

        case ("GET", let p) where p.hasSuffix("/v1/meal-drafts"):
            return (["items": mealDrafts], 200)

        // multipart なので body は読めない。中身は swift test が見ている
        case ("POST", let p) where p.hasSuffix("/v1/meal-drafts"):
            let d = Self.draft(id: UUID().uuidString.lowercased(), status: "pending")
            mealDrafts.insert(d, at: 0)

            return (d, 201)

        // **推定中のままにする。** 「推定中」が出ることを見たい。すぐ提案に戻すと
        // 出た瞬間に消える
        case ("POST", let p) where p.hasSuffix("/messages"):
            let id = lastPath(p, drop: 1)
            guard let i = mealDrafts.firstIndex(where: { $0["id"] as? String == id }) else { return ([:], 404) }
            mealDrafts[i]["status"] = "running"
            mealDrafts[i]["updatedAt"] = "2026-11-28T03:40:00Z"
            mealDrafts[i]["messages"] = [["body": body["body"] ?? "", "createdAt": "2026-11-28T03:40:00Z"]]

            return (mealDrafts[i], 200)

        case ("POST", let p) where p.hasSuffix("/confirm"):
            let id = lastPath(p, drop: 1)
            mealDrafts.removeAll { $0["id"] as? String == id }
            let items = ((body["items"] as? [[String: Any]]) ?? []).map { item -> [String: Any] in
                var meal = item
                meal["id"] = UUID().uuidString.lowercased()
                meal["date"] = JST.dateString()
                meal["at"] = "12:30"
                // 区分はサーバが時刻から決める（12:30 は昼食）
                meal["slot"] = "昼食"
                meal["source"] = "ai_estimated"
                meal.removeValue(forKey: "options")
                meals.append(meal)

                return meal
            }

            return (["items": items], 200)

        case ("GET", let p) where p.contains("/v1/meal-drafts/"):
            guard let d = mealDrafts.first(where: { $0["id"] as? String == lastPath(p) }) else { return ([:], 404) }

            return (d, 200)

        case ("DELETE", let p) where p.contains("/v1/meal-drafts/"):
            mealDrafts.removeAll { $0["id"] as? String == lastPath(p) }

            return ([:], 204)

        // MARK: 筋トレ（#232）

        case ("GET", let p) where p.hasSuffix("/v1/exercises"):
            return (["items": Self.exercises + addedExercises], 200)

        case ("POST", let p) where p.hasSuffix("/v1/exercises"):
            var e = body
            e["id"] = (body["id"] as? String) ?? UUID().uuidString.lowercased()
            addedExercises.append(e)

            return (e, 201)

        case ("DELETE", let p) where p.contains("/v1/exercises/"):
            addedExercises.removeAll { ($0["id"] as? String)?.lowercased() == lastPath(p).lowercased() }

            return ([:], 204)

        case ("GET", let p) where p.contains("/last-performance"):
            // **前回のセッション**を返す。今日の記録は含めない（#257）
            return ([
                "exerciseId": lastPath(p, drop: 1),
                "date": "2026-10-01",
                "estimatedOneRm": 102.5,
                "sets": [
                    ["id": "88888888-0000-0000-0000-000000000001",
                     "sessionId": "66666666-6666-6666-6666-666666666666",
                     "exerciseId": lastPath(p, drop: 1),
                     "setNo": 1, "weightKg": 80, "reps": 8, "rir": 2],
                ],
            ], 200)

        // 計画（P-01 / #415）。**今日から相対で置く**。固定の日付だとそのうち過去になり、帯が出なくなる
        case ("GET", let p) where p.hasSuffix("/v1/plan"):
            let today = JST.dateString()
            return ([
                "phases": [
                    ["name": "減量A", "startsOn": shiftDays(today, -10), "endsOn": shiftDays(today, 60), "goalKgPerWeek": -0.5],
                    ["name": "ブレイク", "startsOn": shiftDays(today, 61), "endsOn": shiftDays(today, 74), "goalKgPerWeek": 0],
                ],
                "nutrition": [:], "volumeRanges": [],
            ], 200)

        case ("GET", let p) where p.hasSuffix("/v1/memo"):
            return (["body": memoBody], 200)

        case ("PUT", let p) where p.hasSuffix("/v1/memo"):
            memoBody = body["body"] as? String ?? ""
            return (["body": memoBody, "updatedAt": "2026-12-05T12:30:00+09:00"], 200)

        case ("GET", let p) where p.hasSuffix("/v1/routines/today"):
            return (Self.routine, 200)

        case ("GET", let p) where p.hasSuffix("/v1/workout-sessions"):
            return (["items": sessions], 200)

        case ("POST", let p) where p.hasSuffix("/v1/workout-sessions"):
            var s = body
            s["id"] = UUID().uuidString.lowercased()
            s["sets"] = []
            s["exercises"] = []
            sessions.append(s)

            return (s, 201)

        // その日の種目リストを全置換する（#242）
        case ("PUT", let p) where p.hasSuffix("/exercises"):
            // **塊（行）で受ける**（#406）。同じ種目が2行ありうる。id が無ければここで振る
            let sent = (body["items"] as? [[String: Any]]) ?? []
            // **登録したばかりの種目も引けるようにする。** ここから漏れると
            // 全置換の応答に載らず、画面から行が消える
            let byId = Dictionary(uniqueKeysWithValues:
                (Self.exercises + addedExercises).map { (($0["id"] as? String ?? "").lowercased(), $0) })
            let items = sent.enumerated().compactMap { i, it -> [String: Any]? in
                guard let ex = it["exerciseId"] as? String, let e = byId[ex.lowercased()] else { return nil }

                return ["id": (it["id"] as? String) ?? UUID().uuidString.lowercased(),
                        "exerciseId": ex, "exerciseName": e["name"] as Any,
                        "muscleGroup": e["muscleGroup"] as Any, "itemOrder": i + 1]
            }
            if let i = sessions.firstIndex(where: { $0["id"] as? String == lastPath(p, drop: 1) }) {
                sessions[i]["exercises"] = items
            }

            return (["items": items], 200)

        case ("PATCH", let p) where p.contains("/v1/workout-sets/"):
            return (patchSet(id: lastPath(p), with: body), 200)

        case ("DELETE", let p) where p.contains("/v1/workout-sets/"):
            for i in sessions.indices {
                var sets = (sessions[i]["sets"] as? [[String: Any]]) ?? []
                sets.removeAll { $0["id"] as? String == lastPath(p) }
                sessions[i]["sets"] = sets
            }

            return ([:], 204)

        case ("POST", let p) where p.hasSuffix("/sets"):
            let sessionId = lastPath(p, drop: 1)
            var set = body
            set["id"] = (body["id"] as? String) ?? UUID().uuidString.lowercased()
            set["sessionId"] = sessionId
            if let i = sessions.firstIndex(where: { $0["id"] as? String == sessionId }) {
                var sets = (sessions[i]["sets"] as? [[String: Any]]) ?? []
                sets.append(set)
                sessions[i]["sets"] = sets
            }

            return (set, 201)

        // 日別の達成（#248）。from〜to の全日を返す
        // その日1日ぶん（#276）。**未達の理由まで返す**
        case ("GET", let p) where p.contains("/v1/days/"):
            return ([
                "date": lastPath(p),
                "meals": [
                    "consumed": ["kcal": 1820, "proteinG": 150, "fatG": 60, "carbG": 200],
                    "target": ["kcal": 2110, "proteinG": 180, "fatG": 70, "carbG": 250],
                    "goalMet": false,
                    // **kcal は無い**（サーバは MacroDiff を返す）
                    "shortfall": ["proteinG": -30, "fatG": -10, "carbG": -50],
                ],
                "workout": [
                    "templateName": "胸", "dayOrder": 1, "setCount": 12,
                    "exercises": [["exerciseName": "ベンチプレス", "setCount": 5, "topWeightKg": 80]],
                ],
                "body": ["weightKg": 72.4, "bodyFatPct": 13.2],
            ], 200)

        case ("GET", let p) where p.hasSuffix("/v1/streaks"):
            return (["items": Self.streakDays], 200)

        // MARK: 体組成

        case ("GET", let p) where p.hasSuffix("/v1/daily"):
            return (["items": Self.dailyMetrics], 200)

        // MARK: 食事

        case ("GET", let p) where p.hasSuffix("/v1/meals"):
            return (["items": meals], 200)

        case ("POST", let p) where p.hasSuffix("/v1/meals"):
            var meal = body
            meal["id"] = UUID().uuidString.lowercased()
            meal["source"] = "manual"
            meal["kcal"] = kcal(from: body)
            meals.append(meal)

            return (meal, 201)

        case ("GET", let p) where p.hasSuffix("/v1/targets/manual"):
            return (["targets": manualTargets as Any], 200)

        case ("PUT", let p) where p.hasSuffix("/v1/targets/manual"):
            var t = body
            t["kcal"] = kcal(from: body)
            manualTargets = t

            return (t, 200)

        case ("DELETE", let p) where p.hasSuffix("/v1/targets/manual"):
            manualTargets = nil

            return ([:], 204)

        case ("GET", let p) where p.contains("/v1/targets/"):
            guard let t = manualTargets else {
                return (problem("目標を出せない: フェーズが1つも登録されていない"), 422)
            }

            return ([
                "date": String(p.split(separator: "/").last ?? ""),
                "targetSource": "manual",
                "target": t,
                "consumed": totals(),
                "remaining": remaining(from: t),
            ], 200)

        case ("GET", let p) where p.hasSuffix("/v1/food-items"):
            return (["items": foodItems], 200)

        case ("POST", let p) where p.hasSuffix("/v1/food-items"):
            var item = body
            item["id"] = UUID().uuidString.lowercased()
            item["components"] = body["components"] ?? []
            item["usedCount"] = 0
            item["createdAt"] = "2026-09-21T00:00:00Z"
            item["updatedAt"] = "2026-09-21T00:00:00Z"
            foodItems.append(item)

            return (item, 201)

        case ("PATCH", let p) where p.contains("/v1/food-items/"):
            guard let i = foodItems.firstIndex(where: { $0["id"] as? String == lastPath(p) }) else {
                return ([:], 404)
            }
            var item = foodItems[i]
            for (k, v) in body { item[k] = v }
            // **引数は丸ごと置き換わる。** サーバ側も同じ（replaceComponents）
            item["components"] = body["components"] ?? []
            foodItems[i] = item

            return (item, 200)

        case ("DELETE", let p) where p.contains("/v1/food-items/"):
            foodItems.removeAll { $0["id"] as? String == lastPath(p) }

            return ([:], 204)

        case ("GET", let p) where p.hasSuffix("/v1/meal-sets"):
            return (["items": []], 200)

        default:
            return (["items": []], 200)
        }
    }

    /// 下書き1件。値は公開してよい架空のもの（ADR-0002）
    private static func consult(date: String, message: String) -> [String: Any] {
        [
            "id": UUID().uuidString.lowercased(), "date": date, "status": "pending",
            "placeCandidates": [], "error": NSNull(),
            "messages": [consultMessage(message)],
            "createdAt": "2026-12-06T10:00:00Z", "updatedAt": "2026-12-06T10:00:00Z",
        ]
    }

    private static func consultMessage(_ body: String) -> [String: Any] {
        [
            "id": UUID().uuidString.lowercased(), "role": "user", "body": body,
            "remaining": ["kcal": 800, "proteinG": 40, "fatG": 20, "carbG": 90],
            "createdAt": "2026-12-06T10:00:00Z",
        ]
    }

    private static func draft(id: String, status: String) -> [String: Any] {
        let proposal: Any = status == "proposed" ? [
            "place": "テスト食堂",
            "items": [
                ["name": "からあげ定食", "qty": "1人前", "kcal": 850,
                 "proteinG": 38.5, "fatG": 40.0, "carbG": 90.0, "options": ["ご飯大盛り"]],
            ],
            "photos": [["position": 0, "role": "dish", "reading": "からあげ定食"]],
            "summary": "保存済みの成分表の行を使った",
            "sources": [],
            "confidence": "high",
            "questions": [["text": "ご飯の量は？", "choices": ["小盛", "並盛", "大盛"]]],
        ] as [String: Any] : NSNull()

        return [
            "id": id, "date": JST.dateString(), "at": "12:30", "status": status,
            "placeCandidates": ["テスト食堂"],
            "proposal": proposal,
            "error": status == "failed" ? "写真を読めなかった" : NSNull(),
            "photos": [["position": 0, "mimeType": "image/jpeg"]],
            "messages": [],
            "createdAt": "2026-11-28T03:30:00Z", "updatedAt": "2026-11-28T03:31:00Z",
        ]
    }

    /// 推移グラフに点が出る状態を作る（#318）。
    ///
    /// **測っていない日を混ぜる。** 線が途切れず、0 に落ちないことを見たい。
    /// 値は公開してよい架空の数字にする（ADR-0002）。
    private static var dailyMetrics: [[String: Any]] {
        let today = JST.dateString()

        return (0..<14).map { i -> [String: Any] in
            let date = shiftDays(today, -i)
            // 3日に1回は測っていない日にする
            let measured = i % 3 != 0

            return [
                "id": UUID().uuidString.lowercased(),
                "date": date,
                "weightKg": measured ? 70.0 + Double(i) * 0.1 : NSNull(),
                "bodyfatPct": measured ? 20.0 + Double(i) * 0.05 : NSNull(),
            ]
        }
    }

    /// 判定できない日（null）も混ぜる。**未達と見分けられるか**を見たい
    private static var streakDays: [[String: Any]] {
        (1...28).map { d in
            [
                "date": String(format: "2026-10-%02d", d),
                "mealGoalMet": d % 5 == 0 ? NSNull() : (d % 3 != 0),
                "trained": d % 2 == 0,
            ]
        }
    }

    private func patchSet(id: String, with body: [String: Any]) -> [String: Any] {
        for i in sessions.indices {
            var sets = (sessions[i]["sets"] as? [[String: Any]]) ?? []
            guard let j = sets.firstIndex(where: { $0["id"] as? String == id }) else { continue }
            for (k, v) in body { sets[j][k] = v }
            sessions[i]["sets"] = sets

            return sets[j]
        }

        return [:]
    }

    /// 末尾から `drop` 個手前のセグメント。`.../{id}/sets` の id を取るのに使う
    private func lastPath(_ p: String, drop: Int = 0) -> String {
        let parts = p.split(separator: "/")
        let i = parts.count - 1 - drop
        guard parts.indices.contains(i) else { return "" }

        return String(parts[i])
    }

    private func kcal(from m: [String: Any]) -> Int {
        let p = (m["proteinG"] as? Double) ?? 0
        let f = (m["fatG"] as? Double) ?? 0
        let c = (m["carbG"] as? Double) ?? 0

        return Int((p * 4 + f * 9 + c * 4).rounded())
    }

    private func totals() -> [String: Any] {
        [
            "kcal": meals.compactMap { $0["kcal"] as? Int }.reduce(0, +),
            "proteinG": sum("proteinG"),
            "fatG": sum("fatG"),
            "carbG": sum("carbG"),
        ]
    }

    private func sum(_ key: String) -> Double {
        meals.compactMap { $0[key] as? Double }.reduce(0, +)
    }

    private func remaining(from t: [String: Any]) -> [String: Any] {
        [
            "kcal": ((t["kcal"] as? Int) ?? 0) - (totals()["kcal"] as? Int ?? 0),
            "proteinG": ((t["proteinG"] as? Double) ?? 0) - sum("proteinG"),
            "fatG": ((t["fatG"] as? Double) ?? 0) - sum("fatG"),
            "carbG": ((t["carbG"] as? Double) ?? 0) - sum("carbG"),
        ]
    }

    // MARK: - 決め打ちのデータ

    /// **id は固定。** 毎回作り直すと、開き直したときに選択が外れる
    private static let ids = (1...6).map { String(format: "00000000-0000-4000-8000-%012d", $0) }

    /// 部位で分かれていることを見るので、**最低2部位**入れる
    private static var exercises: [[String: Any]] { [
        ["id": ids[0], "name": "ベンチプレス", "muscleGroup": "胸", "isCompound": true],
        ["id": ids[1], "name": "ダンベルフライ", "muscleGroup": "胸", "isCompound": false],
        ["id": ids[2], "name": "スクワット", "muscleGroup": "大腿四頭", "isCompound": true],
        ["id": ids[3], "name": "レッグエクステンション", "muscleGroup": "大腿四頭", "isCompound": false],
    ] }

    private static var routine: [String: Any] { [
        "date": "2026-09-21",
        "routineName": "テスト",
        "todayOrder": 1,
        "days": [
            [
                "dayOrder": 1, "templateId": ids[4], "templateName": "胸",
                "items": [
                    [
                        "exerciseId": ids[0], "exerciseName": "ベンチプレス",
                        "muscleGroup": "胸", "order": 1, "targetSets": 5,
                        "targetRepsMin": 6, "targetRepsMax": 10,
                    ],
                    [
                        "exerciseId": ids[1], "exerciseName": "ダンベルフライ",
                        "muscleGroup": "胸", "order": 2, "targetSets": 3,
                    ],
                ],
            ],
            [
                "dayOrder": 2, "templateId": ids[5], "templateName": "脚",
                "items": [
                    [
                        "exerciseId": ids[2], "exerciseName": "スクワット",
                        "muscleGroup": "大腿四頭", "order": 1, "targetSets": 4,
                    ],
                ],
            ],
        ],
    ] }

    private func problem(_ detail: String) -> [String: Any] {
        ["type": "about:blank", "title": "目標を出せない", "status": 422, "detail": detail]
    }
}
#endif
