#!/usr/bin/env bash
# Reads every document of HAP's indexes into export/, one file per index. Run it on the server whose Elasticsearch you
# want to copy (production, or QA before it is replaced). It only reads and needs only curl.
#
#   bash export.sh                                   # HAP's indexes, from http://localhost:9200
#   bash export.sh botindex cez                      # only the ones named
#   ES_URL=http://10.234.248.53:9200 ES_USER=hap_reader bash export.sh    # with a login: it asks for the password once
#
# Then put the files in data/ and run the import (npm run import, or scripts/node.sh scripts/import.mjs on a server).
# `api` is left out unless named: its documents hold usernames and passwords, and the HAP backend doesn't use it.
# Every index is under 10,000 documents, so one request per index gets them all; an index past that is reported.
set -euo pipefail

ES_URL="${ES_URL:-http://localhost:9200}"
INDEXES="${*:-botindex doctwinindex framework cez contact_us twinindexdoc twinindextwindoc casa}"
AUTH=()
if [ -n "${ES_USER:-}" ]; then
  read -rsp "Password for $ES_USER: " ES_PASS; echo
  # the login goes to curl on its standard input, so it never shows in the process list
  AUTH=(-K -)
  login() { printf 'user = "%s:%s"\n' "$ES_USER" "$ES_PASS"; }
else
  login() { :; }
fi
get() { login | curl -sS --connect-timeout 10 ${AUTH[@]+"${AUTH[@]}"} "$@"; }

if ! get -o /dev/null "$ES_URL/" 2>/dev/null; then
  echo "Can't reach Elasticsearch at $ES_URL (no answer within 10 seconds). Check the address, and that this server may connect to it."
  exit 1
fi

mkdir -p export
for i in $INDEXES; do
  count=$(get "${ES_URL}/${i}/_count" | grep -o '"count":[0-9]*' | cut -d: -f2 || true)
  if [ -z "$count" ]; then echo "$i: couldn't read it (no such index here, a wrong login, or a wrong ES_URL)"; continue; fi
  if [ "$count" -gt 10000 ]; then echo "$i: $count documents, more than one request reads; ask for a paged export"; continue; fi
  get "${ES_URL}/${i}/_search?size=10000" -o "export/${i}.json"
  file=$( (grep -o '"_index"' "export/${i}.json" || true) | wc -l | tr -d ' ')  # an empty index has no match
  echo "$i: Elasticsearch $count, file $file $([ "$count" = "$file" ] && echo OK || echo MISMATCH)"
done
echo "Done: export/*.json"
