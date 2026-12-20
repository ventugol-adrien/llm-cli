from llm_client.db.core import read_record, insert_record, delete_record, query
from llm_client.models import Message, MessageRow


def read_message(message_id: str) -> MessageRow | None:
    return read_record("messages", message_id)


def insert_message(message: Message) -> str | None:
    return insert_record("messages", message)


def delete_message(message_id: str) -> None:
    return delete_record("messages", message_id)


def get_session_messages(session_id: str) -> list[MessageRow]:
    return query("SELECT * FROM messages WHERE session_id = ?", (session_id,)) or []
