#!/bin/bash

# ============================================================
#  Video Repair Script v2
#  Features: parallel processing, multi-strategy repair,
#  repaired-file verification, backup, dry-run, resume, trap
# ============================================================

# ── Color codes ──────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ── Defaults (override via CLI flags) ────────────────────────
MAX_WORKERS=4
CHECK_DURATION=0   # 0 = full file, positive = seconds
DRY_RUN=false
CREATE_BACKUP=true
RESUME_LOG=""
SCAN_DIR="$(pwd)"

# ── Usage ────────────────────────────────────────────────────
usage() {
  echo -e "${BOLD}Usage:${NC} $0 [OPTIONS] [DIRECTORY]"
  echo ""
  echo "  -j NUM     Parallel workers         (default: $MAX_WORKERS)"
  echo "  -t SECS    Seconds of file to check  (default: full file)"
  echo "  -n         Dry run – detect only, no repairs"
  echo "  -B         Disable backups of originals"
  echo "  -r LOG     Resume: skip files listed in a previous .corrected log"
  echo "  -h         This help"
  exit 0
}

while getopts "j:t:nBr:h" opt; do
  case $opt in
    j) MAX_WORKERS="$OPTARG" ;;
    t) CHECK_DURATION="$OPTARG" ;;
    n) DRY_RUN=true ;;
    B) CREATE_BACKUP=false ;;
    r) RESUME_LOG="$OPTARG" ;;
    h) usage ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$1" ] && SCAN_DIR="$1"

# ── Dependency check ─────────────────────────────────────────
for cmd in ffmpeg ffprobe flock; do
  if ! command -v "$cmd" &>/dev/null; then
    echo -e "${RED}[FATAL]${NC} '$cmd' not found in PATH."
    exit 1
  fi
done

# ── Setup paths ───────────────────────────────────────────────
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
error_log="$(pwd)/video_repair_${TIMESTAMP}.log"
corrected_log="$(pwd)/video_repair_${TIMESTAMP}.corrected"
TMPDIR_WORK=$(mktemp -d /tmp/vid_repair_XXXXXX)

# ── Export everything subshells need ─────────────────────────
export RED GREEN YELLOW BLUE MAGENTA CYAN BOLD NC
export TIMESTAMP error_log corrected_log TMPDIR_WORK
export DRY_RUN CREATE_BACKUP CHECK_DURATION

# ── Shared state files ───────────────────────────────────────
counter_repaired="$TMPDIR_WORK/repaired"
counter_failed="$TMPDIR_WORK/failed"
counter_skipped="$TMPDIR_WORK/skipped"
already_fixed_list="$TMPDIR_WORK/already_fixed.txt"
log_lock="$TMPDIR_WORK/log.lock"
corrected_lock="$TMPDIR_WORK/corrected.lock"

echo 0 > "$counter_repaired"
echo 0 > "$counter_failed"
echo 0 > "$counter_skipped"
touch "$already_fixed_list" "$log_lock" "$corrected_lock"

export counter_repaired counter_failed counter_skipped
export already_fixed_list log_lock corrected_lock

# ── Trap: clean up temp dir on exit/interrupt ─────────────────
cleanup() {
  rm -rf "$TMPDIR_WORK"
  echo -e "\n${YELLOW}Cleanup done.${NC}"
}
trap cleanup EXIT INT TERM

# ── Load resume list ─────────────────────────────────────────
if [ -n "$RESUME_LOG" ] && [ -f "$RESUME_LOG" ]; then
  sed 's/^"//;s/"$//' "$RESUME_LOG" | grep -v '^Total' > "$already_fixed_list"
  count=$(wc -l < "$already_fixed_list")
  echo -e "${YELLOW}Resume mode: $count previously repaired files will be skipped.${NC}"
fi

# ── Helper: thread-safe counter increment ────────────────────
increment() {
  local file="$1"
  (
    flock -x 9
    local val
    val=$(cat "$file")
    echo $(( val + 1 )) > "$file"
  ) 9>"${file}.lock"
}
export -f increment

# ── Helper: thread-safe multi-line log ───────────────────────
# Usage: log_block "line1" "line2" ...
log_block() {
  (
    flock -x 9
    for line in "$@"; do
      echo -e "$line" | tee -a "$error_log"
    done
  ) 9>"$log_lock"
}
export -f log_block

# ── ffprobe sanity check ──────────────────────────────────────
probe_file() {
  ffprobe -v quiet -select_streams v:0 \
    -show_entries stream=codec_name,width,height \
    -of default=noprint_wrappers=1 "$1" &>/dev/null
}
export -f probe_file

# ── Build ffmpeg error-check command ─────────────────────────
build_check_cmd() {
  local f="$1" out="$2"
  if [ "$CHECK_DURATION" -gt 0 ] 2>/dev/null; then
    ffmpeg -v error -i "$f" -t "$CHECK_DURATION" -f null - 2>"$out"
  else
    ffmpeg -v error -i "$f" -f null - 2>"$out"
  fi
}
export -f build_check_cmd

# ── Multi-strategy repair ─────────────────────────────────────
# Strategy 1: remux  – fast, lossless
# Strategy 2: re-encode video, copy audio
# Strategy 3: re-encode everything (last resort)
attempt_repair() {
  local src="$1" dst="$2" rlog="$3"

  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c copy -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c:v libx264 -preset fast -crf 22 -c:a copy -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  ffmpeg -hide_banner -loglevel warning \
    -err_detect ignore_err -i "$src" \
    -c:v libx264 -preset fast -crf 22 -c:a aac -y "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  return 1
}
export -f attempt_repair

# ── Per-file processing function ──────────────────────────────
process_file() {
  local file="$1" current="$2" total="$3"

  # Unique prefix for all temp files of this worker
  local wid="$TMPDIR_WORK/w_${BASHPID}_${RANDOM}"
  local temp_err="${wid}.errcheck"
  local temp_repair="${wid}.repaired"
  local repair_log="${wid}.repairlog"
  local backup_path="${file}.bak_${TIMESTAMP}"

  # ── Resume: skip if already repaired ────────────────────────
  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null; then
    log_block "  ${YELLOW}[SKIP]${NC} Already repaired in previous run: \"$file\""
    increment "$counter_skipped"
    return
  fi

  log_block "" "${CYAN}[$current/$total] Checking: \"$file\"${NC}"

  # ── ffprobe sanity check ────────────────────────────────────
  if ! probe_file "$file"; then
    log_block "  ${RED}[PROBE FAIL]${NC} ffprobe cannot read – severely corrupted: \"$file\""
    increment "$counter_failed"
    return
  fi

  # ── ffmpeg error scan ───────────────────────────────────────
  build_check_cmd "$file" "$temp_err"

  if [ ! -s "$temp_err" ]; then
    log_block "  ${GREEN}[OK]${NC} No errors detected"
    rm -f "$temp_err"
    return
  fi

  # Errors found – log them
  local error_details
  error_details=$(cat "$temp_err")
  rm -f "$temp_err"
  log_block \
    "  ${RED}[ERROR]${NC} Errors found in \"$file\"" \
    "  ${YELLOW}Error details:${NC}" \
    "$error_details"

  # ── Dry-run: stop here ──────────────────────────────────────
  if $DRY_RUN; then
    log_block "  ${MAGENTA}[DRY-RUN]${NC} Would attempt repair – skipping."
    return
  fi

  # ── Repair ─────────────────────────────────────────────────
  log_block "  ${BLUE}Attempting repair (multi-strategy)...${NC}"
  attempt_repair "$file" "$temp_repair" "$repair_log"
  local repair_rc=$?

  if [ $repair_rc -ne 0 ] || [ ! -s "$temp_repair" ]; then
    local rlog_details
    rlog_details=$(cat "$repair_log" 2>/dev/null)
    log_block \
      "  ${RED}[FAILED]${NC} All strategies exhausted for: \"$file\"" \
      "  ${YELLOW}Repair log:${NC}" \
      "$rlog_details" \
      "${MAGENTA}----------------------------------------${NC}"
    rm -f "$temp_repair" "$repair_log"
    increment "$counter_failed"
    return
  fi

  # ── Verify repaired file passes error check ─────────────────
  local verify_err="${wid}.verify"
  build_check_cmd "$temp_repair" "$verify_err"
  if [ -s "$verify_err" ]; then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file still has errors – original kept."
    rm -f "$temp_repair" "$repair_log" "$verify_err"
    increment "$counter_failed"
    return
  fi
  rm -f "$verify_err"

  # ── Backup original ─────────────────────────────────────────
  if $CREATE_BACKUP; then
    cp "$file" "$backup_path"
    log_block "  ${BLUE}Backup: \"$backup_path\"${NC}"
  fi

  # ── Replace original ────────────────────────────────────────
  mv "$temp_repair" "$file"
  log_block \
    "  ${GREEN}[SUCCESS]${NC} Repaired and replaced: \"$file\"" \
    "${MAGENTA}----------------------------------------${NC}"

  # Write to corrected log (thread-safe)
  (
    flock -x 9
    echo "\"$file\"" >> "$corrected_log"
  ) 9>"$corrected_lock"

  rm -f "$repair_log"
  increment "$counter_repaired"
}
export -f process_file

# ── Banner ───────────────────────────────────────────────────
echo -e "${BOLD}=== Video Repair v2 – Started $(date) ===${NC}" | tee "$error_log"
echo "Files that required repair:" > "$corrected_log"
$DRY_RUN  && echo -e "${MAGENTA}[DRY-RUN – no files will be modified]${NC}" | tee -a "$error_log"
echo -e "${BLUE}Scanning: $SCAN_DIR${NC}" | tee -a "$error_log"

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
echo -e "${BLUE}Found $total video file(s) | Workers: $MAX_WORKERS${NC}" | tee -a "$error_log"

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

wait  # drain remaining jobs

# ── Summary ───────────────────────────────────────────────────
repaired=$(cat "$counter_repaired")
failed=$(cat "$counter_failed")
skipped=$(cat "$counter_skipped")

echo -e "\n${BOLD}=== Completed at $(date) ===${NC}" | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Checked : $total${NC}"          | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Skipped : $skipped${NC}"      | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Repaired: $repaired${NC}"      | tee -a "$error_log"
echo -e "${BOLD}${RED}Failed  : $failed${NC}"          | tee -a "$error_log"
echo "Total files repaired: $repaired" >> "$corrected_log"

echo -e "\n${BLUE}Log          : $error_log${NC}"
echo -e "${BLUE}Repaired list: $corrected_log${NC}"
$CREATE_BACKUP && ! $DRY_RUN && \
  echo -e "${YELLOW}Backups saved with suffix .bak_${TIMESTAMP}${NC}"
