import Foundation

/// Some WebKit / Chromium / Electron editors expose the web area as focused while hiding the
/// editable descendant from AXChildren. Resolve the selection's editable ancestor instead.
struct AutoLearnWebFocusResolver<Element: Hashable> {
    let isWebArea: (Element) -> Bool
    let children: (Element) -> [Element]
    let selectedEditableElement: (Element) -> Element?
    var maxParentHops: Int = 8
    var maxDepth: Int = 6
    var maxVisitedNodes: Int = 64
    var descendIntoUnmatchedWebArea: Bool = false

    func resolve(fromFocus focusedElement: Element, parent: (Element) -> Element?) -> Element? {
        // Some editors report a proxy element as focused. Walk its ancestors to
        // the nearest web area, even when it is too deep in the window tree.
        var current: Element? = focusedElement
        var visited = Set<Element>()
        for _ in 0..<maxParentHops {
            guard let element = current, visited.insert(element).inserted else { return nil }
            if isWebArea(element) {
                if let editable = selectedEditableElement(element) { return editable }
                if !descendIntoUnmatchedWebArea { return nil }
            }
            current = parent(element)
        }
        return nil
    }

    func resolve(in root: Element) -> Element? {
        var queue: [(Element, Int)] = [(root, 0)]
        var visited: Set<Element> = [root]
        var index = 0
        // Inspect structure only, never collect page text or search other windows.
        while index < queue.count && index < maxVisitedNodes {
            let (element, depth) = queue[index]
            index += 1
            if isWebArea(element) {
                if let editable = selectedEditableElement(element) { return editable }
                if !descendIntoUnmatchedWebArea {
                    // A web area's document may contain an unrelated selection. Do not
                    // search its contents for another editor when no focused one exists.
                    continue
                }
            }
            guard depth < maxDepth else { continue }
            for child in children(element) {
                guard queue.count < maxVisitedNodes else { break }
                if visited.insert(child).inserted {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }
}
