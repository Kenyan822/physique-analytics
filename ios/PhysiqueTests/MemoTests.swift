import Foundation
import Testing

@testable import PhysiqueCore

private let base = URL(string: "http://api.test")!

@Suite("自由メモ（G-01 / #414）")
@MainActor
struct MemoModelTests {
    private func defaults() -> UserDefaults {
        let name = "memo-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)

        return d
    }

    @Test("開くとサーバのメモが出る")
    func loads() async {
        let t = FakeTransport(json: #"{"body":"火木土","updatedAt":"2026-12-05T16:18:46.740571+09:00"}"#)
        let m = MemoModel(api: APIClient(baseURL: base, transport: t), defaults: defaults())

        await m.load()

        #expect(t.requests.first?.url?.path == "/v1/memo")
        #expect(m.text == "火木土")
        #expect(m.savedAt != nil)
    }

    @Test("書いたら PUT で丸ごと送り、送れたら下書きを消す")
    func savesOnFlush() async throws {
        let t = FakeTransport(json: #"{"body":""}"#)
        let d = defaults()
        let m = MemoModel(api: APIClient(baseURL: base, transport: t), defaults: d)
        await m.load()

        t.responses = [(Data(#"{"body":"懸垂 補助20→15","updatedAt":"2026-12-05T16:20:00+09:00"}"#.utf8), 200)]
        m.edit("懸垂 補助20→15")
        await m.flush()

        let put = try #require(t.requests.last)
        #expect(put.httpMethod == "PUT")
        let sent = try JSONSerialization.jsonObject(with: put.httpBody ?? Data()) as? [String: String]
        #expect(sent?["body"] == "懸垂 補助20→15")
        #expect(m.hasUnsent == false)
    }

    @Test("**送れなくても書いた内容は端末に残り、次に開いたときに送り直す**")
    func keepsDraftOffline() async throws {
        let t = FakeTransport(json: #"{"body":"古い"}"#)
        let d = defaults()
        let m = MemoModel(api: APIClient(baseURL: base, transport: t), defaults: d)
        await m.load()

        t.error = URLError(.notConnectedToInternet)
        m.edit("電波の無いジムで書いた")
        await m.flush()
        #expect(m.hasUnsent)

        // アプリを開き直す。サーバには古い本文しか無い
        let t2 = FakeTransport(json: #"{"body":"電波の無いジムで書いた"}"#)
        let m2 = MemoModel(api: APIClient(baseURL: base, transport: t2), defaults: d)
        await m2.load()

        #expect(m2.text == "電波の無いジムで書いた")
        let put = try #require(t2.requests.first { $0.httpMethod == "PUT" })
        let sent = try JSONSerialization.jsonObject(with: put.httpBody ?? Data()) as? [String: String]
        #expect(sent?["body"] == "電波の無いジムで書いた")
        #expect(m2.hasUnsent == false)
    }

    @Test("変えていなければ送らない")
    func noChangeNoPut() async {
        let t = FakeTransport(json: #"{"body":"同じ"}"#)
        let m = MemoModel(api: APIClient(baseURL: base, transport: t), defaults: defaults())
        await m.load()

        m.edit("同じ")
        await m.flush()

        #expect(t.requests.allSatisfy { $0.httpMethod != "PUT" })
    }
}
