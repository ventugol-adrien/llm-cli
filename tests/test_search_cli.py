import io
import json
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

from llm_client.cli import search


class SearchCliTests(unittest.TestCase):
    def test_json_results_include_cosine_similarity(self) -> None:
        output = io.StringIO()
        with (
            patch("sys.argv", ["search", "test", "--json"]),
            patch(
                "llm_client.cli.search_chunks",
                return_value=[
                    {
                        "content": "matching snippet",
                        "chunk_type": "answer",
                        "chunk_index": 3,
                        "context_header": "### Question\nHow?",
                        "cosine_similarity": 0.875,
                        "bm25_score": -0.75,
                        "rrf_score": 0.032,
                    }
                ],
            ),
            redirect_stdout(output),
        ):
            search()

        self.assertEqual(
            json.loads(output.getvalue()),
            {
                "snippets": [
                    {
                        "content": "matching snippet",
                        "chunk_type": "answer",
                        "chunk_index": 3,
                        "context_header": "### Question\nHow?",
                        "cosine_similarity": 0.875,
                        "bm25_score": -0.75,
                        "rrf_score": 0.032,
                    }
                ]
            },
        )

    def test_no_results_explain_message_model_filter(self) -> None:
        output = io.StringIO()
        with (
            patch(
                "sys.argv",
                ["search", "test", "--model", "gemma4-31b-unc-embed"],
            ),
            patch("llm_client.cli.search_chunks", return_value=[]),
            redirect_stdout(output),
        ):
            search()

        self.assertIn("No matching chunks found.", output.getvalue())
        self.assertIn("omitting --model", output.getvalue())

    def test_chunk_types_are_forwarded_as_search_filters(self) -> None:
        with (
            patch(
                "sys.argv",
                ["search", "test", "--chunk-types", "answer", "tool"],
            ),
            patch("llm_client.cli.search_chunks", return_value=[]) as search_chunks,
            redirect_stdout(io.StringIO()),
        ):
            search()

        search_chunks.assert_called_once_with(
            None,
            "test",
            -1.0,
            limit=5,
            chunk_types=["answer", "tool"],
        )


if __name__ == "__main__":
    unittest.main()
