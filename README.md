# Video Smush

A tiny macOS app that compresses a pile of videos and joins them into one file.

Built for screen recordings: tools like CleanShot capture at 120 fps and full Retina
resolution, producing 250 MB files for ten minutes of mostly-static UI. Video Smush
turns those into ~15 MB without the text going soft.

![Video Smush](docs/screenshot.png)

## What it does

- **Drag in any number of videos** — they're compressed and concatenated into one file.
- **Order is the join order**, top to bottom. Drag to reorder, or sort by name
  (which puts timestamped screen recordings in chronological order).
- **Lossless join.** Every clip is re-encoded to one common canvas first, so the final
  concatenation is a stream copy — no clip pays for a second compression generation.
- **Size cap.** Ask for "under 20 MB" and it switches to two-pass VBR and hits it.
- **Compress-separately mode** when you don't want them joined.
- **Parallel encoding**, 1–6 clips at a time.
- **Black out sensitive text** — card numbers, expiry dates, security codes, phone
  numbers, emails, names and addresses are found by on-device OCR and covered with
  solid boxes.
- **Your own details, covered every time.** Put a name or a number on the
  [always list](#things-covered-in-every-video) and it is blacked out in every video
  from then on, with no flag to remember.
- **Mark anything else by hand.** Drag rectangles over a frame of the clip and they are
  covered for its whole length — no recognition involved, so there is nothing to fail to
  recognise.

Typical result on a 120 fps Retina screen recording: **250 MB → 15 MB**, around 94% smaller,
with UI text still crisp. Most of the saving comes from the frame rate — screen content
gains nothing from 120 fps.

## Requirements

- macOS 13+
- [ffmpeg](https://ffmpeg.org) on `PATH` (`brew install ffmpeg`)

## Build

```sh
./build.sh
cp -R "build/Video Smush.app" /Applications/
```

The app is ad-hoc signed, so the first launch needs **right-click → Open** to get past
Gatekeeper. After that it opens normally.

## Settings

The window is two panels. **Output** is everything that changes the size or quality of
the picture; **Privacy** is everything that takes something out of it. They are
independent — black out without compressing, compress without blacking out, or both in
one pass.

### Output

| Setting | Default | Notes |
|---|---|---|
| Mode | Join into one video | Or compress each clip separately |
| Compress | on | Off keeps the original size, frame rate and quality — black out without shrinking |
| Width | 1920 | Height is derived from the first clip's aspect ratio |
| Frames | 30 | Screen recordings gain nothing above this |
| Quality (CRF) | 26 | Lower = better; 18–32 range. Ignored while a size cap is set |
| Cap size | off | Switches to two-pass VBR to land under the given MB |
| Parallel | 2 | Clips encoded simultaneously |

### Privacy

| Setting | Default | Notes |
|---|---|---|
| Black out | off | Turns the scan on. The categories beside it are what it covers |
| Cover | all | Card #, Expiry, CVV, Phone, Email, Name, Address, Text |
| Scan | 4 | Frames inspected per second of video |
| Keep covered | off | Hold each region from first sight to the end of the clip |
| Check result | on | Read the finished file back and report anything still legible |
| Regions | none | Rectangles drawn by hand — covered whether or not **Black out** is on |

Anything on the [always list](#things-covered-in-every-video) is covered on every run,
whatever these say. When the list is not empty the Privacy panel says how many items are
on it, next to **Black out**.

## CLI

The same binary runs headless:

```sh
"/Applications/Video Smush.app/Contents/MacOS/VideoSmush" --cli \
  --out combined.mp4 --max-mb 20 --jobs 2 clip1.mp4 clip2.mp4
```

| Flag | Meaning |
|---|---|
| `--out NAME` | Output filename (join mode) |
| `--dir PATH` | Output directory (default: Desktop) |
| `--width N` / `--fps N` | Output geometry |
| `--crf N` | Quality, 18–32 |
| `--max-mb N` | Size ceiling; enables two-pass |
| `--jobs N` | Clips encoded in parallel |
| `--separate` | Compress each clip, don't join |
| `--no-compress` | Keep the original size, frame rate and quality |
| `--redact-only` | Black out without compressing (`--redact --no-compress`) |
| `--redact` | Black out every sensitive category |
| `--redact-types L` | Comma list: `card,exp,cvv,phone,email,name,address,text` |
| `--text S` | Cover this exact string wherever it is read |
| `--redact-fps N` | Frames inspected per second (default 4) |
| `--redact-hold S` | Extra seconds of cover either side of a hit (default 0.4) |
| `--redact-pad F` | Fraction of the canvas added around every box (default 0.008) |
| `--redact-sticky` | Once something is found, keep it covered to the end of the clip |
| `--redact-every-frame` | Read every sampled frame, even ones identical to the last |
| `--box X,Y,W,H` | Black out a rectangle yourself, in source pixels, for the whole clip |
| `--box X,Y,W,H,A,B` | The same, covered only from A to B seconds |
| `--still N` | Write the frame at N seconds as a PNG, to measure boxes against |
| `--thorough` | Read every frame at both of Vision's recognition levels and take the union (the default) |
| `--quick` | Accurate level only — faster, and misses the handful the fast level alone finds |
| `--no-verify` | Skip reading the finished file back |
| `--always` | Show the strings covered in every video |
| `--always-add S` | Add one to that list |
| `--always-remove S` | Take one off it |
| `--no-always` | Ignore the list for this run |
| `--sticky-text` | Hold hits from `--text` to the end of the clip too |
| `--no-sticky-text` | Stop holding always-list hits to the end of the clip |
| `--patch-repairs` | Rebuild only the stretches a repair touches, rather than the whole file |

Exits non-zero on failure.

## Blacking out sensitive text

```sh
# black out and compress
"/Applications/Video Smush.app/Contents/MacOS/VideoSmush" --cli \
  --redact --out demo.mp4 screen-recording.mov

# black out and nothing else - same size, same frame rate, near-lossless
"/Applications/Video Smush.app/Contents/MacOS/VideoSmush" --cli \
  --redact-only screen-recording.mov
```

Compressing and blacking out are independent: run either on its own, or both in one
pass. Covering something up always means re-encoding — you cannot draw a box without
rewriting the pixels — but with compression off that re-encode keeps the clip's own
resolution and frame rate and runs at CRF 16, so the only thing that changes is the
parts you wanted gone. A size cap is ignored in that mode and says so in the log. With
one clip the scale and frame-rate filters are dropped entirely; with several, they are
still normalised to the first clip's geometry so the join can stay a stream copy.

Frames are sampled four times a second and read with Vision, macOS's on-device text
recognition — nothing leaves the machine. Matches become `drawbox` filters in the same
pass that scales and compresses, so covering costs no extra encode generation.

| Category | How it's recognised |
|---|---|
| Card numbers | 13–19 digits, any spacing, **validated with Luhn**, so order and reference numbers of the same length are left alone. A run that fails Luhn is still covered when it is printed in card groups (`4242 4242 4242 4242`) and starts with a real issuer prefix, or when the frame says a card is on screen — one OCR slip must not be the difference between covered and leaked. Also joins a number split across four separate form fields, matches masked forms (`•••• 4242`, "ending in 4242"), and IBANs validated with mod-97. |
| Expiry dates | `MM/YY` and `MM/YYYY` anywhere, plus a month/year sitting next to an "Expires" / "Valid thru" label. |
| Security codes | Only next to a `CVV` / `CVC` / `CSC` / "security code" label — beside it or on the line below. Three loose digits on their own are everywhere and blacking all of them out would ruin the video. |
| Phone numbers | North American formats and `+NN …` international, 10–15 digits, plus any digit run next to a "Phone" / "Mobile" / "Tel" label for the formats the patterns don't know. |
| Emails | Matched anywhere, with a stray space either side of the `@` tolerated. |
| Names | Have no shape of their own, so only next to a label that says one follows — `Name:`, `Cardholder`, `Ship to`, `Attn` — or on the line directly above a recognised street address, which is who the parcel is addressed to. |
| Addresses | Numbered street lines, `City, ST 12345`, PO boxes, a lone `Apt 4B` line, and UK and Canadian postcodes. The **whole line** is covered, plus up to two lines beneath a street hit — the city/state/zip under an address matches nothing on its own but identifies just as well. |

Vision is asked for its three best readings of each line, not just the top one: a card
number garbled in the first reading is often clean in the second, and the patterns that
validate themselves can be trusted to judge the alternatives.

A label only counts as a label when it looks like one — the whole of a short line, or a
word followed by a colon. Without that, prose like "may I share your name, email and
billing address with them?" reads as three form labels and blacks out whatever happens
to sit beside it.

Detections are tracked across frames, so a box that follows a moving or reflowing field
stays one region rather than flickering. Every region is listed in the log with its time
range, which is what you check before sharing the file. Frames that could not be decoded
are counted and reported, because an uninspected moment is an uncovered one.

### What it will and won't catch

The matching deliberately errs toward covering too much — an extra black box costs
nothing, a missed card number costs a great deal. Even so:

- **It only sees what it samples.** Text on screen for less than `scan fps` allows can
  fall between frames. Each hit is held for 0.4 s plus one sample interval either side,
  which covers the usual case; raise `--redact-fps` for fast-moving content.
- **It only sees what OCR reads.** Stylised fonts, low contrast, very small text, and
  heavily compressed source can all defeat recognition.
- **Security codes and names need their label.** An unlabelled three-digit field, or a
  name standing on its own in a sentence, is invisible to it.
- **Street patterns are US- and UK-centric.** US, UK and Canadian postcodes are matched;
  the street-number and PO-box patterns are the ones that travel furthest.
- **Boxes are opaque, not blurred.** Blur and pixelation are sometimes reversible; a
  filled box removes the pixels.

`--redact-sticky` ("Keep covered" in the app) trades a larger covered area for a much
stronger guarantee: every region stays blacked out from the moment it is first seen to
the end of the clip, so a field that scrolls behind a menu or is read on only one frame
cannot reappear uncovered. It is the right setting for a recording you are about to
publish.

**Watch the output before you share it.** This is a fast first pass, not a guarantee —
the detector fails quietly, and a video with black boxes on it looks finished whether or
not it is. Anything that matters should be covered by hand with **Regions → Mark…** or `--box`,
which does not depend on recognising anything.
Setting `VIDSMUSH_DEBUG_HITS=1` prints every match and the rule that produced it to
stderr, which is how you tell an over-eager pattern from a real one. It prints the
sensitive text itself, so keep it out of saved logs.

### Speed

Measured on a 17-minute 1920×1248 screen recording: **4:44 → 1:55**, with the scan going
from 215 s to about 46 s. Two changes did that, and several plausible ones did nothing.

- **Only the part of the screen that changed is read again.** A cursor moving or a caret
  blinking disturbs a handful of cells in a 128×128 thumbnail, and re-reading the whole
  screen for it is most of what a scan used to cost. On that recording, 66 of 102
  changed frames differed by 16 cells or fewer — a tenth of a percent of the picture.
  Those are now read as a horizontal band around what moved, with the rest of the
  previous frame's reading kept, and the whole screen is re-read every two dozen bands
  so the two cannot drift apart. Vision costs about 300 ms on a full screen and 75 ms on
  a small crop, so this is worth roughly what it sounds like.
- **Long clips are scanned by several copies of the binary at once.** Vision serialises
  text recognition inside a process — eight threads finished in exactly the time one
  thread would have taken — but not between processes: two scans running side by side
  cost the slower one 6% over having the machine to itself. A clip over 90 seconds is cut
  into stretches, handed to up to six workers, and their findings are folded back
  together. The stretches overlap by two seconds so nothing on screen across a boundary
  is seen as two halves and tracked as neither.
- **Identical frames are read once**, by the same 128×128 thumbnail. Frames of identical
  content differ by at most 1 grey level per cell while changing a single digit of a card
  number moves its cell by 17, so the tolerance has an order of magnitude of headroom
  either side. `--redact-every-frame` turns it off.
- **Frames come from ffmpeg**, already decimated to the sample rate, with the pipe
  doubling as back-pressure.

Things that looked promising and were not, so they are not worth trying again:

| Idea | Result |
|---|---|
| AVAssetReader instead of ffmpeg for frames | Identical, to within a second. Decode was never the bottleneck |
| Skipping static runs using packet sizes | Keyframes land every 8 s, and over 8 s of a real recording *something* always moves, so every run was dirty and 74% of the file still got walked |
| Lowering the OCR resolution | 2560 vs 1200 is 19.6 s vs 18.2 s. Vision scales with content, not pixels |
| Vision revision 2 instead of 3 | Identical |
| The `h264_videotoolbox` hardware encoder | *Slower* — 20.5 s against 7.8 s. x264 across all cores beats the rate-limited hardware block |
| The `.fast` recognition level | 6.3× quicker and loses every email, name and address. It is used only as a second opinion when checking a finished file |

What is left is roughly 46 s of scanning and 68 s of encoding on a 17-minute clip, both
near what the machine will do. Scanning gets 40% of the progress bar.

## Things covered in every video

The detector guesses at what looks sensitive. Some things you already know: your own
name, your own number, the address on your own invoices. Those go in a list and are
covered in every video this app touches, without a flag and without being remembered.

```sh
VideoSmush --cli --always-add "Jane Doe"
VideoSmush --cli --always-add "415-555-0142"
VideoSmush --cli --always                    # show the list
VideoSmush --cli --always-remove "Jane"     # take one off
```

The list lives in `~/.config/vidsmush/always.txt`, one string per line, `#` for
comments, readable only by you — it is personal data, so it is a file in your home
rather than anything in this repository. Edit it by hand if that is easier.

Anything on it is covered whether or not `--redact` was asked for: a run with no
redaction flags at all still scans for these, which is the whole point. Compression,
joining and everything else behave as they always did. `--no-always` skips the list for
one run.

### The env file

The same strings can come from an env file instead, which is the better home for them if
you work in a clone of this repository: `.env` is in `.gitignore`, so the values sit
beside the code that reads them and still cannot be committed by accident. Copy
[`.env.example`](.env.example) to `.env` and fill it in:

```sh
VIDSMUSH_ALWAYS="Jane Doe|415-555-0142"
```

Entries are separated by `|`, because a name has spaces in it and a phone number has
most of the other punctuation. Both sources are read and merged, so a string in one, the
other, or both is covered exactly once.

`.env` is looked for in the working directory and then in `~/.config/vidsmush/`, or
wherever `VIDSMUSH_ENV` points. An app launched from Finder has no useful working
directory, so the config directory is the one that serves the GUI:

```sh
cp .env.example ~/.config/vidsmush/.env && chmod 600 ~/.config/vidsmush/.env
```

Exporting `VIDSMUSH_ALWAYS` directly works too and takes precedence over any file. The
file is read by the process rather than exported into its environment, because `ps -E`
will show a process's environment to whoever owns it, and these are the strings whose
whole point is not to be seen.

`--always` lists both sources and says which is which. `--always-add` and
`--always-remove` only ever write to `always.txt` — the env file is yours to edit where
it lives.

Matching is deliberately forgiving:

- **Case is ignored** and **spacing is flexible**, so `Jane Doe` covers
  `jane  doe` across however many spaces OCR decided to read.
- **A string that is mostly digits is matched on its digits alone**, whatever is
  printed between them — `415-555-0142` also covers `(415) 555-0142`,
  `+1 415.555.0142` and `4155550142`, but not `415-555-0143`. Digits are read through
  the same OCR confusion map as card numbers, so a `6` read as `G` still matches.
- Each entry is matched **as a substring of a line**, so `Jane` on its own covers
  `Jane` wherever it appears — in another name, in another word. That is usually what
  you want for a name you never wish to publish; take the entry off the list if it is
  not.

Each sighting is then **held to the end of the clip**, which is the part that matters
most. The way a name on this list gets out is not a pattern failing — it is a scroll:
the line moves between two sampled frames, so the box sits where the name used to be
while the name itself is a line higher. Holding every sighting means the positions a
scrolling line passes through are already covered by the time it passes through them.
It costs a black band down a column that had a name in it once; `--no-sticky-text`
turns it off and takes that risk back.

The strings never appear in a command line or in a log. Scanner processes are handed
them through the environment, because `ps` shows every argument of every process on the
machine to everyone on it, and the run log only ever says how many items came from the
list.

## Marking regions by hand

The scan covers what it recognises. Everything else — a chat bubble with an avatar
sitting across the line, a stylised font, a face in a call thumbnail, a name no pattern
describes — needs someone to point at it. In the app, **Regions → Mark…** shows a frame of the
clip and you drag rectangles over whatever should not be in it. From the CLI:

```sh
# write a frame out to measure against
VideoSmush --cli --still 20 screen-recording.mov

# cover that rectangle, in source pixels, for the whole clip - no scanning at all
VideoSmush --cli --box 55,95,880,200 --no-compress screen-recording.mov
```

A hand-marked region is covered whether or not anything is scanned, so `--box` on its
own is the fast, deterministic path: no OCR, no guessing, just the pixels you chose.
Pass `--box X,Y,W,H,A,B` to limit it to the seconds between A and B, though covering the
whole clip is usually right — a field that was sensitive once is sensitive every moment
it is on screen, and a box with an end time is a box something can scroll out from under.

Marked regions are added after the scan's regions are merged, so what you drew is
covered exactly as you drew it.

## Checking the result

By default the finished file is read back at twice the sample rate, at both of Vision's
recognition levels, and anything still legible is reported with timestamps and then
covered — re-encoding from the original rather than drawing over the encoded file, up to
two rounds. `--no-verify` skips it.

**This is not a clean bill of health, and it does not print one.** The checker is the
same detector reading the same pixels, so it is blind to everything the first pass was
blind to. On a real recording it reported nothing while a street address sat in plain
view, because an overlay covered the middle of the line and neither pass could read a
street suffix that was not on screen. What the check does prove is narrower and still
worth having: that no box landed in the wrong place or at the wrong time, and that
nothing slipped between the first pass's samples. Both of those happen, and it catches
them — given a deliberately sparse scan it found seven missed regions and covered them.

For anything you actually care about, mark it by hand.

## How the join stays lossless

Concatenating H.264 by stream copy requires every segment to share resolution, frame rate
and pixel format. Source clips rarely match — a window captured at 3024×1964 and another at
3018×1964 scale to 1246 and 1250 lines respectively, which is enough to break the copy.

Video Smush picks one canvas from the first clip and forces every clip onto it
(`scale=W:H,setsar=1,fps=N`). Aspect differences of a fraction of a percent are absorbed
rather than letterboxed. The concat demuxer then runs with `-c copy`.

## Performance notes

Parallelism helps less than you'd expect, because x264 is already multithreaded and
saturates available cores on its own. Measured on a 12-core M-series machine:

| Workload | `--jobs 1` | `--jobs 2` | `--jobs 4` |
|---|---|---|---|
| 2 long clips (16 min total) | 106 s | 96 s | — |
| 5 short clips (3.5 min total) | 22 s | 24 s | 35 s |

Output is byte-for-byte identical regardless of `--jobs`. The win shows up on a few long
clips, where one encode's single-threaded phases overlap another's parallel ones. For many
short clips the lanes just contend — set **Parallel to 1** there.

## License

MIT
