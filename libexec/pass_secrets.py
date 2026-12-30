import os
import re
import sys
import subprocess
from typing import Any

_PASS_ENV_RE = re.compile(r"pass_env:([A-Z_][A-Z0-9_]*)")
_SAFE_PASS_PATH_RE = re.compile(r"^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*$")


def _read_pass_entry(var_name: str, cache: dict[str, str]) -> str:
    if var_name in cache:
        return cache[var_name]

    entry = os.environ.get(var_name, "").strip()
    if not entry:
        raise ValueError(f"Environment variable '{var_name}' is not set")
    if not _SAFE_PASS_PATH_RE.fullmatch(entry) or ".." in entry.split("/"):
        raise ValueError(f"Invalid pass path in '{var_name}': {entry!r}")

    env = os.environ.copy()
    if not env.get("GPG_TTY"):
        try:
            env["GPG_TTY"] = os.ttyname(sys.stderr.fileno())
        except OSError:
            env["GPG_TTY"] = "/dev/tty"

    try:
        result = subprocess.run(
            ["pass", "show", entry],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            text=True,
            env=env,
            timeout=30,
        )
    except subprocess.TimeoutExpired as error:
        raise ValueError(
            f"Timed out waiting for 'pass show {entry}' (is GPG waiting for a passphrase?)"
        ) from error

    if result.returncode != 0 or not result.stdout.strip():
        raise ValueError(
            f"Failed to read pass entry '{entry}' (exit {result.returncode})"
        )

    secret = result.stdout.splitlines()[0].strip()
    cache[var_name] = secret
    return secret


def resolve_pass_env(obj: Any, _cache: dict[str, str] | None = None) -> Any:
    """Recursively resolve pass_env:VAR_NAME references in dicts, lists, and strings."""
    cache = {} if _cache is None else _cache
    if isinstance(obj, str):
        return _PASS_ENV_RE.sub(lambda m: _read_pass_entry(m.group(1), cache), obj)
    if isinstance(obj, list):
        return [resolve_pass_env(item, cache) for item in obj]
    if isinstance(obj, dict):
        return {k: resolve_pass_env(v, cache) for k, v in obj.items()}
    return obj
