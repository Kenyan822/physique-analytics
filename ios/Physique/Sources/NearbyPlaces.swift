import Foundation

/// 周辺の店1軒（要件 N-06 / ADR-0019）。
///
/// **座標を持たない。** 距離だけで並べられれば足りる。
/// ここに座標が無ければ、送る側に漏れようがない。
struct NearbyPlace: Sendable, Equatable {
    let name: String
    /// 今いる場所からの距離（m）
    let meters: Double
}

/// 周辺の飲食店を引くもの。
///
/// **実装を差し替えられるようにする。** MapKit は実機でしか意味のある答えを返さないので、
/// 判断のテストは偽物で回す（`LocationSource` と同じ形）。
protocol PlaceSearch: Sendable {
    func places(near here: Coordinate, radius: Double) async -> [NearbyPlace]
}

/// 店を引かない実装。**既定。**
struct NoPlaceSearch: PlaceSearch {
    func places(near here: Coordinate, radius: Double) async -> [NearbyPlace] { [] }
}

/// 店を探す半径（m）。**店の中にいても GPS は数十 m ずれる。** 隣のビルまで拾える程度
let placeSearchRadius = 150.0

/// 送る店の候補。上限は `openapi.yaml` に合わせる。
///
/// **超えるとサーバがリクエストごと 422 にする。** 1件の店名が長いだけで
/// 写真ごと送れなくなるのは割に合わないので、こちらで切る。
let maxPlaceCandidates = 10
let maxPlaceNameLength = 100

/// 店名の候補を作る。**近い順・名前だけ・重複なし。**
///
/// チェーン店は同じ名前が近くに並ぶことがある。重複を残すと10件の枠が埋まる。
/// `sorted(by:)` は安定ではないので、同じ距離は元の順（MapKit の順）で決める
/// （docs/04-development/swift/location.md）。
func placeCandidates(_ places: [NearbyPlace]) -> [String] {
    let ordered = places.enumerated()
        .sorted { $0.element.meters == $1.element.meters ? $0.offset < $1.offset
                                                          : $0.element.meters < $1.element.meters }
        .map(\.element)

    var seen = Set<String>()
    var out: [String] = []
    for p in ordered {
        let name = String(p.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxPlaceNameLength))
        guard !name.isEmpty, seen.insert(name).inserted else { continue }
        out.append(name)
        if out.count == maxPlaceCandidates { break }
    }

    return out
}
