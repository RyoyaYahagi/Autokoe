import Foundation
import OSLog
import SwiftData

// 上流の AutoLearnService.swift との競合を抑えるため、
// Web エディタ向けリトライ・定期サンプリング・健全性警告と統計フックを分離する。
extension AutoLearnService {
    /// 入力欄の値が変わったら読み直す。打鍵ごとに通知が来るため、
    /// 読み取り中に届いた通知は 1 回分の読み直しにまとめる。
    func valueMayHaveChanged(token: AutoLearnPasteToken) async {
        guard isEnabled, activeToken == token else { return }
        guard !valueSampleInFlight else {
            valueSampleRequested = true
            return
        }
        valueSampleInFlight = true
        defer { valueSampleInFlight = false }
        repeat {
            valueSampleRequested = false
            guard await sampleSnapshotIfActive(token: token) else { return }
        } while valueSampleRequested
        if activeToken == token {
            scheduleTrailingSample(token: token)
        }
    }

    private func scheduleTrailingSample(token: AutoLearnPasteToken) {
        trailingSampleTask?.cancel()
        trailingSampleTask = Task { [weak self] in
            guard let self,
                await self.sleep(nanoseconds: AutoLearnLimits.valueChangeTrailingSampleDelayNanoseconds),
                !Task.isCancelled
            else { return }
            _ = await self.sampleSnapshotIfActive(token: token)
        }
    }

    /// 貼り付け直後の読み取りをリトライ付きで行い、成否の統計記録と健全性警告通知まで担当する。
    func captureAndReportObservation(
        text: String,
        processID: pid_t,
        app: AutoLearnAppIdentity,
        generation: UInt64
    ) async -> AutoLearnPasteToken? {
        switch await capturePastedTextWithRetry(text: text, processID: processID, generation: generation) {
        case nil:
            return nil
        case .rejected(let reason):
            let health = await MainActor.run {
                AutoLearnStatsStore.shared.recordCaptureFailure(reason: reason, app: app)
            }
            if case .stoppedWorking(let failures, let previous, let current) = health {
                logger.notice(
                    "Auto Learn stopped working app=\(app.appID, privacy: .public) consecutiveFailures=\(failures, privacy: .public) previousVersion=\(previous ?? "-", privacy: .public) currentVersion=\(current ?? "-", privacy: .public)"
                )
            }
            guard lifecycleGeneration == generation, !Task.isCancelled, AutoLearnSettings.isEnabled,
                UserDefaults.standard.object(forKey: "VoiceInkManualCorrectionHint") as? Bool ?? true,
                captureFailureNoticeGate.shouldNotify(reason: reason, appID: app.appID, health: health),
                let modelContainer
            else { return nil }
            await MainActor.run {
                NotificationManager.shared.showNotification(
                    title: Self.captureFailureTitle(app: app, health: health),
                    type: .warning, duration: 15,
                    actionButton: ("修正を登録", {
                        DictionaryQuickAddManager.shared.show(modelContainer: modelContainer, initialMode: .replacement)
                    })
                )
            }
            return nil
        case .armed(let armedToken):
            await MainActor.run {
                AutoLearnStatsStore.shared.recordObservationArmed(app: app)
            }
            return armedToken
        }
    }

    /// 以前は監視できていたアプリで続けて失敗しているときは、その旨を伝える。
    /// アプリの更新で読み取り方が変わった可能性に利用者が気づけるようにするため。
    static func captureFailureTitle(app: AutoLearnAppIdentity, health: AutoLearnAppHealthStatus) -> String {
        guard case .stoppedWorking(_, let previous, let current) = health else {
            return "この入力欄では自動学習できません。誤認識した語は手動で登録できます。"
        }
        let update = previous.flatMap { previous in current.map { "（\(previous) → \($0) の更新後から）" } } ?? ""
        return "\(app.appName) で自動学習ができなくなっています\(update)。誤認識した語は手動で登録できます。"
    }

    /// Web 系エディタ（Chromium / Electron）は貼り付けの反映や
    /// アクセシビリティツリーの構築が遅れることがあり、初回の読み取りで
    /// 貼り付けた文字列が見つからない場合がある。その場合だけ少し待って読み直す。
    /// 途中で次の貼り付けなどが始まったら nil を返す。
    func capturePastedTextWithRetry(
        text: String,
        processID: pid_t,
        generation: UInt64
    ) async -> AutoLearnCaptureOutcome? {
        let retryableReasons: Set<String> = ["pasted-range-invalid", "focused-text-reading-unavailable"]
        await accessibilityRuntime.beginWebAccessibilityHold(processID: processID)
        var outcome = await accessibilityRuntime.capturePastedText(
            text: text,
            processID: processID,
            keepWebAccessibilityOnFailure: true
        )
        for delay in AutoLearnLimits.captureRetryDelaysNanoseconds {
            guard case .rejected(let reason) = outcome, retryableReasons.contains(reason) else { break }
            guard await sleep(nanoseconds: delay),
                !Task.isCancelled,
                lifecycleGeneration == generation,
                AutoLearnSettings.isEnabled
            else {
                await accessibilityRuntime.endWebAccessibilityHold(processID: processID)
                return nil
            }
            logger.notice("Auto Learn capture retry after reason=\(reason, privacy: .public)")
            outcome = await accessibilityRuntime.capturePastedText(
                text: text,
                processID: processID,
                keepWebAccessibilityOnFailure: true
            )
        }
        if case .armed = outcome {
            // Armed session owns the hold and releases it in finishSnapshot / discard.
        } else {
            await accessibilityRuntime.endWebAccessibilityHold(processID: processID)
        }
        return outcome
    }

    /// 見張り中、入力欄のテキストを定期的に読み直して控えておく。
    /// Web 系アプリで確定時までに要素が読めなくなる場合の保険。
    func startSnapshotSampling(token: AutoLearnPasteToken) {
        samplingTask?.cancel()
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = AutoLearnLimits.snapshotSamplingIntervalNanoseconds
                guard await self.sleep(nanoseconds: interval) else { return }
                guard await self.sampleSnapshotForTimerIfNeeded(token: token) else { return }
            }
        }
    }

    nonisolated static func shouldSkipTimerSample(
        lastSampleUptimeNanoseconds: UInt64,
        nowUptimeNanoseconds: UInt64,
        minimumIntervalNanoseconds: UInt64 = AutoLearnLimits.snapshotTimerThrottleNanoseconds
    ) -> Bool {
        guard lastSampleUptimeNanoseconds > 0, nowUptimeNanoseconds >= lastSampleUptimeNanoseconds else {
            return false
        }
        return (nowUptimeNanoseconds - lastSampleUptimeNanoseconds) < minimumIntervalNanoseconds
    }

    func sampleSnapshotForTimerIfNeeded(token: AutoLearnPasteToken) async -> Bool {
        guard activeToken == token, isEnabled else { return false }
        // 直前の読み直しから十分短時間なティックだけを間引き、
        // 送信空欄化（AXValueChanged 未発火）の見逃し窓を 1 周期丸ごと広げないようにする。
        let now = DispatchTime.now().uptimeNanoseconds
        if Self.shouldSkipTimerSample(
            lastSampleUptimeNanoseconds: lastSnapshotSampleUptimeNanoseconds,
            nowUptimeNanoseconds: now
        ) {
            return true
        }
        return await sampleSnapshotIfActive(token: token)
    }

    /// 1 回分の読み直し。セッションが続いていれば true を返す。
    func sampleSnapshotIfActive(token: AutoLearnPasteToken) async -> Bool {
        guard activeToken == token, isEnabled else { return false }
        lastSnapshotSampleUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        let didLockAfterBlank = await accessibilityRuntime.refreshSnapshot(token: token)
        if didLockAfterBlank {
            // Finalize immediately once a chat send clears the field so later messages
            // cannot linger under this session's 60-second observation window.
            await completeSession(token: token)
            return false
        }
        return activeToken == token
    }

    func recordFieldReadFailureIfNeeded(snapshot: AutoLearnSnapshotOutcome, app identity: AutoLearnAppIdentity?) async {
        if case .skipped(let reason) = snapshot, let identity {
            await MainActor.run {
                AutoLearnStatsStore.shared.recordFieldReadFailure(reason: reason, app: identity)
            }
        }
    }

    func recordCandidatesQueuedIfNeeded(count: Int, app identity: AutoLearnAppIdentity?) async {
        if let identity {
            await MainActor.run {
                AutoLearnStatsStore.shared.recordCandidatesQueued(count, app: identity)
            }
        }
    }
}
