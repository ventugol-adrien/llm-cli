import re
from collections.abc import Sequence

import sqlite_vec

from llm_client.db.core import (
    RAGChunk,
    SQLValue,
    insert_records,
    query,
    rag_bm25_search,
    rag_cosine_search,
    read_record,
)

RRF_K = 60
MIN_CANDIDATES = 20
STOPWORDS = frozenset(
    """
    a about after all also am an and any are as at be because been before being
    between both but by can could did do does doing down during each few for from
    further had has have having he her here hers herself him himself his how i
    if in into is it its itself just me more most my myself no nor not of off on
    once only or other our ours ourselves out over own same she should so some
    such than that the their theirs them themselves then there these they this
    those through to too under until up very was we were what when where which
    while who whom why will with would you your yours yourself yourselves
    """.split()
)


def _fts_query(sentence: str) -> str:
    terms = re.findall(r"[^\W_]+", sentence, flags=re.UNICODE)
    terms = [term.casefold() for term in terms]
    terms = [term for term in terms if term not in STOPWORDS]
    return " OR ".join(f'"{term}"' for term in terms)


def insert_chunks(
    session_id: str,
    chunks: Sequence[RAGChunk],
    embeddings: Sequence[Sequence[float]],
    embed_model: str,
) -> int:
    if len(chunks) != len(embeddings):
        raise ValueError("Each RAG chunk must have exactly one embedding")
    if any(not embedding for embedding in embeddings):
        raise ValueError("Embeddings must not be empty")

    records = [
        {
            "embedding": sqlite_vec.serialize_float32(embedding),
            "message_id": message_id,
            "session_id": session_id,
            "chunk_index": chunk_index,
            "chunk_type": chunk_type,
            "tool_name": tool_name or "",
            "model": model,
            "embedding_model": embed_model,
            "context_header": context_header,
            "content": content,
        }
        for (
            message_id,
            chunk_index,
            chunk_type,
            tool_name,
            model,
            context_header,
            content,
        ), embedding in zip(chunks, embeddings, strict=True)
    ]
    return insert_records("rag_chunks", records)


def delete_session_chunks(session_id: str) -> None:
    query("DELETE FROM rag_chunks WHERE session_id = ?", (session_id,))


def read_chunk(chunk_id: int) -> dict[str, SQLValue] | None:
    return read_record("rag_chunks", chunk_id)


def read_message_chunks(message_id: int) -> list[dict[str, SQLValue]]:
    return query(
        """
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
            content
        FROM rag_chunks
        WHERE message_id = ?
        ORDER BY chunk_index
        """,
        (message_id,),
    )


def read_session_chunks(session_id: str) -> list[dict[str, SQLValue]]:
    return query(
        """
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
            content
        FROM rag_chunks
        WHERE session_id = ?
        ORDER BY chunk_index
        """,
        (session_id,),
    )


def get_embedding_model() -> str | None:
    rows = query("SELECT embedding_model FROM rag_chunks LIMIT 1")
    if not rows:
        return None
    model = rows[0]["embedding_model"]
    if not isinstance(model, str):
        raise ValueError("RAG chunk has invalid embedding-model metadata")
    return model


def search_chunks(
    model: str | None,
    sentence: str,
    sim_thold: float,
    *,
    limit: int | None = None,
    chunk_types: Sequence[str] | None = None,
) -> list[dict[str, object]]:
    """Search by sentence, optionally filtering by model and chunk type."""
    from llm_client.ingest import embed_texts

    embedding_model = get_embedding_model()
    if embedding_model is None:
        return []
    query_embedding = embed_texts([sentence], model=embedding_model)[0]
    candidate_limit = max(MIN_CANDIDATES, limit * 4) if limit is not None else None
    cosine_hits = rag_cosine_search(
        query_embedding=query_embedding,
        embedding_model=embedding_model,
        model=model,
        sim_thold=sim_thold,
        limit=candidate_limit,
        chunk_types=chunk_types,
    )
    fts_query = _fts_query(sentence)
    bm25_hits = rag_bm25_search(
        fts_query=fts_query,
        embedding_model=embedding_model,
        model=model,
        limit=candidate_limit,
        chunk_types=chunk_types,
    )

    fused: dict[int, dict[str, object]] = {}
    for hits, rank_field in (
        (cosine_hits, "cosine_rank"),
        (bm25_hits, "bm25_rank"),
    ):
        for rank, hit in enumerate(hits, start=1):
            chunk_id = hit["id"]
            if not isinstance(chunk_id, int):
                raise ValueError("RAG search returned an invalid chunk ID")
            result = fused.setdefault(
                chunk_id,
                {
                    **hit,
                    "cosine_distance": None,
                    "cosine_similarity": None,
                    "cosine_rank": None,
                    "bm25_score": None,
                    "bm25_rank": None,
                    "rrf_score": 0.0,
                },
            )
            result.update(hit)
            result[rank_field] = rank
            result["rrf_score"] = float(result["rrf_score"]) + (
                1.0 / (RRF_K + rank)
            )

    results = sorted(
        fused.values(),
        key=lambda result: float(result["rrf_score"]),
        reverse=True,
    )
    return results[:limit] if limit is not None else results
