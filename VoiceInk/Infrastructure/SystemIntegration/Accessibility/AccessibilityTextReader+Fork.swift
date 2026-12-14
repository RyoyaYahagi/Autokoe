import ApplicationServices
import Darwin
import Foundation

// WebKit は Chromium 互換の AXStartTextMarkerForTextMarkerRange を実装しないため、
// OS の非公開マーカー取得シンボルを任意解決し、非対応環境では従来の失敗挙動を維持する。
private enum WebKitTextMarkerBridge {
    typealias CopyStartMarker = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?

    static let copyStartMarker: CopyStartMarker? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "AXTextMarkerRangeCopyStartMarker") else { return nil }
        return unsafeBitCast(symbol, to: CopyStartMarker.self)
    }()
}

// 上流の AccessibilityTextReader.swift との競合を抑えるため、
// WebKit / WebArea の選択位置から編集可能要素を復旧するフォーク固有経路を分離する。
extension AccessibilityTextReader {
    func webSelectionFallbackReadings(
        candidates: [(element: AXUIElement, source: String)],
        appElement: AXUIElement,
        processID: pid_t
    ) -> [AccessibilityTextReading] {
        let resolver = AutoLearnWebFocusResolver<AXUIElement>(
            isWebArea: { self.copyString(kAXRoleAttribute as CFString, from: $0) == "AXWebArea" },
            children: { self.copyOpaque(kAXChildrenAttribute as CFString, from: $0) as? [AXUIElement] ?? [] },
            selectedEditableElement: { self.selectedEditableElement(in: $0, processID: processID) }
        )
        for candidate in candidates {
            // Walking up from focus takes at most 8 parent hops, whereas
            // breadth-first traversal can inspect up to 64 descendants.
            let editable = resolver.resolve(fromFocus: candidate.element) {
                self.copyElement(kAXParentAttribute as CFString, from: $0)
            } ?? resolver.resolve(in: candidate.element)
            guard let editable else { continue }
            let readings = makeReadings(from: editable, appElement: appElement, focusSource: "web-selection")
            if !readings.isEmpty { return readings }
        }
        if let window = copyElement(kAXFocusedWindowAttribute as CFString, from: appElement),
            let editable = resolver.resolve(in: window)
        {
            return makeReadings(from: editable, appElement: appElement, focusSource: "web-selection")
        }
        return []
    }

    func selectedEditableElement(in webArea: AXUIElement, processID: pid_t) -> AXUIElement? {
        guard let selectedRange = copyOpaque(Self.selectedMarkerRangeAttribute, from: webArea),
            let marker = copyOpaqueParameterized(
                Self.startMarkerForRangeAttribute, parameter: selectedRange, from: webArea
            ) ?? WebKitTextMarkerBridge.copyStartMarker?(selectedRange)?.takeRetainedValue(),
            let value = copyOpaqueParameterized(
                "AXUIElementForTextMarker" as CFString, parameter: marker, from: webArea
            ), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }

        let selectedElement = unsafeBitCast(value, to: AXUIElement.self)
        // チャット履歴など読み取り専用領域の選択を誤って監視対象にしないよう、
        // 選択位置の実際の編集要素だけに限定する。
        let editable = copyElement("AXEditableAncestor" as CFString, from: selectedElement)
            ?? (isEditable(selectedElement) ? selectedElement : nil)
        guard let editable,
            owningProcessID(of: editable) == processID,
            isEditable(editable),
            copyBool(kAXFocusedAttribute as CFString, from: editable) == true
        else { return nil }
        return editable
    }

    func owningProcessID(of element: AXUIElement) -> pid_t? {
        var processID: pid_t = 0
        guard AXUIElementGetPid(element, &processID) == .success else { return nil }
        return processID
    }

    func copyElement(_ attribute: CFString, from element: AXUIElement) -> AXUIElement? {
        guard let value = copyOpaque(attribute, from: element),
            CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
}
