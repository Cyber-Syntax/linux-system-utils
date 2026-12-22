#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# LINUX BENCHMARK SUITE
# Fedora vs CachyOS | Lenovo ThinkPad E15 | Intel i5-1335U
# Bash only; no Python dependency.
# ============================================================

# Edit this URL to use the same YouTube video on both distros.
YOUTUBE_URL="https://www.youtube.com/watch?v=pb-j3svRQLI"

# Battery test duration: default 5 minutes; optionally pass 1 or 15.
DURATION="${1:-5}"
SAMPLE_INTERVAL=10
VIDEO_HEIGHT=1440

# Fixed performance workload: identical in AC and battery sessions.
CPU_BENCH_SECONDS=30
RAM_TOTAL_SIZE="1G"
FIO_SIZE="1G"
FIO_RANDOM_SECONDS=30
MIN_FREE_KB=$((2 * 1024 * 1024)) # 2 GiB

BASE_DIR="$HOME/linux-bench-results"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
OUT=""
REPORT=""
BAT=""
MPV_PID=""

# ---------- General helpers ----------

info() { printf '\n\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
error() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; }

pause_for_enter() {
  local prompt="${1:-Press ENTER to continue...}"
  read -r -p "$prompt" _ || true
}

cleanup() {
  if [[ -n "$MPV_PID" ]] && kill -0 "$MPV_PID" 2>/dev/null; then
    kill "$MPV_PID" 2>/dev/null || true
    wait "$MPV_PID" 2>/dev/null || true
  fi
  MPV_PID=""
}

on_signal() {
  cleanup
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM

if [[ ! "$DURATION" =~ ^(1|5|15)$ ]]; then
  echo "Usage: ./linux-bench.sh [1|5|15]"
  echo "Default duration: 5 minutes (for battery consumption tests)."
  exit 1
fi

# ---------- Distribution and package management ----------

OS_ID="unknown"
OS_NAME="Unknown Linux"
OS_ID_LIKE=""
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_NAME="${PRETTY_NAME:-${NAME:-Unknown Linux}}"
  OS_ID_LIKE="${ID_LIKE:-}"
fi

PKG_MANAGER=""
case "$OS_ID" in
  fedora)
    PKG_MANAGER="dnf"
    REQUIRED_PACKAGES=(sysbench fio fio-engine-libaio libaio mpv yt-dlp nodejs ffmpeg-free lm_sensors pciutils)
    ;;
  cachyos|arch|endeavouros|manjaro)
    PKG_MANAGER="pacman"
    REQUIRED_PACKAGES=(sysbench fio libaio mpv yt-dlp yt-dlp-ejs deno ffmpeg lm_sensors pciutils)
    ;;
  *)
    if [[ "$OS_ID_LIKE" == *arch* ]] && command -v pacman >/dev/null 2>&1; then
      PKG_MANAGER="pacman"
      REQUIRED_PACKAGES=(sysbench fio libaio mpv yt-dlp yt-dlp-ejs deno ffmpeg lm_sensors pciutils)
    elif [[ "$OS_ID_LIKE" == *fedora* ]] && command -v dnf >/dev/null 2>&1; then
      PKG_MANAGER="dnf"
      REQUIRED_PACKAGES=(sysbench fio fio-engine-libaio libaio mpv yt-dlp nodejs ffmpeg-free lm_sensors pciutils)
    fi
    ;;
esac

REQUIRED_COMMANDS=(sysbench fio mpv yt-dlp lscpu lsblk sensors lspci ffmpeg)
MISSING_COMMANDS=()
JS_RUNTIME=""

check_missing_commands() {
  MISSING_COMMANDS=()
  JS_RUNTIME=""
  local c node_major
  for c in "${REQUIRED_COMMANDS[@]}"; do
    command -v "$c" >/dev/null 2>&1 || MISSING_COMMANDS+=("$c")
  done
  if command -v deno >/dev/null 2>&1; then
    local deno_version deno_major deno_minor
    deno_version="$(deno --version 2>/dev/null | awk 'NR==1 {print $2}')"
    deno_major="${deno_version%%.*}"
    deno_minor="${deno_version#*.}"
    deno_minor="${deno_minor%%.*}"
    if [[ "$deno_major" =~ ^[0-9]+$ && "$deno_minor" =~ ^[0-9]+$ ]] && \
       { ((deno_major > 2)) || ((deno_major == 2 && deno_minor >= 3)); }; then
      JS_RUNTIME="deno"
    fi
  fi
  if [[ -z "$JS_RUNTIME" ]] && command -v node >/dev/null 2>&1; then
    node_major="$(node --version 2>/dev/null | sed -E 's/^v?([0-9]+).*/\1/' || true)"
    if [[ "$node_major" =~ ^[0-9]+$ ]] && ((node_major >= 22)); then
      JS_RUNTIME="node"
    fi
  fi
  [[ -n "$JS_RUNTIME" ]] || MISSING_COMMANDS+=("supported-js-runtime (Deno 2.3+ or Node.js 22+)")
}

install_dependencies_if_needed() {
  check_missing_commands
  if ((${#MISSING_COMMANDS[@]} == 0)); then
    return 0
  fi

  echo "Detected OS: $OS_NAME"
  echo "Missing commands: ${MISSING_COMMANDS[*]}"

  if [[ -z "$PKG_MANAGER" ]]; then
    error "This script can automatically install packages only with dnf or pacman."
    echo "Install these tools manually: ${MISSING_COMMANDS[*]}"
    return 1
  fi

  echo
  echo "Package manager: $PKG_MANAGER"
  echo "Packages to install: ${REQUIRED_PACKAGES[*]}"
  echo "The package manager may install additional dependencies."
  echo
  read -r -p "Install missing benchmark dependencies now? [y/N] " answer || answer=""
  case "$answer" in
    y|Y|yes|YES|Yes) ;;
    *)
      warn "Installation declined. No benchmark has been started."
      echo "Install the required packages and run the script again."
      return 1
      ;;
  esac

  if ((EUID == 0)); then
    if [[ "$PKG_MANAGER" == "dnf" ]]; then
      dnf install -y "${REQUIRED_PACKAGES[@]}"
    else
      pacman -S --needed "${REQUIRED_PACKAGES[@]}"
    fi
  else
    if ! command -v sudo >/dev/null 2>&1; then
      error "sudo was not found. Install the packages as an administrator."
      return 1
    fi
    sudo -v
    if [[ "$PKG_MANAGER" == "dnf" ]]; then
      sudo dnf install -y "${REQUIRED_PACKAGES[@]}"
    else
      sudo pacman -S --needed "${REQUIRED_PACKAGES[@]}"
    fi
  fi

  check_missing_commands
  if ((${#MISSING_COMMANDS[@]} > 0)); then
    error "Some commands are still unavailable: ${MISSING_COMMANDS[*]}"
    if [[ "$PKG_MANAGER" == "dnf" ]]; then
      echo "On Fedora, mpv/yt-dlp availability can depend on enabled repositories (for example RPM Fusion)."
    fi
    return 1
  fi
}

install_dependencies_if_needed || exit 1

# ---------- Output and system information ----------

create_output_dir() {
  local suffix="$1"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  OUT="$BASE_DIR/${stamp}-${suffix}"
  mkdir -p "$OUT"
  REPORT="$OUT/report.txt"
  # All normal output is both displayed and saved; stdin remains available for prompts.
  exec > >(tee -a "$REPORT") 2>&1
}

get_power_profile() {
  if command -v powerprofilesctl >/dev/null 2>&1; then
    powerprofilesctl get 2>/dev/null || echo "unavailable"
  else
    echo "powerprofilesctl not installed"
  fi
}

get_ac_state() {
  # Output: online, offline, or unknown.
  local p type online found=0 active=0
  for p in /sys/class/power_supply/*; do
    [[ -d "$p" ]] || continue
    type=""
    [[ -r "$p/type" ]] && type="$(<"$p/type")"
    [[ "$type" == "Mains" ]] || continue
    [[ -r "$p/online" ]] || continue
    found=1
    online="$(<"$p/online")"
    [[ "$online" == "1" ]] && active=1
  done
  if ((active)); then
    echo "online"
  elif ((found)); then
    echo "offline"
  else
    echo "unknown"
  fi
}

find_battery() {
  local p
  BAT=""
  for p in /sys/class/power_supply/BAT*; do
    [[ -d "$p" ]] || continue
    BAT="$p"
    return 0
  done
  return 1
}

get_battery_capacity() {
  if [[ -n "$BAT" && -r "$BAT/capacity" ]]; then
    cat "$BAT/capacity"
  else
    echo "NA"
  fi
}

get_battery_status() {
  if [[ -n "$BAT" && -r "$BAT/status" ]]; then
    cat "$BAT/status"
  else
    echo "Unknown"
  fi
}

get_energy_wh() {
  local charge voltage
  if [[ -r "$BAT/energy_now" ]]; then
    awk '{printf "%.6f", $1/1000000}' "$BAT/energy_now"
  elif [[ -r "$BAT/charge_now" && -r "$BAT/voltage_now" ]]; then
    charge="$(<"$BAT/charge_now")"
    voltage="$(<"$BAT/voltage_now")"
    awk -v c="$charge" -v v="$voltage" 'BEGIN {printf "%.6f", c*v/1000000000000}'
  else
    echo "NA"
  fi
}

get_power_w() {
  local current voltage
  if [[ -r "$BAT/power_now" ]]; then
    awk '{v=$1/1000000; if (v<0) v=-v; printf "%.6f", v}' "$BAT/power_now"
  elif [[ -r "$BAT/current_now" && -r "$BAT/voltage_now" ]]; then
    current="$(<"$BAT/current_now")"
    voltage="$(<"$BAT/voltage_now")"
    awk -v c="$current" -v v="$voltage" 'BEGIN {w=c*v/1000000000000; if (w<0) w=-w; printf "%.6f", w}'
  else
    echo "NA"
  fi
}

system_snapshot() {
  local file="$1"
  {
    echo "LINUX BENCHMARK SUITE"
    echo "Date: $(date --iso-8601=seconds)"
    echo "OS: $OS_NAME"
    echo "Kernel: $(uname -r)"
    echo "Power source: $(get_ac_state)"
    echo "Battery status: $(get_battery_status)"
    echo "Battery capacity: $(get_battery_capacity)%"
    echo "Power profile: $(get_power_profile)"
    echo
    echo "===== /etc/os-release ====="
    cat /etc/os-release 2>/dev/null || true
    echo
    echo "===== CPU ====="
    lscpu
    echo
    echo "===== MEMORY ====="
    free -h
    echo
    echo "===== STORAGE ====="
    lsblk -o NAME,MODEL,SIZE,ROTA,TRAN,FSTYPE,MOUNTPOINTS
    echo
    echo "===== GPU ====="
    lspci -nnk | grep -A3 -Ei 'VGA|3D|Display' || true
    echo
    echo "===== SENSORS ====="
    sensors 2>/dev/null || true
    echo
    echo "===== VERSIONS ====="
    sysbench --version
    fio --version
    mpv --version | head -n 2
    yt-dlp --version
    ffmpeg -version | head -n 2
    if [[ "$JS_RUNTIME" == "deno" ]]; then
      deno --version | head -n 1
    elif [[ "$JS_RUNTIME" == "node" ]]; then
      node --version
    fi
    echo
    echo "===== BATTERY SYSFS ====="
    if [[ -n "$BAT" ]]; then
      echo "Battery path: $BAT"
      for f in manufacturer model_name serial_number energy_full energy_full_design voltage_min_design; do
        if [[ -r "$BAT/$f" ]]; then
          printf '%s: ' "$f"
          cat "$BAT/$f"
        fi
      done
    else
      echo "Battery path not found"
    fi
  } > "$file"
}

start_session() {
  local name="$1"
  create_output_dir "$name"
  find_battery || true
  echo "============================================================"
  echo "LINUX BENCHMARK SUITE — $name"
  echo "Date: $(date)"
  echo "OS: $OS_NAME"
  echo "Battery test duration setting: $DURATION minute(s)"
  echo "Power source detected: $(get_ac_state)"
  echo "Power profile: $(get_power_profile)"
  echo "Output directory: $OUT"
  echo "============================================================"
  system_snapshot "$OUT/system-info.txt"
  cat "$OUT/system-info.txt"
}

# ---------- Power-state checks ----------

require_ac_power() {
  local state
  state="$(get_ac_state)"
  if [[ "$state" == "offline" ]]; then
    error "AC adapter does not appear to be connected. Connect the charger first."
    return 1
  elif [[ "$state" == "unknown" ]]; then
    warn "AC adapter state could not be detected automatically."
    read -r -p "Confirm that the AC adapter is connected [y/N]: " answer || answer=""
    [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" || "$answer" == "YES" ]]
  else
    echo "AC adapter detected."
  fi
}

require_battery_power() {
  local state status capacity
  find_battery || { error "Battery was not found under /sys/class/power_supply/."; return 1; }
  state="$(get_ac_state)"
  status="$(get_battery_status)"
  capacity="$(get_battery_capacity)"

  if [[ "$state" == "online" ]]; then
    error "AC adapter is connected. Disconnect it before this battery test."
    return 1
  fi
  if [[ "$status" != "Discharging" ]]; then
    error "Battery status is '$status', not 'Discharging'. Unplug AC and check again."
    return 1
  fi
  if [[ "$capacity" =~ ^[0-9]+$ ]] && ((capacity < 15)); then
    warn "Battery level is only ${capacity}%. This may be too low for a full test."
    read -r -p "Continue anyway [y/N]? " answer || answer=""
    [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" || "$answer" == "YES" ]] || return 1
  fi
  echo "Battery mode confirmed: ${capacity}% — $status"
}

# ---------- Fixed performance benchmark ----------

run_performance_benchmarks() {
  local free_kb
  free_kb="$(df -Pk "$OUT" | awk 'NR==2 {print $4}')"
  if [[ "$free_kb" =~ ^[0-9]+$ ]] && ((free_kb < MIN_FREE_KB)); then
    error "At least 2 GiB of free space is recommended for the SSD test."
    return 1
  fi

  echo
  info "CPU SINGLE-CORE BENCHMARK — ${CPU_BENCH_SECONDS}s"
  sysbench cpu --threads=1 --time="$CPU_BENCH_SECONDS" --cpu-max-prime=20000 run \
    | tee "$OUT/cpu-single.txt"

  echo
  info "CPU MULTI-CORE BENCHMARK — ${CPU_BENCH_SECONDS}s"
  sysbench cpu --threads="$(nproc)" --time="$CPU_BENCH_SECONDS" --cpu-max-prime=20000 run \
    | tee "$OUT/cpu-multi.txt"

  echo
  info "RAM BENCHMARK — ${RAM_TOTAL_SIZE}"
  sysbench memory \
    --memory-block-size=1M \
    --memory-total-size="$RAM_TOTAL_SIZE" \
    --memory-oper=write \
    --memory-access-mode=seq \
    --threads="$(nproc)" \
    run | tee "$OUT/memory.txt"

  echo
  info "SSD SEQUENTIAL WRITE — ${FIO_SIZE}"
  local testfile="$OUT/fio-test.bin"
  fio --name=seq-write --filename="$testfile" --size="$FIO_SIZE" \
    --rw=write --bs=1M --direct=1 --ioengine=libaio --iodepth=1 \
    --group_reporting --output-format=normal --output="$OUT/fio-write.txt"
  cat "$OUT/fio-write.txt"

  echo
  info "SSD SEQUENTIAL READ — ${FIO_SIZE}"
  fio --name=seq-read --filename="$testfile" --size="$FIO_SIZE" \
    --rw=read --bs=1M --direct=1 --ioengine=libaio --iodepth=1 \
    --group_reporting --output-format=normal --output="$OUT/fio-read.txt"
  cat "$OUT/fio-read.txt"

  echo
  info "SSD RANDOM 4K MIXED READ/WRITE — ${FIO_RANDOM_SECONDS}s"
  fio --name=random-4k --filename="$testfile" --size="$FIO_SIZE" \
    --rw=randrw --rwmixread=70 --bs=4k --direct=1 --ioengine=libaio \
    --iodepth=16 --runtime="$FIO_RANDOM_SECONDS" --time_based \
    --group_reporting --output-format=normal --output="$OUT/fio-random.txt"
  cat "$OUT/fio-random.txt"
  rm -f "$testfile"

  {
    echo
    echo "===== SENSORS AFTER PERFORMANCE TEST ====="
    sensors 2>/dev/null || true
    echo
    echo "===== POWER PROFILE AFTER PERFORMANCE TEST ====="
    get_power_profile
  } >> "$OUT/system-info.txt"

  echo
  echo "Performance results saved in: $OUT"
}

# ---------- Battery drain measurement ----------

init_battery_summary() {
  local summary="$OUT/battery-summary.csv"
  if [[ ! -e "$summary" ]]; then
    echo "test,elapsed_seconds,start_capacity,end_capacity,start_energy_wh,end_energy_wh,average_sampled_power_w,average_energy_drop_power_w" > "$summary"
  fi
}

battery_test() {
  local name="$1"
  local csv="$OUT/${name}.csv"
  local required_pid="${2:-}"
  local start_time end_time elapsed total
  local start_energy end_energy start_capacity end_capacity
  local power_sum="0" power_count=0 avg_power="NA" energy_power="NA"
  local ts cap energy power status remaining

  require_battery_power || return 1
  total=$((DURATION * 60))

  echo
  info "BATTERY DRAIN TEST: $name (${DURATION} minute(s))"
  echo "Keep brightness, refresh rate, Wi-Fi and Bluetooth consistent between Fedora and CachyOS."
  echo "Battery start: $(get_battery_capacity)% | Energy: $(get_energy_wh) Wh"

  echo "timestamp,elapsed_seconds,capacity_percent,energy_wh,power_w,status" > "$csv"
  start_time="$(date +%s)"
  start_energy="$(get_energy_wh)"
  start_capacity="$(get_battery_capacity)"

  while :; do
    if [[ -n "$required_pid" ]] && ! kill -0 "$required_pid" 2>/dev/null; then
      error "The video player exited during the battery test. See mpv.log."
      return 1
    fi

    end_time="$(date +%s)"
    elapsed=$((end_time - start_time))
    if ((elapsed >= total)); then
      break
    fi

    ts="$(date --iso-8601=seconds)"
    cap="$(get_battery_capacity)"
    energy="$(get_energy_wh)"
    power="$(get_power_w)"
    status="$(get_battery_status)"
    echo "$ts,$elapsed,$cap,$energy,$power,$status" >> "$csv"

    if [[ "$power" != "NA" ]]; then
      power_sum="$(awk -v a="$power_sum" -v b="$power" 'BEGIN {printf "%.8f", a+b}')"
      power_count=$((power_count + 1))
    fi

    printf '\r%-20s | %02d:%02d / %02d:%02d | Battery %s%% | %s W' \
      "$name" "$((elapsed / 60))" "$((elapsed % 60))" \
      "$((total / 60))" "$((total % 60))" "$cap" "$power"

    remaining=$((total - elapsed))
    if ((remaining < SAMPLE_INTERVAL)); then
      sleep "$remaining"
    else
      sleep "$SAMPLE_INTERVAL"
    fi
  done

  end_time="$(date +%s)"
  elapsed=$((end_time - start_time))
  end_energy="$(get_energy_wh)"
  end_capacity="$(get_battery_capacity)"
  ts="$(date --iso-8601=seconds)"
  cap="$end_capacity"
  energy="$end_energy"
  power="$(get_power_w)"
  status="$(get_battery_status)"
  echo "$ts,$elapsed,$cap,$energy,$power,$status" >> "$csv"
  printf '\n'

  if ((power_count > 0)); then
    avg_power="$(awk -v s="$power_sum" -v n="$power_count" 'BEGIN {printf "%.3f", s/n}')"
  fi
  if [[ "$start_energy" != "NA" && "$end_energy" != "NA" ]]; then
    energy_power="$(awk -v a="$start_energy" -v b="$end_energy" -v t="$elapsed" \
      'BEGIN {if (t>0) printf "%.3f", (a-b)*3600/t; else print "NA"}')"
  fi

  echo "RESULT: $name"
  echo "Start battery: ${start_capacity}%"
  echo "End battery: ${end_capacity}%"
  echo "Start energy: ${start_energy} Wh"
  echo "End energy: ${end_energy} Wh"
  echo "Elapsed: ${elapsed} seconds"
  echo "Average sampled power: ${avg_power} W"
  echo "Average power from energy change: ${energy_power} W"
  echo "CSV: $csv"

  init_battery_summary
  echo "$name,$elapsed,$start_capacity,$end_capacity,$start_energy,$end_energy,$avg_power,$energy_power" >> "$OUT/battery-summary.csv"
}

run_idle_test() {
  echo
  info "IDLE BATTERY TEST"
  echo "1) Disconnect the AC adapter."
  echo "2) Close unnecessary applications."
  echo "3) Keep Wi-Fi enabled and brightness/refresh rate unchanged."
  echo "4) Do not touch the laptop during the measurement."
  pause_for_enter "When ready, press ENTER..."
  battery_test "battery-idle"
}

run_daily_test() {
  echo
  info "DAILY USAGE BATTERY TEST"
  echo "Disconnect the AC adapter before starting."
  echo "Use the laptop normally with your usual browser, terminal and editor."
  echo "Try to repeat the same workflow on Fedora and CachyOS."
  echo "Do not change brightness, refresh rate or wireless settings mid-test."
  pause_for_enter "When ready, press ENTER..."
  battery_test "battery-daily"
}

run_youtube_test() {
  echo
  info "YOUTUBE ${VIDEO_HEIGHT}P BATTERY TEST"
  if [[ -z "$YOUTUBE_URL" || "$YOUTUBE_URL" == *YOUR_VIDEO_ID* ]]; then
    error "Set YOUTUBE_URL near the top of this script first."
    return 1
  fi
  require_battery_power || return 1

  echo "Checking available YouTube formats..."
  echo "Starting playback with a maximum video height of ${VIDEO_HEIGHT}p."
  echo "JavaScript runtime detected for yt-dlp: ${JS_RUNTIME:-none}"
  echo "Hardware decoding requested: --hwdec=auto-safe"
  echo "Note: selected resolution and actual hardware decoding must be verified in mpv.log."

  local -a ytdlp_extra_args=()
  local -a mpv_ytdl_args=()
  if [[ "$JS_RUNTIME" == "node" ]]; then
    ytdlp_extra_args+=(--js-runtimes node)
    mpv_ytdl_args+=("--ytdl-raw-options=js-runtimes=node,remote-components=ejs:github")
  else
    mpv_ytdl_args+=("--ytdl-raw-options=remote-components=ejs:github")
  fi
  ytdlp_extra_args+=(--remote-components ejs:github)

  if ! yt-dlp "${ytdlp_extra_args[@]}" -F "$YOUTUBE_URL" > "$OUT/youtube-formats.txt" 2> "$OUT/yt-dlp-formats-error.txt"; then
    error "Could not retrieve YouTube formats. See $OUT/yt-dlp-formats-error.txt"
    return 1
  fi
  echo "Format list saved: $OUT/youtube-formats.txt"
  if grep -Eq '1440|2560x1440' "$OUT/youtube-formats.txt"; then
    echo "A 1440p format appears in the format list."
  else
    warn "No 1440p format was listed; playback may fall back to a lower resolution."
  fi

  mpv \
    --fullscreen \
    --loop-file=inf \
    --hwdec=auto-safe \
    "${mpv_ytdl_args[@]}" \
    --ytdl-format="bestvideo[height<=${VIDEO_HEIGHT}]+bestaudio/best[height<=${VIDEO_HEIGHT}]" \
    --log-file="$OUT/mpv.log" \
    --msg-level=all=info \
    "$YOUTUBE_URL" &
  MPV_PID=$!

  echo "Waiting 20 seconds for playback to initialize..."
  sleep 20
  if ! kill -0 "$MPV_PID" 2>/dev/null; then
    MPV_PID=""
    error "mpv exited before the battery measurement began. See $OUT/mpv.log"
    return 1
  fi

  echo "Playback process is running. Keep the video visible and do not pause it."
  pause_for_enter "Press ENTER to start battery sampling..."
  local result=0
  if battery_test "battery-youtube-1440p" "$MPV_PID"; then
    result=0
  else
    result=$?
  fi
  cleanup
  echo
  echo "Important mpv log lines (check actual resolution and hardware decoding):"
  if [[ -f "$OUT/mpv.log" ]]; then
    grep -Ei 'Using hardware decoding|VO:|Video:|hwdec|2560x1440|1440' "$OUT/mpv.log" | tail -n 40 || true
  fi
  return "$result"
}

run_full_battery_test() {
  info "FULL BATTERY TEST — IDLE, DAILY USAGE, YOUTUBE ${VIDEO_HEIGHT}P"
  echo "Each section runs for ${DURATION} minute(s)."
  echo "Total measurement time is approximately $((DURATION * 3)) minutes, plus setup and transitions."
  echo "The adapter must remain unplugged for all three tests."
  pause_for_enter "Disconnect AC, prepare the laptop, then press ENTER..."
  run_idle_test || return 1
  run_daily_test || return 1
  run_youtube_test || return 1
}

# ---------- Menu ----------

show_menu() {
  echo
  echo "================ LINUX BENCHMARK SUITE ================"
  echo "OS: $OS_NAME"
  echo "Battery-test duration: $DURATION minute(s) (default: 5)"
  echo
  echo "  1) AC Performance"
  echo "     CPU + RAM + SSD benchmark with charger connected"
  echo
  echo "  2) Battery Performance"
  echo "     CPU + RAM + SSD benchmark on battery"
  echo
  echo "  3) Battery Idle"
  echo "     Measure battery drain while idle"
  echo
  echo "  4) Battery Daily Usage"
  echo "     Measure battery drain during normal use"
  echo
  echo "  5) Battery YouTube 1440p"
  echo "     Measure battery drain during YouTube playback"
  echo
  echo "  6) Full Battery Test"
  echo "     Run 3, 4 and 5 sequentially"
  echo
  echo "  0) Exit"
  echo "========================================================"
}

while :; do
  show_menu
  read -r -p "Select a test [0-6]: " choice || choice="0"
  case "$choice" in
    1)
      start_session "ac-performance"
      if require_ac_power; then
        echo "AC performance session: benchmark run will not change your power profile."
        echo "Current power profile: $(get_power_profile)"
        pause_for_enter "Confirm AC is connected and close background workloads. Press ENTER..."
        if require_ac_power; then
          run_performance_benchmarks || warn "AC performance session did not complete successfully."
        fi
      fi
      ;;
    2)
      start_session "battery-performance"
      if require_battery_power; then
        echo "Battery performance session: power profile will not be changed automatically."
        echo "Current power profile: $(get_power_profile)"
        pause_for_enter "Confirm AC is disconnected and close background workloads. Press ENTER..."
        if require_battery_power; then
          run_performance_benchmarks || warn "Battery performance session did not complete successfully."
        fi
      fi
      ;;
    3)
      start_session "battery-idle"
      init_battery_summary
      run_idle_test || warn "Idle battery test did not complete successfully."
      ;;
    4)
      start_session "battery-daily"
      init_battery_summary
      run_daily_test || warn "Daily-use battery test did not complete successfully."
      ;;
    5)
      start_session "battery-youtube-1440p"
      init_battery_summary
      run_youtube_test || warn "YouTube battery test did not complete successfully."
      ;;
    6)
      start_session "battery-full"
      init_battery_summary
      run_full_battery_test || warn "Full battery test stopped before all sections completed."
      ;;
    0)
      echo "Exiting."
      break
      ;;
    *)
      warn "Invalid choice. Select a number from 0 to 6."
      ;;
  esac

  if [[ "$choice" =~ ^[1-6]$ ]]; then
    echo
    echo "Session finished. Results: $OUT"
    echo "Report: $REPORT"
    if [[ -f "$OUT/battery-summary.csv" ]]; then
      echo
      echo "Battery summary:"
      cat "$OUT/battery-summary.csv"
    fi
    pause_for_enter "Press ENTER to return to the menu..."
  fi
  cleanup
 done
