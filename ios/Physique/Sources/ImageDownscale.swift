import Foundation

/// 下書きに送る画像の長辺の上限（`jpegForDraft`）。
///
/// **大きい画像は精度を上げない**（API 側で縮小される）。
/// 送信時間とトークンだけが増える。要件 N-06 のコスト試算もこの前提。
let estimateMaxPixels = 1024
