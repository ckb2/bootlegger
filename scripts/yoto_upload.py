#!/usr/bin/env python3
"""Upload bootlegger's recordings to Yoto as Make Your Own playlists.

Artist/Album/ folders become one Yoto playlist per album. A folder made with
`bootlegger --playlist` (songs directly inside it) becomes one playlist, in order.

Needs only Python 3.9+ and macOS. Run with --dry-run to see what would happen.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import http.server
import json
import os
import re
import secrets
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from pathlib import Path

API = "https://api.yotoplay.com"
LOGIN = "https://login.yotoplay.com"
CALLBACK_PORT = 8787
CALLBACK = f"http://127.0.0.1:{CALLBACK_PORT}/callback"
SCOPES = "user:content:manage user:content:view offline_access"
CONFIG_DIR = Path.home() / ".config" / "bootlegger"

# Yoto's published limits for one Make Your Own card. Sizes are checked against
# our files, not Yoto's converted copies, whose size is unknown until uploaded.
MAX_TRACKS = 100
MAX_SECONDS = 5 * 3600
MAX_BYTES = 500_000_000
MAX_TRACK_SECONDS = 3600
MAX_TRACK_BYTES = 100_000_000
MAX_TITLE = 140

DEFAULT_ICON = "yoto:#aUm9i3ex3qqAMYBv-i-O-pYMKuMJGICtR3Vhf289u2Q"
COVER_WIDTH, COVER_HEIGHT = 638, 1011
WORKERS = 3
POLL_SECONDS = 3.0
TRANSCODE_TIMEOUT = 15 * 60


class UploadError(Exception):
    """Something went wrong that is worth explaining without a traceback."""


# MARK: - Reading songs

@dataclass
class Song:
    path: Path
    title: str
    album: str
    artist: str
    disc: int
    track: int
    track_total: int
    seconds: float
    size: int
    modified: float

    def artwork(self) -> bytes:
        return read_tags(self.path).get("covr", b"")


def _boxes(data: bytes, start: int, end: int):
    while start + 8 <= end:
        size, kind = struct.unpack(">I4s", data[start:start + 8])
        header = 8
        if size == 1:
            size, header = struct.unpack(">Q", data[start + 8:start + 16])[0], 16
        elif size == 0:
            size = end - start
        if size < header:
            return
        yield kind, start + header, min(start + size, end)
        start += size


def _read_moov(path: Path) -> bytes:
    with open(path, "rb") as file:
        while len(head := file.read(8)) == 8:
            size, kind = struct.unpack(">I4s", head)
            header = 8
            if size == 1:
                size, header = struct.unpack(">Q", file.read(8))[0], 16
            if kind == b"moov":
                return file.read(size - header) if size else file.read()
            if size < header:
                break
            file.seek(size - header, os.SEEK_CUR)
    raise UploadError(f"{path.name} is not a readable .m4a file")


def read_tags(path: Path) -> dict:
    """The iTunes-style tags of an .m4a, as raw bytes, plus `seconds`."""
    data = _read_moov(path)
    tags: dict = {"seconds": 0.0}

    def walk(start: int, end: int) -> None:
        for kind, first, last in _boxes(data, start, end):
            if kind == b"mvhd":
                if data[first] == 0:
                    scale, length = struct.unpack(">II", data[first + 12:first + 20])
                else:
                    scale, length = struct.unpack(">IQ", data[first + 20:first + 32])
                tags["seconds"] = length / scale if scale else 0.0
            elif kind == b"udta":
                walk(first, last)
            elif kind == b"meta":
                walk(first + 4, last)
            elif kind == b"ilst":
                for name, item, item_end in _boxes(data, first, last):
                    for inner, value, value_end in _boxes(data, item, item_end):
                        if inner == b"data":
                            tags.setdefault(name.decode("latin-1"), data[value + 8:value_end])

    walk(0, len(data))
    return tags


def read_song(path: Path) -> Song:
    tags = read_tags(path)

    def text(key: str) -> str:
        return tags.get(key, b"").decode("utf-8", "replace").strip()

    def pair(key: str) -> tuple:
        raw = tags.get(key, b"")
        return struct.unpack(">HH", raw[2:6]) if len(raw) >= 6 else (0, 0)

    # "2-01 Title" or "01 Title", for songs whose tags have no number.
    named = re.match(r"(?:(\d+)-)?(\d+) (.+)", path.stem)
    track, total = pair("trkn")
    disc = pair("disk")[0]
    stat = path.stat()
    return Song(
        path=path,
        title=text("\xa9nam") or (named.group(3) if named else path.stem),
        album=text("\xa9alb"),
        artist=text("aART") or text("\xa9ART"),
        disc=disc or int((named and named.group(1)) or 1),
        track=track or int(named.group(2) if named else 0),
        track_total=total,
        seconds=tags["seconds"],
        size=stat.st_size,
        modified=stat.st_mtime,
    )


# MARK: - Planning playlists

@dataclass
class Playlist:
    key: str
    title: str
    artist: str
    songs: list
    names: set = field(default_factory=set)
    notes: list = field(default_factory=list)

    @property
    def seconds(self) -> float:
        return sum(song.seconds for song in self.songs)

    @property
    def size(self) -> int:
        return sum(song.size for song in self.songs)


def natural(name: str) -> list:
    return [(0, int(part), "") if part.isdecimal() else (1, 0, part.casefold())
            for part in re.split(r"(\d+)", name) if part]


def same_act(lead: str, other: str) -> bool:
    """Whether `other` is `lead` plus guests: "X" and "X & Y"."""
    lead, other = lead.casefold(), other.casefold()
    return lead == other or (other.startswith(lead) and bool(lead) and bool(
        re.match(r"\s*[,&]|\s+(feat|ft|featuring|with|x)\b", other[len(lead):])))


def plan(root: Path) -> list:
    """Every playlist the library should become, split to fit Yoto's cards."""
    folders: dict = defaultdict(list)
    for path in root.rglob("*.m4a"):
        parts = path.relative_to(root).parts
        if len(parts) <= 3 and not any(part.startswith(".") for part in parts):
            folders[parts[:-1]].append(path)

    playlists, albums = [], []
    for folder, paths in folders.items():
        if len(folder) == 1:
            songs = [read_song(path) for path in sorted(paths, key=lambda p: natural(p.name))]
            playlists.append(Playlist(f"playlist:{folder[0]}", folder[0], "", songs, {folder[0]}))
            continue
        # `--flat` recordings sit in the root and are told apart by their tags.
        groups: dict = defaultdict(list)
        for path in paths:
            song = read_song(path)
            groups[(song.artist, song.album) if not folder else folder].append(song)
        for songs in groups.values():
            title = songs[0].album or (folder[-1] if folder else "Unknown Album")
            artist = songs[0].artist or (folder[0] if folder else "")
            albums.append(Playlist("", title, artist, songs, {title, artist, *folder}))

    # A guest gives a song its own artist folder, which must not become its own
    # playlist. Shortest names first, so guests join the main act.
    merged: list = []
    for album in sorted(albums, key=lambda a: (len(a.artist), a.artist, a.title)):
        home = next((m for m in merged if m.title.casefold() == album.title.casefold()
                     and same_act(m.artist, album.artist)), None)
        if home:
            home.songs += album.songs
            home.names |= album.names
        else:
            merged.append(album)
    for album in merged:
        album.key = f"album:{album.artist}/{album.title}"
        arrange(album)
    playlists += merged

    result = []
    for playlist in sorted(playlists, key=lambda p: (p.artist.casefold(), p.title.casefold())):
        result += split(playlist)
    return result


def arrange(album: Playlist) -> None:
    """Album order, one copy of each song, and a note about any gaps."""
    newest: dict = {}
    for song in sorted(album.songs, key=lambda s: s.modified):
        position = (song.disc, song.track, song.title.casefold())
        if position in newest:
            album.notes.append(f"using the newer of two copies of “{song.title}”")
        newest[position] = song
    album.songs = sorted(newest.values(), key=lambda s: (s.disc, s.track or 9999, natural(s.path.name)))

    discs: dict = defaultdict(set)
    totals: dict = defaultdict(int)
    for song in album.songs:
        discs[song.disc].add(song.track)
        totals[song.disc] = max(totals[song.disc], song.track_total, song.track)
    for disc in sorted(discs):
        missing = [str(n) for n in range(1, totals[disc] + 1) if n not in discs[disc]]
        if missing:
            where = f"disc {disc} " if len(discs) > 1 else ""
            album.notes.append(f"no recording of {where}track {', '.join(missing)}")


def split(playlist: Playlist) -> list:
    """Break up a playlist that is too big for one card, between discs if possible."""
    fitting = []
    for song in playlist.songs:
        if song.seconds > MAX_TRACK_SECONDS or song.size > MAX_TRACK_BYTES:
            playlist.notes.append(f"leaving out “{song.title}”: over Yoto's limit of 60 minutes or 100 MB")
        else:
            fitting.append(song)
    playlist.songs = fitting

    def fits(songs: list) -> bool:
        return (len(songs) <= MAX_TRACKS and sum(s.seconds for s in songs) <= MAX_SECONDS
                and sum(s.size for s in songs) <= MAX_BYTES)

    parts: list = [[]]
    if fits(fitting):
        parts = [fitting]
    else:
        discs: dict = defaultdict(list)
        for song in fitting:
            discs[song.disc if playlist.key.startswith("album:") else 1].append(song)
        for songs in discs.values():
            for block in ([songs] if fits(songs) else [[song] for song in songs]):
                if fits(parts[-1] + block):
                    parts[-1] += block
                else:
                    parts.append(list(block))

    result = []
    for number, songs in enumerate((part for part in parts if part), 1):
        suffix = f" (Part {number} of {len(parts)})" if len(parts) > 1 else ""
        result.append(Playlist(
            key=f"{playlist.key}#{number}",
            title=playlist.title[:MAX_TITLE - len(suffix)] + suffix,
            artist=playlist.artist,
            songs=songs,
            names=playlist.names,
            notes=playlist.notes if number == 1 else [],
        ))
    if len(parts) > 1:
        result[0].notes.append(f"too big for one Yoto card, so split into {len(parts)} playlists")
    return result


def choose(playlists: list, wanted: list, skipped: list) -> list:
    def matches(playlist: Playlist, name: str) -> bool:
        names = {n.casefold() for n in playlist.names | {playlist.title}}
        return name.strip("/").casefold() in names or Path(name).name.casefold() in names

    for name in wanted + skipped:
        if not any(matches(p, name) for p in playlists):
            raise UploadError(f"nothing in the library is called “{name}”; --dry-run lists what is there")
    return [p for p in playlists
            if (not wanted or any(matches(p, n) for n in wanted))
            and not any(matches(p, n) for n in skipped)]


# MARK: - Files we keep

class Store:
    """A small JSON file, private to the user and replaced whole on each save."""

    def __init__(self, path: Path):
        self.path = path
        self.lock = threading.RLock()
        try:
            self.data = json.loads(path.read_text())
        except FileNotFoundError:
            self.data = {}
        except ValueError:
            raise UploadError(f"{path} is damaged; move it aside and try again")

    def update(self, **values) -> None:
        with self.lock:
            self.data.update(values)
            self.save()

    def put(self, section: str, key: str, value) -> None:
        with self.lock:
            self.data.setdefault(section, {})[key] = value
            self.save()

    def get(self, section: str, key: str):
        with self.lock:
            return self.data.get(section, {}).get(key)

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        # mkstemp makes the file readable by its owner only.
        handle, temporary = tempfile.mkstemp(dir=self.path.parent, prefix=self.path.name)
        with os.fdopen(handle, "w") as file:
            json.dump(self.data, file, indent=1)
        os.replace(temporary, self.path)


# MARK: - Talking to Yoto

def send(method: str, url: str, body: bytes | None = None, headers: dict | None = None,
         timeout: float = 60, retry: bool = True) -> bytes:
    """One HTTP request, repeated through rate limits and passing failures."""
    for attempt in range(6):
        request = urllib.request.Request(url, data=body, method=method, headers={
            "User-Agent": "yoto-upload/1.0", "Accept": "application/json", **(headers or {})})
        wait = min(2 ** attempt, 30)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            # 429 means the request was turned away, so repeating it is always safe.
            if attempt == 5 or not (error.code == 429 or (retry and error.code >= 500)):
                raise
            after = error.headers.get("Retry-After", "")
            wait = min(int(after), 120) if after.isdecimal() else wait
            error.close()
        except (urllib.error.URLError, OSError):
            if attempt == 5 or not retry:
                raise
        time.sleep(wait)
    raise AssertionError("unreachable")


def explain(error: Exception) -> str:
    if isinstance(error, urllib.error.HTTPError):
        detail = error.read(400).decode("utf-8", "replace").strip()
        return f"HTTP {error.code} from {urllib.parse.urlsplit(error.url).netloc}: {detail or error.reason}"
    if isinstance(error, urllib.error.URLError):
        return f"could not connect: {error.reason}"
    return str(error) or type(error).__name__


class Yoto:
    def __init__(self, config: Store):
        self.config = config
        self.lock = threading.Lock()

    # Signing in

    def sign_in(self) -> None:
        verifier = secrets.token_urlsafe(64)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        state = secrets.token_urlsafe(16)
        reply: dict = {}

        class Handler(http.server.BaseHTTPRequestHandler):
            timeout = 10

            def do_GET(self):
                url = urllib.parse.urlsplit(self.path)
                query = dict(urllib.parse.parse_qsl(url.query))
                ours = url.path == "/callback" and query.get("state") == state
                if ours:
                    reply.update(query)
                self.send_response(200 if ours else 404)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.end_headers()
                self.wfile.write(b"All done. You can close this tab and go back to the terminal."
                                 if ours else b"Not found")

            def log_message(self, *_):
                pass

        try:
            server = http.server.HTTPServer(("127.0.0.1", CALLBACK_PORT), Handler)
        except OSError as error:
            raise UploadError(f"cannot listen on port {CALLBACK_PORT} for the sign-in: {error}")
        url = f"{LOGIN}/authorize?" + urllib.parse.urlencode({
            "audience": API, "scope": SCOPES, "response_type": "code",
            "client_id": self.config.data["client_id"], "redirect_uri": CALLBACK,
            "code_challenge": challenge, "code_challenge_method": "S256", "state": state})
        print(f"Sign in to Yoto in your browser. If it did not open, visit:\n\n{url}\n")
        webbrowser.open(url)
        with server:
            server.timeout = 1
            deadline = time.monotonic() + 300
            while not reply and time.monotonic() < deadline:
                server.handle_request()
        if not reply:
            raise UploadError(
                "no sign-in arrived within 5 minutes. If Yoto showed an error page, check that the app is a "
                f"Public Client with {CALLBACK} as an allowed callback URL at https://dashboard.yoto.dev")
        if "code" not in reply:
            raise UploadError(f"Yoto refused the sign-in: {reply.get('error_description') or reply.get('error')}")
        self._request_tokens(grant_type="authorization_code", code=reply["code"],
                             code_verifier=verifier, redirect_uri=CALLBACK)

    def _request_tokens(self, **form) -> None:
        form["client_id"] = self.config.data["client_id"]
        # Codes and refresh tokens work once, so a repeat could only fail.
        answer = json.loads(send("POST", f"{LOGIN}/oauth/token", urllib.parse.urlencode(form).encode(),
                                 {"Content-Type": "application/x-www-form-urlencoded"}, retry=False))
        self.config.update(
            access_token=answer["access_token"],
            refresh_token=answer.get("refresh_token") or self.config.data.get("refresh_token"),
            expires=time.time() + answer.get("expires_in", 3600))

    def ensure_signed_in(self) -> None:
        try:
            self.token()
        except UploadError:
            self.sign_in()

    def token(self, rejected: str | None = None) -> str:
        """A working access token. `rejected` is one the server just refused."""
        with self.lock:
            data = self.config.data
            current = data.get("access_token")
            if current and current != rejected and time.time() < data.get("expires", 0) - 60:
                return current
            if not data.get("refresh_token"):
                raise UploadError("not signed in to Yoto")
            try:
                self._request_tokens(grant_type="refresh_token", refresh_token=data["refresh_token"])
            except urllib.error.HTTPError as error:
                if error.code not in (400, 401, 403):
                    raise
                raise UploadError("the Yoto sign-in has expired; run this again to sign in")
            return self.config.data["access_token"]

    def call(self, method: str, path: str, body: bytes | None = None,
             content_type: str = "application/json", retry: bool = True) -> dict:
        token = self.token()
        for last in (False, True):
            try:
                return json.loads(send(method, API + path, body, {
                    "Authorization": f"Bearer {token}",
                    **({"Content-Type": content_type} if body is not None else {})}, retry=retry) or b"{}")
            except urllib.error.HTTPError as error:
                if error.code != 401 or last:
                    raise
                token = self.token(rejected=token)
        raise AssertionError("unreachable")

    # Uploading

    def upload_song(self, song: Song) -> dict:
        """Send one song, wait for Yoto to convert it, and describe the result."""
        audio = song.path.read_bytes()
        query = urllib.parse.urlencode({"sha256": hashlib.sha256(audio).hexdigest(), "filename": song.path.name})
        upload = self.call("GET", f"/media/transcode/audio/uploadUrl?{query}")["upload"]
        if upload.get("uploadUrl"):  # null when Yoto already has this exact file
            send("PUT", upload["uploadUrl"], audio, {"Content-Type": "audio/mp4"}, timeout=600)
        del audio

        deadline = time.monotonic() + TRANSCODE_TIMEOUT
        while time.monotonic() < deadline:
            try:
                answer = self.call("GET", f"/media/upload/{upload['uploadId']}/transcoded?loudnorm=false")
            except urllib.error.HTTPError as error:
                if error.code != 404:  # not registered yet
                    raise
                answer = {}
            done = answer.get("transcode") or {}
            if done.get("transcodedSha256"):
                info = done.get("transcodedInfo") or {}
                form = info.get("format") or info.get("codec")
                if not form:
                    # A player races silently through a track without a format.
                    raise UploadError("Yoto did not say what format it converted the song to")
                channels = {1: "mono", 2: "stereo"}.get(info.get("channels"), info.get("channels"))
                return {"sha": done["transcodedSha256"], "format": form,
                        "seconds": info.get("duration") or song.seconds,
                        "size": info.get("fileSize") or song.size,
                        "channels": channels if channels in ("mono", "stereo") else None}
            if (done.get("progress") or {}).get("phase") == "failed":
                raise UploadError("Yoto could not convert the song")
            time.sleep(POLL_SECONDS)
        raise UploadError("Yoto was still converting the song after 15 minutes; run this again later")

    def upload_cover(self, artwork: bytes) -> str:
        image = card_cover(artwork)
        answer = self.call("POST", "/media/coverImage/user/me/upload?autoconvert=true&coverType=default",
                           image, "image/jpeg")
        return answer["coverImage"]["mediaUrl"]


def card_cover(artwork: bytes) -> bytes:
    """Album art on a card-shaped black background. Yoto would crop its sides off."""
    with tempfile.TemporaryDirectory() as folder:
        source, square, card = (Path(folder) / name for name in ("source", "square.jpg", "card.jpg"))
        source.write_bytes(artwork)
        for command in (
            ["-s", "format", "jpeg", "-Z", str(COVER_WIDTH), str(source), "--out", str(square)],
            ["--padToHeightWidth", str(COVER_HEIGHT), str(COVER_WIDTH), "--padColor", "000000",
             str(square), "--out", str(card)],
        ):
            subprocess.run(["/usr/bin/sips", *command], check=True, capture_output=True)
        return card.read_bytes()


# MARK: - Building the playlist

def chapter(song: Song, media: dict) -> dict:
    """One song. A chapter each, so the player's buttons skip song by song."""
    display = {"icon16x16": DEFAULT_ICON}
    track = {"title": song.title, "trackUrl": f"yoto:#{media['sha']}", "type": "audio",
             "format": media["format"], "duration": media["seconds"], "fileSize": media["size"],
             "display": display}
    if media["channels"]:
        track["channels"] = media["channels"]
    return {"title": song.title, "duration": media["seconds"], "fileSize": media["size"],
            "display": display, "tracks": [track]}


def urls(chapter: dict) -> list:
    return [track.get("trackUrl") for track in chapter.get("tracks", [])]


def card_body(playlist: Playlist, media: list, cover: str | None, existing: dict | None, ours: set) -> dict:
    """The card to send. An update keeps the title, cover, icons and extra
    chapters that were changed in the Yoto app."""
    existing = existing or {}
    old_content = existing.get("content") or {}
    old = old_content.get("chapters") or []
    chapters = []
    for song, info in zip(playlist.songs, media):
        new = chapter(song, info)
        chapters.append(next((c for c in old if urls(c) == urls(new) and c not in chapters), new))
    chapters += [c for c in old if not ours.intersection(urls(c))]
    chapters = json.loads(json.dumps(chapters))
    for number, item in enumerate(chapters, 1):
        item["key"] = f"{number:02}"
        item["overlayLabel"] = str(number)
        for index, track in enumerate(item["tracks"], 1):
            track["key"] = f"{index:02}"
            track["overlayLabel"] = str(number)

    metadata = {"category": "music", **({"author": playlist.artist} if playlist.artist else {}),
                **({"cover": {"imageL": cover}} if cover else {}), **(existing.get("metadata") or {})}
    metadata["media"] = {"duration": sum(c.get("duration") or 0 for c in chapters),
                         "fileSize": sum(c.get("fileSize") or 0 for c in chapters)}
    body = {"title": existing.get("title") or playlist.title,
            "content": {**old_content, "chapters": chapters}, "metadata": metadata}
    if existing:
        body["cardId"] = existing["cardId"]
    return body


def sync(yoto: Yoto, uploads: Store, playlist: Playlist, cards: dict) -> str:
    """Bring one playlist up to date on Yoto. Returns what was done."""
    def digest(song: Song) -> str:
        # Path, size and time identify a file without reading 1 GB every run.
        return f"{song.path}|{song.size}|{song.modified}"

    results: dict = {}
    todo = []
    for index, song in enumerate(playlist.songs):
        known = uploads.get("songs", digest(song))
        if known:
            results[index] = known
        else:
            todo.append(index)

    failures = []
    pool = ThreadPoolExecutor(WORKERS)
    try:
        jobs = {pool.submit(yoto.upload_song, playlist.songs[i]): i for i in todo}
        for count, job in enumerate(as_completed(jobs), 1):
            index = jobs[job]
            song = playlist.songs[index]
            try:
                results[index] = job.result()
                uploads.put("songs", digest(song), results[index])
                print(f"  ✓ {song.title}  ({count}/{len(todo)})", flush=True)
            except Exception as error:
                failures.append(song.title)
                print(f"  ! {song.title}: {explain(error)}", flush=True)
    finally:
        pool.shutdown(wait=False, cancel_futures=True)
    if failures:
        raise UploadError(f"{len(failures)} of {len(playlist.songs)} songs did not upload, so the playlist was left alone")

    media = [results[index] for index in range(len(playlist.songs))]
    order = [info["sha"] for info in media]
    made = uploads.get("playlists", playlist.key) or {}
    card_id = made.get("card") if made.get("card") in cards else None
    if card_id and made.get("order") == order:
        return "already up to date"

    existing = None
    if card_id:
        answer = yoto.call("GET", f"/content/{card_id}")
        existing = answer.get("card", answer)
    elif playlist.title in cards.values():
        print("  note: Yoto already has a playlist with this name that is not from here; making another")

    cover = None
    artwork = b"" if existing else playlist.songs[0].artwork()
    if artwork:
        try:
            cover = yoto.upload_cover(artwork)
        except Exception as error:
            print(f"  ! no cover: {explain(error)}")

    ours = {f"yoto:#{info['sha']}" for info in uploads.data.get("songs", {}).values()}
    body = card_body(playlist, media, cover, existing, ours)
    # Not repeated on failure: the first try may have worked, and we would make two.
    answer = yoto.call("POST", "/content", json.dumps(body).encode(), retry=False)
    card_id = answer.get("card", answer)["cardId"]
    uploads.put("playlists", playlist.key, {"card": card_id, "order": order})
    cards[card_id] = body["title"]
    return "updated" if existing else "created"


# MARK: - Command line

def describe(playlist: Playlist) -> None:
    minutes = round(playlist.seconds / 60)
    by = f" — {playlist.artist}" if playlist.artist else "  [playlist folder]"
    print(f"{playlist.title}{by}\n    {len(playlist.songs)} songs, {minutes} min, {playlist.size / 1e6:.0f} MB")
    for note in playlist.notes:
        print(f"    note: {note}")


def main(arguments: list | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="yoto_upload.py", description="Upload bootlegger's recordings to Yoto, one playlist per album. "
        "Folders made with `bootlegger --playlist` become one playlist each.")
    parser.add_argument("names", nargs="*", metavar="name",
                        help="only these albums, artists or playlist folders (default: everything)")
    parser.add_argument("-s", "--skip", action="append", default=[], metavar="<name>",
                        help="leave out this album, artist or playlist folder; may be repeated")
    parser.add_argument("-l", "--library", type=Path, default=Path.home() / "Music" / "Bootlegger", metavar="<dir>",
                        help="where the recordings are (default: ~/Music/Bootlegger)")
    parser.add_argument("-n", "--dry-run", action="store_true",
                        help="show the playlists and their songs without contacting Yoto")
    parser.add_argument("-y", "--yes", action="store_true", help="do not ask before uploading")
    parser.add_argument("--client-id", metavar="<id>", help="your Yoto app's client ID; asked for once and remembered")
    options = parser.parse_args(arguments)

    root = options.library.expanduser().resolve()
    if not root.is_dir():
        raise UploadError(f"there is no folder at {root}")
    playlists = choose(plan(root), options.names, options.skip)
    if not playlists:
        raise UploadError(f"there are no songs to upload in {root}")
    for playlist in playlists:
        describe(playlist)
        if options.dry_run:
            for number, song in enumerate(playlist.songs, 1):
                print(f"    {number:3} {song.title}")
    print(f"\n{len(playlists)} playlists, {sum(len(p.songs) for p in playlists)} songs, "
          f"{sum(p.size for p in playlists) / 1e6:.0f} MB")
    if options.dry_run:
        return 0
    if not options.yes and input("Put these on Yoto? [y/N] ").strip().casefold() not in ("y", "yes"):
        print("Nothing uploaded.")
        return 0

    config = Store(CONFIG_DIR / "yoto.json")
    client_id = options.client_id or os.environ.get("YOTO_CLIENT_ID") or config.data.get("client_id")
    client_id = (client_id or input("Yoto client ID: ")).strip()
    if not client_id:
        raise UploadError("a client ID is needed; make one at https://dashboard.yoto.dev")
    if client_id != config.data.get("client_id"):
        config.data = {}
        config.update(client_id=client_id)
    uploads = Store(CONFIG_DIR / "yoto-uploads.json")

    yoto = Yoto(config)
    yoto.ensure_signed_in()
    cards = {card["cardId"]: card.get("title") for card in yoto.call("GET", "/content/mine").get("cards", [])
             if not card.get("deleted")}

    failed = []
    for number, playlist in enumerate(playlists, 1):
        print(f"\n[{number}/{len(playlists)}] {playlist.title}")
        try:
            print(f"  {sync(yoto, uploads, playlist, cards)}", flush=True)
        except (UploadError, OSError, KeyError, ValueError) as error:
            failed.append(playlist.title)
            print(f"  ! {explain(error)}", flush=True)
    if failed:
        print(f"\nNot finished: {', '.join(failed)}.\nRun the same command again; songs already uploaded are not sent twice.")
        return 1
    print("\nAll done. Link each playlist to a card in the Yoto app.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except UploadError as error:
        sys.exit(f"error: {error}")
    except OSError as error:
        sys.exit(f"error: {explain(error)}")
    except (KeyboardInterrupt, EOFError):
        # Not sys.exit: that would wait for uploads still in progress.
        print("\nStopped. Run the same command again to carry on.", flush=True)
        os._exit(130)
