#!/usr/bin/env bash
#
# Deploys this Elasticsearch on a server: latest main -> check -> copy the data -> Docker -> old Elasticsearch -> settings ->
# image -> start -> load the data -> check. There is no CI/CD: run it by hand on the VM, as root, from the git clone.
#
#   ./deploy/deploy.sh qa                 deploy on QA (bnlweafqlil0010)
#   ./deploy/deploy.sh prod               deploy on production (asks you to type "prod")
#   ./deploy/deploy.sh qa --status        what is running now
#   ./deploy/deploy.sh qa --dry-run       check the server and say what a deploy would do; change nothing
#
#   --remove-old       remove the Elasticsearch installed from the RPM: saved to /root first, then uninstalled
#   --data-from URL    make the data a copy of that Elasticsearch (for QA: production, http://10.234.240.62:9200). It is
#                      exported before anything changes, then every HAP index is replaced with it. ES_USER if it needs a login.
#   --import           load the files in data/ again (this also happens by itself when botindex is empty)
#   --yes              don't ask before removing or replacing anything, nor to type "prod"
#
# Elasticsearch then answers on http://localhost:9200 and on the server's own IP, with the login from .env.
# Exit codes: 0 deployed (or status / dry run done)  1 stopped: the message says why  4 wrong use of the command
# Everything is inside functions and the last line runs them: bash has read the whole file before it starts, so the git
# update below (which can replace this very file) can't confuse a run in progress.

usage() { sed -n '3,17p' "$0"; exit 4; }
step() { printf '\n== %s ==\n' "$*"; }
say() { printf '  %s\n' "$*"; }
would() { printf '  would: %s\n' "$*"; }
die() { printf '\nSTOPPED: %s\n' "$*"; exit 1; }
confirm() { [ "$YES" = 1 ] && return 0; read -rp "  $1 Type yes to go on: " a; [ "$a" = yes ] || die "not confirmed, nothing changed in this step"; }
systemd() { [ -d /run/systemd/system ]; }
dry() { [ "$DRY" = 1 ]; }
DOCKER_RANGES='^(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.'

# .env is KEY=value lines, read the way Compose reads them (not run as shell code)
envval() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" .env 2>/dev/null | tail -1 | sed -E "s/^\"(.*)\"\$/\\1/; s/^'(.*)'\$/\\1/"; }
# a request to this Elasticsearch with its login; the login goes to curl on its standard input, never on its command line
es() { printf 'user = "elastic:%s"\n' "$(envval ELASTIC_PASSWORD)" | curl -s -K - --connect-timeout 5 "$@"; }
port() { local p; p=$(envval ES_PORT); echo "${p:-9200}"; }
server_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}'; }
running() { [ -n "$(docker ps -q --filter name='^hap-es-prod$' 2>/dev/null)" ]; }

status() {
  step "Status ($ENV)"
  say "code: $(git log -1 --format='%h %s (%cd)' --date=short)"
  [ -f .env ] || { say "not deployed here yet (no .env)"; return 0; }
  command -v docker >/dev/null || { say "Docker isn't installed: not deployed here yet"; return 0; }
  say "container: $(docker ps -a --filter name='^hap-es-prod$' --format '{{.Image}}  {{.Status}}')"
  running || return 0
  local host
  for host in localhost $(server_ip); do
    say "http://$host:$(port): $(es -o /dev/null -w 'HTTP %{http_code}' "http://$host:$(port)/_cluster/health")"
  done
  scripts/node.sh scripts/status.mjs
}

update_code() {
  step "1/10 Code"
  if ! command -v git >/dev/null; then
    if dry; then would "install git"; return; fi
    dnf -y -q install git
  fi
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "this copy has local changes (git status). Deploy only what is in GitHub."
  git fetch -q
  local behind
  behind=$(git rev-list --count 'HEAD..@{u}')
  if [ "$behind" -gt 0 ]; then
    if dry; then
      would "update $behind commit(s), to $(git log -1 --format='%h %s' '@{u}')"
    elif [ -z "${DEPLOY_PULLED:-}" ]; then
      git merge -q --ff-only '@{u}' || die "this copy has diverged from GitHub (git status)"
      say "updated, so the new deploy script runs"
      DEPLOY_PULLED=1 DEPLOY_LOG="$LOG" exec "$REPO/deploy/deploy.sh" "${ARGS[@]}"
    fi
  fi
  say "$(git log -1 --format='%h %s (%cd)' --date=short)"
}

check() {
  step "2/10 Server check"
  local report mem disk
  report="deploy-logs/check-$ENV-$(date +%Y%m%d-%H%M%S).txt"
  bash scripts/check-server.sh >"$report" 2>&1 || true
  say "full report: $REPO/$report"
  case "$(uname -m)" in x86_64 | aarch64) ;; *) die "Elasticsearch has no image for $(uname -m)" ;; esac
  mem=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
  [ "$mem" -ge 3800 ] || die "Elasticsearch needs 4 GB of memory; this server has $mem MB"
  disk=$(df -Pm /var/lib | awk 'NR == 2 {print $4}')
  [ "$disk" -ge 10240 ] || die "Docker needs 10 GB free under /var/lib; there are $disk MB"
  if [ "$(sysctl -n vm.max_map_count)" -lt 262144 ]; then
    if dry; then
      would "set vm.max_map_count to 262144"
    else
      sysctl -qw vm.max_map_count=262144
      echo "vm.max_map_count=262144" >/etc/sysctl.d/99-elasticsearch.conf
      say "vm.max_map_count set to 262144 (kept after a restart)"
    fi
  fi
  say "OK: $(uname -m), $mem MB memory, $disk MB free, vm.max_map_count $(sysctl -n vm.max_map_count)"
}

# Before anything changes: where the old Elasticsearch is itself the source, the copy must exist before it is removed.
export_data() {
  step "3/10 Copy the data"
  if [ -z "$DATA_FROM" ]; then say "nothing to copy (no --data-from)"; return; fi
  if dry; then
    curl -s -o /dev/null --connect-timeout 10 "$DATA_FROM/" || die "can't reach $DATA_FROM from this server"
    would "export every HAP index from $DATA_FROM"
    return
  fi
  rm -rf export
  local out
  out=$(ES_URL="$DATA_FROM" bash scripts/export.sh 2>&1) || { echo "$out" | sed 's/^/  /'; die "the export from $DATA_FROM failed; nothing has changed"; }
  echo "$out" | sed 's/^/  /'
  ! grep -qE "MISMATCH|couldn't read" <<<"$out" || die "the export from $DATA_FROM is incomplete; nothing has changed"
}

docker_ready() {
  step "4/10 Docker"
  if ! command -v docker >/dev/null; then
    local client=${SSH_CLIENT:-}; client=${client%% *}
    if [ ! -f /etc/docker/daemon.json ] && { [[ "${client:-}" =~ $DOCKER_RANGES ]] || ip -4 route | grep -qE "$DOCKER_RANGES"; }; then
      die "Docker's own networks (172.17-172.31, 192.168) could clash with this network (you connect from ${client:-?}).
Set default-address-pools in /etc/docker/daemon.json to a free range first, then run this again."
    fi
    if dry; then would "install Docker and Compose from download.docker.com"; return; fi
    say "installing Docker from download.docker.com"
    dnf -y -q install dnf-plugins-core
    dnf config-manager -q --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
    dnf -y -q install docker-ce docker-ce-cli containerd.io docker-compose-plugin
  fi
  if dry; then
    if docker info >/dev/null 2>&1; then say "Docker is running"; else would "start Docker"; fi
    return
  fi
  if systemd; then systemctl enable -q --now docker; fi
  docker info >/dev/null 2>&1 || die "Docker isn't running (systemctl status docker)"
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is missing (dnf install docker-compose-plugin)"
  say "$(docker version --format 'Docker {{.Server.Version}}'), Compose $(docker compose version --short)"
}

remove_old() {
  step "5/10 The old Elasticsearch (RPM)"
  if ! rpm -q elasticsearch >/dev/null 2>&1; then say "none installed"; return; fi
  local old data repos keep backup
  old=$(rpm -q elasticsearch)
  [ "$REMOVE_OLD" = 1 ] || die "$old is installed here. Run again with --remove-old to replace it (it is saved to /root first)."
  if dry; then would "stop, save to /root and uninstall $old"; return; fi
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
  if [ -d "$data" ]; then find "$data" -mindepth 1 -delete; fi
  # shellcheck disable=SC2086
  if [ -n "$repos" ]; then rm -f $repos; fi
  say "removed $old and its package repository; saved in $backup"
}

settings() {
  step "6/10 Settings (.env)"
  if [ ! -f .env ]; then
    if dry; then
      would "create .env: a new password for elastic, listening on localhost and this server's IP, 2 GB of memory"
    else
      {
        echo "# Written by deploy/deploy.sh ($ENV) on $(date). Not committed. The user is elastic."
        echo "ELASTIC_PASSWORD=$(openssl rand -hex 16)"
        echo "# listen on every address of this server: localhost and its own IP"
        echo "ES_BIND=0.0.0.0"
        echo "ES_PORT=${ES_PORT:-9200}"
        echo "ES_JAVA_OPTS=-Xms2g -Xmx2g"
      } >.env
      chmod 600 .env
      say "created .env with a new password for the user elastic (it is in $REPO/.env)"
    fi
  else
    say "using the existing .env"
    [ -n "$(envval ELASTIC_PASSWORD)" ] || die "ELASTIC_PASSWORD is empty in .env"
  fi
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$(port)\$" && ! running; then
    if dry; then
      say "port $(port) is in use now; a deploy needs it free (step 5 frees it when that is the old Elasticsearch)"
    else
      die "something else already listens on port $(port) (ss -ltnp | grep $(port))"
    fi
  fi
}

image() {
  step "7/10 Image"
  say "nothing to build: it runs Elastic's own image, the same one on every machine"
  if dry; then would "pull docker.elastic.co/elasticsearch/elasticsearch (the version in docker-compose.yml)"; return; fi
  docker compose pull -q
  command -v node >/dev/null || docker pull -q node:22-alpine >/dev/null
  say "$(docker compose config --images)"
}

start() {
  step "8/10 Start"
  if dry; then would "start Elasticsearch (docker compose up) and create any missing index"; return; fi
  docker compose up -d --wait
  scripts/node.sh scripts/setup.mjs
}

load_data() {
  step "9/10 Load the data"
  if dry; then
    if [ -n "$DATA_FROM" ]; then would "replace every HAP index with the copy from $DATA_FROM"; else say "data is kept (or loaded from data/ when botindex is empty)"; fi
    return
  fi
  local bots
  bots=$(es "http://localhost:$(port)/botindex/_count" | grep -o '"count":[0-9]*' | cut -d: -f2 || true)
  if [ -n "$DATA_FROM" ]; then
    confirm "This replaces every HAP index here (botindex has ${bots:-0} documents) with the copy from $DATA_FROM."
    scripts/node.sh scripts/setup.mjs --reset >/dev/null
    rm -f data/*.json data/*.ndjson
    mv export/*.json data/
    rmdir export
    scripts/node.sh scripts/import.mjs
  elif [ "$IMPORT" = 1 ] || [ "${bots:-0}" = 0 ]; then
    if compgen -G "data/*.json" >/dev/null || compgen -G "data/*.ndjson" >/dev/null; then # (ls with both patterns fails when only one kind exists)
      scripts/node.sh scripts/import.mjs
    else
      say "no data yet: run again with --data-from (production's address), or put exported files in data/ and use --import"
    fi
  else
    say "kept: botindex has $bots documents (--data-from or --import replaces them)"
  fi
}

verify() {
  step "10/10 Check"
  if dry; then would "check http://localhost:$(port) and http://$(server_ip):$(port) with the login, and 401 without it"; return; fi
  scripts/node.sh scripts/status.mjs
  local host code
  for host in localhost $(server_ip); do
    code=$(es -o /dev/null -w '%{http_code}' "http://$host:$(port)/_cluster/health" || true)
    [ "$code" = 200 ] || die "http://$host:$(port) doesn't answer (HTTP $code)"
    say "OK  http://$host:$(port) answers with the login"
  done
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:$(port)/" || true)
  [ "$code" = 401 ] || die "http://localhost:$(port) answered $code without the login; it must refuse (401)"
  say "OK  without the login it refuses (401)"
  echo
  echo "Deployed ($ENV). The backend uses: ELASTIC_URL=http://$(server_ip):$(port)  ELASTIC_USERNAME=elastic  ELASTIC_PASSWORD=<from $REPO/.env>"
}

main() {
  ARGS=("$@")
  ENV=${1:-}
  case "$ENV" in qa | prod) shift ;; *) usage ;; esac
  REMOVE_OLD=0 DATA_FROM="" IMPORT=0 YES=0 DRY=0 STATUS=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --remove-old) REMOVE_OLD=1 ;;
      --data-from) [ -n "${2:-}" ] || usage; DATA_FROM=${2%/}; shift ;;
      --import) IMPORT=1 ;;
      --yes) YES=1 ;;
      --dry-run) DRY=1 ;;
      --status) STATUS=1 ;;
      *) usage ;;
    esac
    shift
  done
  REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  cd "$REPO" || exit 1
  set -euo pipefail
  [ "$(id -u)" = 0 ] || die "run it as root"
  mkdir -p deploy-logs
  if [ "$STATUS" = 1 ]; then status; exit 0; fi

  local suffix=""
  if dry; then suffix="-dry-run"; fi
  # after a code update the new script keeps writing to the same log
  LOG=${DEPLOY_LOG:-"$REPO/deploy-logs/deploy-$ENV-$(date +%Y%m%d-%H%M%S)$suffix.log"}
  [ -n "${DEPLOY_PULLED:-}" ] || exec > >(tee -a "$LOG") 2>&1
  # one deploy at a time; the lock goes when this run ends
  exec 9>"$REPO/deploy-logs/.lock"
  flock -n 9 || die "another deploy is running on this server"
  if [ "$ENV" = prod ] && [ "$YES" != 1 ] && ! dry; then
    read -rp "This deploys to PRODUCTION. Type prod to go on: " a
    [ "$a" = prod ] || die "not confirmed, nothing changed"
  fi

  update_code
  check
  export_data
  docker_ready
  remove_old
  settings
  image
  start
  load_data
  verify
  if dry; then printf '\nDry run: nothing was changed.\n'; fi
  echo "Log: $LOG"
}

main "$@"; exit $?
