MODEL="${MODEL:-${LLM_MODEL_NAME:-qwen3.5-4bunc}}"
if [[ "$MODEL" != *[![:space:]]* ]]; then
	echo "model must be a nonempty name" >&2
	exit 1
fi
source "$SCRIPT_DIRECTORY/../lib/llama_urls.sh"

add_image() {
	local mime_type
	mime_type=$(file --brief --mime-type -- "$1")
	REQUEST_JSON=$(jq -c \
		--arg mime_type "$mime_type" \
		--rawfile image "$2" \
		'. + { images: ((.images // []) + [{mime_type: $mime_type, data: $image}]) }' <<<"$REQUEST_JSON")
}

build_request() {
	if [[ -n "${LLAMA_SOCKET:-}" ]]; then
		URL="http://localhost/v1/chat/completions"
	else
		URL="$(llama:base_url)/v1/chat/completions"
	fi

	local tools_json='[]'
	if [[ ${#TOOL_DEFINITIONS[@]} -gt 0 ]]; then
		tools_json=$(printf '%s\n' "${TOOL_DEFINITIONS[@]}" | jq -sc '
			map({
				type: "function",
				function: {
					name,
					description,
					parameters
				}
			})')
	fi
	REQ=$(jq -cn \
		--arg model "$MODEL" \
		--arg schema_name "$SCHEMA_NAME" \
		--argjson schema "$SCHEMA_JSON" \
		--argjson tools "$tools_json" \
		--argjson stream "$STREAM" \
		--rawfile request "$REQUEST_FILE" \
		'($request | fromjson) as $request |
		{
			model: $model,
			messages: (
				$request.messages as $messages |
				def attach_to_latest($last):
					$last | .content = (
						if (($request.images // []) | length) + (($request.files // []) | length) > 0 then
							[{type: "text", text: $last.content}] +
							[($request.images // [])[] | {
								type: "image_url",
								image_url: {
									url: ("data:" + .mime_type + ";base64," + .data)
								}
							}] +
							[($request.files // [])[] | {
								type: "text",
								text: ("File: " + .path + "\n\n" + .content)
							}]
						else
							$last.content
						end
					);
				if (($request.llama_tool_messages | type) == "array") or
					any($request.session_events[]?; .role == "assistant_step" or .role == "tool_result") then
					[$messages[0]] +
					[
						$request.session_events[]? |
						if .role == "user" or .role == "assistant" then
							{role, content}
						elif .role == "assistant_step" or .role == "tool_result" then
							.content | fromjson |
							if .type == "openai_tool_calls" then
								{role: "assistant", tool_calls}
							elif .type == "function_call" then
								{role: "assistant", tool_calls: [{
									id: .id,
									type: "function",
									function: {name: .name, arguments: (.arguments | tojson)}
								}]}
							elif .type == "function_result" then
								{role: "tool", tool_call_id: .call_id, content: (.result[0].text // "")}
							elif .type == "model_output" then
								{role: "assistant", content: (
									[.content[]? | select(.type == "text") | .text // ""] | join("")
								)}
							else
								empty
							end
						else
							empty
						end
					] +
					[attach_to_latest($messages[-1])] +
					($request.llama_tool_messages // [])
				else
					$messages[:-1] + [attach_to_latest($messages[-1])]
				end
			),
			temperature: 0.6,
			stream: $stream
		} +
		(if $stream then {stream_options: {include_usage: true}} else {} end) +
		(if ($tools | length) > 0 then {
			tools: $tools,
			tool_choice: "auto"
		} else {} end) +
		(if $schema_name != "" then {response_format: {
			type: "json_schema",
			json_schema: {name: $schema_name, schema: $schema, strict: true}
		}} else {} end)')
}

send_request() {
	local -a socket_args=()
	if [[ -n "${LLAMA_SOCKET:-}" ]]; then
		socket_args=(--unix-socket "$LLAMA_SOCKET")
	fi
	curl --fail-with-body -N -sS "${socket_args[@]}" -X POST "$URL" \
		-H "Content-Type: application/json" \
		--data-binary "@$REQUEST_FILE"
}
