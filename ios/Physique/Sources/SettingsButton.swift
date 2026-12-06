import SwiftUI

/// 右上の歯車から設定を開く（#414）。
///
/// **設定はタブに置かない。** タブは 5 つまでで、6 つ目から「その他」に
/// まとめられてワンタップで開けなくなる。設定はログアウトしか無く、開く頻度が
/// 一番低いので、タブを空けてメモに譲った
///
/// **食事タブには付けない。** 上のバーのボタンが 5 つになると、真ん中の日付の切り替えが
/// 押し出されて消える（UI テストが検出した）
extension View {
    func settingsButton() -> some View {
        modifier(SettingsButtonModifier())
    }
}

private struct SettingsButtonModifier: ViewModifier {
    @State private var open = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        open = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("設定")
                    .accessibilityIdentifier("openSettings")
                }
            }
            .sheet(isPresented: $open) { SettingsView() }
    }
}

/// ログアウトだけを置く。設定そのものは Web で触る（ADR-0009）
private struct SettingsView: View {
    @Environment(AuthModel.self) private var auth
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("ログアウト", role: .destructive) {
                        Task { await auth.signOut() }
                    }
                } footer: {
                    Text("フェーズや栄養の設定は Web で行う")
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
