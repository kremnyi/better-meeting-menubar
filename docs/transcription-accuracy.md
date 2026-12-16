# Local transcription accuracy

Parakeet v3 made **4.1% fewer word errors** on four English meetings held back
for the final check. On two sets of shuffled Ukrainian, Russian and English
speech, it made **111 errors instead of 313** over 1,575 reference words, a
64.5% reduction. The results do not establish a 100-fold reduction in errors.
These checks predate Parakeet Ultra, the default model now, and do not measure it.

For calls, choose **Parakeet** and **Record audio-only**. This gives
the app separate system and microphone tracks. To fix a recurring name,
use **Transcription → Vocabulary**. See [the examples](../README.md#improving-a-transcript).

## Complete meetings

The [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/) includes
four-person meetings with interruptions and overlapping speech. We used the
single mixed headset recording in each case. Each error is one inserted,
deleted or substituted word. Lower is better.

| AMI session | Reference words | Original errors | Revised errors |
|---|---:|---:|---:|
| EN2002a | 8,015 | 2,680 | 2,504 |
| ES2004a | 2,809 | 498 | 496 |
| IS1009a | 2,079 | 458 | 468 |
| TS3003a | 2,667 | 422 | 416 |
| EN2002b | 6,388 | 2,032 | 1,874 |
| ES2004b | 7,156 | 1,201 | 1,119 |
| IS1009b | 6,390 | 1,140 | 1,061 |
| TS3003b | 5,066 | 734 | 727 |
| EN2002c | 11,264 | 3,154 | 2,970 |
| ES2004c | 7,374 | 1,200 | 1,200 |
| IS1009c | 4,667 | 746 | 708 |
| TS3003c | 4,806 | 794 | 775 |
| **Final four sessions only** | **28,111** | **5,894** | **5,653** |

The first eight sessions helped diagnose errors. In TS3003b, quiet audio
at the end used to change how earlier speech was decoded. The fix limits
that change to the affected parts. IS1009a still had ten extra insertions.
Eight new words in that recording precede the start of the reference at
54.95 seconds. The full-file comparison counts them as insertions.

The four sessions ending in `c` total 162 minutes. Their combined word
error rate fell from **21.0% to 20.1%**. The revised transcripts omitted
396 fewer words, substituted 57 more and inserted 98 more. One session
had the same total error count. This check measures words. It does not
score who spoke or whether a decision was understood correctly.

## Speech recordings

Both versions received the same audio and no vocabulary hints. Some rows
reuse speech in different conditions. The first two sets are disjoint.

| Parakeet v3 input | Reference words | Original errors | Revised errors |
|---|---:|---:|---:|
| Set A, 36 shuffled clips, 12 per language | 824 | 141 | 53 |
| Set B, 36 additional shuffled clips, 12 per language | 751 | 172 | 58 |
| 54 clips alternating languages, in two recordings | 1,077 | 283 | 66 |
| The same 54 clips grouped by language | 1,077 | 71 | 71 |
| 47 more clips used to diagnose dropped phrases | 918 | 159 | 61 |
| Three English recordings at their original levels | 139 | 1 | 1 |
| The same recordings with the middle one 35 dB quieter | 139 | 23 | 1 |

The multilingual audio comes from [Google FLEURS](https://huggingface.co/datasets/google/fleurs/tree/70bb2e84b976b7e960aa89f1c648e09c59f894dd)
under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The clips
contain read speech. They were concatenated without adding pauses, then
converted to 16 kHz mono PCM. They do not measure conversational interruptions,
microphone echo or speaker identification. Set A was first scored after
the initial pause and gain changes. Set B was held back until after the
continuous speech and recovery changes.

On set A, **Whisper Large v3 Turbo** made 305 errors at baseline (37.0%),
83 in the first revised run (10.1%) and 70 in the final check (8.5%).
The baseline omitted 196 words and inserted two. The revised runs omitted
six and ten words and inserted 17 and five, respectively. The counts varied
between runs, and both added more words than the baseline. On a separate
45-second quiet noise sample and on digital silence, the final Whisper
transcripts were empty.

The English level check used the three public recordings shipped with
[FluidAudio](https://github.com/FluidInference/FluidAudio/tree/v0.17.7/Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures).
The reference was transcribed by ear before scoring. The clips play in filename
order with one second of silence between them.

## Overlapping speech

In a second check with the first two human recordings from FluidAudio,
the second track started 3.5 seconds later and was 30 dB quieter. At 48 kHz
and 128 kbps AAC per track, Parakeet found **seven of seven** reference
phrases, up from three. The four it used to miss were all on the quieter
track. The check used “share our research”, “validate your findings”,
“polite follow up”, “all the improvements”, “state of the software”,
“is it stable” and “cutting a release”. This measures phrase recovery
on an artificial overlap of real speech.

Two macOS voices read different English scripts. The second started 3.5
seconds after the first. The 122 reference words follow sentence
start time. Both audio tracks were enabled. The original Parakeet transcript
had 75 errors at normal levels and 52 with the microphone 32 dB quieter.
The revised version had zero in both cases. These are two controlled mixes
of the same synthetic voices. Exact words in these mixes do not imply
perfect timing, punctuation or speaker labels.

With the same voices in a mixed screen recording plus a microphone file,
the original output had 24 word errors at normal levels and 25 with the
quieter microphone. The revised output had zero in these two cases. A
control with identical speech on both inputs did not duplicate the speech.

## Spelling corrections

On a 47-word synthetic English example with product names and personal
names, Parakeet made five errors in both versions without vocabulary.
Supplying the names and explicit corrections for known
mishearings reduced the count to two. The remaining difference was
“sign into” versus “sign in to”. Corrections are literal and can change
a correct word if the same spelling has more than one meaning.

## How to compare builds

The baseline was commit `a964c10`. The comparison used an M1 Pro Mac,
macOS 15.8.3, the same local model files and the existing
`testCompareEnginesOnRealAudio` check. See [Contributing](../CONTRIBUTING.md)
for the input and phrase checks. The phrase checks alone do not measure word
error rate. For each engine report, remove the header and timestamps, lowercase
the text and keep runs of Unicode letters and numbers. Apply the same steps to
the independent reference. Divide word edit distance by the reference word
count. These figures used JiWER 4.0.0. Spoken and written forms of numbers
can count as different words.

For the meeting check, use the complete `Mix-Headset.wav` for each session
from the [AMI audio mirror](https://huggingface.co/datasets/FluidInference/ami-corpus-mirror/tree/722d8891643e1e4dc62cfd0d198fa05a1646c3cc/sdm).
Use the [AMI manual annotations v1.6.2](https://groups.inf.ed.ac.uk/ami/download/)
under CC BY 4.0. Take the timed `w` elements in `words/<session>.<speaker>.words.xml`
for speakers A through D. Exclude punctuation and sort by start time,
speaker and file order. Keep hesitations and repeated words. This ordering
can penalize correct words when two people speak at once.

To reproduce the shuffled samples, use the FLEURS test archives in
`uk_ua`, `ru_ru`, `en_us` order. Exclude all sentence IDs from complete WAV
files in the first 16 MiB of each compressed archive. In archive order take
the next 12 distinct sentence IDs per language, excluding IDs already taken
in any language. Shuffle the resulting list with Python
`random.Random(503).shuffle` for set A. For set B, exclude the first
32 MiB instead of 16 MiB and use seed 1207. Use the fourth column of
each test TSV as the reference, matched by filename.

All recognition ran locally. No private meetings were used. Separate tracks,
additional language passes and retries can increase processing time and
memory use. A screen recording already contains mixed audio, so recovery
depends on the microphone file and a reliable time alignment. Check names,
numbers and decisions against the recording.
