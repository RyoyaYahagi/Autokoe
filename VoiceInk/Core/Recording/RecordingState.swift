import Foundation

enum RecordingState: Equatable {
    case idle
    case starting
    case recording
    case transcribing
    case enhancing
    case busy

    // パネル非表示時に処理中パイプラインを上書き開始しないよう .idle のみ許可する。
    var allowsStartingRecordingWhenPanelHidden: Bool {
        self == .idle
    }

    // 開始中・録音中のみアクティブな録音セッションとみなし、外部終了後の状態乖離を防ぐ。
    var isActiveRecordingSession: Bool {
        self == .starting || self == .recording
    }
}
