#!/bin/bash
#
# sp1-prep.sh
#
# One-command wrapper: identifies BPM/metadata, splits a track into 4
# stems with Demucs, then either:
#   - (default) hands the result to sp1-merge to encode it into a single
#     SP-1-compatible 8-channel WAV for https://solderless.engineering/stemloader/
#   - (--separate) exports the 4 stems as individual WAVs for loaders that
#     take them separately, e.g. https://stemtape.com/device
#
# Usage:
#   ./sp1-prep.sh "/path/to/song.mp3"
#
# By default, output goes into a subfolder next to the input file.
# Pass a second argument to override that.
#   ./sp1-prep.sh "/path/to/song.mp3" "/some/other/output/dir"
#
# Pass -s / --separate to skip the SP-1 encode and export the four stems as
# individual WAVs (vocals, drums, bass, instrument) instead:
#   ./sp1-prep.sh -s "/path/to/song.mp3"
#
# Requirements:
#   - demucs installed and on PATH (or reachable via `python3 -m demucs`)
#   - sp1-merge installed and on PATH (not needed with --separate)
#     (see: https://github.com/softmodded/sp1-merge)
#   - python3 with librosa + mutagen for BPM/metadata detection
#     (auto-installed on first run if missing)
#
# Optional:
#   - GETSONGBPM_API_KEY env var for real BPM lookups (free key at
#     https://getsongbpm.com/api). Falls back to local estimation if unset.
#   - DEMUCS_MODEL env var to pick a different 4-stem Demucs model
#     (default: htdemucs; htdemucs_ft is higher quality but ~4x slower).
#   - DEMUCS_DEVICE env var to force a device (cpu, mps, cuda). Defaults
#     to Demucs' own choice (cuda if available, else cpu).
#
# Once a Demucs model has been downloaded, runs go offline automatically
# (HF_HUB_OFFLINE=1), skipping the Hugging Face check and its warning.

set -e

usage() {
  echo "Usage: $0 [-s|--separate] \"/path/to/song.mp3\" [output_base_dir]"
  echo "  -s, --separate   export vocals/drums/bass/instrument as separate WAVs"
  echo "                   (for stemtape.com) instead of a single SP-1 file"
  echo "                   (for the solderless.engineering stem loader)"
}

SEPARATE=0
POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    -s|--separate) SEPARATE=1 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; POSITIONAL+=("$@"); break ;;
    -*) echo "Error: unknown option: $1"; usage; exit 1 ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done
set -- "${POSITIONAL[@]}"

INPUT="$1"

if [ -z "$INPUT" ]; then
  usage
  exit 1
fi

if [ ! -f "$INPUT" ]; then
  echo "Error: input file not found: $INPUT"
  exit 1
fi

INPUT_DIR="$(cd "$(dirname "$INPUT")" && pwd)"
OUTBASE="${2:-$INPUT_DIR/sp1_output}"

# Figure out how to invoke demucs (direct command, or module fallback)
if command -v demucs >/dev/null 2>&1; then
  DEMUCS_CMD=(demucs)
elif python3 -c "import demucs" >/dev/null 2>&1; then
  echo "Note: 'demucs' not found on PATH, falling back to 'python3 -m demucs'"
  DEMUCS_CMD=(python3 -m demucs)
else
  echo "Error: demucs not found."
  echo "Install it with e.g. 'uv tool install demucs' or 'pipx install demucs'."
  exit 1
fi

# Must be a 4-stem model (vocals/drums/bass/other) - the SP-1 has exactly
# 4 stem slots, so 6-stem models like htdemucs_6s won't work here.
DEMUCS_MODEL="${DEMUCS_MODEL:-htdemucs}"
DEMUCS_ARGS=(-n "$DEMUCS_MODEL")
if [ -n "${DEMUCS_DEVICE:-}" ]; then
  DEMUCS_ARGS+=(-d "$DEMUCS_DEVICE")
fi

# Demucs fetches models from the Hugging Face hub and re-checks it on every
# run (printing an "unauthenticated requests" warning). If the model is
# already fully in the local HF cache, run offline instead - no network
# check, no warning. Otherwise leave it online so the first run downloads it.
# Mirrors demucs/hf.py: htdemucs -> HTDemucs, htdemucs_ft -> HTDemucs-ft,
# mdx_extra_q -> Demucs-mdx_extra_q, under the "adefossez" namespace unless
# the model name includes its own "namespace/".
demucs_model_cached() {
  local name="$1" namespace="adefossez" repo snap yaml sig
  if [[ "$name" == */* ]]; then
    namespace="${name%%/*}"
    name="${name#*/}"
  fi
  case "$name" in
    htdemucs)   repo="HTDemucs" ;;
    htdemucs_*) repo="HTDemucs-${name#htdemucs_}" ;;
    *)          repo="Demucs-$name" ;;
  esac
  local cache="${HF_HUB_CACHE:-${HF_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/huggingface}/hub}"
  for snap in "$cache/models--$namespace--$repo"/snapshots/*/; do
    yaml="$snap$name.yaml"
    [ -f "$yaml" ] || continue
    # The yaml lists the model signatures, e.g. "models: ['955717e8']";
    # every one needs its .safetensors file present.
    local sigs
    sigs="$(grep '^models:' "$yaml" | grep -oE '[0-9a-f]{8}')" || continue
    for sig in $sigs; do
      [ -f "$snap$sig.safetensors" ] || continue 2
    done
    return 0
  done
  return 1
}

# Respect an explicit HF_HUB_OFFLINE setting if the user already chose one.
if [ -z "${HF_HUB_OFFLINE:-}" ] && demucs_model_cached "$DEMUCS_MODEL"; then
  export HF_HUB_OFFLINE=1
fi

if [ "$SEPARATE" -eq 0 ] && ! command -v sp1-merge >/dev/null 2>&1; then
  echo "Error: sp1-merge not found on PATH."
  echo "Install it from https://github.com/softmodded/sp1-merge and make sure"
  echo "the built binary is somewhere in your PATH (e.g. /usr/local/bin)."
  echo "(Or pass --separate to export individual stem WAVs without it.)"
  exit 1
fi

BASENAME="$(basename "$INPUT")"
TRACKNAME="${BASENAME%.*}"

# --- BPM + metadata detection -------------------------------------------
if [ "$SEPARATE" -eq 1 ]; then STEPS=2; else STEPS=3; fi
echo "== Step 1/$STEPS: Detecting BPM and metadata =="

# Use `python3 -m pip` so we install into the same python3 that runs the
# detection below (a bare `pip` may be missing or belong to another python).
# Try a --user install first (works on macOS's system python, whose pip is
# too old to know --break-system-packages), then fall back for Homebrew-style
# externally-managed pythons.
py_install() {
  python3 -m pip install -q --user "$1" 2>/dev/null \
    || python3 -m pip install -q --break-system-packages "$1"
}
python3 -c "import librosa" >/dev/null 2>&1 || py_install librosa
python3 -c "import mutagen" >/dev/null 2>&1 || py_install mutagen

META_FILE="$(mktemp)"

python3 - "$INPUT" "${GETSONGBPM_API_KEY:-}" "$META_FILE" <<'PYEOF'
import sys, warnings, json, urllib.request, urllib.parse, shlex, re
warnings.filterwarnings("ignore")

path = sys.argv[1]
api_key = sys.argv[2] if len(sys.argv) > 2 else ""
meta_file = sys.argv[3]

def normalize(s):
    # Strip punctuation (apostrophes, periods, etc.) that trips up exact
    # search matching, e.g. "Jennifers body" vs "Jennifer's Body".
    return re.sub(r"[^\w\s]", "", s).strip() if s else s

def strip_suffixes(s):
    # Drop parenthetical/bracketed suffixes like "(Club Mix)", "(Radio Edit)",
    # "[Remastered]", "(feat. X)" that often aren't in the canonical DB title.
    if not s:
        return s
    return re.sub(r"\s*[\(\[][^\)\]]*[\)\]]\s*", " ", s).strip()

def getsongbpm_search(api_key, type_, lookup, timeout=10):
    url = "https://api.getsong.co/search/?" + urllib.parse.urlencode({
        "api_key": api_key, "type": type_, "lookup": lookup, "limit": 5
    })
    with urllib.request.urlopen(url, timeout=timeout) as resp:
        return json.load(resp)

# Existing tag metadata (title/artist), if embedded in the file
title, artist = None, None
try:
    from mutagen import File
    f = File(path, easy=True)
    if f:
        title = (f.get("title") or [None])[0]
        artist = (f.get("artist") or [None])[0]
except Exception:
    pass

bpm = None
bpm_source = None

# 1) Try an online lookup via GetSongBPM if we have both a known title/artist
#    and an API key (https://getsongbpm.com/api - free, requires signup)
if title and artist and api_key:
    norm_title, norm_artist = normalize(title), normalize(artist)
    try:
        # Attempt 1: combined title+artist search (as-tagged)
        data = getsongbpm_search(api_key, "both", f"song:{title} artist:{artist}")
        results = data.get("search")

        # Attempt 2: same, but with punctuation stripped (handles missing
        # apostrophes etc. in file tags vs. the canonical title)
        if not (isinstance(results, list) and results) and (norm_title != title or norm_artist != artist):
            data = getsongbpm_search(api_key, "both", f"song:{norm_title} artist:{norm_artist}")
            results = data.get("search")

        # Attempt 3: title-only search, accept a result only if its artist
        # loosely matches our tag's artist (avoids grabbing the wrong song)
        if not (isinstance(results, list) and results):
            data = getsongbpm_search(api_key, "song", norm_title)
            candidates = data.get("search")
            if isinstance(candidates, list):
                for c in candidates:
                    c_artist = normalize((c.get("artist") or {}).get("name") or "")
                    if c_artist.lower() == norm_artist.lower():
                        results = [c]
                        break

        # Attempt 4: strip "(Club Mix)"/"(Radio Edit)"/"[Remastered]"-style
        # suffixes and retry title-only, e.g. "One More Time (Club Mix)"
        # doesn't exist as a distinct DB entry from "One More Time".
        if not (isinstance(results, list) and results):
            stripped_title = normalize(strip_suffixes(title))
            if stripped_title and stripped_title != norm_title:
                data = getsongbpm_search(api_key, "song", stripped_title)
                candidates = data.get("search")
                if isinstance(candidates, list):
                    for c in candidates:
                        c_artist = normalize((c.get("artist") or {}).get("name") or "")
                        if c_artist.lower() == norm_artist.lower():
                            results = [c]
                            break

        if isinstance(results, list) and results and results[0].get("tempo"):
            bpm = int(round(float(results[0]["tempo"])))
            bpm_source = "GetSongBPM lookup"
        else:
            print(f"(No GetSongBPM match for '{title}' by '{artist}')")
    except Exception as e:
        print(f"(Online BPM lookup failed: {type(e).__name__}: {e})")

# 2) Fall back to local audio analysis if no online match
if bpm is None:
    import signal as _signal

    class _TimeoutError(Exception):
        pass

    def _on_timeout(signum, frame):
        raise _TimeoutError("local BPM analysis timed out (likely a corrupted/slow-decoding file)")

    try:
        # Guard against corrupted MP3s that make the decoder hang instead
        # of raising cleanly (seen with mpg123 "dequantization failed").
        _signal.signal(_signal.SIGALRM, _on_timeout)
        _signal.alarm(60)

        # Compat shim: recent scipy versions removed the deprecated
        # scipy.signal.{hann,hamming,blackman,...} aliases that older
        # librosa/resampy code still calls directly.
        import scipy.signal
        import scipy.signal.windows as _sig_windows
        for _name in ("hann", "hamming", "blackman", "bartlett", "kaiser"):
            if not hasattr(scipy.signal, _name) and hasattr(_sig_windows, _name):
                setattr(scipy.signal, _name, getattr(_sig_windows, _name))

        import librosa
        y, sr = librosa.load(path, sr=None, mono=True)
        tempo, _ = librosa.beat.beat_track(y=y, sr=sr)
        # Newer librosa returns tempo as a 1-element array, which numpy 2.x
        # won't convert with float() directly.
        import numpy as np
        bpm = int(round(float(np.asarray(tempo).ravel()[0])))
        bpm_source = "local estimate (librosa, can be off - especially half/double time)"
    except Exception as e:
        print(f"(Local BPM detection failed: {e})")
    finally:
        _signal.alarm(0)

# SP-1 stem loader only accepts BPM in the 30-300 range. If a bad detection
# lands outside that (common librosa failure mode: half/double time), clamp
# it into range rather than handing the loader a value it won't accept.
if bpm is not None and not (30 <= bpm <= 300):
    clamped = min(max(bpm, 30), 300)
    print(f"(Detected BPM {bpm} is outside SP-1's 30-300 range, clamping to {clamped})")
    bpm = clamped
    bpm_source = (bpm_source or "") + " [clamped to valid range]"

print("----------------------------------------")
if bpm:
    print(f"Detected BPM:   {bpm}  [{bpm_source}]")
    if bpm_source and "local estimate" in bpm_source:
        print(f"                (sanity check: could actually be half-time ~{round(bpm/2)}")
        print(f"                 or double-time ~{bpm*2} - local estimation often confuses these)")
else:
    print("Detected BPM:   unknown (defaults to 80 in stem loader)")
print(f"Title (tag):    {title if title else 'not found in file metadata'}")
print(f"Artist (tag):   {artist if artist else 'not found in file metadata'}")
print("----------------------------------------")
if not api_key:
    print("Tip: set GETSONGBPM_API_KEY (free key from https://getsongbpm.com/api)")
    print("to look up real BPM for known songs instead of relying on estimation.")
print("Enter title/artist/BPM manually in the stem loader web UI.")

# Write machine-readable metadata for the shell script to pick up (used to
# name the final output file: $artist-$songtitle-$bpm-stem.wav)
with open(meta_file, "w") as f:
    f.write(f"BPM={bpm if bpm else 80}\n")
    f.write(f"ARTIST={shlex.quote(artist if artist else 'Unknown')}\n")
    f.write(f"TITLE={shlex.quote(title if title else 'Unknown')}\n")
PYEOF

# shellcheck disable=SC1090
source "$META_FILE"
rm -f "$META_FILE"

# Trim leading/trailing whitespace without re-parsing quote characters.
# (xargs does this too, but chokes on literal apostrophes/quotes in tag
# text - e.g. "Robert De Niro' waiting" - with "unterminated quote".)
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Filesystem-safe versions (strip slashes/quotes, collapse whitespace to underscores, lowercase)
SAFE_ARTIST="$(trim "$(echo "$ARTIST" | tr -d "\"'\`" | tr '/' '-' | tr -s ' ' '_' | tr '[:upper:]' '[:lower:]')")"
SAFE_TITLE="$(trim "$(echo "$TITLE" | tr -d "\"'\`" | tr '/' '-' | tr -s ' ' '_' | tr '[:upper:]' '[:lower:]')")"
# Preserve album/playlist ordering: if the filename starts with a track
# number ("01 Rio", "1. Rio", "03 - Hungry Like the Wolf"), split it off and
# prefix it to the final name (zero-padded, so 1 -> 01 and files sort right).
TRACKNUM=""
NAME_NO_NUM="$TRACKNAME"
TRACKNUM_RE='^([0-9]{1,3})[[:space:]._)-]+(.+)$'
if [[ "$TRACKNAME" =~ $TRACKNUM_RE ]]; then
  TRACKNUM="$(printf '%02d' "$((10#${BASH_REMATCH[1]}))")"
  NAME_NO_NUM="${BASH_REMATCH[2]}"
fi

SAFE_TRACKNAME="$(trim "$(echo "$NAME_NO_NUM" | tr -d "\"'\`" | tr '/' '-' | tr -s ' ' '_' | tr '[:upper:]' '[:lower:]')")"

# Fall back to the original filename instead of "unknown" for any piece
# that had no tag data, rather than baking literal "unknown" into the name.
if [ "$ARTIST" = "Unknown" ] && [ "$TITLE" = "Unknown" ]; then
  FINAL_NAME="${SAFE_TRACKNAME}-${BPM}BPM-stem.wav"
elif [ "$ARTIST" = "Unknown" ]; then
  FINAL_NAME="${SAFE_TRACKNAME}-${SAFE_TITLE}-${BPM}BPM-stem.wav"
elif [ "$TITLE" = "Unknown" ]; then
  FINAL_NAME="${SAFE_ARTIST}-${SAFE_TRACKNAME}-${BPM}BPM-stem.wav"
else
  FINAL_NAME="${SAFE_ARTIST}-${SAFE_TITLE}-${BPM}BPM-stem.wav"
fi
if [ -n "$TRACKNUM" ]; then
  FINAL_NAME="${TRACKNUM}-${FINAL_NAME}"
fi

# -------------------------------------------------------------------------

echo ""
echo "== Step 2/$STEPS: Separating stems with Demucs ($DEMUCS_MODEL) =="
"${DEMUCS_CMD[@]}" "${DEMUCS_ARGS[@]}" -o "$OUTBASE" "$INPUT"

# Demucs always nests output as <out>/<model>/<track>/<stem>.wav
MODEL_DIR="$OUTBASE/$DEMUCS_MODEL"
STEM_DIR="$MODEL_DIR/$TRACKNAME"

if [ ! -d "$STEM_DIR" ]; then
  echo "Error: expected stem output folder not found at $STEM_DIR"
  echo "Check the Demucs output above for the actual folder name."
  exit 1
fi

if [ "$SEPARATE" -eq 1 ]; then
  # Export the raw Demucs stems as individual files into a per-track folder,
  # named like the single-file output: <base>-vocals.wav, <base>-drums.wav,
  # <base>-bass.wav, <base>-instrument.wav (Demucs calls that one "other").
  BASE_NAME="${FINAL_NAME%-stem.wav}"
  TRACK_OUT="$OUTBASE/$BASE_NAME"
  mkdir -p "$TRACK_OUT"

  MISSING=0
  for pair in vocals:vocals drums:drums bass:bass other:instrument; do
    src="$STEM_DIR/${pair%%:*}.wav"
    if [ -f "$src" ]; then
      mv "$src" "$TRACK_OUT/${BASE_NAME}-${pair#*:}.wav"
    else
      echo "Warning: expected stem not found: $src"
      MISSING=1
    fi
  done

  echo ""
  if [ "$MISSING" -eq 0 ]; then
    rmdir "$STEM_DIR" 2>/dev/null || true
    rmdir "$MODEL_DIR" 2>/dev/null || true
    echo "Done. Stems in: $TRACK_OUT"
    echo "Load them via https://stemtape.com/device"
  else
    echo "Done, but some stems were missing. Check $STEM_DIR and $TRACK_OUT."
    exit 1
  fi
  exit 0
fi

echo ""
echo "== Step 3/3: Encoding SP-1-compatible file with sp1-merge =="
echo "Stems folder: $STEM_DIR"
echo ""

# sp1-merge prompts interactively for "folder path (q to quit):", processes
# it, then loops back asking for another folder (it supports batch runs).
# Feed it our folder, then "q" to quit cleanly once that one finishes —
# without the q it spins in a fast empty-read loop once stdin hits EOF.
printf '%s\nq\n' "$STEM_DIR" | sp1-merge

# sp1-merge writes its output as "<stems folder name>.wav" inside that same
# folder (e.g. ".../01 Rio/01 Rio.wav" for a "01 Rio" stems folder).
OUTPUT_FILE="$STEM_DIR/${TRACKNAME}.wav"

echo ""
if [ -f "$OUTPUT_FILE" ]; then
  # Clean up intermediate files now that the merge succeeded: the raw
  # Demucs stems and any leftover sp1-merge temp files.
  rm -f "$STEM_DIR/vocals.wav" "$STEM_DIR/drums.wav" "$STEM_DIR/bass.wav" "$STEM_DIR/other.wav" "$STEM_DIR"/*.sp1tmp.flac 2>/dev/null

  # Flatten the output: Demucs always nests per-track output under
  # <model>/<track>/, but there's no need to keep the final file buried in
  # there once it's the only thing left. Move it up into the output folder
  # and remove the now-empty per-track (and per-model, if empty) folders.
  FINAL_PATH="$OUTBASE/$FINAL_NAME"
  mv "$OUTPUT_FILE" "$FINAL_PATH"
  rmdir "$STEM_DIR" 2>/dev/null || true
  rmdir "$MODEL_DIR" 2>/dev/null || true

  echo "Done. Final file: $FINAL_PATH"
else
  echo "Done, but couldn't find sp1-merge's output at $OUTPUT_FILE to rename."
  echo "Check $STEM_DIR and rename it manually to: $FINAL_NAME"
  echo "(Leaving intermediate stem files in place since the merge may not have succeeded.)"
fi
echo "Load it via https://solderless.engineering/stemloader/"
