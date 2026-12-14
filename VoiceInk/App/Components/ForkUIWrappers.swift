import SwiftData
import SwiftUI

struct ForkSettingsSections: View {
    var body: some View {
        DictionaryAutomaticBackupSettings()
    }
}

struct ForkHistoryDictionaryAddButton: View {
    let modelContainer: ModelContainer
    let referenceText: String

    var body: some View {
        HistoryIconButton(
            systemName: "text.badge.plus",
            help: "テキストを参照しながら辞書に修正を登録"
        ) {
            DictionaryQuickAddManager.shared.show(
                modelContainer: modelContainer,
                initialMode: .replacement,
                referenceText: referenceText
            )
        }
    }
}

struct ForkHistoryRowContextMenuModifier: ViewModifier {
    let transcription: Transcription
    let modelContainer: ModelContainer
    let onOpenDetail: () -> Void
    let onDelete: () -> Void

    func body(content: Content) -> some View {
        content.contextMenu {
            if !transcription.preferredHistoryText.isEmpty {
                Button {
                    ClipboardManager.copyToClipboard(transcription.preferredHistoryText)
                } label: {
                    Label("テキストをコピー", systemImage: "doc.on.doc")
                }
            }
            Button {
                onOpenDetail()
            } label: {
                Label("詳細を開く", systemImage: "rectangle.expand.vertical")
            }
            Divider()
            Button {
                DictionaryQuickAddManager.shared.show(
                    modelContainer: modelContainer,
                    initialMode: .replacement,
                    referenceText: transcription.preferredHistoryText
                )
            } label: {
                Label("辞書に修正を登録", systemImage: "text.badge.plus")
            }
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("削除", systemImage: "trash")
            }
        }
    }
}

extension View {
    func forkHistoryRowContextMenu(
        transcription: Transcription,
        modelContainer: ModelContainer,
        onOpenDetail: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        modifier(
            ForkHistoryRowContextMenuModifier(
                transcription: transcription,
                modelContainer: modelContainer,
                onOpenDetail: onOpenDetail,
                onDelete: onDelete
            )
        )
    }
}
