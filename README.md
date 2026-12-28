# bootlegger

Records each song Music.app plays into its own tagged `.m4a` — and, from a
browser or any other app, records an album you describe in a text file.

It taps Music's audio directly, watches Music's own playback events to work out
where one song ends and the next begins, trims the cuts to the gap between
tracks, writes the track's metadata and cover art into the file, and files it
under `Artist/Album/`.

```
$ bootlegger --source music
• listening to Music.app — saving to /Users/you/Music/Bootlegger
• press Ctrl-C to stop
• recording "From Zero (Intro)" — LINKIN PARK
✓ 01 From Zero (Intro).m4a  [0:22]  (track changed)
```

## How it works

**Capture.** macOS 14.2 added Core Audio *process taps*, which hand you the
audio a single application is sending to the output device. bootlegger taps
`com.apple.Music` by bundle ID. Nothing is routed through a virtual audio
driver, playback is unaffected, and Screen Recording permission is not involved.

**Where the cuts go.** Music broadcasts a `com.apple.Music.playerInfo`
notification on every play, pause and track change, but it arrives an
unpredictable moment after the event it describes — useless as a cut point on
its own. So when one arrives, bootlegger immediately asks Music *how far into
the track it is* and pins that answer to its own frame counter. Notification
latency cancels out: the position has advanced by exactly the same amount. That
alone lands cuts within a few milliseconds.

The anchor is then snapped onto the nearest actual gap in the audio, if there is
one within 400 ms. The outgoing song ends where the gap starts and the incoming
one begins where it ends, so the silence belongs to neither. On gapless albums
and crossfades there is no gap to find, and the position-derived anchor stands.

**Why audio is kept on disk.** Captured audio is appended to a scratch file, and
songs are cut out of it after the fact. That is what lets a cut land slightly
*before* the moment bootlegger learned about it. The scratch file is compacted
after every song, and silence captured while Music is idle or paused is released
as it goes, so a session lasting hours still uses only about one song's worth of
disk, and none of it survives exit.

**Discarding partials.** Music reports each track's true length. If a recording
comes out more than a few seconds short of that, the song was skipped, stopped or
scrubbed, and the file is thrown away rather than saved truncated. Pausing is
fine — the paused stretch is spliced out and the song is saved whole. Listed lengths
are sometimes a little short of the real one, so a song that runs up to 15 seconds
long is kept, with a note.

## Requirements

macOS 15 or later. Built and tested on macOS 26.

## Install

```sh
make install                 # → /usr/local/bin/bootlegger
```

macOS will ask, once, for permission to record audio, and (for Music.app) to
control Music.

The default build is ad-hoc signed, and its signature changes on every rebuild —
macOS sees each build as a new program and asks again. If you have a Developer
ID, sign with it instead and you will be asked only once:

```sh
make install SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
```

## Usage

```
bootlegger [options]                    record (asks for a source in a terminal)
bootlegger --list-sources               show apps Core Audio knows, and which are playing
bootlegger template [file]              write a blank album file (default: album.txt)
bootlegger import [file] [-o out.txt]   turn a pasted or saved track list into an album file
bootlegger apply <session> [options]    tag a recorded session, again if need be

Recording options
    --source <name>    music, chrome, safari, firefox, edge, brave, or any bundle ID
                       (default: a menu in a terminal, otherwise music)
-o, --output <dir>     Where files are written (default: ~/Music/Bootlegger)
-b, --bitrate <kbps>   AAC bitrate of tagged files (default: 256)
-t, --tolerance <sec>  How far a recording may fall short of a Music track's length,
                       or differ from a listed length (default: 3)
    --flat             Write into one folder instead of Artist/Album/
-v, --verbose          Log more detail
-h, --help             Show this message

Music.app only (--source music)
-p, --playlist <name>  Write into one folder of this name, numbered in
                       the order recorded instead of by album
    --keep-incomplete  Save skipped or scrubbed tracks instead of discarding
    --no-trim          Do not trim silence from the head and tail
    --no-lookup        Do not look up missing track numbers and years online

Other sources
    --gap <sec>        Silence that starts a new clip (default: 1.5)
    --album <file>     Album file naming the tracks; checked before recording

Apply
    --album <file>     Album file (default: the copy saved in the session)
    --join <A+B>       Treat neighbouring clips as one track
    --skip <N>         Leave clip N out
    --split <N@m:ss>   Cut clip N at that time
    --yes              Tag without asking, even if some tracks have no length
```

Run with no `--source` in a terminal and bootlegger shows a numbered menu of
sources, marking any that are playing right now. Scripts (no terminal) get
Music, as before. `--source music` behaves exactly as bootlegger always has.

Ctrl-C finishes the song or clip in progress and saves it before exiting.

### Playlists

```sh
bootlegger --playlist "Road Trip"
```

saves every song into `~/Music/Bootlegger/Road Trip/` as `01 …`, `02 …`, in the
order they were recorded, and sets the track number tag to match. Skipped songs do
not use up a number, and running it again with the same name carries on from the
last one. The name only labels the folder: start the playlist in Music yourself.

## Tags written

Title, artist, album, album artist, genre, composer, year, track number/total,
disc number/total, and cover art — read from your library, not guessed from the
audio. Album artist falls back to the track artist when your library leaves it
blank.

Music often reports no track number or year for songs streamed without being
added to your library. bootlegger then looks the song up in Apple's public iTunes
Search API, sending its artist, title and album name, and uses the answer only if
title, artist, album and length all match. `--no-lookup` turns this off.

Files are named `01 Title.m4a`, or `2-01 Title.m4a` on multi-disc albums, so they
sort in album order.

## Recording from a browser or another app

Music.app tells bootlegger where each song starts and what it is called. Other
apps do not, so for them bootlegger splits the audio at silences and names the
pieces from an **album file** you write beforehand.

### 1. Describe the album

```sh
bootlegger template night-drive.txt     # a blank file to fill in
```

```
artist: Various
album:  Night Drive
year:   2024
genre:  Electronic
cover:  cover.jpg                       # optional, relative to this file
---
Opening | 3:45
Second Song | Guest Artist | 4:02
Third Song
```

One track per line, in playing order. After the title, `|`-separated fields
are optional: one in `m:ss` or `h:mm:ss` form is the track's length, anything
else is that track's own artist (the `artist:` field becomes the album artist).
The file is checked before recording starts, and every problem is listed with
its line number.

**Give lengths if you can.** They let bootlegger tell a quiet passage inside a
song from the gap between two songs, and tag without asking you to confirm.

Track lists copied from elsewhere can be turned into an album file:

```sh
bootlegger import tracklist.txt         # or paste into the terminal
```

It understands `1. Title 3:45`, `01 - Title (3:45)`, `Title<tab>3:45`, `A1 Title`,
`h:mm:ss`, and number, title and time on separate lines. It works out whether the
times are lengths or running start times (`0:00 First`, `3:45 Second`), shows
you which it chose and lets you switch; with start times the last track's length
is known only if you give the album's total. It asks for whatever artist, album,
year, genre and cover are missing, shows the list and total for you to confirm,
and lists any line it could not read (they are also noted at the top of the
file) — nothing is dropped silently.

The menu offers the same: after choosing a non-Music source you can pick an album
file, paste a track list on the spot, or record without one.

### 2. Record

```sh
bootlegger --source chrome --album night-drive.txt
```

```
• listening to Google Chrome — saving clips to /Users/you/Music/Bootlegger/Sessions/2026-12-24 16.30.05 chrome
✓ clip 1  [3:44]  → probably track 1: Opening (listed 3:45)
Track 2 of 12: Second Song, 1:20 / 4:02
```

Start playing the album. Silence before the first sound is ignored. A silence of
`--gap` seconds (1.5 by default) ends a clip. Each clip is saved as soon as it
ends, so a crash costs at most the clip in progress.

**Pausing looks like a gap.** Pause in the middle of a song and it is split in
two. bootlegger puts it back together when the lengths say so, and otherwise
suggests the `--join` that would.

### 3. Tagging

When you press Ctrl-C, the clips are matched to the album file in order:

- **Lengths known for every track**, and the clips fit them in exactly one way:
  the tracks are numbered, named, tagged and written to `Artist/Album/`. Silent
  gaps are only *candidates* for cuts: bootlegger picks the set of cuts that best
  fits the listed lengths. That joins a song split by a quiet passage or a pause,
  leaves out stray short clips, and cuts between two songs separated by a silence
  shorter than `--gap` — but never in the middle of a song, and never on elapsed
  time alone. A listed length is compared with a range: from the track's sound
  alone up to its sound plus the silence recorded after it, since track files
  often end in seconds of silence that count towards their listed length. It may
  also differ by `--tolerance` seconds or 2 %, whichever is more, to allow for
  slightly different versions. Tagged files hold the sound, trimmed of leading
  and trailing silence.
- **A short last clip** (under 30 seconds) is taken to be the start of a song not
  on the list — you stopped during the next song — when the other clips already
  account for every track. It is kept in the session, not tagged, and named in
  the summary. If the album does list a short last track, it is matched as usual.
- **Some tracks have no length**, but the clip count matches: you are shown the
  pairing, with each clip's recorded length, and asked to confirm. Without a
  terminal to ask in, nothing is tagged and the `apply` command to run is printed.
- **Anything else** — the count is off, a length does not fit, two different
  cuts fit equally well, or two songs ran together with no silence between them:
  nothing is tagged. You get a table of recorded against expected lengths and the
  edits that would fix it, for example:

  ```
  These edits may help:
    --join 2+3   — clips 2 and 3 add up to one track
    --split 7@4:02   — clip 7 holds two songs; listen around 4:02 for the change

    bootlegger apply '/Users/you/Music/Bootlegger/Sessions/2026-12-24 16.30.05 chrome' --join 2+3 --split 7@4:02
  ```

  A suggested split point is the quietest moment within five seconds of where
  the listed length says the first song ends. Splits are never applied without
  you asking.

### 4. Fixing or redoing the tags

```sh
bootlegger apply <session folder>                     # use the album file saved with it
bootlegger apply <session folder> --album fixed.txt   # or a corrected one
bootlegger apply <session folder> --join 2+3 --skip 9 --split 7@4:02
```

`apply` works on any session, including one interrupted by a crash, as often as
you like. It never modifies or deletes a clip, and never overwrites a file: if
`Artist/Album/` already holds tracks, it writes `Artist/Album (2)/` instead. A
tagging mistake never means recording again.

With manual edits, the edited clips are matched to the tracks one to one, in
order, and still checked against the listed lengths. Clip numbers always refer to
the clips as recorded. A clip's split parts are shown as `7a`, `7b`.

### What is kept

```
~/Music/Bootlegger/Sessions/2026-12-24 16.30.05 chrome/
  session.json     clip lengths, silences inside each clip, source, sample rate
  album.txt        the album file used, copied in (with cover.jpg if any)
  clips/001.m4a    each clip, 24-bit Apple Lossless, with its trailing silence
```

Clips are the master copy: tagged files are made from them, so joining or
re-tagging never adds a second round of lossy compression. Each clip keeps the
silence after it, up to 10 seconds, so a join can restore a quiet passage;
longer silences are cut down so an idle browser cannot fill the disk. Expect
about 12–13 MB per minute of music for clips (measured on stereo 48 kHz pop;
quieter or simpler material compresses better, and silence costs almost
nothing).

Online catalog lookups are only used for Music.app; nothing about other sources
is sent anywhere.

### Choosing the right process

Browsers play sound from a helper process, not the app itself. Each preset taps
the app together with its known helpers and anything else Core Audio lists whose
bundle ID starts with the app's. To see what is really making the sound, run
this while it plays:

```sh
bootlegger --list-sources
```

Any bundle ID listed there can be given to `--source`.

- **The whole browser is recorded, not one tab.** Mute or close other tabs that
  make sound, and turn off notification sounds.
- **Safari** plays audio through WebKit's shared GPU process, which other apps
  that show web pages (Mail, App Store, help viewers) also use. Their sounds are
  recorded too.

If only silence arrives for 10 seconds, bootlegger says so: either nothing is
playing, the wrong process was chosen, or macOS is not letting it listen (see
System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording).

## Uploading to Yoto

`scripts/yoto_upload.py` turns the recordings into Yoto Make Your Own playlists: one
per album, and one for each folder made with `--playlist`. It needs only Python 3.9.

Create an app at <https://dashboard.yoto.dev> as a **Public Client**, with
`http://127.0.0.1:8787/callback` as an allowed callback URL and the scopes
`user:content:manage`, `user:content:view` and `offline_access`. Then:

```sh
scripts/yoto_upload.py --dry-run             # show the playlists, send nothing
scripts/yoto_upload.py                       # upload everything
scripts/yoto_upload.py "Road Trip" Fallen    # only these
scripts/yoto_upload.py --skip "Road Trip"    # everything else
```

The first run asks for the client ID and opens a browser to sign in. Both are
remembered in `~/.config/bootlegger/`, readable only by you.

Run it again after recording more: songs already on Yoto are not sent twice, and a
playlist whose songs changed is updated in place, keeping a title, cover or icons
you changed in the Yoto app. Albums over Yoto's limits for one card (100 tracks,
5 hours, 500 MB) are split into parts. Linking a playlist to a physical card is
still done in the Yoto app.

## Known limitations

- **Changing output device mid-song.** Recording carries on when you plug in
  headphones or switch speakers, but Music itself may hiccup at the switch, and
  bootlegger may have to reconnect. The song playing at that moment is saved with a
  warning that it may contain a skip. With other sources, a reconnect can leave a
  short gap that splits a clip; lengths in the album file let bootlegger join it
  again, or the report suggests the `--join`.
- **Gapless albums.** With no silence between tracks there is nothing to snap
  to, so cuts rest on the position anchor alone — accurate to a few
  milliseconds, but not sample-exact.
- **Lossy source, lossy output.** Audio arrives already decoded from whatever
  Music was playing, and is re-encoded to AAC. That is a second generation of
  loss. `--bitrate 320` if it bothers you.
- **Recordings are for your own use.** Whether you may keep a copy of a given
  track is between you, your library and its licence.
- **Long clips use temporary disk.** While a clip is open, its audio is held
  uncompressed in a scratch file (about 23 MB a minute) until the clip ends. An
  hour-long mix with no gaps needs about 1.4 GB free for the duration.
- **Gap detection needs real silence.** Crossfades, DJ mixes and streams that
  play ads or jingles between songs leave no gap. Give lengths, and use `apply`
  with `--split` for what bootlegger cannot cut by itself.

## License

MIT. See [LICENSE](LICENSE).
