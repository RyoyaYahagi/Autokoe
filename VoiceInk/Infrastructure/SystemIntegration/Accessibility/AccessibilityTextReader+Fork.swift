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
// WebKit / Electron / Chromium の WebArea の選択位置から編集可能要素を復旧するフォーク固有経路を分離する。
extension AccessibilityTextReader {
    func webSelectionFallbackReadings(
        candidates: [(element: AXUIElement, source: String)],
        appElement: AXUIElement,
        processID: pid_t
    ) -> [AccessibilityTextReading] {
        let resolver = AutoLearnWebFocusResolver<AXUIElement>(
            isWebArea: {
                self.applyFieldTimeout(to: $0)
                return self.copyString(kAXRoleAttribute as CFString, from: $0) == "AXWebArea"
            },
            children: {
                self.applyFieldTimeout(to: $0)
                let nodes = self.copyOpaque(kAXChildrenAttribute as CFString, from: $0) as? [AXUIElement] ?? []
                for node in nodes { self.applyFieldTimeout(to: node) }
                return nodes
            },
            selectedEditableElement: { self.selectedEditableElement(in: $0, processID: processID) },
            maxParentHops: 24,
            maxDepth: 12,
            maxVisitedNodes: 256,
            descendIntoUnmatchedWebArea: true
        )
        for candidate in candidates {
            applyFieldTimeout(to: candidate.element)
            let editable = resolver.resolve(fromFocus: candidate.element) {
                self.applyFieldTimeout(to: $0)
                let parent = self.copyElement(kAXParentAttribute as CFString, from: $0)
                if let parent { self.applyFieldTimeout(to: parent) }
                return parent
            } ?? resolver.resolve(in: candidate.element)
            guard let editable else { continue }
            applyFieldTimeout(to: editable)
            let readings = makeReadings(from: editable, appElement: appElement, focusSource: "web-selection")
            if !readings.isEmpty { return readings }
        }
        if let window = copyElement(kAXFocusedWindowAttribute as CFString, from: appElement) {
            applyFieldTimeout(to: window)
            if let editable = resolver.resolve(in: window) {
                applyFieldTimeout(to: editable)
                return makeReadings(from: editable, appElement: appElement, focusSource: "web-selection")
            }
        }
        return []
    }

    func selectedEditableElement(in webArea: AXUIElement, processID: pid_t) -> AXUIElement? {
        applyFieldTimeout(to: webArea)
        guard let selectedRange = copyOpaque(Self.selectedMarkerRangeAttribute, from: webArea),
            let marker = copyOpaqueParameterized(
                Self.startMarkerForRangeAttribute, parameter: selectedRange, from: webArea
            ) ?? WebKitTextMarkerBridge.copyStartMarker?(selectedRange)?.takeRetainedValue(),
            let value = copyOpaqueParameterized(
                "AXUIElementForTextMarker" as CFString, parameter: marker, from: webArea
            ), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }

        let selectedElement = unsafeBitCast(value, to: AXUIElement.self)
        applyFieldTimeout(to: selectedElement)
        // チャット履歴など読み取り専用領域の選択を誤って監視対象にしないよう、
        // 選択位置の実際の編集要素だけに限定する。
        let editable = copyElement("AXEditableAncestor" as CFString, from: selectedElement)
            ?? (isEditable(selectedElement) ? selectedElement : nil)
            ?? editableAncestorByParentWalk(from: selectedElement, stoppingAt: webArea, maxHops: 12)
        guard let editable else { return nil }
        applyFieldTimeout(to: editable)
        guard owningProcessID(of: editable) == processID,
            isEditable(editable),
            hasFocusInWebSelection(editable: editable, selectedElement: selectedElement, webArea: webArea)
        else { return nil }
        return editable
    }

    private func editableAncestorByParentWalk(
        from element: AXUIElement,
        stoppingAt boundary: AXUIElement,
        maxHops: Int
    ) -> AXUIElement? {
        var current: AXUIElement? = copyElement(kAXParentAttribute as CFString, from: element)
        for _ in 0..<maxHops {
            guard let node = current else { return nil }
            applyFieldTimeout(to: node)
            if isEditable(node) { return node }
            if CFEqual(node, boundary) { return nil }
            current = copyElement(kAXParentAttribute as CFString, from: node)
        }
        return nil
    }

    private func hasFocusInWebSelection(
        editable: AXUIElement,
        selectedElement: AXUIElement,
        webArea: AXUIElement
    ) -> Bool {
        if copyBool(kAXFocusedAttribute as CFString, from: editable) == true { return true }
        if copyBool(kAXFocusedAttribute as CFString, from: webArea) == true { return true }
        var current: AXUIElement? = selectedElement
        for _ in 0..<12 {
            guard let node = current else { return false }
            applyFieldTimeout(to: node)
            if copyBool(kAXFocusedAttribute as CFString, from: node) == true { return true }
            if CFEqual(node, webArea) { return false }
            current = copyElement(kAXParentAttribute as CFString, from: node)
        }
        return false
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
