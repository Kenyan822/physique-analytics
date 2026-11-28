import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import PhysiqueCore

private let base = URL(string: "http://api.test")!
private let draftID = "11111111-1111-4111-8111-111111111111"

/// 提案まで済んだ下書き。値は公開してよい架空のもの（ADR-0002）
private let proposed = #"""
{"id":"11111111-1111-4111-8111-111111111111","date":"2026-11-28","at":"12:30",
 "status":"proposed","placeCandidates":["定食屋A","カフェB"],
 "proposal":{"place":"定食屋A",
   "items":[{"name":"からあげ定食","qty":"1人前","kcal":850,"proteinG":38.5,"fatG":40,"carbG":90,
             "options":["ご飯大盛り"]},
            {"name":"味噌汁","kcal":40,"proteinG":2,"fatG":1,"carbG":5}],
   "photos":[{"position":0,"role":"dish","reading":"からあげ定食"},
             {"position":1,"role":"receipt","reading":"ご飯大盛り +100円"}],
   "summary":"公式の栄養成分表の行を使った","sources":["https://example.com/menu"],
   "confidence":"high"},
 "error":null,
 "photos":[{"position":0,"mimeType":"image/jpeg","url":"https://example.com/0.jpg"},
           {"position":1,"mimeType":"image/jpeg","url":null}],
 "messages":[{"body":"大盛り","createdAt":"2026-11-28T03:30:00Z"}],
 "createdAt":"2026-11-28T03:30:00Z","updatedAt":"2026-11-28T03:31:00Z"}
"""#

private func draftJSON(status: String, proposal: String = "null", error: String = "null") -> String {
    #"""
    {"id":"11111111-1111-4111-8111-111111111111","date":"2026-11-28","at":"12:30",
     "status":"\#(status)","placeCandidates":[],"proposal":\#(proposal),"error":\#(error),
     "photos":[{"position":0,"mimeType":"image/jpeg"}],"messages":[],
     "createdAt":"2026-11-28T03:30:00Z","updatedAt":"2026-11-28T03:31:00Z"}
    """#
}

private let oneItemProposal = #"""
{"items":[{"name":"牛丼","kcal":700,"proteinG":25,"fatG":25,"carbG":95}],
 "photos":[],"summary":"保存済みの表"}
"""#

private func decode(_ json: String) throws -> MealAgentDraft {
    try JSONDecoder().decode(MealAgentDraft.self, from: Data(json.utf8))
}

private func api(_ responses: [(String, Int)]) -> (APIClient, FakeTransport) {
    let t = FakeTransport()
    t.responses = responses.map { (Data($0.0.utf8), $0.1) }

    return (APIClient(baseURL: base, transport: t), t)
}

// MARK: - 型

@Suite("食事の下書きを読む（N-06 / ADR-0019）")
struct MealAgentDraftDecodeTests {
    @Test("提案まで読める")
    func decodesProposal() throws {
        let d = try decode(proposed)

        #expect(d.status == .proposed)
        #expect(d.placeCandidates == ["定食屋A", "カフェB"])
        let p = try #require(d.proposal)
        #expect(p.place == "定食屋A")
        #expect(p.items.count == 2)
        #expect(p.items[0].proteinG == 38.5)
        #expect(p.items[0].options == ["ご飯大盛り"])
        // options は省かれることがある
        #expect(p.items[1].options == [])
        #expect(p.photos[1].role == .receipt)
        #expect(p.confidence == .high)
        #expect(d.photos[0].url?.absoluteString == "https://example.com/0.jpg")
        #expect(d.photos[1].url == nil)
        #expect(d.messages.first?.body == "大盛り")
    }

    @Test("提案が無い下書きも読める")
    func noProposal() throws {
        let d = try decode(draftJSON(status: "pending"))

        #expect(d.status == .pending)
        #expect(d.proposal == nil)
    }

    /// **サーバが先に値を増やしても一覧が丸ごと読めなくならない**（CLAUDE.md「サーバを先に出す」）
    @Test("**知らない状態は unknown に倒す**")
    func unknownStatus() throws {
        let d = try decode(draftJSON(status: "これから足される値"))

        #expect(d.status == .unknown)
    }

    @Test("**知らない写真の役割と確からしさも unknown に倒す**")
    func unknownRoleAndConfidence() throws {
        let p = #"{"items":[],"photos":[{"position":0,"role":"video","reading":"?"}],"summary":"","confidence":"certain"}"#
        let d = try decode(draftJSON(status: "proposed", proposal: p))

        #expect(d.proposal?.photos.first?.role == .unknown)
        #expect(d.proposal?.confidence == .unknown)
    }

    @Test("推定中かどうか")
    func estimating() {
        #expect(MealDraftStatus.pending.isEstimating)
        #expect(MealDraftStatus.running.isEstimating)
        #expect(!MealDraftStatus.proposed.isEstimating)
        #expect(!MealDraftStatus.failed.isEstimating)
        #expect(!MealDraftStatus.unknown.isEstimating)
    }
}

// MARK: - API

@Suite("食事の下書きの API")
struct MealAgentDraftAPITests {
    private func part(_ body: String, name: String) -> String? {
        body.components(separatedBy: "--").first { $0.contains(#"name="\#(name)""#) }
    }

    @Test("写真を複数枚と、時刻・店の候補・一言を multipart で送る")
    func createSendsMultipart() async throws {
        let (client, t) = api([(proposed, 201)])
        let upload = MealDraftUpload(
            photos: [Data("photo-one".utf8), Data("photo-two".utf8)],
            takenAt: Date(timeIntervalSince1970: 1_764_300_600), // 2025-11-28T03:30:00Z
            places: ["定食屋A", "カフェB"],
            note: "ご飯大盛り"
        )

        _ = try await client.createMealDraft(upload)

        let req = try #require(t.requests.last)
        #expect(req.httpMethod == "POST")
        #expect(req.url?.path == "/v1/meal-drafts")
        let type = try #require(req.value(forHTTPHeaderField: "Content-Type"))
        #expect(type.hasPrefix("multipart/form-data; boundary="))

        let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
        // **写真は同じ名前で並べる。** 送った順が写真の番号になる
        #expect(body.components(separatedBy: #"name="photos""#).count - 1 == 2)
        let first = try #require(body.range(of: "photo-one"))
        let second = try #require(body.range(of: "photo-two"))
        #expect(first.lowerBound < second.lowerBound)
        // **HEIC はサーバが弾く。** JPEG と申告する
        #expect(body.components(separatedBy: "Content-Type: image/jpeg").count - 1 == 2)

        #expect(part(body, name: "takenAt")?.contains("2025-11-28T03:30:00Z") == true)
        #expect(body.components(separatedBy: #"name="places""#).count - 1 == 2)
        #expect(body.contains("定食屋A"))
        #expect(part(body, name: "note")?.contains("ご飯大盛り") == true)
    }

    @Test("**写真が 0 枚なら photos のパートを入れない**（#402）")
    func omitsPhotosWhenNone() async throws {
        let (client, t) = api([(proposed, 201)])

        _ = try await client.createMealDraft(MealDraftUpload(
            photos: [], takenAt: Date(), places: [], note: "吉野家のチゲ鍋定食"))

        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(!body.contains(#"name="photos""#))
        #expect(!body.contains("image/jpeg"))
        #expect(body.contains(#"name="note""#))
    }

    @Test("一言が空なら note を入れない")
    func omitsEmptyNote() async throws {
        let (client, t) = api([(proposed, 201)])

        _ = try await client.createMealDraft(MealDraftUpload(
            photos: [Data("x".utf8)], takenAt: Date(), places: [], note: "  "))

        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(!body.contains(#"name="note""#))
        #expect(!body.contains(#"name="places""#))
    }

    @Test("確認待ちの一覧")
    func list() async throws {
        let (client, t) = api([(#"{"items":[\#(proposed)]}"#, 200)])

        let items = try await client.listMealDrafts()

        #expect(items.count == 1)
        #expect(t.requests.last?.url?.path == "/v1/meal-drafts")
        #expect(t.requests.last?.httpMethod == "GET")
    }

    @Test("1件を取り直す")
    func get() async throws {
        let (client, t) = api([(proposed, 200)])

        _ = try await client.mealDraft(id: UUID(uuidString: draftID)!)

        #expect(t.requests.last?.url?.path == "/v1/meal-drafts/\(draftID)")
    }

    @Test("修正を送る")
    func message() async throws {
        let (client, t) = api([(draftJSON(status: "pending"), 200)])

        let d = try await client.addMealDraftMessage(id: UUID(uuidString: draftID)!, body: "並じゃなくて大盛り")

        #expect(d.status == .pending)
        let req = try #require(t.requests.last)
        #expect(req.httpMethod == "POST")
        #expect(req.url?.path == "/v1/meal-drafts/\(draftID)/messages")
        let json = try #require(JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any])
        #expect(json["body"] as? String == "並じゃなくて大盛り")
    }

    @Test("確定する")
    func confirm() async throws {
        let meal = #"{"id":"22222222-2222-4222-8222-222222222222","date":"2026-11-28","name":"牛丼","source":"ai_estimated"}"#
        let (client, t) = api([(#"{"items":[\#(meal)]}"#, 200)])

        let meals = try await client.confirmMealDraft(
            id: UUID(uuidString: draftID)!,
            items: [MealDraftItem(name: "牛丼", qty: nil, kcal: 700, proteinG: 25, fatG: nil, carbG: 95)]
        )

        #expect(meals.count == 1)
        let req = try #require(t.requests.last)
        #expect(req.url?.path == "/v1/meal-drafts/\(draftID)/confirm")
        let json = try #require(JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any])
        let items = try #require(json["items"] as? [[String: Any]])
        #expect(items[0]["name"] as? String == "牛丼")
        #expect(items[0]["kcal"] as? Int == 700)
    }

    @Test("破棄する")
    func discard() async throws {
        let (client, t) = api([("", 204)])

        try await client.discardMealDraft(id: UUID(uuidString: draftID)!)

        #expect(t.requests.last?.httpMethod == "DELETE")
        #expect(t.requests.last?.url?.path == "/v1/meal-drafts/\(draftID)")
    }
}

// MARK: - 写真

/// EXIF つきの画像を作る。**実物の写真を置かない**（ADR-0002）
func photoWithEXIF(
    dateTimeOriginal: String?, offset: String? = nil, gps: Coordinate? = nil,
    type: UTType = .jpeg, width: Int = 64, height: Int = 48
) -> Data {
    let ctx = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 0.8, green: 0.4, blue: 0.2, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    var exif: [CFString: Any] = [:]
    if let dateTimeOriginal { exif[kCGImagePropertyExifDateTimeOriginal] = dateTimeOriginal }
    if let offset { exif[kCGImagePropertyExifOffsetTimeOriginal] = offset }

    var props: [CFString: Any] = [:]
    if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }
    // iPhone の写真と同じく、度は絶対値で持ち、南緯・西経は Ref で表す
    if let gps {
        props[kCGImagePropertyGPSDictionary] = [
            kCGImagePropertyGPSLatitude: abs(gps.lat),
            kCGImagePropertyGPSLatitudeRef: gps.lat < 0 ? "S" : "N",
            kCGImagePropertyGPSLongitude: abs(gps.lng),
            kCGImagePropertyGPSLongitudeRef: gps.lng < 0 ? "W" : "E",
        ] as [CFString: Any]
    }

    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, props.isEmpty ? nil : props as CFDictionary)
    CGImageDestinationFinalize(dest)

    return out as Data
}

@Suite("写真から撮った場所を取る")
struct PhotoLocationTests {
    @Test("**位置情報があれば読む**")
    func readsGPS() throws {
        let got = try #require(photoLocation(photoWithEXIF(dateTimeOriginal: nil, gps: Coordinate(lat: 35.5, lng: 139.25))))
        #expect(abs(got.lat - 35.5) < 0.0001 && abs(got.lng - 139.25) < 0.0001)
    }

    @Test("**南緯・西経は負にする**")
    func southWest() throws {
        let got = try #require(photoLocation(photoWithEXIF(dateTimeOriginal: nil, gps: Coordinate(lat: -33.5, lng: -70.25))))
        #expect(got.lat < 0 && got.lng < 0)
    }

    @Test("**無ければ nil**（アプリのカメラで撮った写真には入らない）")
    func none() {
        #expect(photoLocation(photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00")) == nil)
    }

    @Test("**一番早く撮った写真の場所を使う**。位置の無い写真は飛ばす")
    func earliestWithGPS() throws {
        let later = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:40:00", gps: Coordinate(lat: 1, lng: 1))
        let earlier = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00", gps: Coordinate(lat: 2, lng: 2))
        let noGPS = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:00:00")

        let got = try #require(mealLocation([later, noGPS, earlier]))
        #expect(abs(got.lat - 2) < 0.0001)
    }
}

@Suite("写真から食べた時刻を取る")
struct PhotoTakenAtTests {
    private let jst = TimeZone(identifier: "Asia/Tokyo")!
    private let utc = TimeZone(identifier: "UTC")!

    @Test("EXIF の撮影日時を読む。オフセットがあればそれに従う")
    func withOffset() throws {
        let data = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00", offset: "+09:00")

        let got = try #require(photoTakenAt(data, timeZone: utc))

        #expect(got == ISO8601DateFormatter().date(from: "2026-11-28T03:30:00Z"))
    }

    /// EXIF の日時は**時差を持たない**。端末の時差で読むしかない
    @Test("オフセットが無ければ渡した時差で読む")
    func withoutOffset() throws {
        let data = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00")

        let got = try #require(photoTakenAt(data, timeZone: jst))

        #expect(got == ISO8601DateFormatter().date(from: "2026-11-28T03:30:00Z"))
    }

    @Test("EXIF が無ければ nil")
    func noEXIF() {
        #expect(photoTakenAt(photoWithEXIF(dateTimeOriginal: nil), timeZone: jst) == nil)
        #expect(photoTakenAt(Data("not an image".utf8), timeZone: jst) == nil)
    }

    /// 料理 → 食後 → レシートの順に撮る。**食べ始めた時刻は最初の1枚**
    @Test("**複数枚なら一番早い時刻。** 無ければ今")
    func earliest() {
        let now = ISO8601DateFormatter().date(from: "2026-11-28T10:00:00Z")!
        let early = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00", offset: "+09:00")
        let late = photoWithEXIF(dateTimeOriginal: "2026:11:28 12:55:00", offset: "+09:00")
        let none = photoWithEXIF(dateTimeOriginal: nil)

        #expect(mealTakenAt([late, none, early], now: now, timeZone: jst)
            == ISO8601DateFormatter().date(from: "2026-11-28T03:30:00Z"))
        #expect(mealTakenAt([none], now: now, timeZone: jst) == now)
    }
}

@Suite("下書きに送る写真")
struct DraftPhotoTests {
    private func type(of data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        return CGImageSourceGetType(src) as String?
    }

    @Test("**小さい PNG でも JPEG にする。** 縮めなくてよい大きさでも形式は揃える")
    func pngBecomesJPEG() throws {
        let got = try #require(jpegForDraft(photoWithEXIF(dateTimeOriginal: nil, type: .png)))

        #expect(type(of: got) == UTType.jpeg.identifier)
    }

    /// **HEIC はサーバが弾く**（エージェントが読めない）。iPhone のライブラリは既定で HEIC
    @Test("**HEIC を JPEG にする**")
    func heicBecomesJPEG() throws {
        let heic = photoWithEXIF(dateTimeOriginal: nil, type: .heic, width: 128, height: 96)
        try #require(type(of: heic) == UTType.heic.identifier, "この環境で HEIC を作れること")

        let got = try #require(jpegForDraft(heic))

        #expect(type(of: got) == UTType.jpeg.identifier)
    }

    @Test("大きい写真は縮める")
    func shrinks() throws {
        let got = try #require(jpegForDraft(photoWithEXIF(dateTimeOriginal: nil, width: 3000, height: 2000)))
        let src = try #require(CGImageSourceCreateWithData(got as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])

        #expect(props[kCGImagePropertyPixelWidth] as? Int == estimateMaxPixels)
    }

    @Test("**読めないものは nil。** 黙ってそのまま送らない")
    func unreadable() {
        #expect(jpegForDraft(Data("not an image".utf8)) == nil)
    }
}

// MARK: - 店の候補

@Suite("店の候補を作る")
struct PlaceCandidateTests {
    @Test("近い順に店名だけを並べる")
    func nearestFirst() {
        let got = placeCandidates([
            NearbyPlace(name: "遠い店", meters: 140),
            NearbyPlace(name: "近い店", meters: 10),
            NearbyPlace(name: "中くらいの店", meters: 60),
        ])

        #expect(got == ["近い店", "中くらいの店", "遠い店"])
    }

    @Test("**同じ名前は1つにする。** チェーン店が並ぶと候補が埋まる")
    func dedupes() {
        let got = placeCandidates([
            NearbyPlace(name: "カフェB", meters: 30),
            NearbyPlace(name: " カフェB ", meters: 80),
            NearbyPlace(name: "", meters: 5),
        ])

        #expect(got == ["カフェB"])
    }

    /// サーバは上限を超えたら**リクエストごと** 422 にする
    @Test("**10件まで、1件100文字まで**（サーバの上限）")
    func limits() {
        let many = (0..<15).map { NearbyPlace(name: "店\($0)", meters: Double($0)) }
        let long = NearbyPlace(name: String(repeating: "長", count: 150), meters: 1)

        #expect(placeCandidates(many).count == 10)
        #expect(placeCandidates([long]).first?.count == 100)
    }

    @Test("距離が同じなら元の順")
    func stable() {
        let got = placeCandidates([
            NearbyPlace(name: "A", meters: 50),
            NearbyPlace(name: "B", meters: 50),
            NearbyPlace(name: "C", meters: 50),
        ])

        #expect(got == ["A", "B", "C"])
    }
}

/// 店の検索の偽物。**MapKit は実機でしか意味のある答えを返さない**
final class FakePlaceSearch: PlaceSearch, @unchecked Sendable {
    var result: [NearbyPlace]
    private(set) var searchedAt: [Coordinate] = []

    init(_ result: [NearbyPlace] = []) { self.result = result }

    func places(near here: Coordinate, radius: Double) async -> [NearbyPlace] {
        searchedAt.append(here)

        return result
    }
}

// MARK: - 撮って送る

@Suite("写真を撮って送る")
@MainActor
struct MealDraftComposerTests {
    private let here = Coordinate(lat: 35.0, lng: 139.0)
    private let shops = [NearbyPlace(name: "定食屋A", meters: 20), NearbyPlace(name: "カフェB", meters: 90)]

    private func composer(
        _ loc: FakeLocation, _ search: FakePlaceSearch
    ) -> (MealDraftComposer, FakeTransport) {
        let (client, t) = api([(proposed, 201)])

        return (MealDraftComposer(api: client, location: loc, search: search), t)
    }

    @Test("**写真に位置があれば、撮った場所の周りで引く。許可は聞かない**")
    func searchesAroundPhoto() async {
        let spot = Coordinate(lat: 34.7, lng: 135.5)
        let loc = FakeLocation(permission: .notDetermined, at: here)
        let search = FakePlaceSearch(shops)
        let (c, _) = composer(loc, search)

        c.add(photoWithEXIF(dateTimeOriginal: nil, gps: spot))
        await c.lookUpPlaces()

        // 足した時点でも自動で引くので、回数ではなく「どこで引いたか」を見る
        #expect(!search.searchedAt.isEmpty)
        #expect(search.searchedAt.allSatisfy { abs($0.lat - spot.lat) < 0.0001 })
        #expect(loc.requestCount == 0)
        #expect(c.places == ["定食屋A", "カフェB"])
        #expect(c.placesFromPhoto)
        // 撮った場所で引けるので、今いる場所の許可を誘わない
        #expect(!c.canOfferPlaces)
    }

    @Test("**撮った場所から引いても、緯度経度は送らない**")
    func photoSpotNotSent() async throws {
        let (c, t) = composer(FakeLocation(permission: .notDetermined, at: here), FakePlaceSearch(shops))
        c.add(photoWithEXIF(dateTimeOriginal: nil, gps: Coordinate(lat: 34.7123, lng: 135.5123)))
        await c.lookUpPlaces()

        _ = await c.submit()

        #expect(!t.requests.isEmpty)
        for req in t.requests {
            let url = req.url?.absoluteString ?? ""
            let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
            #expect(!url.contains("34.71") && !url.contains("135.51"))
            #expect(!body.contains("34.71") && !body.contains("135.51"))
        }
    }

    @Test("**許可があれば周辺の店を引く**")
    func collectsPlaces() async {
        let search = FakePlaceSearch(shops)
        let (c, _) = composer(FakeLocation(permission: .granted, at: here), search)

        await c.lookUpPlaces()

        #expect(c.places == ["定食屋A", "カフェB"])
        #expect(search.searchedAt == [here])
    }

    @Test("**勝手に権限を聞かない。** 聞いていなければ候補なし")
    func doesNotAsk() async {
        let loc = FakeLocation(permission: .notDetermined, at: here)
        let search = FakePlaceSearch(shops)
        let (c, _) = composer(loc, search)

        await c.lookUpPlaces()

        #expect(loc.requestCount == 0)
        #expect(c.places.isEmpty)
        #expect(c.canOfferPlaces)
        #expect(search.searchedAt.isEmpty)
    }

    @Test("押したら権限を聞いて引く")
    func asksWhenTapped() async {
        let loc = FakeLocation(permission: .notDetermined, at: here)
        let (c, _) = composer(loc, FakePlaceSearch(shops))

        await c.enablePlaces()

        #expect(loc.requestCount == 1)
        #expect(c.places == ["定食屋A", "カフェB"])
        #expect(!c.canOfferPlaces)
    }

    @Test("**断られていれば候補なしで送れる**")
    func deniedStillSends() async throws {
        let (c, t) = composer(FakeLocation(permission: .denied, at: here), FakePlaceSearch(shops))
        c.add(photoWithEXIF(dateTimeOriginal: nil))

        await c.lookUpPlaces()
        let sent = await c.submit()

        #expect(sent != nil)
        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(!body.contains(#"name="places""#))
    }

    /// N-08 のプライバシー方針（docs/04-development/swift/location.md と同じ考え方）
    @Test("**緯度経度をサーバに送らない**")
    func neverSendsCoordinates() async throws {
        let (c, t) = composer(FakeLocation(permission: .granted, at: here), FakePlaceSearch(shops))
        c.add(photoWithEXIF(dateTimeOriginal: nil))
        c.note = "大盛り"

        await c.lookUpPlaces()
        _ = await c.submit()

        #expect(!t.requests.isEmpty)
        for req in t.requests {
            let url = req.url?.absoluteString ?? ""
            let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
            #expect(!url.contains("35.0") && !url.contains("139.0"))
            #expect(!body.contains("35.0") && !body.contains("139.0"))
            #expect(!body.contains("lat") && !body.contains("lng"))
        }
        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(body.contains("定食屋A"))
    }

    @Test("**送る写真はすべて JPEG。** 撮影時刻は EXIF から")
    func sendsJPEGWithEXIFTime() async throws {
        let (c, t) = composer(FakeLocation(permission: .denied), FakePlaceSearch())
        c.add(photoWithEXIF(dateTimeOriginal: "2026:11:28 12:30:00", offset: "+09:00", type: .png))
        c.add(photoWithEXIF(dateTimeOriginal: nil, type: .png))

        _ = await c.submit()

        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(body.components(separatedBy: "Content-Type: image/jpeg").count - 1 == 2)
        #expect(!body.contains("image/png"))
        #expect(body.contains("2026-11-28T03:30:00Z"))
    }

    @Test("**8枚まで。** それ以上は足せない")
    func limitsPhotos() {
        let (c, _) = composer(FakeLocation(), FakePlaceSearch())

        for _ in 0..<10 { c.add(Data("x".utf8)) }

        #expect(c.photos.count == 8)
        #expect(c.remainingPhotos == 0)
    }

    @Test("写真も一言も無ければ送れない")
    func needsPhotoOrNote() async {
        let (c, t) = composer(FakeLocation(), FakePlaceSearch())

        #expect(!c.canSubmit)
        #expect(await c.submit() == nil)
        #expect(t.requests.isEmpty)
    }

    @Test("**空白だけの一言では送れない。** サーバは 422 を返す")
    func blankNoteIsNotEnough() async {
        let (c, t) = composer(FakeLocation(), FakePlaceSearch())
        c.note = "  \n　"

        #expect(!c.canSubmit)
        #expect(await c.submit() == nil)
        #expect(t.requests.isEmpty)
    }

    /// #402。写真を撮り忘れても、文章だけで頼める
    @Test("**写真が無くても、一言だけで送れる**")
    func sendsNoteOnly() async throws {
        let (c, t) = composer(FakeLocation(permission: .denied), FakePlaceSearch())
        c.note = "吉野家のチゲ鍋定食"

        #expect(c.canSubmit)
        let sent = await c.submit()

        #expect(sent != nil)
        let body = String(decoding: try #require(t.requests.last?.httpBody), as: UTF8.self)
        #expect(!body.contains(#"name="photos""#))
        #expect(body.contains("吉野家のチゲ鍋定食"))
        // 写真が無いので、食べた時刻は送った時刻
        #expect(body.contains(#"name="takenAt""#))
    }

    @Test("**読めない写真があれば送らない。** 理由を出す")
    func unreadablePhoto() async {
        let (c, t) = composer(FakeLocation(), FakePlaceSearch())
        c.add(Data("not an image".utf8))

        #expect(await c.submit() == nil)
        #expect(t.requests.isEmpty)
        #expect(c.errorMessage != nil)
    }

    @Test("**送れなければ閉じない。** 理由を出す")
    func failureKeepsOpen() async {
        let (client, t) = api([(#"{"type":"about:blank","title":"写真の置き場が未設定","status":503}"#, 503)])
        let c = MealDraftComposer(api: client, location: FakeLocation(), search: FakePlaceSearch())
        c.add(photoWithEXIF(dateTimeOriginal: nil))

        #expect(await c.submit() == nil)
        #expect(t.requests.count == 1)
        #expect(c.errorMessage?.contains("写真の置き場が未設定") == true)
        #expect(c.photos.count == 1)
    }
}

// MARK: - 確認待ちの一覧

@Suite("確認待ちの一覧")
@MainActor
struct MealDraftsModelTests {
    @Test("取り直すと件数が分かる。**見に行く必要があるのは提案と失敗だけ**")
    func counts() async {
        let list = #"{"items":[\#(proposed),\#(draftJSON(status: "running")),\#(draftJSON(status: "failed", error: "\"読めない\""))]}"#
        let (client, _) = api([(list, 200)])
        let m = MealDraftsModel(api: client)

        await m.refresh()

        #expect(m.drafts.count == 3)
        #expect(m.readyCount == 2)
        #expect(m.estimatingCount == 1)
    }

    @Test("送った下書きを先頭に足す")
    func inserts() throws {
        let (client, _) = api([])
        let m = MealDraftsModel(api: client)

        m.didSend(try decode(draftJSON(status: "pending")))

        #expect(m.drafts.count == 1)
        #expect(m.estimatingCount == 1)
    }

    @Test("閉じた下書きを一覧から外す")
    func removes() async {
        let (client, _) = api([(#"{"items":[\#(proposed)]}"#, 200)])
        let m = MealDraftsModel(api: client)
        await m.refresh()

        m.didClose(UUID(uuidString: draftID)!)

        #expect(m.drafts.isEmpty)
    }
}

// MARK: - 提案を確認する

/// 質問つきの提案。カスタマイズが分からず、標準で出して聞いている
private let withQuestions = draftJSON(status: "proposed", proposal: #"""
{"place":"カフェB","items":[{"name":"ラテ","qty":"トール","kcal":232}],"photos":[],"summary":"標準で計算",
 "confidence":"medium",
 "questions":[{"text":"サイズはどれですか？","choices":["ショート","トール","グランデ"]},
              {"text":"ミルクを変えましたか？","choices":["変更しない","オーツミルクに変更"]}]}
"""#)

@Suite("質問に答える")
@MainActor
struct MealDraftQuestionTests {
    private func model(_ responses: [(String, Int)] = []) throws -> (MealDraftDetailModel, FakeTransport) {
        let (client, t) = api(responses)

        return (MealDraftDetailModel(api: client, draft: try decode(withQuestions), sleep: { _ in }), t)
    }

    @Test("**質問と選択肢を読む**")
    func decodes() throws {
        let (m, _) = try model()

        #expect(m.questions.count == 2)
        #expect(m.questions[1].choices == ["変更しない", "オーツミルクに変更"])
    }

    @Test("**質問の無い提案も読める**（項目が無い）")
    func noQuestions() throws {
        let (client, _) = api([])
        let m = MealDraftDetailModel(api: client, draft: try decode(proposed), sleep: { _ in })

        #expect(m.questions.isEmpty)
        #expect(!m.canAnswer)
    }

    @Test("**選んだ答えをまとめて1回で送る**（質問ごとに推定し直さない）")
    func sendsAllAnswersAtOnce() async throws {
        let (m, t) = try model([(draftJSON(status: "pending"), 200)])

        m.choose("グランデ", for: 0)
        m.choose("オーツミルクに変更", for: 1)
        #expect(m.canAnswer)

        await m.sendAnswers()

        #expect(t.requests.count == 1)
        let body = String(decoding: try #require(t.requests.first?.httpBody), as: UTF8.self)
        #expect(body.contains("サイズはどれですか？") && body.contains("グランデ"))
        #expect(body.contains("ミルクを変えましたか？") && body.contains("オーツミルクに変更"))
        #expect(m.draft.status == .pending)
        // 送ったら選択は消す。次の提案には次の質問が来る
        #expect(!m.canAnswer)
    }

    @Test("**同じ質問で選び直すと置き換わる**。もう一度押すと外れる")
    func rechoose() throws {
        let (m, _) = try model()

        m.choose("ショート", for: 0)
        m.choose("トール", for: 0)
        #expect(m.chosen(for: 0) == "トール")

        m.choose("トール", for: 0)
        #expect(m.chosen(for: 0) == nil)
    }

    @Test("**一言も添えられる**。答えと一緒に送る")
    func withNote() async throws {
        let (m, t) = try model([(draftJSON(status: "pending"), 200)])

        m.choose("トール", for: 0)
        m.message = "シロップ追加"
        await m.sendAnswers()

        let body = String(decoding: try #require(t.requests.first?.httpBody), as: UTF8.self)
        #expect(body.contains("トール") && body.contains("シロップ追加"))
        #expect(m.message.isEmpty)
    }
}

@Suite("提案を確認する")
@MainActor
struct MealDraftDetailModelTests {
    private func model(
        _ initial: String, _ responses: [(String, Int)],
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) throws -> (MealDraftDetailModel, FakeTransport) {
        let (client, t) = api(responses)

        return (MealDraftDetailModel(api: client, draft: try decode(initial), sleep: sleep), t)
    }

    @Test("提案を直せる形に移す")
    func forms() throws {
        let (m, _) = try model(proposed, [])

        #expect(m.items.count == 2)
        #expect(m.items[0].name == "からあげ定食")
        #expect(m.items[0].proteinG == "38.5")
        #expect(m.items[0].fatG == "40")
        #expect(m.items[0].kcal == "850")
        #expect(m.items[0].options == ["ご飯大盛り"])
        // 値が無ければ空欄。0 と混ぜない
        #expect(m.items[1].qty == "")
    }

    @Test("**直した値で記録する**")
    func confirmsEdited() async throws {
        let meal = #"{"id":"22222222-2222-4222-8222-222222222222","date":"2026-11-28","source":"ai_estimated"}"#
        let (m, t) = try model(proposed, [(#"{"items":[\#(meal),\#(meal)]}"#, 200)])
        m.items[0].proteinG = "45"
        m.items[1].kcal = ""

        let ok = await m.confirm()

        #expect(ok)
        #expect(m.isClosed)
        let json = try #require(JSONSerialization.jsonObject(with: t.requests.last!.httpBody!) as? [String: Any])
        let items = try #require(json["items"] as? [[String: Any]])
        #expect(items[0]["proteinG"] as? Double == 45)
        // **空欄は送らない。** サーバが PFC から補う
        #expect(items[1]["kcal"] == nil || items[1]["kcal"] is NSNull)
    }

    @Test("**読めない数字があれば送らない**")
    func invalidNumber() async throws {
        let (m, t) = try model(proposed, [])
        m.items[0].fatG = "4o"

        #expect(await m.confirm() == false)
        #expect(t.requests.isEmpty)
        #expect(m.errorMessage != nil)
    }

    @Test("品目を消せる。**全部消したら記録できない**")
    func removeItems() async throws {
        let (m, t) = try model(proposed, [])

        m.removeItems(at: IndexSet([0, 1]))

        #expect(m.items.isEmpty)
        #expect(!m.canConfirm)
        #expect(await m.confirm() == false)
        #expect(t.requests.isEmpty)
    }

    @Test("推定中は記録できない")
    func cannotConfirmWhileEstimating() throws {
        let (m, _) = try model(draftJSON(status: "running", proposal: oneItemProposal), [])

        #expect(!m.canConfirm)
    }

    @Test("破棄する")
    func discard() async throws {
        let (m, t) = try model(proposed, [("", 204)])

        #expect(await m.discard())
        #expect(m.isClosed)
        #expect(t.requests.last?.httpMethod == "DELETE")
    }

    @Test("**修正を送ると推定中に戻る。** 入力欄は空にする")
    func sendMessage() async throws {
        let (m, t) = try model(proposed, [(draftJSON(status: "pending", proposal: oneItemProposal), 200)])
        m.message = "ご飯は並"

        await m.sendMessage()

        #expect(m.draft.status == .pending)
        #expect(m.message.isEmpty)
        #expect(t.requests.last?.url?.path.hasSuffix("/messages") == true)
    }

    @Test("空の修正は送らない")
    func emptyMessage() async throws {
        let (m, t) = try model(proposed, [])
        m.message = "   "

        await m.sendMessage()

        #expect(t.requests.isEmpty)
    }

    @Test("**提案が出るまで取り直し、出たら止まる**")
    func pollsUntilProposed() async throws {
        let (m, t) = try model(draftJSON(status: "pending"), [
            (draftJSON(status: "running"), 200),
            (draftJSON(status: "proposed", proposal: oneItemProposal), 200),
            // ここまで来たら止まっていない
            (draftJSON(status: "failed"), 200),
        ])

        await m.pollWhileEstimating(every: .seconds(3))

        #expect(t.requests.count == 2)
        #expect(m.draft.status == .proposed)
        // **新しい提案で入力欄を作り直す**
        #expect(m.items.map(\.name) == ["牛丼"])
    }

    @Test("失敗しても止まる")
    func stopsOnFailure() async throws {
        let (m, t) = try model(draftJSON(status: "running"), [
            (draftJSON(status: "failed", error: "\"写真を読めない\""), 200),
        ])

        await m.pollWhileEstimating(every: .seconds(3))

        #expect(t.requests.count == 1)
        #expect(m.draft.error == "写真を読めない")
    }

    @Test("提案が出ていれば取りに行かない")
    func noPollWhenProposed() async throws {
        let (m, t) = try model(proposed, [])

        await m.pollWhileEstimating(every: .seconds(3))

        #expect(t.requests.isEmpty)
    }

    /// **画面を閉じたら止める。** `.task` が閉じたときに cancel する
    @Test("**止められたら取りに行かない**")
    func stopsWhenCancelled() async throws {
        let (m, t) = try model(
            draftJSON(status: "running"), [(draftJSON(status: "running"), 200)],
            sleep: { _ in throw CancellationError() }
        )

        await m.pollWhileEstimating(every: .seconds(3))

        #expect(t.requests.isEmpty)
    }
}
