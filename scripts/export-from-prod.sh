#!/usr/bin/env bash
# Run this ON the production Elasticsearch server: it reads every document of HAP's indexes into prod-export/, one file per
# index. Copy those files into data/ on your machine, then run: npm run import
#
#   bash export-from-prod.sh                 # HAP's indexes
#   bash export-from-prod.sh botindex cez    # only the ones named
#
# It only reads, and needs only curl. Production has no login; set ES_URL if Elasticsearch isn't on localhost:9200.
# `api` is left out unless named: its documents hold usernames and passwords, and the HAP backend doesn't use it.
# Every index is under 10,000 documents, so one request per index gets them all; an index past that is reported.
set -euo pipefail

ES_URL="${ES_URL:-http://localhost:9200}"
INDEXES="${*:-botindex doctwinindex framework cez contact_us twinindexdoc twinindextwindoc casa}"

mkdir -p prod-export
for i in $INDEXES; do
  count=$(curl -sS "${ES_URL}/${i}/_count" | grep -o '"count":[0-9]*' | cut -d: -f2)
  if [ -z "$count" ]; then echo "$i: couldn't read it (check the index name and ES_URL)"; continue; fi
  if [ "$count" -gt 10000 ]; then echo "$i: $count documents, more than one request reads; ask for a paged export"; continue; fi
  curl -sS "${ES_URL}/${i}/_search?size=10000" -o "prod-export/${i}.json"
  file=$(grep -o '"_index"' "prod-export/${i}.json" | wc -l | tr -d ' ')
  echo "$i: production $count, file $file $([ "$count" = "$file" ] && echo OK || echo MISMATCH)"
done
echo "Done. Copy prod-export/*.json into data/ on your machine, then run: npm run import"
