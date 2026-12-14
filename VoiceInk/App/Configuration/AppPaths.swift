import Foundation

// 既存参照との互換を維持しつつ、保存先定義を AppDirectories へ一本化する。
enum AppPaths {
    static let appSupportFolderName = AppDirectories.folderName

    static var appSupportDirectory: URL {
        AppDirectories.data
    }
}
