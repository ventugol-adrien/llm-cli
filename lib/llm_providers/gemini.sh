MODEL="${MODEL:-gemini-helium}"

GOOGLE_SEARCH_TOOL='{"type":"google_search"}'

jit_gemini_key() {
	local url="${JIT_MINTER_URL:-https://europe-west1-secops-518715.cloudfunctions.net/api-key-minter}"
	local cache_file="/dev/shm/jit-gemini-api-key"
	local ttl_seconds=14400 # 4 hours (reaper cleans up at 4h 15m)
	local now mtime age token resp key

	# Reuse cached key if it exists, is non-empty, and is newer than ttl_seconds
	if [[ -s "$cache_file" ]]; then
		now="$(date +%s)"
		mtime="$(stat -c %Y "$cache_file")"
		age=$((now - mtime))
		if ((age < ttl_seconds)); then
			cat "$cache_file"
			return 0
		fi
	fi

	# Try to get an OIDC identity token silently first (never hang on stdin)
	if ! token="$(gcloud auth print-identity-token --quiet </dev/null 2>/dev/null)" || [[ -z "$token" ]]; then
		if [[ ! -r /dev/tty || ! -w /dev/tty ]]; then
			echo "gcloud session expired and no interactive TTY is available to re-authenticate." >&2
			return 1
		fi

		printf '\ngcloud session expired. Re-authenticating...\n' >/dev/tty
		if ! gcloud auth login --quiet </dev/tty >/dev/tty 2>&1; then
			echo "Re-authentication failed." >&2
			return 1
		fi

		if ! token="$(gcloud auth print-identity-token --quiet </dev/null)" || [[ -z "$token" ]]; then
			echo "Could not mint identity token after re-authentication." >&2
			return 1
		fi
	fi

	# Mint a new JIT API key
	resp="$(curl -sfS -X POST "$url" \
		-H "Authorization: Bearer ${token}" \
		-H "Content-Type: application/json")" || {
		echo "Failed to mint JIT API key from ${url}" >&2
		return 1
	}

	# Extract key string (supports {"api_key":"..."}, {"key":"..."}, or raw string)
	if command -v jq >/dev/null 2>&1 && jq -e . >/dev/null 2>&1 <<<"$resp"; then
		key="$(jq -r '.api_key // .key // .keyString // .key_string // empty' <<<"$resp")"
	else
		key="$resp"
	fi

	if [[ -z "$key" ]]; then
		echo "Could not parse API key from response: $resp" >&2
		return 1
	fi

	# Write to /dev/shm with owner-only permissions
	(umask 077 && printf '%s' "$key" >"$cache_file")
	printf '%s' "$key"
}

get_access_token() {
	local project_id="${GOOGLE_CLOUD_PROJECT:-ai-integration-518715}"
	local token_cache="/dev/shm/vertex-token-${UID}"
	local adc_default="${HOME}/.config/gcloud/application_default_credentials.json"
	local now mtime tmp_adc token
	local pass_status=0 gcloud_status=0
	export GPG_TTY="${GPG_TTY:-$(tty 2>/dev/null || echo /dev/tty)}"

	if [[ -s "$token_cache" ]]; then
		now="$(date +%s)"
		mtime="$(stat -c %Y "$token_cache")"
		if ((now - mtime < 3000)); then
			cat "$token_cache"
			return 0
		fi
	fi

	tmp_adc="$(mktemp /dev/shm/adc.XXXXXX)"
	chmod 600 "$tmp_adc"
	trap 'rm -f "$tmp_adc" "$adc_default"' RETURN INT TERM

	if pass show gcp/adc-ai-integration >"$tmp_adc"; then
		if [[ -s "$tmp_adc" ]]; then
			if token="$(GOOGLE_APPLICATION_CREDENTIALS="$tmp_adc" gcloud auth application-default print-access-token --quiet </dev/null 2>/dev/null)"; then
				:
			else
				gcloud_status=$?
				((gcloud_status == 130)) && return 130
				token=""
			fi
		fi
	else
		pass_status=$?
		((pass_status == 130)) && return 130
	fi

	if [[ -z "$token" ]]; then
		if [[ ! -r /dev/tty || ! -w /dev/tty ]]; then
			echo "ADC session expired and no interactive TTY is available to re-authenticate." >&2
			return 1
		fi

		printf '\nADC session expired. Re-authenticating...\n' >/dev/tty
		rm -f "$token_cache"

		if ! gcloud auth application-default login \
			--quiet \
			--disable-quota-project \
			--scopes="https://www.googleapis.com/auth/cloud-platform,openid,https://www.googleapis.com/auth/userinfo.email" \
			</dev/null >/dev/tty 2>&1; then
			echo "Re-authentication failed." >&2
			return 1
		fi

		if [[ ! -s "$adc_default" ]]; then
			echo "Expected ADC file was not created at $adc_default" >&2
			return 1
		fi

		if ! jq --arg project "$project_id" '. + {quota_project_id: $project}' "$adc_default" >"$tmp_adc"; then
			rm -f "$adc_default"
			echo "Failed to set quota_project_id on refreshed ADC." >&2
			return 1
		fi
		rm -f "$adc_default"

		if ! pass insert -m -f gcp/adc-ai-integration <"$tmp_adc" >/dev/tty 2>&1; then
			echo "Failed to save refreshed ADC to pass." >&2
			return 1
		fi

		if ! token="$(GOOGLE_APPLICATION_CREDENTIALS="$tmp_adc" gcloud auth application-default print-access-token)" || [[ -z "$token" ]]; then
			echo "Could not mint access token from refreshed ADC." >&2
			return 1
		fi
	fi

	rm -f "$tmp_adc"
	(umask 077 && printf '%s' "$token" >"$token_cache")
	printf '%s' "$token"
}

add_image() {
	local mime_type
	mime_type=$(file --brief --mime-type -- "$1")
	REQUEST_JSON=$(jq -c \
		--arg mime_type "$mime_type" \
		--rawfile image "$2" \
		'. + { images: ((.images // []) + [{ mime_type: $mime_type, data: $image }]) }' <<<"$REQUEST_JSON")
}

build_tools() {
	local tool
	for tool in "$@"; do
		REQ=$(jq -c --argjson tool "$tool" '.tools += [$tool]' <<<"$REQ")
	done
}

build_request() {
	URL="https://generativelanguage.googleapis.com/v1beta/interactions"
	local -a payload_args=(
		--model "$MODEL"
		--stream "$STREAM"
		--schema-name "$SCHEMA_NAME"
		--schema-json "$SCHEMA_JSON"
	)
	local tool
	if [[ "$SEARCH" == true ]]; then
		payload_args+=(--search)
	fi
	for tool in "${TOOL_DEFINITIONS[@]}"; do
		payload_args+=(--tool "$tool")
	done
	if ! REQ=$(python3 "$SCRIPT_DIRECTORY/build_gemini_payload.py" "$REQUEST_FILE" "${payload_args[@]}"); then
		return 1
	fi
	jq 'if .tools then .tools |= map(if .headers then .headers |= with_entries(.value = "[REDACTED]") else . end) else . end' <<<"$REQ" >/tmp/vertex-req.json
}

send_request() {
	local url="https://generativelanguage.googleapis.com/v1beta/interactions"
	local api_key

	if [[ "$STREAM" == true ]]; then
		url="${url}?alt=sse"
	fi

	if ! api_key="$(jit_gemini_key)" || [[ -z "$api_key" ]]; then
		return 1
	fi

	if [[ "$STREAM" == true && "$BUFFERED" != true ]]; then
		python3 -c 'import json, time; print("data: " + json.dumps({"requestStartedAt": time.monotonic()}) + "\n", flush=True)'
	fi

	printf 'x-goog-api-key: %s\n' "$api_key" |
		curl --fail-with-body -N -sS -X POST "$url" \
			-H "Content-Type: application/json" \
			-H @- \
			--data-binary "@$REQUEST_FILE" | tee /tmp/gemini-err.json
}
