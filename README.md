# bootlegger

Records each song Music.app plays into its own tagged `.m4a`.

It taps Music's audio directly, watches Music's own playback events to work out
where one song ends and the next begins, trims the cuts to the gap between
tracks, writes the track's metadata and cover art into the file, and files it
under `Artist/Album/`.

```
$ bootlegger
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

macOS will ask, once, for permission to record audio and to control Music.app.

The default build is ad-hoc signed, and its signature changes on every rebuild —
macOS sees each build as a new program and asks again. If you have a Developer
ID, sign with it instead and you will be asked only once:

```sh
make install SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
```

## Usage

```
bootlegger [options]

  -o, --output <dir>     Where songs are written (default: ~/Music/Bootlegger)
  -b, --bitrate <kbps>   AAC bitrate (default: 256)
  -t, --tolerance <sec>  How far a recording may fall short of the track's
                         reported length before it counts as incomplete
                         and is discarded (default: 3)
  -p, --playlist <name>  Write into one folder of this name, numbered in
                         the order recorded instead of by album
      --flat             Write into one folder instead of Artist/Album/
      --keep-incomplete  Save skipped or scrubbed tracks instead of discarding
      --no-trim          Do not trim silence from the head and tail
      --no-lookup        Do not look up missing track numbers and years online
  -v, --verbose          Log pauses, seeks and boundary decisions
  -h, --help             Show this message
```

Ctrl-C finishes the song in progress and flushes it before exiting.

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
  warning that it may contain a skip.
- **Gapless albums.** With no silence between tracks there is nothing to snap
  to, so cuts rest on the position anchor alone — accurate to a few
  milliseconds, but not sample-exact.
- **Lossy source, lossy output.** Audio arrives already decoded from whatever
  Music was playing, and is re-encoded to AAC. That is a second generation of
  loss. `--bitrate 320` if it bothers you.
- **Recordings are for your own use.** Whether you may keep a copy of a given
  track is between you, your library and its licence.

## License

MIT. See [LICENSE](LICENSE).
