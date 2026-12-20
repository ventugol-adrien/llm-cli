import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from llm_client.cli import ingest
from llm_client.db.core import (
    close_connection,
    ensure_schema,
    get_connection,
    insert_record,
    query,
)
from llm_client.db.messages import get_session_messages
from llm_client.db.rag_chunks import (
    _fts_query,
    delete_session_chunks,
    insert_chunks,
    read_chunk,
    read_message_chunks,
    read_session_chunks,
    search_chunks,
)
from llm_client.ingest import (
    chunk_text,
    ingest_file,
    parse_markdown_log,
)


class IngestSessionsTests(unittest.TestCase):
    def test_rag_indexes_cover_requested_columns(self) -> None:
        connection = sqlite3.connect(":memory:")
        try:
            ensure_schema(connection)

            index_columns = {
                name: [
                    row[2]
                    for row in connection.execute(
                        f"PRAGMA index_info({name})"
                    ).fetchall()
                ]
                for name in (
                    "idx_rag_chunks_turn",
                    "idx_rag_chunks_message",
                    "idx_rag_chunks_filter",
                )
            }

            self.assertEqual(
                index_columns,
                {
                    "idx_rag_chunks_turn": ["chunk_type", "chunk_index"],
                    "idx_rag_chunks_message": ["message_id"],
                    "idx_rag_chunks_filter": ["embedding_model", "chunk_type"],
                },
            )
        finally:
            connection.close()

    def test_fts_query_ors_terms_and_removes_stopwords_and_punctuation(self) -> None:
        self.assertEqual(
            _fts_query("How do I configure nginx-proxy buffering?"),
            '"configure" OR "nginx" OR "proxy" OR "buffering"',
        )

    def test_legacy_virtual_rag_table_requires_fresh_database(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with patch("llm_client.db.core.DB", Path(directory) / "legacy.db"):
                conn, _ = get_connection()
                try:
                    conn.execute(
                        "CREATE VIRTUAL TABLE rag_chunks USING vec0("
                        "embedding FLOAT[3])"
                    )
                    with self.assertRaisesRegex(ValueError, "fresh database"):
                        ensure_schema(conn)
                finally:
                    close_connection()

    def test_fts_schema_rebuilds_index_for_existing_chunks(self) -> None:
        connection = sqlite3.connect(":memory:")
        try:
            connection.executescript(
                """
                CREATE TABLE rag_chunks (
                    embedding BLOB NOT NULL,
                    message_id INTEGER NOT NULL,
                    session_id TEXT NOT NULL,
                    chunk_index INTEGER NOT NULL,
                    chunk_type TEXT NOT NULL,
                    tool_name TEXT NOT NULL,
                    model TEXT NOT NULL,
                    embedding_model TEXT NOT NULL,
                    context_header TEXT NOT NULL,
                    content TEXT NOT NULL
                );
                INSERT INTO rag_chunks VALUES (
                    X'00000000', 1, 'session-a', 0, 'user', '', 'model-a',
                    'embedding-model', '', 'existing searchable phrase'
                );
                """
            )

            ensure_schema(connection)

            self.assertEqual(
                connection.execute(
                    """
                    SELECT content
                    FROM rag_chunks_fts
                    WHERE rag_chunks_fts MATCH 'searchable'
                    """
                ).fetchall(),
                [("existing searchable phrase",)],
            )
        finally:
            connection.close()

    def test_fts_schema_upgrades_tokenizer_and_rebuilds_existing_index(self) -> None:
        connection = sqlite3.connect(":memory:")
        try:
            connection.executescript(
                """
                CREATE TABLE rag_chunks (
                    embedding BLOB NOT NULL,
                    message_id INTEGER NOT NULL,
                    session_id TEXT NOT NULL,
                    chunk_index INTEGER NOT NULL,
                    chunk_type TEXT NOT NULL,
                    tool_name TEXT NOT NULL,
                    model TEXT NOT NULL,
                    embedding_model TEXT NOT NULL,
                    context_header TEXT NOT NULL,
                    content TEXT NOT NULL
                );
                INSERT INTO rag_chunks VALUES (
                    X'00000000', 1, 'session-a', 0, 'user', '', 'model-a',
                    'embedding-model', '', 'The chunks support chunking'
                );
                CREATE VIRTUAL TABLE rag_chunks_fts USING fts5(
                    content,
                    content='rag_chunks',
                    content_rowid='rowid',
                    tokenize='unicode61'
                );
                CREATE TRIGGER rag_chunks_fts_insert
                AFTER INSERT ON rag_chunks
                BEGIN
                    INSERT INTO rag_chunks_fts(rowid, content)
                    VALUES (new.rowid, new.content);
                END;
                CREATE TRIGGER rag_chunks_fts_delete
                AFTER DELETE ON rag_chunks
                BEGIN
                    INSERT INTO rag_chunks_fts(rag_chunks_fts, rowid, content)
                    VALUES ('delete', old.rowid, old.content);
                END;
                CREATE TRIGGER rag_chunks_fts_update
                AFTER UPDATE ON rag_chunks
                BEGIN
                    INSERT INTO rag_chunks_fts(rag_chunks_fts, rowid, content)
                    VALUES ('delete', old.rowid, old.content);
                    INSERT INTO rag_chunks_fts(rowid, content)
                    VALUES (new.rowid, new.content);
                END;
                """
            )

            ensure_schema(connection)
            connection.execute(
                """
                INSERT INTO rag_chunks VALUES (
                    X'00000000', 2, 'session-a', 1, 'user', '', 'model-a',
                    'embedding-model', '', 'An additional chunking example'
                )
                """
            )

            self.assertEqual(
                connection.execute(
                    """
                    SELECT content
                    FROM rag_chunks_fts
                    WHERE rag_chunks_fts MATCH 'chunked'
                    """
                ).fetchall(),
                [
                    ("The chunks support chunking",),
                    ("An additional chunking example",),
                ],
            )
        finally:
            connection.close()

    def test_ingest_cli_takes_model_and_path(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "session.md"
            path.write_text(
                "### user\n>2026-03-05 08:20:10 asking model-a\nHello\n",
                encoding="utf-8",
            )
            with (
                patch(
                    "sys.argv",
                    ["ingest", "--model", "test-embedding-model", str(path)],
                ),
                patch("llm_client.cli.ingest_file") as ingest_file_mock,
            ):
                ingest()

            ingest_file_mock.assert_called_once_with(
                path,
                embed_model="test-embedding-model",
                force=True,
                index_thoughts=False,
            )

    def test_ingest_cli_can_opt_in_to_thoughts(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "session.md"
            path.write_text(
                "### user\n>2026-03-05 08:20:10 asking model-a\nHello\n",
                encoding="utf-8",
            )
            with (
                patch(
                    "sys.argv",
                    [
                        "ingest",
                        "--model",
                        "test-embedding-model",
                        "--include-thoughts",
                        str(path),
                    ],
                ),
                patch("llm_client.cli.ingest_file") as ingest_file_mock,
            ):
                ingest()

            ingest_file_mock.assert_called_once_with(
                path,
                embed_model="test-embedding-model",
                force=True,
                index_thoughts=True,
            )

    def test_ingest_excludes_thought_chunks_by_default(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session_id = "87fbcccc-96f7-42e1-8e43-0939b6c301ee"
            path = root / f"2026-03-05_08-20-10_{session_id}.md"
            path.write_text(
                "### assistant_step\n>2026-03-05 08:20:10 from model-a\n"
                '{"type":"thought","summary":[{"type":"text",'
                '"text":"private reasoning"}]}\n\n'
                "### user (message_id=1)\n"
                ">2026-03-05 08:20:11 asking model-a\n"
                "A regular user question\n",
                encoding="utf-8",
            )

            with (
                patch("llm_client.db.core.DB", root / "rag.db"),
                patch(
                    "llm_client.ingest.embed_texts",
                    return_value=[[1.0, 0.0]],
                ) as embed_texts_mock,
            ):
                self.assertEqual(
                    ingest_file(path, embed_model="test-embedding-model"),
                    1,
                )
                indexed_chunks = read_session_chunks(session_id)

            self.assertEqual(len(indexed_chunks), 1)
            self.assertEqual(indexed_chunks[0]["chunk_type"], "question")
            self.assertNotIn("private reasoning", indexed_chunks[0]["content"])
            self.assertEqual(embed_texts_mock.call_count, 1)
            self.assertNotIn("private reasoning", embed_texts_mock.call_args.args[0][0])

    def test_ingest_stores_context_and_document_order_in_chunk_columns(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session_id = "87fbcccc-96f7-42e1-8e43-0939b6c301ee"
            path = root / f"2026-03-05_08-20-10_{session_id}.md"
            question = "How do I configure nginx proxy buffering?"
            path.write_text(
                "### user (message_id=10)\n"
                ">2026-03-05 08:20:10 asking model-a\n"
                f"{question}\n\n"
                "### assistant (message_id=11)\n"
                ">2026-03-05 08:20:11 from model-a\n"
                "## Nginx proxy buffering\n"
                "Set proxy_buffering on to enable response buffering.\n",
                encoding="utf-8",
            )

            with (
                patch("llm_client.db.core.DB", root / "rag.db"),
                patch(
                    "llm_client.ingest.embed_texts",
                    side_effect=lambda texts, **kwargs: [
                        [1.0, 0.0] for _ in texts
                    ],
                ) as embed_texts_mock,
            ):
                self.assertEqual(
                    ingest_file(path, embed_model="test-embedding-model"),
                    2,
                )
                chunks = read_session_chunks(session_id)

            self.assertEqual([chunk["chunk_index"] for chunk in chunks], [0, 1])
            self.assertEqual(
                [chunk["chunk_type"] for chunk in chunks],
                ["question", "answer"],
            )
            self.assertEqual(
                chunks[1]["context_header"],
                "### Question\n"
                "How do I configure nginx proxy buffering?\n\n"
                "### Section\nNginx proxy buffering",
            )
            embedding_inputs = embed_texts_mock.call_args.args[0]
            self.assertIn(question, embedding_inputs[1])
            self.assertIn("### Section\nNginx proxy buffering", embedding_inputs[1])

    def test_parse_exported_markdown_and_gate(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / (
                "2026-03-05_08-20-10_"
                "87fbcccc-96f7-42e1-8e43-0939b6c301ee.md"
            )
            path.write_text(
                "\n".join(
                    [
                        "### assistant_step",
                        ">2026-03-05 08:20:10 from model-a",
                        '{"type":"function_call","name":"read","id":"call-1",'
                        '"arguments":{"path":"notes.txt"}}',
                        "",
                        "### human_gate",
                        ">2026-03-05 08:20:11 from model-a",
                        '{"tool":"read","status":"approved","exit_status":0}',
                        "",
                        "### tool_result (message_id=102)",
                        ">2026-03-05 08:20:12 from model-a",
                        '{"type":"function_result","name":"read","call_id":"call-1",'
                        '"result":[{"type":"text","text":"{\\"content\\":\\"blue widget\\"}"}]}',
                        "",
                        "### user (message_id=103)",
                        ">2026-03-05 08:20:13 asking model-a",
                        "What is in the notes?",
                    ]
                ),
                encoding="utf-8",
            )

            session_id, created_at, turns = parse_markdown_log(path)

        self.assertEqual(session_id, "87fbcccc-96f7-42e1-8e43-0939b6c301ee")
        self.assertEqual(created_at, "2026-03-05 08:20:10")
        self.assertEqual(turns[0].chunk_type, "tool_call")
        self.assertEqual(turns[0].gate_meta, "approved exit=0")
        self.assertIsNone(turns[0].message_id)
        self.assertEqual(turns[1].content, "blue widget")
        self.assertEqual(turns[1].message_id, 102)
        self.assertEqual(turns[2].role, "user")
        self.assertEqual(turns[2].message_id, 103)

    def test_chunk_text_respects_maximum_and_overlap(self) -> None:
        chunks = chunk_text("word " * 120, max_chars=80, overlap=10)

        self.assertGreater(len(chunks), 1)
        self.assertTrue(all(len(chunk) <= 80 for chunk in chunks))

    def test_ingest_requires_message_ids(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "session.md"
            path.write_text(
                "### user\n>2026-03-05 08:20:10 asking model-a\n"
                "A message without an exported ID\n",
                encoding="utf-8",
            )

            with patch("llm_client.db.core.DB", Path(directory) / "rag.db"):
                with self.assertRaisesRegex(ValueError, "message ID missing"):
                    ingest_file(path, embed_model="test-embedding-model")

    def test_insert_chunks_batches_after_explicit_session_delete(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with patch("llm_client.db.core.DB", Path(directory) / "rag.db"):
                chunks = [
                    (7, 0, "question", None, "model-a", "", "first"),
                    (7, 1, "question", None, "model-a", "", "second"),
                ]
                embeddings = [
                    [1.0, 0.0],
                    [0.0, 1.0, 0.0],
                ]
                self.assertEqual(
                    insert_chunks(
                        "session-a",
                        chunks,
                        embeddings,
                        "test-embedding-model",
                    ),
                    2,
                )
                self.assertEqual(len(read_message_chunks(7)), 2)
                self.assertEqual(
                    query(
                        """
                        SELECT content
                        FROM rag_chunks_fts
                        WHERE rag_chunks_fts MATCH 'first'
                        """
                    ),
                    [{"content": "first"}],
                )

                delete_session_chunks("session-a")
                self.assertEqual(
                    query(
                        """
                        SELECT rowid
                        FROM rag_chunks_fts
                        WHERE rag_chunks_fts MATCH 'first'
                        """
                    ),
                    [],
                )
                self.assertEqual(
                    insert_chunks(
                        "session-a",
                        [chunks[0]],
                        [embeddings[0]],
                        "test-embedding-model",
                    ),
                    1,
                )
                self.assertEqual(len(read_session_chunks("session-a")), 1)
                with patch(
                    "llm_client.ingest.embed_texts",
                    return_value=[[1.0, 0.0]],
                ):
                    hits = search_chunks(None, "first", -1.0)
                self.assertEqual(len(hits), 1)

    def test_search_fuses_cosine_and_bm25_rankings(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with patch("llm_client.db.core.DB", Path(directory) / "rag.db"):
                insert_chunks(
                    "session-a",
                    [
                        (1, 0, "question", None, "model-a", "", "rare marker needle"),
                        (2, 1, "question", None, "model-a", "", "ordinary words"),
                    ],
                    [[0.8, 0.6], [1.0, 0.0]],
                    "test-embedding-model",
                )
                with patch(
                    "llm_client.ingest.embed_texts",
                    return_value=[[1.0, 0.0]],
                ):
                    hits = search_chunks(
                        None,
                        "rare marker needle",
                        -1.0,
                        limit=1,
                    )
                    thresholded_hits = search_chunks(
                        None,
                        "rare marker needle",
                        0.9,
                        limit=5,
                    )

                self.assertEqual(hits[0]["message_id"], 1)
                self.assertEqual(hits[0]["cosine_rank"], 2)
                self.assertEqual(hits[0]["bm25_rank"], 1)
                self.assertIsNotNone(hits[0]["bm25_score"])
                self.assertIsNotNone(hits[0]["cosine_similarity"])
                self.assertGreater(hits[0]["rrf_score"], 0)
                lexical_only = next(
                    hit for hit in thresholded_hits if hit["message_id"] == 1
                )
                self.assertIsNone(lexical_only["cosine_similarity"])
                self.assertEqual(lexical_only["bm25_rank"], 1)

    def test_search_filters_both_hybrid_searches_by_chunk_type(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with patch("llm_client.db.core.DB", Path(directory) / "rag.db"):
                insert_chunks(
                    "session-a",
                    [
                        (1, 0, "question", None, "model-a", "", "shared marker"),
                        (2, 1, "answer", None, "model-a", "", "shared marker"),
                    ],
                    [[1.0, 0.0], [0.0, 1.0]],
                    "test-embedding-model",
                )
                with patch(
                    "llm_client.ingest.embed_texts",
                    return_value=[[1.0, 0.0]],
                ):
                    hits = search_chunks(
                        None,
                        "shared marker",
                        -1.0,
                        limit=5,
                        chunk_types=["answer"],
                    )

                self.assertEqual([hit["message_id"] for hit in hits], [2])
                self.assertIsNotNone(hits[0]["cosine_similarity"])
                self.assertIsNotNone(hits[0]["bm25_score"])

    def test_ingest_indexes_chunks_and_reingest_cleans_old_rows(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / (
                "2026-03-05_08-20-10_"
                "87fbcccc-96f7-42e1-8e43-0939b6c301ee.md"
            )
            path.write_text(
                "### user (message_id=1)\n>2026-03-05 08:20:10 asking model-a\n"
                "blue widget in the notes\n",
                encoding="utf-8",
            )
            vector = [1.0, 0.0, 0.0]
            with patch("llm_client.db.core.DB", root / "rag.db"):
                insert_record(
                    "sessions",
                    {"id": "87fbcccc-96f7-42e1-8e43-0939b6c301ee"},
                )
                insert_record(
                    "messages",
                    {
                        "session_id": "87fbcccc-96f7-42e1-8e43-0939b6c301ee",
                        "role": "user",
                        "content": "blue widget in the notes",
                        "metadata": '{"model":"model-a"}',
                    },
                )
                with patch(
                    "llm_client.ingest.embed_texts",
                    side_effect=lambda texts, **kwargs: [vector for _ in texts],
                ):
                    self.assertEqual(
                        ingest_file(path, embed_model="test-embedding-model"),
                        1,
                    )
                    with patch(
                        "llm_client.ingest.embed_texts",
                        return_value=[vector],
                    ):
                        hits = search_chunks(
                            "model-a",
                            "blue widget",
                            0.8,
                            limit=1,
                        )

                    self.assertEqual(len(hits), 1)
                    self.assertIn("blue widget", hits[0]["content"])
                    self.assertEqual(hits[0]["message_id"], 1)
                    self.assertAlmostEqual(hits[0]["cosine_similarity"], 1.0)
                    self.assertIsNotNone(read_chunk(hits[0]["id"]))
                    self.assertEqual(len(read_message_chunks(1)), 1)
                    self.assertEqual(len(read_session_chunks(
                        "87fbcccc-96f7-42e1-8e43-0939b6c301ee"
                    )), 1)
                    self.assertEqual(
                        search_chunks(
                            "other-model",
                            "blue widget",
                            -1.0,
                            limit=1,
                        ),
                        [],
                    )
                    self.assertEqual(
                        ingest_file(path, embed_model="test-embedding-model"),
                        0,
                    )
                    self.assertEqual(
                        ingest_file(
                            path,
                            embed_model="test-embedding-model",
                            force=True,
                        ),
                        1,
                    )
                    with self.assertRaisesRegex(ValueError, "fresh database"):
                        ingest_file(
                            path,
                            embed_model="different-model",
                            force=True,
                        )

                self.assertEqual(len(read_session_chunks(
                    "87fbcccc-96f7-42e1-8e43-0939b6c301ee"
                )), 1)
                self.assertEqual(
                    len(
                        get_session_messages(
                            "87fbcccc-96f7-42e1-8e43-0939b6c301ee"
                        )
                    ),
                    1,
                )
                self.assertEqual(
                    query(
                        """
                        SELECT name FROM sqlite_master
                        WHERE type = 'table' AND name = 'rag_chunks'
                        """
                    ),
                    [{"name": "rag_chunks"}],
                )
                with patch(
                    "llm_client.ingest.embed_texts",
                    return_value=[[0.0, 1.0, 0.0]],
                ):
                    self.assertEqual(
                        search_chunks(
                            None,
                            "unrelated query",
                            0.9,
                            limit=5,
                        ),
                        [],
                    )


if __name__ == "__main__":
    unittest.main()
