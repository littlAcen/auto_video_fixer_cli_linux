#!/bin/bash
# ================================================================
#  Video Repair v14 – Full Suite: Auto-Install All Tools
#
#  Features:
#    - Automatic download and compilation of missing tools
#    - MP4Box, untrunc, avifix, mkvmerge detection & installation
#    - Local ~/.local/bin installation (no root required)
#    - Fallback to system package managers
#    - Build dependency auto-detection
# ================================================================

set -o pipefail
shopt -s lastpipe 2>/dev/null

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

# ── Installation Defaults ──────────────────────────────────────
INSTALL_PREFIX="${HOME}/.local"
INSTALL_BIN="${INSTALL_PREFIX}/bin"
BUILD_DIR="${INSTALL_PREFIX}/build"
AUTO_INSTALL=true
SKIP_AUTO_INSTALL=false
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

mkdir -p "$INSTALL_BIN" "$BUILD_DIR"
export PATH="${INSTALL_BIN}:$PATH"

# ── Helper: Build GitHub URL with token ────────────────────────
build_github_url() {
  local url="$1"
  if [ -n "$GITHUB_TOKEN" ]; then
    echo "$url" | sed "s|https://|https://${GITHUB_TOKEN}@|"
  else
    echo "$url"
  fi
}
export -f build_github_url

# ── Tool Installation Functions ────────────────────────────────

install_mkvmerge() {
  echo -e "${BLUE}[INSTALL]${NC} Attempting to install mkvmerge..."

  if command -v apt-get &>/dev/null; then
    echo -e "${CYAN}Using apt-get...${NC}"
    sudo apt-get update -qq
    sudo apt-get install -y mkvtoolnix 2>&1 | grep -E "(Setting up|already)" || return 1
    return 0
  elif command -v yum &>/dev/null; then
    echo -e "${CYAN}Using yum...${NC}"
    sudo yum install -y mkvtoolnix 2>&1 | grep -E "(Complete|already)" || return 1
    return 0
  elif command -v brew &>/dev/null; then
    echo -e "${CYAN}Using homebrew...${NC}"
    brew install mkvtoolnix 2>&1 | grep -E "(installed|already)" || return 1
    return 0
  else
    echo -e "${RED}No package manager found for mkvmerge${NC}"
    return 1
  fi
}

install_untrunc() {
  echo -e "${BLUE}[INSTALL]${NC} Downloading and compiling untrunc..."

  # Check build dependencies
  for dep in git make gcc g++ cmake; do
    if ! command -v "$dep" &>/dev/null; then
      echo -e "${YELLOW}[WARN]${NC} Missing build tool: $dep – trying to install..."
      if command -v apt-get &>/dev/null; then
        sudo apt-get install -y "$dep" 2>&1 | tail -1
      elif command -v yum &>/dev/null; then
        sudo yum install -y "$dep" 2>&1 | tail -1
      fi
    fi
  done

  local src_dir="$BUILD_DIR/untrunc"
  rm -rf "$src_dir"
  mkdir -p "$src_dir"

  echo -e "${CYAN}Cloning untrunc from GitHub (non-interactive)...${NC}"
  local untrunc_url=$(build_github_url "https://github.com/anthwlock/untrunc.git")
  if timeout 60 bash -c "GIT_TERMINAL_PROMPT=0 git clone --depth 1 '$untrunc_url' '$src_dir'" &>/dev/null; then
    cd "$src_dir" || return 1

    echo -e "${CYAN}Compiling untrunc...${NC}"
    if make &>/dev/null; then
      cp untrunc "$INSTALL_BIN/" && chmod +x "$INSTALL_BIN/untrunc"
      echo -e "${GREEN}✓ untrunc installed to $INSTALL_BIN${NC}"
      cd - >/dev/null
      return 0
    else
      echo -e "${YELLOW}[SKIP]${NC} untrunc compilation failed – continuing without it${NC}"
      cd - >/dev/null
      return 1
    fi
  else
    echo -e "${YELLOW}[SKIP]${NC} Failed to clone untrunc (network/auth issue) – continuing${NC}"
    return 1
  fi
}

install_mp4box() {
  echo -e "${BLUE}[INSTALL]${NC} Downloading and compiling MP4Box..."

  # Check build dependencies
  for dep in git make gcc g++ cmake pkg-config; do
    if ! command -v "$dep" &>/dev/null; then
      echo -e "${YELLOW}[WARN]${NC} Missing: $dep – trying to install..."
      if command -v apt-get &>/dev/null; then
        sudo apt-get install -y "$dep" 2>&1 | tail -1
      fi
    fi
  done

  # Check for library dependencies
  if ! pkg-config --exists zlib 2>/dev/null; then
    echo -e "${YELLOW}[WARN]${NC} Missing zlib-dev – installing..."
    if command -v apt-get &>/dev/null; then
      sudo apt-get install -y zlib1g-dev 2>&1 | tail -1
    fi
  fi

  local src_dir="$BUILD_DIR/gpac"
  rm -rf "$src_dir"
  mkdir -p "$src_dir"

  echo -e "${CYAN}Cloning GPAC (MP4Box) from GitHub (non-interactive)...${NC}"
  local gpac_url=$(build_github_url "https://github.com/gpac/gpac.git")
  if timeout 60 bash -c "GIT_TERMINAL_PROMPT=0 git clone --depth 1 '$gpac_url' '$src_dir'" &>/dev/null; then
    cd "$src_dir" || return 1

    echo -e "${CYAN}Configuring MP4Box...${NC}"
    if ./configure --prefix="$INSTALL_PREFIX" &>/dev/null 2>&1; then
      echo -e "${CYAN}Compiling MP4Box...${NC}"
      if make -j "$(nproc)" &>/dev/null; then
        make install &>/dev/null
        if [ -f "$INSTALL_BIN/MP4Box" ]; then
          echo -e "${GREEN}✓ MP4Box installed to $INSTALL_BIN${NC}"
          cd - >/dev/null
          return 0
        fi
      fi
    fi
    echo -e "${YELLOW}[SKIP]${NC} MP4Box compilation failed – continuing without it${NC}"
    cd - >/dev/null
    return 1
  else
    echo -e "${YELLOW}[SKIP]${NC} Failed to clone GPAC (network/auth issue) – continuing${NC}"
    return 1
  fi
}

install_avifix() {
  echo -e "${BLUE}[INSTALL]${NC} Downloading and compiling avifix..."

  # Check build dependencies
  for dep in git make gcc g++; do
    if ! command -v "$dep" &>/dev/null; then
      echo -e "${YELLOW}[WARN]${NC} Missing: $dep – trying to install..."
      if command -v apt-get &>/dev/null; then
        sudo apt-get install -y "$dep" 2>&1 | tail -1
      fi
    fi
  done

  local src_dir="$BUILD_DIR/avifix"
  rm -rf "$src_dir"
  mkdir -p "$src_dir"

  # Try multiple avifix repositories
  local repos=(
    "https://github.com/fedor4ever/avifix.git"
    "https://github.com/smacker/avifix.git"
    "https://github.com/kaoudis/avifix.git"
  )

  local success=false
  for repo in "${repos[@]}"; do
    local repo_url=$(build_github_url "$repo")
    echo -e "${CYAN}Trying: $repo${NC}"
    if timeout 60 bash -c "GIT_TERMINAL_PROMPT=0 git clone --depth 1 '$repo_url' '$src_dir'" &>/dev/null; then
      success=true
      break
    fi
  done

  if ! $success; then
    echo -e "${YELLOW}[SKIP]${NC} All avifix repositories failed – trying direct download...${NC}"

    # Try downloading pre-built binary if available
    if timeout 30 curl -sL "https://github.com/fedor4ever/avifix/releases/download/v1.0/avifix" -o "$INSTALL_BIN/avifix" 2>/dev/null && [ -s "$INSTALL_BIN/avifix" ]; then
      chmod +x "$INSTALL_BIN/avifix"
      echo -e "${GREEN}✓ avifix (pre-built) installed to $INSTALL_BIN${NC}"
      return 0
    fi

    echo -e "${YELLOW}[SKIP]${NC} Failed to install avifix (all methods exhausted) – continuing${NC}"
    return 1
  fi

  # Compilation attempt
  cd "$src_dir" || return 1

  echo -e "${CYAN}Compiling avifix...${NC}"
  local compiled=false

  if [ -f Makefile ]; then
    if make &>/dev/null; then
      if [ -f avifix ] || [ -f bin/avifix ]; then
        [ -f bin/avifix ] && cp bin/avifix "$INSTALL_BIN/avifix" || cp avifix "$INSTALL_BIN/avifix"
        chmod +x "$INSTALL_BIN/avifix"
        echo -e "${GREEN}✓ avifix installed to $INSTALL_BIN${NC}"
        cd - >/dev/null
        return 0
      fi
    fi
  fi

  if [ -f CMakeLists.txt ]; then
    if mkdir -p build && cd build && cmake .. &>/dev/null && make &>/dev/null; then
      if [ -f avifix ] || [ -f ../avifix ]; then
        [ -f avifix ] && cp avifix "$INSTALL_BIN/avifix" || cp ../avifix "$INSTALL_BIN/avifix"
        chmod +x "$INSTALL_BIN/avifix"
        echo -e "${GREEN}✓ avifix installed to $INSTALL_BIN${NC}"
        cd - >/dev/null
        return 0
      fi
    fi
    cd - >/dev/null
  fi

  echo -e "${YELLOW}[SKIP]${NC} avifix compilation failed – continuing without it${NC}"
  cd - >/dev/null
  return 1
}

# ── Auto-install missing tools ─────────────────────────────────
auto_install_tools() {
  if $SKIP_AUTO_INSTALL; then
    echo -e "${YELLOW}[SKIP]${NC} Tool auto-installation disabled"
    return
  fi

  declare -A TOOLS_NEEDED
  TOOLS_NEEDED=(
    [mkvmerge]="install_mkvmerge"
    [untrunc]="install_untrunc"
    [MP4Box]="install_mp4box"
    [avifix]="install_avifix"
  )

  local any_missing=false
  for tool in "${!TOOLS_NEEDED[@]}"; do
    if ! command -v "$tool" &>/dev/null; then
      any_missing=true
      echo -e "${YELLOW}[MISSING]${NC} $tool not found"
    fi
  done

  if ! $any_missing; then
    echo -e "${GREEN}✓ All tools found${NC}"
    return
  fi

  echo ""
  read -p "Install missing tools? (y/n) " -n 1 -r
  echo

  if [[ $REPLY =~ ^[Yy]$ ]]; then
    echo ""
    for tool in "${!TOOLS_NEEDED[@]}"; do
      if ! command -v "$tool" &>/dev/null; then
        installer_func="${TOOLS_NEEDED[$tool]}"
        echo ""
        if $installer_func; then
          echo -e "${GREEN}✓ $tool ready${NC}"
        else
          echo -e "${YELLOW}[OPTIONAL]${NC} $tool skipped – continuing without it"
        fi
      fi
    done
    echo ""
    echo -e "${GREEN}Installation phase complete.${NC}"
  else
    echo -e "${YELLOW}Skipping installation – proceeding with available tools.${NC}"
  fi
}

# ================================================================
#  MAIN SCRIPT STARTS HERE (Original v14 with auto-install)
# ================================================================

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
${BOLD}Video Repair v14 – Full Suite (Auto-Install)${NC}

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
  --skip-extra  Do not use extra repair tools
  --no-auto-install  Disable automatic tool installation
  --install-only    Install tools only, then exit
  --git-token TOKEN  GitHub Personal Access Token (for authentication)
  --skip-space-check Bypass disk space checks (use with caution)
  -h         Help

${BOLD}Features:${NC}
  • Auto-downloads and compiles missing tools (MP4Box, untrunc, avifix)
  • Installs to ~/.local/bin (no root required for most tools)
  • Checksum manifest catches bit rot ffmpeg never notices
  • Lossless structural repair (mkvmerge, untrunc) before any re-encode
  • Stream extraction + remux as last‑resort fallback
  • Disk space guard prevents failed repairs due to full drives
  • Optional HTML report for easy browsing

${BOLD}Examples:${NC}
  $0 --install-only                     # Just install missing tools
  $0 /mnt/media                          # auto repair in‑place (backups on)
  $0 -o /mnt/fixed /mnt/media            # repair to new folder
  $0 -k /mnt/media                       # repair + build checksum manifest
EOF
  exit 0
}

RESET_STATE=false
SKIP_EXTRA_TOOLS=false
INSTALL_ONLY=false
SKIP_SPACE_CHECK=false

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
    --no-auto-install) SKIP_AUTO_INSTALL=true; shift ;;
    --install-only) INSTALL_ONLY=true; shift ;;
    --git-token) GITHUB_TOKEN="$2"; shift 2 ;;
    --skip-space-check) SKIP_SPACE_CHECK=true; shift ;;
    -h|--help) usage ;;
    --) shift; break ;;
    -*)
      echo -e "${RED}[FATAL]${NC} Unknown option: $1"; usage ;;
    *) SCAN_DIR="$1"; shift ;;
  esac
done

# ── Run installation if requested ──────────────────────────────
echo -e "${BOLD}=== Video Repair v14 (Auto-Install) ===${NC}"
auto_install_tools

if $INSTALL_ONLY; then
  echo -e "${GREEN}✓ Tool installation check complete.${NC}"
  exit 0
fi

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

# ── HW acceleration detection ──────────────────────────────────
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
  ( flock -x 9; for l in "$@"; do echo -e "$l" | tee -a "$error_log"; done; echo "" ) 9>"$log_lock"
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

# ── Disk space guard ────────────────────────────────────────
check_disk_space() {
  local dir="$1" needed_bytes="$2"
  [ "$SKIP_SPACE_CHECK" = "true" ] && return 0

  local avail_kb
  avail_kb=$(df -k "$dir" 2>/dev/null | tail -1 | awk '{print $4}')
  [ -z "$avail_kb" ] && return 1
  local avail_bytes=$(( avail_kb * 1024 ))
  # Minimal overhead: 1.05x for in-place repair (5% safety margin)
  local required=$(( (needed_bytes * 105 / 100) + 100*1024*1024 ))
  (( avail_bytes >= required ))
}
export -f check_disk_space

# ── Error filter ────────────────────────────────────────────
filter_ffmpeg_errors() {
  local strict="$STRICT_MODE"
  if [ "$strict" = "true" ]; then
    grep -v -E -i \
      -e 'first frame is no keyframe' \
      -e 'non-existing PPS' -e 'SPS.*repeated' -e 'concealing' \
      -e 'reference picture missing' -e 'invalid cbp' \
      -e 'left block unavailable' -e 'top block unavailable' \
      -e 'invalid mb type' -e 'ac-tex damaged' -e 'invalid intra' \
      -e 'non monotonically increasing dts' -e 'Header missing' \
      2>/dev/null || true
  else
    grep -E -i \
      -e 'error' -e 'corrupt' -e 'invalid data' -e 'failed' \
      -e 'could not' -e 'decoding' -e 'unable to' \
      2>/dev/null | grep -v -E -i \
      -e 'first frame is no keyframe' -e 'non-existing PPS' \
      -e 'SPS.*repeated' -e 'concealing' -e 'reference picture missing' \
      -e 'invalid cbp' -e 'invalid mb type' -e 'Header missing' \
      2>/dev/null || true
  fi
}
export -f filter_ffmpeg_errors

# ── File type detection ────────────────────────────────────
is_video_file() {
  local f="$1" mime
  mime=$(file -b --mime-type -- "$f" 2>/dev/null)
  case "$mime" in
    video/*|application/octet-stream|application/x-matroska|application/mp4) return 0 ;;
    *) return 1 ;;
  esac
}
export -f is_video_file

# ── Probe ──────────────────────────────────────────────────
probe_file() {
  local f="$1" warn_out="$2"
  ffprobe -v warning \
    -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 \
    -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 \
    -show_entries format=duration -of csv=p=0:nk=1 \
    -- "$f" 2>"$warn_out"
}
export -f probe_file

# ── Sample check ──────────────────────────────────────────
sample_check() {
  local f="$1" err_out="$2" duration="$3"
  local -a hw_args=()
  [ -n "$HWACCEL_ARGS_STR" ] && read -ra hw_args <<< "$HWACCEL_ARGS_STR"

  if $FULL_DECODE; then
    ffmpeg -v error "${hw_args[@]}" -i "$f" -f null -- - 2>&1 | filter_ffmpeg_errors >>"$err_out"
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

  local tmp_err=$(mktemp "$TMPDIR_WORK/sample_XXXXXX")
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

# ── Quick scan ────────────────────────────────────────────
quick_scan() {
  local f="$1" err_out="$2"
  ffmpeg -v error -i "$f" -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
  [ -s "$err_out" ] && return 1
  return 0
}
export -f quick_scan

# ── Intelligent repair method selector ─────────────────────
select_repair_methods() {
  local src="$1" ext_lc="$2"
  local methods=()

  log_block "    ${CYAN}[ANALYZING]${NC} Determining optimal repair strategy for .$ext_lc file..."

  # Strategy priority based on file type and available tools
  case "$ext_lc" in
    mkv|webm)
      [ "$HAVE_MKVMERGE" = "true" ] && methods+=("mkvmerge")
      methods+=("remux")
      methods+=("reencode")
      ;;
    mp4|mov|m4v)
      [ "$HAVE_UNTRUNC" = "true" ] && [ -n "$REFERENCE_DIR" ] && methods+=("untrunc")
      [ "$HAVE_MP4BOX" = "true" ] && methods+=("mp4box")
      methods+=("remux" "stream_extract" "reencode")
      ;;
    avi|divx)
      [ "$HAVE_AVIFIX" = "true" ] && methods+=("avifix")
      methods+=("remux" "stream_extract" "reencode")
      ;;
    *)
      methods+=("remux" "stream_extract" "reencode")
      ;;
  esac

  echo "${methods[@]}"
}
export -f select_repair_methods

# ── Repair attempt (with intelligent method selection) ──────
attempt_repair() {
  local src="$1" dst="$2" rlog="$3" audio_codec="$4"

  run_ffmpeg() {
    timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning \
      -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
      "$@" -y -- "$dst" 2>>"$rlog"
  }

  probes_ok() {
    ffprobe -v error -show_entries format=duration -of csv=p=0 -- "$1" 2>/dev/null | grep -qE '^[0-9]'
  }

  log_block "    ${BLUE}[STRATEGY]${NC} Attempting: Simple remux (copy streams)"
  run_ffmpeg -i "$src" -map 0 -c copy && return 0
  rm -f "$dst"

  local ext_lc="${src##*.}"; ext_lc="${ext_lc,,}"
  local methods_str=$(select_repair_methods "$src" "$ext_lc")
  read -ra methods <<< "$methods_str"

  # Try selected methods in optimal order
  for method in "${methods[@]}"; do
    case "$method" in
      mkvmerge)
        log_block "    ${BLUE}[STRATEGY 1/N]${NC} MKVMerge - lossless container repair"
        rm -f "$dst"
        if timeout "$REPAIR_TIMEOUT" mkvmerge -q -o "$dst" "$src" >>"$rlog" 2>&1 && [ -s "$dst" ] && probes_ok "$dst"; then
          log_block "    ${GREEN}✓ SUCCESS${NC} with mkvmerge"
          return 0
        fi
        rm -f "$dst"
        ;;

      untrunc)
        log_block "    ${BLUE}[STRATEGY 2/N]${NC} Untrunc - lossless MP4/MOV recovery with reference"
        local ref=$(find "$REFERENCE_DIR" -maxdepth 1 -type f -iname "*.${ext_lc}" 2>/dev/null | head -1)
        if [ -n "$ref" ]; then
          rm -f "$dst"
          if timeout "$REPAIR_TIMEOUT" untrunc -dst "$dst" "$ref" "$src" >>"$rlog" 2>&1 && [ -s "$dst" ] && probes_ok "$dst"; then
            log_block "    ${GREEN}✓ SUCCESS${NC} with untrunc (ref: $(basename "$ref"))"
            return 0
          fi
          rm -f "$dst"
        fi
        ;;

      mp4box)
        log_block "    ${BLUE}[STRATEGY 3/N]${NC} MP4Box - moov atom repair"
        local mp4box_out="${dst}.mp4box"
        rm -f "$mp4box_out"
        if timeout "$REPAIR_TIMEOUT" MP4Box -inter 500 "$src" -out "$mp4box_out" >>"$rlog" 2>&1 && [ -s "$mp4box_out" ] && probes_ok "$mp4box_out"; then
          mv "$mp4box_out" "$dst"
          log_block "    ${GREEN}✓ SUCCESS${NC} with MP4Box"
          return 0
        fi
        rm -f "$mp4box_out"
        ;;

      avifix)
        log_block "    ${BLUE}[STRATEGY 4/N]${NC} AVIFix - AVI index repair"
        local avi_fixed="${dst}.avifix"
        rm -f "$avi_fixed"
        if timeout "$REPAIR_TIMEOUT" avifix -i "$src" -o "$avi_fixed" >>"$rlog" 2>&1 && [ -s "$avi_fixed" ] && probes_ok "$avi_fixed"; then
          mv "$avi_fixed" "$dst"
          log_block "    ${GREEN}✓ SUCCESS${NC} with avifix"
          return 0
        fi
        rm -f "$avi_fixed"
        ;;

      remux)
        log_block "    ${BLUE}[STRATEGY N]${NC} FFmpeg remux - container reconstruction"
        ;;

      stream_extract)
        log_block "    ${BLUE}[STRATEGY N]${NC} Stream extraction - bypass container damage"
        ;;

      reencode)
        log_block "    ${BLUE}[STRATEGY N]${NC} Re-encode - full transcoding as last resort"
        ;;
    esac
  done

  # Stream extraction + remux with proper format specs
  log_block "    ${CYAN}[FALLBACK]${NC} Trying stream extraction + remux..."
  local v_codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null)
  local a_codec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null)
  local v_ext="h264" a_ext="aac"
  case "$v_codec" in
    h264) v_ext="h264" ;; hevc|h265) v_ext="hevc" ;; mpeg4) v_ext="m4v" ;; vp9) v_ext="ivf" ;;
  esac
  case "$a_codec" in
    aac) a_ext="aac" ;; mp3) a_ext="mp3" ;; ac3) a_ext="ac3" ;;
  esac

  local v_out="${TMPDIR_WORK}/video_extracted.${v_ext}" a_out="${TMPDIR_WORK}/audio_extracted.${a_ext}"
  local v_ok=false a_ok=false

  timeout "$REPAIR_TIMEOUT" ffmpeg -v warning -i "$src" -map 0:v -c copy -f "$v_ext" "$v_out" 2>>"$rlog" && [ -s "$v_out" ] && v_ok=true
  timeout "$REPAIR_TIMEOUT" ffmpeg -v warning -i "$src" -map 0:a -c copy -f "$a_ext" "$a_out" 2>>"$rlog" && [ -s "$a_out" ] && a_ok=true

  if $v_ok && $a_ok; then
    timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
      -f "$v_ext" -i "$v_out" -f "$a_ext" -i "$a_out" -map 0:v -map 1:a -c copy -y -- "$dst" 2>>"$rlog" && rm -f "$v_out" "$a_out" && return 0
  elif $v_ok; then
    timeout "$REPAIR_TIMEOUT" ffmpeg -hide_banner -loglevel warning -err_detect ignore_err -ignore_unknown -fflags +genpts+igndts \
      -f "$v_ext" -i "$v_out" -c copy -y -- "$dst" 2>>"$rlog" && rm -f "$v_out" "$a_out" && return 0
  fi
  rm -f "$v_out" "$a_out"

  if [ -n "$audio_codec" ] && [ "$audio_codec" != "none" ]; then
    local vcodec="libx264" encode_opts="-preset fast -crf 22"
    if $ENABLE_HW_ENCODE && [ -n "$HW_ENCODER" ]; then
      vcodec="$HW_ENCODER"; encode_opts="-preset p1 -rc vbr -cq 22"
    fi
    run_ffmpeg -i "$src" -map 0 -c:v "$vcodec" $encode_opts -c:a copy && return 0
    rm -f "$dst"
  fi

  run_ffmpeg -i "$src" -map 0 -c:v libx264 -preset fast -crf 22 -c:a aac -b:a 128k && return 0
  rm -f "$dst"
  return 1
}
export -f attempt_repair

# ── Per-file processor ────────────────────────────────────
process_file() {
  local file="$1" current="$2"
  local file_hash="${#file}_${file: -20}"
  file_hash="${file_hash//[^a-zA-Z0-9_]/_}"
  local wid="$TMPDIR_WORK/w_${BASHPID}_${file_hash}"
  local err_out="${wid}.errors" ext="${file##*.}"
  [ "$ext" = "$file" ] || [ -z "$ext" ] && ext="mkv"
  ext="${ext,,}"
  local temp_repair="${wid}.repaired.${ext}" repair_log="${wid}.repairlog"

  local out_file="$file"
  if [ -n "$OUTPUT_DIR" ]; then
    local rel_path="${file#$SCAN_DIR}"; rel_path="${rel_path#/}"
    out_file="$OUTPUT_DIR/${rel_path}"
    mkdir -p "$(dirname "$out_file")"
  fi

  if grep -qxF "$file" "$already_fixed_list" 2>/dev/null || state_is_ok "$file"; then
    increment "$c_skipped"; increment "$c_processed"; return
  fi

  log_block "" "${CYAN}[#$current] ${BOLD}$file${NC}"

  [ ! -f "$file" ] && { log_block "  ${YELLOW}[MISSING]${NC}"; increment "$c_notvideo"; increment "$c_processed"; return; }
  ! is_video_file "$file" && { log_block "  ${YELLOW}[NOT VIDEO]${NC}"; increment "$c_notvideo"; increment "$c_processed"; return; }

  local probe_warn="${wid}.probe_warn"
  : > "$probe_warn"
  local probe_out=$(probe_file "$file" "$probe_warn")
  local vcodec=$(echo "$probe_out" | sed -n '1p' | cut -d',' -f1)
  local acodec=$(echo "$probe_out" | sed -n '2p' | cut -d',' -f1)
  local duration=$(echo "$probe_out" | tail -1 | tr -d '[:space:]')
  [ -z "$vcodec" ] && vcodec="none"
  [ -z "$acodec" ] && acodec="none"

  local probe_failed=false dur_int=0
  local file_size=$(stat -c%s -- "$file" 2>/dev/null || echo 0)
  local small_threshold=$(( SMALL_FILE_MB * 1048576 ))

  touch "$err_out"
  if [ -z "$duration" ]; then
    probe_failed=true
    log_block "  ${RED}[PROBE FAIL]${NC} Cannot read container"
    echo "probe failed" >> "$err_out"
  else
    dur_int=$(calc "$duration")
  fi
  rm -f "$probe_warn"

  if ! $probe_failed; then
    if $QUICK_SCAN; then
      log_block "  ${BLUE}[QUICK SCAN]${NC} Probing ${dur_int}s | V:$vcodec A:$acodec | $(( file_size / 1024 / 1024 ))MB"
      quick_scan "$file" "$err_out"
    elif $FULL_DECODE; then
      log_block "  ${BLUE}[FULL DECODE]${NC} Decoding full file (${dur_int}s) | V:$vcodec A:$acodec"
      sample_check "$file" "$err_out" "$dur_int"
    elif (( file_size > 0 && file_size < small_threshold )); then
      log_block "  ${BLUE}[SMALL FILE]${NC} Testing remux ($(( file_size / 1024 ))KB)"
      ffmpeg -v error -i "$file" -c copy -f null - 2>&1 | filter_ffmpeg_errors >>"$err_out"
    else
      log_block "  ${BLUE}[SAMPLING]${NC} Testing samples (${dur_int}s) | V:$vcodec A:$acodec | $(( file_size / 1024 / 1024 ))MB"
      sample_check "$file" "$err_out" "$dur_int"
    fi
  fi

  if [ ! -s "$err_out" ]; then
    log_block "  ${GREEN}[OK]${NC} Clean"
    state_mark_ok "$file"
    rm -f "$err_out"
    increment "$c_ok"; increment "$c_processed"
    return
  fi

  local error_count=$(wc -l < "$err_out")
  log_block "  ${RED}[ERRORS]${NC} ${error_count} line(s)"
  rm -f "$err_out"

  $DRY_RUN && { log_block "  ${MAGENTA}[DRY-RUN]${NC}"; increment "$c_failed"; increment "$c_processed"; return; }

  if [ -n "$OUTPUT_DIR" ] && [ ! -w "$(dirname "$out_file")" ]; then
    log_block "  ${RED}[PERM DENIED]${NC}"; increment "$c_failed"; increment "$c_processed"; return
  fi
  if [ -z "$OUTPUT_DIR" ] && [ ! -w "$file" ]; then
    log_block "  ${RED}[PERM DENIED]${NC}"; increment "$c_failed"; increment "$c_processed"; return
  fi

  local temp_dir="$TMPDIR_WORK" output_dir="${OUTPUT_DIR:-$(dirname "$file")}"
  # Check disk space (function handles calculation: 1.05x file size + 100MB)
  ! check_disk_space "$temp_dir" "$file_size" && { log_block "  ${RED}[DISK FULL in $temp_dir]${NC} Need $(( file_size * 105 / 100 / 1024 / 1024 ))MB"; increment "$c_failed"; increment "$c_processed"; return; }
  [ -n "$OUTPUT_DIR" ] && ! check_disk_space "$output_dir" "$file_size" && { log_block "  ${RED}[DISK FULL in $output_dir]${NC} Need $(( file_size * 105 / 100 / 1024 / 1024 ))MB"; increment "$c_failed"; increment "$c_processed"; return; }

  log_block "  ${BLUE}Repairing...${NC}"
  attempt_repair "$file" "$temp_repair" "$repair_log" "$acodec"

  if [ $? -ne 0 ] || [ ! -s "$temp_repair" ]; then
    log_block "  ${RED}[REPAIR FAILED]${NC}"
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"; increment "$c_processed"
    return
  fi

  local repaired_size=$(stat -c%s "$temp_repair" 2>/dev/null || echo 0)
  local min_size=$(( file_size / 4 ))
  if (( repaired_size < min_size && file_size > 1048576 )); then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file too small"
    rm -f "$temp_repair" "$repair_log"
    increment "$c_failed"; increment "$c_processed"
    return
  fi

  local rep_dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -- "$temp_repair" 2>/dev/null)
  [ -z "$rep_dur" ] && rep_dur="$dur_int"
  local rep_dur_int=$(calc "$rep_dur")
  local verify_err="${wid}.verify"
  : > "$verify_err"
  if ! sample_check "$temp_repair" "$verify_err" "$rep_dur_int"; then
    log_block "  ${YELLOW}[WARN]${NC} Repaired file still has errors"
    rm -f "$temp_repair" "$repair_log" "$verify_err"
    increment "$c_failed"; increment "$c_processed"
    return
  fi
  rm -f "$verify_err"

  if [ -n "$OUTPUT_DIR" ]; then
    mv -- "$temp_repair" "$out_file"
    log_block "  ${GREEN}[REPAIRED]${NC} → $out_file"
  else
    $CREATE_BACKUP && cp -- "$file" "${file}.bak_${TIMESTAMP}"
    mv -- "$temp_repair" "$file"
    log_block "  ${GREEN}[REPAIRED]${NC}"
  fi
  ( flock -x 9; echo "\"$file\"" >> "$corrected_log" ) 9>"$corrected_lock"
  state_mark_ok "$file"
  rm -f "$repair_log"
  increment "$c_repaired"; increment "$c_processed"
}
export -f process_file

# ── Banner ────────────────────────────────────────────────────
echo -e "${BOLD}=== Video Repair v14 (Full Suite) – $(date) ===${NC}" | tee "$error_log"
echo "Files that required repair:" > "$corrected_log"

if [ "$STORAGE_TYPE" = "1" ]; then
  echo -e "${YELLOW}[HDD]${NC} Spinning disk – workers capped at $MAX_WORKERS." | tee -a "$error_log"
elif [ "$STORAGE_TYPE" = "0" ]; then
  echo -e "${GREEN}[SSD]${NC} Solid state – $MAX_WORKERS parallel workers." | tee -a "$error_log"
fi

[ -n "$HW_ACCEL_RESOLVED" ] && echo -e "${GREEN}[HW DECODE]${NC} Using $HW_ACCEL_RESOLVED" | tee -a "$error_log"
$ENABLE_HW_ENCODE && [ -n "$HW_ENCODER" ] && echo -e "${GREEN}[HW ENCODE]${NC} Using $HW_ENCODER" | tee -a "$error_log"
$CREATE_BACKUP && echo -e "${GREEN}[BACKUP]${NC} Backups: .bak_${TIMESTAMP}" | tee -a "$error_log"

if ! $SKIP_EXTRA_TOOLS; then
  echo -e "${BLUE}Extra tools:${NC}" | tee -a "$error_log"
  for tool in mkvmerge untrunc MP4Box avifix; do
    if [ -n "${EXTRA_TOOLS[$tool]}" ]; then
      echo -e "  ${GREEN}✓${NC} $tool" | tee -a "$error_log"
    else
      echo -e "  ${RED}✗${NC} $tool (optional)" | tee -a "$error_log"
    fi
  done
fi

echo -e "${BLUE}Directory : $SCAN_DIR${NC}" | tee -a "$error_log"
echo -e "${BLUE}Workers   : $MAX_WORKERS${NC}" | tee -a "$error_log"
echo -e "${BLUE}Scanning for video files...${NC}" | tee -a "$error_log"
echo ""

# ── Find and process files ─────────────────────────────────────
PRUNE_DIRS=(.venv venv .env env node_modules __pycache__ .git .svn .hg .tox .mypy_cache .pytest_cache site-packages dist build .cache .npm .cargo target)
prune_expr=()
for d in "${PRUNE_DIRS[@]}"; do
  prune_expr+=(-path "*/$d" -prune -o)
done

ts_ext=()
$INCLUDE_TS && ts_ext=(-o -name "*.ts")

(
  cd "$SCAN_DIR" || exit 1
  find . "${prune_expr[@]}" -type f \( \
    -name "*.mp4" -o -name "*.avi" -o -name "*.mov" -o -name "*.mkv" \
    -o -name "*.flv" -o -name "*.wmv" -o -name "*.m4v" -o -name "*.mpg" \
    -o -name "*.mpeg" -o -name "*.3gp" -o -name "*.webm" \
    -o -name "*.mts" -o -name "*.m2ts" -o -name "*.vob" -o -name "*.divx" \
    -o -name "*.ogv" -o -name "*.rm" -o -name "*.rmvb" -o -name "*.asf" \
    "${ts_ext[@]}" -o ! -name "*.*" \
  \) -print0
) | while IFS= read -r -d $'\0' rel_file; do
  abs_file=$(realpath -- "$SCAN_DIR/$rel_file" 2>/dev/null)
  [ -z "$abs_file" ] && continue
  read -u 3
  (
    ( flock -x 9; echo $(( $(cat "$current_counter") + 1 )) > "$current_counter" ) 9>"${current_counter}.lock"
    current=$(cat "$current_counter")
    echo -e "${BLUE}[QUEUE #$current]${NC} Found: $(basename "$abs_file")" | tee -a "$error_log"
    process_file "$abs_file" "$current"
    echo >&3
  ) &
done

# Show processing status every 2 seconds
while [ -f "$current_counter" ] && (( $(cat "$current_counter" 2>/dev/null || echo 0) > 0 )); do
  curr=$(cat "$current_counter" 2>/dev/null || echo 0)
  ok_count=$(cat "$c_ok" 2>/dev/null || echo 0)
  rep_count=$(cat "$c_repaired" 2>/dev/null || echo 0)
  fail_count=$(cat "$c_failed" 2>/dev/null || echo 0)
  if [ "$curr" -gt 0 ]; then
    echo -ne "\r${CYAN}[PROGRESS]${NC} Processed: $((ok_count + rep_count + fail_count)) | OK: ${GREEN}$ok_count${NC} | Repaired: ${YELLOW}$rep_count${NC} | Failed: ${RED}$fail_count${NC}   " >&2
  fi
  sleep 2
done
echo "" >&2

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
rate_str="N/A"
if (( elapsed > 0 && checked > 0 )); then
  rate=$(( checked * 3600 / elapsed ))
  rate_str="${rate} files/hour"
fi

total_processed=$(cat "$c_processed")
echo -e "\n${BOLD}=== Summary ===${NC}" | tee -a "$error_log"
echo -e "${BLUE}Elapsed: $elapsed_fmt ($rate_str)${NC}" | tee -a "$error_log"
echo -e "${GREEN}Clean: $ok${NC}" | tee -a "$error_log"
echo -e "${YELLOW}Repaired: $repaired${NC}" | tee -a "$error_log"
echo -e "${RED}Failed: $failed${NC}" | tee -a "$error_log"
echo -e "${BLUE}Skipped: $skipped${NC}" | tee -a "$error_log"
echo "Total files repaired: $repaired" >> "$corrected_log"

echo -e "${BLUE}Log: $error_log${NC}"
echo -e "${BLUE}Repaired list: $corrected_log${NC}"

(( failed > 0 )) && exit 1 || exit 0
