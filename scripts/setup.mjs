// Creates HAP's indexes from indexes/*.json (QA's settings and mappings). An index that already exists is left alone, with
// its data. --reset deletes every index listed there first and creates it again, empty.
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { ROOT, es, printIndexes, waitUntilUp } from "./es.mjs";

const reset = process.argv.includes("--reset");
await waitUntilUp();

const dir = path.join(ROOT, "indexes");
let failed = 0;
for (const file of readdirSync(dir).filter((f) => f.endsWith(".json")).sort()) {
  const name = path.basename(file, ".json");
  const definition = JSON.parse(readFileSync(path.join(dir, file), "utf8"));
  const exists = (await es("HEAD", name)).status === 200;
  if (exists && !reset) {
    console.log(`${name}: already there, left as it is`);
    continue;
  }
  if (exists) await es("DELETE", name);
  const { status, body } = await es("PUT", name, definition);
  if (status === 200) console.log(`${name}: ${exists ? "deleted and created again" : "created"}`);
  else {
    failed++;
    console.error(`${name}: FAILED (${status})`, JSON.stringify(body?.error ?? body));
  }
}
console.log();
await printIndexes();
process.exit(failed ? 1 : 0);
