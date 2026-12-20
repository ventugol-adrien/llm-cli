from datetime import datetime, date
from typing import Union
from llm_client.db.core import (
    read_record,
    insert_record,
    delete_record,
    count_records,
    query,
)
from llm_client.models import Session, SessionRow

DateLike = Union[str, date, datetime]


def read_session(session_id: str) -> SessionRow | None:
    return read_record("sessions", session_id)


def insert_session(session: Session) -> str | None:
    return insert_record("sessions", session)


def delete_session(session_id: str) -> None:
    return delete_record("sessions", session_id)


def count_sessions() -> int:
    return count_records("sessions")


def _format_start(d: DateLike) -> str:
    if isinstance(d, datetime):
        return d.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(d, date):
        return d.strftime("%Y-%m-%d 00:00:00")
    # If passed as "YYYY-MM-DD", append start of day
    return f"{d} 00:00:00" if len(d) == 10 else d


def _format_end(d: DateLike) -> str:
    if isinstance(d, datetime):
        return d.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(d, date):
        return d.strftime("%Y-%m-%d 23:59:59")
    # If passed as "YYYY-MM-DD", append end of day
    return f"{d} 23:59:59" if len(d) == 10 else d


def sessions_between(start_date: DateLike, end_date: DateLike) -> list[SessionRow]:
    start_date_str = _format_start(start_date)
    end_date_str = _format_end(end_date)
    return query(
        "sessions",
        "created_at >= :start_date AND created_at <= :end_date",
        {"start_date": start_date_str, "end_date": end_date_str},
    )
