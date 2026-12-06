// swift-tools-version: 6.2
import PackageDescription

/// ロジックを `swift test` で回せるようにするためのパッケージ。
///
/// **アプリ本体（.xcodeproj）と同じソースを指している。** Xcode を開かずに
/// テストを回せる方が、CI でも手元でも速い。UI は SwiftUI のプレビューと
/// シミュレータで確認する。
let package = Package(
    name: "PhysiqueCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "PhysiqueCore", targets: ["PhysiqueCore"]),
    ],
    targets: [
        .target(
            name: "PhysiqueCore",
            path: "Physique/Sources",
            // UI は SwiftUI で、テスト対象はロジックだけ
            exclude: [
                "Info.plist", "PhysiqueApp.swift",
                // UI と HealthKit は iOS 専用。macOS ビルドで落ちる
                "LogView.swift", "BodyView.swift", "HealthKitSource.swift", "LoginView.swift", "MealView.swift",
                "StreakView.swift", "MemoView.swift", "SettingsButton.swift",
                // Charts の画面も iOS 専用。**畳み方は TrendSeries.swift 側にあり、
                // そちらはテストがある**
                "BodyChartView.swift", "MealChartView.swift", "TrendChart.swift",
                // CoreLocation は macOS にもあるが、権限の聞き方が違う。
                // 判断は FoodPlaces / MealModel 側にあり、そちらはテストがある
                "CoreLocationSource.swift",
                // UIApplication は iOS 専用
                "KeyboardDismiss.swift",
                // UIImagePickerController は iOS 専用。**縮小は DraftPhoto.swift
                // 側にあり、そちらはテストがある**
                "CameraPicker.swift",
                // 食事の下書きの画面（N-06）。**判断は MealAgentDraftModel.swift 側にあり、
                // そちらはテストがある**
                "MealDraftViews.swift",
                // 相談の画面（N-09）。**判断は MealConsultModel.swift 側にあり、そちらはテストがある**
                "MealConsultViews.swift",
                // MapKit の検索は実機でしか意味のある答えを返さない。
                // 並べ方は NearbyPlaces.swift 側にあり、そちらはテストがある
                "MapKitPlaceSearch.swift",
                // UI テスト専用。swift test では使わない
                "UITestSupport.swift",
            ]
        ),
        .testTarget(
            name: "PhysiqueCoreTests",
            dependencies: ["PhysiqueCore"],
            path: "PhysiqueTests"
        ),
    ]
)
