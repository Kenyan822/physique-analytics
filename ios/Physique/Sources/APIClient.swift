import Foundation

/// API が返したエラー。
enum APIError: Error, LocalizedError {
    /// path は**どこで起きたかを画面に出すため**。
    /// サーバの detail だけだと「invalid format」のように、
    /// 何のリクエストか分からないまま詰まる（実機で踏んだ）
    case http(status: Int, problem: Problem?, path: String = "")
    case transport(Error)
    case decoding(Error)

    var errorDescription: String? {
        switch self {
        case let .http(status, problem, path):
            // 何が起きたかが1行で分かるようにする。**どこで起きたかも**
            let what = problem.map { $0.detail ?? $0.title } ?? "HTTP \(status)"

            return path.isEmpty ? what : "\(what)（\(path) / \(status)）"
        case let .transport(e):
            return "通信できない: \(e.localizedDescription)"
        case let .decoding(e):
            return "応答を解釈できない: \(e.localizedDescription)"
        }
    }

    /// 「既にある」= 送信は届いたが応答が失われた。再送しても意味がない
    var isAlreadyRecorded: Bool {
        guard case let .http(status, problem, _) = self else { return false }
        guard status == 409 || status == 422 else { return false }

        let text = (problem?.detail ?? "") + (problem?.title ?? "")

        return text.contains("既にある") || text.contains("既に存在する")
    }
}

/// HTTP のやり取りだけを抽象化する。テストで差し替えるため。
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.transport(URLError(.badServerResponse))
        }

        return (data, http)
    }
}

/// API クライアント。
///
/// 型は `openapi.yaml` が正（ADR-0007）。Swift では
/// swift-openapi-generator を使う方針だが、まずは手書きの薄い層で動かし、
/// エンドポイントが増えてから生成に切り替える。
struct APIClient: Sendable {
    /// 呼び出しのたびにトークンを解決する。
    ///
    /// **作った時点の値を握らない。** アクセストークンは1時間で切れるので、
    /// 固定してしまうと1時間後から 401 になる。期限が近ければ取り直すのは
    /// AuthModel の仕事で、ここはそれを呼ぶだけ。
    typealias TokenProvider = @Sendable () async throws -> String?

    let baseURL: URL
    /// Supabase の JWT を返す。nil を返せば Authorization を付けない
    var tokenProvider: TokenProvider?
    var transport: HTTPTransport

    init(
        baseURL: URL,
        tokenProvider: TokenProvider? = nil,
        transport: HTTPTransport = URLSessionTransport()
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.transport = transport
    }

    /// 固定のトークンで作る。テストと、認証が要らない経路で使う
    init(baseURL: URL, token: String?, transport: HTTPTransport = URLSessionTransport()) {
        let provider: TokenProvider? = token.map { value in
            { @Sendable in value }
        }
        self.init(baseURL: baseURL, tokenProvider: provider, transport: transport)
    }

    // MARK: - 種目

    func listExercises(muscleGroup: MuscleGroup? = nil) async throws -> [Exercise] {
        var query: [URLQueryItem] = []
        if let mg = muscleGroup {
            query.append(URLQueryItem(name: "muscleGroup", value: mg.rawValue))
        }

        struct Response: Decodable { let items: [Exercise] }

        return try await request(Response.self, "GET", "/v1/exercises", query: query).items
    }

    /// 前回の実施内容（要件 T-02）。
    /// 今日やる想定の種目（要件 T-01 / #232）。
    ///
    /// **前回値も一緒に返る。** 行ごとに `lastPerformance` を叩くと
    /// 画面を開くたびに種目数ぶんの往復になる
    func todayRoutine(date: String? = nil) async throws -> TodayRoutine {
        let q = date.map { [URLQueryItem(name: "date", value: $0)] } ?? []

        return try await request(TodayRoutine.self, "GET", "v1/routines/today", query: q)
    }

    /// 前回の実施内容（要件 T-02）。
    ///
    /// **`before` を渡す。** 省くと今日を含めた最新が返り、
    /// 「前回」に今打った値が出る（#257・実機で踏んだ）
    func lastPerformance(exerciseId: UUID, before: String? = nil) async throws -> LastPerformance {
        try await request(
            LastPerformance.self, "GET",
            "/v1/exercises/\(escape(exerciseId.uuidString))/last-performance",
            query: before.map { [URLQueryItem(name: "before", value: $0)] } ?? []
        )
    }

    // MARK: - 記録

    func listSessions(from: String, to: String, limit: Int = 50) async throws -> [WorkoutSession] {
        struct Response: Decodable { let items: [WorkoutSession] }

        let query = [
            URLQueryItem(name: "from", value: from),
            URLQueryItem(name: "to", value: to),
            URLQueryItem(name: "limit", value: String(limit)),
        ]

        return try await request(Response.self, "GET", "/v1/workout-sessions", query: query).items
    }

    /// セッションを作る。同じ id での再送は冪等（ADR-0014）。
    func createSession(_ input: WorkoutSessionInput) async throws -> WorkoutSession {
        try await request(WorkoutSession.self, "POST", "/v1/workout-sessions", body: input)
    }

    func createSet(sessionId: UUID, _ input: WorkoutSetInput) async throws -> WorkoutSet {
        try await request(
            WorkoutSet.self, "POST",
            "/v1/workout-sessions/\(escape(sessionId.uuidString))/sets",
            body: input
        )
    }

    /// 種目マスタに足す（#264）。
    ///
    /// **既存の種目と同じものを別表記で足さない。** 時系列が分断される
    /// （サーバが同名を 409 で弾く）
    func createExercise(_ input: ExerciseInput) async throws -> Exercise {
        try await request(Exercise.self, "POST", "/v1/exercises", body: input)
    }

    func updateExercise(id: UUID, _ input: ExerciseInput) async throws -> Exercise {
        try await request(Exercise.self, "PATCH",
                          "/v1/exercises/\(escape(id.uuidString))", body: input)
    }

    /// **論理削除。** 記録が参照しているので消し切らない
    func deleteExercise(id: UUID) async throws {
        try await requestNoContent("DELETE", "/v1/exercises/\(escape(id.uuidString))")
    }

    /// その日の種目リストを全置換する（#242）。
    ///
    /// **追加・削除・並べ替えを分けない。** ドラッグ中の中間状態で順序が壊れる
    func replaceSessionExercises(
        sessionId: UUID, items: [SessionExerciseItemInput]
    ) async throws -> [SessionExercise] {
        // **塊（行）で送る**（#406）。exerciseIds だと同じ種目を2行並べられない
        struct Body: Encodable { let items: [SessionExerciseItemInput] }
        struct Response: Decodable { let items: [SessionExercise] }

        return try await request(
            Response.self, "PUT",
            "/v1/workout-sessions/\(escape(sessionId.uuidString))/exercises",
            body: Body(items: items)
        ).items
    }

    func updateSet(id: UUID, _ input: WorkoutSetInput) async throws -> WorkoutSet {
        try await request(WorkoutSet.self, "PATCH",
                          "/v1/workout-sets/\(escape(id.uuidString))", body: input)
    }

    func deleteSet(id: UUID) async throws {
        try await requestNoContent("DELETE", "/v1/workout-sets/\(escape(id.uuidString))")
    }

    /// その日1日ぶんの要約（#276）。
    ///
    /// **1回で取る。** 食事・筋トレ・体組成を別々に叩くと、カレンダーの日を
    /// 押すたびに3往復する
    func day(_ date: String) async throws -> DayDetail {
        try await request(DayDetail.self, "GET", "/v1/days/\(escape(date))")
    }

    /// 日別の達成フラグ（#248）。**記録が無い日も行として返る**
    func streaks(from: String, to: String) async throws -> [StreakDay] {
        struct Response: Decodable { let items: [StreakDay] }

        return try await request(
            Response.self, "GET", "/v1/streaks",
            query: [.init(name: "from", value: from), .init(name: "to", value: to)]
        ).items
    }

    // MARK: - 食事の下書き（要件 N-06 / ADR-0019）

    /// multipart/form-data の本文を組み立てる。
    ///
    /// **同じ名前を何度でも足せる。** 写真も店の候補も、配列は同じ名前を並べて送る。
    struct MultipartForm {
        let boundary = "physique-\(UUID().uuidString)"
        private var body = Data()

        mutating func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append(value)
            append("\r\n")
        }

        mutating func file(_ name: String, filename: String, type: String, data: Data) {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
            append("Content-Type: \(type)\r\n\r\n")
            body.append(data)
            append("\r\n")
        }

        func finish() -> Data {
            var out = body
            out.append(Data("--\(boundary)--\r\n".utf8))

            return out
        }

        private mutating func append(_ s: String) { body.append(Data(s.utf8)) }
    }

    /// 写真と一言から下書きを作る。**約1分後に提案が出る**ので、待たずに閉じてよい。
    ///
    /// 写真は `photos` を同じ名前で並べる（送った順が写真の番号になる）。
    /// 店の候補も同じく `places` を並べる。
    func createMealDraft(_ upload: MealDraftUpload) async throws -> MealAgentDraft {
        var form = MultipartForm()
        for (i, photo) in upload.photos.enumerated() {
            // **JPEG と申告する。** 呼ぶ側が JPEG に直している（HEIC はサーバが弾く）
            form.file("photos", filename: "photo\(i + 1).jpg", type: "image/jpeg", data: photo)
        }
        // RFC 3339（`2026-11-28T03:30:00Z`）。サーバは `time.RFC3339` で読む
        form.field("takenAt", upload.takenAt.formatted(.iso8601))
        for place in upload.places {
            form.field("places", place)
        }
        let note = upload.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty {
            form.field("note", note)
        }

        let data = try await sendMultipart(
            "/v1/meal-drafts", boundary: form.boundary, body: form.finish())

        do {
            return try JSONDecoder().decode(MealAgentDraft.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    /// 確認待ち（pending / running / proposed / failed）。新しい順
    func listMealDrafts() async throws -> [MealAgentDraft] {
        struct Response: Decodable { let items: [MealAgentDraft] }

        return try await request(Response.self, "GET", "/v1/meal-drafts").items
    }

    func mealDraft(id: UUID) async throws -> MealAgentDraft {
        try await request(MealAgentDraft.self, "GET", "/v1/meal-drafts/\(id.uuidString.lowercased())")
    }

    /// 一言・修正を足す。**`pending` に戻り、推定し直す**
    func addMealDraftMessage(id: UUID, body: String) async throws -> MealAgentDraft {
        struct Body: Encodable { let body: String }

        return try await request(
            MealAgentDraft.self, "POST",
            "/v1/meal-drafts/\(id.uuidString.lowercased())/messages",
            body: Body(body: body)
        )
    }

    // MARK: - 残りの PFC からの相談（N-09）

    /// 新しい順に 20 件
    func listMealConsults() async throws -> [MealConsult] {
        struct Response: Decodable { let items: [MealConsult] }

        return try await request(Response.self, "GET", "/v1/meal-consults").items
    }

    /// 相談を始める。**返事は 1〜2 分後**に届く（202）
    func createMealConsult(date: String, body: String, places: [String]) async throws -> MealConsult {
        struct Body: Encodable { let date: String; let body: String; let places: [String] }

        return try await request(
            MealConsult.self, "POST", "/v1/meal-consults",
            body: Body(date: date, body: body, places: places)
        )
    }

    func mealConsult(id: UUID) async throws -> MealConsult {
        try await request(MealConsult.self, "GET", "/v1/meal-consults/\(id.uuidString.lowercased())")
    }

    /// 相談を続ける。サーバがその時点の残りを添え直す
    func addMealConsultMessage(id: UUID, body: String) async throws -> MealConsult {
        struct Body: Encodable { let body: String }

        return try await request(
            MealConsult.self, "POST",
            "/v1/meal-consults/\(id.uuidString.lowercased())/messages",
            body: Body(body: body)
        )
    }

    /// 提案を確定して記録する。**直した値を送ってよい**
    func confirmMealDraft(id: UUID, items: [MealDraftItem]) async throws -> [Meal] {
        struct Body: Encodable { let items: [MealDraftItem] }
        struct Response: Decodable { let items: [Meal] }

        return try await request(
            Response.self, "POST",
            "/v1/meal-drafts/\(id.uuidString.lowercased())/confirm",
            body: Body(items: items)
        ).items
    }

    /// 破棄する。サーバは行を消さず `discarded` にする
    func discardMealDraft(id: UUID) async throws {
        try await requestNoContent("DELETE", "/v1/meal-drafts/\(id.uuidString.lowercased())")
    }

    // MARK: - 食事（要件 N-01 / N-02 / N-05）

    func listMeals(from: String, to: String) async throws -> [Meal] {
        struct Response: Decodable { let items: [Meal] }

        return try await request(
            Response.self, "GET", "v1/meals",
            query: [.init(name: "from", value: from), .init(name: "to", value: to)]
        ).items
    }

    func createMeal(_ input: MealInput) async throws -> Meal {
        try await request(Meal.self, "POST", "v1/meals", body: input)
    }

    /// 記録を直す。**時刻を変えると区分も付け直される**（サーバが導出する）
    func updateMeal(id: UUID, _ input: MealInput) async throws -> Meal {
        try await request(Meal.self, "PATCH", "v1/meals/\(id.uuidString.lowercased())", body: input)
    }

    func deleteMeal(id: UUID) async throws {
        try await requestNoContent("DELETE", "v1/meals/\(id.uuidString.lowercased())")
    }

    /// 過去の記録から候補を引く（要件 N-02）。
    /// **食品マスタを持たない**ので、記録がそのままマスタになる
    func mealSuggestions(query: String = "", limit: Int = 20) async throws -> [MealSuggestion] {
        struct Response: Decodable { let items: [MealSuggestion] }

        return try await request(
            Response.self, "GET", "v1/meals/suggestions",
            query: [.init(name: "q", value: query), .init(name: "limit", value: String(limit))]
        ).items
    }

    /// その日の摂取目標（要件 N-05）。
    /// **フェーズ未登録だと 422 になる。** 呼ぶ側で「まだ出せない」として扱う
    func dailyTargets(date: String) async throws -> DailyTargets {
        try await request(DailyTargets.self, "GET", "v1/targets/\(date)")
    }

    // MARK: - 食品マスタ（要件 N-02 / ADR-0017）

    /// よく使う順。**引数つきの項目は components が入る**
    func foodItems(query: String = "") async throws -> [FoodItem] {
        struct Response: Decodable { let items: [FoodItem] }

        var q: [URLQueryItem] = []
        if !query.isEmpty { q.append(URLQueryItem(name: "q", value: query)) }

        return try await request(Response.self, "GET", "v1/food-items", query: q).items
    }

    func createFoodItem(_ input: FoodItemInput) async throws -> FoodItem {
        try await request(FoodItem.self, "POST", "v1/food-items", body: input)
    }

    /// 直す。**構成はまるごと置き換わる**
    func updateFoodItem(id: UUID, _ input: FoodItemInput) async throws -> FoodItem {
        try await request(FoodItem.self, "PATCH",
                          "v1/food-items/\(id.uuidString.lowercased())", body: input)
    }

    /// 使った回数を1つ増やす。一覧の並び順に効く。
    ///
    /// **失敗しても呼ぶ側は握ってよい。** 並び順が変わらないだけで、
    /// 入力そのものは済んでいる
    func markFoodItemUsed(id: UUID) async throws {
        try await requestNoContent("POST", "v1/food-items/\(id.uuidString.lowercased())/used")
    }

    func deleteFoodItem(id: UUID) async throws {
        try await requestNoContent("DELETE", "v1/food-items/\(id.uuidString.lowercased())")
    }

    /// 計画のフェーズ（P-01）。グラフに重ねる分だけ読む
    func planPhases() async throws -> [PlanPhase] {
        try await request(PlanPhases.self, "GET", "v1/plan").phases
    }

    // MARK: - 自由メモ（G-01 / #414）

    func memo() async throws -> Memo {
        try await request(Memo.self, "GET", "v1/memo")
    }

    /// 本文を丸ごと置き換える
    func putMemo(_ body: String) async throws -> Memo {
        struct Input: Encodable { let body: String }

        return try await request(Memo.self, "PUT", "v1/memo", body: Input(body: body))
    }

    /// 手で決めた摂取目標（要件 N-05）。設定していなければ nil
    func manualTargets() async throws -> ManualTargets? {
        struct Response: Decodable { let targets: ManualTargets? }

        return try await request(Response.self, "GET", "v1/targets/manual").targets
    }

    func putManualTargets(_ input: ManualTargets) async throws -> ManualTargets {
        try await request(ManualTargets.self, "PUT", "v1/targets/manual", body: input)
    }

    /// 消すと自動計算（A-02）に戻る
    func deleteManualTargets() async throws {
        try await requestNoContent("DELETE", "v1/targets/manual")
    }

    // MARK: - 体組成（要件 B-02 / B-03 / B-06）

    func listDailyMetrics(from: String, to: String) async throws -> [DailyMetrics] {
        struct Response: Decodable { let items: [DailyMetrics] }

        return try await request(
            Response.self, "GET", "v1/daily",
            query: [.init(name: "from", value: from), .init(name: "to", value: to)]
        ).items
    }

    func putDailyMetrics(_ input: DailyMetricsInput) async throws -> DailyMetrics {
        try await request(DailyMetrics.self, "PUT", "v1/daily", body: input)
    }

    /// 直近の周囲長。記録が無ければ nil（初回は無いのが正常）。
    func latestMeasurement() async throws -> BodyMeasurement? {
        struct Response: Decodable { let measurement: BodyMeasurement? }

        return try await request(Response.self, "GET", "v1/measurements/latest").measurement
    }

    func putMeasurement(_ input: BodyMeasurementInput) async throws -> BodyMeasurement {
        try await request(BodyMeasurement.self, "PUT", "v1/measurements", body: input)
    }

    // MARK: - 内部

    /// `-._~` は RFC 3986 の unreserved。**逃がさない。**
    /// UUID のハイフンまで `%2D` になると、ログもエラー文も読めなくなる
    private static let pathSafe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    private func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: Self.pathSafe) ?? s
    }

    /// 本文を返さない経路（204）。読もうとすると decoding で落ちる
    private func requestNoContent(_ method: String, _ path: String) async throws {
        _ = try await sendRequest(method, path, query: [], body: Optional<Never>.none)
    }

    private func request<T: Decodable>(
        _ type: T.Type,
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: (some Encodable)? = Optional<String>.none
    ) async throws -> T {
        let data = try await sendRequest(method, path, query: query, body: body)

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding(error)
        }
    }

    /// 送って本文をそのまま返す。**デコードしない** ——
    /// 204 のように本文が無い応答もあるため、解釈は呼ぶ側に任せる
    /// multipart の送信（#253）。**JSON の経路と分ける。**
    /// 本文の組み立て方が違うだけなので、エラーの扱いは同じにする
    private func sendMultipart(
        _ path: String, boundary: String, body: Data
    ) async throws -> Data {
        guard let url = URLComponents(
            url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false
        )?.url else {
            throw APIError.transport(URLError(.badURL))
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        if let token = try await tokenProvider?() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)",
                     forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await transport.send(req)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.transport(error)
        }

        guard (200..<300).contains(http.statusCode) else {
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            throw APIError.http(status: http.statusCode, problem: problem, path: url.path)
        }

        return data
    }

    private func sendRequest(
        _ method: String,
        _ path: String,
        query: [URLQueryItem],
        body: (some Encodable)?
    ) async throws -> Data {
        var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        if !query.isEmpty {
            components?.queryItems = query
        }
        guard let url = components?.url else {
            throw APIError.transport(URLError(.badURL))
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        if let token = try await tokenProvider?() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                req.httpBody = try JSONEncoder().encode(body)
            } catch {
                throw APIError.decoding(error)
            }
        }

        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await transport.send(req)
        } catch let e as APIError {
            throw e
        } catch {
            throw APIError.transport(error)
        }

        guard (200..<300).contains(http.statusCode) else {
            // problem+json で返ってこないこともある（LB の 502 など）。
            // そこで落ちるとエラーの原因が「解釈できない」にすり替わる
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            throw APIError.http(
                status: http.statusCode, problem: problem,
                path: url.path
            )
        }

        return data
    }
}
