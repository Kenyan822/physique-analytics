import SwiftUI

/// 自由メモ（G-01 / #414）。1 枚を書くだけ。保存は勝手に行う
struct MemoView: View {
    @State private var model: MemoModel
    @Environment(\.scenePhase) private var scenePhase

    init(api: APIClient) {
        _model = State(initialValue: MemoModel(api: api))
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: Binding(get: { model.text }, set: { model.edit($0) }))
                .padding(.horizontal, 12)
                .accessibilityIdentifier("memoEditor")
                .navigationTitle("メモ")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { status }
                }
                .keyboardDoneButton()
                .settingsButton()
                .task { await model.load() }
                // **裏に回る前に送る。** 1 秒待つ間にアプリを閉じると、送るのが次に開いたときになる
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { Task { await model.flush() } }
                }
                .onDisappear { Task { await model.flush() } }
        }
    }

    @ViewBuilder
    private var status: some View {
        Group {
            if model.saving {
                Text("保存中…")
            } else if model.hasUnsent, model.errorMessage != nil {
                Label("未送信（端末に保存済み）", systemImage: "icloud.slash")
            } else if let at = model.savedAt {
                Text("保存済み \(at.formatted(date: .omitted, time: .shortened))")
            } else if let e = model.errorMessage {
                Text(e).lineLimit(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("memoStatus")
    }
}
