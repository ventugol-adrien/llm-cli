import io
import json
import os
import urllib.error
import unittest
from unittest.mock import MagicMock, patch

from llm_client.ingest import embed_texts


class EmbeddingClientTests(unittest.TestCase):
    def test_openai_compatible_endpoint_parses_indexed_vectors(self) -> None:
        vectors = [
            [1.0, 0.0, 0.0],
            [0.0, 1.0, 0.0],
        ]
        response = MagicMock()
        response.__enter__.return_value = response
        response.read.return_value = json.dumps(
            {
                "data": [
                    {"index": 1, "embedding": vectors[1]},
                    {"index": 0, "embedding": vectors[0]},
                ]
            }
        ).encode("utf-8")

        with (
            patch.dict(
                os.environ,
                {
                    "LLM_CLIENT_EMBEDDING_BASE_URL": "https://embeddings.example",
                    "LLM_CLIENT_EMBEDDING_API_KEY": "test-key",
                },
            ),
            patch(
                "llm_client.ingest.urllib.request.urlopen",
                return_value=response,
            ) as urlopen,
        ):
            result = embed_texts(["first", "second"], model="test-embedding-model")

        request = urlopen.call_args.args[0]
        self.assertEqual(
            request.full_url,
            "https://embeddings.example/v1/embeddings",
        )
        self.assertEqual(request.get_header("Authorization"), "Bearer test-key")
        self.assertEqual(
            json.loads(request.data),
            {
                "model": "test-embedding-model",
                "input": ["first", "second"],
            },
        )
        self.assertEqual(result, vectors)

    def test_http_errors_include_server_response_body(self) -> None:
        error = urllib.error.HTTPError(
            "https://embeddings.example/v1/embeddings",
            400,
            "Bad Request",
            {},
            io.BytesIO(b'{"error":"unknown model"}'),
        )
        with (
            patch.dict(
                os.environ,
                {"LLM_CLIENT_EMBEDDING_BASE_URL": "https://embeddings.example"},
                clear=True,
            ),
            patch(
                "llm_client.ingest.urllib.request.urlopen",
                side_effect=error,
            ),
            self.assertRaisesRegex(ValueError, "unknown model"),
        ):
            embed_texts(["query"], model="test-embedding-model")


if __name__ == "__main__":
    unittest.main()
