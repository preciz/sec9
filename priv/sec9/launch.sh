#!/bin/bash
# Invoked with --noprofile --norc -p: ignore startup hooks and imported functions/options.
set -euo pipefail

if [[ ${1-} != --clean-env ]]; then
  # exec -c also removes environment names Bash cannot represent as variables.
  # Transfer only the allowlisted environment pairs over a private pipe.
  exec -c /bin/bash --noprofile --norc -p "$0" --clean-env "$@" \
    4< <(
      IFS=' ' read -ra _sec9_keys <<< "${SEC9_ENV_KEYS:?}"
      for _sec9_k in "${_sec9_keys[@]}"; do
        [[ $_sec9_k =~ ^[A-Z][A-Z0-9_]*$ ]] || exit 64
        _sec9_v="SEC9_FWD_${_sec9_k}"
        printf '%s\0%s\0' "$_sec9_k" "${!_sec9_v}"
      done
    )
fi
shift

while IFS= read -r -d '' _sec9_key && IFS= read -r -d '' _sec9_val; do
  [[ $_sec9_key =~ ^[A-Z][A-Z0-9_]*$ ]] || exit 64
  export "$_sec9_key=$_sec9_val"
done <&4
exec 4<&-
unset _sec9_key _sec9_val

exec 3< "$1"
shift
sec9_bwrap=$1
shift
exec "$sec9_bwrap" --seccomp 3 "$@"
