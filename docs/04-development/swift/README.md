# Swift の学び

iOS クライアントの**仕組み**と、Swift で学んだこと。
Go 側は [docs/04-development/go/](../go/)。

## 何を書くか

`docs/04-development/go/README.md` と同じ方針。**コードを読めば分かることは書かない。**

書くのは次の3つ。

1. **層と層の間で何が起きているか** —— コードを縦に読まないと見えない動線
2. **なぜその形なのか** —— 選ばなかった方も含めて
3. **Swift / SwiftUI 固有の落とし穴** —— 他言語の勘が効かないところ

## 索引

| トピック | 内容 |
|---|---|
| [dev-flow.md](dev-flow.md) | **直したあと何をするか**。`swift test` → シミュレータ → 実機 → PR。実測つき |
| [app-structure.md](app-structure.md) | **ios/ の構成**。SPM と `.xcodeproj` の二重ビルド、依存の向き、`exclude` の理由 |
| [observation.md](observation.md) | `@Observable` / `@State` / `@Bindable`。**どうして画面が描き直されるのか** |
| [concurrency.md](concurrency.md) | `async`/`await`、`@MainActor`、`Sendable`。コンパイラがデータ競合を落とす仕組み |
| [networking.md](networking.md) | `APIClient` の内部。ジェネリクス、204、`problem+json` の受け方 |
| [auth.md](auth.md) | **起動からトークンが `Authorization` に載るまで**。Keychain と自動更新 |
| [food-master.md](food-master.md) | **食品マスタ**。Go と Swift が同じ計算を持つ理由、一致の固定、`init` を本体に書くと合成が消える話 |
| [location.md](location.md) | **位置情報**。端末内だけで並べ替える仕組み、CoreLocation を `async` にする、`sorted` が安定でない話 |
| [session-rows.md](session-rows.md) | **その日の種目の行**。行の id を種目から塊に移す、仮の id を応答で置き換える、`decodeIfPresent` の既定値、符号を欄に持たない |
| [meal-drafts.md](meal-drafts.md) | **食事の下書き**（N-06）。EXIF は縮める前に読む、`Task.value` は見捨てられない、`.task(id:)` で取り直す、`T??` |
| [plan-overlay.md](plan-overlay.md) | **体重グラフに計画を重ねる**（P-01）。`series:` で線を分ける、`chartXScale` で未来まで伸ばす、日数の差の取り方 |
| [memo.md](memo.md) | **自由メモ**（G-01）。端末に即書き・止まってから送る、`Binding(get:set:)`、`scenePhase`、Swift 6 の UI テストで中身の変化を待つ |
| [meal-consult.md](meal-consult.md) | **残りの PFC からの相談**（N-09）。入口を見出しに置く、`safeAreaInset` で入力欄を固定する、kcal を `Int` で受けない |
| [offline.md](offline.md) | `PendingQueue`。電波が切れても記録が消えない仕組み（要件 T-07）、画面の状態がそのまま送信の中身になる罠 |
| [build-config.md](build-config.md) | xcconfig → `Info.plist` → `AppConfig`。署名と bundle ID |
| [testing.md](testing.md) | Swift Testing、偽物の注入、タイムゾーン依存の落とし方 |
| [ui-layout.md](ui-layout.md) | **レイアウトとタップ領域**。`.roundedBorder` の枠が大きくならない話、44pt、横幅の数え方 |
| [healthkit.md](healthkit.md) | **Apple Health の取り込み**。`HKUnit.percent()` が割合を返す話、entitlement、読み取り権限が問い合わせられない理由 |

## 全体像

```
                    PhysiqueApp（@main）
                          │
             AuthModel.isSignedIn で分岐
                    ┌─────┴─────┐
              LoginView      MainTabs
                                │
      ┌────────┬────────┼─────────┬──────────┐
  LogView  MealView  BodyView StreakView SettingsView
      │        │        │         │
  LogModel MealModel BodyModel StreakModel      ← @Observable @MainActor
      │        │        │         │
      └────────┴────┬───┴─────────┘
                    │
                APIClient                        ← struct / Sendable
                    │
          ┌─────────┴─────────┐
     tokenProvider        HTTPTransport
          │                    │
      AuthModel            URLSession
          │
AuthClient ┴─ SessionStore（Keychain）
```

**画面 → モデル → APIClient** の一方向。モデルは `View` を知らない。

`LogModel` だけ `PendingQueue` を持つ（[offline.md](offline.md)）。
ジムで電波が切れる前提があるのは記録画面だけで、他は失敗したら
メッセージを出して終わりにしている。
