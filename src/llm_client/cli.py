import argparse
import json
import sqlite3
import sys
from pathlib import Path

from llm_client.db.rag_chunks import search_chunks
from llm_client.export import export_session_messages
from llm_client.ingest import ingest_file


def export():
    parser = argparse.ArgumentParser(description="Export session messages")
    parser.add_argument("session_id", type=str, help="ID of the session to export")
    parser.add_argument(
        "format", choices=["json", "md"], help="Export format (json or md)"
    )
    parser.add_argument(
        "-o", "--output", type=str, default=None, help="Path to save the exported file"
    )

    args = parser.parse_args()
    path = Path(args.output) if args.output else None
    try:
        (
            export_session_messages(args.session_id, args.format, path)
            if path
            else export_session_messages(args.session_id, args.format)
        )
        print(
            f"Exported session {args.session_id} to {path if path else 'default sessions directory'}",
            file=sys.stderr,
        )
    except ValueError as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(1)


def ingest() -> None:
    parser = argparse.ArgumentParser(description="Ingest an exported LLM session")
    parser.add_argument("-m", "--model", required=True, help="Embedding model ID")
    parser.add_argument(
        "--include-thoughts",
        action="store_true",
        help="Include assistant thought summaries in the index",
    )
    parser.add_argument("path", type=Path, help="Markdown session file or directory")
    args = parser.parse_args()
    try:
        if not args.path.exists():
            raise ValueError(f"Session path does not exist: {args.path}")
        files = sorted(args.path.rglob("*.md")) if args.path.is_dir() else [args.path]
        if not files:
            raise ValueError(f"No Markdown session logs found in {args.path}")

        for file_path in files:
            ingest_file(
                file_path,
                embed_model=args.model,
                force=True,
                index_thoughts=args.include_thoughts,
            )
    except (OSError, sqlite3.Error, ValueError) as error:
        print(f"Error: {error}", file=sys.stderr)
        raise SystemExit(1) from error


def search() -> None:
    parser = argparse.ArgumentParser(description="Search indexed LLM sessions")
    parser.add_argument("query", help="Search query")
    parser.add_argument("-n", "--limit", type=int, default=5)
    parser.add_argument(
        "--model",
        help="Filter by the message's LLM model (not the embedding model)",
    )
    parser.add_argument(
        "--sim-thold",
        type=float,
        default=-1.0,
        help="Minimum cosine similarity for vector candidates (default: -1)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print snippets and similarity scores as JSON",
    )

    parser.add_argument(
        "--chunk-types",
        nargs="+",
        choices=("question", "answer", "tool", "thought"),
        metavar="TYPE",
        help="Restrict search to these chunk types (default: all types)",
    )
    args = parser.parse_args()
    try:
        if args.limit <= 0:
            raise ValueError("Search limit must be greater than zero")
        hits = search_chunks(
            args.model,
            args.query,
            args.sim_thold,
            limit=args.limit,
            chunk_types=args.chunk_types,
        )
        if args.json:
            print(
                json.dumps(
                    {
                        "snippets": [
                            {
                                "content": hit["content"],
                                "chunk_type": hit["chunk_type"],
                                "chunk_index": hit["chunk_index"],
                                "context_header": hit["context_header"],
                                "cosine_similarity": hit.get("cosine_similarity"),
                                "bm25_score": hit.get("bm25_score"),
                                "rrf_score": hit["rrf_score"],
                            }
                            for hit in hits
                        ]
                    }
                )
            )
        elif not hits:
            if args.model:
                print(
                    "No matching chunks found. Try omitting --model to search all "
                    "message models."
                )
            else:
                print(
                    "No matching chunks found. Check that this database contains "
                    "indexed chunks."
                )
        else:
            for index, hit in enumerate(hits, 1):
                tool_tag = f" tool={hit['tool_name']}" if hit["tool_name"] else ""
                cosine = hit.get("cosine_similarity")
                cosine_text = (
                    f"{cosine:.4f}" if isinstance(cosine, (int, float)) else "n/a"
                )
                bm25 = hit.get("bm25_score")
                bm25_text = f"{bm25:.6f}" if isinstance(bm25, (int, float)) else "n/a"
                print(
                    f"\n[{index}] rrf={hit['rrf_score']:.6f} "
                    f"cosine={cosine_text} bm25={bm25_text} "
                    f"message={hit['message_id']} chunk={hit['chunk_index']} "
                    f"session={hit['session_id']} "
                    f"model={hit['model']} "
                    f"type={hit['chunk_type']}{tool_tag}"
                )
                print("-" * 60)
                print(hit["content"][:500])
    except (OSError, sqlite3.Error, ValueError) as error:
        print(f"Error: {error}", file=sys.stderr)
        raise SystemExit(1) from error


if __name__ == "__main__":
    search()
