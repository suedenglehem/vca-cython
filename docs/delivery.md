# Delivery — Docker image and CLI wheel

## Docker image (`boris271142/vca:latest`)

Fully contained image — the analyzer plus the external tools it needs, no
runtime network required:

- **FFmpeg 9.0.2 + ffprobe** built from pinned source (x264, x265, libaom,
  SVT-AV1, dav1d, libvmaf, fdk-aac, NVENC/NVDEC, VAAPI, oneVPL/QSV) →
  `/usr/local/bin`.
- **TSDuck 3.46-4899** (`tsp`, for the MPEG-TS continuity gate) → `/usr/bin/tsp`.
- **vca** installed as a compiled wheel (compiled modules only — no Python
  sources in the image).
- Runtime: Ubuntu 24.04, **non-root user** `vca`, volumes `/input` (read-only)
  + `/reports`, port **8666**, `HEALTHCHECK` against `/health`, entrypoint
  `vca serve --host 0.0.0.0 --port 8666 --input-dir /input --reports-dir /reports`
  (scores default to `/reports/scores`).
- Config: `/etc/vca/config.yaml` via `VCO_CONFIG`; tool paths match the image layout.

### Run it

```bash
docker pull boris271142/vca:latest
mkdir -p input reports
docker run --rm -p 8666:8666 \
  -v "$PWD/input:/input:ro" -v "$PWD/reports:/reports" \
  boris271142/vca:latest
# web UI: http://localhost:8666/
```

`scripts/web.sh` wraps this with named-container start/stop/restart/status/logs,
host folder mounts and GPU pinning; `./setup.sh` does the full first-run setup
(port, bind address, folder mappings, GPU probe) interactively.

CLI inside the image (no web UI):

```bash
docker run --rm --entrypoint vca \
  -v "$PWD/input:/input:ro" -v "$PWD/reports:/reports" \
  boris271142/vca:latest analyze /input/<your-file.ts> --mode header --out /reports/out
```

## CLI wheel (`wheel/vco-0.1.0-cp312-cp312-linux_x86_64.whl`)

Compiled modules only (`.so`), x86_64 Linux, **Python 3.12**:

```bash
python3.12 -m venv ~/.venvs/vca && source ~/.venvs/vca/bin/activate
pip install wheel/vco-0.1.0-cp312-cp312-linux_x86_64.whl
vca --version
vca analyze <your-file.ts> --mode header --out ./reports/out
```

- **NOT bundled (by design):** `ffmpeg`, `ffprobe`, `tsp`. The CLI resolves
  them from config (`tools.*`) or `PATH` and reports them in
  `vca capabilities`. The Docker image is the fully contained artifact.

## Native install (`./setup.sh --mode native` — no Docker, no root)

`setup.sh` asks **docker or native** first. Native installs a fully local vca
into your home directory (no sudo, no system Python), downloading only
SHA-256-pinned assets:

- **CPython 3.12** (portable build) + the compiled vca wheel + its full
  dependency set (offline wheelhouse) + **TSDuck** (`tsp` and its two
  libraries) + the **static FFmpeg** from
  `github.com/suedenglehem/jrottenberg-ffmpeg-sm_75_120` (release
  `static-v2`: git-master build with the vca/vca_cuda decode-cost filters and
  the CUDA compatibility library; one build for analysis and compute).
- The installer asks for input/output/reports folders (defaults
  `./media/input`, `./media/output`), port and bind address; then creates the
  venv, writes the tool config, probes your GPUs (optional — absent GPU means
  CPU compute), and **probes `tsp`**: if it cannot run on your distro, TS
  continuity checks are **permanently disabled** (MP4/WebM analysis is
  unaffected; the Config tab shows the state).
- `~/.vca/native.sh` starts/stops the server (`start` `stop` `restart`
  `status` `logs`); it starts on install and writes its log + pidfile into
  the reports folder. On a GPU host the launcher makes the **host NVIDIA
  driver** win over the bundled compatibility library automatically.
- Platform: x86_64 Linux with **glibc ≥ 2.35** (Ubuntu 22.04+, Debian 12+);
  needs `curl` and `unzip`.

### Persistence (docker and native alike)

Job history and UI settings live in one SQLite database, `vca.db` in the
reports folder (WAL mode; `jobs` + `settings` tables). The per-job
`job.json` manifests and `ui.json` are kept as portable mirrors, and history
is backfilled from them once on first boot — so the web UI's job list and
settings survive container/launcher restarts even if the mirrors are
deleted. Jobs interrupted by a restart surface as failed (`E_INTERRUPTED`).

## Security notes

No authentication — **local/trusted networks only**; inputs are read-only;
path traversal is blocked (inputs must resolve inside the mounted input
folder, artifacts are served only from a job's own directory under
whitelisted names); the client cannot pass arbitrary tool options.

## Licensing

- FFmpeg built with `--enable-nonfree` (libfdk-aac) is **GPLv3**; TSDuck is
  **BSD-2-Clause**. The Docker image is for **local/internal use**; legal
  review is required before any external redistribution.
- The wheel bundles only the vco package and its Python dependencies
  (MIT/BSD-style); it does not embed FFmpeg or TSDuck.
- No LICENSE file has been added to this repository pending the owner's decision.
