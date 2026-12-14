import Foundation

// 上流 v2.30 と同じ AppDirectories 境界に揃えて将来のマージ競合を抑えつつ、
// このフォークの保存先（com.ryoyayahagi.VoiceInk）を 1 箇所で管理する。
enum AppDirectories {
    static let folderName = "com.ryoyayahagi.VoiceInk"

    private static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support", isDirectory: true)

    static let downloads = applicationSupport.appendingPathComponent(folderName, isDirectory: true)

    // 現行フォークは Debug / Release で同一の保存先を使っているため、実パスを変えない。
    static let data = downloads

    static let recordings = data.appendingPathComponent("Recordings", isDirectory: true)
}
