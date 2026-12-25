"""Tests for scripts/yoto_upload.py, against a stand-in for Yoto's servers."""
import contextlib
import hashlib
import io
import json
import os
import struct
import sys
import tempfile
import threading
import unittest
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent.parent / "scripts"))
import yoto_upload as yoto  # noqa: E402


def box(kind, *parts):
    body = b"".join(parts)
    return struct.pack(">I4s", len(body) + 8, kind) + body


def write_song(path, title, album="Album", artist="Artist", track=1, disc=1, seconds=100, total=0, padding=0):
    def tag(name, value):
        return box(name, box(b"data", bytes(8), value))
    tags = box(b"ilst", tag(b"\xa9nam", title.encode()), tag(b"\xa9alb", album.encode()),
               tag(b"aART", artist.encode()), tag(b"trkn", struct.pack(">HHHH", 0, track, total, 0)),
               tag(b"disk", struct.pack(">HHH", 0, disc, 0)))
    header = box(b"mvhd", bytes(12), struct.pack(">II", 1000, seconds * 1000))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(box(b"ftyp", b"M4A ") + box(b"mdat", bytes(padding))
                     + box(b"moov", header, box(b"udta", box(b"meta", bytes(4), tags))))


class FakeYoto(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"
        self.files, self.cards, self.polls, self.posts = {}, {}, {}, []
        self.puts = 0
        self.valid, self.refresh, self.challenge = None, None, None
        self.rate_limited = self.break_posts = False
        self.reject = set()
        self.guard = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, value=None, **headers):
        self.send_response(code)
        for name, text in headers.items():
            self.send_header(name.replace("_", "-"), text)
        self.end_headers()
        self.wfile.write(json.dumps(value).encode() if value is not None else b"")

    def handle_any(self):
        fake, url = self.server, urllib.parse.urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        query = dict(urllib.parse.parse_qsl(url.query))
        with fake.guard:
            if url.path == "/oauth/token":
                form = dict(urllib.parse.parse_qsl(body.decode()))
                if form["grant_type"] == "authorization_code":
                    digest = hashlib.sha256(form["code_verifier"].encode()).digest()
                    good = yoto.base64.urlsafe_b64encode(digest).rstrip(b"=").decode() == fake.challenge
                else:
                    good = form["refresh_token"] == fake.refresh
                if not good:
                    return self.reply(403, {"error": "invalid_grant"})
                fake.valid, fake.refresh = os.urandom(4).hex(), os.urandom(4).hex()
                return self.reply(200, {"access_token": fake.valid, "refresh_token": fake.refresh, "expires_in": 3600})
            if url.path.startswith("/put/"):
                assert "Authorization" not in self.headers
                assert hashlib.sha256(body).hexdigest() == url.path[5:]
                fake.files[url.path[5:]] = body
                fake.puts += 1
                return self.reply(200)
            if self.headers.get("Authorization") != f"Bearer {fake.valid}":
                return self.reply(401, {"error": "unauthorized"})
            if url.path == "/media/transcode/audio/uploadUrl":
                if fake.rate_limited:
                    fake.rate_limited = False
                    return self.reply(429, {}, Retry_After="0")
                known = query["sha256"] in fake.files
                return self.reply(200, {"upload": {"uploadId": query["sha256"],
                                                   "uploadUrl": None if known else f"{fake.url}/put/{query['sha256']}"}})
            if url.path.endswith("/transcoded"):
                sha = url.path.split("/")[3]
                fake.polls[sha] = fake.polls.get(sha, 0) + 1
                if any(name.encode() in fake.files[sha] for name in fake.reject):
                    return self.reply(200, {"transcode": {"progress": {"phase": "failed"}}})
                if fake.polls[sha] == 1:
                    return self.reply(202, {"transcode": {"progress": {"percent": 10}}})
                return self.reply(200, {"transcode": {"transcodedSha256": "T" + sha[:42], "transcodedInfo": {
                    "format": "opus", "duration": 99, "fileSize": 1234, "channels": "stereo"}}})
            if url.path == "/content/mine":
                return self.reply(200, {"cards": [{"cardId": k, "title": c["title"]} for k, c in fake.cards.items()]})
            if url.path == "/content" and self.command == "POST":
                card = json.loads(body)
                fake.posts.append(card)
                if fake.break_posts:
                    return self.reply(500, {})
                card.setdefault("cardId", f"card{len(fake.posts)}")
                fake.cards[card["cardId"]] = card
                return self.reply(200, {"card": card})
            if url.path.startswith("/content/"):
                return self.reply(200, {"card": fake.cards[url.path.split("/")[2]]})
        self.reply(404, {})

    do_GET = do_POST = do_PUT = handle_any


class Case(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve() / "library"
        self.root.mkdir()
        self.config = Path(folder.name) / "config"


class PlanTests(Case):
    def plan(self):
        return {p.title: p for p in yoto.plan(self.root)}

    def titles(self, name):
        return [song.title for song in self.plan()[name].songs]

    def test_albums_follow_disc_and_track_tags(self):
        write_song(self.root / "A/X/01 Two-one.m4a", "Two-one", "X", "A", 1, 2)
        write_song(self.root / "A/X/02 One-two.m4a", "One-two", "X", "A", 2, 1)
        write_song(self.root / "A/X/01 One-one.m4a", "One-one", "X", "A", 1, 1)
        self.assertEqual(self.titles("X"), ["One-one", "One-two", "Two-one"])

    def test_playlist_folder_keeps_its_order_and_mixed_albums(self):
        for number in (100, 2, 10):
            write_song(self.root / f"Mix/{number:02} S{number}.m4a", f"S{number}", f"Album {number}", track=1)
        self.assertEqual(self.titles("Mix"), ["S2", "S10", "S100"])
        self.assertEqual(len(self.plan()), 1)

    def test_guests_join_the_album_but_other_artists_do_not(self):
        write_song(self.root / "Band/Hits/01 a.m4a", "a", "Hits", "Band", 1)
        write_song(self.root / "Band & Guest/Hits/02 b.m4a", "b", "Hits", "Band & Guest", 2)
        write_song(self.root / "Bandits/Hits/01 c.m4a", "c", "Hits", "Bandits", 1)
        self.assertEqual(sorted(len(p.songs) for p in yoto.plan(self.root)), [1, 2])

    def test_newer_copy_wins_and_gaps_are_noted(self):
        write_song(self.root / "A/X/01 a.m4a", "a", "X", "A", 1, total=3)
        write_song(self.root / "A/X/01 a (2).m4a", "a", "X", "A", 1, total=3)
        write_song(self.root / "A/X/03 c.m4a", "c", "X", "A", 3, total=3)
        os.utime(self.root / "A/X/01 a.m4a", (1, 1))
        album = self.plan()["X"]
        self.assertEqual([s.path.name for s in album.songs], ["01 a (2).m4a", "03 c.m4a"])
        self.assertIn("no recording of track 2", album.notes)

    def test_too_big_splits_between_discs(self):
        for disc in (1, 2, 3):
            for track in range(1, 46):
                write_song(self.root / f"A/X/{disc}-{track:02} s.m4a", f"{disc}.{track}", "X", "A", track, disc)
        parts = yoto.plan(self.root)
        self.assertEqual([len(p.songs) for p in parts], [90, 45])
        self.assertEqual(parts[1].title, "X (Part 2 of 2)")

    def test_choosing(self):
        write_song(self.root / "A/X/01 a.m4a", "a", "X", "A")
        write_song(self.root / "Mix/01 b.m4a", "b")
        playlists = yoto.plan(self.root)
        self.assertEqual([p.title for p in yoto.choose(playlists, ["mix"], [])], ["Mix"])
        self.assertEqual([p.title for p in yoto.choose(playlists, [], ["Mix"])], ["X"])
        with self.assertRaises(yoto.UploadError):
            yoto.choose(playlists, ["nope"], [])


class UploadTests(Case):
    def setUp(self):
        super().setUp()
        self.fake = FakeYoto()
        threading.Thread(target=self.fake.serve_forever, daemon=True).start()
        self.addCleanup(self.fake.server_close)
        self.addCleanup(self.fake.shutdown)
        for name, value in {"API": self.fake.url, "LOGIN": self.fake.url, "CONFIG_DIR": self.config,
                            "POLL_SECONDS": 0.01}.items():
            patch = mock.patch.object(yoto, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        for number in (1, 2, 3):
            write_song(self.root / f"A/X/{number:02} s.m4a", f"Song {number}", "X", "A", number, padding=number)

    def browser(self, url):
        query = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(url).query))
        self.fake.challenge = query["code_challenge"]

        def visit():
            for state in ("forged", query["state"]):
                with contextlib.suppress(urllib.error.HTTPError):
                    urllib.request.urlopen(f"{query['redirect_uri']}?code=c&state={state}").read()
        threading.Thread(target=visit, daemon=True).start()

    def run_script(self, *extra):
        output = io.StringIO()
        with mock.patch.object(yoto.webbrowser, "open", self.browser), contextlib.redirect_stdout(output):
            code = yoto.main(["--library", str(self.root), "--yes", "--client-id", "id", *extra])
        return code, output.getvalue()

    def test_first_upload_then_nothing_to_do(self):
        self.fake.rate_limited = True
        self.assertEqual(self.run_script()[0], 0)
        (card,) = self.fake.cards.values()
        chapters = card["content"]["chapters"]
        self.assertEqual([c["title"] for c in chapters], ["Song 1", "Song 2", "Song 3"])
        self.assertEqual([c["key"] for c in chapters], ["01", "02", "03"])
        track = chapters[0]["tracks"][0]
        self.assertEqual((track["format"], track["channels"], track["duration"]), ("opus", "stereo", 99))
        self.assertTrue(track["trackUrl"].startswith("yoto:#T"))
        self.assertEqual((self.config / "yoto.json").stat().st_mode & 0o777, 0o600)

        self.assertIn("already up to date", self.run_script()[1])
        self.assertEqual((self.fake.puts, len(self.fake.posts)), (3, 1))

    def test_adding_a_song_updates_the_same_card_and_keeps_edits(self):
        self.run_script()
        (card,) = self.fake.cards.values()
        card["title"] = "Renamed"
        card["metadata"]["cover"] = {"imageL": "mine"}
        card["content"]["chapters"][0]["display"] = {"icon16x16": "yoto:#custom"}
        card["content"]["chapters"].append({"title": "Story", "tracks": [{"trackUrl": "yoto:#story"}]})
        write_song(self.root / "A/X/04 s.m4a", "Song 4", "X", "A", 4, padding=4)
        self.assertIn("updated", self.run_script()[1])
        (card,) = self.fake.cards.values()
        self.assertEqual((card["title"], card["metadata"]["cover"]), ("Renamed", {"imageL": "mine"}))
        self.assertEqual([c["title"] for c in card["content"]["chapters"]],
                         ["Song 1", "Song 2", "Song 3", "Song 4", "Story"])
        self.assertEqual(card["content"]["chapters"][0]["display"], {"icon16x16": "yoto:#custom"})
        self.assertEqual(self.fake.puts, 4)

    def test_deleted_card_is_made_again_without_resending_songs(self):
        self.run_script()
        self.fake.cards.clear()
        self.assertIn("created", self.run_script()[1])
        self.assertEqual((len(self.fake.cards), self.fake.puts), (1, 3))

    def test_failed_song_leaves_no_partial_playlist_and_rerun_finishes(self):
        self.fake.reject = {"Song 2"}
        code, output = self.run_script()
        self.assertEqual((code, self.fake.posts), (1, []))
        self.assertIn("Song 2", output)
        self.fake.reject = set()
        self.assertEqual(self.run_script()[0], 0)
        self.assertEqual(self.fake.puts, 3)

    def test_creating_is_not_repeated_when_the_outcome_is_unknown(self):
        self.fake.break_posts = True
        self.assertEqual(self.run_script()[0], 1)
        self.assertEqual(len(self.fake.posts), 1)

    def test_refused_token_is_refreshed_once_across_threads(self):
        self.run_script()
        self.fake.valid = "changed"  # the saved token no longer works
        write_song(self.root / "Mix/01 b.m4a", "b", padding=9)
        self.assertEqual(self.run_script()[0], 0)
        self.assertEqual(json.loads((self.config / "yoto.json").read_text())["refresh_token"], self.fake.refresh)


if __name__ == "__main__":
    unittest.main()
