#!/usr/bin/env bash
# vca setup — first-run installer for the vca web UI. Run it from the repo
# root (install.sh is the same entry). No sources needed.
#
# Two modes (asked; --mode to choose; scripted/non-TTY runs default docker):
#   docker  — pulls the public image boris271142/vca (Docker Hub) and starts
#             the container (needs a reachable docker daemon).
#   native  — NO Docker, NO root: downloads the SHA-pinned vca native bundle
#             (portable CPython 3.12 + compiled vca wheelhouse + TSDuck) and
#             the static FFmpeg build with the vca filters into an install
#             folder (default $HOME/.vca), builds a local venv offline, writes
#             vca.yaml + native.sh, and starts the server — which initializes
#             the SQLite DB (reports/vca.db: jobs + settings, SAME schema as
#             docker). Input/output default to ./media/input and ./media/output.
#
#   ./setup.sh                                   # interactive: mode, port, bind, folders, GPU
#   ./setup.sh --mode native --yes --gpu 1       # unattended native install
#   ./setup.sh --yes --port 9081 --bind localhost --input ~/vca-media --output ~/vca-scores --gpu 1
#   ./setup.sh --no-gpu                         # skip GPU
#
# Docker steps: 1) docker present  2) pull image  3) port + bind + folder
# mappings  4) NVIDIA GPU probe + proposal  4b) tsp probe (a broken tsp
# permanently disables continuity checks via ui.json)  5) start  6) health
# test  7) URL.
# Native steps: prereqs (Linux x86_64, glibc >= 2.35, curl, unzip) ->
# SHA-pinned downloads -> unpack -> offline venv install -> vca.yaml tool
# paths -> GPU probe -> bundled-tsp probe (same permanent disable) ->
# launcher -> start + health -> URL.
#
# Container conventions (docker mode) match the image: name vca-web, container port 8666,
# input mounted read-only at /input, reports at /reports, scores at
# /reports/scores (the output folder; scores land as <basename>.<ext>.score).
# Bind: localhost -> loopback only, 0.0.0.0 -> all interfaces, an IP -> that
# interface. GPU: all visible GPUs are exposed (--gpus all); --gpu N resolves
# the vca compute engine's default card (VCA_PRESELECT_GPU=UUID, no pin —
# the Config-tab picker overrides; per-job pinning happens inside the app).
set -euo pipefail

IMAGE=${VCA_IMAGE:-boris271142/vca:latest}
NAME=${VCA_NAME:-vca-web}
PORT=9081
BIND=localhost          # localhost | 0.0.0.0 | <ip>
MODE=""                 # "" = ask (non-TTY -> docker); docker | native
INSTALL_DIR=""          # native: install folder (default $HOME/.vca)
# Folder defaults are mode-dependent and resolved after the mode question —
# empty means "not provided via --input/--output/--reports".
INPUT_DIR=""
OUTPUT_DIR=""
REPORTS_DIR=""
GPU_ANSWER=""          # "" = ask, "yes"/"no" = decided
GPU_INDEX=0            # chosen nvidia-smi index (asked when several GPUs)
GPU_SET=no             # index given explicitly via --gpu N
ASSUME=no

# Pinned native assets (SHAs recorded from the real artifacts at ship time —
# scripts/build_native_bundle.sh prints the bundle's; the ffmpeg zip is the
# static-v2 release of suedenglehem/jrottenberg-ffmpeg-sm_75_120).
VCA_RELEASE_TAG=${VCA_RELEASE_TAG:-native-20261130}
BUNDLE_NAME=vca-native-bundle-$VCA_RELEASE_TAG.zip
BUNDLE_URL=${VCA_BUNDLE_URL:-https://github.com/suedenglehem/vca-cython/releases/download/$VCA_RELEASE_TAG/$BUNDLE_NAME}
BUNDLE_SHA256=${VCA_BUNDLE_SHA256:-5219f0a5a87424b99a40fbb2390a879aca40ae1bc9b035474be7a60f0ddf490b}
FFMPEG_URL=${VCA_FFMPEG_URL:-https://github.com/suedenglehem/jrottenberg-ffmpeg-sm_75_120/releases/download/static-v2/ffmpeg-static-x86_64-linux-gnu.zip}
FFMPEG_SHA256=${VCA_FFMPEG_SHA256:-2a0fb874bd84e86a806e5609dfa943650f193c170a9691edb9623fb7bba29adb}

while [ $# -gt 0 ]; do
  case "$1" in
    --port)    [ $# -ge 2 ] || { echo "--port needs a value" >&2; exit 2; }; PORT=$2; shift 2 ;;
    --bind)    [ $# -ge 2 ] || { echo "--bind needs a value (localhost | 0.0.0.0 | <ip>)" >&2; exit 2; }; BIND=$2; shift 2 ;;
    --input)   [ $# -ge 2 ] || { echo "--input needs a folder" >&2; exit 2; }; INPUT_DIR=$2; shift 2 ;;
    --output)  [ $# -ge 2 ] || { echo "--output needs a folder" >&2; exit 2; }; OUTPUT_DIR=$2; shift 2 ;;
    --reports) [ $# -ge 2 ] || { echo "--reports needs a folder" >&2; exit 2; }; REPORTS_DIR=$2; shift 2 ;;
    --gpu)     GPU_ANSWER=yes; case "${2:-}" in (*[!0-9]*|'') ;; (*) GPU_INDEX=$2; GPU_SET=yes; shift ;; esac; shift ;;
    --no-gpu)  GPU_ANSWER=no; shift ;;
    --yes|-y)  ASSUME=yes; shift ;;
    --image)   [ $# -ge 2 ] || { echo "--image needs a value" >&2; exit 2; }; IMAGE=$2; shift 2 ;;
    --mode)    [ $# -ge 2 ] || { echo "--mode needs a value (docker | native)" >&2; exit 2; }; MODE=$2; shift 2 ;;
    --install-dir) [ $# -ge 2 ] || { echo "--install-dir needs a folder" >&2; exit 2; }; INSTALL_DIR=$2; shift 2 ;;
    *) echo "usage: $0 [--mode docker|native] [--install-dir DIR] [--port N] [--bind localhost|0.0.0.0|<ip>] [--input DIR] [--output DIR] [--reports DIR] [--gpu [N]|--no-gpu] [--yes] [--image IMG]" >&2
       exit 2 ;;
  esac
done

say()  { printf '\033[1m==> %s\033[0m\n' "$1"; }
fail() { echo "vca setup failed: $1" >&2; exit 1; }

# ask <question> <default> — reads stdin; non-interactive runs take the default.
ask() {
  local q=$1 def=$2 a
  if [ -t 0 ] && [ "$ASSUME" != yes ]; then
    read -r -p "$q [$def]: " a || a=""
    echo "${a:-$def}"
  else
    echo "$def"
  fi
}

# detect_gpu — echoes the UUID to preselect for the vca compute engine ("" if
# no GPU / declined); messages go to stderr so stdout stays capturable.
# Returns 1 only if the chosen GPU's UUID cannot be resolved.
detect_gpu() {
  local gpus answer index uuid ngpu
  gpus=$(nvidia-smi -L 2>/dev/null || true)
  if [ -z "$gpus" ]; then
    echo "  no NVIDIA GPU detected (nvidia-smi absent) — continuing without GPU" >&2
    return 0
  fi
  printf '%s\n' "$gpus" | sed 's/^/  /' >&2
  if [ -z "$GPU_ANSWER" ]; then
    answer=$(ask "use a GPU for the vca compute engine?" "yes")
  else
    answer=$GPU_ANSWER
  fi
  case "$answer" in
    [Yy]*)
      ngpu=$(printf '%s\n' "$gpus" | grep -c '^GPU ')
      index=$GPU_INDEX
      if [ "$ngpu" -gt 1 ] && [ "$GPU_SET" != yes ]; then
        while :; do
          index=$(ask "which GPU index? (nvidia-smi index)" "0")
          case "$index" in (*[!0-9]*|'') echo "index must be a number" >&2; continue ;; esac
          nvidia-smi -i "$index" --query-gpu=uuid --format=csv,noheader >/dev/null 2>&1 && break
          echo "no such GPU index (0-$((ngpu-1)))" >&2
        done
      fi
      GPU_INDEX=$index   # global: the docker summary line reports this
      uuid=$(nvidia-smi -i "$index" --query-gpu=uuid --format=csv,noheader) || return 1
      # No pin: all GPUs stay visible so the Config-tab picker can switch
      # cards; --gpu N sets the vca compute engine's default card only
      # (per-job pinning by UUID happens inside the app).
      echo "  GPU $index preselected for the vca compute engine ($uuid; the Config tab can switch cards)" >&2
      echo "$uuid" ;;
    *) echo "  GPU declined — continuing without GPU" >&2 ;;
  esac
}

# configure_port_bind — ask + validate port and bind; set HEALTH_HOST/URL_HOST.
configure_port_bind() {
  while :; do
    PORT=$(ask "web UI port" "$PORT")
    case "$PORT" in (*[!0-9]*|'') echo "port must be a number"; continue ;; esac
    [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] && break
    echo "port out of range (1-65535)"
  done
  while :; do
    BIND=$(ask "bind address (localhost = this machine only | 0.0.0.0 = all interfaces | <ip>)" "$BIND")
    case "$BIND" in
      localhost|0.0.0.0) break ;;
      [0-9]*.[0-9]*.[0-9]*.[0-9]*) break ;;
      *) echo "bind must be localhost, 0.0.0.0, or an IPv4 address"; continue ;;
    esac
  done
  case "$BIND" in
    localhost) HEALTH_HOST=127.0.0.1; URL_HOST=localhost ;;
    0.0.0.0)   HEALTH_HOST=127.0.0.1; URL_HOST="<this machine's IP>" ;;
    *)         HEALTH_HOST=$BIND;      URL_HOST=$BIND ;;
  esac
}

# --- mode selection ------------------------------------------------------------
say "install mode"
[ -n "$MODE" ] || MODE=$(ask "install mode — 'docker' (container from Docker Hub) or 'native' (local install, no Docker, no root needed)?" "docker")
case "$MODE" in docker|native) ;; *) fail "unknown install mode '$MODE' (docker | native)" ;; esac
if [ "$MODE" = native ]; then
  INSTALL_DIR=${INSTALL_DIR:-$HOME/.vca}
  INPUT_DIR=${INPUT_DIR:-./media/input}
  OUTPUT_DIR=${OUTPUT_DIR:-./media/output}
  REPORTS_DIR=${REPORTS_DIR:-$INSTALL_DIR/reports}
else
  INPUT_DIR=${INPUT_DIR:-$HOME/vca-media}
  OUTPUT_DIR=${OUTPUT_DIR:-$HOME/vca-scores}
  REPORTS_DIR=${REPORTS_DIR:-${VCA_REPORTS_DIR:-$HOME/vca-reports}}
fi

# --- native mode ---------------------------------------------------------------
if [ "$MODE" = native ]; then
  say "native install — prerequisites"
  { [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; } \
    || fail "the native install supports Linux x86_64 (this is $(uname -s)/$(uname -m)) — use --mode docker"
  GLIBC=$(ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+$' || true)
  [ -n "$GLIBC" ] || fail "cannot determine the system libc version (ldd missing?)"
  if [ "$(printf '%s\n2.35\n' "$GLIBC" | sort -V | head -1)" = "$GLIBC" ] && [ "$GLIBC" != 2.35 ]; then
    fail "glibc $GLIBC < 2.35 — the native bundle targets Ubuntu 22.04+/Debian 12+ — use --mode docker"
  fi
  for t in curl unzip; do
    command -v "$t" >/dev/null 2>&1 || fail "$t is required by the native install — install it or use --mode docker"
  done
  echo "  Linux x86_64, glibc $GLIBC, curl + unzip present"

  say "configuring"
  configure_port_bind
  INSTALL_DIR=$(ask "install folder (vca runtime, venv, generated launcher live here)" "$INSTALL_DIR")
  INPUT_DIR=$(ask "input folder (videos to analyze)" "$INPUT_DIR")
  OUTPUT_DIR=$(ask "output folder (score files)" "$OUTPUT_DIR")
  REPORTS_DIR=$(ask "reports folder (job artifacts + SQLite DB)" "$REPORTS_DIR")
  INSTALL_DIR=${INSTALL_DIR/#~/$HOME}; INPUT_DIR=${INPUT_DIR/#~/$HOME}
  OUTPUT_DIR=${OUTPUT_DIR/#~/$HOME};  REPORTS_DIR=${REPORTS_DIR/#~/$HOME}
  mkdir -p "$INPUT_DIR" "$OUTPUT_DIR" "$REPORTS_DIR" \
    || fail "cannot create the folders (permissions?)"
  [ -w "$OUTPUT_DIR" ] || fail "output folder is not writable: $OUTPUT_DIR"
  # ./media/* and ~-relative answers -> absolute paths baked into the launcher
  INPUT_DIR=$(cd "$INPUT_DIR" && pwd); OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd)
  REPORTS_DIR=$(cd "$REPORTS_DIR" && pwd); INSTALL_DIR=$(mkdir -p "$INSTALL_DIR" && cd "$INSTALL_DIR" && pwd)

  say "downloading pinned release assets"
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  curl -fL --retry 3 -o "$TMP/$BUNDLE_NAME" "$BUNDLE_URL" \
    || fail "could not download $BUNDLE_URL"
  echo "$BUNDLE_SHA256  $TMP/$BUNDLE_NAME" | sha256sum -c --status - \
    || fail "native bundle SHA-256 mismatch — refusing to install"
  curl -fL --retry 3 -o "$TMP/ffmpeg.zip" "$FFMPEG_URL" \
    || fail "could not download $FFMPEG_URL"
  echo "$FFMPEG_SHA256  $TMP/ffmpeg.zip" | sha256sum -c --status - \
    || fail "ffmpeg SHA-256 mismatch — refusing to install"
  echo "  downloaded and SHA-256 verified: bundle + static ffmpeg"

  say "installing into $INSTALL_DIR"
  rm -rf "$INSTALL_DIR/python" "$INSTALL_DIR/wheelhouse" "$INSTALL_DIR/tsd" \
         "$INSTALL_DIR/ffmpeg" "$INSTALL_DIR/venv"
  unzip -q "$TMP/$BUNDLE_NAME" -d "$INSTALL_DIR" || fail "unpacking the bundle failed"
  mkdir -p "$INSTALL_DIR/ffmpeg"
  unzip -q "$TMP/ffmpeg.zip" -d "$INSTALL_DIR/ffmpeg" || fail "unpacking the ffmpeg zip failed"
  chmod +x "$INSTALL_DIR/ffmpeg/ffmpeg" "$INSTALL_DIR/ffmpeg/ffprobe" \
    || fail "ffmpeg/ffprobe not where expected under $INSTALL_DIR/ffmpeg"
  PYV=$INSTALL_DIR/python/bin/python3
  [ -x "$PYV" ] || fail "bundled python missing from the bundle zip"
  echo "  $("$PYV" --version)"

  say "creating the venv and installing vca (offline, from the bundled wheelhouse)"
  "$PYV" -m venv "$INSTALL_DIR/venv" || fail "python -m venv failed"
  "$INSTALL_DIR/venv/bin/pip" install -q --no-index --find-links "$INSTALL_DIR/wheelhouse" vco \
    || fail "offline install failed — the bundled wheelhouse is incomplete"
  "$INSTALL_DIR/venv/bin/vca" --help >/dev/null 2>&1 || fail "venv/bin/vca does not run — install broken"

  say "writing vca.yaml (bundled tool paths)"
  cat > "$INSTALL_DIR/vca.yaml" <<YAML
# Generated by vca setup.sh — native install. Absolute tool paths so the
# launcher works from any directory (VCO_CONFIG points here).
tools:
  ffmpeg: $INSTALL_DIR/ffmpeg/ffmpeg
  ffprobe: $INSTALL_DIR/ffmpeg/ffprobe
  ffmpeg_vca: $INSTALL_DIR/ffmpeg/ffmpeg
  tsp: $INSTALL_DIR/tsd/tsp
YAML

  say "GPU"
  PRESELECT=$(detect_gpu) || fail "nvidia-smi: could not resolve the chosen GPU UUID"

  say "checking TS continuity support (bundled tsp)"
  if LD_LIBRARY_PATH="$INSTALL_DIR/tsd${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
       "$INSTALL_DIR/tsd/tsp" --version >/dev/null 2>&1; then
    echo "  tsp ok — continuity checks available"
  else
    echo "  WARNING: the bundled tsp cannot run on this system — disabling TS"
    echo "           continuity checks PERMANENTLY (seeded into $REPORTS_DIR/ui.json;"
    echo "           the SQLite settings DB inherits it on first start)."
    echo "           MP4/MOV analysis is unaffected — only the TS gate is off."
    LD_LIBRARY_PATH="$INSTALL_DIR/tsd" ldd "$INSTALL_DIR/tsd/tsp" 2>&1 \
      | grep 'not found' | sed 's/^/           missing: /' || true
    if "$PYV" - "$REPORTS_DIR/ui.json" <<'PY'
import json, sys
p = sys.argv[1]
try:
    d = json.load(open(p, encoding="utf-8"))
    if not isinstance(d, dict):
        d = {}
except Exception:
    d = {}
d.setdefault("schema", "ui-config-v9")
d["no_continuity"] = True
json.dump(d, open(p, "w", encoding="utf-8"), sort_keys=True, indent=2)
PY
    then
      echo "           seeded no_continuity=true"
    else
      echo "           could not write $REPORTS_DIR/ui.json — toggle 'disable continuity"
      echo "           check' in the Config tab after startup instead"
    fi
  fi

  say "generating the launcher (native.sh)"
  # Values are baked in; \$-escapes stay runtime-evaluated inside the launcher.
  cat > "$INSTALL_DIR/native.sh" <<LAUNCHER
#!/usr/bin/env bash
# vca native launcher — generated by vca setup.sh ($(date +%F)).
# usage: native.sh {start|stop|restart|status|logs}
INSTALL_DIR=$INSTALL_DIR
INPUT_DIR=$INPUT_DIR
OUTPUT_DIR=$OUTPUT_DIR
REPORTS_DIR=$REPORTS_DIR
export VCO_CONFIG="\$INSTALL_DIR/vca.yaml"
# bundled TSDuck libs first…
export LD_LIBRARY_PATH="\$INSTALL_DIR/tsd\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
# …then the host driver dir when present: its libcuda.so.1 must win over the
# CUDA-compat libcuda bundled with ffmpeg (RUNPATH \$ORIGIN/lib), otherwise
# GPU compute hits CUDA_ERROR_SYSTEM_DRIVER_MISMATCH on newer host drivers.
if [ -e /usr/lib/x86_64-linux-gnu/libcuda.so.1 ]; then
  export LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:\$LD_LIBRARY_PATH
fi
${PRESELECT:+export VCA_PRESELECT_GPU='$PRESELECT'}
PIDFILE="\$REPORTS_DIR/native.pid"
LOG="\$REPORTS_DIR/vca.log"
# 127.0.0.1, not localhost: where localhost resolves to ::1 first, curl fails
# on an IPv4-only bind.
HEALTH=http://$HEALTH_HOST:$PORT/health
health_ok() { curl -fsS -o /dev/null --max-time 3 "\$HEALTH"; }
# Zombie-aware: kill -0 on a defunct pid says "alive", so a stale pidfile made
# do_start skip the real launch (containers without an init reap nothing).
# A pidfile entry counts as running only for a live process running "serve".
running() {
  [ -f "\$PIDFILE" ] || return 1
  local pid st
  pid=\$(cat "\$PIDFILE" 2>/dev/null) || return 1
  [ -n "\$pid" ] || return 1
  st=\$(awk '{print \$3}' "/proc/\$pid/stat" 2>/dev/null) || return 1
  [ "\$st" != Z ] && grep -qa serve "/proc/\$pid/cmdline" 2>/dev/null
}
do_start() {
  if running; then echo "vca already running (pid \$(cat "\$PIDFILE")) — http://$URL_HOST:$PORT/"; return 0; fi
  # (serve has no --config flag; VCO_CONFIG env above carries vca.yaml)
  nohup "\$INSTALL_DIR/venv/bin/vca" serve \
    --host '$BIND' --port '$PORT' \
    --input-dir "\$INPUT_DIR" --reports-dir "\$REPORTS_DIR" --output-dir "\$OUTPUT_DIR" \
    >> "\$LOG" 2>&1 &
  echo \$! > "\$PIDFILE"
  local pid=\$!
  # If the child died during startup (e.g. port already bound), fail loudly
  # instead of calling it healthy because some other process answers /health.
  for _ in \$(seq 1 30); do
    if [ "\$(awk '{print \$3}' "/proc/\$pid/stat" 2>/dev/null)" = Z ]; then
      echo "FAILED to start — process exited early (port \$PORT in use? see \$LOG)" >&2
      tail -5 "\$LOG" >&2; rm -f "\$PIDFILE"; return 1
    fi
    health_ok && break; sleep 2
  done
  if health_ok; then
    echo "vca up: http://$URL_HOST:$PORT/  (log: \$LOG)"
  else
    echo "NOT healthy yet — last log lines:" >&2; tail -5 "\$LOG" >&2; return 1
  fi
}
do_stop() {
  if running; then
    kill "\$(cat "\$PIDFILE")" 2>/dev/null || true
    for _ in \$(seq 1 10); do running || break; sleep 1; done
    kill -9 "\$(cat "\$PIDFILE")" 2>/dev/null || true
    rm -f "\$PIDFILE"; echo "vca stopped"
  else
    echo "vca not running"; rm -f "\$PIDFILE"
  fi
}
do_status() {
  if running; then
    if health_ok; then echo "running (pid \$(cat "\$PIDFILE")), healthy — http://$URL_HOST:$PORT/"
    else echo "process up but /health is not answering (still starting?)"; fi
  else echo "stopped"; fi
}
case "\${1:-start}" in
  start)   do_start ;;
  stop)    do_stop ;;
  restart) do_stop; sleep 1; do_start ;;
  status)  do_status ;;
  logs)    tail -n 50 -f "\$LOG" ;;
  *) echo "usage: \$0 {start|stop|restart|status|logs}" >&2; exit 2 ;;
esac
LAUNCHER
  chmod +x "$INSTALL_DIR/native.sh"

  # Re-install over a live instance: stop the previous server first so the
  # auto-start below can bind (zombie-aware do_stop handles stale pidfiles).
  if [ -f "$REPORTS_DIR/native.pid" ]; then
    say "stopping previous instance"
    "$INSTALL_DIR/native.sh" stop || true
  fi

  say "starting vca (native)"
  "$INSTALL_DIR/native.sh" start \
    || { tail -20 "$REPORTS_DIR/vca.log" >&2 2>/dev/null || true; fail "native vca did not come up — see $REPORTS_DIR/vca.log"; }
  [ -f "$REPORTS_DIR/vca.db" ] && echo "  SQLite DB initialized: $REPORTS_DIR/vca.db (jobs + settings — same schema as docker)"

  say "vca is up (native)"
  if [ -n "$PRESELECT" ]; then GPU_LINE="on GPU (preselected $PRESELECT; Config tab can switch)"; else GPU_LINE="none"; fi
  echo "  URL:        http://$URL_HOST:$PORT/"
  echo "  bind:       $BIND"
  echo "  install:    $INSTALL_DIR (python/ wheelhouse/ tsd/ ffmpeg/ venv/ vca.yaml native.sh)"
  echo "  input:      $INPUT_DIR"
  echo "  output:     $OUTPUT_DIR (scores: <name>.<ext>.score)"
  echo "  reports:    $REPORTS_DIR (job artifacts, vca.db, vca.log, native.pid)"
  echo "  launcher:   $INSTALL_DIR/native.sh {start|stop|restart|status|logs}"
  echo "  gpu:        $GPU_LINE"
  exit 0
fi

# --- 1. docker present -------------------------------------------------------
say "checking Docker"
command -v docker >/dev/null 2>&1 \
  || fail "docker is not installed — install Docker Engine first (https://docs.docker.com/engine/install/) and re-run this installer"
docker info >/dev/null 2>&1 \
  || fail "docker daemon not reachable — start it (systemctl start docker) or add yourself to the docker group, then re-run"
echo "  docker $(docker --version | awk '{print $3}')"

# --- 2. pull the image -------------------------------------------------------
say "pulling $IMAGE"
docker pull "$IMAGE" >/dev/null || fail "could not pull $IMAGE (network / registry / image exists?)"
echo "  pulled"

# --- 3. port + bind + folder mappings -----------------------------------------
say "configuring"
configure_port_bind
INPUT_DIR=$(ask "input folder (videos to analyze, mounted read-only)" "$INPUT_DIR")
OUTPUT_DIR=$(ask "output folder (score files)" "$OUTPUT_DIR")
REPORTS_DIR=$(ask "reports folder (job artifacts)" "$REPORTS_DIR")
INPUT_DIR=${INPUT_DIR/#~/$HOME}; OUTPUT_DIR=${OUTPUT_DIR/#~/$HOME}; REPORTS_DIR=${REPORTS_DIR/#~/$HOME}
mkdir -p "$INPUT_DIR" "$OUTPUT_DIR" "$REPORTS_DIR" \
  || fail "cannot create the folders (permissions?)"
[ -d "$INPUT_DIR" ] || fail "input folder is not a directory: $INPUT_DIR"
[ -w "$OUTPUT_DIR" ] || fail "output folder is not writable: $OUTPUT_DIR"

# docker publish flags for the chosen bind (HEALTH_HOST/URL_HOST: configure_port_bind)
case "$BIND" in
  localhost) PUBLISH="-p 127.0.0.1:$PORT:8666" ;;
  0.0.0.0)   PUBLISH="-p $PORT:8666" ;;
  *)         PUBLISH="-p $BIND:$PORT:8666" ;;
esac

# --- 4. GPU -------------------------------------------------------------------
say "GPU"
PRESELECT=$(detect_gpu) || fail "nvidia-smi: could not resolve the chosen GPU UUID"
GPU_ARGS=()
if [ -n "$PRESELECT" ]; then
  GPU_ARGS=(--gpus all -e VCA_PRESELECT_GPU="$PRESELECT")
fi

# --- 4b. TS continuity (tsp) probe ---------------------------------------------
# The image's tsp needs its shared libs to resolve inside the container too.
# If it cannot run, continuity checks are disabled PERMANENTLY: ui.json gets
# no_continuity=true, and the SQLite settings backfill carries it into the
# DB on first start (the setting survives restarts; toggle it in the Config
# tab if tsp starts working later).
say "checking TS continuity support (tsp)"
if docker run --rm --entrypoint tsp "$IMAGE" --version >/dev/null 2>&1; then
  echo "  tsp ok — continuity checks available"
else
  echo "  WARNING: the image's tsp cannot run here — disabling TS continuity"
  echo "           checks PERMANENTLY (seeded into $REPORTS_DIR/ui.json; the"
  echo "           settings DB inherits it on first start). MP4/MOV analysis"
  echo "           is unaffected — only the TS gate is off."
  if docker run -i --rm -u "$(id -u):$(id -g)" -v "$REPORTS_DIR:/vca-reports" \
       --entrypoint sh "$IMAGE" -s /vca-reports/ui.json <<'SH'
# No python interpreter in the image (single-binary app) — POSIX sh + sed seeds
# setting. An app-written ui.json always carries "schema"; anything else
# (absent/corrupt) is replaced by a minimal document the loader migrates.
f=$1
if [ -f "$f" ] && grep -q '"schema"' "$f"; then
  if grep -q '"no_continuity"' "$f"; then
    sed -i -E 's/("no_continuity"[[:space:]]*:[[:space:]]*)false/\1true/' "$f"
  else
    sed -i '0,/{/s//{\n    "no_continuity": true,/' "$f"
  fi
else
  printf '{\n    "no_continuity": true,\n    "schema": "ui-config-v9"\n}\n' > "$f"
fi
SH
  then
    echo "           seeded no_continuity=true"
  else
    echo "           could not write $REPORTS_DIR/ui.json — toggle 'disable continuity"
    echo "           check' in the Config tab after startup instead"
  fi
fi

# --- 5. start -----------------------------------------------------------------
say "starting the container"
start_container() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # shellcheck disable=SC2086
  docker run --rm -d --name "$NAME" \
    $PUBLISH \
    "${GPU_ARGS[@]}" \
    -v "$INPUT_DIR:/input:ro" \
    -v "$REPORTS_DIR:/reports" \
    -v "$OUTPUT_DIR:/reports/scores" \
    -u "$(id -u):$(id -g)" \
    -e VCA_HOST_INPUT_ROOT="$INPUT_DIR" \
    -e VCA_HOST_OUTPUT_ROOT="$OUTPUT_DIR" \
    "$IMAGE" >/dev/null
}
start_container || fail "docker run failed (is port $PORT free on $BIND? are the folders accessible?)"

# --- 6. startup test ----------------------------------------------------------
# 127.0.0.1, not localhost: where localhost resolves to ::1 first, the
# docker-proxy resets the IPv6 connection.
health_ok() { curl -fsS -o /dev/null --max-time 3 "http://$HEALTH_HOST:$PORT/health"; }
say "testing startup"
for _ in $(seq 1 30); do health_ok && break; sleep 2; done
if ! health_ok; then
  if [ "${#GPU_ARGS[@]}" -gt 0 ] && ! docker ps --format '{{.Names}}' | grep -qx "$NAME"; then
    echo "  GPU startup failed — retrying without GPU"
    GPU_ARGS=()
    start_container || fail "docker run (no-GPU retry) failed"
    for _ in $(seq 1 30); do health_ok && break; sleep 2; done
  fi
  health_ok || { docker logs --tail 30 "$NAME" >&2 2>&1 || true; fail "health endpoint did not answer on port $PORT"; }
fi
echo "  health: ok"

# --- 7. done ------------------------------------------------------------------
say "vca is up"
echo "  URL:     http://$URL_HOST:$PORT/"
echo "  bind:    $BIND"
echo "  input:   $INPUT_DIR -> /input (read-only)"
echo "  output:  $OUTPUT_DIR -> /reports/scores (scores: <name>.<ext>.score)"
echo "  reports: $REPORTS_DIR -> /reports"
[ "${#GPU_ARGS[@]}" -gt 0 ] && echo "  gpu:     all visible; vca compute on GPU $GPU_INDEX by default (Config tab can switch)" || echo "  gpu:     none"
echo "  container: $NAME (docker logs $NAME | docker rm -f $NAME)"
