import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
TARGET_FILE = (
    REPO_ROOT
    / "VoiceInk"
    / "Features"
    / "Shortcuts"
    / "Coordination"
    / "RecordingShortcutManager.swift"
)


def _strip_swift_comments_and_strings(source: str) -> str:
    # Strip comments and string literals so braces or identifiers inside them
    # cannot skew brace matching or trigger false positives/negatives.
    out: list[str] = []
    i = 0
    n = len(source)
    block_comment_depth = 0
    in_line_comment = False
    in_string = False

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
        elif block_comment_depth > 0:
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                out.extend([" ", " "])
                i += 2
            elif ch == "*" and nxt == "/":
                block_comment_depth -= 1
                out.extend([" ", " "])
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
        elif in_string:
            if ch == "\\" and i + 1 < n:
                out.extend([" ", " "])
                i += 2
            elif ch == '"':
                in_string = False
                out.append(" ")
                i += 1
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
        else:
            if ch == "/" and nxt == "/":
                in_line_comment = True
                out.extend([" ", " "])
                i += 2
            elif ch == "/" and nxt == "*":
                block_comment_depth = 1
                out.extend([" ", " "])
                i += 2
            elif ch == '"':
                in_string = True
                out.append(" ")
                i += 1
            else:
                out.append(ch)
                i += 1

    return "".join(out)


def _extract_brace_block(source: str, open_brace_index: int) -> str:
    depth = 0
    for idx in range(open_brace_index, len(source)):
        ch = source[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[open_brace_index + 1 : idx]
    raise AssertionError("Unbalanced braces while parsing Swift block")


class RecordingShortcutActorIsolationTests(unittest.TestCase):
    def test_pending_double_tap_didset_snapshots_before_sendable_with_lock(self) -> None:
        raw_source = TARGET_FILE.read_text(encoding="utf-8")
        source = _strip_swift_comments_and_strings(raw_source)

        # OSAllocatedUnfairLock.withLock requires a @Sendable closure, so directly
        # referencing the @MainActor-isolated property inside withLock fails to compile.
        with_lock_calls = list(
            re.finditer(r"\b(?:self\.)?pendingDoubleTaps\.withLock\s*\(?\s*\{", source)
        )
        self.assertGreater(
            len(with_lock_calls),
            0,
            "No pendingDoubleTaps.withLock call found",
        )
        for call in with_lock_calls:
            closure_body = _extract_brace_block(source, call.end() - 1)
            self.assertIsNone(
                re.search(r"\bpendingDoubleTapReleaseTimes\b", closure_body),
                "pendingDoubleTaps.withLock must not reference @MainActor-isolated "
                "'pendingDoubleTapReleaseTimes' directly inside its @Sendable closure.",
            )

        prop_match = re.search(
            r"private\s+var\s+pendingDoubleTapReleaseTimes\b[^{]*\{",
            source,
        )
        self.assertIsNotNone(prop_match, "pendingDoubleTapReleaseTimes declaration not found")
        prop_block = _extract_brace_block(source, prop_match.end() - 1)

        didset_match = re.search(r"\bdidSet\s*\{", prop_block)
        self.assertIsNotNone(didset_match, "pendingDoubleTapReleaseTimes didSet observer not found")
        didset_body = _extract_brace_block(prop_block, didset_match.end() - 1)

        self.assertRegex(
            didset_body,
            r"let\s+(\w+)(?:\s*:\s*[^=]+)?\s*=\s*(?:self\.)?pendingDoubleTapReleaseTimes\s+"
            r"(?:self\.)?pendingDoubleTaps\.withLock\s*\(?\s*\{\s*"
            r"(?:\$0\s*=\s*\1|(\w+)\s+in\s+\2\s*=\s*\1)\s*\}\s*\)?",
            "didSet must snapshot pendingDoubleTapReleaseTimes into a local constant before withLock",
        )


if __name__ == "__main__":
    unittest.main()
