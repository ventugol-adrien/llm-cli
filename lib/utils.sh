#!/usr/bin/env bash

db_path() {
	if [[ -z "${LLM_CLIENT_DB_PATH:-}" ]]; then
		export LLM_CLIENT_DB_PATH="${HOME}/.local/share/llm-cli/.db"
	fi
	printf '%s\n' "$LLM_CLIENT_DB_PATH"
}
