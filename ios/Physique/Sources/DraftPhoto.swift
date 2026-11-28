import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 写真の EXIF から撮影日時を読む（要件 N-06 / ADR-0019）。
///
/// **EXIF の `DateTimeOriginal` は時差を持たない**（"2026:11:28 12:30:00"）。
/// `OffsetTimeOriginal` があればそれに従い、無ければ `timeZone` で読む。
/// 撮った場所と今いる場所の時差が違うことはまず無いので、端末の時差で足りる。
///
/// **縮小する前の元データから読む。** `jpegForDraft` は作り直すので EXIF が落ちる。
func photoTakenAt(_ data: Data, timeZone: TimeZone = .current) -> Date? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
          let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String
    else { return nil }

    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = Calendar(identifier: .gregorian)

    if let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String {
        f.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
        if let d = f.date(from: raw + offset) { return d }
    }

    f.dateFormat = "yyyy:MM:dd HH:mm:ss"
    f.timeZone = timeZone

    return f.date(from: raw)
}

/// 食べた時刻。**写真のうち一番早い撮影日時**、どれにも無ければ `now`。
///
/// 料理 → 食後 → レシートの順に撮るので、食べ始めは最初の1枚になる。
/// 並び順ではなく時刻で選ぶのは、ライブラリから選ぶと順が撮影順とは限らないため。
func mealTakenAt(_ photos: [Data], now: Date = Date(), timeZone: TimeZone = .current) -> Date {
    photos.compactMap { photoTakenAt($0, timeZone: timeZone) }.min() ?? now
}

/// 写真の EXIF から撮った場所を読む。無ければ nil。
///
/// **端末の中でだけ使う。** 店の候補を引くのに使い、緯度経度はサーバに送らない（N-08）。
/// アプリのカメラで撮った写真には入らない（その場で撮るので、今いる場所で足りる）。
/// ライブラリの写真には、カメラの位置情報がオンなら入っている。
func photoLocation(_ data: Data) -> Coordinate? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
          let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
          let lng = gps[kCGImagePropertyGPSLongitude] as? Double
    else { return nil }

    // 度は絶対値で入っていて、南緯・西経は Ref で表す
    let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String
    let lngRef = gps[kCGImagePropertyGPSLongitudeRef] as? String

    return Coordinate(lat: latRef == "S" ? -lat : lat, lng: lngRef == "W" ? -lng : lng)
}

/// 食べた場所。**位置のある写真のうち、一番早く撮ったもの。** どれにも無ければ nil。
///
/// 食べた時刻（`mealTakenAt`）と同じく、最初の1枚が店にいたときの写真になる。
func mealLocation(_ photos: [Data]) -> Coordinate? {
    photos.compactMap { data -> (Date, Coordinate)? in
        guard let spot = photoLocation(data) else { return nil }

        return (photoTakenAt(data) ?? .distantFuture, spot)
    }
    .min { $0.0 < $1.0 }?.1
}

/// 下書きに送る形にする。**必ず JPEG にし、長辺を `maxPixels` までに縮める。**
///
/// `downscaleForEstimate` と違い、**小さくても作り直す。** iPhone のライブラリは
/// 既定で HEIC で、サーバは HEIC を弾く（エージェントが読めない。ADR-0019）。
/// 縮めなくてよい大きさでも、形式は揃える必要がある。
///
/// 読めないものは nil。**そのまま送らない** —— 送っても 422 になるだけで、
/// どの写真が悪いのか分からなくなる。
func jpegForDraft(_ data: Data, maxPixels: Int = estimateMaxPixels) -> Data? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetCount(src) > 0
    else { return nil }

    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        // 小さい画像は拡大されない。元の大きさのまま作り直される
        kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
        return nil
    }

    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
        out, UTType.jpeg.identifier as CFString, 1, nil
    ) else { return nil }

    // 0.7 の理由は downscaleForEstimate と同じ（ラベルの小さい文字が読める下限）
    CGImageDestinationAddImage(
        dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }

    return out as Data
}
