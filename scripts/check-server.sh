#!/usr/bin/env bash
# Can this server run this repository's Elasticsearch (9.5.7 in Docker)? Read-only: it changes nothing and prints no
# passwords. Run it as root on the VM (QA or production) and send back the output: bash check-server.sh
ES_IMAGE_HOST=docker.elastic.co
ok() { printf '  OK    %s\n' "$*"; }
warn() { printf '  CHECK %s\n' "$*"; }
bad() { printf '  NO    %s\n' "$*"; }
has() { command -v "$1" >/dev/null 2>&1; }

echo "== Server =="
echo "  $(hostname) | $(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME") | kernel $(uname -r) | $(uname -m)"
case "$(uname -m)" in x86_64|aarch64) ok "CPU type $(uname -m) has an Elasticsearch image" ;; *) bad "CPU type $(uname -m) has no Elasticsearch image" ;; esac
echo "  cores: $(nproc)   cgroup: $(stat -fc %T /sys/fs/cgroup 2>/dev/null | sed 's/cgroup2fs/v2/;s/tmpfs/v1/')   SELinux: $(getenforce 2>/dev/null || echo n/a)"
mem_gb=$(awk '/MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo); avail_gb=$(awk '/MemAvailable/{printf "%.1f", $2/1048576}' /proc/meminfo)
echo "  memory: ${mem_gb} GB total, ${avail_gb} GB available"
awk -v m="$mem_gb" 'BEGIN{exit !(m >= 4)}' && ok "memory: 4 GB or more" || bad "memory: under 4 GB (Elasticsearch needs its heap plus as much again)"
for d in /var/lib/docker /var/lib/containers /var/lib/elasticsearch /opt /home /; do
  [ -d "$d" ] && echo "  disk free on $d: $(df -h --output=avail "$d" | tail -1 | tr -d ' ')"
done

echo "== Container runtime =="
if has docker; then
  echo "  docker: $(docker --version 2>&1)"
  docker info >/dev/null 2>&1 && ok "Docker daemon is running" || bad "docker is installed but the daemon isn't running (or this user can't use it)"
  docker compose version >/dev/null 2>&1 && ok "docker compose: $(docker compose version --short 2>&1)" || bad "no 'docker compose' (Compose v2 plugin)"
  [ "$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)" ] && echo "  docker data folder: $(docker info --format '{{.DockerRootDir}}')"
else
  bad "docker is not installed"
fi
has podman && warn "podman is installed: $(podman --version 2>&1) (RHEL's own runtime; compose support needs checking)"
has podman-compose && echo "  podman-compose: $(podman-compose --version 2>&1 | tail -1)"
has node && echo "  node: $(node --version)" || warn "node is not installed (the npm scripts need Node 18+; curl can do the same)"

echo "== Kernel settings Elasticsearch wants =="
mmc=$(sysctl -n vm.max_map_count 2>/dev/null)
[ "${mmc:-0}" -ge 262144 ] && ok "vm.max_map_count $mmc" || warn "vm.max_map_count ${mmc:-?} (Elasticsearch wants 262144)"
echo "  open files limit (this shell): $(ulimit -n)"

echo "== Downloads (can the image be pulled here?) =="
proxy_set=$(env | grep -ciE '^(https?|no)_proxy=')
echo "  proxy variables set: ${proxy_set}"
for url in "https://$ES_IMAGE_HOST/v2/" https://artifacts.elastic.co https://registry-1.docker.io/v2/ https://github.com https://download.docker.com/linux/rhel/8/x86_64/stable/repodata/repomd.xml https://registry.npmjs.org; do
  code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$url" 2>/dev/null)
  case "$code" in 000) bad "$url: no connection" ;; 403|407) bad "$url: blocked ($code)" ;; *) ok "$url: reachable ($code)" ;; esac
done

echo "== Package repositories (Docker's packages need RHEL AppStream for container-selinux) =="
has dnf && dnf -q repolist --enabled 2>/dev/null | awk 'NR>1 {print "  " $1}'

echo "== The Elasticsearch running here now =="
for p in elasticsearch kibana; do rpm -q "$p" >/dev/null 2>&1 && echo "  rpm: $(rpm -q "$p")"; done
for s in elasticsearch kibana; do systemctl cat "$s.service" >/dev/null 2>&1 && echo "  service $s: $(systemctl is-active "$s" 2>/dev/null) / $(systemctl is-enabled "$s" 2>/dev/null)"; done
pgrep -fa org.elasticsearch.bootstrap >/dev/null 2>&1 && echo "  process: $(pgrep -f org.elasticsearch.bootstrap | head -1) as user $(ps -o user= -p "$(pgrep -f org.elasticsearch.bootstrap | head -1)")"
yml=/etc/elasticsearch/elasticsearch.yml
[ -f "$yml" ] && { echo "  $yml (settings in use):"; grep -vE '^\s*(#|$)' "$yml" | grep -viE 'password|secret|key' | sed 's/^/    /'; }
dp=$(grep -E '^\s*path\.data' "$yml" 2>/dev/null | awk '{print $2}'); dp=${dp:-/var/lib/elasticsearch}
[ -d "$dp" ] && echo "  data folder $dp: $(du -sh "$dp" 2>/dev/null | cut -f1)"
has ss || warn "ss is not installed, so ports and connections can't be listed"
echo "  listening on Elasticsearch/Kibana ports:"
ss -ltnp 2>/dev/null | awk 'NR>1 && $4 ~ /:(9200|9300|5601)$/ {print "    " $4 "  " $6}'
echo "  machines connected to port 9200 right now (who uses it):"
ss -tn state established '( sport = :9200 )' 2>/dev/null | awk 'NR>1 {split($4,a,":"); print "    " a[1]}' | sort | uniq -c
echo "  firewall: $(firewall-cmd --state 2>/dev/null || echo 'firewalld not running'); open ports: $(firewall-cmd --list-ports 2>/dev/null)"
