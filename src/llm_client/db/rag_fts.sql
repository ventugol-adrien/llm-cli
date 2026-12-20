CREATE VIRTUAL TABLE IF NOT EXISTS rag_chunks_fts USING fts5(
    content,
    content='rag_chunks',
    content_rowid='rowid',
    tokenize='porter unicode61 remove_diacritics 2'
);

CREATE TRIGGER IF NOT EXISTS rag_chunks_fts_insert
AFTER INSERT ON rag_chunks
BEGIN
    INSERT INTO rag_chunks_fts(rowid, content)
    VALUES (new.rowid, new.content);
END;

CREATE TRIGGER IF NOT EXISTS rag_chunks_fts_delete
AFTER DELETE ON rag_chunks
BEGIN
    INSERT INTO rag_chunks_fts(rag_chunks_fts, rowid, content)
    VALUES ('delete', old.rowid, old.content);
END;

CREATE TRIGGER IF NOT EXISTS rag_chunks_fts_update
AFTER UPDATE ON rag_chunks
BEGIN
    INSERT INTO rag_chunks_fts(rag_chunks_fts, rowid, content)
    VALUES ('delete', old.rowid, old.content);
    INSERT INTO rag_chunks_fts(rowid, content)
    VALUES (new.rowid, new.content);
END;
