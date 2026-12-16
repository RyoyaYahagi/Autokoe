import SwiftUI

/// A normal management window. No focus-stealing countdown or implicit Apply.
struct AutoLearnReviewWindow: View {
    static let windowID = "autokoe-learning-review"

    @ObservedObject private var inbox = AutoLearnSuggestionController.shared
    @AppStorage(AutoLearnSettings.applyScopedRulesKey) private var appliesRules = true
    @State private var rules: [AutoLearnScopedRuleStore.Rule] = []
    @State private var canUndo = false
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("学習候補").font(.largeTitle.weight(.semibold))
                    Text("訂正の組と入力先ごとに数えます。承認しない限り登録しません。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("直前の登録を元に戻す") { undo() }
                    .disabled(!canUndo || busy)
            }
            Toggle("承認済みのアプリ別置換を使う", isOn: $appliesRules)
            Text("同じアプリ内の他の欄にも適用されます。標準貼り付けで、元のアプリとクリップボードを確認できる場合だけ使います。")
                .font(.caption).foregroundStyle(.secondary)
            if !status.isEmpty {
                Text(status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if inbox.suggestions.isEmpty {
                        Text("確認待ちの候補はありません。").foregroundStyle(.secondary)
                    }
                    ForEach(inbox.suggestions) { suggestion in
                        if let source = suggestion.originals.first {
                            candidate(suggestion, source: source)
                        }
                    }
                    Divider()
                    Text("登録済みのアプリ別置換").font(.headline)
                    if rules.isEmpty {
                        Text("まだ登録されていません。").foregroundStyle(.secondary)
                    }
                    ForEach(rules) { rule in
                        HStack {
                            Text(rule.scope.name).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(rule.source) → \(rule.destination)").textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(22)
        .frame(minWidth: 590, minHeight: 390)
        .task { reloadRules() }
    }

    private func candidate(_ suggestion: AutoLearnSuggestion, source: AutoLearnSuggestion.Original) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(source.text) → \(suggestion.replacementText)")
                    .font(.headline).textSelection(.enabled)
                Text("\(suggestion.inputScope?.name ?? "入力先を確認できません") · 別々の観測 \(suggestion.observationCount) 件")
                    .font(.caption).foregroundStyle(.secondary)
                if let before = source.originalContext, let after = source.correctedContext {
                    Text(before + "\n" + after).font(.callout).textSelection(.enabled)
                }
                HStack {
                    Button("今回だけ") { run(suggestion, action: .once) }
                        .help("既に入力先で行った訂正を残します。貼り直しや辞書登録はしません。")
                    Button("このアプリだけ登録") { run(suggestion, action: .scoped) }
                        .buttonStyle(.borderedProminent)
                        .disabled(suggestion.inputScope == nil || !suggestion.isValid)
                    Button("候補に出さない") { run(suggestion, action: .reject) }
                    Spacer()
                }.disabled(busy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private enum Action { case once, scoped, reject }
    private func run(_ suggestion: AutoLearnSuggestion, action: Action) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                switch action {
                case .once:
                    let kept = try await AutoLearnService.shared.keepThisEditOnly(suggestion)
                    status = kept ? "辞書に追加せず、今回の編集だけ残しました。" : "候補が変わりました。最新の内容を確認してください。"
                case .scoped:
                    let approved = try await AutoLearnService.shared.approveInInputApp(suggestion)
                    status = approved ? "このアプリだけに登録しました。" : "候補が変わりました。最新の内容を確認してください。"
                case .reject:
                    try await AutoLearnService.shared.dismissSuggestion(suggestion)
                    status = "この候補は表示しません。"
                }
                reloadRules()
            } catch {
                status = "この操作を完了できませんでした。登録済みの一覧を確認してください。"
                reloadRules()
            }
        }
    }

    private func reloadRules() {
        do {
            rules = try AutoLearnScopedRuleStore.shared.list()
            canUndo = try AutoLearnScopedRuleStore.shared.canUndo()
        } catch {
            rules = []
            canUndo = false
            status = "アプリ別ルールの読み込みに失敗しました。元のファイルは変更していません。"
        }
    }

    private func undo() {
        do {
            if let rule = try AutoLearnScopedRuleStore.shared.undoLatest() {
                status = "\(rule.scope.name) の直前の登録を元に戻しました。"
            }
            reloadRules()
        } catch {
            status = "元に戻せませんでした。元のファイルは変更していません。"
        }
    }
}
