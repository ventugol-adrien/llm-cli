MODEL="${MODEL:-gemini-helium}"

GOOGLE_SEARCH_TOOL='{"type":"google_search"}'

get_access_token() {
	local project_id="${GOOGLE_CLOUD_PROJECT:-ai-integration-518715}"
	local token_cache="/dev/shm/vertex-token-${UID}"
	local adc_default="${HOME}/.config/gcloud/application_default_credentials.json"
	local now mtime tmp_adc token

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

	if pass show gcp/adc-ai-integration >"$tmp_adc" 2>/dev/null && [[ -s "$tmp_adc" ]]; then
		token="$(GOOGLE_APPLICATION_CREDENTIALS="$tmp_adc" gcloud auth application-default print-access-token 2>/dev/null)" || token=""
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
}

send_request() {
	local project_id="${GOOGLE_CLOUD_PROJECT:-ai-integration-518715}"
	local location="${GOOGLE_CLOUD_LOCATION:-global}"
	local url="https://aiplatform.googleapis.com/v1beta1/projects/${project_id}/locations/${location}/interactions"
	local token

	if [[ "$STREAM" == true ]]; then
		url="${url}?alt=sse"
	fi

	if ! token="$(get_access_token)" || [[ -z "$token" ]]; then
		return 1
	fi

	if [[ "$STREAM" == true && "$BUFFERED" != true ]]; then
		python3 -c 'import json, time; print("data: " + json.dumps({"requestStartedAt": time.monotonic()}) + "\n", flush=True)'
	fi

	printf 'Authorization: Bearer %s\nx-goog-user-project: %s\n' "$token" "$project_id" |
		curl --fail-with-body -N -sS -X POST "$url" \
			-H "Content-Type: application/json" \
			-H "Api-Revision: 2026-05-20" \
			-H @- \
			--data-binary "@$REQUEST_FILE"
}
