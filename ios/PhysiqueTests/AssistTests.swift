import Foundation
import Testing

@testable import PhysiqueCore

/// 自重の種目の「加重 / 補助」（#405）。
///
/// **どちらも正の数で打つ。** 補助（アシストマシン）は負にして送る。
/// 挙上重量はサーバが「その日の体重 + weightKg」で出す。
private let base = URL(string: "http://api.test")!
private let pull = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

private let exercises = #"""
{"items":[{"id":"44444444-4444-4444-4444-444444444444","name":"懸垂","muscleGroup":"広背筋"}]}
"""#

private let emptySession = #"""
{"items":[{"id":"55555555-5555-5555-5555-555555555555","date":"2026-10-08","sets":[],"exercises":[]}]}
"""#

/// 補助 20kg で 1 セット記録済み
private let assistedSession = #"""
{"items":[{"id":"55555555-5555-5555-5555-555555555555","date":"2026-10-08","exercises":[],
 "sets":[
  {"id":"77777777-0000-0000-0000-000000000001","sessionId":"55555555-5555-5555-5555-555555555555",
   "exerciseId":"44444444-4444-4444-4444-444444444444","setNo":1,"weightKg":-20,
   "bodyweight":true,"reps":8,"rir":2}]}]}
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

private func lastWith(_ sets: String) -> String {
    #"{"exerciseId":"44444444-4444-4444-4444-444444444444","date":"2026-10-01","sets":[\#(sets)]}"#
}

private func set(_ no: Int, _ kg: Double, bodyweight: Bool, reps: Int = 8) -> String {
    #"{"id":"\#(UUID().uuidString)","sessionId":"66666666-6666-6666-6666-666666666666","exerciseId":"44444444-4444-4444-4444-444444444444","setNo":\#(no),"weightKg":\#(kg),"bodyweight":\#(bodyweight),"reps":\#(reps),"rir":2}"#
}

@Suite("自重の加重と補助")
@MainActor
struct AssistTests {
    @Test("**記録済みの補助は「補助」で正の数として出る**")
    func showsRecordedAssist() async {
        let (m, _) = await model(assistedSession)
        m.openExerciseIds = [pull]

        let d = try! #require(m.drafts.first { $0.recorded })
        #expect(d.bodyweight)
        #expect(d.assist)
        #expect(d.weightText == "20")
        #expect(d.signedWeightKg == -20)
    }

    @Test("**補助で打つと負にして送る**")
    func sendsNegative() async {
        let (m, t) = await model(emptySession)
        m.openExerciseIds = [pull]
        let id = try! #require(m.drafts.last?.id)
        m.setBodyweight(true, for: id)
        m.setAssist(true, for: id)
        m.setWeight("20", for: id)
        m.setReps("8", for: id)
        t.responses = [(Data(set(1, -20, bodyweight: true).utf8), 201)]

        await m.commitDraft(id)

        let req = try! #require(t.requests.last { $0.httpMethod == "POST" })
        let body = try! JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        #expect(body["weightKg"] as? Double == -20)
        #expect(body["bodyweight"] as? Bool == true)
    }

    @Test("加重なら正のまま送る")
    func sendsPositive() async {
        let (m, t) = await model(emptySession)
        m.openExerciseIds = [pull]
        let id = try! #require(m.drafts.last?.id)
        m.setBodyweight(true, for: id)
        m.setWeight("10", for: id)
        m.setReps("5", for: id)
        t.responses = [(Data(set(1, 10, bodyweight: true).utf8), 201)]

        await m.commitDraft(id)

        let req = try! #require(t.requests.last { $0.httpMethod == "POST" })
        let body = try! JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        #expect(body["weightKg"] as? Double == 10)
    }

    @Test("**自重をやめると補助も外れる。** 自重でない負の重さは無い")
    func bodyweightOffClearsAssist() async {
        let (m, _) = await model(emptySession)
        m.openExerciseIds = [pull]
        let id = try! #require(m.drafts.last?.id)
        m.setBodyweight(true, for: id)
        m.setAssist(true, for: id)

        m.setBodyweight(false, for: id)

        #expect(m.drafts.last?.assist == false)
    }

    @Test("記録済みの補助を加重に直すと PATCH で正にする")
    func togglesRecorded() async {
        let (m, t) = await model(assistedSession)
        m.openExerciseIds = [pull]
        let id = try! #require(m.drafts.first { $0.recorded }?.id)
        t.responses = [(Data(set(1, 20, bodyweight: true).utf8), 200)]

        m.setAssist(false, for: id)
        // PATCH は Task で飛ぶ。届くまで待つ
        for _ in 0..<50 where !t.requests.contains(where: { $0.httpMethod == "PATCH" }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let req = try! #require(t.requests.last { $0.httpMethod == "PATCH" })
        let body = try! JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        #expect(body["weightKg"] as? Double == 20)
    }

    @Test("**前回の表示で補助と加重が分かる**（T-02）")
    func lastSummaryShowsAssist() async {
        let (m, t) = await model(emptySession)
        let sets = [set(1, -20, bodyweight: true), set(2, 10, bodyweight: true, reps: 5),
                    set(3, 0, bodyweight: true, reps: 12)].joined(separator: ",")
        t.responses = [(Data(lastWith(sets).utf8), 200)]

        await m.loadLast(for: pull)

        #expect(m.lastSummary(of: pull) == "10/1(木)  補助20×8 / 自重+10×5 / 自重×12")
    }

    @Test("**前回が補助なら、初期値も補助で入る**（T-02）")
    func prefillsAssist() async {
        let (m, t) = await model(emptySession)
        m.openExerciseIds = [pull]
        t.responses = [(Data(lastWith(set(1, -20, bodyweight: true)).utf8), 200)]

        await m.loadLast(for: pull)

        let d = try! #require(m.drafts.last)
        #expect(d.bodyweight)
        #expect(d.assist)
        #expect(d.weightText == "20")
    }
}
