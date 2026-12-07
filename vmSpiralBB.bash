#!/usr/bin/env bash
# Unattended build controller for SpiralDebL64 (192.168.57.50 / spiral1x)
# Written by Forsake2525 with Gemini AI  :)  see? AI is good for somethinng lol
set -Eeuo pipefail
IFS=$'\n\t'

# ==============================================================================
# CONFIGURATION
# ==============================================================================
VMX_PATH="/home/sx2cats/vmware/SpiralDebL64/SpiralDebL64.vmx"
VM_DIR="$(dirname "${VMX_PATH}")"
SSH_HOST="spiral1x"
REMOTE_REL_DIR="SpiralLinux-project-main/SpiralLinux-Cinnamon"
LOCAL_STAGE_DIR="/home/sx2cats/spiral-stage" # Optional local overrides to sync up
LOCAL_OUT_DIR="/home/sx2cats/ISOs"
VENTOY_DIR="/media/sx2cats/Ventoy"          # Fallback auto-scan checks /media & /mnt
LOG_DIR="/home/sx2cats/logs/spiral-build"

BOOT_TIMEOUT_SEC=180
SSH_POLL_SEC=3
# ==============================================================================

DRY_RUN=0
KEEP_UP=0
SHOULD_SHUTDOWN=0
BUILD_MODE="i"                              # i = ISO image (-i), d = HDD image (-d)
NEW_NAME=""
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "${LOG_DIR}" "${LOCAL_OUT_DIR}"
LOG_FILE="${LOG_DIR}/build-${TIMESTAMP}.log"

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "${LOG_FILE}"; }
warn() { printf '[%s] WARN: %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "${LOG_FILE}" >&2; }
die()  {
    printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "${LOG_FILE}" >&2
    notify_user "Spiral Build FAILED" "$*"
    exit 1
}

notify_user() {
    local title="$1" body="$2"
    printf '\a'
    if command -v notify-send >/dev/null 2>&1 && [[ -n "${DISPLAY:-}" ]]; then
        notify-send -u normal "${title}" "${body}" || true
    fi
}

run_cmd() {
    if (( DRY_RUN )); then
        log "[DRY-RUN] $*"
        return 0
    fi
    "$@"
}

# Prevent overlapping runs
LOCK_FILE="/tmp/spiral-build-$(id -u).lock"
exec 9>"${LOCK_FILE}"
flock -n 9 || die "Another spiral-build instance is already running."

vm_is_running() {
    vmrun list 2>/dev/null | grep -Fqx "${VMX_PATH}"
}

ssh_is_ready() {
    ssh -o BatchMode=yes -o ConnectTimeout=4 "${SSH_HOST}" 'true' >/dev/null 2>&1
}

cleanup_on_exit() {
    local rc=$?
    if (( SHOULD_SHUTDOWN )) && (( ! KEEP_UP )); then
        log "Auto-teardown triggered (exit code ${rc})..."
        vm_down || warn "VM teardown reported a non-zero exit."
    fi
}
trap cleanup_on_exit EXIT

find_ventoy_mount() {
    if mountpoint -q "${VENTOY_DIR}" 2>/dev/null; then
        printf '%s\n' "${VENTOY_DIR}"
        return 0
    fi
    local candidate
    for candidate in "/media/${USER}"/* /mnt/*; do
        if [[ -d "${candidate}" ]] && mountpoint -q "${candidate}" 2>/dev/null; then
            if [[ "${candidate,,}" == *ventoy* ]] || [[ -d "${candidate}/ventoy" ]]; then
                printf '%s\n' "${candidate}"
                return 0
            fi
        fi
    done
    return 1
}

vm_up() {
    if vm_is_running; then
        log "VM already running: ${VMX_PATH}"
    else
        if ! pgrep -af "vmware-vmx.*SpiralDebL64.vmx" >/dev/null 2>&1; then
            if compgen -G "${VM_DIR}/*.lck" >/dev/null; then
                log "Sweeping stale VMware .lck directories..."
                run_cmd rm -rf "${VM_DIR}"/*.lck
            fi
        fi
        log "Starting headless VM: ${VMX_PATH}"
        run_cmd vmrun -T ws start "${VMX_PATH}" nogui
    fi

    (( DRY_RUN )) && return 0

    log "Waiting up to ${BOOT_TIMEOUT_SEC}s for SSH on ${SSH_HOST}..."
    local elapsed=0
    until ssh_is_ready; do
        (( elapsed >= BOOT_TIMEOUT_SEC )) && die "Timed out waiting for SSH on ${SSH_HOST}."
        sleep "${SSH_POLL_SEC}"
        elapsed=$(( elapsed + SSH_POLL_SEC ))
    done
    log "SSH ready on ${SSH_HOST} (${elapsed}s)."
}

vm_down() {
    if ! vm_is_running; then
        log "VM already powered off."
        return 0
    fi

    if ssh_is_ready; then
        log "Sending clean poweroff over SSH to ${SSH_HOST}..."
        run_cmd ssh -o BatchMode=yes "${SSH_HOST}" 'sudo poweroff' || true
    else
        log "SSH unavailable; sending vmrun soft stop..."
        run_cmd vmrun -T ws stop "${VMX_PATH}" soft || true
    fi

    (( DRY_RUN )) && return 0

    local waited=0
    while vm_is_running; do
        if (( waited >= 60 )); then
            warn "Graceful shutdown exceeded 60s; forcing hard stop."
            vmrun -T ws stop "${VMX_PATH}" hard || true
            break
        fi
        sleep 2
        waited=$(( waited + 2 ))
    done
    log "VM stopped cleanly."
}

sync_stage() {
    if [[ ! -d "${LOCAL_STAGE_DIR}" ]]; then
        log "No local staging dir (${LOCAL_STAGE_DIR}); skipping sync."
        return 0
    fi
    log "Syncing ${LOCAL_STAGE_DIR}/ -> ${SSH_HOST}:~/${REMOTE_REL_DIR}/"
    run_cmd rsync -avh --itemize-changes "${LOCAL_STAGE_DIR}/" "${SSH_HOST}:${REMOTE_REL_DIR}/"
}

remote_build() {
    log "Launching unattended 'sudo ./spiral -${BUILD_MODE}' on ${SSH_HOST}..."
    if (( DRY_RUN )); then
        log "[DRY-RUN] ssh ${SSH_HOST} 'cd ~/${REMOTE_REL_DIR} && sudo ./spiral -${BUILD_MODE}'"
        return 0
    fi

    ssh -o BatchMode=yes "${SSH_HOST}" \
        "REL_DIR=$(printf '%q' "${REMOTE_REL_DIR}") MODE=$(printf '%q' "${BUILD_MODE}") NEW_NAME=$(printf '%q' "${NEW_NAME}") bash -s" <<'EOF' | tee -a "${LOG_FILE}"
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
cd "${HOME}/${REL_DIR}"

if [[ -n "${NEW_NAME}" ]]; then
    sed -i "s|^NAME=.*|NAME=\"${NEW_NAME}\"|" ./spiral
    echo ">>> Updated NAME in ./spiral to: ${NEW_NAME}"
fi

BUILD_NAME="$(grep -m1 '^NAME=' ./spiral | cut -d'"' -f2)"
[[ -n "${BUILD_NAME}" ]] || { echo "Could not parse NAME from ./spiral" >&2; exit 1; }

echo ">>> Starting ./spiral -${MODE} for ${BUILD_NAME}..."
sudo ./spiral "-${MODE}"

if [[ "${MODE}" == "i" ]]; then
    ISO_FILE="${BUILD_NAME}_x86-64.iso"
    PKG_FILE="${BUILD_NAME}_x86-64.packages"
    [[ -s "${ISO_FILE}" ]] || { echo "Build failed: ${ISO_FILE} missing or empty." >&2; exit 1; }
    [[ -s "${PKG_FILE}" ]] || { echo "Build failed: ${PKG_FILE} missing or empty." >&2; exit 1; }
    sha256sum "${ISO_FILE}" "${PKG_FILE}" > "${BUILD_NAME}_x86-64.sha256"
    echo ">>> Build verified: ${ISO_FILE} ($(du -h "${ISO_FILE}" | cut -f1))"
fi
EOF
}

pull_iso() {
    log "Reading build NAME from ${SSH_HOST}:~/${REMOTE_REL_DIR}/spiral..."
    if (( DRY_RUN )); then
        log "[DRY-RUN] rsync .iso + .packages + .sha256 -> ${LOCAL_OUT_DIR}/ and verify sha256sum -c"
        return 0
    fi

    local build_name
    build_name="$(ssh -o BatchMode=yes "${SSH_HOST}" \
        "grep -m1 '^NAME=' \"\${HOME}/$(printf '%q' "${REMOTE_REL_DIR}")/spiral\" | cut -d'\"' -f2")"
    [[ -n "${build_name}" ]] || die "Could not determine NAME from remote ./spiral."

    local iso_file="${build_name}_x86-64.iso"
    local pkg_file="${build_name}_x86-64.packages"
    local sha_file="${build_name}_x86-64.sha256"
    local tmp_dir="${LOCAL_OUT_DIR}/.incoming-${TIMESTAMP}"
    mkdir -p "${tmp_dir}"

    log "Pulling ${iso_file}, ${pkg_file}, and ${sha_file}..."
    rsync -avh --progress \
        "${SSH_HOST}:${REMOTE_REL_DIR}/${iso_file}" \
        "${SSH_HOST}:${REMOTE_REL_DIR}/${pkg_file}" \
        "${SSH_HOST}:${REMOTE_REL_DIR}/${sha_file}" \
        "${tmp_dir}/" | tee -a "${LOG_FILE}"

    log "Verifying SHA-256 checksums locally..."
    ( cd "${tmp_dir}" && sha256sum -c "${sha_file}" ) | tee -a "${LOG_FILE}" \
        || { rm -rf "${tmp_dir}"; die "SHA-256 mismatch on ${build_name}; aborted overwrite."; }

    # Rotate previous good artifacts instead of clobbering
    local f
    for f in "${iso_file}" "${pkg_file}" "${sha_file}"; do
        [[ -f "${LOCAL_OUT_DIR}/${f}" ]] && mv -f "${LOCAL_OUT_DIR}/${f}" "${LOCAL_OUT_DIR}/${f}.prev"
        mv -f "${tmp_dir}/${f}" "${LOCAL_OUT_DIR}/${f}"
    done
    rmdir "${tmp_dir}"
    log "Verified ISO promoted to ${LOCAL_OUT_DIR}/${iso_file}"

    local ventoy_mnt
    if ventoy_mnt="$(find_ventoy_mount)"; then
        log "Ventoy drive detected at ${ventoy_mnt}; copying ${iso_file}..."
        rsync -avh --inplace "${LOCAL_OUT_DIR}/${iso_file}" "${ventoy_mnt}/" | tee -a "${LOG_FILE}"
        sync
        log "Ventoy updated at ${ventoy_mnt}/${iso_file}"
    else
        log "Ventoy drive not mounted; skipping USB/SATA copy."
    fi
}

status_check() {
    if vm_is_running; then
        log "VM state: RUNNING (${VMX_PATH})"
        if ssh_is_ready; then
            local cur_name
            cur_name="$(ssh -o BatchMode=yes "${SSH_HOST}" \
                "grep -m1 '^NAME=' \"\${HOME}/$(printf '%q' "${REMOTE_REL_DIR}")/spiral\" | cut -d'\"' -f2" || true)"
            log "SSH state: READY (${SSH_HOST}) | Active NAME: ${cur_name:-unknown}"
        else
            log "SSH state: UNREACHABLE"
        fi
    else
        log "VM state: STOPPED"
    fi
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [options] <action>

Actions:
  all      Boot VM -> sync stage -> ./spiral -i -> verify & pull -> power off VM
  up       Boot headless VM (sweeping stale locks if stopped) and wait for SSH
  sync     Sync ${LOCAL_STAGE_DIR} to ${SSH_HOST}:~/${REMOTE_REL_DIR}
  build    Run unattended 'sudo ./spiral -i' (or -d) and generate SHA-256 manifest
  pull     Pull ISO + .packages, verify SHA-256, rotate .prev, copy to Ventoy if mounted
  down     Cleanly shut down VM
  status   Report VM state, SSH readiness, and active NAME in ./spiral

Options:
  --name <NAME>   Update NAME="..." inside ./spiral before building
  --hdd           Pass -d instead of -i to ./spiral
  --keep-up       Leave VM running after 'all' completes
  --dry-run       Print actions without modifying VM state or files
EOF
}

ACTION=""
while (( $# > 0 )); do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --keep-up) KEEP_UP=1 ;;
        --hdd)     BUILD_MODE="d" ;;
        --name)    shift; [[ $# -gt 0 ]] || die "--name requires a value"; NEW_NAME="$1" ;;
        -h|--help) usage; exit 0 ;;
        all|up|sync|build|pull|down|status) ACTION="$1" ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done

[[ -n "${ACTION}" ]] || { usage; exit 1; }

case "${ACTION}" in
    status) status_check ;;
    up)     vm_up ;;
    sync)   sync_stage ;;
    build)  remote_build ;;
    pull)   pull_iso ;;
    down)   vm_down ;;
    all)
        SHOULD_SHUTDOWN=1
        vm_up
        sync_stage
        remote_build
        [[ "${BUILD_MODE}" == "i" ]] && pull_iso
        notify_user "Spiral ISO Build Complete" "Verified build ready in ${LOCAL_OUT_DIR}"
        log "Full unattended pipeline finished successfully."
        ;;
esac

exit ; 

