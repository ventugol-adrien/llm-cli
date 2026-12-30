import io
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec"))

from rich.console import Console

from stream_response import TerminalWriter

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]|\r")


def visible_lines(text: str) -> list[str]:
    return [line.rstrip() for line in text.splitlines() if line.strip()]


class WordWrappingTests(unittest.TestCase):
    def _terminal_render(self, markdown: str, width: int) -> str:
        """Render through a terminal-like console and return the final Live frame."""
        output = io.StringIO()
        writer = TerminalWriter()
        writer.console = Console(
            file=output, width=width, color_system=None, force_terminal=True
        )
        writer.write_token(markdown)
        assert writer.finish()
        raw = output.getvalue()
        # The final Live frame follows the last full-screen clear sequence.
        if "\x1b[2K" in raw:
            raw = raw.rsplit("\x1b[2K", 1)[-1]
        return ANSI_RE.sub("", raw)

    def test_long_paragraph_wraps_on_terminal(self) -> None:
        paragraph = " ".join(f"token{i}" for i in range(40)) + "."
        rendered = self._terminal_render(paragraph, 50)
        lines = visible_lines(rendered)
        self.assertGreater(len(lines), 1, "paragraph should wrap onto several lines")
        for line in lines:
            self.assertLessEqual(len(line), 50)
        self.assertEqual(" ".join(" ".join(lines).split()), paragraph)

    def test_long_list_item_wraps_on_terminal(self) -> None:
        item = (
            "- tree command for files: This is slightly trickier because tree does "
            "not have a single \"files only\" flag."
        )
        rendered = self._terminal_render(item, 50)
        lines = visible_lines(rendered)
        for line in lines:
            self.assertLessEqual(len(line), 50)
        rejoined = " ".join(" ".join(lines).split())
        self.assertIn('"files only"', rejoined)
        self.assertTrue(rejoined.endswith("flag."), rejoined)

    def test_blockquote_still_wraps_on_terminal(self) -> None:
        quote = "one two three four five six seven eight nine ten"
        rendered = self._terminal_render("> " + quote, 18)
        lines = visible_lines(rendered)
        self.assertGreater(len(lines), 1)
        self.assertTrue(all(line.startswith("▌") for line in lines))
        self.assertTrue(all(len(line) <= 18 for line in lines))
        self.assertEqual(
            " ".join(" ".join(line[2:].split()) for line in lines), quote
        )

    def test_plain_print_path_wraps(self) -> None:
        paragraph = " ".join(f"fragment{i}" for i in range(40))
        output = io.StringIO()
        writer = TerminalWriter()
        writer.console = Console(file=output, width=40, color_system=None)
        writer.response = paragraph
        assert writer.finish()
        lines = visible_lines(ANSI_RE.sub("", output.getvalue()))
        self.assertGreater(len(lines), 1)
        for line in lines:
            self.assertLessEqual(len(line), 40)
        self.assertEqual(" ".join(" ".join(lines).split()), paragraph)


if __name__ == "__main__":
    unittest.main()