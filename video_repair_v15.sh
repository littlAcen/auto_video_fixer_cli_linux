#!/bin/bash
# ================================================================
#  Video Repair v15
#
#  - Classifies damage (container vs. stream) and picks the repair
#    order per file type: lossless methods first, re-encode last
#  - Every candidate is verified (probe + decode) before it is
#    accepted; a rejected candidate falls through to the next method
#  - Work files are written next to the target (same filesystem),
#    never to /tmp, so large files no longer hit "disk full"
#  - Methods: untrunc (auto reference), MP4Box, mencoder -forceidx,
#    mkvmerge, ffmpeg remux/rewrap with corrupt-packet dropping,
#    re-encode with error concealment
# ================================================================

set -o pipefail
shopt -s lastpipe 2>/dev/null
exec 4>&1   # original stdout, for messages from inside redirected commands

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

INSTALL_PREFIX="${HOME}/.local"
INSTALL_BIN="${INSTALL_PREFIX}/bin"
BUILD_DIR="${INSTALL_PREFIX}/build"
export PATH="${INSTALL_BIN}:$PATH"
export GIT_TERMINAL_PROMPT=0
VAAPI_DEVICE="/dev/dri/renderD128"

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
STALL_SECS=180
INCLUDE_TS=false
HW_ACCEL=""
SMALL_FILE_MB=10
ADAPTIVE=true
STRICT_MODE=false
ENABLE_CHECKSUM=false
CHECKSUM_FILE="$(pwd)/video_checksums.sha256"
VERIFY_MODE=false
REFERENCE_DIR=""
GENERATE_HTML=false
RESET_STATE=false
SKIP_EXTRA_TOOLS=false
SKIP_AUTO_INSTALL=false
ASSUME_YES=false
INSTALL_ONLY=false
SKIP_SPACE_CHECK=false
DELETE_UNREPAIRABLE=false
LOG_ENABLED=false
REENCODE=false
LOW_PRIORITY=false
FASTSTART=true

usage() {
  printf '%b\n' "$(cat <<EOF
${BOLD}Video Repair v15${NC}

${BOLD}Usage:${NC} $0 [OPTIONS] [DIRECTORY]

  -j NUM     Parallel workers              (0 = auto: 2 on HDD, CPUs-1 on SSD)
  -s SECS    Seconds decoded per sample    (default: $SAMPLE_SECS)
  -m NUM     Extra mid-file sample points  (default: $MID_SAMPLES)
  -t SECS    Minimum timeout per method    (default: $REPAIR_TIMEOUT, scaled up for big/long files)
  --stall SECS  Stop an encode whose output does not advance for SECS (default: $STALL_SECS)
  -a ACCEL   HW accel: vaapi|cuda|v4l2m2m|auto|none (default: auto)
  -e         Include .ts extension
  -F         Full decode (slow but thorough)
  -q         Quick scan - read container only, no decode
  -o DIR     Output directory for repaired files (originals untouched)
  -n         Dry run - detect and show the repair plan, change nothing
  -b         Keep backups of originals (default: on)
  -B         No backup for same-format in-place repair
  -k         Maintain SHA-256 checksum manifest (bit-rot detection)
  -V         Verify mode: check files against checksum manifest only
  -u DIR     Extra reference dir for untrunc (healthy files from the same camera)
  -l         Write a log: one file video_repair_<timestamp>.log in the current
             directory with all output plus RESULT| lines per file.
             Without -l no log file is written.
  -r LOG     Resume: skip files repaired in a previous run (-l log file)
  -R         Reset state file (re-check all files)
  -S         Strict mode - also count concealed macroblock/frame damage
             (normal mode tolerates it because playback usually hides it)
  -d         Permanently delete files that cannot be repaired. Not deleted:
             files where a method hit the timeout, files skipped for space
             or permissions. Without -E files are deleted after the lossless
             methods failed, even if a re-encode might have repaired them.
             Not allowed together with -o.
  -E         Allow re-encoding (lossy, slow): re-encode video with error
             concealment, or audio only. Without -E only lossless methods
             run.
  -y         Answer yes to the tool install and the -d confirmation prompt
  --nice             Run with low CPU and disk priority (nice 10, ionice
                     best-effort 7) so playback and other work stay smooth
  --no-faststart     Do not move the MP4/MOV index to the file start
                     (faststart costs one extra write of the output file)
  --html             Generate an HTML summary report
  --skip-extra       Do not use extra repair tools (ffmpeg only)
  --no-auto-install  Never offer to install missing tools
  --install-only     Install missing tools, then exit
  --skip-space-check Do not check free space before repairing
  -h         Help

${BOLD}Diagnosis${NC}: before repairing, the script reads the container structure
  (MP4 boxes, AVI chunks/index, Matroska/TS headers) and checks whether the
  audio or the video decoder reported the errors. The method matching the
  diagnosis runs first, e.g. missing moov -> untrunc, missing AVI index ->
  mencoder, damaged audio only -> re-encode audio and copy video (-E).
  The default order below follows as fallback.

${BOLD}Default order${NC} (each result is verified before it is accepted):
  Container damage (unreadable header/index, missing moov):
    untrunc > MP4Box > mencoder -forceidx > mkvmerge > ffmpeg remux
    > rewrap to MKV > re-encode (-E)
  Stream damage (decode errors inside the video data):
    ffmpeg remux dropping corrupt packets > mkvmerge > mencoder
    > rewrap to MKV > re-encode (-E)

  If a lossless rewrap changes the format to .mkv, the original is always
  kept as <name>.bak_<timestamp>.
EOF
)"
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -j|--workers) MAX_WORKERS="$2"; shift 2 ;;
    -s|--sample) SAMPLE_SECS="$2"; shift 2 ;;
    -m|--mid) MID_SAMPLES="$2"; shift 2 ;;
    -t|--timeout) REPAIR_TIMEOUT="$2"; shift 2 ;;
    --stall) STALL_SECS="$2"; shift 2 ;;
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
    -y|--yes) ASSUME_YES=true; shift ;;
    -d|--delete) DELETE_UNREPAIRABLE=true; shift ;;
    -l|--logs) LOG_ENABLED=true; shift ;;
    -E|--reencode) REENCODE=true; shift ;;
    --nice) LOW_PRIORITY=true; shift ;;
    --no-faststart) FASTSTART=false; shift ;;
    --html) GENERATE_HTML=true; shift ;;
    --skip-extra) SKIP_EXTRA_TOOLS=true; shift ;;
    --no-auto-install) SKIP_AUTO_INSTALL=true; shift ;;
    --install-only) INSTALL_ONLY=true; shift ;;
    --skip-space-check) SKIP_SPACE_CHECK=true; shift ;;
    -h|--help) usage ;;
    --) shift; break ;;
    -*) echo -e "${RED}[FATAL]${NC} Unknown option: $1"; exit 1 ;;
    *) SCAN_DIR="$1"; shift ;;
  esac
done

# ── Tool installation ───────────────────────────────────────────
# A tool only counts if it is a real executable (ELF or script), so a
# failed download saved as a text file is not mistaken for a tool.
tool_ok() {
  local p magic
  p=$(command -v "$1" 2>/dev/null) || return 1
  [ -f "$p" ] && [ -x "$p" ] || return 1
  magic=$(head -c 4 "$p" | od -An -c | tr -d ' ')
  [[ "$magic" == '177ELF' || "$magic" == '#!'* ]]
}

apt_install() {
  command -v apt-get &>/dev/null || { echo -e "  ${YELLOW}apt-get not available${NC}"; return 1; }
  sudo apt-get install -y "$@"
}

install_mkvmerge() { apt_install mkvtoolnix; }
install_mencoder() { apt_install mencoder; }

install_mp4box() {
  apt_install gpac && tool_ok MP4Box && return 0
  echo -e "  ${CYAN}gpac package unavailable - building from source${NC}"
  apt_install git build-essential pkg-config zlib1g-dev || true
  local src="$BUILD_DIR/gpac"
  mkdir -p "$BUILD_DIR" "$INSTALL_BIN"
  rm -rf "$src"
  git clone --depth 1 https://github.com/gpac/gpac.git "$src" || return 1
  ( cd "$src" && ./configure --prefix="$INSTALL_PREFIX" && make -j"$(nproc)" && make install ) \
    >"$BUILD_DIR/gpac-build.log" 2>&1 \
    || { echo -e "  ${RED}build failed, see $BUILD_DIR/gpac-build.log${NC}"; return 1; }
}

install_untrunc() {
  apt_install git build-essential libavformat-dev libavcodec-dev libavutil-dev || true
  local src="$BUILD_DIR/untrunc"
  mkdir -p "$BUILD_DIR" "$INSTALL_BIN"
  rm -rf "$src"
  git clone --depth 1 https://github.com/anthwlock/untrunc.git "$src" || return 1
  ( cd "$src" && make ) >"$BUILD_DIR/untrunc-build.log" 2>&1 \
    || { echo -e "  ${RED}build failed, see $BUILD_DIR/untrunc-build.log${NC}"; return 1; }
  install -m 755 "$src/untrunc" "$INSTALL_BIN/untrunc"
}

auto_install_tools() {
  local missing=() t reply
  for t in mkvmerge MP4Box untrunc mencoder; do tool_ok "$t" || missing+=("$t"); done
  if (( ${#missing[@]} == 0 )); then
    echo -e "${GREEN}All repair tools present.${NC}"
    return
  fi
  echo -e "${YELLOW}Missing repair tools:${NC} ${missing[*]}"
  if $SKIP_AUTO_INSTALL; then echo "Auto-install disabled."; return; fi
  if ! $ASSUME_YES; then
    if [ ! -t 0 ]; then echo "No terminal - skipping install (use -y)."; return; fi
    read -r -p "Install missing tools now? [y/N] " reply
    [[ "$reply" =~ ^[YyJj] ]] || { echo "Skipping install."; return; }
  fi
  for t in "${missing[@]}"; do
    echo -e "${BLUE}[INSTALL]${NC} $t"
    case "$t" in
      mkvmerge) install_mkvmerge ;;
      MP4Box) install_mp4box ;;
      untrunc) install_untrunc ;;
      mencoder) install_mencoder ;;
    esac
    hash -r
    if tool_ok "$t"; then
      echo -e "  ${GREEN}OK${NC} $(command -v "$t")"
    else
      echo -e "  ${YELLOW}not installed - continuing without $t${NC}"
    fi
  done
}

echo -e "${BOLD}=== Video Repair v15 ===${NC}"
auto_install_tools
if $INSTALL_ONLY; then exit 0; fi

# ── Validation ──────────────────────────────────────────────────
for var_name in MAX_WORKERS SAMPLE_SECS MID_SAMPLES REPAIR_TIMEOUT STALL_SECS; do
  val="${!var_name}"
  if ! [[ "$val" =~ ^[0-9]+$ ]]; then
    echo -e "${RED}[FATAL]${NC} ${var_name} must be a non-negative integer (got: '$val')"
    exit 1
  fi
done

if ! SCAN_DIR="$(cd "$SCAN_DIR" 2>/dev/null && pwd -P)"; then
  echo -e "${RED}[FATAL]${NC} Cannot change to scan directory"
  exit 1
fi

# All workers and tools are children, so they inherit the priority.
if $LOW_PRIORITY; then
  renice -n 10 -p $$ >/dev/null 2>&1
  command -v ionice >/dev/null && ionice -c 2 -n 7 -p $$ >/dev/null 2>&1
fi

missing=()
for cmd in ffmpeg ffprobe flock awk file realpath timeout pgrep findmnt lsblk stat od; do
  command -v "$cmd" &>/dev/null || missing+=("$cmd")
done
if (( ${#missing[@]} > 0 )); then
  echo -e "${RED}[FATAL]${NC} Missing: ${missing[*]}"
  echo "Install: sudo apt install ffmpeg gawk util-linux procps coreutils file"
  exit 1
fi

if [ -n "$OUTPUT_DIR" ]; then
  mkdir -p "$OUTPUT_DIR" || { echo -e "${RED}[FATAL]${NC} Cannot create output dir: $OUTPUT_DIR"; exit 1; }
  OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"
fi
if [ -n "$REFERENCE_DIR" ] && [ ! -d "$REFERENCE_DIR" ]; then
  echo -e "${RED}[FATAL]${NC} Reference dir not found: $REFERENCE_DIR"; exit 1
fi
if $ENABLE_CHECKSUM || $VERIFY_MODE; then
  command -v sha256sum &>/dev/null || { echo -e "${RED}[FATAL]${NC} sha256sum required for -k/-V"; exit 1; }
fi

if $DELETE_UNREPAIRABLE && [ -n "$OUTPUT_DIR" ]; then
  echo -e "${RED}[FATAL]${NC} -d cannot be combined with -o (with -o the originals are never modified)"
  exit 1
fi
if $DELETE_UNREPAIRABLE && ! $DRY_RUN && ! $ASSUME_YES; then
  if [ ! -t 0 ]; then
    echo -e "${RED}[FATAL]${NC} -d needs confirmation: run in a terminal or add -y"
    exit 1
  fi
  echo -e "${RED}${BOLD}-d is set:${NC} files under $SCAN_DIR that cannot be repaired will be ${RED}permanently deleted${NC}."
  read -r -p "Type 'delete' to confirm: " reply
  [ "$reply" = "delete" ] || { echo "Not confirmed - exiting."; exit 1; }
fi

HAVE_MKVMERGE=false; HAVE_UNTRUNC=false; HAVE_MP4BOX=false; HAVE_MENCODER=false
if ! $SKIP_EXTRA_TOOLS; then
  tool_ok mkvmerge && HAVE_MKVMERGE=true
  tool_ok untrunc && HAVE_UNTRUNC=true
  tool_ok MP4Box && HAVE_MP4BOX=true
  tool_ok mencoder && HAVE_MENCODER=true
fi

# ── Hardware acceleration ───────────────────────────────────────
detect_hw_accel() {
  [ "$HW_ACCEL" = "none" ] && return
  local list=(cuda vaapi v4l2m2m)
  [ -n "$HW_ACCEL" ] && [ "$HW_ACCEL" != "auto" ] && list=("$HW_ACCEL")
  local accel
  for accel in "${list[@]}"; do
    if ffmpeg -nostdin -hide_banner -loglevel error -hwaccel "$accel" -f lavfi -i nullsrc=s=64x64:d=0.1 -f null - &>/dev/null; then
      echo "$accel"; return
    fi
  done
  [ "${#list[@]}" -eq 1 ] && echo -e "${YELLOW}[WARN]${NC} HW accel '$HW_ACCEL' not available, using software." >&2
}

# Encoders are test-encoded, not just looked up in the encoder list.
detect_hw_encoder() {
  case "$1" in
    cuda)
      ffmpeg -nostdin -hide_banner -loglevel error -f lavfi -i testsrc=d=0.2:s=256x256 \
        -c:v h264_nvenc -f null - &>/dev/null && echo "h264_nvenc" ;;
    vaapi)
      ffmpeg -nostdin -hide_banner -loglevel error -vaapi_device "$VAAPI_DEVICE" \
        -f lavfi -i testsrc=d=0.2:s=256x256 -vf 'format=nv12,hwupload' \
        -c:v h264_vaapi -f null - &>/dev/null && echo "h264_vaapi" ;;
  esac
}

HW_ACCEL_RESOLVED=$(detect_hw_accel)
HWACCEL_ARGS_STR=""
[ -n "$HW_ACCEL_RESOLVED" ] && HWACCEL_ARGS_STR="-hwaccel $HW_ACCEL_RESOLVED"
HW_ENCODER=""
$REENCODE && HW_ENCODER=$(detect_hw_encoder "$HW_ACCEL_RESOLVED")

# ── Storage type and worker count ───────────────────────────────
# lsblk -s walks from a dm-crypt/LVM device down to the physical disk.
detect_storage_type() {
  local src
  src=$(findmnt -no SOURCE --target "$1" 2>/dev/null | head -1)
  src="${src%%[*}"
  [ -b "$src" ] || { echo "unknown"; return; }
  if lsblk -sno ROTA "$src" 2>/dev/null | tr -d ' ' | grep -qx 1; then echo 1; else echo 0; fi
}
STORAGE_TYPE=$(detect_storage_type "$SCAN_DIR")
if (( MAX_WORKERS == 0 )); then
  NCPU=$(nproc 2>/dev/null || echo 4)
  if [ "$STORAGE_TYPE" = "0" ]; then
    MAX_WORKERS=$(( NCPU > 2 ? NCPU - 1 : 2 ))
  else
    MAX_WORKERS=2
  fi
fi

# ── Setup ───────────────────────────────────────────────────────
START_EPOCH=$(date +%s)
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
RUN_ID="$$_${START_EPOCH}"
log_file="$(pwd)/video_repair_${TIMESTAMP}.log"
html_report="$(pwd)/video_repair_${TIMESTAMP}.html"
TMPDIR_WORK=$(mktemp -d /tmp/vid_repair_XXXXXX)
# Per-file result rows; feed the HTML report and the RESULT| lines in the log.
details_log="$TMPDIR_WORK/details"
$LOG_ENABLED && : > "$log_file"

$RESET_STATE && rm -f "$STATE_FILE"
touch "$STATE_FILE"
$ENABLE_CHECKSUM && touch "$CHECKSUM_FILE"

log_lock="$TMPDIR_WORK/log.lock"
state_lock="$TMPDIR_WORK/state.lock"
details_lock="$TMPDIR_WORK/details.lock"
checksum_lock="$TMPDIR_WORK/checksum.lock"
temp_lock="$TMPDIR_WORK/temp.lock"
temp_list="$TMPDIR_WORK/tempfiles"
touch "$log_lock" "$state_lock" "$details_lock" "$checksum_lock" "$temp_lock" "$temp_list" "$details_log"

c_ok="$TMPDIR_WORK/c_ok"
c_repaired="$TMPDIR_WORK/c_repaired"
c_failed="$TMPDIR_WORK/c_failed"
c_skipped="$TMPDIR_WORK/c_skipped"
c_notvideo="$TMPDIR_WORK/c_notvideo"
c_processed="$TMPDIR_WORK/c_processed"
c_deleted="$TMPDIR_WORK/c_deleted"
current_counter="$TMPDIR_WORK/current"
for f in "$c_ok" "$c_repaired" "$c_failed" "$c_skipped" "$c_notvideo" "$c_processed" "$c_deleted" "$current_counter"; do
  echo 0 > "$f"
done

STATE_SORTED="$TMPDIR_WORK/state_sorted.txt"
sort -u "$STATE_FILE" > "$STATE_SORTED"

FIFO_SEM="$TMPDIR_WORK/job_fifo"
mkfifo "$FIFO_SEM"
exec 3<>"$FIFO_SEM"
for ((i = 0; i < MAX_WORKERS; i++)); do echo >&3; done

ABORTING=false

register_temp() { ( flock -x 9; printf '%s\n' "$1" >> "$temp_list" ) 9>"$temp_lock"; }

remove_temp_files() {
  [ -f "$temp_list" ] || return 0
  local p
  while IFS= read -r p; do [ -n "$p" ] && rm -f -- "$p"; done < "$temp_list"
}

kill_tree() {
  local sig=$1 pid=$2 child
  for child in $(pgrep -P "$pid" 2>/dev/null); do kill_tree "$sig" "$child"; done
  kill "-$sig" "$pid" 2>/dev/null
}

# Kills only this script's descendants; the script itself must survive
# to print results and remove work files.
cleanup() {
  $ABORTING && return
  ABORTING=true
  trap '' INT TERM
  echo -e "\n${RED}[INTERRUPTED]${NC} Stopping all workers..." >&2
  local c
  for c in $(pgrep -P $$); do kill_tree TERM "$c"; done
  sleep 1
  for c in $(pgrep -P $$); do kill_tree KILL "$c"; done
  wait 2>/dev/null
  echo -e "${BOLD}=== Partial results ===${NC}" >&2
  echo -e "  Clean: $(cat "$c_ok")  Repaired: $(cat "$c_repaired")  Failed: $(cat "$c_failed")  Skipped: $(cat "$c_skipped")" >&2
  remove_temp_files
  echo -e "${YELLOW}Work files removed, originals untouched.${NC}" >&2
  exit 130
}
trap cleanup INT TERM
trap 'exec 3>&- 2>/dev/null; remove_temp_files; rm -rf "$TMPDIR_WORK"' EXIT

state_mark_ok() {
  local f="$1" size mtime hash
  size=$(stat -c%s "$f" 2>/dev/null || echo 0)
  mtime=$(stat -c%Y "$f" 2>/dev/null || echo 0)
  ( flock -x 9; printf '%s|%s|%s\n' "$f" "$size" "$mtime" >> "$STATE_FILE" ) 9>"$state_lock"
  if $ENABLE_CHECKSUM; then
    hash=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
    [ -n "$hash" ] && ( flock -x 9; printf '%s  %s\n' "$hash" "$f" >> "$CHECKSUM_FILE" ) 9>"$checksum_lock"
  fi
}

state_is_ok() {
  local f="$1" size mtime
  size=$(stat -c%s "$f" 2>/dev/null || echo 0)
  mtime=$(stat -c%Y "$f" 2>/dev/null || echo 0)
  grep -qxF "$f|$size|$mtime" "$STATE_SORTED" 2>/dev/null
}

already_fixed_list="$TMPDIR_WORK/already_fixed.txt"
: > "$already_fixed_list"
if [ -n "$RESUME_LOG" ]; then
  if [ ! -f "$RESUME_LOG" ]; then
    echo -e "${RED}[FATAL]${NC} Resume log not found: $RESUME_LOG"; exit 1
  fi
  # RESULT|REPAIRED|<path>|... lines from a -l log; quoted lines from older .corrected files.
  {
    grep '^RESULT|REPAIRED|' "$RESUME_LOG" | cut -d'|' -f3
    grep '^"' "$RESUME_LOG" | sed 's/^"//;s/"$//'
  } | sort -u > "$already_fixed_list"
  echo -e "${YELLOW}Resume: $(wc -l < "$already_fixed_list") files will be skipped.${NC}"
fi

# ── Helpers ─────────────────────────────────────────────────────
increment() { local f="$1"; ( flock -x 9; echo $(( $(cat "$f") + 1 )) > "$f" ) 9>"${f}.lock"; }

strip_ansi() { sed 's/\x1b\[[0-9;]*m//g'; }

# Terminal always; with -l also the log file, without color codes.
log_tee() {
  if $LOG_ENABLED; then
    local text
    text=$(cat)
    printf '%s\n' "$text"
    ( flock -x 9; printf '%s\n' "$text" | strip_ansi >> "$log_file" ) 9>"$log_lock"
  else
    cat
  fi
}

log_block() {
  ( flock -x 9; local l
    for l in "$@"; do
      echo -e "$l"
      $LOG_ENABLED && echo -e "$l" | strip_ansi >> "$log_file"
    done ) 9>"$log_lock"
}

# Every line carries the file number so parallel output stays readable.
say() { log_block "${CYAN}[#${current:-?}]${NC} $*"; }

log_details() {
  ( flock -x 9; printf '%s\n' "$1" >> "$details_log" ) 9>"$details_lock"
  if $LOG_ENABLED; then
    ( flock -x 9; printf 'RESULT|%s\n' "$1" >> "$log_file" ) 9>"$log_lock"
  fi
}

calc() { awk "BEGIN { printf \"%d\", $1 }" 2>/dev/null; }
calc_gt() { awk "BEGIN { exit ($1 > $2) ? 0 : 1 }" 2>/dev/null; }

check_disk_space() {
  $SKIP_SPACE_CHECK && return 0
  local avail_kb
  avail_kb=$(df -Pk "$1" 2>/dev/null | awk 'NR==2 {print $4}')
  [[ "$avail_kb" =~ ^[0-9]+$ ]] || return 0
  (( avail_kb * 1024 >= $2 ))
}

free_mb() { df -Pk "$1" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1024}'; }

# ── Error filter ────────────────────────────────────────────────
# HW_NOISE is driver chatter and SEEK_NOISE appears whenever decoding
# starts mid-GOP at a sample point; neither is damage. CONCEAL lines are
# real macroblock/frame damage the decoder hid: tolerated in normal mode,
# counted in strict mode (-S).
HW_NOISE_RE='Failed setup for format vaapi|hwaccel initialisation returned error|get_buffer\(\) failed|Application provided invalid|Unsupported codec with id 0'
SEEK_NOISE_RE='first frame is no keyframe|non-existing PPS|SPS.*repeated|co located POCs unavailable|mmco: unref short failure|reference picture missing|missing picture in access unit|non monotonically increasing dts'
CONCEAL_RE='concealing|invalid cbp|left block unavailable|top block unavailable|invalid mb type|ac-tex damaged|invalid intra|Header missing'

filter_ffmpeg_errors() {
  if $STRICT_MODE; then
    grep -v -E -i "$HW_NOISE_RE|$SEEK_NOISE_RE" || true
  else
    grep -E -i 'error|corrupt|invalid data|failed|could not|decoding|unable to|moov atom|truncat|end of file' \
      | grep -v -E -i "$HW_NOISE_RE|$SEEK_NOISE_RE|$CONCEAL_RE" || true
  fi
}

# ── File type detection ─────────────────────────────────────────
# Files found by video extension are always treated as video: a damaged
# header often makes `file` report application/octet-stream or data.
is_video_file() {
  local f="$1" ext="$2" mime
  [ -n "$ext" ] && return 0
  mime=$(file -b --mime-type "$f" 2>/dev/null)
  case "$mime" in
    video/*|application/octet-stream|application/x-matroska|application/mp4) return 0 ;;
    application/x-mpegURL|application/vnd.rn-realmedia*|application/vnd.ms-asf|application/x-riff) return 0 ;;
    *) return 1 ;;
  esac
}

probe_file() {
  local f="$1"
  P_DUR=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$f" 2>/dev/null | head -1 | tr -d '[:space:]')
  [[ "$P_DUR" =~ ^[0-9]+(\.[0-9]+)?$ ]] || P_DUR=""
  P_VC=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$f" 2>/dev/null | head -1)
  P_AC=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$f" 2>/dev/null | head -1)
}

sample_check() {
  local f="$1" err_out="$2" duration="${3:-0}"
  local -a hw_args=()
  [ -n "$HWACCEL_ARGS_STR" ] && read -ra hw_args <<< "$HWACCEL_ARGS_STR"

  if $FULL_DECODE; then
    ffmpeg -nostdin -v error "${hw_args[@]}" -i "$f" -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
    [ -s "$err_out" ] && return 1
    return 0
  fi

  local eff_samples=$MID_SAMPLES eff_secs=$SAMPLE_SECS
  if $ADAPTIVE; then
    if (( duration < 300 )); then eff_samples=0
    elif (( duration < 1800 )); then eff_samples=1
    elif (( duration < 7200 )); then eff_samples=2
    else eff_samples=3; eff_secs=$(( SAMPLE_SECS < 15 ? SAMPLE_SECS : 15 ))
    fi
  fi

  local -a seek_points=(0)
  local i step pt limit
  if (( eff_samples > 0 )); then
    step=$(calc "$duration / ($eff_samples + 1)")
    if (( step > 0 )); then
      limit=$(calc "$duration - $eff_secs")
      for (( i=1; i<=eff_samples; i++ )); do
        pt=$(calc "$step * $i")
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
    ffmpeg -nostdin -v error "${hw_args[@]}" -ss "$pt" -i "$f" -t "$eff_secs" -f null - 2>&1 \
      | filter_ffmpeg_errors >>"$tmp_err"
  done
  if [ -s "$tmp_err" ]; then
    cat "$tmp_err" >> "$err_out"
    rm -f "$tmp_err"
    return 1
  fi
  rm -f "$tmp_err"
  return 0
}

quick_scan() {
  local f="$1" err_out="$2"
  ffmpeg -nostdin -v error -i "$f" -map 0 -c copy -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
  [ ! -s "$err_out" ]
}

classify_damage() {
  local err_file="$1" probe_failed="$2"
  # Decoder lines also say "Invalid data found", but that is stream damage.
  if [ "$probe_failed" = true ] || grep -v -i 'decoder' "$err_file" \
       | grep -q -i -E 'moov atom|could not find codec parameters|invalid data found when processing input|index|truncat|end of file|trailer|EBML'; then
    echo container
  else
    echo stream
  fi
}

container_fmt() {
  case "$1" in
    mp4|m4v) echo mp4 ;;
    mov) echo mov ;;
    3gp) echo 3gp ;;
    mkv) echo matroska ;;
    webm) echo webm ;;
    avi|divx) echo avi ;;
    ts|mts|m2ts) echo mpegts ;;
    mpg|mpeg) echo mpeg ;;
    vob) echo vob ;;
    flv) echo flv ;;
    wmv|asf) echo asf ;;
    ogv) echo ogg ;;
    rm|rmvb) echo rm ;;
    *) echo "" ;;
  esac
}

method_desc() {
  case "$1" in
    untrunc)       echo "untrunc - rebuild MP4/MOV index from a healthy reference file (lossless)" ;;
    mp4box)        echo "MP4Box - re-import all tracks into a new MP4 (lossless)" ;;
    mencoder_idx)  echo "mencoder -forceidx - rebuild AVI index (lossless)" ;;
    mkvmerge)      echo "mkvmerge - rewrite Matroska structure (lossless)" ;;
    mkv_rewrap)    echo "mkvmerge - rewrap into a new MKV container (lossless, becomes .mkv)" ;;
    ff_remux)      echo "ffmpeg remux, drop corrupt packets, regenerate timestamps (lossless)" ;;
    ff_remux_av)   echo "ffmpeg remux of main video + audio only (lossless, drops subtitles/data)" ;;
    ff_rewrap_mkv) echo "ffmpeg rewrap into MKV (lossless, becomes .mkv)" ;;
    reencode_audio) echo "re-encode audio only, video copied untouched (video stays lossless)" ;;
    reencode)      echo "re-encode with error concealment (lossy, last resort)" ;;
  esac
}

plan_methods() {
  local ext="$1" damage="$2" fam=other
  local -a m=()
  case "$ext" in
    mp4|m4v|mov|3gp) fam=mp4 ;;
    mkv|webm) fam=mkv ;;
    avi|divx) fam=avi ;;
  esac
  if [ "$damage" = container ]; then
    [ "$fam" = mp4 ] && $HAVE_UNTRUNC && m+=(untrunc)
    [ "$fam" = mp4 ] && $HAVE_MP4BOX && m+=(mp4box)
    [ "$fam" = avi ] && $HAVE_MENCODER && m+=(mencoder_idx)
    [ "$fam" = mkv ] && $HAVE_MKVMERGE && m+=(mkvmerge)
    m+=(ff_remux ff_remux_av)
    [ "$fam" != mkv ] && $HAVE_MKVMERGE && m+=(mkv_rewrap)
  else
    m+=(ff_remux ff_remux_av)
    [ "$fam" = mkv ] && $HAVE_MKVMERGE && m+=(mkvmerge)
    [ "$fam" = avi ] && $HAVE_MENCODER && m+=(mencoder_idx)
  fi
  [ "$fam" != mkv ] && [ -n "$(container_fmt "$ext")" ] && m+=(ff_rewrap_mkv)
  m+=(reencode)
  echo "${m[*]}"
}

# Healthy sibling (or -u DIR) file with the same extension, used by
# untrunc as a structural template. Best results come from the same camera.
find_reference() {
  local src="$1" ext="$2" d c n=0
  local -a dirs=()
  [ -n "$REFERENCE_DIR" ] && dirs+=("$REFERENCE_DIR")
  dirs+=("$(dirname "$src")")
  for d in "${dirs[@]}"; do
    while IFS= read -r -d '' c; do
      [ "$c" = "$src" ] && continue
      n=$((n + 1)); (( n > 15 )) && return 1
      if ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$c" 2>/dev/null | grep -q . \
         && ffprobe -v error -show_entries format=duration -of csv=p=0 "$c" 2>/dev/null | grep -qE '^[0-9]'; then
        printf '%s\n' "$c"
        return 0
      fi
    done < <(find "$d" -maxdepth 1 -type f -iname "*.${ext}" ! -name '.vrepair_*' -print0 2>/dev/null)
  done
  return 1
}

# ── Diagnosis ───────────────────────────────────────────────────
# Reads the container structure directly and looks at which decoder
# reported errors, then names the methods that fix that specific damage.
# Sets DIAG_TEXT and DIAG_PREF; the normal chain still runs afterwards.
hexat() { od -An -tx1 -v -N "$3" -j "$2" "$1" 2>/dev/null | tr -d ' \n'; }

hex2ascii() {
  local h="$1" i b s=""
  for (( i = 0; i < ${#h}; i += 2 )); do
    b="${h:i:2}"
    if [ "$b" = 00 ]; then s+="."; else s+="\\x$b"; fi
  done
  printf '%b' "$s"
}

le32() { local h="$1"; echo $(( 16#${h:6:2}${h:4:2}${h:2:2}${h:0:2} )); }

diagnose_mp4() {
  local f="$1" total off=0 n=0 hdr size type cut_box="" broken="" has_moov=false has_mdat=false
  total=$(stat -c%s "$f")
  while (( off + 8 <= total )); do
    n=$((n + 1)); (( n > 2000 )) && break
    hdr=$(hexat "$f" "$off" 16)
    (( ${#hdr} >= 16 )) || { broken=$off; break; }
    size=$(( 16#${hdr:0:8} ))
    type=$(hex2ascii "${hdr:8:8}")
    if (( size == 1 )); then
      (( ${#hdr} >= 32 )) || { broken=$off; break; }
      size=$(( 16#${hdr:16:16} ))
    elif (( size == 0 )); then
      size=$(( total - off ))
    fi
    if ! [[ "$type" =~ ^[a-zA-Z0-9\ ]{4}$ ]] || (( size < 8 )); then broken=$off; break; fi
    [ "$type" = moov ] && has_moov=true
    [ "$type" = mdat ] && has_mdat=true
    if (( off + size > total )); then cut_box="$type"; break; fi
    off=$(( off + size ))
  done

  if [ "$broken" = 0 ]; then
    DIAG_TEXT="MP4 header destroyed (no valid box at file start)"; DIAG_PREF="untrunc"
  elif [ "$cut_box" = moov ]; then
    DIAG_TEXT="MP4 index (moov) cut off at end of file"; DIAG_PREF="untrunc"
  elif ! $has_moov; then
    if $has_mdat; then
      DIAG_TEXT="MP4 index (moov) missing - recording was interrupted; needs a reference file from the same camera"
    else
      DIAG_TEXT="MP4 has neither index nor media box"
    fi
    DIAG_PREF="untrunc"
  elif [ "$cut_box" = mdat ]; then
    DIAG_TEXT="MP4 media data cut off after the index (truncated file) - salvage the intact part"
    DIAG_PREF="ff_remux mp4box"
  elif [ -n "$broken" ]; then
    DIAG_TEXT="MP4 box structure damaged at offset $broken"
    DIAG_PREF="mp4box ff_remux untrunc"
  fi
}

# OpenDML AVIs (>1 GB, extra "RIFF AVIX" segments) have no idx1 by design.
diagnose_avi() {
  local f="$1" total hdr riff_end off h id size broken="" truncated=false has_idx=false avix=false
  total=$(stat -c%s "$f")
  hdr=$(hexat "$f" 0 12)
  if [ "$(hex2ascii "${hdr:0:8}")" != RIFF ] || [ "$(hex2ascii "${hdr:16:8}")" != "AVI " ]; then
    DIAG_TEXT="AVI header destroyed"; DIAG_PREF="mencoder_idx ff_remux"
    return
  fi
  riff_end=$(( $(le32 "${hdr:8:8}") + 8 ))
  if (( riff_end > total )); then truncated=true; riff_end=$total; fi
  off=12
  while (( off + 8 <= riff_end )); do
    h=$(hexat "$f" "$off" 8)
    id=$(hex2ascii "${h:0:8}")
    [[ "$id" =~ ^[A-Za-z0-9\ ]{4}$ ]] || { broken=$off; break; }
    size=$(le32 "${h:8:8}")
    [ "$id" = idx1 ] && has_idx=true
    off=$(( off + 8 + size + size % 2 ))
  done
  (( riff_end + 8 <= total )) && [ "$(hex2ascii "$(hexat "$f" "$riff_end" 4)")" = RIFF ] && avix=true

  if $truncated; then
    DIAG_TEXT="AVI file cut off - index lost"; DIAG_PREF="mencoder_idx ff_remux"
  elif [ -n "$broken" ]; then
    DIAG_TEXT="AVI chunk structure damaged at offset $broken"; DIAG_PREF="mencoder_idx ff_remux"
  elif ! $has_idx && ! $avix; then
    DIAG_TEXT="AVI index (idx1) missing"; DIAG_PREF="mencoder_idx ff_remux"
  fi
}

diagnose_mkv() {
  if [ "$(hexat "$1" 0 4)" != 1a45dfa3 ]; then
    DIAG_TEXT="Matroska header destroyed"; DIAG_PREF="ff_remux mkvmerge"
  fi
}

diagnose_ts() {
  local f="$1" ext="$2" pos=0
  [ "$ext" = m2ts ] || [ "$ext" = mts ] && pos=4
  if [ "$(hexat "$f" "$pos" 1)" != 47 ]; then
    DIAG_TEXT="transport stream sync lost at file start"; DIAG_PREF="ff_remux"
  fi
}

AUDIO_ERR_RE='\[(aac|mp3|mp3float|mp2|mp2float|ac3|eac3|dca|opus|vorbis|flac|wmav[0-9]|pcm_[a-z0-9]+|aist#)'
VIDEO_ERR_RE='\[(h264|hevc|mpeg4|mpeg2video|mpeg1video|msmpeg4[a-z0-9]*|wmv[0-9]|vc1|vp8|vp9|av1|mjpeg|vist#)'

diagnose_stream() {
  local err="$1" ext="$2" a=false v=false
  grep -qiE "$AUDIO_ERR_RE" "$err" && a=true
  grep -qiE "$VIDEO_ERR_RE" "$err" && v=true
  if $a && ! $v; then
    DIAG_TEXT="only the audio track is damaged, video is intact"
    DIAG_PREF="reencode_audio"
  elif $v; then
    case "$ext" in
      ts|mts|m2ts|mpg|mpeg|vob)
        DIAG_TEXT="damaged video packets in a stream container - try dropping them first"
        DIAG_PREF="ff_remux reencode" ;;
      *)
        DIAG_TEXT="video bitstream damaged - remuxing cannot fix this, re-encode needed"
        DIAG_PREF="reencode" ;;
    esac
  fi
}

diagnose_file() {
  local f="$1" ext="$2" err="$3" damage="$4"
  DIAG_TEXT=""; DIAG_PREF=""
  case "$ext" in
    mp4|m4v|mov|3gp) diagnose_mp4 "$f" ;;
    avi|divx) diagnose_avi "$f" ;;
    mkv|webm) diagnose_mkv "$f" ;;
    ts|mts|m2ts) diagnose_ts "$f" "$ext" ;;
  esac
  [ -z "$DIAG_TEXT" ] && [ "$damage" = stream ] && diagnose_stream "$err" "$ext"
  [ -z "$DIAG_TEXT" ] && DIAG_TEXT="no specific cause identified - using the default order"
}

method_available() {
  case "$1" in
    untrunc) $HAVE_UNTRUNC ;;
    mp4box) $HAVE_MP4BOX ;;
    mencoder_idx) $HAVE_MENCODER ;;
    mkvmerge|mkv_rewrap) $HAVE_MKVMERGE ;;
    reencode|reencode_audio) $REENCODE ;;
    *) return 0 ;;
  esac
}

# Diagnosed methods first, then the default chain, without duplicates.
build_plan() {
  local -a pref base out=()
  local x y dup
  read -ra pref <<< "$3"
  read -ra base <<< "$(plan_methods "$1" "$2")"
  for x in "${pref[@]}" "${base[@]}"; do
    method_available "$x" || continue
    dup=false
    for y in "${out[@]}"; do [ "$x" = "$y" ] && { dup=true; break; }; done
    $dup || out+=("$x")
  done
  echo "${out[*]}"
}

# Copy-based results must keep at least 25% of the original size;
# re-encodes are exempt because a lower bitrate is expected there.
verify_candidate() {
  local f="$1" orig_size="$2" check_size="$3" sz d di vf
  [ -s "$f" ] || { say "    no output produced"; return 1; }
  sz=$(stat -c%s "$f")
  if $check_size && (( orig_size > 1048576 && sz < orig_size / 4 )); then
    say "    output too small ($(( sz / 1048576 )) MB of $(( orig_size / 1048576 )) MB)"
    return 1
  fi
  if ! ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$f" 2>/dev/null | grep -q .; then
    say "    output has no readable video stream"
    return 1
  fi
  d=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$f" 2>/dev/null | head -1)
  [[ "$d" =~ ^[0-9]+(\.[0-9]+)?$ ]] && di=$(calc "$d") || di=0
  vf=$(mktemp "$TMPDIR_WORK/verify_XXXXXX")
  if sample_check "$f" "$vf" "$di"; then
    rm -f "$vf"
    say "    verified: ${di}s, $(( sz / 1048576 )) MB, decodes cleanly"
    return 0
  fi
  say "    still has errors: $(head -1 "$vf")"
  rm -f "$vf"
  return 1
}

# ── Repair ──────────────────────────────────────────────────────
# Sets REPAIR_OUT, REPAIR_EXT and REPAIR_METHOD on success.
attempt_repair() {
  local src="$1" work="$2" rlog="$3" ext="$4" damage="$5" dur="$6" size="$7" pref="$8"
  REPAIR_OUT=""; REPAIR_EXT=""; REPAIR_METHOD=""
  REPAIR_TIMED_OUT=false

  local fmt same_ext="$ext"
  fmt=$(container_fmt "$ext")
  [ -z "$fmt" ] && { fmt=matroska; same_ext=mkv; }

  local copy_to=$(( size / (20 * 1048576) + 120 ))
  (( copy_to < REPAIR_TIMEOUT )) && copy_to=$REPAIR_TIMEOUT
  local enc_to=$(( dur * 4 + 600 ))
  (( enc_to < REPAIR_TIMEOUT )) && enc_to=$REPAIR_TIMEOUT

  local -a in_opts=(-err_detect ignore_err -fflags +genpts+igndts+discardcorrupt)
  local -a mux_opts=()
  [[ "$ext" == m2ts || "$ext" == mts ]] && mux_opts=(-mpegts_m2ts_mode 1)
  # Index at the file start: streaming servers can start and seek at once.
  if $FASTSTART && [[ "$fmt" == mp4 || "$fmt" == mov || "$fmt" == 3gp ]]; then
    mux_opts=(-movflags +faststart)
  fi

  # A timeout means "not finished", not "unrepairable"; -d must not delete then.
  # -k: ffmpeg finishes gracefully on the first TERM and can hang there.
  tm() {
    timeout -k 30 "$@"
    local rc=$?
    if (( rc == 124 || rc == 137 )); then
      REPAIR_TIMED_OUT=true
      say "    timed out after ${1}s" >&4
    fi
    return $rc
  }

  ff() {
    local to="$1"; shift
    tm "$to" ffmpeg -nostdin -hide_banner -loglevel warning -y "$@" 2>>"$rlog"
  }

  # Encodes run with a watchdog on ffmpeg's -progress output: stopped when
  # the output time has not advanced for STALL_SECS, or when it runs far
  # past the source duration (broken timestamps make ffmpeg duplicate
  # frames endlessly). Prints progress every 30 s so a long encode is visible.
  ffw() {
    local to="$1"; shift
    local prog="$TMPDIR_WORK/progress_${BASHPID}" pid rc t=0 idle=0 cur last=-1 secs speed why=""
    local limit=$(( dur > 0 ? dur * 2 + 120 : 0 ))
    FFW_STOPPED=false
    : > "$prog"
    timeout -k 30 "$to" ffmpeg -nostdin -hide_banner -loglevel warning -y \
      -progress "$prog" -stats_period 5 "$@" 2>>"$rlog" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      sleep 5; t=$(( t + 5 ))
      cur=$(grep '^out_time_us=' "$prog" | tail -1 | cut -d= -f2)
      [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
      secs=$(( cur / 1000000 ))
      if (( cur > last )); then last=$cur; idle=0; else idle=$(( idle + 5 )); fi
      if (( idle >= STALL_SECS )); then why="no progress for ${STALL_SECS}s"
      elif (( limit > 0 && secs > limit )); then why="output ${secs}s, source only ${dur}s (broken timestamps)"
      fi
      if [ -n "$why" ]; then
        say "    stopped: $why" >&4
        kill_tree TERM "$pid"; sleep 2; kill_tree KILL "$pid"
        break
      fi
      if (( t % 30 == 0 )); then
        speed=$(grep '^speed=' "$prog" | tail -1 | cut -d= -f2 | tr -d ' ')
        if (( dur > 0 )); then
          say "    encoding: ${secs}/${dur}s ($(( secs * 100 / dur ))%), speed ${speed:-?}" >&4
        else
          say "    encoding: ${secs}s, speed ${speed:-?}" >&4
        fi
      fi
    done
    wait "$pid"; rc=$?
    rm -f "$prog"
    if [ -n "$why" ]; then REPAIR_TIMED_OUT=true; FFW_STOPPED=true; return 1; fi
    if (( rc == 124 || rc == 137 )); then
      REPAIR_TIMED_OUT=true; FFW_STOPPED=true
      say "    timed out after ${to}s" >&4
    fi
    return $rc
  }

  local -a methods
  read -ra methods <<< "$(build_plan "$ext" "$damage" "$pref")"
  say "  ${CYAN}[PLAN]${NC} ${#methods[@]} methods, diagnosed first: ${methods[*]}"

  local i=0 n=${#methods[@]} m out oext ok check_size ref rc verified
  for m in "${methods[@]}"; do
    i=$((i + 1))
    oext="$same_ext"
    [[ "$m" == mkv_rewrap || "$m" == ff_rewrap_mkv ]] && oext=mkv
    out="${work}_${m}.${oext}"
    ok=false
    verified=false
    check_size=true
    say "  ${BLUE}[$i/$n]${NC} $(method_desc "$m")"

    case "$m" in
      untrunc)
        if ! ref=$(find_reference "$src" "$ext"); then
          say "    skipped: no healthy .$ext reference file nearby (use -u DIR)"
          continue
        fi
        say "    reference: $ref"
        register_temp "$out"; rm -f "$out"
        tm "$copy_to" untrunc -dst "$out" "$ref" "$src" >>"$rlog" 2>&1 && ok=true
        ;;
      mp4box)
        register_temp "$out"; rm -f "$out"
        tm "$copy_to" MP4Box -add "$src" -new "$out" >>"$rlog" 2>&1 && ok=true
        ;;
      mencoder_idx)
        register_temp "$out"; rm -f "$out"
        tm "$copy_to" mencoder -really-quiet -forceidx -oac copy -ovc copy "$src" -o "$out" >>"$rlog" 2>&1 && ok=true
        ;;
      mkvmerge|mkv_rewrap)
        register_temp "$out"; rm -f "$out"
        tm "$copy_to" mkvmerge -q -o "$out" "$src" >>"$rlog" 2>&1
        rc=$?
        (( rc <= 1 )) && ok=true   # 1 = finished with warnings
        ;;
      ff_remux)
        register_temp "$out"; rm -f "$out"
        ff "$copy_to" "${in_opts[@]}" -i "$src" -map 0 -c copy -ignore_unknown "${mux_opts[@]}" -f "$fmt" "$out" && ok=true
        ;;
      ff_remux_av)
        register_temp "$out"; rm -f "$out"
        ff "$copy_to" "${in_opts[@]}" -i "$src" -map 0:v:0 -map '0:a?' -c copy "${mux_opts[@]}" -f "$fmt" "$out" && ok=true
        ;;
      ff_rewrap_mkv)
        register_temp "$out"; rm -f "$out"
        ff "$copy_to" "${in_opts[@]}" -i "$src" -map 0 -c copy -ignore_unknown -f matroska "$out" && ok=true
        ;;
      reencode_audio)
        local -a aonly=(-c:a aac -b:a 160k)
        case "$fmt" in
          webm) aonly=(-c:a libopus -b:a 128k) ;;
          ogg) aonly=(-c:a libvorbis -q:a 5) ;;
          avi) aonly=(-c:a libmp3lame -b:a 192k) ;;
          mpeg|vob) aonly=(-c:a mp2 -b:a 192k) ;;
          asf) aonly=(-c:a wmav2 -b:a 192k) ;;
        esac
        register_temp "$out"; rm -f "$out"
        ffw "$enc_to" "${in_opts[@]}" -i "$src" -map 0:v:0 -map '0:a?' -c:v copy "${aonly[@]}" \
          -max_muxing_queue_size 4096 "${mux_opts[@]}" -f "$fmt" "$out" && ok=true
        ;;
      reencode)
        check_size=false
        local rext rfmt v a
        case "$ext" in
          mp4|m4v|mov|mkv|avi|ts|mts|m2ts|3gp|flv) rext="$ext" ;;
          webm) rext=webm ;;
          *) rext=mkv ;;
        esac
        rfmt=$(container_fmt "$rext")
        oext="$rext"
        out="${work}_reencode.${rext}"
        register_temp "$out"

        # vfr: never duplicate frames to fill timestamp gaps. AVI needs
        # constant frame rate, so it keeps the default there.
        local -a fps_opt=(-fps_mode vfr)
        [ "$rext" = avi ] && fps_opt=()
        local -a vprofiles=()
        if [ "$rext" = webm ]; then
          vprofiles=(vp9)
        else
          [ -n "$HW_ENCODER" ] && vprofiles+=(hw)
          vprofiles+=(x264)
        fi
        for v in "${vprofiles[@]}"; do
          local -a pre=() vopt=() aenc=()
          case "$v" in
            hw)
              if [ "$HW_ENCODER" = h264_vaapi ]; then
                pre=(-vaapi_device "$VAAPI_DEVICE")
                vopt=(-vf 'format=nv12,hwupload' -c:v h264_vaapi -qp 22)
              else
                vopt=(-c:v h264_nvenc -preset p5 -rc vbr -cq 22 -b:v 0)
              fi
              aenc=(-c:a aac -b:a 160k) ;;
            x264)
              vopt=(-c:v libx264 -preset fast -crf 20 -pix_fmt yuv420p)
              [ "$rext" = avi ] && vopt+=(-bf 0)   # AVI cannot carry B-frame timing
              aenc=(-c:a aac -b:a 160k) ;;
            vp9)  vopt=(-c:v libvpx-vp9 -crf 32 -b:v 0 -row-mt 1); aenc=(-c:a libopus -b:a 128k) ;;
          esac
          for a in copy enc; do
            local -a aopt=(-c:a copy)
            [ "$a" = enc ] && aopt=("${aenc[@]}")
            say "    encoder: $v, audio: $a (timeout ${enc_to}s)"
            rm -f "$out"
            # Each variant is verified here: copied audio may still be damaged,
            # in which case the next variant re-encodes the audio as well.
            if ffw "$enc_to" "${pre[@]}" "${in_opts[@]}" -i "$src" -map 0:v:0 -map '0:a?' \
                 "${vopt[@]}" "${fps_opt[@]}" "${aopt[@]}" -max_muxing_queue_size 4096 "${mux_opts[@]}" -f "$rfmt" "$out"; then
              if verify_candidate "$out" "$size" false; then
                ok=true; verified=true
                break 2
              fi
            else
              say "    encode failed: $(tail -1 "$rlog" 2>/dev/null)"
              # A failed HW encoder or a stalled encode would fail the same
              # way with re-encoded audio; a failed audio copy would not.
              { [ "$v" = hw ] || $FFW_STOPPED; } && break
            fi
          done
        done
        ;;
    esac

    if $ok && { $verified || verify_candidate "$out" "$size" "$check_size"; }; then
      REPAIR_OUT="$out"; REPAIR_EXT="$oext"; REPAIR_METHOD="$m"
      say "  ${GREEN}[SUCCESS]${NC} $m produced a clean file"
      return 0
    fi
    $ok || [ "$m" = reencode ] || say "    failed: $(tail -1 "$rlog" 2>/dev/null)"
    rm -f "$out"
  done
  return 1
}

# ── Per-file processing ─────────────────────────────────────────
# Returns 2 for skipped files so no progress line is printed for them.
process_file() {
  local file="$1" current="$2"
  local base="${file##*/}" ext=""
  [[ "$base" == *.* ]] && ext="${base##*.}"
  ext="${ext,,}"

  local out_file="$file"
  if [ -n "$OUTPUT_DIR" ]; then
    out_file="$OUTPUT_DIR/${file#"$SCAN_DIR"/}"
    mkdir -p "$(dirname "$out_file")"
  fi
  local out_dir; out_dir=$(dirname "$out_file")
  local work="$out_dir/.vrepair_${RUN_ID}_${BASHPID}"
  local rlog="$TMPDIR_WORK/repair_${BASHPID}.log"
  local err_out="$TMPDIR_WORK/err_${BASHPID}"

  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null || state_is_ok "$file"; then
    increment "$c_skipped"; increment "$c_processed"; return 2
  fi

  say "${BOLD}$file${NC}"

  if [ ! -f "$file" ]; then
    say "  ${YELLOW}[MISSING]${NC} skipped"
    increment "$c_notvideo"; increment "$c_processed"; return
  fi
  if ! is_video_file "$file" "$ext"; then
    say "  ${YELLOW}[NOT VIDEO]${NC} $(file -b --mime-type "$file" 2>/dev/null) - skipped"
    increment "$c_notvideo"; increment "$c_processed"; return
  fi

  local file_size dur_int=0 probe_failed=false
  file_size=$(stat -c%s "$file" 2>/dev/null || echo 0)
  probe_file "$file"
  local vcodec="${P_VC:-none}" acodec="${P_AC:-none}"
  [ -n "$P_DUR" ] && dur_int=$(calc "$P_DUR")
  : > "$err_out"

  if [ -z "$P_VC" ]; then
    probe_failed=true
    say "  ${RED}[PROBE FAIL]${NC} no readable video stream ($(( file_size / 1048576 )) MB)"
    ffprobe -v error "$file" 2>&1 | head -3 >> "$err_out"
    [ -s "$err_out" ] || echo "probe failed: no video stream" >> "$err_out"
  else
    say "  ${BLUE}[INFO]${NC} ${dur_int}s, video=$vcodec, audio=$acodec, $(( file_size / 1048576 )) MB"
    if $QUICK_SCAN; then
      say "  ${BLUE}[CHECK]${NC} reading container (quick)"
      quick_scan "$file" "$err_out"
    elif $FULL_DECODE; then
      say "  ${BLUE}[CHECK]${NC} full decode"
      sample_check "$file" "$err_out" "$dur_int"
    elif (( file_size < SMALL_FILE_MB * 1048576 )); then
      say "  ${BLUE}[CHECK]${NC} full decode (small file)"
      FULL_DECODE=true sample_check "$file" "$err_out" "$dur_int"
    else
      say "  ${BLUE}[CHECK]${NC} decoding sample points"
      sample_check "$file" "$err_out" "$dur_int"
    fi
  fi

  if [ ! -s "$err_out" ]; then
    say "  ${GREEN}[OK]${NC} clean"
    rm -f "$err_out"
    state_mark_ok "$file"
    increment "$c_ok"; increment "$c_processed"
    log_details "OK|$file|$dur_int|$vcodec|$acodec|"
    return
  fi

  local error_count damage l
  error_count=$(wc -l < "$err_out")
  damage=$(classify_damage "$err_out" "$probe_failed")
  say "  ${RED}[ERRORS]${NC} $error_count line(s), damage type: $damage"
  head -3 "$err_out" | while IFS= read -r l; do say "    > $l"; done
  diagnose_file "$file" "$ext" "$err_out" "$damage"
  rm -f "$err_out"
  say "  ${CYAN}[DIAGNOSIS]${NC} $DIAG_TEXT"
  if [ -n "$DIAG_PREF" ]; then
    local dm
    for dm in $DIAG_PREF; do
      if [[ "$dm" == reencode* ]]; then
        $REENCODE || say "    note: best method '$dm' needs -E (re-encoding is off)"
      else
        method_available "$dm" || say "    note: best method '$dm' needs a tool that is not installed"
      fi
    done
  fi

  if $DRY_RUN; then
    say "  ${MAGENTA}[DRY-RUN]${NC} would try: $(build_plan "$ext" "$damage" "$DIAG_PREF")"
    $DELETE_UNREPAIRABLE && say "  ${MAGENTA}[DRY-RUN]${NC} would be deleted if all methods fail"
    increment "$c_failed"; increment "$c_processed"
    log_details "DRY_FAIL|$file|$dur_int|$vcodec|$acodec|$damage"
    return
  fi

  if [ ! -w "$out_dir" ]; then
    say "  ${RED}[PERM DENIED]${NC} $out_dir is not writable - skipped"
    increment "$c_failed"; increment "$c_processed"
    log_details "FAIL_PERM|$file|$dur_int|$vcodec|$acodec|"
    return
  fi

  # Room for one candidate plus one intermediate, plus 512 MB headroom.
  local needed=$(( file_size * 2 + 512 * 1048576 ))
  if ! check_disk_space "$out_dir" "$needed"; then
    say "  ${RED}[DISK FULL]${NC} need $(( needed / 1048576 )) MB in $out_dir, $(free_mb "$out_dir") MB free - skipped"
    increment "$c_failed"; increment "$c_processed"
    log_details "FAIL_SPACE|$file|$dur_int|$vcodec|$acodec|"
    return
  fi

  say "  ${BLUE}[REPAIR]${NC} work files go to $out_dir ($(free_mb "$out_dir") MB free)"
  : > "$rlog"
  if ! attempt_repair "$file" "$work" "$rlog" "$ext" "$damage" "$dur_int" "$file_size" "$DIAG_PREF"; then
    say "  ${RED}[REPAIR FAILED]${NC} all methods exhausted"
    tail -3 "$rlog" 2>/dev/null | while IFS= read -r l; do say "    log: $l"; done
    rm -f "$rlog"
    increment "$c_processed"
    if $DELETE_UNREPAIRABLE && ! $REPAIR_TIMED_OUT; then
      if rm -f -- "$file"; then
        say "  ${RED}[DELETED]${NC} $file"
        increment "$c_deleted"
        log_details "DELETED|$file|$dur_int|$vcodec|$acodec|$damage"
        return
      fi
      say "  ${RED}[DELETE FAILED]${NC} could not remove file"
    elif $DELETE_UNREPAIRABLE; then
      say "  ${YELLOW}[KEPT]${NC} a method timed out or stalled - not deleted (raise -t/--stall and retry)"
    else
      say "  original untouched"
    fi
    increment "$c_failed"
    log_details "FAIL|$file|$dur_int|$vcodec|$acodec|$damage"
    return
  fi
  rm -f "$rlog"

  local final="$out_file"
  if [ -n "$ext" ] && [ "$REPAIR_EXT" != "$ext" ]; then
    final="${out_file%.*}.${REPAIR_EXT}"
    [ -e "$final" ] && final="${out_file%.*}.repaired.${REPAIR_EXT}"
  fi

  if [ -n "$OUTPUT_DIR" ]; then
    mv -f "$REPAIR_OUT" "$final"
  elif [ "$final" != "$file" ] || $CREATE_BACKUP; then
    local bak="${file}.bak_${TIMESTAMP}"
    if ! mv "$file" "$bak"; then
      say "  ${RED}[INSTALL FAILED]${NC} could not rename original"
      rm -f "$REPAIR_OUT"
      increment "$c_failed"; increment "$c_processed"; return
    fi
    if ! mv "$REPAIR_OUT" "$final"; then
      mv "$bak" "$file"
      say "  ${RED}[INSTALL FAILED]${NC} could not move repaired file - original restored"
      rm -f "$REPAIR_OUT"
      increment "$c_failed"; increment "$c_processed"; return
    fi
    say "  original kept as $(basename "$bak")"
  else
    mv -f "$REPAIR_OUT" "$final"
  fi

  say "  ${GREEN}[REPAIRED]${NC} via $REPAIR_METHOD -> $final"
  state_mark_ok "$final"
  increment "$c_repaired"; increment "$c_processed"
  local note="$REPAIR_METHOD"
  [ "$final" != "$file" ] && note+=" -> $final"
  log_details "REPAIRED|$file|$dur_int|$vcodec|$acodec|$note"
}

fmt_secs() {
  local s=$1
  if (( s >= 3600 )); then printf '%dh%02dm' $(( s / 3600 )) $(( s % 3600 / 60 ))
  else printf '%dm%02ds' $(( s / 60 )) $(( s % 60 )); fi
}

# n/total and ETA count only the files left after the pre-filter.
print_progress() {
  local ok rep fail skip nv del done_n elapsed eta="ETA calculating"
  ok=$(cat "$c_ok"); rep=$(cat "$c_repaired"); fail=$(cat "$c_failed")
  skip=$(cat "$c_skipped"); nv=$(cat "$c_notvideo"); del=$(cat "$c_deleted")
  done_n=$(( $(cat "$c_processed") - PRE_SKIPPED ))
  elapsed=$(( $(date +%s) - LOOP_START ))
  if (( done_n > 0 && elapsed > 0 )); then
    eta="ETA ~$(fmt_secs $(( elapsed * (TOTAL_FILES - done_n) / done_n )))"
  fi
  log_block "${MAGENTA}[PROGRESS]${NC} ${done_n}/${TOTAL_FILES} | $eta | clean $ok | repaired $rep | failed $fail | deleted $del | skipped $skip | not video $nv"
}

# ── File discovery ──────────────────────────────────────────────
PRUNE_DIRS=(.venv venv .env env node_modules __pycache__ .git .svn .hg
  .tox .mypy_cache .pytest_cache site-packages dist build egg-info
  .cache .npm .cargo target)

# Extra arguments replace the default -print0 action.
run_find() {
  cd "$SCAN_DIR" || exit 1
  local -a prune_expr=() expr=() exts=(mp4 avi mov mkv flv wmv m4v mpg mpeg 3gp webm mts m2ts vob divx ogv rm rmvb asf)
  local d e
  $INCLUDE_TS && exts+=(ts)
  for d in "${PRUNE_DIRS[@]}"; do prune_expr+=(-path "*/$d" -prune -o); done
  for e in "${exts[@]}"; do expr+=(-o -iname "*.$e"); done
  expr+=(-o ! -name '*.*')
  local -a action=(-print0)
  (( $# > 0 )) && action=("$@")
  find . "${prune_expr[@]}" -type f ! -name '.vrepair_*' \( "${expr[@]:1}" \) "${action[@]}"
}

# One pass instead of a worker per file: drops files recorded as OK in the
# state file (same size and mtime) or as repaired in the -r log, writes the
# rest NUL-separated to $1 and prints the number dropped. Needs gawk for
# NUL-separated records; without it nothing is dropped here and process_file
# still skips those files one by one.
build_file_list() {
  local list="$1"
  if command -v gawk >/dev/null; then
    run_find -printf '%s\t%T@\t%p\0' | LC_ALL=C gawk -v dir="$SCAN_DIR" -v list="$list" \
      -v state="$STATE_SORTED" -v fixed="$already_fixed_list" '
      BEGIN {
        RS = "\n"
        while ((getline l < state) > 0) ok[l] = 1
        while ((getline l < fixed) > 0) skip[l] = 1
        RS = "\0"; ORS = "\0"; n = 0
      }
      {
        t1 = index($0, "\t"); size = substr($0, 1, t1 - 1); rest = substr($0, t1 + 1)
        t2 = index(rest, "\t"); mtime = int(substr(rest, 1, t2 - 1))
        path = dir "/" substr(rest, t2 + 3)
        if ((path in skip) || ((path "|" size "|" mtime) in ok)) { n++; next }
        print path > list
      }
      END { close(list); print n > "/dev/stderr" }' 2>&1 >/dev/null
  else
    run_find | while IFS= read -r -d '' f; do printf '%s\0' "$SCAN_DIR/${f#./}"; done > "$list"
    echo 0
  fi
}

# ── Banner ──────────────────────────────────────────────────────
{
  echo -e "${BOLD}=== Video Repair v15 - $(date) ===${NC}"
  case "$STORAGE_TYPE" in
    1) echo -e "${YELLOW}[HDD]${NC} spinning disk - $MAX_WORKERS workers" ;;
    0) echo -e "${GREEN}[SSD]${NC} solid state - $MAX_WORKERS workers" ;;
    *) echo -e "${YELLOW}[STORAGE]${NC} type unknown - $MAX_WORKERS workers (set -j to change)" ;;
  esac
  [ -n "$HW_ACCEL_RESOLVED" ] && echo -e "${GREEN}[HW DECODE]${NC} $HW_ACCEL_RESOLVED"
  if $REENCODE; then
    echo -e "${GREEN}[RE-ENCODE]${NC} allowed as last resort (-E)"
    [ -n "$HW_ENCODER" ] && echo -e "${GREEN}[HW ENCODE]${NC} $HW_ENCODER (libx264 fallback)"
  else
    echo -e "${YELLOW}[RE-ENCODE]${NC} off - lossless methods only (-E enables it)"
  fi
  $DRY_RUN && echo -e "${MAGENTA}[DRY-RUN]${NC} nothing will be changed"
  $FULL_DECODE && echo -e "${MAGENTA}[FULL DECODE]${NC}"
  $QUICK_SCAN && echo -e "${MAGENTA}[QUICK SCAN]${NC} container read only"
  $STRICT_MODE && echo -e "${MAGENTA}[STRICT]${NC} concealment errors count as damage"
  $LOW_PRIORITY && echo -e "${GREEN}[NICE]${NC} low CPU and disk priority"
  if $CREATE_BACKUP; then echo -e "${GREEN}[BACKUP]${NC} originals kept as .bak_${TIMESTAMP}"
  else echo -e "${YELLOW}[BACKUP]${NC} off for same-format repairs (-B)"; fi
  $ENABLE_CHECKSUM && echo -e "${GREEN}[CHECKSUM]${NC} $CHECKSUM_FILE"
  if $DELETE_UNREPAIRABLE; then
    if $REENCODE; then echo -e "${RED}[DELETE]${NC} unrepairable files will be deleted"
    else echo -e "${RED}[DELETE]${NC} unrepairable files will be deleted - without -E also files a re-encode might repair"; fi
  fi
  echo -e "${BLUE}Repair tools:${NC}"
  for t in mkvmerge untrunc MP4Box mencoder; do
    v="HAVE_$(echo "$t" | tr '[:lower:]' '[:upper:]')"
    if ${!v}; then echo -e "  ${GREEN}OK${NC}      $t"; else echo -e "  ${YELLOW}missing${NC} $t"; fi
  done
  echo -e "${BLUE}Directory : $SCAN_DIR${NC}"
  [ -n "$OUTPUT_DIR" ] && echo -e "${BLUE}Output    : $OUTPUT_DIR${NC}"
  echo -e "${BLUE}Free space: $(free_mb "${OUTPUT_DIR:-$SCAN_DIR}") MB (work files are written there, not to /tmp)${NC}"
  if $LOG_ENABLED; then echo -e "${BLUE}Log       : $log_file${NC}"
  else echo -e "${BLUE}Log       : off (-l writes one log file)${NC}"; fi
  echo -e "${BLUE}Scanning for video files...${NC}"
} | log_tee

# ── Verify mode: checksum-only bit-rot scan ─────────────────────
if $VERIFY_MODE; then
  echo -e "${BOLD}=== Checksum Verify Mode (bit-rot scan) ===${NC}" | log_tee
  if [ ! -s "$CHECKSUM_FILE" ]; then
    echo -e "${RED}[FATAL]${NC} No checksum manifest at $CHECKSUM_FILE - run once with -k first." | log_tee
    exit 1
  fi
  v_ok=0; v_bad=0; v_missing=0
  while IFS= read -r -d '' rel_file; do
    abs_file=$(realpath "$SCAN_DIR/$rel_file" 2>/dev/null)
    [ -z "$abs_file" ] && continue
    recorded=$(awk -F'  ' -v f="$abs_file" '$2==f {h=$1} END {if (h) print h}' "$CHECKSUM_FILE")
    if [ -z "$recorded" ]; then
      echo -e "${YELLOW}[NO RECORD]${NC} $abs_file" | log_tee
      v_missing=$((v_missing + 1))
      continue
    fi
    echo -e "${BLUE}[HASHING]${NC} $abs_file"
    current_hash=$(sha256sum "$abs_file" 2>/dev/null | cut -d' ' -f1)
    if [ "$current_hash" = "$recorded" ]; then
      v_ok=$((v_ok + 1))
    else
      echo -e "${RED}[BIT ROT DETECTED]${NC} $abs_file" | log_tee
      grep -vF "$abs_file|" "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null
      mv "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null
      v_bad=$((v_bad + 1))
    fi
  done < <(run_find)
  echo -e "${BOLD}Verify complete.${NC} OK: ${GREEN}$v_ok${NC}  Corrupted: ${RED}$v_bad${NC}  No record: ${YELLOW}$v_missing${NC}" | log_tee
  (( v_bad > 0 )) && exit 1 || exit 0
fi

# ── Normal processing ───────────────────────────────────────────
# Workers get stdin from /dev/null: otherwise ffmpeg reads the file list
# from the pipe and silently swallows file names.
# SCAN_DIR is a physical path and find does not follow symlinks, so the
# paths in the list are already canonical.
file_list="$TMPDIR_WORK/files"
: > "$file_list"
PRE_SKIPPED=$(build_file_list "$file_list")
[[ "$PRE_SKIPPED" =~ ^[0-9]+$ ]] || PRE_SKIPPED=0
TOTAL_FILES=$(tr -cd '\0' < "$file_list" | wc -c)
echo "$PRE_SKIPPED" > "$c_skipped"
echo "$PRE_SKIPPED" > "$c_processed"
echo -e "${BLUE}Files     : $TOTAL_FILES to check, $PRE_SKIPPED already OK/repaired - skipped${NC}" | log_tee
LOOP_START=$(date +%s)

while IFS= read -r -d '' abs_file; do
  read -r -u 3
  (
    n=$( ( flock -x 9; c=$(( $(cat "$current_counter") + 1 )); echo "$c" > "$current_counter"; echo "$c" ) 9>"${current_counter}.lock" )
    process_file "$abs_file" "$n"
    [ $? -ne 2 ] && print_progress
    echo >&3
  ) < /dev/null &
done < "$file_list"

wait

# ── Summary ─────────────────────────────────────────────────────
ok=$(cat "$c_ok")
repaired=$(cat "$c_repaired")
failed=$(cat "$c_failed")
skipped=$(cat "$c_skipped")
notvideo=$(cat "$c_notvideo")
deleted=$(cat "$c_deleted")
total_processed=$(cat "$c_processed")
elapsed=$(( $(date +%s) - START_EPOCH ))
elapsed_fmt=$(printf '%dh %dm %ds' $((elapsed / 3600)) $((elapsed % 3600 / 60)) $((elapsed % 60)))
checked=$(( ok + repaired + failed ))
rate_str="N/A"
(( elapsed > 0 && checked > 0 )) && rate_str="$(( checked * 3600 / elapsed )) files/hour"

{
  echo -e "\n${BOLD}=== Done - $(date) ===${NC}"
  echo -e "${BLUE}Elapsed   : $elapsed_fmt ($rate_str)${NC}"
  echo -e "${BLUE}Processed : $total_processed${NC}"
  echo -e "${GREEN}Clean     : $ok${NC}"
  echo -e "${GREEN}Repaired  : $repaired${NC}"
  echo -e "${RED}Failed    : $failed${NC}"
  $DELETE_UNREPAIRABLE && echo -e "${RED}Deleted   : $deleted${NC}"
  echo -e "${YELLOW}Skipped   : $skipped${NC}"
  echo -e "${YELLOW}Not video : $notvideo${NC}"
} | log_tee
$LOG_ENABLED && echo -e "${BLUE}Log       : $log_file${NC}"

# ── HTML report ─────────────────────────────────────────────────
html_esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'; }

if $GENERATE_HTML; then
  cat > "$html_report" <<EOF
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><title>Video Repair Report $TIMESTAMP</title>
<style>
body { font-family: monospace; padding: 20px; }
table { border-collapse: collapse; width: 100%; }
th, td { border: 1px solid #ddd; padding: 8px; text-align: left; }
th { background: #4CAF50; color: white; }
tr.ok { background: #d4edda; }
tr.repaired { background: #fff3cd; }
tr.failed { background: #f8d7da; }
tr.skip { background: #e2e3e5; }
</style>
</head>
<body>
<h1>Video Repair Report - $TIMESTAMP</h1>
<p>Elapsed: $elapsed_fmt, Total processed: $total_processed</p>
<p>Clean: $ok | Repaired: $repaired | Failed: $failed | Deleted: $deleted | Skipped: $skipped | Not video: $notvideo</p>
<table>
<tr><th>Status</th><th>File</th><th>Duration (s)</th><th>VCodec</th><th>ACodec</th><th>Method / note</th></tr>
EOF
  while IFS='|' read -r status file dur vcodec acodec extra; do
    [[ "$status" == \#* ]] && continue
    case "$status" in
      OK) cls="ok" ;;
      REPAIRED) cls="repaired" ;;
      FAIL*|DRY_FAIL|DELETED) cls="failed" ;;
      *) cls="skip" ;;
    esac
    printf '<tr class="%s"><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n' \
      "$cls" "$status" "$(printf '%s' "$file" | html_esc)" "$dur" \
      "$(printf '%s' "$vcodec" | html_esc)" "$(printf '%s' "$acodec" | html_esc)" \
      "$(printf '%s' "$extra" | html_esc)" >> "$html_report"
  done < "$details_log"
  echo "</table></body></html>" >> "$html_report"
  echo -e "${BLUE}HTML report: $html_report${NC}"
fi

(( failed > 0 )) && exit 1 || exit 0
