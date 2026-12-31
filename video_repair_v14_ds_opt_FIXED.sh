#!/bin/bash
# ================================================================
#  Video Repair v14 – Full Suite: Bit-Rot, Structural, Extra Tools
#
#  New in v14:
#    - MP4Box (moov repair) and avifix (AVI) auto-detected & used
#    - Stream extraction + remux (elementary video/audio)
#    - Disk space guard before repair
#    - Optional HTML report (--html)
#    - Explicit -map 0 in all remux commands
#    - All previous v13 features retained
# ================================================================

set -o pipefail
shopt -s lastpipe 2>/dev/null

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

# ── Defaults ────────────────────────────────────────────────────
MAX_WORKERS=0
SAMPLE_SECS=10
MID_SAMPLES=1
DRY_RUN=false
CREATE_BACKUP=true
FULL_DECODE=false
QUICK_SCAN=false
RESUME_LOG=""
SCAN_DIR="$(pwd)"
OUTPUT_DIR=""
STATE_FILE="$(pwd)/video_scan_state.db"
REPAIR_TIMEOUT=600
INCLUDE_TS=false
HW_ACCEL=""
SMALL_FILE_MB=10
ADAPTIVE=true
ENABLE_HW_ENCODE=false
STRICT_MODE=false
ENABLE_CHECKSUM=false
CHECKSUM_FILE="$(pwd)/video_checksums.sha256"
VERIFY_MODE=false
REFERENCE_DIR=""
GENERATE_HTML=false

usage() {
  cat <<EOF
${BOLD}Video Repair v14 – Full Suite${NC}

${BOLD}Usage:${NC} $0 [OPTIONS] [DIRECTORY]

  -j NUM     Parallel workers              (0 = auto)
  -s SECS    Seconds decoded per sample    (default: $SAMPLE_SECS)
  -m NUM     Extra mid-file sample points  (default: $MID_SAMPLES)
  -t SECS    Timeout per repair strategy   (default: $REPAIR_TIMEOUT)
  -a ACCEL   HW accel: vaapi|cuda|v4l2m2m|auto|none (default: auto)
  -e         Include .ts extension
  -F         Full decode (slow but thorough)
  -q         Quick scan – probe only, no decode
  -o DIR     Output directory for repaired files
  -n         Dry run – detect only, no repairs
  -b         Create backups before repair          (default: on)
  -B         Disable backups before in-place repair
  -k         Maintain SHA-256 checksum manifest     (bit-rot detection)
  -V         Verify mode: check files against checksum manifest only
  -u DIR     Reference dir for untrunc lossless MP4/MOV repair
  -r LOG     Resume: skip files in a previous .corrected log
  -R         Reset state file (re-check all files)
  -S         Strict mode – repair on any warning (not recommended)
  --html     Generate an HTML summary report
  --skip-extra  Do not use extra repair tools (MP4Box, avifix, stream extraction)
  -h         Help

${BOLD}Features:${NC}
  • Checksum manifest catches bit rot ffmpeg never notices
  • Lossless structural repair (mkvmerge, untrunc) before any re-encode
  • Extra tools: MP4Box (moov repair), avifix (AVI index)
  • Stream extraction + remux as last‑resort fallback
  • Disk space guard prevents failed repairs due to full drives
  • Optional HTML report for easy browsing

${BOLD}Examples:${NC}
  $0 /mnt/media                          # auto repair in‑place (backups on)
  $0 -o /mnt/fixed /mnt/media            # repair to new folder
  $0 -q /mnt/media                       # quick integrity check
  $0 -k /mnt/media                       # repair + build checksum manifest
  $0 -V /mnt/media                       # fast bit-rot-only scan later on
  $0 -u /mnt/media/_ref /mnt/media       # enable lossless MP4/MOV repair
  $0 --html /mnt/media                   # repair and generate HTML report
EOF
  exit 0
}

RESET_STATE=false
SKIP_EXTRA_TOOLS=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    -j|--workers) MAX_WORKERS="$2"; shift 2 ;;
    -s|--sample) SAMPLE_SECS="$2"; shift 2 ;;
    -m|--mid) MID_SAMPLES="$2"; shift 2 ;;
    -t|--timeout) REPAIR_TIMEOUT="$2"; shift 2 ;;
    -a|--hwaccel) HW_ACCEL="$2"; shift 2 ;;
    -o|--output) OUTPUT_DIR="$2"; shift 2 ;;
    -u|--ref) REFERENCE_DIR="$2"; shift 2 ;;
    -r|--resume) RESUME_LOG="$2"; shift 2 ;;
    -q|--quick) QUICK_SCAN=true; shift ;;
    -n|--dry-run) DRY_RUN=true; shift ;;
    -e|--include-ts) INCLUDE_TS=true; shift ;;
    -b|--backup) CREATE_BACKUP=true; shift ;;
    -B|--no-backup) CREATE_BACKUP=false; shift ;;
    -k|--checksum) ENABLE_CHECKSUM=true; shift ;;
    -V|--verify) VERIFY_MODE=true; shift ;;
    -F|--full) FULL_DECODE=true; ADAPTIVE=false; shift ;;
    -R|--reset) RESET_STATE=true; shift ;;
    -S|--strict) STRICT_MODE=true; shift ;;
    --html) GENERATE_HTML=true; shift ;;
    --skip-extra) SKIP_EXTRA_TOOLS=true; shift ;;
    -h|--help) usage ;;
    --) shift; break ;;
    -*)
      echo -e "${RED}[FATAL]${NC} Unknown option: $1"; usage ;;
    *) SCAN_DIR="$1"; shift ;;
  esac
done

# Validate numeric args
for var_name in MAX_WORKERS SAMPLE_SECS MID_SAMPLES REPAIR_TIMEOUT; do
  val="${!var_name}"
  if ! [[ "$val" =~ ^[0-9]+$ ]]; then
    echo -e "${RED}[FATAL]${NC} ${var_name} must be a non-negative integer (got: '$val')"
    exit 1
  fi
done

# ── Absolute path for scan directory ───────────────────────────
if ! cd "$SCAN_DIR" 2>/dev/null; then
  echo -e "${RED}[FATAL]${NC} Cannot change to directory: $SCAN_DIR"
  exit 1
fi
SCAN_DIR="$(pwd -P)"
cd - >/dev/null

# ── Dependencies ──────────────────────────────────────────────
missing=()
for cmd in ffmpeg ffprobe flock awk file realpath; do
  command -v "$cmd" &>/dev/null || missing+=("$cmd")
done
if (( ${#missing[@]} > 0 )); then
  echo -e "${RED}[FATAL]${NC} Missing: ${missing[*]}"
  echo "Install: sudo apt install ffmpeg gawk util-linux realpath"
  exit 1
fi

if [ -n "$OUTPUT_DIR" ]; then
  mkdir -p "$OUTPUT_DIR" || { echo -e "${RED}[FATAL]${NC} Cannot create output dir: $OUTPUT_DIR"; exit 1; }
fi

if $ENABLE_CHECKSUM || $VERIFY_MODE; then
  command -v sha256sum &>/dev/null || { echo -e "${RED}[FATAL]${NC} sha256sum required for -k/-V"; exit 1; }
fi

# ── Optional extra tools (v14) ─────────────────────────────
declare -A EXTRA_TOOLS
EXTRA_TOOLS=(
  [mkvmerge]=""
  [untrunc]=""
  [MP4Box]=""
  [avifix]=""
)
if ! $SKIP_EXTRA_TOOLS; then
  for tool in "${!EXTRA_TOOLS[@]}"; do
    if command -v "$tool" &>/dev/null; then
      EXTRA_TOOLS["$tool"]="$(command -v "$tool")"
    fi
  done
fi
HAVE_MKVMERGE=false; [ -n "${EXTRA_TOOLS[mkvmerge]}" ] && HAVE_MKVMERGE=true
HAVE_UNTRUNC=false; [ -n "${EXTRA_TOOLS[untrunc]}" ] && HAVE_UNTRUNC=true
HAVE_MP4BOX=false; [ -n "${EXTRA_TOOLS[MP4Box]}" ] && HAVE_MP4BOX=true
HAVE_AVIFIX=false; [ -n "${EXTRA_TOOLS[avifix]}" ] && HAVE_AVIFIX=true

if [ -n "$REFERENCE_DIR" ] && [ ! -d "$REFERENCE_DIR" ]; then
  echo -e "${RED}[FATAL]${NC} Reference dir not found: $REFERENCE_DIR"; exit 1
fi
export HAVE_MKVMERGE HAVE_UNTRUNC HAVE_MP4BOX HAVE_AVIFIX REFERENCE_DIR

# ── HW acceleration detection (unchanged) ──────────────────
detect_hw_accel() {
  if [ "$HW_ACCEL" = "none" ]; then
    echo ""
    return
  fi
  if [ -n "$HW_ACCEL" ] && [ "$HW_ACCEL" != "auto" ]; then
    if ffmpeg -hide_banner -hwaccel "$HW_ACCEL" -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - 2>/dev/null; then
      echo "$HW_ACCEL"
    else
      echo -e "${YELLOW}[WARN]${NC} HW accel '$HW_ACCEL' not available, falling back to software." >&2
      echo ""
    fi
    return
  fi
  for accel in cuda vaapi v4l2m2m; do
    if ffmpeg -hide_banner -hwaccel "$accel" -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - 2>/dev/null; then
      echo "$accel"
      return
    fi
  done
  echo ""
}
HW_ACCEL_RESOLVED=$(detect_hw_accel)
HWACCEL_ARGS=()
[ -n "$HW_ACCEL_RESOLVED" ] && HWACCEL_ARGS=(-hwaccel "$HW_ACCEL_RESOLVED")
HWACCEL_ARGS_STR="${HWACCEL_ARGS[*]}"
export HWACCEL_ARGS_STR

detect_hw_encoder() {
  local accel="$1"
  case "$accel" in
    cuda) ffmpeg -hide_banner -encoders 2>/dev/null | grep -q nvenc && echo "h264_nvenc" ;;
    vaapi) ffmpeg -hide_banner -encoders 2>/dev/null | grep -q h264_vaapi && echo "h264_vaapi" ;;
  esac
}
HW_ENCODER=$(detect_hw_encoder "$HW_ACCEL_RESOLVED")
[ -n "$HW_ENCODER" ] && ENABLE_HW_ENCODE=true
export HW_ENCODER ENABLE_HW_ENCODE

# ── Worker auto‑tuning ──────────────────────────────────────
detect_storage_type() {
  local dir="$1"
  local mount_dev base_dev rota_file
  mount_dev=$(df --output=source "$dir" 2>/dev/null | tail -1)
  base_dev=$(basename "$mount_dev" | sed 's/[0-9]*$//')
  rota_file="/sys/block/${base_dev}/queue/rotational"
  [ -f "$rota_file" ] && cat "$rota_file" || echo "unknown"
}
STORAGE_TYPE=$(detect_storage_type "$SCAN_DIR")
if (( MAX_WORKERS == 0 )); then
  NCPU=$(nproc 2>/dev/null || echo 4)
  if [ "$STORAGE_TYPE" = "1" ]; then
    MAX_WORKERS=$(( NCPU < 3 ? NCPU : 3 ))
  else
    MAX_WORKERS=$(( NCPU > 2 ? NCPU - 1 : 2 ))
  fi
fi

# ── Setup ──────────────────────────────────────────────────────
START_EPOCH=$(date +%s)
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
error_log="$(pwd)/video_repair_${TIMESTAMP}.log"
corrected_log="$(pwd)/video_repair_${TIMESTAMP}.corrected"
details_log="$(pwd)/video_repair_${TIMESTAMP}.details"
html_report="$(pwd)/video_repair_${TIMESTAMP}.html"
TMPDIR_WORK=$(mktemp -d /tmp/vid_repair_XXXXXX)

$RESET_STATE && rm -f "$STATE_FILE"
touch "$STATE_FILE"

state_mark_ok() {
  local f="$1"
  local size mtime
  size=$(stat -c%s -- "$f" 2>/dev/null || echo 0)
  mtime=$(stat -c%Y -- "$f" 2>/dev/null || echo 0)
  ( flock -x 9; echo "$f|$size|$mtime" >> "$STATE_FILE" ) 9>"$state_lock"
  if [ "$ENABLE_CHECKSUM" = "true" ]; then
    local hash
    hash=$(sha256sum -- "$f" 2>/dev/null | cut -d' ' -f1)
    [ -n "$hash" ] && ( flock -x 9; echo "$hash  $f" >> "$CHECKSUM_FILE" ) 9>"$checksum_lock"
  fi
}

state_is_ok() {
  local f="$1"
  local size mtime
  size=$(stat -c%s -- "$f" 2>/dev/null || echo 0)
  mtime=$(stat -c%Y -- "$f" 2>/dev/null || echo 0)
  grep -q "^$f|$size|$mtime$" "$STATE_SORTED" 2>/dev/null
}

# Locks
log_lock="$TMPDIR_WORK/log.lock"
corrected_lock="$TMPDIR_WORK/corrected.lock"
state_lock="$TMPDIR_WORK/state.lock"
details_lock="$TMPDIR_WORK/details.lock"
checksum_lock="$TMPDIR_WORK/checksum.lock"
touch "$log_lock" "$corrected_lock" "$state_lock" "$details_lock" "$checksum_lock"
touch "$CHECKSUM_FILE"

# Counters
c_ok="$TMPDIR_WORK/c_ok"
c_repaired="$TMPDIR_WORK/c_repaired"
c_failed="$TMPDIR_WORK/c_failed"
c_skipped="$TMPDIR_WORK/c_skipped"
c_notvideo="$TMPDIR_WORK/c_notvideo"
c_processed="$TMPDIR_WORK/c_processed"
current_counter="$TMPDIR_WORK/current"
echo 0 | tee "$c_ok" "$c_repaired" "$c_failed" "$c_skipped" "$c_notvideo" "$c_processed" "$current_counter" > /dev/null

STATE_SORTED="$TMPDIR_WORK/state_sorted.txt"
sort -u "$STATE_FILE" > "$STATE_SORTED"
export STATE_SORTED

FIFO_SEM="$TMPDIR_WORK/job_fifo"
mkfifo "$FIFO_SEM"
exec 3<>"$FIFO_SEM"
for ((i = 0; i < MAX_WORKERS; i++)); do echo >&3; done

export RED GREEN YELLOW BLUE MAGENTA CYAN BOLD NC
export TIMESTAMP error_log corrected_log details_log TMPDIR_WORK
export DRY_RUN CREATE_BACKUP FULL_DECODE QUICK_SCAN ADAPTIVE INCLUDE_TS
export SAMPLE_SECS MID_SAMPLES STATE_FILE REPAIR_TIMEOUT SMALL_FILE_MB
export log_lock corrected_lock state_lock details_lock checksum_lock
export c_ok c_repaired c_failed c_skipped c_notvideo c_processed current_counter
export HWACCEL_ARGS_STR HW_ENCODER ENABLE_HW_ENCODE
export OUTPUT_DIR SCAN_DIR STRICT_MODE
export ENABLE_CHECKSUM CHECKSUM_FILE
export EXTRA_TOOLS SKIP_EXTRA_TOOLS

ABORTING=false
export ABORTING

cleanup() {
  $ABORTING && return
  ABORTING=true
  trap '' INT TERM
  echo -e "\n${RED}[INTERRUPTED]${NC} Stopping all workers..." >&2
  kill -TERM 0 2>/dev/null
  sleep 0.5
  kill -KILL 0 2>/dev/null
  wait 2>/dev/null
  exec 3>&- 2>/dev/null
  rm -rf "$TMPDIR_WORK"
  if [ -f "$c_ok" ]; then
    echo -e "\n${BOLD}=== Partial results (interrupted) ===${NC}" >&2
    echo -e "  Clean: $(cat "$c_ok" 2>/dev/null)  Repaired: $(cat "$c_repaired" 2>/dev/null)  Failed: $(cat "$c_failed" 2>/dev/null)  Skipped: $(cat "$c_skipped" 2>/dev/null)" >&2
  fi
  echo -e "${YELLOW}Cleanup done.${NC}" >&2
  exit 130
}
trap cleanup INT TERM
trap 'exec 3>&- 2>/dev/null; rm -rf "$TMPDIR_WORK"' EXIT

# ── Resume list ──────────────────────────────────────────────
already_fixed_list="$TMPDIR_WORK/already_fixed.txt"
: > "$already_fixed_list"
export already_fixed_list
if [ -n "$RESUME_LOG" ]; then
  if [ ! -f "$RESUME_LOG" ]; then
    echo -e "${RED}[FATAL]${NC} Resume log not found: $RESUME_LOG"; exit 1
  fi
  sed 's/^"//;s/"$//' "$RESUME_LOG" | grep -v '^Total' | sort > "$already_fixed_list"
  echo -e "${YELLOW}Resume: $(wc -l < "$already_fixed_list") files will be skipped.${NC}"
fi

# ── Helpers ──────────────────────────────────────────────────
increment() { local f="$1"; ( flock -x 9; echo $(( $(cat "$f") + 1 )) > "$f" ) 9>"${f}.lock"; }
export -f increment

log_block() {
  ( flock -x 9; for l in "$@"; do echo -e "$l" | tee -a "$error_log"; done ) 9>"$log_lock"
}
export -f log_block

log_details() {
  ( flock -x 9; echo "$1" >> "$details_log" ) 9>"$details_lock"
}
export -f log_details

calc() { awk "BEGIN { printf \"%d\", $1 }" 2>/dev/null; }
export -f calc
calc_gt() { awk "BEGIN { exit ($1 > $2) ? 0 : 1 }" 2>/dev/null; }
export -f calc_gt

# ── Disk space guard (v14) ──────────────────────────────────
check_disk_space() {
  local dir="$1" needed_bytes="$2"
  local avail_blocks avail_bytes
  avail_blocks=$(df --output=avail "$dir" 2>/dev/null | tail -1)
  [ -z "$avail_blocks" ] && return 1
  avail_bytes=$(( avail_blocks * 1024 ))
  local required=$(( needed_bytes * 2 + 100*1024*1024 ))
  (( avail_bytes >= required ))
}
export -f check_disk_space

# ── Error filter (unchanged) ─────────────────────────────
filter_ffmpeg_errors() {
  local strict="$STRICT_MODE"
  if [ "$strict" = "true" ]; then
    grep -v -E -i \
      -e 'first frame is no keyframe' \
      -e 'non-existing PPS' \
      -e 'SPS.*repeated' \
      -e 'concealing' \
      -e 'co located POCs unavailable' \
      -e 'mmco: unref short failure' \
      -e 'reference picture missing' \
      -e 'invalid cbp' \
      -e 'left block unavailable' \
      -e 'top block unavailable' \
      -e 'invalid mb type' \
      -e 'ac-tex damaged' \
      -e 'invalid intra' \
      -e 'Application provided invalid' \
      -e 'non monotonically increasing dts' \
      -e 'missing picture in access unit' \
      -e 'Header missing' \
      -e 'Unsupported codec with id 0' \
      -e 'get_buffer\(\) failed' \
      -e 'Failed setup for format vaapi' \
      -e 'hwaccel initialisation returned error' \
      2>/dev/null || true
  else
    grep -E -i \
      -e 'error' \
      -e 'corrupt' \
      -e 'invalid data' \
      -e 'failed' \
      -e 'could not' \
      -e 'decoding' \
      -e 'unable to' \
      2>/dev/null | grep -v -E -i \
      -e 'first frame is no keyframe' \
      -e 'non-existing PPS' \
      -e 'SPS.*repeated' \
      -e 'concealing' \
      -e 'co located POCs unavailable' \
      -e 'mmco: unref short failure' \
      -e 'reference picture missing' \
      -e 'invalid cbp' \
      -e 'left block unavailable' \
      -e 'top block unavailable' \
      -e 'invalid mb type' \
      -e 'ac-tex damaged' \
      -e 'invalid intra' \
      -e 'Application provided invalid' \
      -e 'non monotonically increasing dts' \
      -e 'missing picture in access unit' \
      -e 'Header missing' \
      -e 'Unsupported codec with id 0' \
      -e 'get_buffer\(\) failed' \
      -e 'Failed setup for format vaapi' \
      -e 'hwaccel initialisation returned error' \
      2>/dev/null || true
  fi
}
export -f filter_ffmpeg_errors

# ── File type detection ────────────────────────────────────
is_video_file() {
  local f="$1" mime
  mime=$(file -b --mime-type -- "$f" 2>/dev/null)
  case "$mime" in
    video/*|application/octet-stream) return 0 ;;
    application/x-matroska|application/mp4) return 0 ;;
    application/x-mpegURL|application/vnd.rn-realmedia*) return 0 ;;
    *) return 1 ;;
  esac
}
export -f is_video_file

# ── Probe (unchanged) ──────────────────────────────────────
probe_file() {
  local f="$1" warn_out="$2"
  ffprobe -v warning \
    -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 \
    -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 \
    -show_entries format=duration -of csv=p=0:nk=1 \
    -- "$f" 2>"$warn_out"
}
export -f probe_file

# ── Sample check (unchanged) ──────────────────────────────
sample_check() {
  local f="$1" err_out="$2" duration="$3"
  local -a hw_args=()
  [ -n "$HWACCEL_ARGS_STR" ] && read -ra hw_args <<< "$HWACCEL_ARGS_STR"

  if $FULL_DECODE; then
    ffmpeg -v error "${hw_args[@]}" -i "$f" -f null -- - 2>&1 | filter_ffmpeg_errors >>"$err_out"
    [ -s "$err_out" ] && return 1
    return 0
  fi

  local eff_samples=$MID_SAMPLES
  local eff_secs=$SAMPLE_SECS
  if $ADAPTIVE; then
    if (( duration < 300 )); then
      eff_samples=0
    elif (( duration < 1800 )); then
      eff_samples=1
    elif (( duration < 7200 )); then
      eff_samples=2
    else
      eff_samples=3
      eff_secs=$(( SAMPLE_SECS < 15 ? SAMPLE_SECS : 15 ))
    fi
  fi

  local -a seek_points=(0)
  if (( eff_samples > 0 )); then
    local step=$(calc "$duration / ($eff_samples + 1)")
    if (( step > 0 )); then
      for (( i=1; i<=eff_samples; i++ )); do
        local pt=$(calc "$step * $i")
        local limit=$(calc "$duration - $eff_secs")
        (( pt < limit )) && seek_points+=("$pt")
      done
    fi
  fi
  if calc_gt "$duration" "$eff_secs"; then
    seek_points+=("$(calc "$duration - $eff_secs")")
  fi

  local tmp_err
  tmp_err=$(mktemp "$TMPDIR_WORK/sample_XXXXXX")
  for pt in "${seek_points[@]}"; do
    ffmpeg -v error "${hw_args[@]}" -ss "$pt" -i "$f" -t "$eff_secs" -f null -- - 2>&1 | filter_ffmpeg_errors >>"$tmp_err"
  done
  if [ -s "$tmp_err" ]; then
    cat "$tmp_err" >> "$err_out"
    rm -f "$tmp_err"
    return 1
  fi
  rm -f "$tmp_err"
  return 0
}
export -f sample_check

# ── Quick scan ──────────────────────────────────────────────
quick_scan() {
  local f="$1" err_out="$2"
  ffmpeg -v error -i "$f" -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
  [ -s "$err_out" ] && return 1
  return 0
}
export -f quick_scan

# ── Repair attempt (v14 with extra tools & stream extraction) ──
attempt_repair() {
  local src="$1" dst="$2" rlog="$3"
  local audio_codec="$4"

  run_ffmpeg() {
    timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning \
      -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
      "$@" -y -- "$dst" 2>>"$rlog"
  }

  # Helper to verify repaired file probes
  probes_ok() {
    ffprobe -v error -show_entries format=duration -of csv=p=0 -- "$1" 2>/dev/null | grep -qE '^[0-9]'
  }

  # Strategy 1: Simple remux (copy all streams, explicit -map 0)
  run_ffmpeg -i "$src" -map 0 -c copy && return 0
  rm -f "$dst"

  # ── Lossless structural repair (v14 expanded) ──────────────
  local ext_lc="${src##*.}"; ext_lc="${ext_lc,,}"

  # MKV/WebM: mkvmerge
  if [[ "$ext_lc" == "mkv" || "$ext_lc" == "webm" ]] && $HAVE_MKVMERGE; then
    rm -f "$dst"
    if timeout "$REPAIR_TIMEOUT" mkvmerge -q -o "$dst" "$src" >>"$rlog" 2>&1 && [ -s "$dst" ] && probes_ok "$dst"; then
      return 0
    fi
    rm -f "$dst"
  fi

  # MP4/MOV: untrunc (if reference provided)
  if [[ "$ext_lc" == "mp4" || "$ext_lc" == "mov" || "$ext_lc" == "m4v" ]] && $HAVE_UNTRUNC && [ -n "$REFERENCE_DIR" ]; then
    local ref
    ref=$(find "$REFERENCE_DIR" -maxdepth 1 -type f -iname "*.${ext_lc}" 2>/dev/null | head -1)
    if [ -n "$ref" ]; then
      rm -f "$dst"
      if timeout "$REPAIR_TIMEOUT" untrunc -dst "$dst" "$ref" "$src" >>"$rlog" 2>&1 && [ -s "$dst" ] && probes_ok "$dst"; then
        return 0
      fi
      rm -f "$dst"
    fi
  fi

  # MP4/MOV: MP4Box moov repair (v14)
  if [[ "$ext_lc" == "mp4" || "$ext_lc" == "mov" || "$ext_lc" == "m4v" ]] && $HAVE_MP4BOX; then
    local mp4box_out="${dst}.mp4box"
    rm -f "$mp4box_out"
    if timeout "$REPAIR_TIMEOUT" MP4Box -inter 500 "$src" -out "$mp4box_out" >>"$rlog" 2>&1 && [ -s "$mp4box_out" ] && probes_ok "$mp4box_out"; then
      mv "$mp4box_out" "$dst"
      return 0
    fi
    rm -f "$mp4box_out"
  fi

  # AVI: avifix (v14)
  if [[ "$ext_lc" == "avi" || "$ext_lc" == "divx" ]] && $HAVE_AVIFIX; then
    local avi_fixed="${dst}.avifix"
    rm -f "$avi_fixed"
    if timeout "$REPAIR_TIMEOUT" avifix -i "$src" -o "$avi_fixed" >>"$rlog" 2>&1 && [ -s "$avi_fixed" ] && probes_ok "$avi_fixed"; then
      mv "$avi_fixed" "$dst"
      return 0
    fi
    rm -f "$avi_fixed"
  fi

  # ── Stream extraction + remux (v14) ──────────────────────
  log_block "    [v14] Trying stream extraction + remux ..."
  local v_codec a_codec
  v_codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null)
  a_codec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null)
  local v_ext="h264"; local a_ext="aac"
  case "$v_codec" in
    h264) v_ext="h264" ;;
    hevc|h265) v_ext="hevc" ;;
    mpeg4) v_ext="m4v" ;;
    vp9) v_ext="ivf" ;;
    *) v_ext="h264" ;;
  esac
  case "$a_codec" in
    aac) a_ext="aac" ;;
    mp3) a_ext="mp3" ;;
    ac3) a_ext="ac3" ;;
    *) a_ext="aac" ;;
  esac
  local v_out="${TMPDIR_WORK}/video_extracted.${v_ext}"
  local a_out="${TMPDIR_WORK}/audio_extracted.${a_ext}"
  local v_ok=false; local a_ok=false
  # Extract video
  if timeout "$REPAIR_TIMEOUT" ffmpeg -v warning -i "$src" -map 0:v -c copy -f "$v_ext" "$v_out" 2>>"$rlog"; then
    [ -s "$v_out" ] && v_ok=true
  fi
  # Extract audio
  if timeout "$REPAIR_TIMEOUT" ffmpeg -v warning -i "$src" -map 0:a -c copy -f "$a_ext" "$a_out" 2>>"$rlog"; then
    [ -s "$a_out" ] && a_ok=true
  fi
  # Remux (FIX: Added proper input format specifiers for raw elementary streams)
  if $v_ok && $a_ok; then
    if timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning \
        -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
        -f "$v_ext" -i "$v_out" -f "$a_ext" -i "$a_out" \
        -map 0:v -map 1:a -c copy -y -- "$dst" 2>>"$rlog"; then
      rm -f "$v_out" "$a_out"; return 0
    fi
  elif $v_ok; then
    if timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning \
        -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
        -f "$v_ext" -i "$v_out" -c copy -y -- "$dst" 2>>"$rlog"; then
      rm -f "$v_out" "$a_out"; return 0
    fi
  elif $a_ok; then
    :
  fi
  rm -f "$v_out" "$a_out"

  # ── Re-encode strategies (unchanged) ─────────────────────
  if [ -n "$audio_codec" ] && [ "$audio_codec" != "none" ]; then
    local vcodec="libx264"; local encode_opts="-preset fast -crf 22"
    if $ENABLE_HW_ENCODE && [ -n "$HW_ENCODER" ]; then
      vcodec="$HW_ENCODER"; encode_opts="-preset p1 -rc vbr -cq 22"
    fi
    run_ffmpeg -i "$src" -map 0 -c:v "$vcodec" $encode_opts -c:a copy && return 0
    rm -f "$dst"
  fi

  local vcodec="libx264"; local acodec="aac"; local vopts="-preset fast -crf 22"; local aopts="-b:a 128k"
  if $ENABLE_HW_ENCODE && [ -n "$HW_ENCODER" ]; then
    vcodec="$HW_ENCODER"; vopts="-preset p1 -rc vbr -cq 22"
  fi
  run_ffmpeg -i "$src" -map 0 -c:v "$vcodec" $vopts -c:a "$acodec" $aopts && return 0
  rm -f "$dst"

  run_ffmpeg -i "$src" -map 0 -c copy -movflags faststart && return 0
  rm -f "$dst"

  run_ffmpeg -i "$src" -map 0 -c:v libx264 -preset fast -crf 22 -c:a copy -movflags faststart && return 0
  rm -f "$dst"

  return 1
}
export -f attempt_repair

# ── Per-file processor (v14 with disk space check) ──────
process_file() {
  local file="$1" current="$2"
  local file_hash="${#file}_${file: -20}"
  file_hash="${file_hash//[^a-zA-Z0-9_]/_}"
  local wid="$TMPDIR_WORK/w_${BASHPID}_${file_hash}"
  local err_out="${wid}.errors"
  local ext="${file##*.}"
  [ "$ext" = "$file" ] || [ -z "$ext" ] && ext="mkv"
  ext="${ext,,}"
  local temp_repair="${wid}.repaired.${ext}"
  local repair_log="${wid}.repairlog"

  local out_file="$file"
  if [ -n "$OUTPUT_DIR" ]; then
    local rel_path="${file#$SCAN_DIR}"; rel_path="${rel_path#/}"
    out_file="$OUTPUT_DIR/${rel_path}"
    mkdir -p "$(dirname "$out_file")"
  fi

  # Skip checks
  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null; then
    increment "$c_skipped"; increment "$c_processed"; return
  fi
  if state_is_ok "$file"; then
    increment "$c_skipped"; increment "$c_processed"; return
  fi

  log_block "" "${CYAN}[#$current] ${BOLD}$file${NC}"

  if [ ! -f "$file" ]; then
    log_block "  ${YELLOW}[MISSING]${NC} File not found – skipping"
    increment "$c_notvideo"; increment "$c_processed"; return
  fi

  if ! is_video_file "$file"; then
    log_block "  ${YELLOW}[NOT VIDEO]${NC} $(file -b --mime-type -- "$file" 2>/dev/null || echo 'unknown') – skipping"
    increment "$c_notvideo"; increment "$c_processed"; return
  fi

  # Probe
  local probe_warn="${wid}.probe_warn"
  : > "$probe_warn"
  local probe_out
  probe_out=$(probe_file "$file" "$probe_warn")
  local vcodec acodec duration
  vcodec=$(echo "$probe_out" | sed -n '1p' | cut -d',' -f1)
  acodec=$(echo "$probe_out" | sed -n '2p' | cut -d',' -f1)
  duration=$(echo "$probe_out" | tail -1 | tr -d '[:space:]')
  [ -z "$vcodec" ] && vcodec="none"
  [ -z "$acodec" ] && acodec="none"

  local probe_failed=false
  local dur_int=0
  local file_size; file_size=$(stat -c%s -- "$file" 2>/dev/null || echo 0)
  local small_threshold=$(( SMALL_FILE_MB * 1048576 ))

  touch "$err_out"
  if [ -z "$duration" ]; then
    probe_failed=true
    log_block "  ${RED}[PROBE FAIL]${NC} Cannot read container – will attempt structural repair"
    echo "probe failed: cannot read container" >> "$err_out"
  else
    dur_int=$(calc "$duration")
  fi
  rm -f "$probe_warn"

  # Integrity check (skip if probe failed)
  if ! $probe_failed; then
    if $QUICK_SCAN; then
      log_block "  ${BLUE}[QUICK SCAN]${NC} ${dur_int}s, v:$vcodec a:$acodec"
      quick_scan "$file" "$err_out"
    elif $FULL_DECODE; then
      log_block "  ${BLUE}[FULL DECODE]${NC} ${dur_int}s, v:$vcodec a:$acodec"
      sample_check "$file" "$err_out" "$dur_int"
    elif (( file_size > 0 && file_size < small_threshold )); then
      log_block "  ${BLUE}[REMUX TEST]${NC} ${dur_int}s ($(( file_size / 1024 ))KB)"
      ffmpeg -v error -i "$file" -c copy -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
    else
      log_block "  ${BLUE}[SAMPLING]${NC} ${dur_int}s, v:$vcodec a:$acodec"
      sample_check "$file" "$err_out" "$dur_int"
    fi
  fi

  if [ ! -s "$err_out" ]; then
    log_block "  ${GREEN}[OK]${NC} Clean"
    state_mark_ok "$file"
    rm -f "$err_out"
    increment "$c_ok"; increment "$c_processed"
    log_details "OK|$file|$dur_int|$vcodec|$acodec"
    return
  fi

  local error_count=$(wc -l < "$err_out")
  local error_preview=$(head -3 "$err_out")
  rm -f "$err_out"
  log_block \
    "  ${RED}[ERRORS]${NC} ${error_count} line(s). Preview:" \
    "$error_preview"

  if $DRY_RUN; then
    log_block "  ${MAGENTA}[DRY-RUN]${NC} Would repair using strategy chain."
    increment "$c_failed"; increment "$c_processed"
    log_details "DRY_FAIL|$file|$dur_int|$vcodec|$acodec|$error_count"
    return
  fi

  if [ -n "$OUTPUT_DIR" ] && [ ! -w "$(dirname "$out_file")" ]; then
    log_block "  ${RED}[PERM DENIED]${NC} Output dir not writable – skipping."
    increment "$c_failed"; increment "$c_processed"; return
  fi
  if [ -z "$OUTPUT_DIR" ] && [ ! -w "$file" ]; then
    log_block "  ${RED}[PERM DENIED]${NC} File not writable – skipping."
    increment "$c_failed"; increment "$c_processed"; return
  fi

  # ── Disk space guard (v14) ──────────────────────────────
  local temp_dir="$TMPDIR_WORK"
  local output_dir="${OUTPUT_DIR:-$(dirname "$file")}"
  local needed=$(( file_size * 2 + 100*1024*1024 ))
  if ! check_disk_space "$temp_dir" "$needed"; then
    log_block "  ${RED}[DISK FULL]${NC} Not enough space in $temp_dir. Skipping."
    increment "$c_failed"; increment "$c_processed"; return
  fi
  if [ -n "$OUTPUT_DIR" ] && ! check_disk_space "$output_dir" "$needed"; then
    log_block "  ${RED}[DISK FULL]${NC} Not enough space in $output_dir. Skipping."
    increment "$c_failed"; increment "$c_processed"; return
  fi

  # Repair
  log_block "  ${BLUE}Repairing...${NC}"
  attempt_repair "$file" "$temp_repair" "$repair_log" "$acodec"

  if [ $? -ne 0 ] || [ ! -s "$temp_repair" ]; then
    log_block \
      "  ${RED}[REPAIR FAILED]${NC} All strategies exhausted" \
      "  $(tail -5 "$repair_log" 2>/dev/null)"
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"; increment "$c_processed"
    log_details "FAIL|$file|$dur_int|$vcodec|$acodec|$error_count"
    return
  fi

  local repaired_size=$(stat -c%s "$temp_repair" 2>/dev/null || echo 0)
  local min_size=$(( file_size / 4 ))
  if (( repaired_size < min_size && file_size > 1048576 )); then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file too small (${repaired_size} vs ${file_size}) – kept original."
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"; increment "$c_processed"
    log_details "FAIL_SMALL|$file|$dur_int|$vcodec|$acodec|$repaired_size"
    return
  fi

  # Verify repaired file
  local rep_dur
  rep_dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -- "$temp_repair" 2>/dev/null)
  [ -z "$rep_dur" ] && rep_dur="$dur_int"
  local rep_dur_int=$(calc "$rep_dur")
  local verify_err="${wid}.verify"
  : > "$verify_err"
  if ! sample_check "$temp_repair" "$verify_err" "$rep_dur_int"; then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file still has errors – kept original."
    rm -f "$temp_repair" "$repair_log" "$verify_err"
    increment "$c_failed"; increment "$c_processed"
    log_details "FAIL_VERIFY|$file|$dur_int|$vcodec|$acodec"
    return
  fi
  rm -f "$verify_err"

  # Install
  if [ -n "$OUTPUT_DIR" ]; then
    mv -- "$temp_repair" "$out_file"
    log_block "  ${GREEN}[REPAIRED]${NC} → $out_file"
  else
    $CREATE_BACKUP && cp -- "$file" "${file}.bak_${TIMESTAMP}"
    mv -- "$temp_repair" "$file"
    log_block "  ${GREEN}[REPAIRED]${NC} \"$file\""
  fi
  ( flock -x 9; echo "\"$file\"" >> "$corrected_log" ) 9>"$corrected_lock"
  state_mark_ok "$file"
  rm -f "$repair_log"
  increment "$c_repaired"; increment "$c_processed"
  log_details "REPAIRED|$file|$dur_int|$vcodec|$acodec"
}
export -f process_file

# ── Banner ────────────────────────────────────────────────────
echo -e "${BOLD}=== Video Repair v14 (Full Suite) – $(date) ===${NC}" | tee "$error_log"
echo "Files that required repair:" > "$corrected_log"
echo "Detailed report: file|duration|vcodec|acodec|status" > "$details_log"

if [ "$STORAGE_TYPE" = "1" ]; then
  echo -e "${YELLOW}[HDD]${NC} Spinning disk – workers capped at $MAX_WORKERS." | tee -a "$error_log"
elif [ "$STORAGE_TYPE" = "0" ]; then
  echo -e "${GREEN}[SSD]${NC} Solid state – $MAX_WORKERS parallel workers." | tee -a "$error_log"
fi

[ -n "$HW_ACCEL_RESOLVED" ] && echo -e "${GREEN}[HW DECODE]${NC} Using $HW_ACCEL_RESOLVED" | tee -a "$error_log"
$ENABLE_HW_ENCODE && [ -n "$HW_ENCODER" ] && echo -e "${GREEN}[HW ENCODE]${NC} Using $HW_ENCODER" | tee -a "$error_log"
$DRY_RUN && echo -e "${MAGENTA}[DRY-RUN]${NC}" | tee -a "$error_log"
$FULL_DECODE && echo -e "${MAGENTA}[FULL DECODE]${NC} All shortcuts disabled." | tee -a "$error_log"
$QUICK_SCAN && echo -e "${MAGENTA}[QUICK SCAN]${NC} Probe only – no decode." | tee -a "$error_log"
$STRICT_MODE && echo -e "${MAGENTA}[STRICT MODE]${NC} Will repair on any warning." | tee -a "$error_log"
$CREATE_BACKUP && echo -e "${GREEN}[BACKUP]${NC} Originals backed up (.bak_${TIMESTAMP})" | tee -a "$error_log" || echo -e "${YELLOW}[BACKUP]${NC} Disabled (-B)" | tee -a "$error_log"
$ENABLE_CHECKSUM && echo -e "${GREEN}[CHECKSUM]${NC} Manifest: $CHECKSUM_FILE" | tee -a "$error_log"

# Show extra tools status
if ! $SKIP_EXTRA_TOOLS; then
  echo -e "${BLUE}Extra tools:${NC}" | tee -a "$error_log"
  for tool in mkvmerge untrunc MP4Box avifix; do
    if [ -n "${EXTRA_TOOLS[$tool]}" ]; then
      echo -e "  ${GREEN}✓${NC} $tool: ${EXTRA_TOOLS[$tool]}" | tee -a "$error_log"
    else
      echo -e "  ${RED}✗${NC} $tool: not found" | tee -a "$error_log"
    fi
  done
else
  echo -e "${YELLOW}Extra tools disabled (--skip-extra)${NC}" | tee -a "$error_log"
fi

echo -e "${BLUE}Directory : $SCAN_DIR${NC}" | tee -a "$error_log"
[ -n "$OUTPUT_DIR" ] && echo -e "${BLUE}Output    : $OUTPUT_DIR${NC}" | tee -a "$error_log"
$FULL_DECODE || echo -e "${BLUE}Sampling  : ${SAMPLE_SECS}s × (start + ${MID_SAMPLES} mid + end) [adaptive=$ADAPTIVE]${NC}" | tee -a "$error_log"
echo -e "${BLUE}Workers   : $MAX_WORKERS  |  Timeout: ${REPAIR_TIMEOUT}s${NC}" | tee -a "$error_log"
echo -e "${BLUE}State     : $STATE_FILE${NC}" | tee -a "$error_log"
echo -e "${BLUE}Small file: <${SMALL_FILE_MB}MB → remux-test only${NC}" | tee -a "$error_log"
echo -e "${BLUE}Streaming: processing files as they are found (no total count)${NC}" | tee -a "$error_log"
echo -e "${BLUE}Filtering: only real decoding errors trigger repairs${NC}" | tee -a "$error_log"
echo -e "${BLUE}Path resolution: realpath with base directory${NC}" | tee -a "$error_log"
$GENERATE_HTML && echo -e "${BLUE}HTML report: $html_report${NC}" | tee -a "$error_log"

# ── Find and stream files ─────────────────────────────────────
PRUNE_DIRS=(
  .venv venv .env env node_modules __pycache__ .git .svn .hg
  .tox .mypy_cache .pytest_cache site-packages dist build egg-info
  .cache .npm .cargo target
)
prune_expr=()
for d in "${PRUNE_DIRS[@]}"; do
  prune_expr+=(-path "*/$d" -prune -o)
done

ts_ext=()
$INCLUDE_TS && ts_ext=(-o -name "*.ts")

find_cmd=()
find_cmd+=(find .)
find_cmd+=("${prune_expr[@]}")
find_cmd+=(-type f \( \
  -name "*.mp4" -o -name "*.avi" -o -name "*.mov" -o -name "*.mkv" \
  -o -name "*.flv" -o -name "*.wmv" -o -name "*.m4v" -o -name "*.mpg" \
  -o -name "*.mpeg" -o -name "*.3gp" -o -name "*.webm" \
  -o -name "*.mts" -o -name "*.m2ts" \
  -o -name "*.vob" -o -name "*.divx" -o -name "*.ogv" \
  -o -name "*.rm" -o -name "*.rmvb" -o -name "*.asf" \
  "${ts_ext[@]}" \
  -o ! -name "*.*" \
\) -print0)

# ── Verify mode: checksum-only bit-rot scan ────────────────
if $VERIFY_MODE; then
  echo -e "${BOLD}=== Checksum Verify Mode (bit-rot scan) ===${NC}" | tee -a "$error_log"
  if [ ! -s "$CHECKSUM_FILE" ]; then
    echo -e "${RED}[FATAL]${NC} No checksum manifest at $CHECKSUM_FILE — run once with -k first." | tee -a "$error_log"
    exit 1
  fi
  v_ok=0; v_bad=0; v_missing=0
  while IFS= read -r -d $'\0' rel_file; do
    abs_file=$(realpath -- "$SCAN_DIR/$rel_file" 2>/dev/null)
    [ -z "$abs_file" ] && continue
    recorded=$(awk -F'  ' -v f="$abs_file" '$2==f{h=$1} END{if(h)print h}' "$CHECKSUM_FILE")
    if [ -z "$recorded" ]; then
      echo -e "${YELLOW}[NO RECORD]${NC} $abs_file" | tee -a "$error_log"
      v_missing=$((v_missing + 1))
      continue
    fi
    current=$(sha256sum -- "$abs_file" 2>/dev/null | cut -d' ' -f1)
    if [ "$current" = "$recorded" ]; then
      v_ok=$((v_ok + 1))
    else
      echo -e "${RED}[BIT ROT DETECTED]${NC} $abs_file" | tee -a "$error_log"
      grep -vF "$abs_file|" "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null
      mv "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null
      v_bad=$((v_bad + 1))
    fi
  done < <(cd "$SCAN_DIR" && "${find_cmd[@]}")
  echo -e "${BOLD}Verify complete.${NC} OK: ${GREEN}$v_ok${NC}  Corrupted: ${RED}$v_bad${NC}  No record: ${YELLOW}$v_missing${NC}" | tee -a "$error_log"
  (( v_bad > 0 )) && exit 1 || exit 0
fi

# ── Normal processing ──────────────────────────────────────
(
  cd "$SCAN_DIR" || exit 1
  "${find_cmd[@]}"
) | while IFS= read -r -d $'\0' rel_file; do
  abs_file=$(realpath -- "$SCAN_DIR/$rel_file" 2>/dev/null)
  [ -z "$abs_file" ] && continue
  read -u 3
  (
    ( flock -x 9; echo $(( $(cat "$current_counter") + 1 )) > "$current_counter" ) 9>"${current_counter}.lock"
    current=$(cat "$current_counter")
    process_file "$abs_file" "$current"
    echo >&3
  ) &
done

wait

# ── Summary ───────────────────────────────────────────────────
ok=$(cat "$c_ok")
repaired=$(cat "$c_repaired")
failed=$(cat "$c_failed")
skipped=$(cat "$c_skipped")
notvideo=$(cat "$c_notvideo")
elapsed=$(( $(date +%s) - START_EPOCH ))
elapsed_fmt=$(printf '%dh %dm %ds' $((elapsed/3600)) $((elapsed%3600/60)) $((elapsed%60)))

checked=$(( ok + repaired + failed ))
if (( elapsed > 0 && checked > 0 )); then
  rate=$(( checked * 3600 / elapsed ))
  rate_str="${rate} files/hour"
else
  rate_str="N/A"
fi

total_processed=$(cat "$c_processed")
echo -e "\n${BOLD}=== Done – $(date) ===${NC}"                | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Elapsed     : $elapsed_fmt ($rate_str)${NC}" | tee -a "$error_log"
echo -e "${BOLD}${BLUE}Total processed: $total_processed${NC}" | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Not video   : $notvideo${NC}"         | tee -a "$error_log"
echo -e "${BOLD}${YELLOW}Skipped     : $skipped${NC}"          | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Clean       : $ok${NC}"                | tee -a "$error_log"
echo -e "${BOLD}${GREEN}Repaired    : $repaired${NC}"          | tee -a "$error_log"
echo -e "${BOLD}${RED}Failed      : $failed${NC}"              | tee -a "$error_log"
echo "Total files repaired: $repaired" >> "$corrected_log"

state_count=$(wc -l < "$STATE_FILE")
echo -e "${BLUE}State file : $state_count confirmed-OK entries${NC}"
echo -e "${BLUE}Log        : $error_log${NC}"
echo -e "${BLUE}Repaired   : $corrected_log${NC}"
echo -e "${BLUE}Details    : $details_log${NC}"

# ── HTML Report (v14) ──────────────────────────────────────
if $GENERATE_HTML; then
  cat > "$html_report" <<EOF
<!DOCTYPE html>
<html>
<head><title>Video Repair Report $TIMESTAMP</title>
<style>
body { font-family: monospace; padding: 20px; }
table { border-collapse: collapse; width: 100%; }
th, td { border: 1px solid #ddd; padding: 8px; text-align: left; }
th { background: #4CAF50; color: white; }
tr.ok { background: #d4edda; }
tr.repaired { background: #fff3cd; }
tr.failed { background: #f8d7da; }
tr.skip { background: #e2e3e5; }
tr.notvideo { background: #ffeeba; }
</style>
</head>
<body>
<h1>Video Repair Report – $TIMESTAMP</h1>
<p>Elapsed: $elapsed_fmt, Total processed: $total_processed</p>
<p>Clean: $ok | Repaired: $repaired | Failed: $failed | Skipped: $skipped | Not video: $notvideo</p>
<table>
<tr><th>Status</th><th>File</th><th>Duration (s)</th><th>VCodec</th><th>ACodec</th></tr>
EOF
  while IFS='|' read -r status file dur vcodec acodec rest; do
    [[ "$status" == "file" ]] && continue
    case "$status" in
      OK) cls="ok" ;;
      REPAIRED) cls="repaired" ;;
      FAIL*|DRY_FAIL) cls="failed" ;;
      *) cls="skip" ;;
    esac
    file_esc=$(echo "$file" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
    echo "<tr class=\"$cls\"><td>$status</td><td>$file_esc</td><td>$dur</td><td>$vcodec</td><td>$acodec</td></tr>" >> "$html_report"
  done < "$details_log"
  echo "</table></body></html>" >> "$html_report"
  echo -e "${BLUE}HTML report generated: $html_report${NC}"
fi

(( failed > 0 )) && exit 1 || exit 0
