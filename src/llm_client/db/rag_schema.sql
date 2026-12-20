CREATE TABLE IF NOT EXISTS rag_chunks (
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

CREATE INDEX IF NOT EXISTS idx_rag_chunks_turn
    ON rag_chunks(chunk_type, chunk_index);

CREATE INDEX IF NOT EXISTS idx_rag_chunks_message
    ON rag_chunks(message_id);

CREATE INDEX IF NOT EXISTS idx_rag_chunks_filter
    ON rag_chunks(embedding_model, chunk_type);
