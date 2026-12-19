# MP3 → AAC and Opus on macOS

Run `bash experiments/aac/run.sh` from the repository root with stereo MP3 files
in `.tmp/audio_tmp/`. Requires Xcode with the macOS 26 SDK or newer and macOS 26+,
Python 3.9+ and ffmpeg on PATH.
The script builds an optimized Swift executable from the current Koro sources.
The temporary copy of AudioPreparation.swift drops two imports because their
sources compile into the same module. Run outside a restricted sandbox if the
system AAC encoder returns OSStatus 1718449215.

Open [listen.html](listen.html) locally after the run. Choose a recording,
press play and use 1–9 and A–H to switch at the current position. Switching reloads
the media and may briefly interrupt playback. Original MP3s stay in place.

## Swift baseline

The benchmark processes files shortest first, sequentially in fixed order.
Each run replaces the numbered M4A files and [results.csv](outputs/results.csv)
in the ignored outputs directory. Times are wall seconds from opening the
conversion path through finalizing the M4A, excluding output inspection.
Each row records one observation. Repeat runs to assess small differences.
There is no trimming, tempo change, speech synthesis or alignment.

| Mode | Path |
| --- | --- |
| koro | AlignmentAudioPreparation.prepare with composition |
| direct | AudioConverter.convert with the audiobook profile |
| export | AVAssetExportSession with Apple M4A preset and automatic bitrate |
| file | AVAudioFile read/write, 32768 frames per buffer, High |
| medium | Same as file with Medium |
| mono | Same as file, averaging L and R before encoding |

Except for export, all modes request AAC at 96 kb/s and the input sample rate.
Actual bitrates can differ. For a bitstream comparison excluding container
metadata, run `ffmpeg -v error -i FILE.m4a -c:a copy -f hash -` on each output.

## Core Audio profiles

The second stage runs `python3 experiments/aac/profiles.py`. This can also
be repeated separately if the inputs from the Swift run are unchanged.
It reads the input order from outputs/inputs.js. Both codecs use macOS
afconvert, including decoding, channel conversion and resampling. Times
include launching afconvert and exclude afinfo checks and preview remuxing.
Compare profiles within this stage to isolate the effect of settings.
The Swift Koro baseline uses a different conversion path.

| Codec | Rate (kHz) | Target (kb/s) | Channels |
| --- | --- | --- | --- |
| AAC | Original | 96 | Stereo |
| AAC | Original, 32, 24 | 64 | Mono |
| AAC | 24 | 48 | Mono |
| AAC | 16 | 32 | Mono |
| Opus | 48 | 32, 48, 64 | Mono |
| Opus | 48 | 96 | Stereo |

[profiles.csv](outputs/profiles.csv) records native file sizes in bytes
(M4A for AAC, CAF for Opus), rates, channel counts and durations. The script
checks these against requested settings and source duration (100 ms tolerance).
Opus listening copies are remuxed with ffmpeg into Ogg without re-encoding.
Their file sizes and remux times are separate columns. Browser seeking and
container padding can differ slightly from native playback. Use the CAF
files for native playback and alignment tests.
