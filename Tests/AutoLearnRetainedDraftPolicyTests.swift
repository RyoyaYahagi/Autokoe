import Foundation

@main
struct AutoLearnRetainedDraftPolicyTests {
    typealias Policy = AutoLearnRetainedDraftPolicy
    typealias Proof = AutoLearnRetainedDraftProof<String>

    static func main() {
        let japanese = "ギットハブ👋"
        func caret(_ text: String) -> NSRange { NSRange(location: text.utf16.count, length: 0) }
        func allowed(
            _ id: String? = Policy.systemEditorBundleID, _ path: String? = Policy.systemEditorPath,
            standard: Bool = true, enter: Bool = true, secure: Bool = false
        ) -> Bool {
            Policy.isEligible(bundleID: id, bundlePath: path, standardPaste: standard, plainReturn: enter, secureInput: secure)
        }
        var passed = 0
        func check(_ name: String, _ value: @autoclosure () -> Bool) {
            precondition(value(), "FAIL \(name)")
            passed += 1
            print("PASS \(name)")
        }

        check("system TextEdit and standard plain Return", allowed())
        check("no Apple Notes, arbitrary editor, Muse, or Electron", ["com.apple.Notes", "com.apple.Safari", "org.example.Muse", "com.github.Electron"].allSatisfy { !allowed($0) })
        check("unverified application and copied TextEdit rejected", !allowed(nil, nil) && !allowed(Policy.systemEditorBundleID, "~/TextEdit.app"))
        check("other delivery methods and modified Return rejected", !allowed(standard: false) && !allowed(enter: false))
        check("secure input rejected", !allowed(secure: true))

        check("initial empty caret is required", Policy.wasEmpty(fieldText: "", selection: caret("")))
        check("prior draft and unknown selection rejected", !Policy.wasEmpty(fieldText: japanese, selection: caret(japanese)) && !Policy.wasEmpty(fieldText: "", selection: nil))
        check("planned paste is bounded single-line text", Policy.permitsTranscript(japanese) && !Policy.permitsTranscript("") && !Policy.permitsTranscript("　") && !Policy.permitsTranscript("x\ny") && !Policy.permitsTranscript("x\u{2028}y") && !Policy.permitsTranscript(String(repeating: "x", count: 12_001)))
        check("paste witness uses exact UTF-16 text and caret", Policy.confirmsInsertedDraft(expected: japanese, fieldText: japanese, selection: caret(japanese)))
        check("different value, noncollapsed or stale caret rejected", !Policy.confirmsInsertedDraft(expected: japanese, fieldText: "x" + japanese, selection: caret(japanese)) && !Policy.confirmsInsertedDraft(expected: japanese, fieldText: japanese, selection: NSRange(location: 0, length: japanese.utf16.count)) && !Policy.confirmsInsertedDraft(expected: japanese, fieldText: japanese, selection: .init(location: japanese.count, length: 0)))
        check("canonically equivalent mutation is not a raw-value match", !Policy.confirmsInsertedDraft(expected: "é", fieldText: "e\u{301}", selection: caret("e\u{301}")))

        let retained = japanese + "\n"
        check("exact retained draft after Return accepted", Policy.confirmsReturnRetainedDraft(expected: japanese, fieldText: retained, selection: caret(retained)))
        check("submitted/cleared, already edited, unchanged, or duplicated content rejected", ["", japanese, "GitHub\n", retained + retained, "本文とは別\n"].allSatisfy { !Policy.confirmsReturnRetainedDraft(expected: japanese, fieldText: $0, selection: caret($0)) })
        check("changed/unknown post-Return caret rejected", !Policy.confirmsReturnRetainedDraft(expected: japanese, fieldText: retained, selection: caret(japanese)) && !Policy.confirmsReturnRetainedDraft(expected: japanese, fieldText: retained, selection: nil))
        check("manual same-line correction remains eligible", Policy.remainsOneDraftLine("GitHub👋\n"))
        check("clear or typing another line permanently ends this proof's usable shape", ["", "\n", "GitHub", "GitHub\n次の文", "GitHub\n次の文\n", "GitHub\n\n", "GitHub\r\n"].allSatisfy { !Policy.remainsOneDraftLine($0) })
        check("pre- and post-Return witness ages are bounded", !Policy.isFresh(observedAt: 1, now: 1.3, maxAge: Policy.maximumPreReturnAge) && Policy.isFresh(observedAt: 1, now: 1.2, maxAge: Policy.maximumPreReturnAge) && Policy.isFresh(observedAt: 1, now: 2, maxAge: Policy.maximumPostReturnAge) && !Policy.isFresh(observedAt: 1, now: 2.01, maxAge: Policy.maximumPostReturnAge))
        check("future and non-finite times rejected", !Policy.isFresh(observedAt: 2, now: 1, maxAge: 1) && !Policy.isFresh(observedAt: .nan, now: 1, maxAge: 1))

        var proof = Proof()
        proof.recordEmptyWitness("one window/editor")
        check("pin before paste requires accepted empty witness", proof.pinBeforePaste(eligible: true))
        check("one insertion sampler on a pinned paste", proof.startSamplingInsertion() && !proof.startSamplingInsertion() && proof.anchorForInsertion == "one window/editor")
        proof.recordInsertion(observedAt: 5)
        check("same binding is handed off exactly once", proof.consumeBeforeReturn(eligible: true, now: 5.1) == "one window/editor" && proof.consumeBeforeReturn(eligible: true, now: 5.1) == nil)

        var lateEmpty = Proof()
        check("late empty read cannot reopen a missed paste", !lateEmpty.pinBeforePaste(eligible: true))
        lateEmpty.recordEmptyWitness("late")
        check("no insertion or handoff after late preflight", !lateEmpty.startSamplingInsertion() && lateEmpty.consumeBeforeReturn(eligible: true, now: 5) == nil)

        var lateInsertion = Proof()
        lateInsertion.recordEmptyWitness("same")
        _ = lateInsertion.pinBeforePaste(eligible: true)
        _ = lateInsertion.startSamplingInsertion()
        check("Return must not wait for a late AX read", lateInsertion.consumeBeforeReturn(eligible: true, now: 5) == nil)
        lateInsertion.recordInsertion(observedAt: 5)
        check("late AX completion after Return is ignored", lateInsertion.anchorForInsertion == nil && lateInsertion.consumeBeforeReturn(eligible: true, now: 5.1) == nil)

        var wrong = Proof()
        wrong.recordEmptyWitness("previous focus")
        check("new PID or secure state refuses pin", !wrong.pinBeforePaste(eligible: false))
        var wrongBeforeReturn = Proof()
        wrongBeforeReturn.recordEmptyWitness("previous focus")
        _ = wrongBeforeReturn.pinBeforePaste(eligible: true)
        _ = wrongBeforeReturn.startSamplingInsertion()
        wrongBeforeReturn.recordInsertion(observedAt: 5)
        check("new foreground PID or secure state refuses handoff", wrongBeforeReturn.consumeBeforeReturn(eligible: false, now: 5.1) == nil)
        var expired = Proof()
        expired.recordEmptyWitness("same")
        _ = expired.pinBeforePaste(eligible: true)
        _ = expired.startSamplingInsertion()
        expired.recordInsertion(observedAt: 5)
        check("stale pre-Return evidence is single-use and rejected", expired.consumeBeforeReturn(eligible: true, now: 6) == nil && expired.consumeBeforeReturn(eligible: true, now: 5.1) == nil)
        print("PASS retained-draft policy and proof sequencing: \(passed) cases")
    }
}
