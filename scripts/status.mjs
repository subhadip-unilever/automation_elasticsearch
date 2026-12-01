// Whether the local Elasticsearch is up, its version, and each index with its document count and size.
import { es, printIndexes, waitUntilUp } from "./es.mjs";

await waitUntilUp(10);
const { body: info } = await es("GET", "/");
const { body: health } = await es("GET", "_cluster/health");
console.log(`Elasticsearch ${info.version.number}, cluster ${health.status}\n`);
await printIndexes();
