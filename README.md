# HAP Elasticsearch, production copy for local development

A local Elasticsearch with the same indexes and settings as HAP's production server. Production runs on a closed network, so this lets you run the HAP backend (`automation_backend`) against production-shaped data on your own machine.

It matches production in these ways:

- One node.
- Plain HTTP.
- HAP's 9 indexes (`api`, `botindex`, `casa`, `cez`, `contact_us`, `doctwinindex`, `framework`, `twinindexdoc`, `twinindextwindoc`), with production's exact settings and mappings. The definitions are in `indexes/`.

It differs from production on purpose:

- It has a login: the user `elastic`, with the password you set in `.env`. Production has no login.
- It runs Elasticsearch 9.5.7. Production still runs 7.16.2. The backend works with both, because its Elasticsearch calls don't pass a document type (`type: "_doc"`), which 9.x rejects. Search results can come back in a slightly different order when two results score almost the same, and responses no longer include `_type`.
- It uses port 9200, as production does. The QA copy (the `elastic_search` repository) uses 9200 too, so run one at a time: `npm stop` in one before `npm start` in the other.
- No replica copies, because one node can't hold them. The indexes are green; production asks for one replica on one node, so its indexes are yellow.
- Machine learning is off. HAP doesn't use it.
- 1 GB of memory instead of production's 2 GB. Set `ES_JAVA_OPTS=-Xms2g -Xmx2g` in `.env` to match.
- On a developer's machine it only listens on `127.0.0.1`, so nothing else on the network can reach it. A server sets its own IP instead (see "Running it on a server").
- Two production indexes are left out: `ilm-history-3-000009` is Elasticsearch's own housekeeping, and `kibana_sample_data_ecommerce` is Kibana's demo data.

Production's `elasticsearch.yml` also sets `path.repo` (a snapshot folder) and `node.max_local_storage_nodes`. Neither is needed here.

## What you need

- Docker Desktop (or Docker Engine with Compose v2), with at least 4 GB of memory for Docker.
- Node.js 18 or later, for the scripts. They have no dependencies, so there is no `npm install`.

## Start it

```bash
cp .env.example .env   # then set ELASTIC_PASSWORD in .env (letters and digits)
npm start              # starts Elasticsearch, waits until it is healthy, creates the indexes
npm run status         # version, health, and each index with its document count
```

`npm start` stops with "Set ELASTIC_PASSWORD in .env" until the password is set. `.env` is not committed, so each developer chooses their own. The scripts read the password from `.env`, and the container restarts with Docker.

To call Elasticsearch yourself, log in as `elastic`: `curl -u elastic localhost:9200/botindex/_count` asks for the password.

The password is set when the volume is first created. Changing it in `.env` later doesn't change it in Elasticsearch, so set the new one inside Elasticsearch first: `docker exec -it hap-es-prod bin/elasticsearch-reset-password -u elastic -i`.

## Connect the HAP backend

In `automation_backend/.env` (not committed), with the same password as this repository's `.env`:

```
ELASTIC_URL=http://localhost:9200
ELASTIC_USERNAME=elastic
ELASTIC_PASSWORD=<the password>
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

1. Copy `scripts/export.sh` to the production Elasticsearch server.
2. Run it there. It reads only, needs only `curl`, and writes one file per index into `export/`. Each line compares Elasticsearch's count with the file:

   ```bash
   bash export.sh                                  # all of HAP's indexes
   bash export.sh botindex cez                     # only the ones named
   ES_URL=http://<ip>:9200 ES_USER=<user> bash export.sh   # an Elasticsearch with a login: it asks for the password
   ```

3. Copy the files from `export/` into `data/` here, then run `npm run import` and `npm run status`.
4. Delete `export/` on the server.

The export leaves out `api` unless you name it. Its documents hold usernames and passwords, and the HAP backend doesn't use that index.

Importing the same files again replaces the documents instead of adding copies, because every document keeps its production id.

## How the data is stored

Everything Elasticsearch keeps lives in the Docker volume `hap-es-prod-9-data`, mounted in the container at `/usr/share/elasticsearch/data`. Stopping, removing or recreating the container keeps it; only `docker compose down -v` or `docker volume rm hap-es-prod-9-data` deletes it. On a Mac the volume sits inside Docker Desktop's virtual disk, not in this folder.

Each index is one shard, a Lucene index on disk. For every document Elasticsearch stores the original JSON (`_source`, which searches return), its id, and the search structures the mapping in `indexes/<index>.json` describes. A `text` field is split into words for full-text search; its `keyword` copy (`<field>.keyword`) keeps the whole value, up to 256 characters, for exact matches, sorting and filters.

`botindex` defines an analyzer, `my_normalizer`, that lowercases the whole value as one token. QA's `botindex` has a different one; this copy follows production.

## Running it on a server (QA, production)

The same repository runs on the servers, so every machine has the same Elasticsearch version, settings and indexes. Production's data and index definitions are the source: a server's data is a copy of production. Only each machine's `.env` differs.

There is no CI/CD. As with Bot_Store and the backend, a developer runs one command on the VM, as root, from the git clone, and it does everything below. Any step that fails stops the deploy and says why.

```bash
cd /opt/automation_elasticsearch
./deploy/deploy.sh qa                 # or: ./deploy/deploy.sh prod   (asks you to type "prod" first)
./deploy/deploy.sh qa --status        # what is running now
./deploy/deploy.sh qa --dry-run       # check the server and say what a deploy would do; change nothing
```

Options:
- `--remove-old`: replace an Elasticsearch installed from the RPM.
- `--data-from <address>`: make the data a copy of that Elasticsearch.
- `--import`: load `data/` again.
- `--yes`: no questions.

### What it does, in order

| # | Step | If it fails |
|---|---|---|
| 1 | Fetches `main` and fast-forwards the clone. It refuses if the clone has local changes; after an update, the new deploy script runs. | nothing changed |
| 2 | Checks the server: CPU, memory, disk and `vm.max_map_count`, which it sets if needed. The full report from `scripts/check-server.sh` goes to `deploy-logs/`. | nothing changed |
| 3 | With `--data-from`, exports every HAP index from that Elasticsearch into `export/`, before anything else changes. A server's own old Elasticsearch can therefore be the source. | nothing changed |
| 4 | Installs Docker and Compose from download.docker.com if they're missing. It stops first if Docker's own networks could clash with the server's. | nothing changed |
| 5 | With `--remove-old`, stops the RPM Elasticsearch, saves its settings, data and package repository to `/root/elasticsearch-rpm-backup-<date>.tar.gz`, uninstalls it and empties its data folder. Without the option, it stops if one is installed. | the backup is in `/root` |
| 6 | On the first run, creates `.env`: a new password for `elastic`, `ES_BIND=0.0.0.0` (localhost and the server's IP) and 2 GB of memory. | |
| 7 | Pulls the image. There is nothing to build: every machine runs Elastic's own image. | |
| 8 | Starts Elasticsearch and creates any missing index. | |
| 9 | With `--data-from`, replaces every HAP index with the export. Otherwise it loads `data/` only when `botindex` is empty, and keeps the data. | |
| 10 | Checks that it answers on `localhost:9200` and on the server's IP with the login, and refuses requests without it. | |

It asks before removing or replacing anything, and production asks you to type `prod`. Only one deploy runs at a time. Everything it prints is saved in `deploy-logs/deploy-<env>-<time>.log`.

### First deployment (QA, `bnlweafqlil0010`)

1. Give the server read access to this repository with a deploy key. On the server, run `ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""`, then add `~/.ssh/id_ed25519.pub` under the GitHub repository's Settings → Deploy keys, read only.
2. Clone it, look at what would happen, then deploy. Production (10.234.240.62) has no login:

   ```bash
   git clone git@github.com:subhadip-unilever/automation_elasticsearch.git /opt/automation_elasticsearch
   cd /opt/automation_elasticsearch
   ./deploy/deploy.sh qa --dry-run --remove-old --data-from http://10.234.240.62:9200
   ./deploy/deploy.sh qa --remove-old --data-from http://10.234.240.62:9200
   ```

3. On the backend VM, set `ELASTIC_URL=http://10.234.248.53:9200`, `ELASTIC_USERNAME=elastic` and the `ELASTIC_PASSWORD` from the server's `/opt/automation_elasticsearch/.env`, then restart the backend.

### Later deployments

```bash
./deploy/deploy.sh qa                                            # new code; data kept
./deploy/deploy.sh qa --data-from http://10.234.240.62:9200      # also a fresh copy of production
```

If the server can't reach production, export there with `scripts/export.sh`, copy the files into `data/` on the server, and run `./deploy/deploy.sh qa --import`.

### Going back to the old QA Elasticsearch

```bash
cd /opt/automation_elasticsearch && docker compose down
tar xzf /root/elasticsearch-rpm-backup-*.tar.gz -C /     # settings, data, package repository
dnf -y install elasticsearch-8.19.26 && systemctl enable --now elasticsearch
```

## Upgrading from the 7.16.2 copy

Earlier versions of this repository ran 7.16.2 with the volume `hap-es-prod-data`. Elasticsearch 9.x can't open data written by 7.x, so 9.5.7 starts with a new, empty volume and you import the data again:

1. Pull the latest version of this repository.
2. Run `npm start`. Compose replaces the container with 9.5.7 and creates the indexes in the new volume.
3. Run `npm run import`. It uses the same files in `data/`, so you don't need a new export.
4. Run `npm run status`. It should say `Elasticsearch 9.5.7` and show the same document counts as before.
5. Update `automation_backend` to a version without `type: "_doc"` in its Elasticsearch calls, then restart the backend.
6. Copy `.env.example` to `.env`, set `ELASTIC_PASSWORD`, and run `npm start` again. The data stays and the login is on. Put the same login in `automation_backend/.env` (see "Connect the HAP backend") and restart the backend.
7. When everything works, delete the old volume: `docker volume rm hap-es-prod-data`. Until then, you can go back by checking out the 7.16.2 version of `docker-compose.yml` and running `npm start`.

## Keeping the indexes in step with production

On the production server:

```bash
curl -s "http://localhost:9200/<index>?pretty" > <index>.json
```

Update `indexes/<index>.json` from it. Keep `settings.index` down to `number_of_shards`, `number_of_replicas` set to `"0"`, and `analysis` if it has one. Then run `npm run reset` and import the data again.

## Troubleshooting

- `npm start` keeps waiting or reports "unhealthy": give Docker more memory, then check `npm run logs`.
- Port 9200 is in use: the QA copy is probably running (`npm stop` in `elastic_search`), or set `ES_PORT=9201` in `.env` and use that port in `ELASTIC_URL`.
- A script says Elasticsearch "refused the login", or the backend gets `401 security_exception`: the password in `.env` (or `automation_backend/.env`) isn't the one Elasticsearch has. See the reset command under "Start it".
- On Linux, if the log says `vm.max_map_count [65530] is too low`, run `sudo sysctl -w vm.max_map_count=262144`.
