#!/usr/bin/env python3
import json
import os
import sys
import http.client
import urllib.error
import urllib.request
import urllib.parse
from typing import Any

import yaml

from pass_secrets import resolve_pass_env

MCP_PROTOCOL_VERSION = "2025-03-26"


class McpClient:
    def __init__(self, url: str, headers: dict[str, str], timeout: int = 10) -> None:
        parsed = urllib.parse.urlsplit(url)
        self.scheme = parsed.scheme or "https"
        self.host = parsed.hostname or ""
        self.port = parsed.port
        self.path = parsed.path or "/"
        if parsed.query:
            self.path = f"{self.path}?{parsed.query}"

        self.headers = dict(headers)
        self.timeout = timeout
        self.session_id: str | None = None
        self._req_id = 0
        self._conn: http.client.HTTPConnection | None = None

    def _get_conn(self) -> http.client.HTTPConnection:
        if self._conn is None:
            cls = (
                http.client.HTTPSConnection
                if self.scheme == "https"
                else http.client.HTTPConnection
            )
            self._conn = cls(self.host, self.port, timeout=self.timeout)
        return self._conn

    def _reset_conn(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:
                pass
            self._conn = None

    def _post(
        self, payload: dict[str, Any], expect_response: bool = True
    ) -> dict[str, Any] | None:
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "User-Agent": "llm-cli/1.0",
            "Connection": "keep-alive",
            **self.headers,
        }
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id

        body_bytes = json.dumps(payload).encode("utf-8")

        for attempt in range(3):
            try:
                conn = self._get_conn()
                conn.request("POST", self.path, body=body_bytes, headers=headers)
                resp = conn.getresponse()

                if resp.status >= 400:
                    err_body = resp.read().decode("utf-8", errors="replace").strip()
                    raise RuntimeError(
                        f"MCP HTTP {resp.status}: {err_body or resp.reason}"
                    )

                sid = resp.getheader("Mcp-Session-Id")
                if sid:
                    self.session_id = sid

                if not expect_response:
                    resp.read()  # drain so the keep-alive socket stays reusable
                    return None

                content_type = resp.getheader("Content-Type") or ""
                if "text/event-stream" in content_type:
                    req_id = payload.get("id")
                    matched: dict[str, Any] | None = None
                    while True:
                        raw_line = resp.readline()
                        if not raw_line:
                            break
                        line = raw_line.decode("utf-8", errors="replace").strip()
                        if not line.startswith("data:"):
                            continue
                        data = line[5:].strip()
                        if not data:
                            continue
                        msg = json.loads(data)
                        if msg.get("id") == req_id:
                            matched = msg
                            break
                    resp.read()  # drain trailing chunked terminator
                    if matched is not None:
                        return matched
                    raise RuntimeError(
                        "MCP SSE stream ended without a matching response"
                    )

                raw = resp.read().decode("utf-8", errors="replace").strip()
                return json.loads(raw) if raw else None

            except (http.client.HTTPException, OSError, TimeoutError) as err:
                self._reset_conn()
                if attempt == 2:
                    raise RuntimeError(f"MCP connection error: {err}") from err
        return None

    def rpc(self, method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        self._req_id += 1
        payload: dict[str, Any] = {
            "jsonrpc": "2.0",
            "id": self._req_id,
            "method": method,
        }
        if params is not None:
            payload["params"] = params
        resp = self._post(payload, expect_response=True)
        if not isinstance(resp, dict):
            raise RuntimeError(f"Empty MCP response for {method}")
        if "error" in resp:
            err = resp["error"]
            raise RuntimeError(f"MCP error ({method}): {err.get('message', err)}")
        return resp.get("result", {})

    def initialize(self) -> None:
        self.rpc(
            "initialize",
            {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "llm-cli", "version": "1.0.0"},
            },
        )
        self._post(
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            expect_response=False,
        )

    def list_tools(self) -> list[dict[str, Any]]:
        tools: list[dict[str, Any]] = []
        cursor: str | None = None
        while True:
            params = {"cursor": cursor} if cursor else {}
            result = self.rpc("tools/list", params)
            tools.extend(result.get("tools", []))
            cursor = result.get("nextCursor")
            if not cursor:
                break
        return tools

    def call_tool(self, name: str, arguments: dict[str, Any]) -> str:
        result = self.rpc("tools/call", {"name": name, "arguments": arguments})
        blocks = result.get("content", [])
        parts: list[str] = []
        for block in blocks:
            if isinstance(block, dict) and block.get("type") == "text":
                parts.append(block.get("text", ""))
            else:
                parts.append(json.dumps(block))
        output = "\n".join(parts) if parts else json.dumps(result)
        if result.get("isError"):
            raise RuntimeError(output)
        return output


def _load_config(path: str) -> tuple[str, str, dict[str, str]]:
    with open(path, encoding="utf-8") as stream:
        cfg = yaml.safe_load(stream)
    name = cfg["name"]
    url = cfg["url"]
    headers = resolve_pass_env(cfg.get("headers") or {})
    return name, url, headers


def cmd_list(config_path: str) -> None:
    server_name, url, headers = _load_config(config_path)
    client = McpClient(url, headers)
    client.initialize()
    for tool in client.list_tools():
        schema = tool.get("inputSchema") or {"type": "object", "properties": {}}
        if not isinstance(schema, dict) or schema.get("type") != "object":
            schema = {"type": "object", "properties": {}}
        fn = {
            "type": "function",
            "name": f"{server_name}__{tool['name']}",
            "description": (
                tool.get("description") or f"MCP tool {tool['name']}"
            ).strip(),
            "parameters": schema,
        }
        print(json.dumps(fn, separators=(",", ":")))


def cmd_call(config_path: str, remote_tool: str, raw_args: str) -> None:
    _, url, headers = _load_config(config_path)
    arguments = json.loads(raw_args) if raw_args else {}
    client = McpClient(url, headers)
    client.initialize()
    print(client.call_tool(remote_tool, arguments))


def main() -> int:
    try:
        # Direct invocation from confirm_exec.sh via env vars
        if os.environ.get("MCP_TOOL_FILE") and os.environ.get("MCP_REMOTE_TOOL"):
            raw_args = sys.argv[1] if len(sys.argv) > 1 else "{}"
            cmd_call(
                os.environ["MCP_TOOL_FILE"], os.environ["MCP_REMOTE_TOOL"], raw_args
            )
            return 0

        if len(sys.argv) >= 3 and sys.argv[1] == "list":
            cmd_list(sys.argv[2])
            return 0
        if len(sys.argv) >= 5 and sys.argv[1] == "call":
            cmd_call(sys.argv[2], sys.argv[3], sys.argv[4])
            return 0

        print(
            "Usage: mcp_client.py list <tool.yaml> | call <tool.yaml> <tool> <args_json>",
            file=sys.stderr,
        )
        return 1
    except Exception as err:
        print(str(err), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
