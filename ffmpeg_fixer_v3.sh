#!/bin/bash

# ============================================================
#  Video Repair Script v3 – Smart Sampling Edition
#  Stage 1: ffprobe container/index check    (~1s/file)
#  Stage 2: sampled decode – start+mid+end   (~3×30s/file)
#  Stage 3: repair + verify (only bad files)
#  State file: skip confirmed-OK files on rerun
# ============================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

# ── Defaults ─────────────────────────────────────────────────
MAX_WORKERS=4
SAMPLE_SECS=30        # seconds decoded per sample point
MID_SAMPLES=2         # number of extra mid-file sample points
DRY_RUN=false
CREATE_BACKUP=false   # off by default – 4.7TB, disk space matters
RESUME_LOG=""
SCAN_DIR="$(pwd)"
STATE_FILE="$(pwd)/video_scan_state.db"   # tracks already-checked files

usage() {
  echo -e "${BOLD}Usage:${NC} $0 [OPTIONS] [DIRECTORY]"
  echo ""
  echo "  -j NUM     Parallel workers              (default: $MAX_WORKERS)"
  echo "  -s SECS    Seconds decoded per sample    (default: $SAMPLE_SECS)"
  echo "  -m NUM     Extra mid-file sample points  (default: $MID_SAMPLES)"
  echo "  -n         Dry run – detect only"
  echo "  -b         Enable backups before repair  (default: off)"
  echo "  -r LOG     Resume: skip files in a previous .corrected log"
  echo "  -R         Reset state file (re-check all files)"
  echo "  -h         Help"
  exit 0
}

RESET_STATE=false
while getopts "j:s:m:nbrRh" opt; do
  case $opt in
    j) MAX_WORKERS="$OPTARG" ;;
    s) SAMPLE_SECS="$OPTARG" ;;
    m) MID_SAMPLES="$OPTARG" ;;
    n) DRY_RUN=true ;;
    b) CREATE_BACKUP=true ;;
    r) RESUME_LOG="$OPTARG" ;;
    R) RESET_STATE=true ;;
    h) usage ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$1" ] && SCAN_DIR="$1"

# ── Dependency check ─────────────────────────────────────────
for cmd in ffmpeg ffprobe flock bc; do
  if ! command -v "$cmd" &>/dev/null; then
    echo -e "${RED}[FATAL]${NC} '$cmd' not found in PATH."
    exit 1
  fi
done

# ── Setup ────────────────────────────────────────────────────
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
error_log="$(pwd)/video_repair_${TIMESTAMP}.log"
corrected_log="$(pwd)/video_repair_${TIMESTAMP}.corrected"
TMPDIR_WORK=$(mktemp -d /tmp/vid_repair_XXXXXX)

$RESET_STATE && rm -f "$STATE_FILE"
touch "$STATE_FILE"

# Locks
log_lock="$TMPDIR_WORK/log.lock"
corrected_lock="$TMPDIR_WORK/corrected.lock"
state_lock="$TMPDIR_WORK/state.lock"
touch "$log_lock" "$corrected_lock" "$state_lock"

# Counters
c_ok="$TMPDIR_WORK/c_ok"
c_repaired="$TMPDIR_WORK/c_repaired"
c_failed="$TMPDIR_WORK/c_failed"
c_skipped="$TMPDIR_WORK/c_skipped"
echo 0 | tee "$c_ok" "$c_repaired" "$c_failed" "$c_skipped" > /dev/null

export RED GREEN YELLOW BLUE MAGENTA CYAN BOLD NC
export TIMESTAMP error_log corrected_log TMPDIR_WORK
export DRY_RUN CREATE_BACKUP SAMPLE_SECS MID_SAMPLES STATE_FILE
export log_lock corrected_lock state_lock
export c_ok c_repaired c_failed c_skipped

cleanup() { rm -rf "$TMPDIR_WORK"; echo -e "\n${YELLOW}Cleanup done.${NC}"; }
trap cleanup EXIT INT TERM

# ── Load resume list ─────────────────────────────────────────
already_fixed_list="$TMPDIR_WORK/already_fixed.txt"
touch "$already_fixed_list"
export already_fixed_list
if [ -n "$RESUME_LOG" ] && [ -f "$RESUME_LOG" ]; then
  sed 's/^"//;s/"$//' "$RESUME_LOG" | grep -v '^Total' > "$already_fixed_list"
  echo -e "${YELLOW}Resume: $(wc -l < "$already_fixed_list") files will be skipped.${NC}"
fi

# ── Helpers ──────────────────────────────────────────────────
increment() {
  local f="$1"
  ( flock -x 9; echo $(( $(cat "$f") + 1 )) > "$f" ) 9>"${f}.lock"
}
export -f increment

log_block() {
  ( flock -x 9; for l in "$@"; do echo -e "$l" | tee -a "$error_log"; done ) 9>"$log_lock"
}
export -f log_block

# Mark file as checked-OK in state file
state_mark_ok() {
  ( flock -x 9; echo "$1" >> "$STATE_FILE" ) 9>"$state_lock"
}
export -f state_mark_ok

# Check if file is already confirmed-OK in state file
state_is_ok() {
  grep -qxF "$1" "$STATE_FILE" 2>/dev/null
}
export -f state_is_ok

# ── Stage 1: ffprobe container check ─────────────────────────
# Returns duration in seconds, or empty string on failure
probe_get_duration() {
  local f="$1"
  ffprobe -v error \
    -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 \
    "$f" 2>/dev/null
}
export -f probe_get_duration

probe_check() {
  local f="$1"
  # Must have at least one video stream and a readable duration
  local has_video
  has_video=$(ffprobe -v error \
    -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 \
    "$f" 2>/dev/null)
  [ -n "$has_video" ]
}
export -f probe_check

# ── Stage 2: sampled decode check ────────────────────────────
# Samples: start, N evenly-spaced mid points, end
# Returns 0 (clean) or 1 (errors found, also writes to $2)
sample_check() {
  local f="$1" err_out="$2" duration="$3"
  local found_errors=0

  # Build list of seek points
  local -a seek_points
  seek_points=(0)   # always check start

  # Mid-file sample points
  if (( MID_SAMPLES > 0 )); then
    local step
    step=$(echo "scale=2; $duration / ($MID_SAMPLES + 1)" | bc 2>/dev/null)
    if [ -n "$step" ] && (( $(echo "$step > 0" | bc -l) )); then
      local i
      for (( i=1; i<=MID_SAMPLES; i++ )); do
        local pt
        pt=$(echo "scale=0; $step * $i / 1" | bc 2>/dev/null)
        # Only add if point is meaningfully before end
        if (( $(echo "$pt < $duration - $SAMPLE_SECS" | bc -l) )); then
          seek_points+=("$pt")
        fi
      done
    fi
  fi

  # Always check end (last SAMPLE_SECS seconds)
  if (( $(echo "$duration > $SAMPLE_SECS" | bc -l) )); then
    local end_start
    end_start=$(echo "scale=0; $duration - $SAMPLE_SECS" | bc)
    seek_points+=("$end_start")
  fi

  # Run ffmpeg on each sample point
  local tmp_err
  tmp_err=$(mktemp "$TMPDIR_WORK/sample_XXXXXX")
  for pt in "${seek_points[@]}"; do
    # -ss before -i = fast keyframe seek (no full decode to seek point)
    ffmpeg -v error -ss "$pt" -i "$f" -t "$SAMPLE_SECS" -f null - 2>>"$tmp_err"
  done

  if [ -s "$tmp_err" ]; then
    cat "$tmp_err" >> "$err_out"
    found_errors=1
  fi
  rm -f "$tmp_err"
  return $found_errors
}
export -f sample_check

# ── Multi-strategy repair ─────────────────────────────────────
attempt_repair() {
  local src="$1" dst="$2" rlog="$3"

  # Strategy 1: remux – fast, lossless
  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c copy -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  # Strategy 2: re-encode video, copy audio
  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c:v libx264 -preset fast -crf 22 -c:a copy -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  # Strategy 3: re-encode everything
  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c:v libx264 -preset fast -crf 22 -c:a aac -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"
  return 1
}
export -f attempt_repair

# ── Per-file processor ────────────────────────────────────────
process_file() {
  local file="$1" current="$2" total="$3"
  local wid="$TMPDIR_WORK/w_${BASHPID}_${RANDOM}"
  local err_out="${wid}.errors"
  local temp_repair="${wid}.repaired"
  local repair_log="${wid}.repairlog"

  # Skip if in resume list
  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null; then
    log_block "  ${YELLOW}[RESUME-SKIP]${NC} \"$file\""
    increment "$c_skipped"
    return
  fi

  # Skip if already confirmed-OK in state file
  if state_is_ok "$file"; then
    increment "$c_skipped"
    return
  fi

  log_block "" "${CYAN}[$current/$total] ${BOLD}$file${NC}"

  # ── Stage 1: ffprobe ────────────────────────────────────────
  local duration
  duration=$(probe_get_duration "$file")

  if [ -z "$duration" ] || ! probe_check "$file"; then
    log_block "  ${RED}[PROBE FAIL]${NC} Cannot read container/streams – severely corrupted"
    increment "$c_failed"
    return
  fi

  log_block "  ${BLUE}[PROBE OK]${NC} Duration: ${duration}s – running sampled check..."

  # ── Stage 2: sampled decode check ──────────────────────────
  touch "$err_out"
  if sample_check "$file" "$err_out" "$duration"; then
    log_block "  ${GREEN}[OK]${NC} All sample points clean"
    state_mark_ok "$file"   # remember this file is good – skip on rerun
    rm -f "$err_out"
    increment "$c_ok"
    return
  fi

  local error_details
  error_details=$(cat "$err_out")
  rm -f "$err_out"
  log_block \
    "  ${RED}[ERRORS]${NC} Corruption detected in sample(s):" \
    "$error_details"

  if $DRY_RUN; then
    log_block "  ${MAGENTA}[DRY-RUN]${NC} Skipping repair."
    increment "$c_failed"
    return
  fi

  # ── Stage 3: repair ─────────────────────────────────────────
  log_block "  ${BLUE}Repairing (multi-strategy)...${NC}"
  attempt_repair "$file" "$temp_repair" "$repair_log"
  local rc=$?

  if [ $rc -ne 0 ] || [ ! -s "$temp_repair" ]; then
    local rlog_out
    rlog_out=$(cat "$repair_log" 2>/dev/null)
    log_block \
      "  ${RED}[REPAIR FAILED]${NC} All strategies exhausted" \
      "  ${YELLOW}Repair log:${NC} $rlog_out" \
      "${MAGENTA}----------------------------------------${NC}"
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"
    return
  fi

  # Verify repaired file passes sampled check too
  local verify_err="${wid}.verify"
  touch "$verify_err"
  if ! sample_check "$temp_repair" "$verify_err" "$duration"; then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file still has errors – original kept."
    rm -f "$temp_repair" "$repair_log" "$verify_err"
    increment "$c_failed"
    return
  fi
  rm -f "$verify_err"

  # Backup if requested
  if $CREATE_BACKUP; then
    cp "$file" "${file}.bak_${TIMESTAMP}"
    log_block "  ${BLUE}Backup saved: ${file}.bak_${TIMESTAMP}${NC}"
  fi

  mv "$temp_repair" "$file"
  log_block \
    "  ${GREEN}[REPAIRED]${NC} \"$file\"" \
    "${MAGENTA}----------------------------------------${NC}"

  ( flock -x 9; echo "\"$file\"" >> "$corrected_log" ) 9>"$corrected_lock"

  # Mark repaired file as OK so it's skipped on future reruns
  state_mark_ok "$file"

  rm -f "$repair_log"
  increment "$c_repaired"
}
export -f process_file

# ── Detect HDD vs SSD and warn ────────────────────────────────
detect_storage_type() {
  local dir="$1"
  local mount_dev
  mount_dev=$(df --output=source "$dir" 2>/dev/null | tail -1)
  local base_dev
  base_dev=$(basename "$mount_dev" | sed 's/[0-9]*$//')
  local rota_file="/sys/block/${base_dev}/queue/rotational"
  if [ -f "$rota_file" ]; then
    cat "$rota_file"
  else
    echo "unknown"
  fi
}

# ── Banner ───────────────────────────────────────────────────
echo -e "${BOLD}=== Video Repair v3 (Smart Sampling) – $(date) ===${NC}" | tee "$error_log"
echo "Files that required repair:" > "$corrected_log"

rota=$(detect_storage_type "$SCAN_DIR")
if [ "$rota" = "1" ]; then
  echo -e "${YELLOW}[HDD DETECTED]${NC} Spinning disk detected for $SCAN_DIR." | tee -a "$error_log"
  echo -e "${YELLOW}               Recommend -j 2 to avoid seek thrashing on HDD.${NC}" | tee -a "$error_log"
elif [ "$rota" = "0" ]; then
  echo -e "${GREEN}[SSD DETECTED]${NC} SSD/NVMe detected – parallel workers fully effective.${NC}" | tee -a "$error_log"
fi

$DRY_RUN && echo -e "${MAGENTA}[DRY-RUN MODE]${NC}" | tee -a "$error_log"
echo -e "${BLUE}Scan dir  : $SCAN_DIR${NC}" | tee -a "$error_log"
echo -e "${BLUE}Sample    : ${SAMPLE_SECS}s × (start + ${MID_SAMPLES} mid + end)${NC}" | tee -a "$error_log"
echo -e "${BLUE}Workers   : $MAX_WORKERS${NC}" | tee -a "$error_log"
echo -e "${BLUE}State file: $STATE_FILE${NC}" | tee -a "$error_log"

# ── Find video files ─────────────────────────────────────────
echo -e "${BLUE}Finding video files...${NC}"
video_files=()
while IFS= read -r -d $'\0' f; do
  video_files+=("$f")
done < <(find "$SCAN_DIR" -type f \( \
  -name "*.mp4" -o -name "*.avi" -o -name "*.mov" -o -name "*.mkv" \
  -o -name "*.flv" -o -name "*.wmv" -o -name "*.m4v" -o -name "*.mpg" \
  -o -name "*.mpeg" -o -name "*.3gp" -o -name "*.webm" \) -print0)

total=${#video_files[@]}
already_ok=$(grep -cxF -f <(printf '%s\n' "${video_files[@]}") "$STATE_FILE" 2>/dev/null || echo 0)
echo -e "${BLUE}Found $total file(s) | ~$already_ok already confirmed-OK (will skip)${NC}" | tee -a "$error_log"

# ── Parallel processing ───────────────────────────────────────
active_jobs=0
current=0

for file in "${video_files[@]}"; do
  ((current++))
  process_file "$file" "$current" "$total" &
  ((active_jobs++))
  if (( active_jobs >= MAX_WORKERS )); then
    wait -n 2>/dev/null || wait
    ((active_jobs--))
  fi
done
wait

# ── Summary ───────────────────────────────────────────────────
ok=$(cat "$c_ok")
repaired=$(cat "$c_repaired")
failed=$(cat "$c_failed")
skipped=$(cat "$c_skipped")

echo -e "\n${BOLD}=== Done – $(date) ===${NC}"               | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Total found : $total${NC}"             | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Skipped     : $skipped${NC}"        | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Clean       : $ok${NC}"              | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Repaired    : $repaired${NC}"        | tee -a "$error_log"
echo -e "${BOLD}${RED}Failed      : $failed${NC}"            | tee -a "$error_log"
echo "Total files repaired: $repaired" >> "$corrected_log"

state_count=$(wc -l < "$STATE_FILE")
echo -e "${BLUE}State file now tracks $state_count confirmed-OK files.${NC}"
echo -e "${BLUE}Log          : $error_log${NC}"
echo -e "${BLUE}Repaired list: $corrected_log${NC}"
