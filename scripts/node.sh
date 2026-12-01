#!/usr/bin/env bash
# Runs one of the scripts with Node: the installed one, or Node's Docker image on a server without Node.
#   scripts/node.sh scripts/setup.mjs
#   scripts/node.sh scripts/import.mjs
cd "$(dirname "$0")/.."
if command -v node >/dev/null 2>&1; then exec node "$@"; fi
# host network: the script reaches Elasticsearch at the server's address, as it would without Docker
exec docker run --rm --network host -v "$PWD":/app -w /app node:22-alpine node "$@"
