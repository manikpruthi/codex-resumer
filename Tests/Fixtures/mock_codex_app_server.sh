#!/bin/sh
set -eu
FIXTURE_DIR="$(cd "$(dirname "$0")" && pwd)"
RESPONSE_FILE="${CODEX_RESUMER_MOCK_FIXTURE:-$FIXTURE_DIR/rate_limits_both_exhausted.json}"

if [ "${1:-}" != "app-server" ]; then
    echo "unexpected args: $*" >&2
    exit 2
fi

while IFS= read -r line; do
    case "$line" in
        *'"id":1'*'"initialize"'*)
            printf '{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"mock-codex","version":"0.0-offline"}}}\n'
            ;;
        *'"id":2'*'"account/rateLimits/read"'*)
            cat "$RESPONSE_FILE"
            exit 0
            ;;
    esac
done
