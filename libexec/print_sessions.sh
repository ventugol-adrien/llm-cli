#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib/utils.sh"

LLM_CLIENT_DB_PATH=$(db_path)
SESSIONS_TO_PRINT=${SESSIONS_TO_PRINT:-}

if [[ $# -gt 0 ]]; then
	SESSIONS_TO_PRINT=("$@")
fi

if [[ -z "${SESSIONS_TO_PRINT[*]}" ]]; then
	echo "No sessions provided via SESSIONS_TO_PRINT or arguments" >&2
	exit 1
fi

for session_id in "${SESSIONS_TO_PRINT[@]}"; do
	sql_session_id=${session_id//\'/\'\'}
	printf "===== Session %s =====\n" "$session_id"
	sqlite3 -json "$LLM_CLIENT_DB_PATH" <<SQL | jq
	SELECT content, role, created_at
	FROM messages
	WHERE session_id = '$sql_session_id'
SQL
done
