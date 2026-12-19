import AppKit
import Foundation
import os

@MainActor
final class TranscriptionDelivery {
    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "TranscriptionDelivery")

    struct Request {
        let transcription: Transcription
        let text: String?
        let sendAfterPaste: Bool
    }

    struct Actions {
        let setState: (RecordingState) -> Void
        let dismiss: () async -> Void
    }

    func deliver(_ request: Request, actions: Actions) async {
        guard request.transcription.transcriptionStatus == TranscriptionStatus.completed.rawValue else {
            await actions.dismiss()
            return
        }

        if let text = request.text {
            let sendKey: FinishAndSendKey = request.sendAfterPaste ? FinishAndSendSettings.selectedKey : .none
            await paste(text, sendKey: sendKey, actions: actions)
        } else {
            await actions.dismiss()
        }
    }

    private func paste(_ text: String, sendKey: FinishAndSendKey, actions: Actions) async {
        let appendSpace = UserDefaults.standard.bool(forKey: "AppendTrailingSpace")
        let pastedText = text + (appendSpace ? " " : "")
        actions.setState(.idle)
        SoundManager.shared.playStopSound()
        await actions.dismiss()

        let pasteTask = CursorPaster.startPasteAtCursor(pastedText, sendKey: sendKey)

        Task { @MainActor in
            let pasteOutcome = await pasteTask.value

            if sendKey.isEnabled && pasteOutcome.result.didPostPasteCommand {
                try? await Task.sleep(nanoseconds: 150_000_000)
                // Taking AX evidence is nonblocking and never changes the send.
                let witness = pasteOutcome.retainedDraftProbe?.consumeBeforeReturn(
                    frontmostProcessID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                )
                let sentReturn = CursorPaster.performSendKey(sendKey)
                let returnPostedAt = ProcessInfo.processInfo.systemUptime
                if sentReturn, !Task.isCancelled, let witness, let generation = pasteOutcome.autoLearnGeneration {
                    await AutoLearnService.shared.observeRetainedDraftAfterReturn(
                        witness, generation: generation, returnPostedAt: returnPostedAt
                    )
                }
            }
        }
    }
}
