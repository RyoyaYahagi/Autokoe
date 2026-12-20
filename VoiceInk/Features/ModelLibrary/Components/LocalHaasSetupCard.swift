import AppKit
import SwiftUI

struct LocalHaasSetupCard: View {
    var autoDownload = false
    var onReady: () -> Void = {}
    @ObservedObject private var runtime = LocalHaasRuntime.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("HaaS-ja v1.5").font(.headline)
            Text("このMacで句読点付きの音声認識を行います。初回に約379MBのモデルを取得します。取得後はインターネット接続がなくても使えます。")
                .font(.callout)
            if runtime.isDownloading {
                ProgressView(value: Double(runtime.completedFiles), total: Double(max(1, runtime.totalFiles)))
                Text("モデルを取得・検証しています（\(runtime.completedFiles)/\(runtime.totalFiles)ファイル）")
                    .font(.caption).foregroundStyle(.secondary)
                Button("中止") { runtime.cancelDownload() }
            } else if runtime.isReady {
                Label("モデルの準備ができました", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button(runtime.errorMessage == nil ? "モデルをダウンロード" : "再試行") {
                    Task { await prepare() }
                }
            }
            if let message = runtime.errorMessage {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                Button("モデルフォルダを開く") {
                    try? FileManager.default.createDirectory(at: runtime.modelsURL, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(runtime.modelsURL)
                }
                Button("再確認") {
                    Task {
                        await runtime.refreshStatus()
                        if runtime.isReady { onReady() }
                    }
                }
                .disabled(runtime.isDownloading)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("HaaS-ja (Apache-2.0):")
                    Link("Third Intelligence", destination: URL(string: "https://huggingface.co/third-intelligence/Haas-ja-v1.5")!)
                    Text("/")
                    Link("GGUF (sakasegawa)", destination: URL(string: "https://huggingface.co/sakasegawa/Haas-ja-v1.5-GGUF")!)
                }
                HStack(spacing: 6) {
                    Text("旧版・比較用 Horizon (Apache-2.0 / mmBERT-small MIT):")
                    Link("Horizon Labs", destination: URL(string: "https://huggingface.co/Horizon-Labs/punctuation-restoration-small")!)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(AppMaterialCardBackground(cornerRadius: 12))
        .task {
            await runtime.refreshStatus()
            if autoDownload { await prepare() }
        }
    }

    private func prepare() async {
        do { try await runtime.prepare(); onReady() } catch { /* Runtime publishes the actionable error. */ }
    }
}
