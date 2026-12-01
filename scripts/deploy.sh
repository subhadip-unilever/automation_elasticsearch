#!/usr/bin/env bash
# Deploys this repository on a server (QA, production) with one command, run as root. Safe to run again: each step only
# changes what isn't already in place, and a later run keeps the data unless asked to replace it.
#
#   First time:  git clone git@github.com:subhadip-unilever/automation_elasticsearch.git /opt/automation_elasticsearch
#                /opt/automation_elasticsearch/scripts/deploy.sh --remove-old --data-from http://10.234.240.62:9200
#   Afterwards:  /opt/automation_elasticsearch/scripts/deploy.sh
#
#   --remove-old       remove the Elasticsearch installed from the RPM: stopped, saved to /root, then uninstalled
#   --data-from URL    make the data a copy of that Elasticsearch (production is the source): export it, then replace
#                      every HAP index here with it. Set ES_USER as well if that Elasticsearch has a login.
#   --import           load the files in data/ again (this also happens by itself when botindex is empty)
#   --no-pull          deploy the code as it is here, without git pull
#   --yes              don't ask before removing or replacing anything
#
# Elasticsearch then answers on http://localhost:9200 and on the server's own IP, with the login from .env.
set -euo pipefail
ARGS=("$@")
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO"

REMOVE_OLD=0 DATA_FROM="" IMPORT=0 PULL=1 YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --remove-old) REMOVE_OLD=1 ;;
    --data-from) DATA_FROM=${2:?--data-from needs the address of an Elasticsearch}; shift ;;
    --import) IMPORT=1 ;;
    --no-pull) PULL=0 ;;
    --yes) YES=1 ;;
    -h | --help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)"; exit 2 ;;
  esac
  shift
done

mkdir -p deploy-logs
LOG="$REPO/deploy-logs/deploy-$(date +%Y%m%d-%H%M%S).log"
[ -n "${DEPLOY_PULLED:-}" ] || exec > >(tee -a "$LOG") 2>&1

step() { printf '\n== %s ==\n' "$*"; }
die() { printf '\nSTOPPED: %s\n' "$*"; exit 1; }
confirm() { [ "$YES" = 1 ] && return 0; read -rp "  $1 Type yes to go on: " a; [ "$a" = yes ] || die "not confirmed, nothing changed in this step"; }
systemd() { [ -d /run/systemd/system ]; }
DOCKER_RANGES='^(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.'

step "1/9 Code"
[ "$(id -u)" = 0 ] || die "run it as root"
command -v git >/dev/null || dnf -y -q install git
if [ "$PULL" = 1 ] && [ -z "${DEPLOY_PULLED:-}" ]; then
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "this copy has local changes (git status). Deploy only what is in GitHub."
  before=$(git rev-parse HEAD)
  git pull --ff-only -q
  if [ "$before" != "$(git rev-parse HEAD)" ]; then
    echo "  updated, so the new deploy script runs"
    DEPLOY_PULLED=1 exec "$REPO/scripts/deploy.sh" ${ARGS[@]+"${ARGS[@]}"}
  fi
fi
echo "  $(git log -1 --format='%h %s (%cd)' --date=short)"

step "2/9 Server check"
report="deploy-logs/check-$(date +%Y%m%d-%H%M%S).txt"
bash scripts/check-server.sh >"$report" 2>&1 || true
echo "  full report: $REPO/$report"
case "$(uname -m)" in x86_64 | aarch64) ;; *) die "Elasticsearch has no image for $(uname -m)" ;; esac
mem=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
[ "$mem" -ge 3800 ] || die "Elasticsearch needs 4 GB of memory; this server has $mem MB"
disk=$(df -Pm /var/lib | awk 'NR == 2 {print $4}')
[ "$disk" -ge 10240 ] || die "Docker needs 10 GB free under /var/lib; there are $disk MB"
if [ "$(sysctl -n vm.max_map_count)" -lt 262144 ]; then
  sysctl -qw vm.max_map_count=262144
  echo "vm.max_map_count=262144" >/etc/sysctl.d/99-elasticsearch.conf
  echo "  vm.max_map_count set to 262144 (kept after a restart)"
fi
echo "  OK: $(uname -m), $mem MB memory, $disk MB free, vm.max_map_count $(sysctl -n vm.max_map_count)"

step "3/9 Docker"
if ! command -v docker >/dev/null; then
  client=${SSH_CLIENT%% *}
  if [ ! -f /etc/docker/daemon.json ] && { [[ "${client:-}" =~ $DOCKER_RANGES ]] || ip -4 route | grep -qE "$DOCKER_RANGES"; }; then
    die "Docker's own networks (172.17-172.31, 192.168) could clash with this network (you connect from ${client:-?}).
Set default-address-pools in /etc/docker/daemon.json to a free range first, then run this again."
  fi
  echo "  installing Docker from download.docker.com"
  dnf -y -q install dnf-plugins-core
  dnf config-manager -q --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
  dnf -y -q install docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi
if systemd; then systemctl enable -q --now docker; fi
docker info >/dev/null 2>&1 || die "Docker isn't running (systemctl status docker)"
docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is missing (dnf install docker-compose-plugin)"
echo "  $(docker version --format 'Docker {{.Server.Version}}'), Compose $(docker compose version --short)"

step "4/9 The old Elasticsearch (RPM)"
if rpm -q elasticsearch >/dev/null 2>&1; then
  old=$(rpm -q elasticsearch)
  [ "$REMOVE_OLD" = 1 ] || die "$old is installed here. Run again with --remove-old to replace it (it is saved to /root first)."
  confirm "This stops and uninstalls $old. Its settings and data are saved to /root first."
  if systemd; then
    systemctl stop elasticsearch || true
    systemctl disable -q elasticsearch 2>/dev/null || true
  fi
  data=$(awk '/^[[:space:]]*path\.data:/ {print $2}' /etc/elasticsearch/elasticsearch.yml 2>/dev/null)
  data=${data:-/var/lib/elasticsearch}
  repos=$(grep -lE '^\[elasticsearch' /etc/yum.repos.d/*.repo 2>/dev/null || true)
  keep=$( (ls -d /etc/elasticsearch /etc/sysconfig/elasticsearch "$data" $repos 2>/dev/null || true) | sed 's#^/##')
  backup=/root/elasticsearch-rpm-backup-$(date +%Y%m%d-%H%M%S).tar.gz
  # shellcheck disable=SC2086 # one path a word
  tar czf "$backup" -C / $keep
  dnf -y -q remove elasticsearch
  rm -rf /etc/elasticsearch /etc/sysconfig/elasticsearch
  # the data folder can be a mount point: emptied, not removed
  [ -d "$data" ] && find "$data" -mindepth 1 -delete
  # shellcheck disable=SC2086
  [ -z "$repos" ] || rm -f $repos
  echo "  removed $old and its package repository; saved in $backup"
else
  echo "  none installed"
fi

step "5/9 Settings (.env)"
if [ ! -f .env ]; then
  {
    echo "# Written by scripts/deploy.sh on $(date). Not committed. The user is elastic."
    echo "ELASTIC_PASSWORD=$(openssl rand -hex 16)"
    echo "# listen on every address of this server: localhost and its own IP"
    echo "ES_BIND=0.0.0.0"
    echo "ES_PORT=${ES_PORT:-9200}"
    echo "ES_JAVA_OPTS=-Xms2g -Xmx2g"
  } >.env
  chmod 600 .env
  echo "  created .env with a new password for the user elastic (it is in $REPO/.env)"
else
  echo "  using the existing .env"
fi
# .env is KEY=value lines, read the way Compose reads them (not run as shell code)
envval() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" .env | tail -1 | sed -E "s/^\"(.*)\"\$/\\1/; s/^'(.*)'\$/\\1/"; }
ELASTIC_PASSWORD=$(envval ELASTIC_PASSWORD)
ES_PORT=$(envval ES_PORT)
ES_PORT=${ES_PORT:-9200}
[ -n "$ELASTIC_PASSWORD" ] || die "ELASTIC_PASSWORD is empty in .env"
if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${ES_PORT}\$" && [ -z "$(docker ps -q --filter name='^hap-es-prod$')" ]; then
  die "something else already listens on port $ES_PORT (ss -ltnp | grep $ES_PORT)"
fi

step "6/9 Image"
echo "  nothing to build: it runs Elastic's own image, the same one on every machine"
docker compose pull -q
command -v node >/dev/null || docker pull -q node:22-alpine >/dev/null
echo "  $(docker compose config --images)"

step "7/9 Start"
docker compose up -d --wait
scripts/node.sh scripts/setup.mjs

step "8/9 Data"
es() { printf 'user = "elastic:%s"\n' "$ELASTIC_PASSWORD" | curl -sS -K - "http://localhost:${ES_PORT}/$1"; }
bots=$(es botindex/_count | grep -o '"count":[0-9]*' | cut -d: -f2 || true)
if [ -n "$DATA_FROM" ]; then
  rm -rf export
  out=$(ES_URL="$DATA_FROM" bash scripts/export.sh 2>&1) || { echo "$out" | sed 's/^/  /'; die "the export from $DATA_FROM failed; the data here is unchanged"; }
  echo "$out" | sed 's/^/  /'
  ! grep -qE "MISMATCH|couldn't read" <<<"$out" || die "the export from $DATA_FROM is incomplete; the data here is unchanged"
  confirm "This replaces every HAP index here (botindex has ${bots:-0} documents) with the copy from $DATA_FROM."
  scripts/node.sh scripts/setup.mjs --reset >/dev/null
  rm -f data/*.json data/*.ndjson
  mv export/*.json data/
  rmdir export
  scripts/node.sh scripts/import.mjs
elif [ "$IMPORT" = 1 ] || [ "${bots:-0}" = 0 ]; then
  if ls data/*.json data/*.ndjson >/dev/null 2>&1; then
    scripts/node.sh scripts/import.mjs
  else
    echo "  no data yet: run again with --data-from (production's address), or put exported files in data/ and use --import"
  fi
else
  echo "  kept: botindex has $bots documents (--data-from or --import replaces them)"
fi

step "9/9 Check"
scripts/node.sh scripts/status.mjs
ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
for host in localhost ${ip:-}; do
  code=$(printf 'user = "elastic:%s"\n' "$ELASTIC_PASSWORD" | curl -s -K - -o /dev/null -w '%{http_code}' "http://$host:$ES_PORT/_cluster/health" || true)
  [ "$code" = 200 ] || die "http://$host:$ES_PORT doesn't answer (HTTP $code)"
  echo "  OK  http://$host:$ES_PORT answers with the login"
done
code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$ES_PORT/" || true)
[ "$code" = 401 ] || die "http://localhost:$ES_PORT answered $code without the login; it must refuse (401)"
echo "  OK  without the login it refuses (401)"
echo
echo "Deployed. The backend uses: ELASTIC_URL=http://${ip:-<this server>}:$ES_PORT  ELASTIC_USERNAME=elastic  ELASTIC_PASSWORD=<from $REPO/.env>"
echo "Log: $LOG"
