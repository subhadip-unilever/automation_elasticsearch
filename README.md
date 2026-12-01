# HAP Elasticsearch, production copy for local development

A local Elasticsearch set up the same way as HAP's production server, with the same indexes. Production runs on a closed network, so this lets you run the HAP backend (`automation_backend`) against production-shaped data on your own machine.

It matches production in these ways:

- Elasticsearch 7.16.2, one node.
- Security off: no login, as on production.
- Plain HTTP.
- HAP's 9 indexes (`api`, `botindex`, `casa`, `cez`, `contact_us`, `doctwinindex`, `framework`, `twinindexdoc`, `twinindextwindoc`), with production's exact settings and mappings. The definitions are in `indexes/`.

It differs from production on purpose:

- It uses port 9200, as production does. The QA copy (the `elastic_search` repository) uses 9200 too, so run one at a time: `npm stop` in one before `npm start` in the other.
- No replica copies, because one node can't hold them. The indexes are green; production asks for one replica on one node, so its indexes are yellow.
- Machine learning is off. HAP doesn't use it, and Elasticsearch 7.x can't run it on Apple Silicon.
- 1 GB of memory instead of production's 2 GB. Set `ES_JAVA_OPTS=-Xms2g -Xmx2g` in `.env` to match.
- It only listens on `127.0.0.1`, so nothing else on the network can reach it.
- Two production indexes are left out: `ilm-history-3-000009` is Elasticsearch's own housekeeping, and `kibana_sample_data_ecommerce` is Kibana's demo data.

Production's `elasticsearch.yml` also sets `path.repo` (a snapshot folder) and `node.max_local_storage_nodes`. Neither is needed here.

## What you need

- Docker Desktop (or Docker Engine with Compose v2), with at least 4 GB of memory for Docker.
- Node.js 18 or later, for the scripts. They have no dependencies, so there is no `npm install`.

## Start it

```bash
npm start           # starts Elasticsearch, waits until it is healthy, creates the indexes
npm run status      # version, health, and each index with its document count
```

No `.env` is needed. Copy `.env.example` to `.env` only to change the port or the memory. The container restarts with Docker.

## Connect the HAP backend

In `automation_backend/.env` (not committed):

```
ELASTIC_URL=http://localhost:9200
```

Restart the backend. To switch to the QA copy, stop this one, start that one, and use its URL (with its login) instead.

In the frontend (`Bot_Store`), leave `ELASTIC_API_BASE_URL` out of `.env.local`. When it is set, the bot list and searches go to that backend instead of your local one.

## Commands

| Command | What it does |
|---|---|
| `npm start` | Starts Elasticsearch and creates any index that is missing. Existing indexes, and their data, are left alone. |
| `npm run status` | Shows the version, the cluster health and every index with its document count and size. |
| `npm run import` | Loads every file in `data/`. |
| `npm run reset` | Deletes HAP's indexes and creates them again, empty. |
| `npm stop` | Stops the container. The data stays. |
| `npm run logs` | Follows Elasticsearch's log. |
| `docker compose down -v` | Removes the container and all the data. |

## Getting production's data

Production holds about 5,500 HAP documents (botindex is the largest at about 5,000), so a full copy takes a minute or two. The data includes people's names and e-mail addresses: `data/` is in `.gitignore`, and it must never be committed.

1. Copy `scripts/export-from-prod.sh` to the production Elasticsearch server.
2. Run it there. It reads only, needs only `curl`, and writes one file per index into `prod-export/`. Each line compares production's count with the file:

   ```bash
   bash export-from-prod.sh                  # all of HAP's indexes
   bash export-from-prod.sh botindex cez     # only the ones named
   ```

3. Copy the files from `prod-export/` into `data/` here, then run `npm run import` and `npm run status`.
4. Delete `prod-export/` on the server.

The export leaves out `api` unless you name it. Its documents hold usernames and passwords, and the HAP backend doesn't use that index.

Importing the same files again replaces the documents instead of adding copies, because every document keeps its production id.

## How the data is stored

Everything Elasticsearch keeps lives in the Docker volume `hap-es-prod-data`, mounted in the container at `/usr/share/elasticsearch/data`. Stopping, removing or recreating the container keeps it; only `docker compose down -v` or `docker volume rm hap-es-prod-data` deletes it. On a Mac the volume sits inside Docker Desktop's virtual disk, not in this folder.

Each index is one shard, a Lucene index on disk. For every document Elasticsearch stores the original JSON (`_source`, which searches return), its id, and the search structures the mapping in `indexes/<index>.json` describes. A `text` field is split into words for full-text search; its `keyword` copy (`<field>.keyword`) keeps the whole value, up to 256 characters, for exact matches, sorting and filters.

`botindex` defines an analyzer, `my_normalizer`, that lowercases the whole value as one token. QA's `botindex` has a different one; this copy follows production.

## Keeping the indexes in step with production

On the production server:

```bash
curl -s "http://localhost:9200/<index>?pretty" > <index>.json
```

Update `indexes/<index>.json` from it. Keep `settings.index` down to `number_of_shards`, `number_of_replicas` set to `"0"`, and `analysis` if it has one. Then run `npm run reset` and import the data again.

## Troubleshooting

- `npm start` keeps waiting or reports "unhealthy": give Docker more memory, then check `npm run logs`.
- Port 9200 is in use: the QA copy is probably running (`npm stop` in `elastic_search`), or set `ES_PORT=9201` in `.env` and use that port in `ELASTIC_URL`.
- A script says Elasticsearch "asks for a login": `ES_PORT` points at the QA copy, which needs a password.
- On Linux, if the log says `vm.max_map_count [65530] is too low`, run `sudo sysctl -w vm.max_map_count=262144`.
