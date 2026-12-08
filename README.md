# sp1-prep

One-command prep tool for loading songs onto the [Teenage Engineering SP-1 stem player](https://solderless.engineering/stemloader/help/).

It runs [Demucs](https://github.com/adefossez/demucs) to split a track into 4 stems (vocals, drums, bass, other) and looks up (or estimates) the song's BPM. It then outputs one of two formats, depending on which loader you use:

- **Single file (default)** — [sp1-merge](https://github.com/softmodded/sp1-merge) encodes the stems into one SP-1-compatible 8-channel WAV, ready to drag into the [solderless SP-1 stem loader](https://solderless.engineering/stemloader/).
- **Separate stems (`-s`)** — four individual WAVs (vocals, drums, bass, instrument), ready for the [Stem Tape uploader](https://stemtape.com/device), which takes each stem as its own file.

## Requirements

- `python3` with `pip`
- [`demucs`](https://github.com/adefossez/demucs) on your `PATH` (e.g. `uv tool install demucs` or `pipx install demucs`)
- [`sp1-merge`](https://github.com/softmodded/sp1-merge) built/installed and on your `PATH` (only for the default single-file output)
- `librosa` and `mutagen` — installed automatically on first run if missing

## Usage

```
./sp1-prep.sh "/path/to/song.mp3"
```

Output goes into a `sp1_output` folder next to the input file by default. Pass a second argument to override that:

```
./sp1-prep.sh "/path/to/song.mp3" "/some/other/output/dir"
```

To process a whole folder of tracks, use `./sp1-prep-batch.sh "/path/to/folder"` (add `-r` to include subfolders).

If a filename starts with a track number (`01 Rio.mp3`, `1. Rio.mp3`, `03 - Rio.mp3`), the number is kept as a zero-padded prefix on the output (`01-duran_duran-rio-137BPM-stem.wav`), so processed files stay in album order.

### Separate stem files (for Stem Tape)

Pass `-s` / `--separate` to skip the SP-1 encode and get the four stems as individual WAVs instead, for loaders like [Stem Tape](https://stemtape.com/device) that take each stem separately (`sp1-merge` isn't needed in this mode):

```
./sp1-prep.sh -s "/path/to/song.mp3"
./sp1-prep-batch.sh -s "/path/to/folder"
```

Each track gets its own folder in the output directory, e.g. `sp1_output/duran_duran-rio-137BPM/` containing `duran_duran-rio-137BPM-vocals.wav`, `-drums.wav`, `-bass.wav`, and `-instrument.wav` (Demucs' "other" stem).

The files are 44.1 kHz / 16-bit WAVs, which is what Stem Tape accepts. Drop each one into its matching slot (Vocal, Drums, Bass, Instrument). Stem Tape detects tempo itself and limits song titles to 32 characters.

### Demucs options

Set these env vars to tune stem separation:

- `DEMUCS_MODEL` — Demucs model to use (default `htdemucs`). `htdemucs_ft` is higher quality but about 4x slower. It has to be a 4-stem model (vocals/drums/bass/other), so `htdemucs_6s` won't work.
- `DEMUCS_DEVICE` — force a device: `cpu`, `mps` (Apple Silicon GPU), or `cuda`. By default Demucs uses CUDA if available, otherwise CPU.

```
DEMUCS_MODEL=htdemucs_ft DEMUCS_DEVICE=mps ./sp1-prep.sh "/path/to/song.mp3"
```

The model is downloaded automatically the first time you use it.

## BPM detection

The SP-1 stem loader needs a BPM per song. This script tries, in order:

1. **Online lookup** via the [GetSongBPM API](https://getsongbpm.com/api) (free, requires your own API key), using the song's title/artist tags if present in the file.
2. **Local audio signature detection**, if no online match is found: `librosa`'s beat tracker analyzes the track's own onset/rhythm signature to estimate tempo directly from the waveform, no tags or internet required. This can be inaccurate (particularly half/double-time errors), so double-check it for songs you know.

To enable the online lookup, get a free API key from [getsongbpm.com/api](https://getsongbpm.com/api) and export it before running:

```
export GETSONGBPM_API_KEY=your_key_here
./sp1-prep.sh "/path/to/song.mp3"
```

BPM data provided by [GetSongBPM.com](https://getsongbpm.com).

## Credits

- [solderless](https://solderless.engineering/) — SP-1 stem loader and file format docs
- [softmodded/sp1-merge](https://github.com/softmodded/sp1-merge) — stem encoder CLI
- [Stem Tape](https://stemtape.com/device) — separate-stem SP-1 uploader
- [adefossez/demucs](https://github.com/adefossez/demucs) — stem separation
- [GetSongBPM](https://getsongbpm.com) — BPM lookups

## License

Apache 2.0, see [LICENSE](LICENSE).
