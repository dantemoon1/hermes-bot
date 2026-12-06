#!/bin/bash
# A pretend Hermes installer, for tests and screenshots. It writes only where its
# environment says and never touches a real Hermes.
set -u

manifest='{"protocol_version":1,"stages":[{"name":"prerequisites","title":"System prerequisites","category":"system","needs_user_input":false},{"name":"repository","title":"Download Hermes Agent","category":"download","needs_user_input":false},{"name":"venv","title":"Create Python environment","category":"python","needs_user_input":false},{"name":"python-deps","title":"Install Python dependencies","category":"python","needs_user_input":false},{"name":"config","title":"Prepare config and skills","category":"config","needs_user_input":false},{"name":"products","title":"Install command and app","category":"products","needs_user_input":false},{"name":"setup","title":"Set up Hermes","category":"config","needs_user_input":true},{"name":"gateway","title":"Start the gateway","category":"gateway","needs_user_input":true},{"name":"complete","title":"Finish install","category":"finish","needs_user_input":false}]}'

if [[ "${1:-}" == "--manifest" ]]; then
  printf '%s\n' "$manifest"
  exit 0
fi

stage=""
json=0
non_interactive=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage) stage="${2:-}"; shift 2 ;;
    --json) json=1; shift ;;
    --non-interactive) non_interactive=1; shift ;;
    *) shift ;;
  esac
done

if [[ -z "$stage" || $json -ne 1 ]]; then
  printf 'usage: fake-install.sh --stage NAME --json [--non-interactive]\n' >&2
  exit 2
fi

frame() {
  local ok="$1" skipped="$2" reason="${3:-}"
  if [[ -n "$reason" ]]; then
    printf '{"ok":%s,"stage":"%s","skipped":%s,"reason":"%s"}\n' "$ok" "$stage" "$skipped" "$reason"
  else
    printf '{"ok":%s,"stage":"%s","skipped":%s}\n' "$ok" "$stage" "$skipped"
  fi
}

if [[ $non_interactive -eq 1 && ( "$stage" == "setup" || "$stage" == "gateway" ) ]]; then
  frame true true "needs user input"
  exit 0
fi

case "$stage" in
  prerequisites|repository|venv|python-deps|config|products|complete) ;;
  *) printf 'error: unknown stage %s\n' "$stage" >&2; frame false false "Unknown stage."; exit 1 ;;
esac

if [[ -n "${FAKE_INSTALL_PIDFILE:-}" ]]; then echo $$ > "$FAKE_INSTALL_PIDFILE"; fi

delay="${FAKE_INSTALL_DELAY:-0}"
if [[ "$delay" != "0" ]]; then sleep "$delay"; fi
printf 'Preparing %s\n' "$stage"

clt_wait="${FAKE_INSTALL_CLT_WAIT:-0}"
if [[ "$stage" == "prerequisites" && "$clt_wait" != "0" ]]; then
  printf '→ git needs Apple'\''s Command Line Tools: click Install in the macOS dialog and accept the license\n'
  waited=0
  while [[ "$waited" -lt "$clt_wait" ]]; do
    sleep 1
    waited=$((waited + 1))
    printf '→ Still waiting for the Command Line Tools install (%ss)\n' "$waited"
  done
fi

if [[ "$stage" == "repository" ]]; then
  detail_delay="${FAKE_INSTALL_DETAIL_DELAY:-0.05}"
  printf '→ Downloading the Hermes Agent archive\n'
  sleep "$detail_delay"
  printf '→ Unpacking the Hermes Agent archive\n'
  sleep "$detail_delay"
fi
if [[ "${FAKE_INSTALL_FAIL:-}" == "$stage" ]]; then
  printf 'error: Failed to download wheel for pydantic-core (connection reset)\n'
  frame false false "Could not install Python dependencies: connection reset"
  exit 1
fi

if [[ "$stage" == "products" && -n "${FAKE_INSTALL_COMMAND:-}" ]]; then
  root="$(cd "$(dirname "$0")/.." && pwd)"
  command_path="$FAKE_INSTALL_COMMAND"
  mkdir -p "$(dirname "$command_path")"
  {
    printf '#!/bin/sh\n'
    if [[ -n "${FAKE_HERMES_ENSURE_DELAY:-}" ]]; then
      printf 'export HERMES_FAKE_ENSURE_DELAY=%s\n' "$(printf '%q' "$FAKE_HERMES_ENSURE_DELAY")"
    fi
    if [[ -n "${FAKE_HERMES_ENSURE_PIDFILE:-}" ]]; then
      printf 'echo $$ > %s\n' "$(printf '%q' "$FAKE_HERMES_ENSURE_PIDFILE")"
    fi
    printf 'exec /usr/bin/env python3 %s %s \"$@\"\n' \
      "$(printf '%q' "$root/Tools/fake-hermes.py")" \
      "$(printf '%q' "${FAKE_HERMES_ORIGIN:-none}")"
  } > "$command_path"
  chmod 755 "$command_path"
fi

printf 'Finished %s\n' "$stage"
frame true false
exit 0
