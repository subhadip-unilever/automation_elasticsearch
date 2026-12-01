// The local Elasticsearch: its address, its login (user elastic, ELASTIC_PASSWORD from .env), and a request helper.
// No dependencies: Node 18+ has fetch.
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";

export const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

// .env as KEY=value lines; the shell's own variables win
function readEnv() {
  const file = path.join(ROOT, ".env");
  if (!existsSync(file)) return {};
  return Object.fromEntries(
    readFileSync(file, "utf8")
      .split(/\r?\n/)
      .map((l) => l.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/i))
      .filter(Boolean)
      .map(([, k, v]) => [k, v.replace(/^(['"])(.*)\1$/, "$2")]),
  );
}
const env = { ...readEnv(), ...process.env };
// a server listening on its own IP (ES_BIND) isn't reachable on localhost
const HOST = !env.ES_BIND || env.ES_BIND === "0.0.0.0" ? "localhost" : env.ES_BIND;
export const URL_BASE = `http://${HOST}:${env.ES_PORT || 9200}`;
const AUTH = env.ELASTIC_PASSWORD
  ? { Authorization: `Basic ${Buffer.from(`elastic:${env.ELASTIC_PASSWORD}`).toString("base64")}` }
  : {};

// One request → { status, body } (body parsed when it is JSON). Throws only when Elasticsearch can't be reached.
export async function es(method, route, body, contentType = "application/json") {
  const res = await fetch(`${URL_BASE}/${route.replace(/^\//, "")}`, {
    method,
    headers: { ...AUTH, ...(body !== undefined && { "Content-Type": contentType }) },
    body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
  const text = await res.text();
  let parsed = text;
  try {
    parsed = text ? JSON.parse(text) : null;
  } catch {
    // not JSON (a _cat table): kept as text
  }
  return { status: res.status, body: parsed };
}

// Waits until Elasticsearch answers (it takes about 30 seconds after the container starts).
export async function waitUntilUp(seconds = 120) {
  for (let i = 0; i < seconds; i += 2) {
    try {
      const { status } = await es("GET", "/");
      if (status === 200) return;
      if (status === 401) {
        console.error(`Elasticsearch at ${URL_BASE} refused the login. Check ELASTIC_PASSWORD in .env (and that ES_PORT points at this copy).`);
        process.exit(1);
      }
    } catch {
      // not up yet
    }
    await new Promise((r) => setTimeout(r, 2000));
  }
  console.error(`Elasticsearch didn't answer at ${URL_BASE}. Is it running? Try: docker compose up -d`);
  process.exit(1);
}

export async function printIndexes() {
  const { body } = await es("GET", "_cat/indices?v&s=index&h=health,status,index,docs.count,store.size&expand_wildcards=open");
  console.log(
    String(body)
      .trim()
      .split("\n")
      .filter((l) => !/\s\.\S/.test(l)) // Elasticsearch's own indexes (names starting with a dot) left out
      .join("\n"),
  );
}
