import json
import os
from pathlib import Path
from typing import Literal

from llm_client.db.messages import get_session_messages
from llm_client.db.sessions import read_session

SESSIONS_DIR = Path(
    os.getenv(
        "LLM_CLIENT_SESSIONS_DIR",
        Path.home() / ".local" / "share" / "llm_client" / "sessions",
    ),
)


def _get_metadata_from_message(message: dict) -> dict | None:
    metadata_str = dict(message).get("metadata")
    if metadata_str:
        if isinstance(metadata_str, dict):
            return metadata_str
        metadata = json.loads(metadata_str)
        if metadata:
            return metadata
    return None


def _get_model_from_metadata(metadata: dict | None) -> str:
    if metadata:
        return metadata.get("model") or "unknown model"
    return "unknown model"


def _format_message_content(role: str, content: str) -> str:
    if role == "assistant_step":
        try:
            data = json.loads(content)
        except json.JSONDecodeError:
            return content
        if isinstance(data, dict) and "signature" in data:
            data.pop("signature")
            return json.dumps(data, separators=(",", ":"), ensure_ascii=False)
    return content


def export_session_messages(
    session_id: str, format: Literal["json", "md"], sessions_dir: Path = SESSIONS_DIR
) -> None:
    session = read_session(session_id)
    if not session:
        raise ValueError(f"Session with ID {session_id} not found")

    session_date = session["created_at"].replace(":", "-").replace(" ", "_")
    session_day = session["created_at"].split(" ")[0]
    messages = get_session_messages(session_id)

    if format == "json":
        sessions_dir.mkdir(parents=True, exist_ok=True)
        with open(
            sessions_dir / f"{session_date}_{session_id}.json", "w", encoding="utf-8"
        ) as f:
            json.dump([dict(m) for m in messages], f, indent=4)
    elif format == "md":
        day_dir = sessions_dir / session_day
        day_dir.mkdir(parents=True, exist_ok=True)
        with open(
            day_dir / f"{session_date}_{session_id}.md", "w", encoding="utf-8"
        ) as f:
            for m in messages:
                metadata = _get_metadata_from_message(m)
                model = _get_model_from_metadata(metadata)
                attribution = (
                    f"asking {model}" if m["role"] == "user" else f"from {model}"
                )
                content = _format_message_content(m["role"], m["content"])
                f.write(
                    f"### {m['role']} (message_id={m['id']})\n"
                    f">{m['created_at']} {attribution}\n\n{content}\n\n"
                )
    else:
        raise ValueError(f"Unsupported format: {format}")
