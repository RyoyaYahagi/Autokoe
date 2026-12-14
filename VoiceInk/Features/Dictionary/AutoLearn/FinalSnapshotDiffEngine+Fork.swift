import Foundation
import OSLog

// 上流の FinalSnapshotDiffEngine.swift の差分を抑えるため、
// リッチテキスト入力欄向けの changedSpan 復旧経路を別ファイルへ分離する。
extension FinalSnapshotDiffEngine {
    /// 変更された範囲を前後の一致部分から直接求める復旧経路。
    /// 貼り付けた範囲と重ならない変更は、貼り付け以外の編集なので採用しない。
    static func changedSpanRevision(
        from snapshot: AutoLearnFieldSnapshot
    ) -> AutoLearnRevision? {
        let baselineUnits = Array(snapshot.baselineFieldText.utf16)
        let finalUnits = Array(snapshot.finalFieldText.utf16)
        let baselineLength = baselineUnits.count
        let finalLength = finalUnits.count

        guard baselineLength > 0, finalLength > 0 else { return nil }

        var prefix = 0
        while prefix < baselineLength, prefix < finalLength,
            baselineUnits[prefix] == finalUnits[prefix]
        {
            prefix += 1
        }

        var suffix = 0
        while suffix < baselineLength - prefix, suffix < finalLength - prefix,
            baselineUnits[baselineLength - 1 - suffix] == finalUnits[finalLength - 1 - suffix]
        {
            suffix += 1
        }

        let baselineChanged = NSRange(
            location: prefix,
            length: baselineLength - prefix - suffix
        )
        let finalChanged = NSRange(location: prefix, length: finalLength - prefix - suffix)

        guard baselineChanged.length > 0 || finalChanged.length > 0 else { return nil }
        guard NSIntersectionRange(baselineChanged, snapshot.pastedRange).length > 0 else {
            logger.notice("Auto Learn diff: change is outside the pasted range")
            return nil
        }

        let original = (snapshot.baselineFieldText as NSString).substring(with: baselineChanged)
        let corrected = (snapshot.finalFieldText as NSString).substring(with: finalChanged)
        let normalizedOriginal = AutoLearnTextNormalizer.accessibilityComparable(original)
        let normalizedCorrected = AutoLearnTextNormalizer.accessibilityComparable(corrected)

        guard !normalizedOriginal.isEmpty, !normalizedCorrected.isEmpty,
            !textIsExactlyEqual(normalizedOriginal, normalizedCorrected)
        else {
            logger.notice("Auto Learn diff: fallback produced no usable change")
            return nil
        }

        return AutoLearnRevision(original: normalizedOriginal, corrected: normalizedCorrected)
    }
}
