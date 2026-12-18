#!/bin/sh
# minis-bonjour — the Bonjour bridge inside SideBot.ipa's Alpine guest (iSH).
#
# The same command `sideloader pair` calls in Open Minis: the guest cannot send multicast itself, so the app's
# local server publishes the service with NetService and the JSON is printed exactly as the caller expects:
#   minis-bonjour advertise <type> <name> <port> [key=value ...] [--compact]
#   minis-bonjour stop [--all] [--name <name>] [--type <type>]
#   minis-bonjour list [--compact]
#   minis-bonjour types
# Legacy flags used by older scripts: minis-bonjour -n <name> -t <type> -p <port>
#
# The host endpoint defaults to http://127.0.0.1:8080 (override with SIDEBOT_LOCAL_HOST or SIDEBOT_BONJOUR_URL).
HOST="${SIDEBOT_BONJOUR_URL:-${SIDEBOT_LOCAL_HOST:-http://127.0.0.1:8080}}"

if ! command -v curl >/dev/null 2>&1; then
  printf '%s\n' '{"ok":false,"error":"curl is not installed in this guest"}'
  exit 1
fi

cmd="${1:-}"
[ $# -gt 0 ] && shift

case "$cmd" in
  advertise)
    type="${1:-}"; name="${2:-}"; port="${3:-}"
    [ $# -ge 3 ] && shift 3
    body_type="$type"; body_name="$name"; body_port="$port"
    tmp=""
    if [ -n "$type" ]; then
      tmp=$(mktemp 2>/dev/null || echo "/tmp/minis-bonjour.$$")
      {
        printf 'type=%s\n' "$type"
        printf 'name=%s\n' "$name"
        printf 'port=%s\n' "$port"
        for kv in "$@"; do
          case "$kv" in
            --compact) printf 'compact=1\n' ;;
            -*) ;;
            *=*) printf '%s\n' "$kv" ;;
          esac
        done
        [ -n "$body_type" ] || printf 'type=%s\n' "$body_type"
      } > "$tmp"
      out=$(curl -sS -m 20 -X POST -H 'Content-Type: application/x-sidebot-bonjour' --data-binary "@$tmp" "$HOST/bonjour/advertise" 2>/dev/null)
      rc=$?
      rm -f "$tmp"
      if [ $rc -ne 0 ] || [ -z "$out" ]; then
        printf '{"ok":false,"error":"local SideBot server is not reachable"}\n'
        exit 1
      fi
      printf '%s\n' "$out"
    else
      printf '%s\n' '{"ok":false,"error":"usage: minis-bonjour advertise <type> <name> <port> [key=value ...]"}'
      exit 2
    fi
    ;;
  stop)
    all=0; name=""; type=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --all|-a) all=1 ;;
        --name) shift; name="${1:-}" ;;
        --type) shift; type="${1:-}" ;;
        -n) shift; name="${1:-}" ;;
        -t) shift; type="${1:-}" ;;
        all) all=1 ;;
      esac
      [ $# -gt 0 ] && shift
    done
    out=$( {
      [ "$all" -eq 1 ] && printf 'all=1\n'
      [ -n "$name" ] && printf 'name=%s\n' "$name"
      [ -n "$type" ] && printf 'type=%s\n' "$type"
    } | curl -sS -m 20 -X POST -H 'Content-Type: application/x-sidebot-bonjour' --data-binary @- "$HOST/bonjour/stop" 2>/dev/null)
    if [ -z "$out" ]; then
      printf '{"ok":false,"error":"local SideBot server is not reachable"}\n'
      exit 1
    fi
    printf '%s\n' "$out"
    ;;
  list)
    query=""
    for a in "$@"; do
      case "$a" in --compact) query="?compact=1" ;; esac
    done
    out=$(curl -sS -m 20 "$HOST/bonjour/list$query" 2>/dev/null)
    if [ -z "$out" ]; then
      printf '{"ok":false,"error":"local SideBot server is not reachable"}\n'
      exit 1
    fi
    printf '%s\n' "$out"
    ;;
  types)
    out=$(curl -sS -m 20 "$HOST/bonjour/types" 2>/dev/null)
    if [ -z "$out" ]; then
      printf '{"ok":false,"error":"local SideBot server is not reachable"}\n'
      exit 1
    fi
    printf '%s\n' "$out"
    ;;
  -n|-t|-p)
    # Legacy flag form: minis-bonjour -n SideBot -t _remotepairing-pairable-host._tcp -p 5050
    name=""; type=""; port=""
    set -- "$cmd" "$@"
    while [ $# -gt 0 ]; do
      case "$1" in
        -n|--name) shift; name="${1:-}" ;;
        -t|--type) shift; type="${1:-}" ;;
        -p|--port) shift; port="${1:-}" ;;
      esac
      [ $# -gt 0 ] && shift
    done
    exec "$0" advertise "${type:-_remotepairing-pairable-host._tcp}" "$name" "${port:-5050}" --compact
    ;;
  ""|-h|--help|help)
    printf '%s\n' '{"ok":true,"data":{"usage":"minis-bonjour advertise <type> <name> <port> [key=value ...] [--compact] | stop [--all] | list [--compact] | types"}}'
    ;;
  *)
    printf '{"ok":false,"error":"unknown command: %s"}\n' "$cmd"
    exit 2
    ;;
esac
