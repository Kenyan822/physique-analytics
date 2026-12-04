import Foundation
import Testing

@testable import PhysiqueCore

/// 同じ日に同じ種目を別の塊（行）として並べる（#406）。
///
/// 最初にベンチ、最後にもう一度軽くベンチ —— 2つの行に分かれて残る。
/// セットはどの行（塊）のものかを持って保存する。
private let base = URL(string: "http://api.test")!
private let bench = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
private let dips = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
private let block1 = UUID(uuidString: "bbbbbbbb-0000-0000-0000-000000000001")!
private let block2 = UUID(uuidString: "bbbbbbbb-0000-0000-0000-000000000002")!
private let block3 = UUID(uuidString: "bbbbbbbb-0000-0000-0000-000000000003")!

private let exercises = #"""
{"items":[
  {"id":"22222222-2222-2222-2222-222222222222","name":"ベンチプレス","muscleGroup":"胸"},
  {"id":"33333333-3333-3333-3333-333333333333","name":"ディップス","muscleGroup":"胸"}]}
"""#

private let emptySession = #"""
{"items":[{"id":"55555555-5555-5555-5555-555555555555","date":"2026-10-08","sets":[],"exercises":[]}]}
"""#

/// ベンチ → ディップス → ベンチ。1つ目のベンチに 1・3、2つ目に 2。
/// set_no 3 は塊ができる前に記録した（null）ので、最初のベンチの行に出る
private let twoBenches = #"""
{"items":[{"id":"55555555-5555-5555-5555-555555555555","date":"2026-10-08",
 "exercises":[
   {"id":"bbbbbbbb-0000-0000-0000-000000000001","exerciseId":"22222222-2222-2222-2222-222222222222",
    "exerciseName":"ベンチプレス","muscleGroup":"胸","itemOrder":1},
   {"id":"bbbbbbbb-0000-0000-0000-000000000002","exerciseId":"33333333-3333-3333-3333-333333333333",
    "exerciseName":"ディップス","muscleGroup":"胸","itemOrder":2},
   {"id":"bbbbbbbb-0000-0000-0000-000000000003","exerciseId":"22222222-2222-2222-2222-222222222222",
    "exerciseName":"ベンチプレス","muscleGroup":"胸","itemOrder":3}],
 "sets":[
  {"id":"77777777-0000-0000-0000-000000000001","sessionId":"55555555-5555-5555-5555-555555555555",
   "exerciseId":"22222222-2222-2222-2222-222222222222","sessionExerciseId":"bbbbbbbb-0000-0000-0000-000000000001",
   "setNo":1,"weightKg":80,"reps":8,"rir":2},
  {"id":"77777777-0000-0000-0000-000000000002","sessionId":"55555555-5555-5555-5555-555555555555",
   "exerciseId":"22222222-2222-2222-2222-222222222222","sessionExerciseId":"bbbbbbbb-0000-0000-0000-000000000003",
   "setNo":2,"weightKg":50,"reps":12,"rir":3},
  {"id":"77777777-0000-0000-0000-000000000003","sessionId":"55555555-5555-5555-5555-555555555555",
   "exerciseId":"22222222-2222-2222-2222-222222222222",
   "setNo":3,"weightKg":80,"reps":7,"rir":1}]}]}
"""#

/// 種目リストが空で、セットだけある日（塊が無い）
private let setsWithoutList = #"""
{"items":[{"id":"55555555-5555-5555-5555-555555555555","date":"2026-10-08","exercises":[],
 "sets":[
  {"id":"77777777-0000-0000-0000-000000000001","sessionId":"55555555-5555-5555-5555-555555555555",
   "exerciseId":"22222222-2222-2222-2222-222222222222","setNo":1,"weightKg":80,"reps":8,"rir":2}]}]}
"""#

@MainActor
private func model(_ sessions: String) async -> (LogModel, FakeTransport) {
    let t = FakeTransport()
    t.responses = [
        (Data(exercises.utf8), 200),
        (Data(sessions.utf8), 200),
        (Data(#"{"date":"2026-10-08"}"#.utf8), 200),
    ]
    let m = LogModel(api: APIClient(baseURL: base, transport: t),
                     queue: PendingQueue(store: MemoryPendingStore()),
                     date: "2026-10-08", today: "2026-10-08")
    await m.load()

    return (m, t)
}

private func json(_ req: URLRequest?) -> [String: Any] {
    guard let data = req?.httpBody else { return [:] }

    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

@Suite("同じ種目を別の塊として並べる")
@MainActor
struct BlockTests {
    @Test("**既にある種目を足すと、新しい行になる**")
    func addsSecondRow() async {
        let (m, t) = await model(emptySession)
        t.responses = [(Data(#"{"items":[]}"#.utf8), 200)]

        await m.addExercise(bench)
        await m.addExercise(dips)
        await m.addExercise(bench)

        #expect(m.rows.map(\.exerciseId) == [bench, dips, bench])
        #expect(m.rows[0].id != m.rows[2].id)
        // 足した行は開く。**1つ目のベンチも開いたまま**
        #expect(m.openRowIds.contains(m.rows[0].id))
        #expect(m.openRowIds.contains(m.rows[2].id))
    }

    @Test("**行は塊の id つきで全置換する**")
    func sendsItems() async {
        let (m, t) = await model(emptySession)
        t.responses = [(Data(#"{"items":[]}"#.utf8), 200)]
        await m.addExercise(bench)
        await m.addExercise(bench)

        let req = try! #require(t.requests.last { $0.httpMethod == "PUT" })
        let items = try! #require(json(req)["items"] as? [[String: Any]])
        #expect(items.map { ($0["exerciseId"] as? String).flatMap(UUID.init(uuidString:)) } == [bench, bench])
        #expect(items.map { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) } == m.rows.map(\.id))
        #expect(json(req)["exerciseIds"] == nil)
    }

    @Test("**読み込むと塊ごとの行にセットが分かれる**。塊の無いセットは最初の行")
    func splitsSetsByBlock() async {
        let (m, _) = await model(twoBenches)

        #expect(m.rows.map(\.id) == [block1, block2, block3])
        #expect(m.sets(inRow: block1).map(\.setNo) == [1, 3])
        #expect(m.sets(inRow: block3).map(\.setNo) == [2])
        // 種目としては3セット（印や分析は種目で見る）
        #expect(m.sets(of: bench).count == 3)

        m.openRowIds = [block3]
        #expect(m.drafts(of: block3).filter(\.recorded).map(\.weightText) == ["50"])
        // **表示番号は行ごとに 1 から**
        #expect(m.drafts(of: block3).map(\.displayNo) == [1, 2])
    }

    @Test("**セットはその行の塊に入れて送る。番号は種目の中で通し**")
    func savesIntoBlock() async {
        let (m, t) = await model(twoBenches)
        m.openRowIds = [block3]
        let id = try! #require(m.drafts(of: block3).last { !$0.recorded }?.id)
        m.setWeight("50", for: id)
        m.setReps("10", for: id)
        t.responses = [(Data("{}".utf8), 201)]

        await m.commitDraft(id)

        let req = try! #require(t.requests.last { $0.httpMethod == "POST" })
        #expect((json(req)["sessionExerciseId"] as? String).flatMap(UUID.init(uuidString:)) == block3)
        // set_no はその日・その種目で一意。行ごとに 1 から振ると、1つ目の行の 1 と衝突する。
        // 開いている空行がそれぞれ番号を取るので、飛ぶことはある（飛んでも表示は 1 から）
        let setNo = try! #require(json(req)["setNo"] as? Int)
        #expect(setNo > 3)
        #expect(m.sets(inRow: block3).count == 2)
    }

    @Test("**保存していない行（リストが空の日）は塊を送らない**")
    func noBlockForUnsavedRow() async {
        let (m, t) = await model(setsWithoutList)
        let row = try! #require(m.rows.first)
        m.openRowIds = [row.id]
        let id = try! #require(m.drafts(of: row.id).last { !$0.recorded }?.id)
        m.setWeight("80", for: id)
        m.setReps("6", for: id)
        t.responses = [(Data("{}".utf8), 201)]

        await m.commitDraft(id)

        let req = try! #require(t.requests.last { $0.httpMethod == "POST" })
        #expect(json(req)["sessionExerciseId"] == nil)
    }

    @Test("**リストが空の日に種目を足すと、記録のある行は id 無しで送り、応答の id に置き換える**")
    func replacesProvisionalIds() async {
        let (m, t) = await model(setsWithoutList)
        let saved = #"""
        {"items":[
          {"id":"bbbbbbbb-0000-0000-0000-000000000001","exerciseId":"22222222-2222-2222-2222-222222222222",
           "exerciseName":"ベンチプレス","muscleGroup":"胸","itemOrder":1},
          {"id":"bbbbbbbb-0000-0000-0000-000000000002","exerciseId":"33333333-3333-3333-3333-333333333333",
           "exerciseName":"ディップス","muscleGroup":"胸","itemOrder":2}]}
        """#
        t.responses = [(Data(saved.utf8), 200)]

        await m.addExercise(dips)

        let req = try! #require(t.requests.last { $0.httpMethod == "PUT" })
        let items = try! #require(json(req)["items"] as? [[String: Any]])
        #expect(items.first?["id"] == nil)
        #expect(m.rows.map(\.id) == [block1, block2])
        // 開いていた状態も新しい id に移る
        #expect(m.openRowIds.contains(block1))
        // 塊の無いセットは最初のベンチの行に出る（サーバもそこに埋める）
        #expect(m.sets(inRow: block1).count == 1)
    }

    @Test("**前回が2つの塊なら、今日の行の順に初期値を入れる**（T-02）")
    func prefillsByBlock() async {
        let (m, t) = await model(emptySession)
        t.responses = [(Data(#"{"items":[]}"#.utf8), 200)]
        await m.addExercise(bench)
        await m.addExercise(bench)

        let last = #"""
        {"exerciseId":"22222222-2222-2222-2222-222222222222","date":"2026-10-01","sets":[
          {"id":"88888888-0000-0000-0000-000000000001","sessionId":"66666666-6666-6666-6666-666666666666",
           "exerciseId":"22222222-2222-2222-2222-222222222222","sessionExerciseId":"cccccccc-0000-0000-0000-000000000001",
           "setNo":1,"weightKg":80,"reps":8,"rir":2},
          {"id":"88888888-0000-0000-0000-000000000002","sessionId":"66666666-6666-6666-6666-666666666666",
           "exerciseId":"22222222-2222-2222-2222-222222222222","sessionExerciseId":"cccccccc-0000-0000-0000-000000000002",
           "setNo":2,"weightKg":50,"reps":12,"rir":3}]}
        """#
        t.responses = [(Data(last.utf8), 200)]

        await m.loadLast(for: bench)

        #expect(m.drafts(of: m.rows[0].id).last?.weightText == "80")
        #expect(m.drafts(of: m.rows[1].id).last?.weightText == "50")
    }
}
