import Foundation

// Autokoe のデータ保存先（com.ryoyayahagi.Autokoe）を 1 箇所で管理する。
enum AppDirectories {
    static let folderName = "com.ryoyayahagi.Autokoe"
    static let legacyFolderName = "com.ryoyayahagi.VoiceInk"

    static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support", isDirectory: true)

    static let downloads = applicationSupport.appendingPathComponent(folderName, isDirectory: true)

    // Debug / Release で同一の保存先を使い、ローカルモデルや履歴を共有する。
    static let data = downloads

    static let recordings = data.appendingPathComponent("Recordings", isDirectory: true)

    static let customSounds = data.appendingPathComponent("CustomSounds", isDirectory: true)
}
