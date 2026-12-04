#!/usr/bin/env bash
set -euo pipefail

#########################################################
# CONFIGURATION
#########################################################

TOTAL_USERS=5

BASE_DIR="$PWD/kali_container_vps"
IMAGE_NAME="multiuser-kali-ssh:latest"
CONTAINER_PREFIX="user"
SSH_USER="user"
MEM_LIMIT="8g"

SSH_PORT_START=65535
SERVICE_PORT_START=20001

# How containers are allowed to run Docker inside themselves:
#   auto        -> "sysbox" if the sysbox-runc runtime is installed, otherwise "privileged"
#   sysbox      -> --runtime=sysbox-runc (Docker-in-Docker WITHOUT giving up host isolation)
#   privileged  -> --privileged (works everywhere, but container root == host root)
#   none        -> no Docker-in-Docker, only the network options below
DIND_MODE="privileged"

# Always applied: lets users manage their own network stack (VPNs, tun/tap,
# routes, iptables, raw sockets for nmap, ...).
NET_CAPS=(NET_ADMIN NET_RAW)

#########################################################

# Bump this when the runtime options change in a way that is not captured by
# the variables above, to force --restart to re-apply options everywhere.
CONFIG_VERSION="2"
STATE_IMAGE_REPO="multiuser-kali-ssh-state"
CONFIG_LABEL="kvps.config"

MODE="default"
ADD_USERS=0
SPEC=""
PURGE_KEYS=0

log()  { echo -e "\033[1;32m[+]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }
err()  { echo -e "\033[1;31m[-]\033[0m $*"; }

usage() {
    cat <<EOF
Usage: sudo $0 [command]

Provisioning:
  (no command)            Create containers 1..TOTAL_USERS ($TOTAL_USERS). Existing ones untouched.
  --add-users N           Add N new users after the highest existing user number.

Lifecycle (TARGET = all | N | A-B | 1,3,5):
  --list, --status        Show every managed container with ports, state, key and config status.
  --start   TARGET        Start stopped container(s).
  --stop    TARGET        Stop running container(s).
  --restart TARGET        Restart container(s). Containers created with older runtime options
                          (e.g. without Docker-in-Docker / NET_ADMIN) are snapshotted and
                          recreated with the current options; their files, installed packages,
                          SSH key and ports are preserved.
  --remove  TARGET        Delete container(s) and their inner Docker data.
                          Keys are KEPT unless --purge-keys is given.
     [--purge-keys]       When used with --remove, also delete the SSH key pair(s).
  --format  TARGET        Recreate container(s) from scratch, REUSING the same SSH key and ports.

Image:
  --rebuild-image         Rebuild the base image with --no-cache, then apply the current runtime
                          options to existing containers that lack them (files preserved; they
                          keep their old base until formatted).
  --format-image          Rebuild the base image fresh AND recreate every existing container,
                          each keeping its credentials (SSH key) and ports.

Other:
  -h, --help              Show this help.

Runtime options (current DIND_MODE=$DIND_MODE):
  every container:  --cap-add=NET_ADMIN --cap-add=NET_RAW --device=/dev/net/tun
  Docker-in-Docker: sysbox runtime if available, otherwise --privileged (see DIND_MODE).

Examples:
  sudo $0
  sudo $0 --add-users 2
  sudo $0 --list
  sudo $0 --stop all
  sudo $0 --restart all
  sudo $0 --remove 4,5
  sudo $0 --remove 2 --purge-keys
  sudo $0 --format 1-3
  sudo $0 --format-image
EOF
}

#########################################################
# ARGUMENT PARSING
#########################################################

require_spec() {
    # $1 = flag name, $2 = candidate value
    if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
        err "$1 requires a target: all | N | A-B | 1,3,5"
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --add-users)
            MODE="add"
            if [[ -z "${2:-}" || ! "${2:-}" =~ ^[0-9]+$ ]]; then
                err "--add-users requires a positive number."
                exit 1
            fi
            ADD_USERS="$2"
            shift 2
            ;;
        --list|--status)
            MODE="list"
            shift
            ;;
        --start)
            MODE="start";   require_spec "$1" "${2:-}"; SPEC="$2"; shift 2 ;;
        --stop)
            MODE="stop";    require_spec "$1" "${2:-}"; SPEC="$2"; shift 2 ;;
        --restart)
            MODE="restart"; require_spec "$1" "${2:-}"; SPEC="$2"; shift 2 ;;
        --remove|--rm|--delete)
            MODE="remove";  require_spec "$1" "${2:-}"; SPEC="$2"; shift 2 ;;
        --format)
            MODE="format";  require_spec "$1" "${2:-}"; SPEC="$2"; shift 2 ;;
        --format-image)
            MODE="format-image"; shift ;;
        --rebuild-image)
            MODE="rebuild-image"; shift ;;
        --purge-keys)
            PURGE_KEYS=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

#########################################################
# PRE-FLIGHT CHECKS
#########################################################

if [[ $EUID -ne 0 ]]; then
    err "Run as root: sudo $0"
    exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
    err "Docker is not installed."
    exit 1
fi

mkdir -p "$BASE_DIR/keys" "$BASE_DIR/docker" "$BASE_DIR/runs" "$BASE_DIR/data"

SHARED_DATA_DIR="$BASE_DIR/data"
# Ensure the shared directory is world-readable/writable so every container
# user can read and write files regardless of the host UID mapping.
chmod 1777 "$SHARED_DATA_DIR"

ACCESS_FILE="$BASE_DIR/access.txt"
RUN_ACCESS_FILE="$BASE_DIR/runs/access_$(date +%Y%m%d_%H%M%S).txt"
SUMMARY_FILE="$BASE_DIR/summary.txt"
DOCKERFILE="$BASE_DIR/docker/Dockerfile"
# The entrypoint lives on the host and is bind-mounted into every container,
# so containers built from older images (or snapshots of them) get it too.
ENTRYPOINT_HOST="$BASE_DIR/docker/kvps-entrypoint.sh"
ENTRYPOINT_CONT="/usr/local/sbin/kvps-entrypoint"

#########################################################
# RUNTIME OPTIONS (capabilities / devices / DinD)
#########################################################

EFFECTIVE_DIND_MODE=""
ENABLE_DIND=0
SEC_FLAGS=()
CONFIG_HASH=""

resolve_runtime_options() {
    local has_sysbox=0
    if docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"sysbox-runc"'; then
        has_sysbox=1
    fi

    case "$DIND_MODE" in
        auto)
            if (( has_sysbox )); then EFFECTIVE_DIND_MODE="sysbox"; else EFFECTIVE_DIND_MODE="privileged"; fi ;;
        sysbox)
            if (( ! has_sysbox )); then
                err "DIND_MODE=sysbox but the sysbox-runc runtime is not registered with Docker."
                err "Install Sysbox (https://github.com/nestybox/sysbox) or set DIND_MODE=privileged."
                exit 1
            fi
            EFFECTIVE_DIND_MODE="sysbox" ;;
        privileged|none)
            EFFECTIVE_DIND_MODE="$DIND_MODE" ;;
        *)
            err "Invalid DIND_MODE: $DIND_MODE (use auto | sysbox | privileged | none)"
            exit 1 ;;
    esac

    SEC_FLAGS=()
    local cap
    for cap in "${NET_CAPS[@]}"; do
        SEC_FLAGS+=("--cap-add=$cap")
    done

    if [[ ! -c /dev/net/tun ]]; then
        modprobe tun >/dev/null 2>&1 || true
    fi
    if [[ -c /dev/net/tun ]]; then
        SEC_FLAGS+=("--device=/dev/net/tun:/dev/net/tun")
    else
        warn "/dev/net/tun is not available on this host; containers will be created without it."
    fi

    case "$EFFECTIVE_DIND_MODE" in
        sysbox)     SEC_FLAGS+=("--runtime=sysbox-runc"); ENABLE_DIND=1 ;;
        privileged) SEC_FLAGS+=("--privileged");          ENABLE_DIND=1 ;;
        none)       ENABLE_DIND=0 ;;
    esac

    CONFIG_HASH=$(printf '%s\n' "$CONFIG_VERSION" "$EFFECTIVE_DIND_MODE" "$MEM_LIMIT" "${SEC_FLAGS[@]}" \
        | sha256sum | cut -c1-12)
}

PRIV_WARNED=0
warn_if_privileged() {
    if [[ "$EFFECTIVE_DIND_MODE" == "privileged" && $PRIV_WARNED -eq 0 ]]; then
        PRIV_WARNED=1
        warn "Docker-in-Docker is using --privileged (Sysbox not found)."
        warn "Users have passwordless sudo, so any of them can become ROOT ON THIS HOST."
        warn "Only use this with users you fully trust, or install Sysbox for real isolation."
    fi
}

resolve_runtime_options

#########################################################
# CONTAINER DISCOVERY / SPEC RESOLUTION
#########################################################

list_existing_user_numbers() {
    docker ps -a --format '{{.Names}}' 2>/dev/null \
        | grep -E "^${CONTAINER_PREFIX}_[0-9]+$" \
        | sed -E "s/^${CONTAINER_PREFIX}_([0-9]+)$/\1/" \
        | sort -n || true
}

get_existing_max_user_number() {
    list_existing_user_numbers | tail -n 1
}

get_existing_count() {
    list_existing_user_numbers | grep -c . || true
}

container_exists() {
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$1"
}

container_is_current() {
    local h
    h=$(docker inspect -f "{{ index .Config.Labels \"$CONFIG_LABEL\" }}" "$1" 2>/dev/null || true)
    [[ "$h" == "$CONFIG_HASH" ]]
}

container_is_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false)" == "true" ]]
}

# Expand a TARGET spec (all | N | A-B | 1,3,5) into a sorted, unique list of numbers.
parse_spec_to_numbers() {
    local spec="$1"
    local -a nums=()

    if [[ "$spec" == "all" ]]; then
        mapfile -t nums < <(list_existing_user_numbers)
    else
        local IFS=','
        read -ra parts <<< "$spec"
        local part
        for part in "${parts[@]}"; do
            if [[ "$part" =~ ^[0-9]+$ ]]; then
                nums+=("$part")
            elif [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" i t
                if (( a > b )); then t="$a"; a="$b"; b="$t"; fi
                for ((i=a; i<=b; i++)); do nums+=("$i"); done
            else
                err "Invalid target part: '$part' (use all | N | A-B | 1,3,5)"
                exit 1
            fi
        done
    fi

    if (( ${#nums[@]} == 0 )); then
        return 0
    fi
    printf '%s\n' "${nums[@]}" | sort -n -u
}

# Populates the global SELECTED array from a spec, or exits if nothing matches.
SELECTED=()
resolve_spec() {
    mapfile -t SELECTED < <(parse_spec_to_numbers "$1")
    if (( ${#SELECTED[@]} == 0 )); then
        warn "No matching containers for target: $1"
        exit 0
    fi
}

#########################################################
# FIREWALL
#########################################################

open_firewall_port() {
    local port="$1"

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -qi active; then
        ufw allow "${port}/tcp" >/dev/null
        log "UFW allowed TCP port $port"
        return
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null
        firewall-cmd --reload >/dev/null
        log "firewalld allowed TCP port $port"
        return
    fi

    if command -v iptables >/dev/null 2>&1; then
        if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
            iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
            log "iptables allowed TCP port $port"
        fi
        return
    fi

    warn "No supported firewall manager found for TCP port $port"
}

close_firewall_port() {
    local port="$1"

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -qi active; then
        ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
        log "UFW removed rule for TCP port $port"
        return
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        log "firewalld removed rule for TCP port $port"
        return
    fi

    if command -v iptables >/dev/null 2>&1; then
        iptables -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
        return
    fi
}

#########################################################
# ENTRYPOINT (starts dockerd + sshd inside each container)
#########################################################

write_entrypoint() {
    local tmp
    tmp=$(mktemp "$BASE_DIR/docker/.entrypoint.XXXXXX")
    cat > "$tmp" <<'EOF'
#!/bin/bash
# Managed by multiuser-container-creation.sh -- regenerated on every run.
# Starts dockerd (when ENABLE_DIND=1) and sshd, and shuts both down cleanly.
set -u

if [ "${ENABLE_DIND:-0}" = "1" ] && [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    # cgroup v2 nesting: move ourselves to a child cgroup and delegate all
    # controllers, so the inner dockerd can create cgroups for its containers
    # (same approach as the official docker:dind image).
    mkdir -p /sys/fs/cgroup/init 2>/dev/null || true
    xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
    sed -e 's/ / +/g' -e 's/^/+/' < /sys/fs/cgroup/cgroup.controllers \
        > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || true
fi

DOCKERD_PID=""
if [ "${ENABLE_DIND:-0}" = "1" ] && command -v dockerd >/dev/null 2>&1; then
    rm -f /var/run/docker.pid 2>/dev/null || true
    dockerd >>/var/log/dockerd.log 2>&1 &
    DOCKERD_PID=$!
fi

mkdir -p /run/sshd
/usr/sbin/sshd -D -e &
SSHD_PID=$!

shutdown() {
    kill -TERM "$SSHD_PID" 2>/dev/null || true
    if [ -n "$DOCKERD_PID" ]; then
        kill -TERM "$DOCKERD_PID" 2>/dev/null || true
        wait "$DOCKERD_PID" 2>/dev/null || true
    fi
    exit 0
}
trap shutdown TERM INT

wait "$SSHD_PID"
# sshd exited on its own: stop dockerd and exit so the restart policy kicks in.
shutdown
EOF
    chmod 0755 "$tmp"
    # Replace atomically (new inode) so containers that are running the old
    # copy are not affected until they are restarted.
    if [[ -f "$ENTRYPOINT_HOST" ]] && cmp -s "$tmp" "$ENTRYPOINT_HOST"; then
        rm -f "$tmp"
    else
        mv -f "$tmp" "$ENTRYPOINT_HOST"
    fi
}

#########################################################
# IMAGE
#########################################################

generate_dockerfile() {
    log "Writing Kali Dockerfile..."

    # NOTE: the base 'apt-get install' is pinned to Kali's Cloudflare CDN
    # (kali.download over HTTP) instead of the http.kali.org redirector.
    # The redirector was bouncing some packages to a community mirror whose
    # HTTPS certificate is invalid, which made apt abort with
    # "certificate verify failed". Retries + timeouts absorb transient errors.
    cat > "$DOCKERFILE" <<EOF
FROM kalilinux/kali-rolling

RUN set -eux; \\
    echo 'deb http://kali.download/kali kali-rolling main contrib non-free non-free-firmware' > /etc/apt/sources.list; \\
    echo 'Acquire::Retries "5";'          >  /etc/apt/apt.conf.d/99custom; \\
    echo 'Acquire::http::Timeout "60";'   >> /etc/apt/apt.conf.d/99custom; \\
    echo 'Acquire::https::Timeout "60";'  >> /etc/apt/apt.conf.d/99custom; \\
    apt-get update; \\
    DEBIAN_FRONTEND=noninteractive apt-get install -y \\
    openssh-server sudo ca-certificates curl nano vim net-tools iproute2 procps less bash-completion \\
    docker.io iptables; \\
    apt-get clean; \\
    rm -rf /var/lib/apt/lists/*

RUN useradd -m -s /bin/bash $SSH_USER && \\
    usermod -aG sudo,docker $SSH_USER && \\
    echo "$SSH_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/$SSH_USER && \\
    chmod 0440 /etc/sudoers.d/$SSH_USER

RUN mkdir -p /var/run/sshd /home/$SSH_USER/.ssh && \\
    chmod 700 /home/$SSH_USER/.ssh && \\
    chown -R $SSH_USER:$SSH_USER /home/$SSH_USER/.ssh

RUN ssh-keygen -A && \\
    sed -i 's/^#\\?PasswordAuthentication .*/PasswordAuthentication no/' /etc/ssh/sshd_config && \\
    sed -i 's/^#\\?PermitRootLogin .*/PermitRootLogin no/' /etc/ssh/sshd_config && \\
    sed -i 's/^#\\?PubkeyAuthentication .*/PubkeyAuthentication yes/' /etc/ssh/sshd_config && \\
    echo "AllowUsers $SSH_USER" >> /etc/ssh/sshd_config

# Fallback only; containers are started through the bind-mounted entrypoint.
CMD ["/usr/sbin/sshd", "-D", "-e"]
EOF
}

build_image() {
    local nocache="${1:-}"
    generate_dockerfile
    if [[ -n "$nocache" ]]; then
        log "Building Docker image (no cache): $IMAGE_NAME"
        docker build --no-cache -t "$IMAGE_NAME" "$BASE_DIR/docker"
    else
        log "Building Docker image: $IMAGE_NAME"
        docker build -t "$IMAGE_NAME" "$BASE_DIR/docker"
    fi
}

ensure_image() {
    if docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
        log "Image already present: $IMAGE_NAME (use --rebuild-image to refresh)"
    else
        build_image
    fi
}

#########################################################
# ACCESS FILES
#########################################################

write_header() {
    local file="$1"

    cat > "$file" <<EOF
KALI CONTAINER ACCESS FILE
Generated at: $(date)

Base directory:
$BASE_DIR

Container SSH user:
$SSH_USER

Privilege level:
Passwordless sudo inside each container.

Memory limit per container:
$MEM_LIMIT

Runtime options:
NET_ADMIN, NET_RAW, /dev/net/tun; Docker-in-Docker mode: $EFFECTIVE_DIND_MODE

Shared data folder (all containers):
$SHARED_DATA_DIR
Mounted inside each container at ~/data with sticky-bit permissions (1777).
All users can read and write; only the file owner can delete their own files.

EOF
}

setup_access_files() {
    write_header "$RUN_ACCESS_FILE"
    write_header "$SUMMARY_FILE"

    if [[ ! -f "$ACCESS_FILE" ]]; then
        write_header "$ACCESS_FILE"
    else
        cat >> "$ACCESS_FILE" <<EOF


============================================================
NEW RUN: $(date)
============================================================

EOF
    fi
}

#########################################################
# CONTAINER CREATION
#########################################################

ssh_port_for()     { echo $((SSH_PORT_START - $1 + 1)); }
service_port_for() { echo $((SERVICE_PORT_START + $1 - 1)); }
key_for()          { echo "$BASE_DIR/keys/${CONTAINER_PREFIX}_${1}_ed25519"; }
dind_volume_for()  { echo "${CONTAINER_PREFIX}_${1}_docker"; }
state_image_for()  { echo "${STATE_IMAGE_REPO}:${CONTAINER_PREFIX}_${1}"; }

# Low-level: `docker run` one user container from IMAGE with the CURRENT
# runtime options, then install its SSH key. Used for new containers,
# formats and option migrations alike.
run_user_container() {
    local num="$1" image="$2"
    local name="${CONTAINER_PREFIX}_${num}"
    local ssh_port service_port key
    ssh_port=$(ssh_port_for "$num")
    service_port=$(service_port_for "$num")
    key=$(key_for "$num")

    write_entrypoint

    docker run -d \
        --name "$name" \
        --restart unless-stopped \
        --init \
        --stop-timeout 30 \
        --memory "$MEM_LIMIT" \
        --memory-swap "$MEM_LIMIT" \
        "${SEC_FLAGS[@]}" \
        --label "kvps.managed=1" \
        --label "${CONFIG_LABEL}=${CONFIG_HASH}" \
        -e "ENABLE_DIND=${ENABLE_DIND}" \
        -p "${ssh_port}:22" \
        -p "${service_port}:${service_port}" \
        -v "${SHARED_DATA_DIR}:/home/$SSH_USER/data" \
        -v "$(dind_volume_for "$num"):/var/lib/docker" \
        -v "${ENTRYPOINT_HOST}:${ENTRYPOINT_CONT}:ro" \
        --entrypoint "$ENTRYPOINT_CONT" \
        "$image" >/dev/null || return 1

    docker cp "${key}.pub" "$name:/home/$SSH_USER/.ssh/authorized_keys" || return 1
    docker exec "$name" chown -R "$SSH_USER:$SSH_USER" "/home/$SSH_USER/.ssh"
    docker exec "$name" chmod 700 "/home/$SSH_USER/.ssh"
    docker exec "$name" chmod 600 "/home/$SSH_USER/.ssh/authorized_keys"
    # Shared data directory: sticky bit lets all users read/write while
    # preventing deletion of each other's files (same semantics as /tmp).
    docker exec "$name" chmod 1777 "/home/$SSH_USER/data"
}

# Containers built from an older image have no Docker engine; install it in
# place (keeps everything else in the container) and put the user in the
# docker group. Restarts the container so the entrypoint launches dockerd.
ensure_docker_in_container() {
    local name="$1"
    (( ENABLE_DIND == 1 )) || return 0

    if ! docker exec "$name" sh -c 'command -v dockerd' >/dev/null 2>&1; then
        log "Installing Docker engine inside $name (older image)..."
        if ! docker exec -e DEBIAN_FRONTEND=noninteractive "$name" sh -c \
            'apt-get update && apt-get install -y docker.io iptables && apt-get clean && rm -rf /var/lib/apt/lists/*'; then
            warn "Could not install docker.io inside $name. Network options are applied;"
            warn "run '--format ${name#"${CONTAINER_PREFIX}"_}' later for a clean container with Docker."
            return 0
        fi
        docker exec "$name" usermod -aG docker "$SSH_USER" || true
        docker restart "$name" >/dev/null
        log "Docker engine installed in $name"
    else
        docker exec "$name" sh -c "getent group docker >/dev/null && usermod -aG docker $SSH_USER" || true
    fi
}

# Re-apply the current runtime options to an existing container WITHOUT losing
# its contents: snapshot its filesystem with `docker commit`, then recreate it
# from that snapshot with the same key, ports and volumes. Docker cannot add
# capabilities/devices/privileged/runtime to an existing container, so this is
# the only way to change them while keeping the user's work.
migrate_container() {
    local num="$1" keep_stopped="${2:-0}"
    local name="${CONTAINER_PREFIX}_${num}"
    local state_img was_running=0
    state_img=$(state_image_for "$num")

    if [[ ! -f "$(key_for "$num").pub" ]]; then
        err "$name: public key $(key_for "$num").pub missing; cannot recreate. Use --format $num."
        return 1
    fi

    container_is_running "$name" && was_running=1
    warn_if_privileged
    log "Applying new runtime options to $name (files, packages, key and ports are kept)"

    docker stop -t 30 "$name" >/dev/null 2>&1 || true
    docker commit -m "kvps snapshot before option migration $(date -Is)" "$name" "$state_img" >/dev/null
    docker rm -f "$name" >/dev/null

    if ! run_user_container "$num" "$state_img"; then
        err "Failed to recreate $name. Its files are saved in image $state_img."
        err "Fix the problem and re-run: sudo $0 --restart $num"
        return 1
    fi

    ensure_docker_in_container "$name"

    if (( keep_stopped == 1 && was_running == 0 )); then
        docker stop "$name" >/dev/null
        log "Migrated $name (left stopped, as it was)"
    else
        log "Migrated $name"
    fi
}

create_user_container() {
    local num="$1"

    local name="${CONTAINER_PREFIX}_${num}"
    local ssh_port service_port key
    ssh_port=$(ssh_port_for "$num")
    service_port=$(service_port_for "$num")
    key=$(key_for "$num")

    log "Processing $name"
    echo "    SSH port:     $ssh_port"
    echo "    Service port: $service_port"
    echo "    Memory limit: $MEM_LIMIT"
    echo "    Sudo:         passwordless"
    echo "    DinD mode:    $EFFECTIVE_DIND_MODE"

    open_firewall_port "$ssh_port"
    open_firewall_port "$service_port"

    if container_exists "$name"; then
        warn "Container already exists, skipping without modification: $name"
        if ! container_is_current "$name"; then
            warn "  $name uses older runtime options. Apply them with: sudo $0 --restart $num"
        fi

        cat >> "$SUMMARY_FILE" <<EOF
$name
  Status:   already exists, not modified
  SSH:      ssh -i "$key" -p $ssh_port $SSH_USER@YOUR_SERVER_IP
  SFTP:     sftp -i "$key" -P $ssh_port $SSH_USER@YOUR_SERVER_IP
  Service:  YOUR_SERVER_IP:$service_port
  Key:      $key

EOF
        return
    fi

    if [[ ! -f "$key" ]]; then
        ssh-keygen -t ed25519 -f "$key" -N "" -C "$name" >/dev/null
        chmod 600 "$key"
        log "Generated private key: $key"
    else
        warn "Key already exists, reusing: $key"
    fi

    warn_if_privileged
    run_user_container "$num" "$IMAGE_NAME"

    local block
    block=$(cat <<EOF

============================================================
USER $num
============================================================

Container:
$name

SSH username:
$SSH_USER

SSH port:
$ssh_port

Service port:
$service_port

Private key:
$key

SSH command:
ssh -i "$key" -p $ssh_port $SSH_USER@YOUR_SERVER_IP

SFTP command:
sftp -i "$key" -P $ssh_port $SSH_USER@YOUR_SERVER_IP

Privilege inside container:
The user can run sudo without a password.

Example:
sudo apt update
sudo apt install -y nmap tmux git

Docker inside the container (mode: $EFFECTIVE_DIND_MODE):
The user is in the 'docker' group; the engine starts with the container.
Images/containers are kept in a private volume ($(dind_volume_for "$num")).

Example:
docker run --rm hello-world

Networking:
NET_ADMIN, NET_RAW and /dev/net/tun are available, so VPN clients
(openvpn, wireguard), routes, iptables and raw-socket tools work.

Service exposure:
Inside the container, bind the service to:

0.0.0.0:$service_port

External access will be:

YOUR_SERVER_IP:$service_port

Example inside the container:
python3 -m http.server $service_port --bind 0.0.0.0

Useful admin commands:

docker exec -it $name bash
docker logs $name
docker restart $name
docker stop $name
docker rm -f $name

Shared data folder:
All containers share the same host directory mounted at:

  ~/data  (inside the container)
  $SHARED_DATA_DIR  (on the host)

Files placed here are immediately visible to every other container.
The directory uses sticky-bit permissions (1777) so any user can
read and write, but only the owner can delete their own files.

Example:
  cp myfile.txt ~/data/        # share a file
  ls ~/data/                   # see what others shared

EOF
)

    echo "$block" >> "$ACCESS_FILE"
    echo "$block" >> "$RUN_ACCESS_FILE"

    cat >> "$SUMMARY_FILE" <<EOF
$name
  Status:   created
  SSH:      ssh -i "$key" -p $ssh_port $SSH_USER@YOUR_SERVER_IP
  SFTP:     sftp -i "$key" -P $ssh_port $SSH_USER@YOUR_SERVER_IP
  Service:  YOUR_SERVER_IP:$service_port
  Key:      $key
  Sudo:     enabled, passwordless
  Docker:   enabled ($EFFECTIVE_DIND_MODE)
  Shared:   ~/data  (host: $SHARED_DATA_DIR)

EOF
}

# Delete everything belonging to a container except its SSH key.
destroy_container_data() {
    local num="$1"
    docker rm -f "${CONTAINER_PREFIX}_${num}" >/dev/null 2>&1 || true
    docker volume rm "$(dind_volume_for "$num")" >/dev/null 2>&1 || true
    docker image rm "$(state_image_for "$num")" >/dev/null 2>&1 || true
}

#########################################################
# LIFECYCLE OPERATIONS
#########################################################

list_containers() {
    local -a nums
    mapfile -t nums < <(list_existing_user_numbers)

    if (( ${#nums[@]} == 0 )); then
        warn "No managed containers found."
        return
    fi

    printf '%-10s %-9s %-9s %-12s %-8s %-9s\n' "CONTAINER" "SSHPORT" "SVCPORT" "STATE" "KEY" "CONFIG"
    printf '%-10s %-9s %-9s %-12s %-8s %-9s\n' "---------" "-------" "-------" "-----" "---" "------"
    local num name state keystat cfg outdated=0
    for num in "${nums[@]}"; do
        name="${CONTAINER_PREFIX}_${num}"
        state=$(docker inspect -f '{{.State.Status}}' "$name" 2>/dev/null || echo "unknown")
        keystat="missing"
        [[ -f "$(key_for "$num")" ]] && keystat="present"
        if container_is_current "$name"; then cfg="current"; else cfg="outdated"; outdated=1; fi
        printf '%-10s %-9s %-9s %-12s %-8s %-9s\n' \
            "$name" "$(ssh_port_for "$num")" "$(service_port_for "$num")" "$state" "$keystat" "$cfg"
    done
    echo
    echo "Docker-in-Docker mode: $EFFECTIVE_DIND_MODE"
    if (( outdated )); then
        warn "Outdated containers lack the current runtime options. Apply with: sudo $0 --restart all"
    fi
}

stop_containers() {
    local num name
    for num in "$@"; do
        name="${CONTAINER_PREFIX}_${num}"
        if container_exists "$name"; then
            docker stop "$name" >/dev/null && log "Stopped: $name"
        else
            warn "No such container: $name"
        fi
    done
}

start_containers() {
    local num name
    for num in "$@"; do
        name="${CONTAINER_PREFIX}_${num}"
        if container_exists "$name"; then
            docker start "$name" >/dev/null && log "Started: $name"
            if ! container_is_current "$name"; then
                warn "  $name uses older runtime options. Apply them with: sudo $0 --restart $num"
            fi
        else
            warn "No such container: $name"
        fi
    done
}

# Restart; containers with outdated runtime options are migrated instead
# (snapshot + recreate), which also leaves them running.
restart_containers() {
    local num name failed=0
    for num in "$@"; do
        name="${CONTAINER_PREFIX}_${num}"
        if ! container_exists "$name"; then
            warn "No such container: $name"
            continue
        fi
        if container_is_current "$name"; then
            docker restart "$name" >/dev/null && log "Restarted: $name"
        else
            migrate_container "$num" 0 || failed=1
        fi
    done
    return $failed
}

remove_containers() {
    local num name key
    for num in "$@"; do
        name="${CONTAINER_PREFIX}_${num}"
        if container_exists "$name"; then
            destroy_container_data "$num"
            log "Removed container: $name (including its inner Docker data)"

            close_firewall_port "$(ssh_port_for "$num")"
            close_firewall_port "$(service_port_for "$num")"

            key=$(key_for "$num")
            if (( PURGE_KEYS == 1 )); then
                rm -f "$key" "${key}.pub"
                warn "Purged SSH key pair for $name"
            else
                log "Kept SSH key for $name (re-run with --purge-keys to delete it)"
            fi
        else
            warn "No such container: $name"
        fi
    done
}

# "Format": recreate the container(s) from a clean image layer while REUSING
# the existing on-disk SSH key and the deterministic ports. The user's
# credentials and connection details stay identical. Inner Docker data and
# any option-migration snapshot are wiped as well.
format_containers() {
    local num name
    for num in "$@"; do
        name="${CONTAINER_PREFIX}_${num}"
        if container_exists "$name"; then
            log "Formatting $name (fresh container, same key and ports)"
        else
            warn "$name does not exist yet; creating it"
        fi
        destroy_container_data "$num"
        create_user_container "$num"
    done
}

# "Format the image": rebuild the base image from scratch, then rebuild every
# existing container on top of it. Keys and ports are preserved.
format_image() {
    local -a nums
    mapfile -t nums < <(list_existing_user_numbers)

    build_image --no-cache

    if (( ${#nums[@]} == 0 )); then
        warn "No existing containers to recreate; image rebuilt only."
        return
    fi

    log "Recreating ${#nums[@]} container(s) on the fresh image, keeping keys and ports"
    local num
    for num in "${nums[@]}"; do
        destroy_container_data "$num"
        create_user_container "$num"
    done
}

# "Rebuild the image": fresh base image for future containers/formats, and
# bring existing containers up to the current runtime options in place.
rebuild_image() {
    build_image --no-cache

    local -a nums
    mapfile -t nums < <(list_existing_user_numbers)
    local num name migrated=0 failed=0
    for num in "${nums[@]}"; do
        name="${CONTAINER_PREFIX}_${num}"
        if ! container_is_current "$name"; then
            migrate_container "$num" 1 || failed=1
            migrated=$((migrated + 1))
        fi
    done

    log "Image rebuilt."
    if (( migrated > 0 )); then
        log "Applied current runtime options to $migrated existing container(s); their files were kept."
    fi
    log "Existing containers still use their old base image until formatted."
    log "Run: sudo $0 --format-image   (or --format TARGET) to roll them onto the new image."
    return $failed
}

#########################################################
# PROVISIONING (default / add)
#########################################################

provision_range() {
    local start="$1" end="$2"

    if (( end > 1000 )); then
        err "Refusing to create user numbers higher than 1000."
        exit 1
    fi
    if (( SERVICE_PORT_START + end - 1 > 65535 )); then
        err "Service port range overflow."
        exit 1
    fi
    if (( SSH_PORT_START - end + 1 < 1024 )); then
        err "SSH port range would enter privileged ports."
        exit 1
    fi

    ensure_image
    setup_access_files

    local num
    for ((num=start; num<=end; num++)); do
        create_user_container "$num"
    done
}

#########################################################
# DISPATCH
#########################################################

case "$MODE" in
    default)
        if (( TOTAL_USERS < 1 )); then
            err "TOTAL_USERS must be at least 1."
            exit 1
        fi
        log "Default mode: ensuring users 1 to $TOTAL_USERS exist"
        provision_range 1 "$TOTAL_USERS"
        ;;

    add)
        EXISTING_MAX="$(get_existing_max_user_number || true)"
        EXISTING_COUNT="$(get_existing_count || true)"
        [[ -z "$EXISTING_MAX" ]] && EXISTING_MAX=0
        [[ -z "$EXISTING_COUNT" ]] && EXISTING_COUNT=0

        START_USER=$((EXISTING_MAX + 1))
        END_USER=$((EXISTING_MAX + ADD_USERS))

        log "Existing containers detected: $EXISTING_COUNT"
        log "Highest existing user number: $EXISTING_MAX"
        log "Adding users from $START_USER to $END_USER"
        provision_range "$START_USER" "$END_USER"
        ;;

    list)
        list_containers
        exit 0
        ;;

    start)
        resolve_spec "$SPEC"
        start_containers "${SELECTED[@]}"
        exit 0
        ;;

    stop)
        resolve_spec "$SPEC"
        stop_containers "${SELECTED[@]}"
        exit 0
        ;;

    restart)
        resolve_spec "$SPEC"
        restart_containers "${SELECTED[@]}" || exit 1
        exit 0
        ;;

    remove)
        resolve_spec "$SPEC"
        remove_containers "${SELECTED[@]}"
        exit 0
        ;;

    format)
        ensure_image
        setup_access_files
        resolve_spec "$SPEC"
        format_containers "${SELECTED[@]}"
        ;;

    format-image)
        setup_access_files
        format_image
        ;;

    rebuild-image)
        rebuild_image || exit 1
        exit 0
        ;;

    *)
        err "Unhandled mode: $MODE"
        exit 1
        ;;
esac

log "Provisioning complete."
echo
echo "Master access file:"
echo "$ACCESS_FILE"
echo
echo "This run access file:"
echo "$RUN_ACCESS_FILE"
echo
echo "Summary file:"
echo "$SUMMARY_FILE"
echo
cat "$SUMMARY_FILE"
