#!/usr/bin/env bash
# Compile-and-lint gate for SpectrumDB's GLua sources. POSIX twin of glua-check.ps1.
#
#   glualint  -- authoritative GLua parser; rejects Lua 5.2 goto/labels, which
#                GMod's LuaJIT 2.0.4 cannot compile.
#   luajit -b -- bytecode compilation on the VM family GMod ships.
#
# Usage: tools/glua-check.sh [--tests]
set -uo pipefail

LUAJIT="${LUAJIT:-luajit}"
GLUALINT="${GLUALINT:-glualint}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# tests/ mocks the GMod environment and runs outside it -- excluded on purpose.
SOURCE_DIRS=(lua spectrumdb-adminlog spectrumdb-economy spectrumdb-playerstats spectrumdb-serverlog)

failures=0

echo "== glualint (GLua syntax + conventions) =="
if "$GLUALINT" --config "$ROOT/glualint.json" lint "${SOURCE_DIRS[@]}"; then
    echo "glualint: clean."
else
    failures=$((failures + 1))
fi

echo
echo "== luajit -b (Lua 5.1 bytecode compilation) =="
scratch="$(mktemp)"
compiled=0
while IFS= read -r file; do
    if out=$("$LUAJIT" -b "$file" "$scratch" 2>&1); then
        compiled=$((compiled + 1))
    else
        failures=$((failures + 1))
        echo "FAIL $file"
        echo "$out"
    fi
done < <(find "${SOURCE_DIRS[@]}" -name '*.lua' -type f)
rm -f "$scratch"
[ "$failures" -eq 0 ] && echo "luajit: $compiled files compiled."

if [ "${1:-}" = "--tests" ]; then
    echo
    echo "== spec suite on LuaJIT =="
    "$LUAJIT" "$ROOT/tools/glua_runner.lua" "$ROOT" || failures=$((failures + 1))
fi

if [ "$failures" -gt 0 ]; then
    echo
    echo "GLua check FAILED ($failures)."
    exit 1
fi

echo
echo "GLua check passed."
