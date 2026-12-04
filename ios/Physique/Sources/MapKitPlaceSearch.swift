#if canImport(MapKit)
import MapKit

/// MapKit で周辺の飲食店を引く実装（要件 N-06 / ADR-0019）。
///
/// **判断はここに書かない。** 並べ方・重複・上限は `placeCandidates` にあり、
/// そちらはテストがある（`CoreLocationSource` と同じ扱い）。
///
/// **座標は MapKit（Apple）にだけ渡る。** 自前のサーバには店名しか送らない（N-08）。
struct MapKitPlaceSearch: PlaceSearch {
    /// 食事をしうる場所。**コンビニ・スーパーも入れる**（`.foodMarket`）。
    /// 弁当や惣菜も記録の対象で、成分表示を撮ることが多い
    private static let categories: [MKPointOfInterestCategory] = [
        .restaurant, .cafe, .bakery, .foodMarket, .nightlife, .brewery, .winery,
    ]

    func places(near here: Coordinate, radius: Double) async -> [NearbyPlace] {
        let request = MKLocalPointsOfInterestRequest(
            center: CLLocationCoordinate2D(latitude: here.lat, longitude: here.lng),
            radius: radius
        )
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: Self.categories)

        do {
            let response = try await MKLocalSearch(request: request).start()

            return response.mapItems.compactMap { item in
                guard let name = item.name else { return nil }
                let c = Self.coordinate(of: item)

                return NearbyPlace(
                    name: name,
                    meters: here.meters(to: Coordinate(lat: c.latitude, lng: c.longitude))
                )
            }
        } catch {
            // **握る。** 店が引けないのは「候補が無い」だけで、写真は送れる。
            // エージェントは写真とレシートからも店を探す
            return []
        }
    }

    /// iOS 26 で `placemark` が非推奨になり `location` に移った
    private static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D {
        if #available(iOS 26.0, macOS 26.0, *) {
            return item.location.coordinate
        }

        return item.placemark.coordinate
    }
}
#endif
