#!/usr/bin/env bash
# Runs the widget reproductions whose name starts with $1 (default: all) against the sources in BIATEC_ROOT. Writes nothing to that checkout.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; export BIATEC_ROOT="${BIATEC_ROOT:-$(git -C "$HERE" rev-parse --show-toplevel)}"
cd "$BIATEC_ROOT/packages/chat-widget" || exit 99
node node_modules/vitest/vitest.mjs run --config "$HERE/js/vitest.config.mjs" --reporter=verbose ${1:+-t "^$1:"} 2>&1
