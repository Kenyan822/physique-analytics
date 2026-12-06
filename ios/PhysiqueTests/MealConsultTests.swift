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

/// 応答を返す前に `hook` を挟める通信。送信や取得の途中で利用者が操作した場合を作る
private final class HookTransport: HTTPTransport, @unchecked Sendable {
    var responses: [(Data, Int)]
    var hook: (@Sendable (URLRequest) async -> Void)?

    init(_ responses: [(String, Int)]) {
        self.responses = responses.map { (Data($0.0.utf8), $0.1) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, status) = responses.removeFirst()
        await hook?(request)
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!

        return (data, http)
    }
}

/// 開いた日の相談が無い状態まで読み込んだモデル
@MainActor
private func loadedModel(_ client: APIClient, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) async -> MealConsultModel {
    let model = MealConsultModel(api: client, date: "2026-12-06", sleep: sleep)
    await model.load()

    return model
}

private let emptyList = (#"{"items":[]}"#, 200)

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
            emptyList,
            (consultJSON(status: "pending", reply: false), 202),
            (consultJSON(status: "pending"), 202),
        ])
        let model = await loadedModel(client)
        model.places = ["コンビニA"]

        model.message = "  夜ご飯どうしよう "
        await model.send()
        #expect(model.message.isEmpty)
        #expect(model.consult?.status == .pending)

        model.message = "牛丼屋Bなら？"
        await model.send()

        #expect(t.requests.count == 3)
        #expect(t.requests[1].url?.path == "/v1/meal-consults")
        let first = try bodyJSON(t.requests[1])
        #expect(first["date"] as? String == "2026-12-06")
        #expect(first["body"] as? String == "夜ご飯どうしよう")
        #expect(first["places"] as? [String] == ["コンビニA"])
        #expect(t.requests[2].url?.path == "/v1/meal-consults/\(consultID)/messages")
    }

    @Test("送れなかったら打った文を消さない")
    func sendFailureKeepsText() async {
        let (client, _) = api([emptyList, (#"{"title":"だめ","status":500}"#, 500)])
        let model = await loadedModel(client)

        model.message = "夜ご飯どうしよう"
        await model.send()

        #expect(model.message == "夜ご飯どうしよう")
        #expect(model.errorMessage != nil)
    }

    @Test("返事を考えている間だけ取り直し、返事が来たら止まる")
    func pollUntilAnswered() async {
        let (client, t) = api([
            emptyList,
            (consultJSON(status: "pending", reply: false), 202),
            (consultJSON(status: "running", reply: false), 200),
            (consultJSON(status: "answered"), 200),
        ])
        let model = await loadedModel(client)
        model.message = "夜"
        await model.send()

        await model.pollWhileThinking()

        #expect(model.consult?.status == .answered)
        #expect(t.requests.count == 4)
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

    @Test("上限はサーバと同じくコードポイントで数える")
    func limitCountsScalars() async {
        let (client, _) = api([emptyList])
        let model = await loadedModel(client)

        // 見た目は 600 文字、コードポイントでは 1200
        model.message = String(repeating: "e\u{301}", count: 600)

        #expect(!model.canSend)
    }

    @Test("読み込みが済むまで送れない（既にある相談を上書きしない）")
    func waitsForLoad() async {
        let (client, _) = api([emptyList])
        let model = MealConsultModel(api: client, date: "2026-12-06")
        model.message = "夜ご飯どうしよう"

        #expect(!model.canSend)
        await model.load()
        #expect(model.canSend)
    }

    @Test("送っている間に新しい相談へ切り替えたら、古い結果を戻さない")
    func startNewDuringSend() async {
        let t = HookTransport([emptyList, (#"{"items":[\#(consultJSON())]}"#, 200), (consultJSON(status: "pending"), 202)])
        let model = await loadedModel(APIClient(baseURL: base, transport: t))
        await model.load()
        t.hook = { _ in await MainActor.run { model.startNew() } }

        model.message = "続き"
        await model.send()

        #expect(model.consult == nil)
    }

    @Test("送っている間に打ち直した文は消さない")
    func editDuringSend() async {
        let t = HookTransport([emptyList, (consultJSON(status: "pending", reply: false), 202)])
        let model = await loadedModel(APIClient(baseURL: base, transport: t))
        t.hook = { _ in await MainActor.run { model.message = "朝食" } }

        model.message = "夕食"
        await model.send()

        #expect(model.message == "朝食")
        #expect(model.consult != nil)
    }

    @Test("取り直しの途中で相談が変わったら、その結果は捨てる")
    func stalePollIsDropped() async {
        let t = HookTransport([emptyList, (consultJSON(status: "pending", reply: false), 202), (consultJSON(status: "answered"), 200)])
        let model = await loadedModel(APIClient(baseURL: base, transport: t))
        model.message = "夜"
        await model.send()
        t.hook = { _ in await MainActor.run { model.startNew() } }

        await model.pollWhileThinking()

        #expect(model.consult == nil)
    }

    @Test("取り直しに一度失敗しても、続けて取り直す")
    func pollRetriesAfterError() async {
        let (client, _) = api([
            emptyList,
            (consultJSON(status: "pending", reply: false), 202),
            (#"{"title":"だめ","status":500}"#, 500),
            (consultJSON(status: "answered"), 200),
        ])
        let model = await loadedModel(client)
        model.message = "夜"
        await model.send()

        await model.pollWhileThinking()

        #expect(model.consult?.status == .answered)
        #expect(model.errorMessage == nil)
    }
}
