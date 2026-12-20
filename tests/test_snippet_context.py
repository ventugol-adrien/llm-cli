import json
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from llm_client.db.rag_chunks import insert_chunks

ROOT = Path(__file__).resolve().parents[1]


class EmbeddingHandler(BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        body = self.rfile.read(int(self.headers["Content-Length"]))
        request = json.loads(body)
        vector = [1.0, 0.0]
        response = json.dumps(
            {
                "data": [
                    {"index": index, "embedding": vector}
                    for index, _ in enumerate(request["input"])
                ]
            }
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def log_message(self, format: str, *args: object) -> None:
        return


class SnippetContextTests(unittest.TestCase):
    def test_chat_request_includes_max_snippets_as_system_context(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            temp_root = Path(directory)
            rag_db = temp_root / "rag.db"
            with patch("llm_client.db.core.DB", rag_db):
                insert_chunks(
                    "prior-session",
                    chunks=[
                        (
                            42,
                            0,
                            "answer",
                            None,
                            "test-model",
                            "### Question\nHow does the blue widget work?",
                            "[assistant | test-model]\n"
                            "The blue widget works with a magnetic coupling.",
                        )
                    ],
                    embeddings=[[1.0, 0.0]],
                    embed_model="test-embedding-model",
                )

            server = ThreadingHTTPServer(("127.0.0.1", 0), EmbeddingHandler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()

            fake_bin = temp_root / "bin"
            fake_bin.mkdir()
            capture_path = temp_root / "request.json"
            curl_path = fake_bin / "curl"
            curl_path.write_text(
                """#!/usr/bin/env bash
body_file=''
while [[ $# -gt 0 ]]; do
    if [[ "$1" == --data-binary ]]; then
        body_file="${2#@}"
        shift 2
    else
        shift
    fi
done
cp "$body_file" "$REQUEST_CAPTURE"
printf '%s\\\\n' \\
    'data: {"choices":[{"delta":{"content":"ok"}}]}' \\
    'data: {"choices":[],"usage":{"completion_tokens":1,"total_tokens":1}}' \\
    'data: [DONE]'
""",
                encoding="utf-8",
            )
            curl_path.chmod(0o755)
            env = os.environ.copy()
            env.update(
                {
                    "HOME": str(temp_root / "home"),
                    "LLM_CLIENT_DB_PATH": str(rag_db),
                    "LLM_MAX_SNIPPETS": "1",
                    "LLM_CLIENT_EMBEDDING_BASE_URL": (
                        f"http://127.0.0.1:{server.server_port}"
                    ),
                    "REQUEST_CAPTURE": str(capture_path),
                    "SYSTEM": "Test system instructions",
                    "LLAMA_URL": "http://llama.test",
                    "PATH": f"{fake_bin}{os.pathsep}{env['PATH']}",
                }
            )
            env.pop("AGENT_SESSION_ID", None)
            try:
                result = subprocess.run(
                    [
                        "bash",
                        str(ROOT / "bin" / "llm.sh"),
                        "llama",
                        "How does the blue widget work?",
                    ],
                    cwd=ROOT,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=30,
                )
            finally:
                server.shutdown()
                thread.join(timeout=5)
                server.server_close()

            self.assertEqual(result.returncode, 0, result.stderr)
            request = json.loads(capture_path.read_text(encoding="utf-8"))
            system_content = request["messages"][0]["content"]
            self.assertIn("Test system instructions", system_content)
            self.assertIn("Relevant snippets from prior sessions", system_content)
            self.assertIn("The blue widget works with a magnetic coupling.", system_content)
            self.assertEqual(system_content.count("[1] "), 1)
            self.assertNotIn("[2] ", system_content)


if __name__ == "__main__":
    unittest.main()
