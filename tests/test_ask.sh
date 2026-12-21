#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIRECTORY=$(mktemp -d)
trap 'rm -rf "$TEST_DIRECTORY"' EXIT
export TEST_DIRECTORY
export HOME="$TEST_DIRECTORY/home"
unset AGENT_SESSION_ID
unset LLM_CLI_CONFIG LLM_CLI_PROFILE_DIR LLM_CLI_HOOKS PROFILE
unset LLAMA_URL LLAMA_SOCKET LLM_MODEL_NAME SYSTEM LLM_CLI_TOOL_DIR
unset LLM_MAX_SNIPPETS LLM_CLIENT_DB_PATH
source "$ROOT/lib/utils.sh"
db_path >/dev/null
TEST_DB="$LLM_CLIENT_DB_PATH"
mkdir -p "$TEST_DIRECTORY/schemas"
printf '%s\n' \
	'type: object' \
	'properties:' \
	'  result:' \
	'    type: boolean' \
	'required:' \
	'  - result' \
	'additionalProperties: false' >"$TEST_DIRECTORY/schemas/boolean.yaml"
export LLM_CLI_SCHEMA_DIRECTORY="$TEST_DIRECTORY/schemas"

mkdir -p "$TEST_DIRECTORY/tool fixtures" "$HOME/dev/llm-cli/.config/tools"
printf '%s\n' 'type: google_search' >"$TEST_DIRECTORY/tool fixtures/search.yaml"
cat >"$TEST_DIRECTORY/tool fixtures/read.yaml" <<'YAML'
type: function
name: read
description: Read local files
parameters:
  type: object
  properties:
    paths:
      type: array
      items: {type: string}
  required: [paths]
YAML
cat >"$TEST_DIRECTORY/tool fixtures/input.yaml" <<'YAML'
type: function
name: input
description: Ask the user for input
parameters:
  type: object
  properties:
    answer: {type: string}
  required: [answer]
YAML
cp "$TEST_DIRECTORY/tool fixtures/"*.yaml "$HOME/dev/llm-cli/.config/tools/"

printf 'file content\nwith "quotes"\n' >"$TEST_DIRECTORY/notes.txt"
printf 'another file\n' >"$TEST_DIRECTORY/notes [1].txt"
printf '%%PDF-1.4\n%% test PDF attachment\n' >"$TEST_DIRECTORY/report.pdf"
read_arguments=$(jq -cn --arg first "$TEST_DIRECTORY/notes.txt" \
	--arg second "$TEST_DIRECTORY/notes [1].txt" '{paths:[$first,$second]}')
bash "$ROOT/libexec/tool_execs/read.sh" "$read_arguments" >"$TEST_DIRECTORY/read-output"
{
	printf '==> %s <==\nfile content\nwith "quotes"\n\n' "$TEST_DIRECTORY/notes.txt"
	printf '==> %s <==\nanother file\n' "$TEST_DIRECTORY/notes [1].txt"
} >"$TEST_DIRECTORY/read-expected"
cmp "$TEST_DIRECTORY/read-expected" "$TEST_DIRECTORY/read-output"
read_arguments=$(jq -cn --arg path "$TEST_DIRECTORY/notes [1].txt" '{paths:[$path]}')
bash "$ROOT/libexec/tool_execs/read.sh" "$read_arguments" >"$TEST_DIRECTORY/read-output"
cmp "$TEST_DIRECTORY/notes [1].txt" "$TEST_DIRECTORY/read-output"
read_arguments=$(jq -cn --arg path "$TEST_DIRECTORY/missing.txt" '{paths:[$path]}')
if bash "$ROOT/libexec/tool_execs/read.sh" "$read_arguments" \
	>"$TEST_DIRECTORY/read-output" 2>"$TEST_DIRECTORY/read-error"; then
	echo 'Expected read to fail for a missing file' >&2
	exit 1
fi
rg -q 'missing.txt' "$TEST_DIRECTORY/read-error"
write_content=$'first line\nwith "quotes" and $dollars\n'
write_arguments=$(jq -cn \
	--arg first "$TEST_DIRECTORY/written file.txt" \
	--arg second "$TEST_DIRECTORY/written [1].txt" \
	--arg content "$write_content" \
	'{paths:[$first,$second],content:$content}')
bash "$ROOT/libexec/tool_execs/write.sh" "$write_arguments"
printf '%s' "$write_content" >"$TEST_DIRECTORY/write-expected"
cmp "$TEST_DIRECTORY/write-expected" "$TEST_DIRECTORY/written file.txt"
cmp "$TEST_DIRECTORY/write-expected" "$TEST_DIRECTORY/written [1].txt"
write_arguments=$(jq -cn --arg path "$TEST_DIRECTORY/empty.txt" '{paths:[$path],content:""}')
bash "$ROOT/libexec/tool_execs/write.sh" "$write_arguments"
[[ ! -s "$TEST_DIRECTORY/empty.txt" ]]
if bash "$ROOT/libexec/tool_execs/write.sh" '{"paths":[],"content":"text"}' \
	>"$TEST_DIRECTORY/write-output" 2>"$TEST_DIRECTORY/write-error"; then
	echo 'Expected write to reject an empty paths array' >&2
	exit 1
fi
[[ ! -e "$TEST_DIRECTORY/text" ]]
rg -q 'Usage: write.sh' "$TEST_DIRECTORY/write-error"
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a5x8AAAAASUVORK5CYII=' | base64 -d >"$TEST_DIRECTORY/image.png"

secret-tool() {
	[[ "$*" == 'lookup service gemini key api_key' || "$*" == 'lookup service grok key api_key' ]] || return 1
	if [[ "${MISSING_KEY:-}" == true ]]; then
		return 1
	fi
	printf '%s\n' 'test-key-not-a-real-secret'
}

notify-send() {
	printf '%s\n' "$@" >"$TEST_DIRECTORY/notification"
}

curl() {
	local url='' socket='' output='' body='' header=''
	local grok_header
	grok_header=$(printf '%s: %s %s' 'Authorization' 'Bearer' 'test-key-not-a-real-secret')
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--unix-socket)
			socket="$2"
			shift 2
			;;
		-o)
			output="$2"
			shift 2
			;;
		--data-binary)
			body="${2#@}"
			shift 2
			;;
		-H)
			if [[ "$2" == '@-' ]]; then
				IFS= read -r header
			fi
			shift 2
			;;
		http*)
			url="$1"
			shift
			;;
		*)
			shift
			;;
		esac
	done
	if [[ -n "$output" ]]; then
		case "$url" in
		*/image.png) cp "$TEST_DIRECTORY/image.png" "$output" ;;
		*/notes.txt) cp "$TEST_DIRECTORY/notes.txt" "$output" ;;
		*/report.pdf) cp "$TEST_DIRECTORY/report.pdf" "$output" ;;
		*) return 22 ;;
		esac
		return
	fi
	cp "$body" "$TEST_DIRECTORY/request.json"
	printf '%s' "$url" >"$TEST_DIRECTORY/url"
	printf '%s' "$socket" >"$TEST_DIRECTORY/socket"
	if [[ "${HTTP_ERROR:-}" == true ]]; then
		printf '%s\n' '{' '  "error": {' '    "message": "test HTTP error"' '  }' '}'
		return 22
	fi
	if [[ "$url" == https://generativelanguage.googleapis.com/* ]]; then
		[[ "$header" == 'X-goog-api-key: test-key-not-a-real-secret' ]] || return 1
		if [[ "${INPUT_TEST_MODE:-false}" == true ]]; then
			if jq -e '.input[-1].type == "function_result"' "$TEST_DIRECTORY/request.json" >/dev/null; then
				printf 'data: %s\n\n' \
					'{"event_type":"step.delta","delta":{"type":"text","text":"Thanks for your answer."}}' \
					'{"event_type":"interaction.completed","interaction":{"status":"completed"}}'
			else
				printf 'data: %s\n\n' \
					'{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"input-call","name":"input","arguments":{}}}' \
					'{"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":"{\"answer\":\"Which file should I read?\"}"}}' \
					'{"event_type":"step.stop","index":0}' \
					'{"event_type":"interaction.completed","interaction":{"status":"requires_action"}}'
			fi
			return
		fi
		if [[ "${TOOL_TEST_MODE:-false}" == true ]]; then
			local request_number=0
			if [[ -f "$TEST_DIRECTORY/tool_request_number" ]]; then
				request_number=$(<"$TEST_DIRECTORY/tool_request_number")
			fi
			request_number=$((request_number + 1))
			printf '%s' "$request_number" >"$TEST_DIRECTORY/tool_request_number"
			if jq -e '.input[-1].type == "function_result"' "$TEST_DIRECTORY/request.json" >/dev/null; then
				local response_step
				response_step=$(jq -cn \
					'{type:"model_output",content:[]}')
				printf 'data: %s\n\n' "$(jq -cn --argjson step "$response_step" \
					'{event_type:"step.start",index:0,step:$step}')"
				printf 'data: %s\n\n' \
					'{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"I read the requested file."}}'
				printf 'data: %s' "$(jq -cn --argjson step "$response_step" \
					'{event_type:"interaction.completed",interaction:{status:"completed",steps:[$step],usage:{total_tokens:652,total_output_tokens:12}}}')"
			else
				printf 'data: %s\n\n' \
					'{"event_type":"step.start","index":0,"step":{"type":"thought","summary":[{"type":"text","text":"Checking the requested file."}]}}'
				printf 'data: %s\n\n' \
					'{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":" I will use read."}}}'
				local function_step
				function_step=$(jq -cn \
					--arg id "read-call-$request_number" \
					'{type:"function_call",id:$id,name:"read",arguments:{}}')
				printf 'data: %s\n\n' "$(jq -cn --argjson step "$function_step" \
					'{event_type:"step.start",index:1,step:$step}')"
				for fragment in '{"paths":["' "$TEST_DIRECTORY/notes.txt" '"]}'; do
					printf 'data: %s\n\n' "$(jq -cn --arg fragment "$fragment" \
						'{event_type:"step.delta",index:1,delta:{type:"arguments_delta",arguments:$fragment}}')"
				done
				printf 'data: %s\n\n' '{"event_type":"step.stop","index":1}'
				printf 'data: %s' "$(jq -cn --argjson step "$function_step" \
					'{event_type:"interaction.completed",interaction:{status:"requires_action",steps:[{type:"thought",summary:[]},$step],usage:{total_tokens:893,total_output_tokens:24}}}')"
			fi
			return
		fi
		if ! jq -e '.stream' "$TEST_DIRECTORY/request.json" >/dev/null; then
			printf '%s' '{"id":"test-interaction","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"**Hello** world"}]}],"usage":{"total_input_tokens":4,"total_output_tokens":2,"total_tokens":6}}'
			return
		fi
		if [[ "${BLOCKED:-}" == true ]]; then
			printf '%s\n\n' 'data: {"event_type":"error","error":{"code":"SAFETY","message":"Prompt blocked"}}'
			return
		fi
		printf '%s\r\n\r\n' 'data: {"event_type":"step.delta","delta":{"type":"thought_summary","content":{"type":"text","text":"Thinking..."}}}'
		if [[ "${SEARCH_RESPONSE:-false}" == true ]]; then
			printf 'data: %s\n\n' \
				'{"event_type":"step.start","index":0,"step":{"type":"google_search_call","id":"search-1","arguments":{"queries":["space news"]}}}' \
				'{"event_type":"step.start","index":1,"step":{"type":"google_search_result","call_id":"search-1","result":[]}}'
			if [[ "${LARGE_SEARCH_RESPONSE:-false}" == true ]]; then
				printf 'data: %s\n\n' "$(jq -cn --rawfile snippet "$TEST_DIRECTORY/large-search-result.txt" \
					'{event_type:"step.delta",index:1,delta:{type:"google_search_result",result:[{snippet:$snippet}]}}')"
			else
				printf 'data: %s\n\n' \
					'{"event_type":"step.delta","index":1,"delta":{"type":"google_search_result","result":[{"search_suggestions":"<a href=\"https://www.google.com/search?q=space\">More space news</a>"}]}}'
			fi
			printf 'data: %s\n\n' \
				'{"event_type":"step.start","index":2,"step":{"type":"model_output","content":[]}}' \
				'{"event_type":"step.delta","index":2,"delta":{"type":"text","text":"**Hello**"}}' \
				'{"event_type":"step.delta","index":2,"delta":{"type":"text_annotation_delta","annotations":[{"type":"url_citation","url":"https://example.com/space-news","title":"Space Flight Weekly Recap"}]}}'
		elif jq -e '.response_format.schema' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf 'data: %s\n\n' "$(jq -cn --arg text '{"result":true}' '{event_type: "step.delta", delta: {type: "text", text: $text}}')"
		else
			printf '%s\n\n' 'data: {"event_type":"step.delta","delta":{"type":"text","text":"**Hello**"}}'
			printf '%s\n\n' 'data: {"event_type":"step.delta","delta":{"type":"text","text":" world"}}'
		fi
		printf '%s' 'data: {"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_input_tokens":4,"total_output_tokens":3,"total_tokens":10}}}'
	elif [[ "$url" == https://api.x.ai/v1/images/generations ]]; then
		[[ "$header" == "$grok_header" ]] || return 1
		printf '%s' '{"data":[{"url":"https://imgen.x.ai/test-image.jpeg","mime_type":"image/jpeg"}],"usage":{"cost_in_usd_ticks":400000000}}'
	elif [[ "$url" == https://api.x.ai/v1/responses ]]; then
		[[ "$header" == "$grok_header" ]] || return 1
		if jq -e '.stream == false' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf '%s' '{"id":"test-response","object":"response","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"**Hello** world"}]}],"usage":{"input_tokens":4,"output_tokens":2,"total_tokens":6}}'
		elif jq -e '.text.format' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf 'data: %s\n\n' "$(jq -cn --arg delta '{"result":true}' '{type: "response.output_text.delta", delta: $delta}')"
		else
			printf '%s\n\n' 'data: {"type":"response.output_text.delta","delta":"**Hello**"}' 'data: {"type":"response.output_text.delta","delta":" world"}'
		fi
		if ! jq -e '.stream == false' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf '%s' 'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":6,"total_tokens":10}}}'
		fi
	else
		if ! jq -e '.stream' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			if [[ "${LLAMA_TOOL_TEST_MODE:-false}" == true ]] &&
				jq -e '(.tools | length) > 0' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
				local request_number=0
				if [[ -f "$TEST_DIRECTORY/llama_tool_request_number" ]]; then
					request_number=$(<"$TEST_DIRECTORY/llama_tool_request_number")
				fi
				request_number=$((request_number + 1))
				printf '%s' "$request_number" >"$TEST_DIRECTORY/llama_tool_request_number"
				cp "$TEST_DIRECTORY/request.json" "$TEST_DIRECTORY/llama-tool-request-$request_number.json"
				local tool_arguments
				tool_arguments=$(jq -cn --arg path "$TEST_DIRECTORY/notes.txt" '{paths:[$path]}')
				if jq -e 'any(.messages[]; .role == "tool")' "$TEST_DIRECTORY/request.json" >/dev/null; then
					printf '%s' "$(jq -cn --arg content '{"result":true}' \
						'{choices:[{message:{role:"assistant",content:$content}}],usage:{completion_tokens:2,total_tokens:6}}')"
				else
					printf '%s' "$(jq -cn --arg arguments "$tool_arguments" \
						'{choices:[{message:{role:"assistant",tool_calls:[{id:"llama-call-1",type:"function",function:{name:"read",arguments:$arguments}}]}}],usage:{completion_tokens:1,total_tokens:4}}')"
				fi
			elif jq -e '.response_format' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
				printf '%s' "$(jq -cn --arg content '{"result":true}' \
					'{choices:[{message:{role:"assistant",content:$content}}],usage:{completion_tokens:2,total_tokens:6}}')"
			else
				printf '%s' '{"choices":[{"message":{"role":"assistant","content":"**Hello** world"}}],"usage":{"completion_tokens":3,"total_tokens":10}}'
			fi
		elif [[ "${LLAMA_TOOL_TEST_MODE:-false}" == true ]] &&
			jq -e '(.tools | length) > 0' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			local request_number=0
			if [[ -f "$TEST_DIRECTORY/llama_tool_request_number" ]]; then
				request_number=$(<"$TEST_DIRECTORY/llama_tool_request_number")
			fi
			request_number=$((request_number + 1))
			printf '%s' "$request_number" >"$TEST_DIRECTORY/llama_tool_request_number"
			cp "$TEST_DIRECTORY/request.json" "$TEST_DIRECTORY/llama-tool-request-$request_number.json"
			if jq -e 'any(.messages[]; .role == "tool")' "$TEST_DIRECTORY/request.json" >/dev/null; then
				printf 'data: %s\n\n' \
					'{"choices":[{"delta":{"content":"{\"result\":true}"}}]}'
				printf '%s\n\n' 'data: [DONE]'
			else
				printf 'data: %s\n\n' "$(jq -cn \
					'{choices:[{delta:{tool_calls:[{index:0,id:"llama-call-1",type:"function",function:{name:"re",arguments:"{\"paths\":[\""}}]}}]}')"
				printf 'data: %s\n\n' "$(jq -cn --arg path "$TEST_DIRECTORY/notes.txt" \
					'{choices:[{delta:{tool_calls:[{index:0,function:{name:"ad",arguments:$path}}]}}]}')"
				printf 'data: %s\n\n' "$(jq -cn \
					'{choices:[{delta:{tool_calls:[{index:0,function:{arguments:"\"]}"}}]}}]}')"
				printf '%s\n\n' 'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}' \
					'data: [DONE]'
			fi
		elif jq -e '.response_format' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf 'data: %s\n\n' "$(jq -cn --arg content '{"result":true}' \
				'{choices:[{delta:{content:$content}}]}')"
		else
			printf '%s\n\n' \
				'data: {"choices":[{"delta":{"reasoning_content":"Thinking..."}}]}' \
				'data: {"choices":[{"delta":{"content":"**Hello**"}}]}' \
				'data: {"choices":[{"delta":{"content":" world"}}]}'
		fi
		if jq -e '.stream' "$TEST_DIRECTORY/request.json" >/dev/null 2>&1; then
			printf '%s\n\n' 'data: {"choices":[],"usage":{"completion_tokens":3,"total_tokens":10}}' 'data: [DONE]'
		fi
	fi
}
export -f curl notify-send secret-tool

ask() {
	case "${1:-}" in
	llama | gemini | grok)
		bash "$ROOT/bin/llm.sh" "$@"
		;;
	*)
		bash "$ROOT/bin/llm.sh" llama "$@"
		;;
	esac
}

assert_request() {
	if ! jq -e "$1" "$TEST_DIRECTORY/request.json" >/dev/null; then
		jq . "$TEST_DIRECTORY/request.json" >&2
		return 1
	fi
}

expect_failure() {
	if ask "$@" </dev/null >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
		printf 'Expected failure: %s\n' "$*" >&2
		exit 1
	fi
}

ask --help </dev/null >"$TEST_DIRECTORY/output"
rg -q 'llm llama' "$TEST_DIRECTORY/output"
if rg -q -- '--gemini|--grok' "$TEST_DIRECTORY/output"; then
	echo 'Provider subcommands were still advertised as flags' >&2
	exit 1
fi
rg -q -- '--search' "$TEST_DIRECTORY/output"
rg -q -- '--image-gen' "$TEST_DIRECTORY/output"
rg -q -- '--buff' "$TEST_DIRECTORY/output"
rg -q -- '--schema' "$TEST_DIRECTORY/output"
rg -q -- '--tools' "$TEST_DIRECTORY/output"
if LLM_MAX_SNIPPETS=invalid ask llama 'Invalid snippet count' \
	</dev/null >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected invalid LLM_MAX_SNIPPETS to fail' >&2
	exit 1
fi
rg -q 'LLM_MAX_SNIPPETS must be a nonnegative integer' "$TEST_DIRECTORY/error"
bash "$ROOT/bin/llm.sh" --help >"$TEST_DIRECTORY/output"
rg -q 'llama\|gemini\|grok' "$TEST_DIRECTORY/output"
printf 'piped "context"\n' | ask grok 'Hello' --verbose >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://api.x.ai/v1/responses' ]]
assert_request '.model == "grok-4.7" and .stream == true and .store == false and (has("tools") | not) and .input[0].role == "system" and (.input[0].content | contains("CommonMark")) and (.input[0].content as $system | ["Linux kernel:", "Operating system:", "USER environment variable:", "Current user:", "CPU:", "GPU:", "Current working directory:"] | all(.[]; . as $label | $system | contains($label))) and .input[1].content[0] == {type: "input_text", text: "Hello\n\npiped \"context\"\n"}'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
rg -q 'Total tokens: 10' "$TEST_DIRECTORY/output"
if rg -q 'test-key-not-a-real-secret' "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error"; then
	echo 'Verbose output leaked the Grok API key' >&2
	exit 1
fi
ask grok 'Hello' --model grok-custom </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "grok-custom"'
ask grok --stream 'Hello' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == true'
ask grok --stream= 'Hello' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == true'
ask grok --stream false 'Non-streaming response' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == false and .input[-1].content[0].text == "Non-streaming response"'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
if rg -q 'requestStartedAt|response.output_text.delta' "$TEST_DIRECTORY/output"; then
	echo 'Non-streaming Grok response was parsed as a stream' >&2
	exit 1
fi
ask grok --stream=false --buff 'Buffered non-streaming response' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == false'
[[ "$(<"$TEST_DIRECTORY/output")" == '**Hello** world' ]]
ask grok --buff 'Buffered Grok response' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "grok-4.7" and .stream == true and .input[-1].content[0].text == "Buffered Grok response"'
[[ "$(<"$TEST_DIRECTORY/output")" == '**Hello** world' ]]
if rg -q 'requestStartedAt' "$TEST_DIRECTORY/output"; then
	echo 'Buffered Grok response was preprocessed' >&2
	exit 1
fi
ask grok --search 'Latest news' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools == [{type: "web_search"}, {type: "x_search"}]'
ask grok --schema boolean 'Structured' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.text.format == {type: "json_schema", name: "boolean", schema: {type: "object", properties: {result: {type: "boolean"}}, required: ["result"], additionalProperties: false}, strict: true}'
rg -q '^\{$' "$TEST_DIRECTORY/output"
rg -q '^  "result": true$' "$TEST_DIRECTORY/output"
ask grok 'Describe this picture' --image "$TEST_DIRECTORY/image.png" </dev/null >"$TEST_DIRECTORY/output"
assert_request '.input[-1].content[0] == {type: "input_text", text: "Describe this picture"} and .input[-1].content[1] == {type: "input_image", image_url: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a5x8AAAAASUVORK5CYII="}'
ask grok --image-gen 'A collage of London landmarks' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://api.x.ai/v1/images/generations' ]]
assert_request '.model == "grok-imagine-image-2.0" and .prompt == "A collage of London landmarks"'
[[ "$(<"$TEST_DIRECTORY/output")" == 'https://imgen.x.ai/test-image.jpeg' ]]
[[ "$(<"$TEST_DIRECTORY/notification")" == $'Grok image generated\nhttps://imgen.x.ai/test-image.jpeg' ]]
ask grok --image-gen 'Custom model prompt' --model grok-image-custom </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "grok-image-custom" and .prompt == "Custom model prompt"'
expect_failure gemini --image-gen 'Unsupported'
expect_failure grok --image-gen --search 'Unsupported combination'
ask 'Hello' --verbose </dev/null >"$TEST_DIRECTORY/output"
rg -q 'Thinking\.\.\.' "$TEST_DIRECTORY/output"
assert_request '.messages[0].role == "system" and (.messages[0].content | contains("CommonMark")) and (.messages[0].content as $system | ["Linux kernel:", "Operating system:", "USER environment variable:", "Current user:", "CPU:", "GPU:", "Current working directory:"] | all(.[]; . as $label | $system | contains($label))) and .messages[-1] == {role: "user", content: "Hello"} and .temperature == 0.6 and (has("max_tokens") | not) and .stream == true and .stream_options.include_usage == true and .model == "qwen3.5-4bunc"'
[[ "$(<"$TEST_DIRECTORY/url")" == 'http://localhost:8080/v1/chat/completions' ]]
rg -q '^TTFT: .* \| TPS: .* \| Total tokens: 10$' "$TEST_DIRECTORY/output"
ask llama --stream false 'Non-streaming llama response' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == false and (has("stream_options") | not) and .messages[-1].content == "Non-streaming llama response"'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
rg -q 'Total tokens: 10$' "$TEST_DIRECTORY/output"
ask llama --stream=false --schema boolean 'Non-streaming structured llama response' \
	</dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == false and (has("stream_options") | not) and .response_format.json_schema.name == "boolean"'
rg -q '^\{$' "$TEST_DIRECTORY/output"
rg -q '^  "result": true$' "$TEST_DIRECTORY/output"
ask llama --stream=false --buff 'Buffered non-streaming llama response' \
	</dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == false and (has("stream_options") | not)'
[[ "$(<"$TEST_DIRECTORY/output")" == '**Hello** world' ]]
ask llama 'Select a model' --model qwen-test </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "qwen-test"'
LLM_MODEL_NAME=environment-model ask llama 'Environment model' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "environment-model"'
LLM_MODEL_NAME=environment-model ask llama 'Override environment model' --model flag-model </dev/null >"$TEST_DIRECTORY/output"
assert_request '.model == "flag-model"'
expect_failure llama 'Empty model' --model ''
expect_failure llama 'Blank model' --model '   '
LLAMA_SOCKET="$TEST_DIRECTORY/llama.sock" ask llama 'Unix socket prompt' --verbose \
	</dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'http://localhost/v1/chat/completions' ]]
[[ "$(<"$TEST_DIRECTORY/socket")" == "$TEST_DIRECTORY/llama.sock" ]]
rg -q "via Unix socket $TEST_DIRECTORY/llama.sock" "$TEST_DIRECTORY/output"
assert_request '.messages[-1] == {role: "user", content: "Unix socket prompt"}'
LLAMA_URL='' SYSTEM='' ask llama 'Empty overrides use defaults' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'http://localhost:8080/v1/chat/completions' ]]
[[ -z "$(<"$TEST_DIRECTORY/socket")" ]]
assert_request '(.messages[0].content | contains("CommonMark") and contains("Environment context:"))'
LLAMA_URL='http://localhost:9090' ask llama 'Custom server' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'http://localhost:9090/v1/chat/completions' ]]
expect_failure llama 'Location is no longer an option' --location local

mkdir -p "$HOME/.config/llm-cli/profiles" "$TEST_DIRECTORY/profile tools" \
	"$TEST_DIRECTORY/profile schemas" "$HOME/.config/llm-cli/output_schemas" \
	"$HOME/.config/llm-cli/tools" "$HOME/dev/llm-cli/.config/tools"
cat >"$HOME/.config/llm-cli/profiles/configured.env" <<'PROFILE'
LLAMA_URL='https://profile.example.test/custom-api/'
LLM_MODEL_NAME='profile-model'
LLM_CLI_SCHEMA_DIRECTORY="$TEST_DIRECTORY/profile schemas"
LLM_CLI_TOOL_DIR="$TEST_DIRECTORY/profile tools"
SYSTEM='Profile instructions: "quoted" $literal.
Keep answers brief.'
PROFILE
printf '%s\n' 'type: object' 'title: ProfileSchema' \
	>"$TEST_DIRECTORY/profile schemas/profile.yaml"
printf '%s\n' 'type: object' 'title: HomeSchema' \
	>"$HOME/.config/llm-cli/output_schemas/home.yaml"
printf '%s\n' 'type: function' 'name: read' 'description: Profile read tool' \
	'parameters: {type: object}' >"$TEST_DIRECTORY/profile tools/read.yaml"
printf '%s\n' 'type: function' 'name: read' 'description: Home fallback read tool' \
	'parameters: {type: object}' >"$HOME/dev/llm-cli/.config/tools/read.yaml"
printf '%s\n' 'type: google_search' >"$HOME/.config/llm-cli/tools/home_only.yaml"
custom_system='Profile instructions: "quoted" $literal.
Keep answers brief.'
for provider in llama gemini grok; do
	LOCATION=unused SYSTEM='Caller instructions' \
		bash "$ROOT/bin/llm.sh" --profile configured "$provider" 'Profile configuration' --schema profile \
		</dev/null >"$TEST_DIRECTORY/output"
	case "$provider" in
	llama)
		[[ "$(<"$TEST_DIRECTORY/url")" == 'https://profile.example.test/custom-api/v1/chat/completions' ]]
		jq -e --arg system "$custom_system" \
			'.model == "profile-model" and .messages[0].content == $system and .response_format.json_schema.schema.title == "ProfileSchema"' \
			"$TEST_DIRECTORY/request.json" >/dev/null
		;;
	gemini)
		jq -e --arg system "$custom_system" \
			'(.system_instruction | startswith($system + "\n\n") and contains("Prefer Bash") and (contains("Environment context:") | not)) and .response_format.schema.title == "ProfileSchema"' \
			"$TEST_DIRECTORY/request.json" >/dev/null
		;;
	grok)
		jq -e --arg system "$custom_system" \
			'.input[0].content == $system and .text.format.schema.title == "ProfileSchema"' \
			"$TEST_DIRECTORY/request.json" >/dev/null
		;;
	esac
	LLM_CLI_SCHEMA_DIRECTORY='' ask "$provider" 'Home-relative schema' --schema home \
		</dev/null >"$TEST_DIRECTORY/output"
	assert_request '[.. | objects | select(.title? == "HomeSchema")] | length == 1'
done
(
	unset LLM_CLI_SCHEMA_DIRECTORY
	ask llama 'Unset schema directory' --schema home </dev/null >"$TEST_DIRECTORY/output"
	assert_request '.response_format.json_schema.schema.title == "HomeSchema"'
)
bash "$ROOT/bin/llm.sh" --profile configured gemini 'Configured tool priority and fallback' \
	--tools read search </dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools[0].description == "Profile read tool" and .tools[1] == {type: "google_search"}'
LLM_CLI_TOOL_DIR="$TEST_DIRECTORY/no tools here" ask gemini 'Home fallback tool' --tools read \
	</dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools[0].description == "Home fallback read tool"'
LLM_CLI_TOOL_DIR='' ask gemini 'Default tool directory' --tools home_only \
	</dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools == [{type: "google_search"}]'
rm "$HOME/dev/llm-cli/.config/tools/read.yaml" "$HOME/.config/llm-cli/tools/home_only.yaml"
cp "$TEST_DIRECTORY/tool fixtures/read.yaml" "$HOME/dev/llm-cli/.config/tools/read.yaml"

(
	curl() {
		printf '%s\n' "$@" >"$TEST_DIRECTORY/manage-request"
		printf '%s\n' "$@" >>"$TEST_DIRECTORY/manage-calls"
		if [[ "${HTTP_ERROR:-false}" == true ]]; then
			printf '%s' '{"error":{"message":"model not found"}}'
			return 22
		fi
		printf '%s' '{"success":true}'
	}
	export -f curl
	bash "$ROOT/bin/llm.sh" manage status >"$TEST_DIRECTORY/output"
	grep -Fxq 'http://localhost:8080/models' "$TEST_DIRECTORY/manage-request"
	for base in '' 'http://localhost:9090' 'https://custom.example.test/api/'; do
		export LLAMA_URL="$base"
		expected_base="${base:-http://localhost:8080}"
		expected_base="${expected_base%/}"
		bash "$ROOT/bin/llm.sh" manage status >"$TEST_DIRECTORY/output"
		grep -Fxq "$expected_base/models" "$TEST_DIRECTORY/manage-request"
		grep -Fxq GET "$TEST_DIRECTORY/manage-request"
		bash "$ROOT/bin/llm.sh" manage pause >"$TEST_DIRECTORY/output"
		grep -Fxq "$expected_base/models/unload" "$TEST_DIRECTORY/manage-request"
		grep -Fxq POST "$TEST_DIRECTORY/manage-request"
		grep -Fxq '{"model":"qwen3.5-4bunc"}' "$TEST_DIRECTORY/manage-request"
		LLM_MODEL_NAME=environment-model bash "$ROOT/bin/llm.sh" manage resume >"$TEST_DIRECTORY/output"
		grep -Fxq "$expected_base/models/load" "$TEST_DIRECTORY/manage-request"
		grep -Fxq '{"model":"environment-model"}' "$TEST_DIRECTORY/manage-request"
		: >"$TEST_DIRECTORY/manage-calls"
		bash "$ROOT/bin/llm.sh" manage swap --model another-model >"$TEST_DIRECTORY/output"
		grep -Fxq "$expected_base/models/load" "$TEST_DIRECTORY/manage-request"
		grep -Fxq '{"model":"another-model"}' "$TEST_DIRECTORY/manage-request"
		[[ "$(grep -c -- --fail-with-body "$TEST_DIRECTORY/manage-calls")" == 1 ]]
	done
	bash "$ROOT/bin/llm.sh" --profile configured manage status >"$TEST_DIRECTORY/output"
	grep -Fxq 'https://profile.example.test/custom-api/models' "$TEST_DIRECTORY/manage-request"
	bash "$ROOT/bin/llm.sh" --profile configured manage swap >"$TEST_DIRECTORY/output"
	grep -Fxq '{"model":"profile-model"}' "$TEST_DIRECTORY/manage-request"
	for command in status models pause unload resume load swap; do
		LLAMA_SOCKET="$TEST_DIRECTORY/router.sock" bash "$ROOT/bin/llm.sh" manage "$command" >"$TEST_DIRECTORY/output"
		grep -Fxq -- '--unix-socket' "$TEST_DIRECTORY/manage-request"
		grep -Fxq "$TEST_DIRECTORY/router.sock" "$TEST_DIRECTORY/manage-request"
		case "$command" in
		status | models) path=models ;;
		pause | unload) path=models/unload ;;
		*) path=models/load ;;
		esac
		grep -Fxq "http://localhost/$path" "$TEST_DIRECTORY/manage-request"
	done
	for flag in -l --location --params --context --vram --agents --preserve-flux --clear-cpu-encoder --no-restart; do
		: >"$TEST_DIRECTORY/manage-calls"
		if bash "$ROOT/bin/llm.sh" manage status "$flag" local \
			>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
			echo "Expected manage to reject the removed $flag option" >&2
			exit 1
		fi
		grep -Fq "Unknown option: $flag" "$TEST_DIRECTORY/error"
		[[ ! -s "$TEST_DIRECTORY/manage-calls" ]]
	done
	for command in status swap; do
		: >"$TEST_DIRECTORY/manage-calls"
		if bash "$ROOT/bin/llm.sh" manage "$command" --model '' >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
			echo 'Expected manage to reject an empty model' >&2
			exit 1
		fi
		[[ ! -s "$TEST_DIRECTORY/manage-calls" ]]
	done
	if bash "$ROOT/bin/llm.sh" manage status --model test-model >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
		echo 'Expected status to reject --model' >&2
		exit 1
	fi
	status=0
	HTTP_ERROR=true bash "$ROOT/bin/llm.sh" manage swap --model missing >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error" || status=$?
	[[ "$status" == 22 ]]
	grep -Fq 'model not found' "$TEST_DIRECTORY/output"
	bash "$ROOT/bin/llm.sh" manage --help >"$TEST_DIRECTORY/output"
	if grep -Fq -- '--location' "$TEST_DIRECTORY/output"; then
		echo 'Management help still advertises locations' >&2
		exit 1
	fi
)
ask llama --buff 'Buffered llama response' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/output")" == '**Hello** world' ]]
if rg -q 'Thinking|TTFT:' "$TEST_DIRECTORY/output"; then
	echo 'Buffered llama response was preprocessed' >&2
	exit 1
fi
printf '%s' '{"choices":[{"message":{"role":"assistant","content":"The answer is 4.","reasoning_content":"Thinking"}}],"usage":{"completion_tokens":2,"total_tokens":18}}' |
	python3 "$ROOT/libexec/stream_response.py" --provider llama --buffered >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/output")" == 'The answer is 4.' ]]
printf '%s' '{"choices":[{"message":{"role":"assistant","content":"The answer is 4.","reasoning_content":"Thinking"}}],"usage":{"completion_tokens":2,"total_tokens":18}}' |
	python3 "$ROOT/libexec/stream_response.py" --provider llama >"$TEST_DIRECTORY/output"
rg -q '^TTFT: .* \| TPS: .* \| Total tokens: 18$' "$TEST_DIRECTORY/output"
if printf '%s\n\n' 'data: {"choices":[{"delta":{"content":"{\"result\":"},"finish_reason":"length"}]}' |
	python3 "$ROOT/libexec/stream_response.py" --provider llama --structured-output \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected llama length finish reason to fail' >&2
	exit 1
fi
rg -q 'Llama response was truncated because the generation limit was reached' "$TEST_DIRECTORY/error"
if printf '%s\n\n' 'data: {"choices":[{"delta":{"content":"{\"result\":"}}]}' |
	python3 "$ROOT/libexec/stream_response.py" --provider llama --structured-output \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected incomplete llama structured output to fail' >&2
	exit 1
fi
rg -q 'Invalid structured output' "$TEST_DIRECTORY/error"
[[ ! -s "$TEST_DIRECTORY/output" ]]

printf 'piped "context"\n' | ask gemini 'Hello' --verbose >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://generativelanguage.googleapis.com/v1beta/interactions' ]]
assert_request '.input[0].text == "Hello\n\npiped \"context\"\n" and (.system_instruction | contains("CommonMark")) and .generation_config == {thinking_level: "high", thinking_summaries: "auto"} and .stream == true and .store == false and .tools == []'
if rg -q 'test-key-not-a-real-secret' "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error"; then
	echo 'Verbose output leaked the API key' >&2
	exit 1
fi
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
rg -q 'Thinking\.\.\.' "$TEST_DIRECTORY/output"
rg -q 'TTFT: [0-9]+\.[0-9]+s \| TPS: [0-9]+\.[0-9]+ \| Total tokens: 10' "$TEST_DIRECTORY/output"
[[ "$(rg -c '^TTFT:' "$TEST_DIRECTORY/output")" == 1 ]]
assert_request '(.system_instruction | contains("Prefer Bash")) and (.system_instruction | contains("suggest Python")) and (.system_instruction | contains("$(secret-tool lookup service gemini key api_key)"))'
ask gemini --stream false 'Non-streaming Gemini response' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://generativelanguage.googleapis.com/v1beta/interactions' ]]
assert_request '.input[0].text == "Non-streaming Gemini response" and .stream == false'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
if rg -q 'requestStartedAt' "$TEST_DIRECTORY/output"; then
	echo 'Non-streaming Gemini response was parsed as a stream' >&2
	exit 1
fi
ask gemini --buff 'Buffered Gemini response' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.input[0].text == "Buffered Gemini response"'
[[ "$(<"$TEST_DIRECTORY/output")" == '**Hello** world' ]]
if rg -q 'requestStartedAt|TTFT:' "$TEST_DIRECTORY/output"; then
	echo 'Buffered Gemini response was preprocessed' >&2
	exit 1
fi
ask gemini 'Summarize this scan' --files "$TEST_DIRECTORY/report.pdf" >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://generativelanguage.googleapis.com/v1beta/interactions' ]]
assert_request '.input[0].text == "Summarize this scan" and .input[1].type == "document" and .input[1].mime_type == "application/pdf" and .input[1].data == "JVBERi0xLjQKJSB0ZXN0IFBERiBhdHRhY2htZW50Cg==" and (.system_instruction | contains("CommonMark"))'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
rg -q 'Total tokens: 10$' "$TEST_DIRECTORY/output"
ask gemini --stream false 'Summarize this scan' --files "$TEST_DIRECTORY/report.pdf" >"$TEST_DIRECTORY/output"
[[ "$(<"$TEST_DIRECTORY/url")" == 'https://generativelanguage.googleapis.com/v1beta/interactions' ]]
assert_request '.input[1].type == "document" and .stream == false'
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"
ask gemini --schema boolean 'Return a result for this scan' --files "$TEST_DIRECTORY/report.pdf" >"$TEST_DIRECTORY/output"
assert_request '.response_format.schema.type == "object" and .input[1].type == "document"'
rg -q '^\{$' "$TEST_DIRECTORY/output"
rg -q '^  "result": true$' "$TEST_DIRECTORY/output"
ask gemini --search 'Search this scan' --files "$TEST_DIRECTORY/report.pdf" >"$TEST_DIRECTORY/output"
assert_request '.tools == [{type:"google_search"}] and .input[1].type == "document"'
expect_failure grok 'Summarize this scan' --files "$TEST_DIRECTORY/report.pdf"
rg -q 'PDF attachments require the Gemini backend' "$TEST_DIRECTORY/error"
head -c 200000 /dev/zero | tr '\0' x | ask gemini --schema boolean 'Large input' >"$TEST_DIRECTORY/output"
assert_request '(.input[0].text | length == 200013 and endswith(("x" * 200000))) and .response_format.schema.type == "object"'

export SEARCH_RESPONSE=true
ask gemini --search 'Latest space news' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools == [{type: "google_search"}]'
rg -q 'Sources:' "$TEST_DIRECTORY/output"
rg -q 'Space Flight Weekly Recap: https://example.com/space-news' "$TEST_DIRECTORY/output"
rg -q 'TTFT: ' "$TEST_DIRECTORY/output"
source_line=$(rg -n '^Sources:' "$TEST_DIRECTORY/output" | cut -d: -f1)
metrics_line=$(rg -n '^TTFT:' "$TEST_DIRECTORY/output" | cut -d: -f1)
[[ "$source_line" -lt "$metrics_line" ]]
ask gemini 'Latest space news' --tools search </dev/null >"$TEST_DIRECTORY/output"
assert_request '.stream == true and .tools == [{type:"google_search"}]'
rg -q 'Space Flight Weekly Recap: https://example.com/space-news' "$TEST_DIRECTORY/output"
rg -q '\[cited\]' "$TEST_DIRECTORY/output"
rg -q 'More space news: https://www.google.com/search\?q=space' "$TEST_DIRECTORY/output"
rg -q 'Search queries:' "$TEST_DIRECTORY/output"
head -c 2100000 /dev/zero | tr '\0' x >"$TEST_DIRECTORY/large-search-result.txt"
LARGE_SEARCH_RESPONSE=true ask gemini 'Large search result' --tools search </dev/null >"$TEST_DIRECTORY/output"
rg -q 'Hello' "$TEST_DIRECTORY/output"
head -c 2100000 /dev/zero >"$TEST_DIRECTORY/large-image.bin"
ask gemini 'Search with a large image' --images "$TEST_DIRECTORY/large-image.bin" --tools search </dev/null >"$TEST_DIRECTORY/output"
assert_request '.input[-1].content[1].type == "image" and (.input[-1].content[1].data | length) >= 2800000'
ask gemini 'Search or read notes' --tools search read </dev/null >"$TEST_DIRECTORY/output"
assert_request '.tools[0] == {type:"google_search"} and .tools[1].type == "function" and .tools[1].name == "read"'
unset SEARCH_RESPONSE

mkdir -p "$HOME/.config/llm-cli/tools"
printf '%s\n' 'type: function' 'name: missing_exec' 'description: Missing executable fixture' \
	'parameters: {type: object}' >"$HOME/.config/llm-cli/tools/missing_exec.yaml"
expect_failure gemini 'Use missing tool' --tools missing_exec
rg -q 'Tool executable not found:.*missing_exec.sh' "$TEST_DIRECTORY/error"
printf '%s\n' 'type: unknown' >"$HOME/.config/llm-cli/tools/unsupported.yaml"
expect_failure gemini 'Use unsupported tool' --tools unsupported
rg -q 'Unsupported tool type' "$TEST_DIRECTORY/error"
printf '%s\n' 'type: function' 'name: invalid_function' \
	>"$HOME/.config/llm-cli/tools/invalid_function.yaml"
expect_failure gemini 'Use invalid function' --tools invalid_function
rg -q 'requires a non-empty description' "$TEST_DIRECTORY/error"

ask gemini --schema boolean 'Structured' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.response_format == {type: "text", mime_type: "application/json", schema: {type: "object", properties: {result: {type: "boolean"}}, required: ["result"], additionalProperties: false}}'
rg -q '^\{$' "$TEST_DIRECTORY/output"
rg -q '^  "result": true$' "$TEST_DIRECTORY/output"
if rg -q 'Thinking\.\.\.' "$TEST_DIRECTORY/output"; then
	echo 'Structured output included Gemini reasoning' >&2
	exit 1
fi

ask gemini 'Hello' --model models/gemini-2.5-flash </dev/null >"$TEST_DIRECTORY/output"
assert_request '.generation_config == {temperature: 0.9, thinking_budget: 2048, thinking_summaries: "auto"}'

ask gemini 'Hello' --model models/gemini-3.8-flash </dev/null >"$TEST_DIRECTORY/output"
assert_request '.generation_config.thinking_level == "high"'

for provider in llama gemini; do
	ask "$provider" 'Attachments' --images "$TEST_DIRECTORY/image.png" https://example.test/image.png --files "$TEST_DIRECTORY/notes.txt" https://example.test/notes.txt </dev/null >"$TEST_DIRECTORY/output"
	if [[ "$provider" == gemini ]]; then
		assert_request '(.input | length) == 5 and .input[1].type == "image" and .input[1].mime_type == "image/png" and .input[1] == .input[2] and (.input[4].text | contains("file content\nwith \"quotes\"\n"))'
	else
		assert_request '(.messages[-1].content | length) == 5 and .messages[-1].content[0] == {type: "text", text: "Attachments"} and .messages[-1].content[1] == .messages[-1].content[2] and .messages[-1].content[1].image_url.url == "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a5x8AAAAASUVORK5CYII=" and (.messages[-1].content[4].text | contains("file content\nwith \"quotes\"\n"))'
	fi
done
ask --schema boolean 'Structured' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.response_format == {type: "json_schema", json_schema: {name: "boolean", schema: {type: "object", properties: {result: {type: "boolean"}}, required: ["result"], additionalProperties: false}, strict: true}}'
rg -q '^\{$' "$TEST_DIRECTORY/output"
rg -q '^  "result": true$' "$TEST_DIRECTORY/output"

export AGENT_SESSION_ID='llama-tool-session'
export LLAMA_TOOL_TEST_MODE=true
if ! printf 'y\n' | script -qefc \
	"bash '$ROOT/bin/llm.sh' llama 'Read the notes' --stream false --tools read --schema boolean" /dev/null \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	cat "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error" >&2
	exit 1
fi
if ! rg -q 'tool_execs/read\.sh' "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error"; then
	cat "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error" >&2
	exit 1
fi
jq -e '
	.tools == [{type:"function",function:{
		name:"read",description:"Read local files",
		parameters:{type:"object",properties:{paths:{type:"array",items:{type:"string"}}},required:["paths"]}
	}}] and
	.tool_choice == "auto" and
	.stream == false and
	(has("stream_options") | not) and
	.response_format.json_schema.name == "boolean" and
	.messages[-1].role == "user"
' "$TEST_DIRECTORY/llama-tool-request-1.json" >/dev/null
jq -e '
	.messages[-2].role == "assistant" and
	.messages[-2].tool_calls[0].id == "llama-call-1" and
	.messages[-2].tool_calls[0].function.name == "read" and
	(.messages[-2].tool_calls[0].function.arguments | fromjson | .paths | length == 1) and
	.messages[-1].role == "tool" and
	.messages[-1].tool_call_id == "llama-call-1" and
	(.messages[-1].content | fromjson) == {content:"file content\nwith \"quotes\"\n"} and
	.stream == false and
	(has("stream_options") | not) and
	.response_format.json_schema.name == "boolean"
' "$TEST_DIRECTORY/llama-tool-request-2.json" >/dev/null
ask llama 'Follow up on the notes' </dev/null >"$TEST_DIRECTORY/output"
assert_request '
	(has("tools") | not) and
	.messages[1].content == "Read the notes" and
	.messages[2].role == "assistant" and
	.messages[2].tool_calls[0].id == "llama-call-1" and
	.messages[3].role == "tool" and
	(.messages[4].content | fromjson) == {result:true} and
	.messages[-1].content == "Follow up on the notes"
'
sqlite3 "$TEST_DB" \
	"DELETE FROM messages WHERE session_id = 'llama-tool-session'; DELETE FROM sessions WHERE id = 'llama-tool-session';"
unset LLAMA_TOOL_TEST_MODE AGENT_SESSION_ID

custom_history_db="$HOME/custom-history/history.db"
LLM_CLIENT_DB_PATH="$custom_history_db" AGENT_SESSION_ID='custom-db-session' \
	ask llama 'Custom history database' </dev/null >"$TEST_DIRECTORY/output"
[[ "$(sqlite3 "$custom_history_db" \
	"SELECT count(*) FROM messages WHERE session_id = 'custom-db-session';")" == 2 ]]

history_limit_session='history-limit-zero-session'
sqlite3 "$TEST_DB" \
	"INSERT INTO sessions (id) VALUES ('$history_limit_session');
	 INSERT INTO messages (session_id, role, content) VALUES
	 ('$history_limit_session', 'user', 'Old user prompt'),
	 ('$history_limit_session', 'assistant', 'Old assistant response');"
LLM_HISTORY_LIMIT=0 AGENT_SESSION_ID="$history_limit_session" \
	ask llama 'Only the current prompt' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.messages | length == 2 and .[1].content == "Only the current prompt"'
sqlite3 "$TEST_DB" \
	"DELETE FROM messages WHERE session_id = '$history_limit_session';
	 DELETE FROM sessions WHERE id = '$history_limit_session';"

export AGENT_SESSION_ID='test-session'
ask 'First question' </dev/null >"$TEST_DIRECTORY/output"
ask gemini 'Second question' </dev/null >"$TEST_DIRECTORY/output"
assert_request '[.input[].text] == ["User: First question", "Assistant: **Hello** world", "User: Second question"]'
[[ "$(sqlite3 "$TEST_DB" 'SELECT count(*) FROM messages;')" == 4 ]]
[[ "$(sqlite3 "$TEST_DB" 'SELECT content FROM messages ORDER BY id DESC LIMIT 1;')" == '**Hello** world' ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE json_extract(metadata, '$.model') = 'gemma4-31bunc';")" == 0 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE json_extract(metadata, '$.model') = 'gemini-flash-latest';")" == 2 ]]
bash "$ROOT/bin/llm.sh" print_sessions test-session >"$TEST_DIRECTORY/output"
rg -q '^===== Session test-session =====$' "$TEST_DIRECTORY/output"
rg -q 'First question' "$TEST_DIRECTORY/output"
SESSIONS_TO_PRINT=test-session bash "$ROOT/bin/llm.sh" print_sessions >"$TEST_DIRECTORY/output"
rg -q '^===== Session test-session =====$' "$TEST_DIRECTORY/output"
if bash "$ROOT/bin/llm.sh" print_sessions >"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected print_sessions without session IDs to fail' >&2
	exit 1
fi
rg -q 'No sessions provided via SESSIONS_TO_PRINT or arguments' "$TEST_DIRECTORY/error"

sqlite3 "$TEST_DB" "INSERT INTO sessions (id) VALUES ('large-session'); INSERT INTO messages (session_id, role, content) VALUES ('large-session', 'user', replace(hex(zeroblob(140000)), '00', 'x'));"
export AGENT_SESSION_ID='large-session'
ask 'Continue session' </dev/null >"$TEST_DIRECTORY/output"
assert_request '(.messages[1].content | length) == 140000 and .messages[2].content == "Continue session"'

legacy_step=$(jq -cn '{
	type: "model_output",
	content: [
		{type: "text", text: "Prior search answer"},
		{type: "text", text: "", annotations: [{type: "url_citation", url: "https://example.test", title: "Example"}]}
	]
}')
sqlite3 "$TEST_DB" "INSERT INTO sessions (id) VALUES ('legacy-history'); INSERT INTO messages (session_id, role, content) VALUES ('legacy-history', 'assistant_step', '$legacy_step');"
export AGENT_SESSION_ID='legacy-history'
ask gemini 'Question after prior search' </dev/null >"$TEST_DIRECTORY/output"
assert_request '.input[0].type == "model_output" and [.input[0].content[] | select(.type == "text") | .text] == ["Prior search answer"]'

export HTTP_ERROR=true
expect_failure gemini 'HTTP failure'
rg -q 'Gemini API error: .*test HTTP error' "$TEST_DIRECTORY/error"
unset HTTP_ERROR
export BLOCKED=true
expect_failure gemini 'Blocked prompt'
rg -q 'Gemini API error: Prompt blocked' "$TEST_DIRECTORY/error"
unset BLOCKED
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'test-session' AND role = 'assistant';")" == 2 ]]
unset AGENT_SESSION_ID

export MISSING_KEY=true
expect_failure gemini 'Missing key'
rg -q 'Could not read Gemini API key' "$TEST_DIRECTORY/error"
unset MISSING_KEY
expect_failure
expect_failure gemini
expect_failure 'Hello' --unknown
expect_failure 'Hello' --gemini
expect_failure 'Hello' --grok
expect_failure 'Hello' --model
expect_failure 'Hello' --location
expect_failure 'Hello' --images
expect_failure 'Hello' --files
expect_failure gemini 'Hello' --location local
expect_failure --search 'Hello'
expect_failure --schema missing 'Hello'
expect_failure grok --stream=invalid 'Invalid stream option'
expect_failure gemini 'Hello' --model 'bad/model'
expect_failure gemini 'Hello' --images "$TEST_DIRECTORY/missing.png"
expect_failure gemini 'Hello' --files https://example.test/missing.txt
script -qefc "bash '$ROOT/bin/llm.sh' gemini 'Show stream status'" /dev/null \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"
if rg -q 'Response received' "$TEST_DIRECTORY/output"; then
	echo 'Redundant response status was displayed' >&2
	exit 1
fi
rg -q 'Hello.*world' "$TEST_DIRECTORY/output"

mkdir -p "$HOME/.config/llm-cli/tools"
sed 's/^description:.*/description: Reads files from user configuration/' \
	"$TEST_DIRECTORY/tool fixtures/read.yaml" >"$HOME/.config/llm-cli/tools/read.yaml"
export AGENT_SESSION_ID='tool-session'
export TOOL_TEST_MODE=true
for prompt in 'Read the notes' 'Read the notes again'; do
	if ! printf 'y\n' | script -qefc "bash '$ROOT/bin/llm.sh' gemini '$prompt' --tools read" /dev/null \
		>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
		cat "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error" >&2
		exit 1
	fi
	if ! rg -q 'Gemini requested tool' "$TEST_DIRECTORY/output"; then
		cat "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error" >&2
		exit 1
	fi
	rg -q "$ROOT/libexec/tool_execs/read.sh" "$TEST_DIRECTORY/output"
	rg -q '"paths"' "$TEST_DIRECTORY/output"
	rg -q 'notes\.txt' "$TEST_DIRECTORY/output"
	if rg -q 'About to run:|Tool call|Approval required before execution|\[step\] Waiting for Gemini|Response received|Gemini completed the response|Gemini returned no answer text' \
		"$TEST_DIRECTORY/output"; then
		echo 'Tool-call confirmation included redundant status or metadata' >&2
		exit 1
	fi
	[[ "$(rg -c 'Total tokens: 893' "$TEST_DIRECTORY/output")" == 1 ]]
	[[ "$(rg -c 'Total tokens: 652' "$TEST_DIRECTORY/output")" == 1 ]]
	rg -q 'Checking the requested file' "$TEST_DIRECTORY/output"
	rg -q 'I will use read' "$TEST_DIRECTORY/output"
	rg -q '\[done\] Running read\.sh' "$TEST_DIRECTORY/output"
done
unset TOOL_TEST_MODE
assert_request '.stream == true'
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'user';")" == 2 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'assistant_step';")" == 6 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'tool_result';")" == 2 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'human_gate';")" == 2 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(DISTINCT json_extract(metadata, '$.event_key')) FROM messages WHERE session_id = 'tool-session';")" == 12 ]]
assert_request '
	([.input[] | select(.type == "function_call")] | length == 2) and
	([.input[] | select(.type == "function_result")] | length == 2) and
	([.input[] | select(.type == "user_input")] | length == 2) and
	([.input[] | select(.type == "human_gate")] | length == 0) and
	([.input[] | select(.type == "model_output") | .content[].text] == ["I read the requested file."]) and
	([.input[] | select(.type == "thought") | .summary | map(.text) | join("")] ==
		["Checking the requested file. I will use read.", "Checking the requested file. I will use read."]) and
	.tools[0].description == "Reads files from user configuration" and
	([.input[] | select(.type == "function_result") | .result[0].text | fromjson | .content] ==
		["file content\nwith \"quotes\"\n", "file content\nwith \"quotes\"\n"])
'
source "$ROOT/lib/db.sh"
duplicate_key=$(sqlite3 "$TEST_DB" \
	"SELECT json_extract(metadata, '$.event_key') FROM messages WHERE session_id = 'tool-session' AND role = 'tool_result' ORDER BY id LIMIT 1;")
db:insert_message tool_result duplicate null "$duplicate_key" duplicate
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'tool_result';")" == 2 ]]
export TOOL_TEST_MODE=true
if printf 'n\n' | script -qefc "bash '$ROOT/bin/llm.sh' gemini 'Decline reading the notes' --tools read" /dev/null \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected the declined tool call to fail' >&2
	exit 1
fi
unset TOOL_TEST_MODE
rg -q 'Execution cancelled' "$TEST_DIRECTORY/output"
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'human_gate' AND json_extract(content, '$.status') = 'declined';")" == 1 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session' AND role = 'tool_result';")" == 3 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT count(DISTINCT json_extract(metadata, '$.event_key')) FROM messages WHERE session_id = 'tool-session';")" == 17 ]]
sqlite3 "$TEST_DB" \
	"UPDATE messages SET content = json_set(content, '$.signature', 'gemini-only-test-signature')
	 WHERE session_id = 'tool-session' AND role = 'assistant_step'
	 AND json_extract(content, '$.type') = 'thought';"
ask grok 'Critique the implementation' --files "$TEST_DIRECTORY/notes.txt" \
	</dev/null >"$TEST_DIRECTORY/output"
assert_request '
	.model == "grok-4.7" and .stream == true and .store == false and
	(.input | length == 16) and
	([.input[] | .type // .role] == [
		"system", "user", "assistant", "function_call", "function_call_output", "assistant",
		"user", "assistant", "function_call", "function_call_output", "assistant",
		"user", "assistant", "function_call", "function_call_output", "user"
	]) and
	([.input[] | select(.type == "function_call") | .arguments | fromjson | .paths] | length == 3) and
	([.input[] | select(.type == "function_call") | .call_id] ==
	 [.input[] | select(.type == "function_call_output") | .call_id]) and
	([.input[] | select(.type == "function_call_output") | .output | fromjson] == [
		{content:"file content\nwith \"quotes\"\n"},
		{content:"file content\nwith \"quotes\"\n"},
		{error:"Execution was declined by the user"}
	]) and
	([.input[] | select(.role == "assistant" and .content == "I read the requested file.")] | length == 2) and
	([.input[] | select(.role == "assistant" and .content == "Thinking summary:\nChecking the requested file. I will use read.")] | length == 3) and
	.input[-1].content[0] == {type:"input_text",text:"Critique the implementation"} and
	(.input[-1].content[1].text | contains("file content\nwith \"quotes\"\n")) and
	(tostring | contains("gemini-only-test-signature") | not) and
	(tostring | contains("human_gate") | not) and
	(has("tools") | not)
'
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session';")" == 19 ]]
ask grok 'Continue the critique' </dev/null >"$TEST_DIRECTORY/output"
assert_request '
	(.input | length == 18) and
	.input[-3] == {role:"user",content:"Critique the implementation"} and
	.input[-2] == {role:"assistant",content:"**Hello** world"} and
	.input[-1].content[0].text == "Continue the critique" and
	([.input[] | select(.type == "function_call")] | length == 3) and
	([.input[] | select(.type == "function_call_output")] | length == 3)
'
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'tool-session';")" == 21 ]]
unset AGENT_SESSION_ID

export INPUT_TEST_MODE=true
export AGENT_SESSION_ID=input-session
if ! printf '%s\n' 'y' '  notes\with "quotes".txt  ' |
	script -qefc "bash '$ROOT/bin/llm.sh' gemini 'Ask me for a file' --tools input read" /dev/null \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	cat "$TEST_DIRECTORY/output" "$TEST_DIRECTORY/error" >&2
	exit 1
fi
rg -q 'Which file should I read\?' "$TEST_DIRECTORY/output"
rg -q 'Thanks for your answer' "$TEST_DIRECTORY/output"
if rg -q 'Running input\.sh' "$TEST_DIRECTORY/output"; then
	echo 'Input prompt must not run under an execution spinner' >&2
	exit 1
fi
assert_request '
	([.tools[].name] == ["input", "read"]) and
	.input[-1].type == "function_result" and .input[-1].name == "input" and
	(.input[-1].result[0].text | fromjson) == {content:"  notes\\with \"quotes\".txt  \n"}
'
[[ "$(sqlite3 "$TEST_DB" "SELECT count(*) FROM messages WHERE session_id = 'input-session';")" == 5 ]]
[[ "$(sqlite3 "$TEST_DB" "SELECT json_extract(content, '$.status') FROM messages WHERE session_id = 'input-session' AND role = 'human_gate';")" == approved ]]
if printf 'n\n' | script -qefc "bash '$ROOT/bin/llm.sh' gemini 'Ask again' --tools input" /dev/null \
	>"$TEST_DIRECTORY/output" 2>"$TEST_DIRECTORY/error"; then
	echo 'Expected declined input tool to fail' >&2
	exit 1
fi
rg -q 'Execution cancelled' "$TEST_DIRECTORY/output"
unset AGENT_SESSION_ID INPUT_TEST_MODE

python3 - "$ROOT/libexec/tool_execs/input.sh" <<'PYTHON'
import subprocess
import sys

for arguments, expected_error in (
	('{"answer":"Question?"}', "no readable terminal"),
	('{"answer":5}', "Usage: input.sh"),
):
	result = subprocess.run(
		[sys.argv[1], arguments], input="not terminal input\n", text=True,
		capture_output=True, start_new_session=True, timeout=5,
	)
	assert result.returncode != 0
	assert expected_error in result.stderr
	assert result.stdout == ""
PYTHON

(
	source "$ROOT/lib/llm_providers/gemini.sh"
	REQ='{"tools":[]}'
	CUSTOM_TOOL='{"type":"function","name":"lookup","parameters":{"type":"object"}}'
	build_tools "$GOOGLE_SEARCH_TOOL" "$CUSTOM_TOOL"
	jq -e '.tools == [{type:"google_search"}, {type:"function",name:"lookup",parameters:{type:"object"}}]' <<<"$REQ" >/dev/null
)

PYTHONPATH="$ROOT/libexec${PYTHONPATH:+:$PYTHONPATH}" python3 - <<'PYTHON'
import io
import json
import re
from unittest.mock import patch

from rich.console import Console
from stream_response import (
	GeminiInteractionCollector,
	TerminalWriter,
	render_event,
)

search_output = io.StringIO()
terminal = TerminalWriter(provider="gemini")
terminal.console = Console(file=search_output, width=160, color_system=None)
collector = GeminiInteractionCollector()
def search_event(payload):
	render_event(json.dumps(payload), terminal, "gemini", collector)

search_event({"event_type": "step.start", "index": 0, "step": {
	"type": "google_search_call", "id": "s1", "arguments": {"queries": ["shell style"]},
}})
search_event({"event_type": "step.start", "index": 1, "step": {
	"type": "google_search_result", "call_id": "s1", "result": [],
}})
suggestions = {"search_suggestions":
	'<style>hidden CSS</style><a href="https://google.com/search?q=shell&amp;x=1">'
	'<span>Shell &amp; style</span></a><a href="https://google.com/search?q=extra">Extra</a>'}
search_event({"event_type": "step.delta", "index": 1, "delta": {
	"type": "google_search_result", "result": [suggestions],
}})
search_event({"event_type": "step.start", "index": 2, "step": {
	"type": "model_output", "content": [],
}})
search_event({"event_type": "step.delta", "index": 2, "delta": {
	"type": "text", "text": "Answer once.",
}})
citations = [{"type": "url_citation", "url": f"https://example.test/{i}", "title": f"Source {i}"}
	for i in range(12)]
search_event({"event_type": "step.delta", "index": 2, "delta": {
	"type": "text_annotation_delta", "annotations": citations,
}})
assert collector.steps[2]["content"] == [{
	"type": "text", "text": "Answer once.", "annotations": citations,
}]
search_event({"event_type": "step.delta", "delta": {
	"type": "url_context_result", "result": [
		{"url": "https://example.test/0", "status": "success"},
		{"url": "https://example.test/uncited", "status": "success"},
		{"url": "https://example.test/paywall", "status": "paywall"},
	],
}})
search_event({"event_type": "interaction.completed", "interaction": {
	"status": "completed", "steps": [
		{"type": "google_search_call", "id": "s1", "arguments": {"queries": ["shell style"]}},
		{"type": "google_search_result", "call_id": "s1", "result": []},
		{"type": "model_output", "content": [
			{"type": "text", "text": "Answer once.", "annotations": citations + [
				{"type": "url_citation", "url": "https://example.test/final", "title": "Final only"},
			]},
		]},
	],
}})
history = collector.build(terminal)
assert history["steps"][1]["result"] == [suggestions]
assert len(terminal.sources) == 13
terminal.finish()
rendered = search_output.getvalue()
assert rendered.count("Answer once.") == 1
for i in range(12):
	assert rendered.count(f"- Source {i}: https://example.test/{i} [") == 1
assert "https://example.test/0 [cited; retrieved]" in rendered
assert "https://example.test/uncited [retrieved; not cited]" in rendered
assert "https://example.test/paywall [retrieval: paywall; not cited]" in rendered
assert "Final only: https://example.test/final [cited]" in rendered
assert "Shell & style: https://google.com/search?q=shell&x=1" in rendered
assert "Extra: https://google.com/search?q=extra" in rendered
assert "hidden CSS" not in rendered

activity_output = io.StringIO()
activity_console = Console(file=activity_output, force_terminal=True, color_system=None, width=160)
with patch("stream_response.Console", return_value=activity_console):
	terminal = TerminalWriter(provider="gemini")
	terminal.write_reasoning("Thinking first.")
	assert terminal.status is None
	for kind, arguments, expected in (
		("google_search_call", {"queries": ["shell [style]"]}, "Searching: shell [style]"),
		("url_context_call", {"urls": ["https://example.test/source"]}, "Reading: https://example.test/source"),
	):
		render_event(json.dumps({"event_type": "step.delta", "delta": {
			"type": kind, "arguments": arguments,
		}}), terminal, "gemini")
		assert terminal.status is not None
		assert terminal.status.status.plain == expected
	terminal.write_reasoning("Thinking again.")
	assert terminal.status is None
	terminal.write_token("Final answer.")
	terminal.finish()

thinking_output = io.StringIO()
thinking_console = Console(
	file=thinking_output, force_terminal=True, color_system=None, width=120,
)
with patch("stream_response.Console", return_value=thinking_console):
	terminal = TerminalWriter(provider="gemini")
	assert terminal.status is not None
	for text in ("Partial thinking", " continues without a newline"):
		render_event(json.dumps({
			"event_type": "step.delta",
			"delta": {
				"type": "thought_summary",
				"content": {"type": "text", "text": text},
			},
		}), terminal, "gemini")
		assert text in thinking_output.getvalue()
		assert terminal.status is None, "Spinner would erase the partial thought line"
	assert terminal.response == ""
	assert terminal.reasoning == "Partial thinking continues without a newline"
	terminal.finish()
assert thinking_output.getvalue().count("Partial thinking") == 1

for thought_first in (True, False):
	terminal = TerminalWriter()
	output = io.StringIO()
	terminal.console = Console(file=output, width=120, color_system=None)
	render_event('{"requestStartedAt": 100}', terminal, "gemini")
	with patch("stream_response.time.monotonic", return_value=102):
		if thought_first:
			render_event(json.dumps({
				"event_type": "step.delta",
				"delta": {
					"type": "thought_summary",
					"content": {"type": "text", "text": "Thinking..."},
				},
			}), terminal, "gemini")
		else:
			render_event(json.dumps({
				"event_type": "step.delta",
				"delta": {"type": "text", "text": "First text"},
			}), terminal, "gemini")
	with patch("stream_response.time.monotonic", return_value=106):
		if thought_first:
			render_event(json.dumps({
				"event_type": "step.delta",
				"delta": {"type": "text", "text": "First text"},
			}), terminal, "gemini")
		render_event(json.dumps({
			"event_type": "step.delta",
			"delta": {"type": "text", "text": "Answer"},
		}), terminal, "gemini")
	with patch("stream_response.time.monotonic", return_value=108):
		render_event(json.dumps({
			"event_type": "step.delta",
			"delta": {"type": "text", "text": " done"},
		}), terminal, "gemini")
	render_event(json.dumps({
		"event_type": "interaction.completed",
		"interaction": {
			"status": "completed",
			"usage": {"total_output_tokens": 12, "total_tokens": 30},
		},
	}), terminal, "gemini")
	terminal.finish()
	expected_tps = "6.00" if thought_first else "2.00"
	assert f"TTFT: 2.00s | TPS: {expected_tps} | Total tokens: 30" in output.getvalue()
	assert "TTFT" not in terminal.response
	assert terminal.first_token_at == 102

for with_thought in (True, False):
	terminal = TerminalWriter(provider="gemini")
	output = io.StringIO()
	terminal.console = Console(file=output, width=120, color_system=None)
	collector = GeminiInteractionCollector()
	render_event('{"requestStartedAt":100}', terminal, "gemini", collector)
	if with_thought:
		with patch("stream_response.time.monotonic", return_value=101):
			render_event(json.dumps({
				"event_type": "step.start", "index": 0,
				"step": {"type": "thought", "summary": [
					{"type": "text", "text": "Checking the file."},
				]},
			}), terminal, "gemini", collector)
	with patch("stream_response.time.monotonic", return_value=102):
		render_event(json.dumps({
			"event_type": "step.delta", "index": 1,
			"delta": {"type": "arguments_delta", "arguments": '{"paths":'},
		}), terminal, "gemini", collector)
	with patch("stream_response.time.monotonic", return_value=106):
		render_event(json.dumps({
			"event_type": "step.delta", "index": 1,
			"delta": {"type": "arguments_delta", "arguments": '["notes.txt"]}'},
		}), terminal, "gemini", collector)
	render_event(json.dumps({
		"event_type": "interaction.completed",
		"interaction": {
			"status": "requires_action",
			"usage": {"total_output_tokens": 24, "total_tokens": 893},
		},
	}), terminal, "gemini", collector)
	terminal.finish()
	ttft = "1.00" if with_thought else "2.00"
	assert f"TTFT: {ttft}s | TPS: 6.00 | Total tokens: 893" in output.getvalue()
	assert "Response received" not in output.getvalue()
	if with_thought:
		assert output.getvalue().count("Checking the file.") == 1

collector = GeminiInteractionCollector()
tool_terminal = TerminalWriter(provider="gemini")
collector.consume({
	"event_type": "step.start",
	"index": 1,
	"step": {
		"id": "call-1",
		"type": "function_call",
		"name": "read",
		"arguments": {},
	},
}, tool_terminal)
collector.consume({
	"event_type": "step.delta",
	"index": 1,
	"delta": {
		"type": "arguments_delta",
		"arguments": '{"paths":["/tmp/notes.txt"]}',
	},
}, tool_terminal)
collector.consume({
	"event_type": "interaction.completed",
	"interaction": {
		"status": "requires_action",
		"steps": [{
			"id": "call-1",
			"type": "function_call",
			"name": "read",
			"arguments": {},
		}],
	},
}, tool_terminal)
streamed_interaction = collector.build(tool_terminal)
assert streamed_interaction["steps"][0]["arguments"] == {
	"paths": ["/tmp/notes.txt"],
}

structured_terminal = TerminalWriter(structured_output=True)
structured_output = io.StringIO()
structured_terminal.console = Console(
	file=structured_output, force_terminal=True, color_system="truecolor"
)
render_event(json.dumps({"token": json.dumps({
	"key": "text",
	"flag": True,
	"count": 42,
})}), structured_terminal)
structured_terminal.finish()
rendered = structured_output.getvalue()
assert '  \x1b[38;2;0;135;255m"key"\x1b[0m:' in rendered
assert '\x1b[38;2;0;175;95m"text"\x1b[0m' in rendered
assert '\x1b[38;2;175;95;255mtrue\x1b[0m' in rendered
assert '\x1b[38;2;255;135;0m42\x1b[0m' in rendered

linebreak_output = io.StringIO()
linebreak_terminal = TerminalWriter()
assert linebreak_terminal.console.soft_wrap
linebreak_terminal.console = Console(
	file=linebreak_output, width=120, color_system=None, soft_wrap=True
)
linebreak_terminal.write_token("First copied line\nSecond copied line")
assert linebreak_terminal.finish()
assert "First copied line\nSecond copied line" in linebreak_output.getvalue()

quote_output = io.StringIO()
quote_terminal = TerminalWriter()
quote_terminal.console = Console(file=quote_output, width=18, soft_wrap=True, color_system=None)
quote = "one two three four five six seven eight nine ten"
quote_terminal.write_token("> " + quote)
assert quote_terminal.finish()
quote_lines = quote_output.getvalue().strip().splitlines()
assert len(quote_lines) > 1
assert all(line.startswith("▌ ") and len(line) <= 18 for line in quote_lines)
assert " ".join(line[2:].strip() for line in quote_lines) == quote

long_value = "x" * 512
long_output = io.StringIO()
long_terminal = TerminalWriter(structured_output=True)
long_terminal.console = Console(
	file=long_output, force_terminal=True, color_system="truecolor", width=40,
	soft_wrap=True,
)
render_event(json.dumps({"token": json.dumps({"long": long_value})}), long_terminal)
assert long_terminal.finish()
rendered_long_output = re.sub(r"\x1b\[[0-9;]*m", "", long_output.getvalue())
assert long_value in rendered_long_output.replace("\n", "")
PYTHON

printf 'All CLI backend tests passed.\n'
