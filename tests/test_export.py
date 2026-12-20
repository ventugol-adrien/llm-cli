import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from llm_client.export import export_session_messages


class ExportSessionMessagesTests(unittest.TestCase):
    def test_markdown_export_preserves_message_ids(self) -> None:
        messages = [
            {
                "id": 42,
                "role": "user",
                "created_at": "2026-03-05 08:20:10",
                "content": "Hello",
                "metadata": '{"model":"model-a"}',
            }
        ]
        with tempfile.TemporaryDirectory() as directory:
            with (
                patch(
                    "llm_client.export.read_session",
                    return_value={"id": "session-a", "created_at": "2026-03-05 08:20:10"},
                ),
                patch("llm_client.export.get_session_messages", return_value=messages),
            ):
                export_session_messages("session-a", "md", Path(directory))

            exported = next(Path(directory).rglob("*.md")).read_text(
                encoding="utf-8"
            )

        self.assertIn("### user (message_id=42)", exported)
        self.assertIn("Hello", exported)


if __name__ == "__main__":
    unittest.main()
