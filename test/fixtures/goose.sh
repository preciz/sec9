#!/bin/bash
# Deterministic Goose CLI double running inside Bubblewrap against the real MCP server.
set -Eeuo pipefail
trap 'printf "Goose fixture failed at line %s\n" "$LINENO" >&2' ERR

fail() {
  printf 'Goose fixture: %s\n' "$1" >&2
  exit 1
}

for executable in curl jq unshare; do
  command -v "$executable" >/dev/null || fail "missing $executable"
done

argv=("$@")
workspace=/workspace
reply="$workspace/tmp/rpc.json"
headers="$workspace/tmp/rpc.headers"
prompt=$(jq -er '.prompt' "$workspace/recipe.yaml")
socket=$(jq -er '.extensions[0].socket' "$workspace/recipe.yaml")
ext_name=$(jq -er '.extensions[0].name' "$workspace/recipe.yaml")
token_env=$(jq -er '.extensions[0].env_keys[0]' "$workspace/recipe.yaml")
token_val=${!token_env:?missing token env}

arg_value() {
  local option=$1
  shift
  while (($#)); do
    if [[ $1 == "$option" ]]; then
      printf '%s' "${2:?missing option value}"
      return
    fi
    shift
  done
  return 1
}

rpc() {
  local method=$1 params=$2 token=${3:-$token_val} expected=${4:-200} status
  (umask 077; printf 'Authorization: Bearer %s\nContent-Type: application/json\n' "$token" > "$headers")
  status=$(
    printf '{"jsonrpc":"2.0","id":1,"method":"%s","params":%s}' "$method" "$params" |
      curl --silent --show-error --noproxy '*' --max-time 65 \
        --unix-socket "$socket" \
        --header "@$headers" --data-binary @- --output "$reply" \
        --write-out '%{http_code}' http://localhost/mcp
  )
  [[ $status == "$expected" ]] || fail "unexpected HTTP status for $method: $status"
}

if [[ ${1-} == run ]]; then
  provider=$(arg_value --provider "${argv[@]}")
  model=$(arg_value --model "${argv[@]}")
  [[ -z ${GOOSE_MODEL+x} ]]
  [[ $GOOSE_PROVIDER == "$provider" ]]

  env -0 | while IFS= read -r -d '' entry; do
    case ${entry%%=*} in
      DATABASE_URL|BASH_ENV|ENV|SHELLOPTS|'BASH_FUNC_printf%%'|GOOSE-PRIVATE-SETTING|SEC9_ENV_KEYS|SEC9_FWD_*)
        fail "unexpected environment variable: ${entry%%=*}" ;;
    esac
  done

  jq -e --arg provider "$provider" --arg model "$model" \
    '.GOOSE_PROVIDER == $provider and .GOOSE_MODEL == $model' \
    "$workspace/.goose/config/config.yaml" >/dev/null

  printf '%s\n' '{"type":"message","message":{"text":"before compaction","role":"assistant"}}'

  if [[ $prompt == "wait" ]]; then
    /bin/sleep 60 &
    /bin/sleep 60
  fi

  if [[ $prompt == *verify-sandbox* ]]; then
    jq -e --arg ext "$ext_name" '(.extensions | length) == 1 and .extensions[0].name == $ext' \
      "$workspace/recipe.yaml" >/dev/null
    rpc initialize '{"protocolVersion":"2025-06-18"}'
    jq -e '.result.protocolVersion == "2025-06-18"' "$reply" >/dev/null
    rpc tools/list '{}'
    rpc ping '{}' invalid-token 403

    rpc tools/call '{"name":"echo","arguments":{"query":123}}'
    jq -e '.result.isError == true' "$reply" >/dev/null
    rpc tools/call '{"name":"eval","arguments":{}}'
    jq -e '.result.isError == true' "$reply" >/dev/null
    rpc tools/call '{"name":"write_result","arguments":{"result":{"ok":false},"explanation":"Invalid value"}}'
    jq -e '.result.isError == true' "$reply" >/dev/null

    rpc tools/call '{"name":"echo","arguments":{"query":"hello sandbox"}}'
    jq -e '.result.isError == false' "$reply" >/dev/null
    jq -c '{type:"message",tool_response:.}' "$reply"

    # Exercise namespace restrictions through util-linux, including unshare(0).
    if unshare true 2> "$workspace/tmp/unshare-error"; then
      fail 'unshare without flags unexpectedly succeeded'
    fi
    grep -q 'Operation not permitted' "$workspace/tmp/unshare-error"
    if unshare --user --map-root-user true 2> "$workspace/tmp/unshare-error"; then
      fail 'namespace creation unexpectedly succeeded'
    fi
    grep -q 'Operation not permitted' "$workspace/tmp/unshare-error"

    for path in /escape /tmp/escape /workspace/../escape /etc/hosts /dev/escape; do
      if (printf escape > "$path") 2>/dev/null; then
        fail "write escaped: $path"
      fi
    done
    ln -s /etc/hosts "$workspace/link"
    if (printf escape > "$workspace/link") 2>/dev/null; then
      fail 'symlink escape'
    fi
    printf allowed > "$TMPDIR/scratch"
    if /bin/sh -c 'echo no > /tmp/child-escape' 2>/dev/null; then
      fail 'child write escaped'
    fi
  elif [[ $prompt == *disabled-tool* ]]; then
    rpc tools/call '{"name":"echo","arguments":{"query":"nope"}}'
    jq -e '.result.isError == true' "$reply" >/dev/null
  elif [[ $prompt == *wait-tool* ]]; then
    rpc tools/call '{"name":"echo","arguments":{"query":"slow call"}}'
    jq -e '.result.isError == false' "$reply" >/dev/null
  elif [[ $prompt == *reject-validator* ]]; then
    rpc tools/call '{"name":"write_result","arguments":{"result":{"ok":true},"explanation":"Rejected by validator"}}'
    jq -e '.result.isError == true' "$reply" >/dev/null
  fi

  if [[ $prompt == *wait* ]]; then
    /bin/sleep 60 &
    /bin/sleep 60
  fi
  if [[ $prompt == *descendant* ]]; then
    /bin/sleep 60 &
  fi

  if [[ $prompt == *symlink-result* ]]; then
    ln -s /etc/hosts "$workspace/result.json"
  elif [[ $prompt == *malformed* ]]; then
    printf not-json > "$workspace/result.json"
  elif [[ $prompt == *oversized* ]]; then
    { printf '"'; printf '%2048s' '' | tr ' ' x; printf '"'; } > "$workspace/result.json"
  elif [[ $prompt != *missing* && $prompt != *reject-validator* ]]; then
    rpc tools/call '{"name":"write_result","arguments":{"result":{"ok":true},"explanation":"Fixture verified tool access."}}'
    jq -e '.result.isError == false' "$reply" >/dev/null
  fi

  fixture_key=${OPENROUTER_API_KEY:-${OPENAI_API_KEY:-${ANTHROPIC_API_KEY:-}}}
  printf '%s' "${fixture_key:0:5}" >&2
  if [[ $prompt == *verify-sandbox* ]]; then
    sleep 0.01
  fi
  printf '%s\n' "${fixture_key:5}" >&2
  printf '%s\n' '{"type":"complete"}'
elif [[ ${1-} == session && ${2-} == list ]]; then
  printf '%s\n' '[{"id":"fixture-session"}]'
elif [[ ${1-} == session && ${2-} == export ]]; then
  [[ $prompt != *export-failure* ]] || exit 1
  [[ $(arg_value --session-id "${argv[@]}") == fixture-session ]]
  jq -n '{id:"fixture-session",conversation:[{text:"compacted summary"}],test_secret:(env.OPENROUTER_API_KEY // env.OPENAI_API_KEY // env.ANTHROPIC_API_KEY)}' \
    > "$workspace/session.json"
else
  exit 2
fi
