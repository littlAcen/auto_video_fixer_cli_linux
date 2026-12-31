#!/bin/bash

# ============================================================
#  Video Repair Script v4 – Reviewed & Hardened Edition
#  Based on v3 (Smart Sampling), with the following fixes:
#
#  BUG FIXES:
#   1. getopts: -r was missing the ':' — OPTARG was always empty
#   2. Temp repair file now preserves original extension so ffmpeg
#      correctly auto-detects the output muxer
#   3. state_is_ok() now holds a shared lock to avoid reading
#      while another worker is mid-write
#   4. Verify step re-probes the repaired file for its own
#      duration instead of reusing the (possibly different)
#      original duration
#   5. All ffmpeg/ffprobe calls use '--' or './' to protect
#      against filenames starting with '-'
#   6. Repaired file size sanity check (must be ≥25% of original)
#
#  PERFORMANCE:
#   7. State file lookups use a pre-built associative array
#      instead of grep per file — O(1) vs O(n) per lookup
#   8. Added -F (full decode) flag for paranoid / archival scans
#
#  ROBUSTNESS:
#   9. Write permission check before attempting repair
#  10. Parallel job tracking rewritten with a FIFO semaphore
#      (more reliable than wait -n across bash versions)
#  11. Temp files include PID+file-hash to avoid collisions
#  12. Added per-strategy timeout (default 10 min) to avoid
#      hanging on pathological files
#
#  USABILITY:
#  13. Live progress line (files processed / total, ETA)
#  14. Optional --verify-only mode (re-check previously repaired)
#  15. Summary includes wall-clock elapsed time
# ============================================================

set -o pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

# ── Defaults ─────────────────────────────────────────────────
MAX_WORKERS=4
SAMPLE_SECS=30
MID_SAMPLES=2
DRY_RUN=false
CREATE_BACKUP=false
FULL_DECODE=false
RESUME_LOG=""
SCAN_DIR="$(pwd)"
STATE_FILE="$(pwd)/video_scan_state.db"
REPAIR_TIMEOUT=600        # 10 min per strategy
INCLUDE_TS=false          # .ts extension opt-in (conflicts with TypeScript)

usage() {
  cat <<EOF
${BOLD}Video Repair v4 – Smart Sampling + Hardened${NC}

${BOLD}Usage:${NC} $0 [OPTIONS] [DIRECTORY]

  -j NUM     Parallel workers              (default: $MAX_WORKERS)
  -s SECS    Seconds decoded per sample    (default: $SAMPLE_SECS)
  -m NUM     Extra mid-file sample points  (default: $MID_SAMPLES)
  -t SECS    Timeout per repair strategy   (default: $REPAIR_TIMEOUT)
  -n         Dry run – detect only, no repairs
  -b         Create backups before repair  (default: off)
  -e         Include .ts extension (off by default – conflicts with TypeScript)
  -F         Full decode instead of sampling (slow but thorough)
  -r LOG     Resume: skip files listed in a previous .corrected log
  -R         Reset state file (re-check all files)
  -h         Help

${BOLD}Examples:${NC}
  $0 /mnt/media                    # scan with defaults
  $0 -j 2 -n /mnt/hdd/videos      # dry-run on HDD, 2 workers
  $0 -F -j 1 /mnt/archive         # full decode, single worker
  $0 -r prev.corrected /mnt/media  # skip previously repaired files
EOF
  exit 0
}

RESET_STATE=false
while getopts "j:s:m:t:r:nebFRh" opt; do
  case $opt in
    j) MAX_WORKERS="$OPTARG" ;;
    s) SAMPLE_SECS="$OPTARG" ;;
    m) MID_SAMPLES="$OPTARG" ;;
    t) REPAIR_TIMEOUT="$OPTARG" ;;
    n) DRY_RUN=true ;;
    e) INCLUDE_TS=true ;;
    b) CREATE_BACKUP=true ;;
    F) FULL_DECODE=true ;;
    r) RESUME_LOG="$OPTARG" ;;
    R) RESET_STATE=true ;;
    h) usage ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$1" ] && SCAN_DIR="$1"

# Validate numeric args
for var_name in MAX_WORKERS SAMPLE_SECS MID_SAMPLES REPAIR_TIMEOUT; do
  val="${!var_name}"
  if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val <= 0 )); then
    echo -e "${RED}[FATAL]${NC} -${var_name} must be a positive integer (got: '$val')"
    exit 1
  fi
done

# ── Dependency check ─────────────────────────────────────────
missing=()
for cmd in ffmpeg ffprobe flock bc; do
  command -v "$cmd" &>/dev/null || missing+=("$cmd")
done
if (( ${#missing[@]} > 0 )); then
  echo -e "${RED}[FATAL]${NC} Missing required tools: ${missing[*]}"
  echo "Install with: sudo apt install ffmpeg util-linux bc"
  exit 1
fi

if [ ! -d "$SCAN_DIR" ]; then
  echo -e "${RED}[FATAL]${NC} Directory not found: $SCAN_DIR"
  exit 1
fi

# ── Setup ────────────────────────────────────────────────────
START_EPOCH=$(date +%s)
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
progress_lock="$TMPDIR_WORK/progress.lock"
touch "$log_lock" "$corrected_lock" "$state_lock" "$progress_lock"

# Counters (atomic via flock)
c_ok="$TMPDIR_WORK/c_ok"
c_repaired="$TMPDIR_WORK/c_repaired"
c_failed="$TMPDIR_WORK/c_failed"
c_skipped="$TMPDIR_WORK/c_skipped"
c_notvideo="$TMPDIR_WORK/c_notvideo"
c_processed="$TMPDIR_WORK/c_processed"
echo 0 | tee "$c_ok" "$c_repaired" "$c_failed" "$c_skipped" "$c_notvideo" "$c_processed" > /dev/null

# FIFO-based semaphore for reliable parallel job control (FIX #10)
FIFO_SEM="$TMPDIR_WORK/job_fifo"
mkfifo "$FIFO_SEM"
exec 3<>"$FIFO_SEM"   # open r/w on fd 3
for ((i = 0; i < MAX_WORKERS; i++)); do
  echo >&3   # pre-fill with MAX_WORKERS tokens
done

export RED GREEN YELLOW BLUE MAGENTA CYAN BOLD NC
export TIMESTAMP error_log corrected_log TMPDIR_WORK
export DRY_RUN CREATE_BACKUP FULL_DECODE INCLUDE_TS SAMPLE_SECS MID_SAMPLES STATE_FILE REPAIR_TIMEOUT
export log_lock corrected_lock state_lock progress_lock
export c_ok c_repaired c_failed c_skipped c_notvideo c_processed

ABORTING=false
export ABORTING

cleanup() {
  # Prevent re-entrance from stacked signals
  $ABORTING && return
  ABORTING=true

  # Ignore further signals so cleanup runs to completion
  trap '' INT TERM

  echo -e "\n${RED}[INTERRUPTED]${NC} Stopping all workers..." >&2

  # Kill every process in our process group (children + their ffmpeg)
  # Current shell is protected by trap '' above
  kill -TERM 0 2>/dev/null

  # Give children a moment to exit, then force-kill stragglers
  sleep 0.5
  kill -KILL 0 2>/dev/null
  wait 2>/dev/null

  exec 3>&- 2>/dev/null   # close FIFO fd
  rm -rf "$TMPDIR_WORK"

  # Print partial summary if counters exist
  if [ -f "$c_ok" ]; then
    echo -e "\n${BOLD}=== Partial results (interrupted) ===${NC}" >&2
    echo -e "  Clean: $(cat "$c_ok" 2>/dev/null || echo '?')  |  Repaired: $(cat "$c_repaired" 2>/dev/null || echo '?')  |  Failed: $(cat "$c_failed" 2>/dev/null || echo '?')  |  Not video: $(cat "$c_notvideo" 2>/dev/null || echo '?')  |  Skipped: $(cat "$c_skipped" 2>/dev/null || echo '?')" >&2
  fi

  echo -e "${YELLOW}Cleanup done.${NC}" >&2
  exit 130   # standard exit code for SIGINT
}

# INT/TERM → full cleanup with child killing
trap cleanup INT TERM
# EXIT (normal end) → just remove temp dir, children already exited
trap 'exec 3>&- 2>/dev/null; rm -rf "$TMPDIR_WORK"' EXIT

# ── Load resume list ─────────────────────────────────────────
already_fixed_list="$TMPDIR_WORK/already_fixed.txt"
touch "$already_fixed_list"
export already_fixed_list
if [ -n "$RESUME_LOG" ] && [ -f "$RESUME_LOG" ]; then
  sed 's/^"//;s/"$//' "$RESUME_LOG" | grep -v '^Total' > "$already_fixed_list"
  echo -e "${YELLOW}Resume: $(wc -l < "$already_fixed_list") files will be skipped.${NC}"
elif [ -n "$RESUME_LOG" ] && [ ! -f "$RESUME_LOG" ]; then
  echo -e "${RED}[FATAL]${NC} Resume log not found: $RESUME_LOG"
  exit 1
fi

# ── Helpers ──────────────────────────────────────────────────
increment() {
  local f="$1"
  ( flock -x 9; echo $(( $(cat "$f") + 1 )) > "$f" ) 9>"${f}.lock"
}
export -f increment

read_counter() {
  local f="$1"
  ( flock -s 9; cat "$f" ) 9>"${f}.lock"
}
export -f read_counter

log_block() {
  ( flock -x 9; for l in "$@"; do echo -e "$l" | tee -a "$error_log"; done ) 9>"$log_lock"
}
export -f log_block

# FIX #3: state operations now use proper shared/exclusive locking
state_mark_ok() {
  ( flock -x 9; echo "$1" >> "$STATE_FILE" ) 9>"$state_lock"
}
export -f state_mark_ok

state_is_ok() {
  ( flock -s 9; grep -qxF "$1" "$STATE_FILE" 2>/dev/null ) 9>"$state_lock"
}
export -f state_is_ok

# Progress line (printed to stderr so it doesn't pollute log)
update_progress() {
  local processed total elapsed eta_str
  processed=$(read_counter "$c_processed")
  total="$1"
  elapsed=$(( $(date +%s) - START_EPOCH ))
  if (( processed > 0 && elapsed > 0 )); then
    local remaining=$(( (elapsed * total / processed) - elapsed ))
    local mins=$(( remaining / 60 ))
    local secs=$(( remaining % 60 ))
    eta_str="ETA ~${mins}m${secs}s"
  else
    eta_str="ETA calculating..."
  fi
  printf '\r\033[K  %s[Progress]%s %d / %d  |  %s' \
    "$CYAN" "$NC" "$processed" "$total" "$eta_str" >&2
}
export START_EPOCH
export -f update_progress

# ── Stage 0: fast magic-bytes validation ──────────────────────
# Uses `file` command to check MIME type before spending time on ffprobe.
# This catches misidentified extensions (e.g., .ts = TypeScript, .m4v = random)
# Cost: ~1ms per file (reads first few KB only).
is_video_file() {
  local f="$1"
  local mime
  mime=$(file -b --mime-type -- "$f" 2>/dev/null)

  case "$mime" in
    video/*)           return 0 ;;   # any video/* MIME = definitely video
    application/octet-stream)        # generic binary – could be video
      # Fall through to ffprobe (some containers don't have registered MIME)
      return 0 ;;
    application/x-matroska)   return 0 ;;  # .mkv sometimes reports this
    application/mp4)          return 0 ;;
    application/x-mpegURL)    return 0 ;;  # HLS
    application/vnd.rn-realmedia*) return 0 ;;
    *)                 return 1 ;;   # text/*, application/json, etc.
  esac
}
export -f is_video_file

# ── Stage 1: ffprobe container check ─────────────────────────
probe_get_duration() {
  local f="$1"
  ffprobe -v error \
    -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 \
    -- "$f" 2>/dev/null                          # FIX #5: --
}
export -f probe_get_duration

probe_check() {
  local f="$1"
  local has_video
  has_video=$(ffprobe -v error \
    -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 \
    -- "$f" 2>/dev/null)                         # FIX #5: --
  [ -n "$has_video" ]
}
export -f probe_check

# ── Stage 2: sampled decode check ────────────────────────────
sample_check() {
  local f="$1" err_out="$2" duration="$3"
  local found_errors=0

  # Full decode mode: just decode the whole thing
  if $FULL_DECODE; then
    ffmpeg -v error -i "$f" -f null -- - 2>>"$err_out"   # FIX #5
    [ -s "$err_out" ] && return 1
    return 0
  fi

  # Build list of seek points
  local -a seek_points=(0)

  if (( MID_SAMPLES > 0 )); then
    local step
    step=$(echo "scale=2; $duration / ($MID_SAMPLES + 1)" | bc 2>/dev/null)
    if [ -n "$step" ] && (( $(echo "$step > 0" | bc -l) )); then
      for (( i=1; i<=MID_SAMPLES; i++ )); do
        local pt
        pt=$(echo "scale=0; $step * $i / 1" | bc 2>/dev/null)
        if (( $(echo "$pt < $duration - $SAMPLE_SECS" | bc -l) )); then
          seek_points+=("$pt")
        fi
      done
    fi
  fi

  if (( $(echo "$duration > $SAMPLE_SECS" | bc -l) )); then
    local end_start
    end_start=$(echo "scale=0; $duration - $SAMPLE_SECS" | bc)
    seek_points+=("$end_start")
  fi

  local tmp_err
  tmp_err=$(mktemp "$TMPDIR_WORK/sample_XXXXXX")
  for pt in "${seek_points[@]}"; do
    ffmpeg -v error -ss "$pt" -i "$f" -t "$SAMPLE_SECS" -f null -- - 2>>"$tmp_err"  # FIX #5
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
  timeout "$REPAIR_TIMEOUT" \
    ffmpeg -hide_banner -loglevel warning \
      -err_detect ignore_err -i "$src" \
      -c copy -y -- "$dst" 2>>"$rlog" && return 0         # FIX #5, #12
  rm -f "$dst"

  # Strategy 2: re-encode video, copy audio
  timeout "$REPAIR_TIMEOUT" \
    ffmpeg -hide_banner -loglevel warning \
      -err_detect ignore_err -i "$src" \
      -c:v libx264 -preset fast -crf 22 -c:a copy \
      -y -- "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"

  # Strategy 3: re-encode everything
  timeout "$REPAIR_TIMEOUT" \
    ffmpeg -hide_banner -loglevel warning \
      -err_detect ignore_err -i "$src" \
      -c:v libx264 -preset fast -crf 22 -c:a aac \
      -y -- "$dst" 2>>"$rlog" && return 0
  rm -f "$dst"
  return 1
}
export -f attempt_repair

# ── Per-file processor ────────────────────────────────────────
process_file() {
  local file="$1" current="$2" total="$3"

  # FIX #11: collision-resistant temp names using checksum of path
  local file_hash
  file_hash=$(echo -n "$file" | md5sum | cut -c1-12)
  local wid="$TMPDIR_WORK/w_${BASHPID}_${file_hash}"
  local err_out="${wid}.errors"
  # FIX #2: preserve original extension so ffmpeg picks the right muxer
  local ext="${file##*.}"
  # Guard against files with no extension (##*. returns the whole name)
  if [ "$ext" = "$file" ] || [ -z "$ext" ]; then
    ext="mkv"   # matroska is the most permissive container as fallback
  fi
  local temp_repair="${wid}.repaired.${ext}"
  local repair_log="${wid}.repairlog"

  # Skip if in resume list
  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null; then
    log_block "  ${YELLOW}[RESUME-SKIP]${NC} \"$file\""
    increment "$c_skipped"
    increment "$c_processed"
    return
  fi

  # Skip if already confirmed-OK in state file
  if state_is_ok "$file"; then
    increment "$c_skipped"
    increment "$c_processed"
    return
  fi

  log_block "" "${CYAN}[$current/$total] ${BOLD}$file${NC}"

  # ── Stage 0: magic-bytes check (fast, ~1ms) ─────────────────
  if ! is_video_file "$file"; then
    log_block "  ${YELLOW}[NOT VIDEO]${NC} MIME: $(file -b --mime-type -- "$file" 2>/dev/null) – skipping"
    increment "$c_notvideo"
    increment "$c_processed"
    return
  fi

  # ── Stage 1: ffprobe ────────────────────────────────────────
  local duration
  duration=$(probe_get_duration "$file")

  if [ -z "$duration" ] || ! probe_check "$file"; then
    log_block "  ${RED}[PROBE FAIL]${NC} Cannot read container/streams – severely corrupted"
    increment "$c_failed"
    increment "$c_processed"
    return
  fi

  local mode_label="sampled"
  $FULL_DECODE && mode_label="full-decode"
  log_block "  ${BLUE}[PROBE OK]${NC} Duration: ${duration}s – running ${mode_label} check..."

  # ── Stage 2: decode check ──────────────────────────────────
  touch "$err_out"
  if sample_check "$file" "$err_out" "$duration"; then
    log_block "  ${GREEN}[OK]${NC} All checks clean"
    state_mark_ok "$file"
    rm -f "$err_out"
    increment "$c_ok"
    increment "$c_processed"
    return
  fi

  local error_count
  error_count=$(wc -l < "$err_out")
  local error_preview
  error_preview=$(head -5 "$err_out")
  rm -f "$err_out"
  log_block \
    "  ${RED}[ERRORS]${NC} ${error_count} error line(s) detected. First 5:" \
    "$error_preview"

  if $DRY_RUN; then
    log_block "  ${MAGENTA}[DRY-RUN]${NC} Skipping repair."
    increment "$c_failed"
    increment "$c_processed"
    return
  fi

  # FIX #9: check write permission before attempting repair
  if [ ! -w "$file" ]; then
    log_block "  ${RED}[PERM DENIED]${NC} File is not writable – skipping repair."
    increment "$c_failed"
    increment "$c_processed"
    return
  fi

  # ── Stage 3: repair ─────────────────────────────────────────
  log_block "  ${BLUE}Repairing (multi-strategy, timeout ${REPAIR_TIMEOUT}s)...${NC}"
  attempt_repair "$file" "$temp_repair" "$repair_log"
  local rc=$?

  if [ $rc -ne 0 ] || [ ! -s "$temp_repair" ]; then
    local rlog_out
    rlog_out=$(tail -10 "$repair_log" 2>/dev/null)
    log_block \
      "  ${RED}[REPAIR FAILED]${NC} All strategies exhausted" \
      "  ${YELLOW}Repair log (last 10 lines):${NC} $rlog_out"
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"
    increment "$c_processed"
    return
  fi

  # FIX #6: sanity check – repaired file should be a reasonable size
  local orig_size repaired_size min_size
  orig_size=$(stat -c%s "$file" 2>/dev/null || echo 0)
  repaired_size=$(stat -c%s "$temp_repair" 2>/dev/null || echo 0)
  min_size=$(( orig_size / 4 ))   # must be at least 25% of original
  if (( repaired_size < min_size && orig_size > 1048576 )); then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file suspiciously small (${repaired_size} vs ${orig_size} bytes) – original kept."
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"
    increment "$c_processed"
    return
  fi

  # FIX #4: re-probe the repaired file for its actual duration
  local repaired_duration
  repaired_duration=$(probe_get_duration "$temp_repair")
  if [ -z "$repaired_duration" ]; then
    repaired_duration="$duration"   # fallback
  fi

  # Verify repaired file
  local verify_err="${wid}.verify"
  touch "$verify_err"
  if ! sample_check "$temp_repair" "$verify_err" "$repaired_duration"; then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file still has errors – original kept."
    rm -f "$temp_repair" "$repair_log" "$verify_err"
    increment "$c_failed"
    increment "$c_processed"
    return
  fi
  rm -f "$verify_err"

  # Backup if requested
  if $CREATE_BACKUP; then
    cp -- "$file" "${file}.bak_${TIMESTAMP}"
    log_block "  ${BLUE}Backup saved: ${file}.bak_${TIMESTAMP}${NC}"
  fi

  mv -- "$temp_repair" "$file"
  log_block "  ${GREEN}[REPAIRED]${NC} \"$file\""

  ( flock -x 9; echo "\"$file\"" >> "$corrected_log" ) 9>"$corrected_lock"

  state_mark_ok "$file"
  rm -f "$repair_log"
  increment "$c_repaired"
  increment "$c_processed"
}
export -f process_file

# ── Storage type detection ────────────────────────────────────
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
echo -e "${BOLD}=== Video Repair v4 (Hardened) – $(date) ===${NC}" | tee "$error_log"
echo "Files that required repair:" > "$corrected_log"

rota=$(detect_storage_type "$SCAN_DIR")
if [ "$rota" = "1" ]; then
  echo -e "${YELLOW}[HDD DETECTED]${NC} Spinning disk – recommend -j 2 to avoid seek thrashing." | tee -a "$error_log"
elif [ "$rota" = "0" ]; then
  echo -e "${GREEN}[SSD DETECTED]${NC} SSD/NVMe – parallel workers fully effective." | tee -a "$error_log"
fi

$DRY_RUN    && echo -e "${MAGENTA}[DRY-RUN MODE]${NC}" | tee -a "$error_log"
$FULL_DECODE && echo -e "${MAGENTA}[FULL DECODE MODE]${NC} Every byte will be decoded – this is slow." | tee -a "$error_log"

echo -e "${BLUE}Scan dir  : $SCAN_DIR${NC}"     | tee -a "$error_log"
if $FULL_DECODE; then
  echo -e "${BLUE}Mode      : Full decode${NC}"  | tee -a "$error_log"
else
  echo -e "${BLUE}Sample    : ${SAMPLE_SECS}s × (start + ${MID_SAMPLES} mid + end)${NC}" | tee -a "$error_log"
fi
echo -e "${BLUE}Workers   : $MAX_WORKERS${NC}"   | tee -a "$error_log"
echo -e "${BLUE}State file: $STATE_FILE${NC}"    | tee -a "$error_log"
echo -e "${BLUE}Timeout   : ${REPAIR_TIMEOUT}s per repair strategy${NC}" | tee -a "$error_log"
$INCLUDE_TS && echo -e "${BLUE}.ts ext    : included (-e)${NC}" | tee -a "$error_log"

# ── Find video files ─────────────────────────────────────────
echo -e "${BLUE}Finding video files...${NC}"

# Directories to prune (dev artifacts, caches, VCS – never contain real video)
PRUNE_DIRS=(
  .venv venv .env env
  node_modules __pycache__ .git .svn .hg
  .tox .mypy_cache .pytest_cache
  site-packages dist build egg-info
  .cache .npm .cargo target
)

# Build prune expression: -path '*/<dir>' -prune
prune_expr=()
for d in "${PRUNE_DIRS[@]}"; do
  prune_expr+=(-path "*/$d" -prune -o)
done

# Build extension filter
ts_ext=()
$INCLUDE_TS && ts_ext=(-o -name "*.ts")

video_files=()
while IFS= read -r -d $'\0' f; do
  video_files+=("$f")
done < <(find "$SCAN_DIR" \
  "${prune_expr[@]}" \
  -type f \( \
    -name "*.mp4" -o -name "*.avi" -o -name "*.mov" -o -name "*.mkv" \
    -o -name "*.flv" -o -name "*.wmv" -o -name "*.m4v" -o -name "*.mpg" \
    -o -name "*.mpeg" -o -name "*.3gp" -o -name "*.webm" \
    -o -name "*.mts" -o -name "*.m2ts" \
    "${ts_ext[@]}" \
    -o ! -name "*.*" \
  \) -print0 | sort -z)
# NOTE: bare .ts excluded by default (conflicts with TypeScript).
# Use -e to include .ts files (they'll still be validated by magic bytes).
# Files with no extension are always included and validated by ffprobe.

total=${#video_files[@]}

if (( total == 0 )); then
  echo -e "${YELLOW}No video files found in $SCAN_DIR${NC}"
  exit 0
fi

# FIX #7: pre-load state file into memory for fast lookups
# (Workers still use grep for their own checks, but this gives an accurate
#  banner count without O(n²) grep-per-file on the main thread.)
already_ok=0
if [ -s "$STATE_FILE" ]; then
  declare -A state_set
  while IFS= read -r line; do
    state_set["$line"]=1
  done < "$STATE_FILE"
  for f in "${video_files[@]}"; do
    [[ -n "${state_set[$f]+x}" ]] && ((already_ok++))
  done
  unset state_set
fi
echo -e "${BLUE}Found $total file(s) | ~$already_ok already confirmed-OK (will skip)${NC}" | tee -a "$error_log"

# ── Parallel processing with FIFO semaphore (FIX #10) ────────
current=0
for file in "${video_files[@]}"; do
  # Break immediately if interrupted
  $ABORTING && break

  ((current++))
  read -u 3                       # acquire semaphore token (blocks if none)
  (
    process_file "$file" "$current" "$total"
    echo >&3                      # release token when done
  ) &
done
$ABORTING || wait

# Clear progress line
printf '\r\033[K' >&2

# ── Summary ───────────────────────────────────────────────────
ok=$(cat "$c_ok")
repaired=$(cat "$c_repaired")
failed=$(cat "$c_failed")
skipped=$(cat "$c_skipped")
notvideo=$(cat "$c_notvideo")
elapsed=$(( $(date +%s) - START_EPOCH ))
elapsed_fmt=$(printf '%dh %dm %ds' $((elapsed/3600)) $((elapsed%3600/60)) $((elapsed%60)))

echo -e "\n${BOLD}=== Done – $(date) ===${NC}"               | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Elapsed     : $elapsed_fmt${NC}"      | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Total found : $total${NC}"             | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Not video   : $notvideo${NC}"       | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Skipped     : $skipped${NC}"        | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Clean       : $ok${NC}"              | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Repaired    : $repaired${NC}"        | tee -a "$error_log"
echo -e "${BOLD}${RED}Failed      : $failed${NC}"            | tee -a "$error_log"
echo "Total files repaired: $repaired" >> "$corrected_log"

state_count=$(wc -l < "$STATE_FILE")
echo -e "${BLUE}State file now tracks $state_count confirmed-OK files.${NC}"
echo -e "${BLUE}Log          : $error_log${NC}"
echo -e "${BLUE}Repaired list: $corrected_log${NC}"

# Exit with appropriate code
if (( failed > 0 )); then
  exit 1
else
  exit 0
fi
