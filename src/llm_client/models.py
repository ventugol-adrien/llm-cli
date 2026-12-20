from pydantic import BaseModel, Field


class Record(BaseModel):
    id: str = Field(..., alias="id")
    created_at: str = Field(..., alias="created_date")


class Message(BaseModel):
    id: int = Field(..., alias="id")
    session_id: str = Field(..., alias="session_id")
    role: str = Field(..., alias="role")
    content: str = Field(..., alias="content")
    metadata: str = Field(..., alias="metadata")


class Session(BaseModel): ...


class MessageRow(Record, Message): ...


class SessionRow(Record): ...
