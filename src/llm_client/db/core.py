import os
import sqlite3
from collections.abc import Mapping, Sequence
from functools import wraps
from pathlib import Path
from typing import Callable, Concatenate, Literal

import sqlite_vec

from pydantic import JsonValue

from llm_client.models import MessageRow, SessionRow

type SQLValue = str | int | float | bytes | None
type Table = Literal["messages", "sessions"]
type InsertTable = Literal["messages", "sessions", "rag_chunks"]
type Updates = list[tuple[list[str | int], JsonValue]]
type SQLParams = Sequence[SQLValue] | Mapping[str, SQLValue]
type RAGChunk = tuple[int, int, str, str | None, str, str, str]

TABLE_COLUMNS = {
    "messages": frozenset(MessageRow.model_fields),
    "sessions": frozenset(SessionRow.model_fields),
}
RAG_CHUNK_COLUMNS = frozenset(
    {
        "embedding",
        "message_id",
        "session_id",
        "chunk_index",
        "chunk_type",
        "tool_name",
        "model",
        "embedding_model",
        "context_header",
        "content",
    }
)

DB = Path(
    os.getenv(
        "LLM_CLIENT_DB_PATH", Path.home() / ".local" / "share" / "llm-cli" / ".db"
    )
)
RAG_SCHEMA = Path(__file__).with_name("rag_schema.sql")
RAG_FTS_SCHEMA = Path(__file__).with_name("rag_fts.sql")
RAG_FTS_TOKENIZER = "porter unicode61 remove_diacritics 2"
CONNECTION: sqlite3.Connection | None = None
CURSOR: sqlite3.Cursor | None = None


def get_connection() -> tuple[sqlite3.Connection, sqlite3.Cursor]:
    global CONNECTION, CURSOR
    if CONNECTION is None:
        DB.parent.mkdir(parents=True, exist_ok=True)
        connection = sqlite3.connect(DB)
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA foreign_keys = ON")
        try:
            connection.enable_load_extension(True)
            try:
                sqlite_vec.load(connection)
            finally:
                connection.enable_load_extension(False)
        except Exception:
            connection.close()
            raise
        CONNECTION = connection
    if CURSOR is None:
        CURSOR = CONNECTION.cursor()
    return CONNECTION, CURSOR


def close_connection() -> None:
    global CONNECTION, CURSOR
    conn, cursor = CONNECTION, CURSOR
    CONNECTION = None
    CURSOR = None
    try:
        if cursor is not None:
            cursor.close()
    finally:
        if conn is not None:
            conn.close()


def ensure_schema(conn: sqlite3.Connection) -> None:
    sql_path = os.getenv(
        "LLM_CLIENT_SCHEMA_PATH", Path(__file__).with_name("schema.sql")
    )
    sql = Path(sql_path).read_text(encoding="utf-8")
    conn.executescript(sql)
    rag_table = conn.execute(
        "SELECT sql FROM sqlite_master WHERE name = 'rag_chunks'"
    ).fetchone()
    if rag_table is not None and "CREATE VIRTUAL TABLE" in rag_table[0].upper():
        raise ValueError(
            "This database uses the legacy virtual rag_chunks table, which cannot "
            "support the FTS index. Set LLM_CLIENT_DB_PATH to a fresh database "
            "and re-ingest the sessions."
        )
    conn.executescript(RAG_SCHEMA.read_text(encoding="utf-8"))
    existing_columns = {
        row[1] for row in conn.execute("PRAGMA table_info(rag_chunks)")
    }
    missing_columns = RAG_CHUNK_COLUMNS - existing_columns
    if missing_columns:
        raise ValueError(
            "The RAG schema is outdated; drop rag_chunks_fts and rag_chunks, "
            "then re-ingest the sessions."
        )
    fts_schema = conn.execute(
        "SELECT sql FROM sqlite_master "
        "WHERE type = 'table' AND name = 'rag_chunks_fts'"
    ).fetchone()
    rebuild_fts = (
        fts_schema is None
        or f"tokenize='{RAG_FTS_TOKENIZER}'" not in fts_schema[0].lower()
    )
    if fts_schema is not None and rebuild_fts:
        conn.execute("DROP TABLE rag_chunks_fts")
    conn.executescript(RAG_FTS_SCHEMA.read_text(encoding="utf-8"))
    if rebuild_fts:
        conn.execute(
            "INSERT INTO rag_chunks_fts(rag_chunks_fts) VALUES ('rebuild')"
        )


def validate_table(
    table: str,
    *,
    allow_applications: bool = False,
    allow_rag_chunks: bool = False,
) -> None:
    if table not in TABLE_COLUMNS and not (
        (allow_applications and table == "applications")
        or (allow_rag_chunks and table == "rag_chunks")
    ):
        raise ValueError(f"Unsupported table: {table!r}")


def db_op[**P, R](
    func: Callable[Concatenate[sqlite3.Connection, sqlite3.Cursor, P], R],
) -> Callable[P, R]:
    @wraps(func)
    def wrapper(*args: P.args, **kwargs: P.kwargs) -> R:
        try:
            conn, cursor = get_connection()
            ensure_schema(conn)
            with conn:
                return func(conn, cursor, *args, **kwargs)
        finally:
            close_connection()

    return wrapper


@db_op
def read_record(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: Literal["messages", "sessions", "applications", "rag_chunks"],
    record_id: str | int,
) -> dict[str, SQLValue] | None:
    validate_table(
        table,
        allow_applications=True,
        allow_rag_chunks=True,
    )
    if table == "rag_chunks":
        cursor.execute(
            "SELECT rowid AS id, * FROM rag_chunks WHERE rowid = ?",
            (record_id,),
        )
    else:
        cursor.execute(f"SELECT * FROM {table} WHERE id = ?", (record_id,))
    record = cursor.fetchone()
    return dict(record) if record else None


@db_op
def insert_record(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: Table,
    record: Mapping[str, SQLValue],
) -> str | None:
    validate_table(table)
    unknown = record.keys() - TABLE_COLUMNS[table]
    if unknown:
        raise ValueError(f"Unsupported columns for {table}: {sorted(unknown)!r}")
    if not record:
        raise ValueError("Cannot insert an empty record")
    columns = ", ".join(f'"{column}"' for column in record)
    placeholders = ", ".join("?" for _ in record)
    values = tuple(record.values())
    cursor.execute(
        f"INSERT INTO {table} ({columns}) VALUES ({placeholders}) RETURNING id",
        values,
    )
    return cursor.fetchone()[0]


@db_op
def insert_records(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: InsertTable,
    records: Sequence[Mapping[str, SQLValue]],
) -> int:
    if table == "rag_chunks":
        allowed_columns = RAG_CHUNK_COLUMNS
    elif table in TABLE_COLUMNS:
        allowed_columns = TABLE_COLUMNS[table]
    else:
        raise ValueError(f"Unsupported table: {table!r}")

    def validate_columns(columns: Sequence[str]) -> None:
        if not columns:
            raise ValueError("Cannot insert an empty record")
        unknown = set(columns) - allowed_columns
        if unknown:
            raise ValueError(f"Unsupported columns for {table}: {sorted(unknown)!r}")

    if not records:
        return 0
    columns = tuple(records[0])
    validate_columns(columns)
    if any(set(record) != set(columns) for record in records):
        raise ValueError("All records in a batch must have the same columns")
    column_sql = ", ".join(f'"{column}"' for column in columns)
    placeholders = ", ".join("?" for _ in columns)
    cursor.executemany(
        f"INSERT INTO {table} ({column_sql}) VALUES ({placeholders})",
        [tuple(record[column] for column in columns) for record in records],
    )
    return len(records)


@db_op
def delete_record(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: Table,
    record_id: str,
) -> None:
    validate_table(table)
    cursor.execute(f"DELETE FROM {table} WHERE id = ?", (record_id,))
    cursor.execute("SELECT changes()")
    changes = cursor.fetchone()[0]
    if changes == 0:
        raise LookupError(f"Record not found: {record_id!r}")
    return changes


@db_op
def update_record(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: Table,
    record_id: str,
    updates: Mapping[str, SQLValue],
) -> None:
    validate_table(table)
    unknown = updates.keys() - TABLE_COLUMNS[table]
    if unknown:
        raise ValueError(f"Unsupported columns for {table}: {sorted(unknown)!r}")
    if not updates:
        raise ValueError("Cannot update with an empty record")
    columns = [column for column in updates if column != "modified_date"]
    assignments = [f'"{column}" = ?' for column in columns]
    assignments.append("modified_date = CURRENT_TIMESTAMP")
    cursor.execute(
        f"UPDATE {table} SET {', '.join(assignments)} WHERE id = ?",
        (*[updates[column] for column in columns], record_id),
    )
    if cursor.rowcount == 0:
        raise LookupError(f"Record not found: {record_id!r}")


@db_op
def count_records(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    table: Table,
) -> int:
    validate_table(table)
    cursor.execute(f"SELECT COUNT(*) FROM {table}")
    return cursor.fetchone()[0]


@db_op
def query(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    sql: str,
    params: SQLParams = (),
) -> list[dict[str, SQLValue]]:
    cursor.execute(sql, params)
    return [dict(row) for row in cursor.fetchall()]


@db_op
def rag_cosine_search(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    *,
    query_embedding: Sequence[float],
    embedding_model: str,
    sim_thold: float,
    model: str | None = None,
    limit: int | None = None,
    chunk_types: Sequence[str] | None = None,
) -> list[dict[str, object]]:
    if not -1.0 <= sim_thold <= 1.0:
        raise ValueError("Cosine similarity threshold must be between -1 and 1")
    if limit is not None and limit <= 0:
        raise ValueError("Search limit must be greater than zero")
    if not query_embedding:
        raise ValueError("Query embedding must not be empty")

    filters = ["embedding_model = :embedding_model"]
    parameters: dict[str, SQLValue] = {
        "query_vec": sqlite_vec.serialize_float32(query_embedding),
        "embedding_model": embedding_model,
        "sim_thold": sim_thold,
    }
    if model is not None:
        filters.append("model = :model")
        parameters["model"] = model
    if chunk_types:
        placeholders = []
        for index, chunk_type in enumerate(chunk_types):
            parameter = f"chunk_type_{index}"
            placeholders.append(f":{parameter}")
            parameters[parameter] = chunk_type
        filters.append(f"chunk_type IN ({', '.join(placeholders)})")
    filter_clause = " AND ".join(filters)

    cursor.execute(
        f"SELECT COUNT(*) FROM rag_chunks WHERE {filter_clause}",
        parameters,
    )
    chunk_count = cursor.fetchone()[0]
    if chunk_count == 0:
        return []

    parameters["limit"] = (
        min(chunk_count, limit) if limit is not None else chunk_count
    )

    cursor.execute(
        f"""
        WITH nearest AS (
            SELECT
                rowid AS id,
                message_id,
                session_id,
                chunk_index,
                chunk_type,
                tool_name,
                model,
                embedding_model,
                context_header,
                content,
                vec_distance_cosine(embedding, :query_vec) AS distance
            FROM rag_chunks
            WHERE {filter_clause}
        )
        SELECT
            id,
            message_id,
            session_id,
            chunk_index,
            chunk_type,
            tool_name,
            model,
            embedding_model,
            context_header,
            content,
            distance AS cosine_distance,
            1.0 - distance AS cosine_similarity
        FROM nearest
        WHERE 1.0 - distance >= :sim_thold
        ORDER BY distance
        LIMIT :limit
        """,
        parameters,
    )
    rows = cursor.fetchall()
    return [dict(row) for row in rows]


@db_op
def rag_bm25_search(
    conn: sqlite3.Connection,
    cursor: sqlite3.Cursor,
    *,
    fts_query: str,
    embedding_model: str,
    model: str | None = None,
    limit: int | None = None,
    chunk_types: Sequence[str] | None = None,
) -> list[dict[str, object]]:
    if limit is not None and limit <= 0:
        raise ValueError("Search limit must be greater than zero")
    if not fts_query:
        return []

    parameters: dict[str, str | int] = {
        "fts_query": fts_query,
        "embedding_model": embedding_model,
    }
    filters = ["rag_chunks.embedding_model = :embedding_model"]
    if model is not None:
        filters.append("rag_chunks.model = :model")
        parameters["model"] = model
    if chunk_types:
        placeholders = []
        for index, chunk_type in enumerate(chunk_types):
            parameter = f"chunk_type_{index}"
            placeholders.append(f":{parameter}")
            parameters[parameter] = chunk_type
        filters.append(f"rag_chunks.chunk_type IN ({', '.join(placeholders)})")

    limit_clause = ""
    if limit is not None:
        limit_clause = "LIMIT :limit"
        parameters["limit"] = limit

    cursor.execute(
        f"""
        SELECT
            rag_chunks.rowid AS id,
            rag_chunks.message_id,
            rag_chunks.session_id,
            rag_chunks.chunk_index,
            rag_chunks.chunk_type,
            rag_chunks.tool_name,
            rag_chunks.model,
            rag_chunks.embedding_model,
            rag_chunks.context_header,
            rag_chunks.content,
            bm25(rag_chunks_fts) AS bm25_score
        FROM rag_chunks_fts
        JOIN rag_chunks ON rag_chunks.rowid = rag_chunks_fts.rowid
        WHERE rag_chunks_fts MATCH :fts_query
          AND {' AND '.join(filters)}
        ORDER BY bm25_score
        {limit_clause}
        """,
        parameters,
    )
    return [dict(row) for row in cursor.fetchall()]
