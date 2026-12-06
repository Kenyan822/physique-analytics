import Foundation
import Testing

@testable import PhysiqueCore

private let base = URL(string: "http://api.test")!
private let consultID = "22222222-2222-4222-8222-222222222222"

/// 返事まで済んだ相談。値は公開してよい架空のもの（ADR-0002）
private func consultJSON(status: String = "answered", date: String = "2026-12-06", reply: Bool = true) -> String {
    let assistant = reply ? #"""
    ,{"id":"33333333-3333-4333-8333-333333333333","role":"assistant","body":"コンビニAならこれ",
      "suggestions":[{"title":"コンビニA + プロテイン","place":"コンビニA",
        "items":[{"name":"サラダチキン","source":"chain","qty":"1個","kcal":120.5,"proteinG":25,"fatG":1.5,"carbG":0.5},
                 {"name":"プロテイン","source":"own","proteinG":24},
                 {"name":"謎の品","source":"vending"}],
        "total":{"kcal":230.5,"proteinG":49,"fatG":2.5,"carbG":2.5},"note":"公式の表"}],
      "createdAt":"2026-12-06T10:01:00Z"}
    """# : ""

    return #"""
    {"id":"\#(consultID)","date":"\#(date)","status":"\#(status)","placeCandidates":["コンビニA"],"error":null,
     "messages":[{"id":"44444444-4444-4444-8444-444444444444","role":"user","body":"夜ご飯どうしよう",
                  "remaining":{"kcal":800,"proteinG":40,"fatG":20,"carbG":90},"createdAt":"2026-12-06T10:00:00Z"}\#(assistant)],
     "createdAt":"2026-12-06T10:00:00Z","updatedAt":"2026-12-06T10:01:00Z"}
    """#
}

private func api(_ responses: [(String, Int)]) -> (APIClient, FakeTransport) {
    let t = FakeTransport()
    t.responses = responses.map { (Data($0.0.utf8), $0.1) }

    return (APIClient(baseURL: base, transport: t), t)
}

private func bodyJSON(_ r: URLRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: Any])
}

@Suite("残りの PFC からの相談（N-09）")
@MainActor
struct MealConsultTests {
    @Test("返事と提案を読める。知らない出所でも落ちない")
    func decode() throws {
        let c = try JSONDecoder().decode(MealConsult.self, from: Data(consultJSON().utf8))

        #expect(c.status == .answered)
        #expect(c.messages.first?.remaining?.proteinG == 40)
        let s = try #require(c.messages.last?.suggestions?.first)
        #expect(s.items.map(\.source) == [.chain, .own, .unknown])
        // kcal は小数のこともある（品目の合計を足し直すため）
        #expect(s.total.kcal == 230.5)
    }

    @Test("開いた日の一番新しい相談を出す")
    func loadPicksTheDay() async {
        let other = consultJSON(date: "2026-12-05").replacingOccurrences(of: consultID, with: "55555555-5555-4555-8555-555555555555")
        let (client, _) = api([(#"{"items":[\#(consultJSON()),\#(other)]}"#, 200)])
        let model = MealConsultModel(api: client, date: "2026-12-06")

        await model.load()

        #expect(model.consult?.id.uuidString.lowercased() == consultID)
    }

    @Test("その日の相談が無ければ空で始める")
    func loadEmpty() async {
        let (client, _) = api([(#"{"items":[\#(consultJSON(date: "2026-12-05"))]}"#, 200)])
        let model = MealConsultModel(api: client, date: "2026-12-06")

        await model.load()

        #expect(model.consult == nil)
    }

    @Test("最初は相談を作り、続きは同じ相談に足す")
    func sendCreatesThenAppends() async throws {
        let (client, t) = api([
            (consultJSON(status: "pending", reply: false), 202),
            (consultJSON(status: "pending"), 202),
        ])
        let model = MealConsultModel(api: client, date: "2026-12-06")
        model.places = ["コンビニA"]

        model.message = "  夜ご飯どうしよう "
        await model.send()
        #expect(model.message.isEmpty)
        #expect(model.consult?.status == .pending)

        model.message = "牛丼屋Bなら？"
        await model.send()

        #expect(t.requests.count == 2)
        #expect(t.requests[0].url?.path == "/v1/meal-consults")
        let first = try bodyJSON(t.requests[0])
        #expect(first["date"] as? String == "2026-12-06")
        #expect(first["body"] as? String == "夜ご飯どうしよう")
        #expect(first["places"] as? [String] == ["コンビニA"])
        #expect(t.requests[1].url?.path == "/v1/meal-consults/\(consultID)/messages")
    }

    @Test("送れなかったら打った文を消さない")
    func sendFailureKeepsText() async {
        let (client, _) = api([(#"{"title":"だめ","status":500}"#, 500)])
        let model = MealConsultModel(api: client, date: "2026-12-06")

        model.message = "夜ご飯どうしよう"
        await model.send()

        #expect(model.message == "夜ご飯どうしよう")
        #expect(model.errorMessage != nil)
    }

    @Test("返事を考えている間だけ取り直し、返事が来たら止まる")
    func pollUntilAnswered() async {
        let (client, t) = api([
            (consultJSON(status: "pending", reply: false), 202),
            (consultJSON(status: "running", reply: false), 200),
            (consultJSON(status: "answered"), 200),
        ])
        let model = MealConsultModel(api: client, date: "2026-12-06", sleep: { _ in })
        model.message = "夜"
        await model.send()

        await model.pollWhileThinking()

        #expect(model.consult?.status == .answered)
        #expect(t.requests.count == 3)
    }

    @Test("新しい相談を始めると、次に送るときに作り直す")
    func startNew() async {
        let (client, t) = api([(#"{"items":[\#(consultJSON())]}"#, 200), (consultJSON(status: "pending", reply: false), 202)])
        let model = MealConsultModel(api: client, date: "2026-12-06")
        await model.load()

        model.startNew()
        model.message = "別の相談"
        await model.send()

        #expect(t.requests.last?.url?.path == "/v1/meal-consults")
    }
}
