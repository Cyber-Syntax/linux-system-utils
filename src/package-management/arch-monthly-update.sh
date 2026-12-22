#!/usr/bin/env bash
set -Eeuo pipefail

REFRESH_KEYS=1

usage() {
  cat <<'EOF'
Usage: arch-monthly-update.sh [options]

Options:
  --skip-key-refresh   Skip pacman-key --refresh-keys
  -h, --help           Show this help
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# Parse arguments
while (($#)); do
  case "$1" in
  --skip-key-refresh)
    REFRESH_KEYS=0
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    die "Unknown option: $1"
    ;;
  esac
  shift
done

SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"

# Request root privileges
if ((EUID != 0)); then
  command -v sudo >/dev/null 2>&1 ||
    die "sudo is not installed."

  sudo_args=()
  ((REFRESH_KEYS)) || sudo_args+=(--skip-key-refresh)

  exec sudo -- bash "$SCRIPT_PATH" "${sudo_args[@]}"
fi

# Check required commands
command -v pacman >/dev/null 2>&1 ||
  die "pacman not found."

command -v pacman-key >/dev/null 2>&1 ||
  die "pacman-key not found."

[[ -r /etc/os-release ]] ||
  die "/etc/os-release not found."

# Refuse to run alongside another package operation
[[ ! -e /var/lib/pacman/db.lck ]] ||
  die "Pacman database is locked. Check for another running pacman process."

# Detect distribution
# shellcheck disable=SC1091
source /etc/os-release

case "${ID:-}" in
arch | cachyos) ;;
*)
  case " ${ID_LIKE:-} " in
  *" arch "*) ;;
  *)
    die "Unsupported distribution: ${ID:-unknown}"
    ;;
  esac
  ;;
esac

# Select appropriate keyring packages
KEYRINGS=(archlinux-keyring)

if [[ "${ID:-}" == "cachyos" ]]; then
  KEYRINGS+=(cachyos-keyring)
elif command -v pacman-conf >/dev/null 2>&1 &&
  pacman-conf --repo-list 2>/dev/null |
  grep -Eq '^cachyos'; then
  KEYRINGS+=(cachyos-keyring)
fi

# Error handling
trap '
    rc=$?
    printf "\nERROR: Command failed at line %s (exit code %s): %s\n" \
        "$LINENO" "$rc" "$BASH_COMMAND" >&2
    exit "$rc"
' ERR

trap 'echo "Interrupted. Stopping."; exit 130' INT
trap 'echo "Terminated. Stopping."; exit 143' TERM

echo "======================================"
echo "       ARCH / CACHYOS UPDATER"
echo "======================================"

echo "Distribution: ${PRETTY_NAME:-${ID:-unknown}}"
echo "Keyrings: ${KEYRINGS[*]}"

# Step 1: Refresh databases and update keyrings
echo
echo "[1/3] Refreshing databases and updating keyrings..."

pacman -Syy --needed "${KEYRINGS[@]}"

# Step 2: Refresh GPG keys
if ((REFRESH_KEYS)); then
  echo
  echo "[2/3] Refreshing GPG keys..."
  echo "This may take several minutes."

  if pacman-key --refresh-keys; then
    echo "GPG key refresh completed."
  else
    echo "WARNING: GPG key refresh failed."
    echo "Continuing because keyring packages were updated."
  fi
else
  echo
  echo "[2/3] Skipping GPG key refresh."
fi

# Step 3: Full system upgrade
echo
echo "[3/3] Performing full system upgrade..."

pacman -Syu

echo
echo "======================================"
echo "       UPDATE COMPLETED!"
echo "======================================"
echo "Review the pacman output."
echo "Reboot if required by updated packages."
