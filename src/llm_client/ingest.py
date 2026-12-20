from __future__ import annotations

import json
import math
import os
import re
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from llm_client.db.core import RAGChunk

TURN_HEADER_RE = re.compile(
    r"^### (?P<kind>user|assistant|assistant_step|human_gate|tool_result)"
    r"(?: \(message_id=(?P<message_id>\d+)\))?\n"
    r">(?P<timestamp>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) "
    r"(?:asking|from) (?P<model>.+?)\s*$",
    re.MULTILINE,
)
FILENAME_RE = re.compile(
    r"^(?P<date>\d{4}-\d{2}-\d{2})_(?P<time>\d{2}-\d{2}-\d{2})_"
    r"(?P<sid>[0-9a-fA-F-]+)$"
)
MARKDOWN_HEADING_RE = re.compile(r"^ {0,3}#{1,6}[ \t]+(.+?)[ \t]*#*[ \t]*$")
CODE_FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
RAG_CHUNK_TYPES = {
    "user": "question",
    "assistant": "answer",
    "tool_result": "tool",
    "thought": "thought",
}


@dataclass(slots=True)
class ParsedTurn:
    role: str
    chunk_type: str
    model: str
    timestamp: str
    content: str
    tool_name: str | None = None
    gate_meta: str | None = None
    message_id: int | None = None


def _unwrap_tool_result(raw_body: str) -> tuple[str, str, str] | None:
    try:
        payload = json.loads(raw_body)
    except json.JSONDecodeError:
        return ("tool_result", "unknown", raw_body) if raw_body else None
    if not isinstance(payload, dict):
        return ("tool_result", "unknown", raw_body) if raw_body else None

    tool_name = payload.get("name")
    if not isinstance(tool_name, str):
        tool_name = "unknown"
    results = payload.get("result", [])
    if not isinstance(results, list):
        return None

    parts: list[str] = []
    for item in results:
        if not isinstance(item, dict):
            continue
        text = item.get("text", "")
        if not isinstance(text, str) or not text:
            continue
        try:
            inner = json.loads(text)
        except json.JSONDecodeError:
            parts.append(text)
            continue
        if isinstance(inner, dict):
            extracted = (
                inner.get("content")
                or inner.get("output")
                or inner.get("stdout")
                or inner.get("text")
            )
            parts.append(str(extracted) if extracted is not None else text)
        else:
            parts.append(text)

    combined = "\n".join(part.strip() for part in parts if part.strip())
    return ("tool_result", tool_name, combined) if combined else None


def _unwrap_assistant_step(raw_body: str) -> tuple[str, str | None, str] | None:
    try:
        payload = json.loads(raw_body)
    except json.JSONDecodeError:
        return ("assistant", None, raw_body) if raw_body else None
    if not isinstance(payload, dict):
        return None

    step_type = payload.get("type")
    if step_type == "thought":
        summary = payload.get("summary", [])
        if not isinstance(summary, list):
            return None
        texts = [
            item["text"].strip()
            for item in summary
            if isinstance(item, dict)
            and isinstance(item.get("text"), str)
            and item["text"].strip()
        ]
        return ("thought", None, "\n\n".join(texts)) if texts else None
    if step_type == "function_call":
        tool_name = payload.get("name", "unknown")
        if not isinstance(tool_name, str):
            tool_name = "unknown"
        arguments = payload.get("arguments", {})
        return (
            "tool_call",
            tool_name,
            json.dumps(arguments, indent=2, ensure_ascii=False),
        )
    if step_type == "model_output":
        content = payload.get("content", [])
        if not isinstance(content, list):
            return None
        text = "".join(
            item.get("text", "")
            for item in content
            if isinstance(item, dict) and isinstance(item.get("text"), str)
        ).strip()
        return ("assistant", None, text) if text else None
    return None


def parse_markdown_log(
    path: Path,
    *,
    max_tool_chars: int = 8000,
) -> tuple[str, str, list[ParsedTurn]]:
    text = path.read_text(encoding="utf-8")
    matches = list(TURN_HEADER_RE.finditer(text))
    if not matches:
        raise ValueError(f"No valid conversation turn headers found in {path}")

    file_match = FILENAME_RE.match(path.stem)
    if file_match:
        session_id = file_match.group("sid")
        created_at = (
            f"{file_match.group('date')} "
            f"{file_match.group('time').replace('-', ':')}"
        )
    else:
        session_id = path.stem
        created_at = matches[0].group("timestamp")

    turns: list[ParsedTurn] = []
    for index, match in enumerate(matches):
        kind = match.group("kind")
        timestamp = match.group("timestamp")
        model = match.group("model").strip()
        message_id = (
            int(match.group("message_id"))
            if match.group("message_id") is not None
            else None
        )
        end = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        body = text[match.end() : end].strip()
        if not body:
            continue

        if kind == "human_gate":
            if turns and turns[-1].chunk_type == "tool_call":
                try:
                    gate = json.loads(body)
                except json.JSONDecodeError:
                    continue
                if isinstance(gate, dict) and gate.get("tool") == turns[-1].tool_name:
                    status = gate.get("status", "unknown")
                    exit_code = gate.get("exit_status")
                    turns[-1].gate_meta = (
                        f"{status} exit={exit_code}"
                        if exit_code is not None
                        else status
                    )
            continue

        if kind == "user":
            turns.append(
                ParsedTurn(
                    "user", "user", model, timestamp, body, message_id=message_id
                )
            )
        elif kind == "assistant":
            turns.append(
                ParsedTurn(
                    "assistant",
                    "assistant",
                    model,
                    timestamp,
                    body,
                    message_id=message_id,
                )
            )
        elif kind == "assistant_step":
            unwrapped = _unwrap_assistant_step(body)
            if unwrapped is not None:
                chunk_type, tool_name, content = unwrapped
                turns.append(
                    ParsedTurn(
                        "assistant",
                        chunk_type,
                        model,
                        timestamp,
                        content,
                        tool_name,
                        message_id=message_id,
                    )
                )
        elif kind == "tool_result":
            unwrapped = _unwrap_tool_result(body)
            if unwrapped is not None:
                chunk_type, tool_name, content = unwrapped
                if len(content) > max_tool_chars:
                    content = content[:max_tool_chars] + "\n...[truncated]"
                turns.append(
                    ParsedTurn(
                        "tool",
                        chunk_type,
                        model,
                        timestamp,
                        content,
                        tool_name,
                        message_id=message_id,
                    )
                )

    return session_id, created_at, turns


def _chunk_text_spans(
    text: str,
    max_chars: int = 1200,
    overlap: int = 150,
) -> list[tuple[str, int]]:
    text = text.strip()
    if not text:
        return []
    if max_chars <= 0 or overlap < 0 or overlap >= max_chars:
        raise ValueError("chunk size must be positive and overlap smaller than chunk size")
    if len(text) <= max_chars:
        return [(text, 0)]

    chunks: list[tuple[str, int]] = []
    start = 0
    while start < len(text):
        end = min(start + max_chars, len(text))
        if end < len(text):
            window = text[start:end]
            split_at = -1
            for separator in ("\n\n", "\n```", "\n### ", "\n", " "):
                position = window.rfind(separator, max_chars // 2)
                if position != -1:
                    split_at = start + position + len(separator)
                    break
            if split_at > start:
                end = split_at

        raw_piece = text[start:end]
        piece = raw_piece.strip()
        if piece:
            chunks.append((piece, start + len(raw_piece) - len(raw_piece.lstrip())))
        if end >= len(text):
            break
        start = max(end - overlap, start + 1)
    return chunks


def chunk_text(text: str, max_chars: int = 1200, overlap: int = 150) -> list[str]:
    return [
        piece
        for piece, _ in _chunk_text_spans(
            text,
            max_chars=max_chars,
            overlap=overlap,
        )
    ]


def _markdown_heading_at(text: str, position: int) -> str | None:
    heading: str | None = None
    fence_marker: str | None = None
    fence_length = 0
    offset = 0
    for line in text.splitlines(keepends=True):
        if offset > position:
            break
        line_content = line.rstrip("\r\n")
        fence_match = CODE_FENCE_RE.match(line_content)
        if fence_match:
            marker = fence_match.group(1)
            if fence_marker is None:
                fence_marker = marker[0]
                fence_length = len(marker)
            elif marker[0] == fence_marker and len(marker) >= fence_length:
                fence_marker = None
                fence_length = 0
        elif fence_marker is None:
            heading_match = MARKDOWN_HEADING_RE.match(line_content)
            if heading_match:
                heading = heading_match.group(1).strip().rstrip("#").strip()
        offset += len(line)
    return heading


def _context_header(question: str, heading: str | None) -> str:
    sections: list[str] = []
    compact_question = " ".join(question.split())[:240]
    if compact_question:
        sections.append(f"### Question\n{compact_question}")
    if heading:
        compact_heading = " ".join(heading.split())[:120]
        sections.append(f"### Section\n{compact_heading}")
    return "\n\n".join(sections)


def embed_texts(
    texts: list[str],
    *,
    model: str,
    base_url: str | None = None,
) -> list[list[float]]:
    if not texts:
        return []
    base_url = base_url or os.getenv("LLM_CLIENT_EMBEDDING_BASE_URL")
    if not base_url:
        raise ValueError("LLM_CLIENT_EMBEDDING_BASE_URL is required")

    headers = {"Content-Type": "application/json"}
    api_key = os.getenv("LLM_CLIENT_EMBEDDING_API_KEY")
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    request = urllib.request.Request(
        f"{base_url.rstrip('/')}/v1/embeddings",
        data=json.dumps({"model": model, "input": texts}).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            data: Any = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        detail = error.read(2049).decode("utf-8", errors="replace").strip()
        if len(detail) > 2048:
            detail = f"{detail[:2048]}..."
        message = f"Embedding server returned HTTP {error.code} ({error.reason})"
        if detail:
            message = f"{message}: {detail}"
        raise ValueError(message) from error
    if not isinstance(data, dict):
        raise ValueError("Embedding server returned an unexpected response")
    rows = data.get("data")
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise ValueError("Embedding server returned an invalid response")
    if len(rows) != len(texts):
        raise ValueError("Embedding server returned an unexpected embeddings response")
    indices = [row.get("index") for row in rows]
    if any(index is not None for index in indices):
        if not all(
            isinstance(index, int) and not isinstance(index, bool)
            for index in indices
        ) or set(indices) != set(range(len(texts))):
            raise ValueError("Embedding server returned invalid embedding indices")
        rows = sorted(rows, key=lambda row: row["index"])
    embeddings = [row.get("embedding") for row in rows]
    if (
        not isinstance(embeddings, list)
        or len(embeddings) != len(texts)
        or not all(
            isinstance(vector, list)
            and bool(vector)
            and all(
                isinstance(value, (int, float))
                and not isinstance(value, bool)
                and math.isfinite(value)
                for value in vector
            )
            for vector in embeddings
        )
    ):
        raise ValueError("Embedding server returned an unexpected embeddings response")
    return embeddings


def ingest_file(
    path: Path,
    *,
    embed_model: str,
    force: bool = False,
    index_thoughts: bool = False,
    index_tool_results: bool = True,
) -> int:
    session_id, _, turns = parse_markdown_log(path)
    from llm_client.db.rag_chunks import (
        delete_session_chunks,
        get_embedding_model,
        insert_chunks,
        read_session_chunks,
    )

    if not force and read_session_chunks(session_id):
        print(f"Skipping existing session {session_id} (use --force to re-ingest)")
        return 0

    current_model = get_embedding_model()
    if current_model is not None and current_model != embed_model:
        raise ValueError(
            f"The session index uses embedding model {current_model!r}, "
            f"not {embed_model!r}; use a fresh database to change models"
        )

    indexed_types = {"user", "assistant"}
    if index_thoughts:
        indexed_types.add("thought")
    if index_tool_results:
        indexed_types.add("tool_result")

    chunks: list[RAGChunk] = []
    current_question = ""
    document_chunk_index = 0
    for turn in turns:
        if turn.chunk_type == "user":
            current_question = turn.content
        if turn.chunk_type not in indexed_types:
            continue
        if turn.message_id is None:
            raise ValueError(
                f"{path}: message ID missing for {turn.chunk_type} turn; "
                "re-export the session before ingesting"
            )

        chunk_type = RAG_CHUNK_TYPES[turn.chunk_type]
        label = (
            f"{chunk_type}:{turn.tool_name}"
            if turn.tool_name
            else chunk_type
        )
        for piece, position in _chunk_text_spans(turn.content):
            context_header = _context_header(
                current_question,
                _markdown_heading_at(turn.content, position),
            )
            content = f"[{label} | {turn.model}]\n{piece}"
            chunks.append(
                (
                    turn.message_id,
                    document_chunk_index,
                    chunk_type,
                    turn.tool_name,
                    turn.model,
                    context_header,
                    content,
                )
            )
            document_chunk_index += 1

    embeddings: list[list[float]] = []
    for offset in range(0, len(chunks), 32):
        batch = chunks[offset : offset + 32]
        embeddings.extend(
            embed_texts(
                [
                    f"{chunk[5]}\n\n{chunk[6]}" if chunk[5] else chunk[6]
                    for chunk in batch
                ],
                model=embed_model,
            )
        )

    if force:
        delete_session_chunks(session_id)
    inserted = insert_chunks(
        session_id,
        chunks,
        embeddings,
        embed_model,
    )
    print(f"Ingested {path.name}: {len(turns)} turns -> {inserted} chunks")
    return inserted
