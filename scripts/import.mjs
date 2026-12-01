// Loads documents into the local Elasticsearch, by default every file in data/ (or the files named: npm run import -- a.json b.ndjson).
// A file is either a search reply exported from QA (scripts/export-from-qa.sh: { "hits": { "hits": [...] } }) or bulk NDJSON.
// Each document keeps its index and id, so importing the same file again replaces the documents instead of adding copies.
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { ROOT, es, printIndexes, waitUntilUp } from "./es.mjs";

const CHUNK = 500;
const named = process.argv.slice(2);
const files = named.length
  ? named
  : readdirSync(path.join(ROOT, "data"))
      .filter((f) => /\.(json|ndjson)$/.test(f))
      .sort()
      .map((f) => path.join(ROOT, "data", f));
if (!files.length) {
  console.error("Nothing to import: put the files exported from QA in data/ (see README.md).");
  process.exit(1);
}

await waitUntilUp();
let failed = 0;
for (const file of files) {
  const text = readFileSync(file, "utf8");
  let lines;
  if (file.endsWith(".ndjson")) lines = text.split(/\r?\n/).filter(Boolean);
  else {
    const hits = JSON.parse(text)?.hits?.hits;
    if (!Array.isArray(hits)) {
      console.error(`${path.basename(file)}: not a search reply ({ "hits": { "hits": [...] } }), skipped`);
      failed++;
      continue;
    }
    lines = hits.flatMap((h) => [JSON.stringify({ index: { _index: h._index, _id: h._id } }), JSON.stringify(h._source)]);
  }
  let docs = 0;
  let errors = 0;
  for (let i = 0; i < lines.length; i += CHUNK * 2) {
    const chunk = `${lines.slice(i, i + CHUNK * 2).join("\n")}\n`;
    const { status, body } = await es("POST", "_bulk?refresh=wait_for", chunk, "application/x-ndjson");
    if (status !== 200) {
      console.error(`${path.basename(file)}: bulk request failed (${status})`, JSON.stringify(body?.error ?? body));
      errors++;
      break;
    }
    docs += body.items.length;
    const bad = body.items.filter((it) => Object.values(it)[0].error);
    errors += bad.length;
    for (const it of bad.slice(0, 3)) console.error("  ", JSON.stringify(Object.values(it)[0].error));
  }
  console.log(`${path.basename(file)}: ${docs - errors} documents loaded${errors ? `, ${errors} failed` : ""}`);
  if (errors) failed++;
}
console.log();
await printIndexes();
process.exit(failed ? 1 : 0);
