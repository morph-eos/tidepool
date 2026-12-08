#!/usr/bin/env python3
"""Wrapped: the year in everything that was watched, heard, read and played, as one email.

It reads Floppy's REST API and nothing else: no database access, no other service.
Python standard library only, so it runs from a systemd unit with a bare `python3` and from a laptop for a preview.

Two sources, because the two kinds of things are tracked differently:
  - films, series, music, podcasts: the dated history, one entry per play (or per album and day);
  - games, board games, books, comics, manga: the library, one record per playthrough or reading, with a total (minutes, pages,
    chapters, plays) and the dates it started and ended. The total is spread evenly over the days between the two dates and only
    the part that falls in the year counts. Something still in progress runs until today; something stopped with no end date
    counts on its start date; something with no date at all cannot be placed in any year and is left out. What was finished
    in the year is shown even with no hours or pages recorded; what was only started, with nothing recorded, is not.

What it borrows, and from whom (the way the hosted recaps are built, not their look):
  - Spotify Wrapped and YouTube Music Recap: one big number per card, ranked lists with pictures, the first artist's own card,
    how the ranking moved, a "character" derived from habits by plain rules, discoveries.
  - Last.fm "Year in Music": the listening clock (hour of day), month by month, the repeat champion.
  - Letterboxd and Trakt year reviews: films and hours, first and last of the year, rewatches, series finished.
  - Goodreads "Year in Books" and Steam Replay: what was finished, pages, hours per game.

Everything is computed here at the time of sending; nothing is stored. The covers are fetched then and travel inside the mail
(inside the file for a preview), so they show even where a mail client blocks remote pictures.

Usage:
  FLOPPY_URL=https://track.example.org FLOPPY_TOKEN_FILE=/path/token  wrapped.py --year 2026 --out wrapped.html          # preview only
  ... wrapped.py --year 2026 --send --to me@example.org --from "Recap <recap@example.org>" --smtp-host smtp.example.org --smtp-user USER --smtp-password-file /path/pw
"""
import argparse
import base64
import collections
import concurrent.futures
import datetime as dt
import html
import http.client
import ipaddress
import json
import os
import re
import smtplib
import socket
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
from email.message import EmailMessage
from zoneinfo import ZoneInfo

# --- what the kinds are called, and their colour (the same palette in the bars and the cards) ---------------------------------
KIND = {  # media_type in Floppy -> our group
    "music": "music", "movie": "movie", "tv": "tv", "season": "tv", "episode": "tv", "anime": "anime",
    "podcast": "podcast", "video": "video",
}
LIBRARY = {"game": "game", "boardgame": "board", "book": "read", "comic": "read", "manga": "read"}   # read from the library, not from the history
UNIT = {"book": ("pagina", "pagine"), "comic": ("numero", "numeri"), "manga": ("capitolo", "capitoli"), "boardgame": ("partita", "partite")}
LABEL = {"music": "Musica", "movie": "Film", "tv": "Serie", "anime": "Anime", "read": "Letture", "game": "Giochi",
         "board": "Giochi da tavolo", "podcast": "Podcast", "video": "Video"}
COLOR = {"music": "#7c5cff", "movie": "#e5484d", "tv": "#e08a00", "anime": "#d6409f", "read": "#2f9e6b", "game": "#0f8fd1",
         "board": "#8b6f47", "podcast": "#b44fe0", "video": "#64748b"}
STATUS = {0: "Planning", 1: "In progress", 2: "Paused", 3: "Completed", 4: "Dropped"}
PLATFORMS = {"pc", "playstation", "xbox", "nintendo switch", "switch", "android", "ios", "mac", "linux", "steam deck"}
MONTHS = ["gennaio", "febbraio", "marzo", "aprile", "maggio", "giugno", "luglio", "agosto", "settembre", "ottobre", "novembre", "dicembre"]
WEEKDAYS = ["lunedì", "martedì", "mercoledì", "giovedì", "venerdì", "sabato", "domenica"]
INK, MUTED, FAINT = "#14121c", "#5b6472", "#98a1ae"


EXTRA_HEADERS = {}   # e.g. the Host header, when Floppy is reached on the loopback by a program on the same machine


def num(n):
    return f"{int(round(n)):,}".replace(",", ".")


def dec(x):
    return f"{x:.1f}".replace(".0", "").replace(".", ",")


def hm(minutes):
    minutes = int(round(minutes))
    if minutes < 60:
        return f"{minutes} min"
    h, m = divmod(minutes, 60)
    return f"{num(h)} h {m:02d}" if m and h < 100 else f"{num(h)} h"


def hours(minutes):
    return num(minutes / 60) if minutes >= 600 else dec(minutes / 60)


def plural(n, one, many):
    return f"{num(n)} {one if round(n) == 1 else many}"


def day_name(d):
    return f"{d.day} {MONTHS[d.month - 1]}"


def the_day(d):
    """With the article, as Italian wants it."""
    return ("l'" if d.day in (8, 11) else "il ") + day_name(d)


# --- reading Floppy ------------------------------------------------------------------------------------------------------------
def api(base, token, path, params=None, timeout=300):
    url = f"{base}/api/v1/{path}" + (f"?{urllib.parse.urlencode(params)}" if params else "")
    req = urllib.request.Request(url, headers={"Authorization": f"Token {token}", "Accept": "application/json", **EXTRA_HEADERS})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def paged(base, token, path, params, size):
    """Every result of a paginated endpoint."""
    offset = 0
    while True:
        page = api(base, token, path, {**params, "limit": str(size), "offset": str(offset)})
        rows = page.get("results", [])
        yield from rows
        offset += len(rows)
        if not rows or not page.get("pagination", {}).get("next"):
            return


def fetch_history(base, token, start, end, media_types=None, extra=None):
    """All the entries between two dates (flat list, newest first), read day by day.

    The day-grouped listing is served from Floppy's cache; `flat=1` would rebuild the whole range at every page, which for a
    year of music takes longer than Floppy's own web server waits for an answer.
    """
    q = {"max_entries_per_day": "200", "start_date": start.isoformat(), "end_date": end.isoformat(), **(extra or {})}
    if media_types:
        q["media_type"] = ",".join(media_types)
    out = []
    try:
        for day in paged(base, token, "history/", q, 14):
            if day.get("entries_truncated"):
                print(f"warning: {day.get('date')} has more entries than Floppy returns for one day", file=sys.stderr)
            out.extend(day.get("entries", []))
    except urllib.error.HTTPError as e:
        sys.exit(f"Floppy answered {e.code} for the history ({e.reason})" + ("; is the token right?" if e.code in (401, 403) else ""))
    return out


def fetch_library(base, token, media_type):
    try:
        return list(paged(base, token, f"media/{media_type}/", {}, 200))
    except urllib.error.HTTPError as e:
        print(f"warning: no {media_type} library ({e.code})", file=sys.stderr)
        return []


def fetch_consumptions(base, token, media_type, row):
    """Every playthrough (or reading) of one library item; the listing only carries the latest one."""
    item = row.get("item") or {}
    path = "media/{}/{}/{}/history/".format(media_type, *(urllib.parse.quote(str(item.get(k)), safe="") for k in ("source", "media_id")))
    try:
        return list(paged(base, token, path, {}, 200)) or [row]
    except urllib.error.HTTPError:
        return [row]


# --- the history (films, series, music) ----------------------------------------------------------------------------------------
class Entry:
    __slots__ = ("kind", "title", "sub", "at", "minutes", "plays", "score", "genres", "show", "image")

    def __init__(self, row, tz):
        mt = row.get("media_type", "")
        self.kind = KIND.get(mt, "video")
        item = row.get("item") or {}
        self.plays = max(int(row.get("play_count") or 1), 1)
        self.minutes = float(row.get("runtime_minutes") or 0)
        self.score = row.get("score")
        genres = row.get("genres") or item.get("genres") or []
        self.genres = [g for g in genres if g][:3]   # a track can carry ten tags: the first ones say what it is
        raw = row.get("end_date") or row.get("played_at_local") or row.get("start_date")
        self.at = dt.datetime.fromisoformat(raw.replace("Z", "+00:00")).astimezone(tz)
        self.image = next((u for u in (row.get("poster"), (row.get("album") or {}).get("image"), item.get("image")) if str(u or "").startswith("http")), None)
        if self.kind == "music":   # one entry is an album on a day: its plays, not one track's
            self.title, self.sub = row.get("title"), row.get("artist_name") or (row.get("album") or {}).get("artist_name") or ""
            self.show = row.get("title")
        elif self.kind in ("tv", "anime"):   # an episode entry: `show` is the series, the item the episode
            self.show = (row.get("show") or {}).get("title") or row.get("title") or item.get("title")
            self.title, self.sub = row.get("title") or item.get("title"), row.get("episode_code") or row.get("episode_label") or ""
        else:
            self.title, self.sub, self.show = row.get("title") or item.get("title"), "", None

    @property
    def day(self):
        return self.at.date()


def history_entries(rows, tz, year=None):
    out = [Entry(r, tz) for r in rows if r.get("media_type") in KIND]
    return [e for e in out if year is None or e.day.year == year]


# --- the library (games, books, comics, manga) ---------------------------------------------------------------------------------
def local_date(raw, tz):
    return dt.datetime.fromisoformat(raw.replace("Z", "+00:00")).astimezone(tz).date() if raw else None


class Play:
    """One playthrough or reading: a total and (maybe) the days it went from and to."""

    def __init__(self, media_type, item, row, tz):
        self.media_type, self.kind = media_type, LIBRARY[media_type]
        self.key = (media_type, item.get("source"), str(item.get("media_id")))
        self.title, self.image = item.get("title") or "?", item.get("image")
        status = row.get("status")
        self.status = STATUS.get(status, status)
        self.amount = float(row.get("progress") or 0)
        if media_type == "book" and not self.amount and self.status == "Completed":
            self.amount = float(item.get("number_of_pages") or 0)
        self.score = float(row["score"]) if row.get("score") not in (None, "") else None
        self.start, self.end = local_date(row.get("start_date"), tz), local_date(row.get("end_date"), tz)
        note = (row.get("notes") or "").strip()
        self.platform = note if note.lower() in PLATFORMS else None

    def span(self, today):
        if self.start and self.end:
            return min(self.start, self.end), max(self.start, self.end)
        if self.end:
            return self.end, self.end
        if self.start:
            return (self.start, max(self.start, today)) if self.status == "In progress" else (self.start, self.start)
        return None

    def months(self, year, today):
        """({month: amount that falls in it}, part of the total that falls in the year); None if there is no date at all."""
        span = self.span(today)
        if span is None:
            return None
        first, last = span
        days = (last - first).days + 1
        lo, hi = max(first, dt.date(year, 1, 1)), min(last, dt.date(year, 12, 31))
        per_month = collections.defaultdict(float)
        d = lo
        while d <= hi:
            per_month[d.month] += self.amount / days
            d += dt.timedelta(days=1)
        return per_month, max((hi - lo).days + 1, 0) / days

    @property
    def finished_on(self):
        return (self.end or self.start) if self.status == "Completed" else None


class Title:
    """Everything one game or book did in the year."""

    def __init__(self, plays, year, today):
        p = plays[0]
        self.media_type, self.kind, self.title, self.image = p.media_type, p.kind, p.title, p.image
        self.amount = self.previous = 0.0
        self.months = collections.defaultdict(float)
        self.platforms = collections.defaultdict(float)
        self.estimated = self.touched = self.finished = False
        self.since = None
        self.score = None
        for p in plays:
            self.score = self.score or p.score
            share = p.months(year, today)
            if share is None:
                continue
            per_month, part = share
            before = p.months(year - 1, today)[0]
            self.previous += sum(before.values())
            got = sum(per_month.values())
            self.amount += got
            for m, v in per_month.items():
                self.months[m] += v
            if p.platform:
                self.platforms[p.platform] += got
            if part > 0:
                self.touched = True
                self.estimated |= p.amount > 0 and part < 0.999
                if p.start:
                    self.since = min(self.since or p.start, p.start)
            if p.finished_on and p.finished_on.year == year:
                self.finished = True
        self.new = bool(self.since and self.since.year == year)
        self.shown = self.touched and (self.finished or self.amount >= 1)


def library_titles(plays, year, today):
    by_key = collections.defaultdict(list)
    for p in plays:
        by_key[p.key].append(p)
    return [Title(v, year, today) for v in by_key.values()]


# --- music: tracks -------------------------------------------------------------------------------------------------------------
def track_plays(base, token, rows, year, tz):
    """[(plays in the year, track row)] from the music library: each track carries its number of plays and the first and last date.

    Only a track played both in the year and outside it needs its own history to tell the two apart.
    """
    out = []
    for r in rows:
        first, last = local_date(r.get("start_date"), tz), local_date(r.get("end_date"), tz)
        if not last or last.year < year or (first and first.year > year):
            continue
        if first and first.year == last.year == year:
            plays = int(r.get("progress") or 1)
        else:
            plays = sum(int(e.get("play_count") or 1) for e in track_history(base, token, r, year))
        if plays:
            out.append((plays, r))
    return out


def track_history(base, token, row, year):
    item = row.get("item") or {}
    return fetch_history(base, token, dt.date(year, 1, 1), dt.date(year, 12, 31), ["music"], {"media_id": item.get("media_id"), "source": item.get("source")})


def top_tracks(base, token, plays, year, tz, n=5):
    """The first tracks with their artist, cover, minutes and the day each was played most.

    The same song on two releases is two records in the library: records with the same title and artist add up.
    """
    by_title = collections.defaultdict(list)
    for count, row in plays:
        by_title[(row.get("item") or {}).get("title", "").casefold()].append((count, row))
    merged = {}
    for group in sorted(by_title.values(), key=lambda g: -sum(c for c, _ in g))[:n * 3]:
        for count, row in sorted(group, key=lambda x: -x[0]):
            item = row.get("item") or {}
            entries = history_entries(track_history(base, token, row, year), tz, year)
            artist = entries[0].sub if entries else ""
            key = (item.get("title", "").casefold(), artist.casefold())
            t = merged.setdefault(key, {"title": item.get("title"), "artist": artist, "plays": 0, "minutes": 0.0,
                                        "image": item.get("image") or (entries[0].image if entries else None), "days": collections.Counter()})
            t["plays"] += count
            t["minutes"] += count * float(item.get("runtime_minutes") or 0)
            for e in entries:
                t["days"][e.day] += e.plays
    return sorted(merged.values(), key=lambda t: -t["plays"])[:n]


# --- the numbers ---------------------------------------------------------------------------------------------------------------
def streak(days):
    best = cur = 0
    prev = best_end = None
    for d in sorted(days):
        cur = cur + 1 if prev is not None and (d - prev).days == 1 else 1
        if cur > best:
            best, best_end = cur, d
        prev = d
    return best, best_end


def artist_ranking(entries):
    c = collections.Counter()
    for e in entries:
        if e.sub:
            c[e.sub] += e.plays
    return [a for a, _ in c.most_common()]


def ranking_change(music, previous_music, year):
    """This year's artists against last year's; with no real year before, the second half of the year against the first."""
    if sum(e.plays for e in previous_music) >= 100:
        old, new, labels = previous_music, music, (str(year - 1), str(year))
    else:
        old = [e for e in music if e.day.month <= 6]
        new = [e for e in music if e.day.month > 6]
        labels = ("Prima metà", "Seconda metà")
    if sum(e.plays for e in old) < 50 or sum(e.plays for e in new) < 50:
        return None
    a, b_ = artist_ranking(old), artist_ranking(new)
    pos = {name: i for i, name in enumerate(a)}
    climbers = [(pos[n] - i, n, pos[n] + 1, i + 1) for i, n in enumerate(b_[:10]) if n in pos and pos[n] > i]
    return {"labels": labels, "old": a[:5], "new": b_[:5], "pos": pos, "climber": max(climbers) if climbers else None}


def music_stats(entries, previous, older, tracks, year):
    k = {"minutes": sum(e.minutes for e in entries), "plays": sum(e.plays for e in entries)}
    k["artists"], artist_min, albums, genres, per_day = (collections.Counter() for _ in range(5))
    covers = collections.defaultdict(collections.Counter)
    months = collections.defaultdict(collections.Counter)
    for e in entries:
        k["artists"][e.sub] += e.plays
        artist_min[e.sub] += e.minutes
        albums[(e.show, e.sub)] += e.plays
        per_day[e.day] += e.plays
        months[e.day.month][e.sub] += e.plays
        for g in e.genres:
            genres[g] += e.plays
        if e.image:
            covers[e.sub][e.image] += e.plays
            covers[(e.show, e.sub)][e.image] += e.plays
    k["image"] = lambda key: covers[key].most_common(1)[0][0] if covers.get(key) else None
    k["albums"], k["genres"] = albums.most_common(5), genres.most_common(4)
    k["months"] = {m: c.most_common(1)[0] for m, c in months.items()}
    k["n_artists"], k["n_tracks"], k["tracks"] = len(k["artists"]), len({r.get("item_id") for _, r in tracks}), None
    k["top_day"] = per_day.most_common(1)[0] if per_day else None
    k["per_active_day"] = k["plays"] / len(per_day) if per_day else 0
    first = min(entries, key=lambda e: e.at)
    k["first"] = (first.day, first.show, first.sub)
    name = k["artists"].most_common(1)[0][0]
    own = [e for e in entries if e.sub == name]
    own_days = collections.Counter()
    for e in own:
        own_days[e.day] += e.plays
    k["star"] = {"name": name, "plays": k["artists"][name], "minutes": artist_min[name], "share": k["artists"][name] / k["plays"],
                 "since": min(e.day for e in own), "days": len(own_days), "best_day": own_days.most_common(1)[0], "image": k["image"](name)}
    k["discoveries"] = None
    if older:   # only meaningful if the history goes back before the year
        known = {e.sub for e in older}
        k["discoveries"] = sorted((a for a in k["artists"] if a and a not in known), key=lambda a: -k["artists"][a])
    k["change"] = ranking_change(entries, previous, year)
    return k


def screen_stats(kind, es, finished_series):
    k = {"n": sum(e.plays for e in es) if kind == "movie" else len(es), "minutes": sum(e.minutes for e in es)}
    titles, titles_min, genres, images, scores = collections.Counter(), collections.Counter(), collections.Counter(), {}, {}
    for e in es:
        name = e.show or e.title
        titles[name] += e.plays
        titles_min[name] += e.minutes
        images.setdefault(name, e.image)
        if e.score:
            scores[name] = float(e.score)
        for g in e.genres:
            genres[g] += e.plays
    k["titles"], k["titles_min"], k["images"], k["scores"] = titles, titles_min, images, scores
    k["genres"] = genres.most_common(4)
    k["first"], k["last"] = min(es, key=lambda e: e.at), max(es, key=lambda e: e.at)
    per_day = collections.defaultdict(list)
    for e in es:
        per_day[e.day].append(e)
    d, day_es = max(per_day.items(), key=lambda kv: sum(x.minutes for x in kv[1]))
    k["binge"] = (d, len(day_es), sum(x.minutes for x in day_es))
    k["rewatched"] = [(t, c) for t, c in titles.most_common() if c > 1] if kind == "movie" else []
    k["longest"] = max(es, key=lambda e: e.minutes)
    k["finished"] = finished_series if kind == "tv" else []
    return k


def compute(data, year, tz):
    entries, previous, older_music, titles = data["entries"], data["previous"], data["older_music"], data["titles"]
    s = {"year": year}
    by_kind = collections.defaultdict(list)
    for e in entries:
        by_kind[e.kind].append(e)

    minutes = {k: sum(e.minutes for e in es) for k, es in by_kind.items()}
    games = sorted((t for t in titles if t.kind == "game"), key=lambda t: -t.amount)
    if any(t.amount for t in games):
        minutes["game"] = sum(t.amount for t in games)
    s["minutes"] = {k: v for k, v in minutes.items() if v}
    s["total_minutes"] = sum(s["minutes"].values())
    prev_by_kind = collections.defaultdict(float)
    for e in previous:
        prev_by_kind[e.kind] += e.minutes
    prev_by_kind["game"] = sum(t.previous for t in games)
    s["prev_by_kind"], s["previous_minutes"] = dict(prev_by_kind), sum(prev_by_kind.values())

    # day by day, only from what carries a real date and time: hours spread over a span would invent busy days
    per_day = collections.defaultdict(lambda: collections.defaultdict(float))
    month = collections.defaultdict(lambda: collections.defaultdict(float))
    clock, week = [0.0] * 24, [0.0] * 7
    for e in entries:
        per_day[e.day][e.kind] += e.minutes
        month[e.day.month][e.kind] += e.minutes
        clock[e.at.hour] += e.minutes
        week[e.at.weekday()] += e.minutes
    for t in games:
        for m, v in t.months.items():
            month[m]["game"] += v
    s["month"], s["clock"], s["week"], s["timed_minutes"] = month, clock, week, sum(clock)
    s["active_days"] = len(per_day)
    s["streak"], s["streak_end"] = streak(per_day.keys())
    if per_day:
        d, kinds = max(per_day.items(), key=lambda kv: sum(kv[1].values()))
        s["busiest_day"], s["busiest_minutes"] = d, sum(kinds.values())
        s["busiest_kind"] = max(kinds.items(), key=lambda kv: kv[1])[0]

    s["music"] = music_stats(by_kind["music"], [e for e in previous if e.kind == "music"], older_music, data["tracks"], year) if by_kind.get("music") else None
    if s["music"]:
        s["music"]["tracks"] = data["top_tracks"]
    s["screen"] = {k: screen_stats(k, by_kind[k], data["finished_series"]) for k in ("movie", "tv", "anime", "podcast", "video") if by_kind.get(k)}
    s["games"] = [t for t in games if t.shown]
    s["board"] = [t for t in titles if t.kind == "board" and t.shown]
    s["read"] = sorted((t for t in titles if t.kind == "read" and t.shown), key=lambda t: (not t.finished, -t.amount))
    s["persona"] = persona(s)
    return s


def persona(s):
    """A character from plain rules (no scoring system hidden here): at most three, each with the fact behind it."""
    out = []
    t = s["timed_minutes"]
    if t > 0:
        clock = s["clock"]
        night = sum(clock[h] for h in (22, 23, 0, 1, 2, 3, 4)) / t
        morning = sum(clock[h] for h in range(5, 10)) / t
        weekend = (s["week"][5] + s["week"][6]) / t
        if night >= 0.30:
            out.append(("🦉", "Nottambulo", f"{night:.0%} di quello che hai guardato e ascoltato è tra le 22 e le 5"))
        if morning >= 0.25:
            out.append(("🌅", "Mattiniero", f"{morning:.0%} dei tuoi minuti è prima delle 10"))
        if weekend >= 0.50:
            out.append(("🛋️", "Da fine settimana", f"{weekend:.0%} del tuo tempo è sabato e domenica"))
    if s.get("busiest_minutes", 0) >= 360:
        out.append(("🏃", "Maratoneta", f"{the_day(s['busiest_day'])} hai passato {hm(s['busiest_minutes'])} tra schermi e cuffie"))
    if s["music"] and s["music"]["star"]["share"] >= 0.12:
        st = s["music"]["star"]
        out.append(("💜", "Fedelissimo", f"un ascolto su {round(1 / st['share'])} è di {st['name']}"))
    big = [k for k, v in s["minutes"].items() if v >= 0.10 * max(s["total_minutes"], 1)]
    if len(big) >= 4:
        out.append(("🎨", "Eclettico", f"{len(big)} mondi diversi, ognuno oltre un decimo del tuo anno"))
    if not out and s["streak"] >= 14:
        out.append(("📅", "Costante", f"{s['streak']} giorni di fila con qualcosa di tuo"))
    if not out:
        out.append(("⚖️", "Regolare", "nessuna abitudine che spicca: un anno ben distribuito"))
    return out[:3]


# --- the page: tables and inline styles only, because it is an email ------------------------------------------------------------
def esc(x):
    return html.escape(str(x))


def b(x):
    return f"<b>{esc(x)}</b>"


def table(rows, style="", extra=""):
    return f'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="{style}" {extra}>{rows}</table>'


def small(url):
    """The catalogues' smaller renditions (a recap does not need posters at full size), always over https."""
    if url.startswith("http://"):   # some catalogues' addresses are recorded without it
        url = "https://" + url[len("http://"):]
    for old, new in (("/t_original/", "/t_cover_big/"), ("/t/p/w500/", "/t/p/w185/"), ("/t/p/original/", "/t/p/w185/")):
        url = url.replace(old, new)
    if urllib.parse.urlsplit(url).hostname == "coverartarchive.org":
        url = url.replace("-500.", "-250.")
    return url


def cover(url, name, w, h, radius=8, color="#d9d4ea", fluid=False):
    if url and str(url).startswith("http"):
        size = f"width:100%;max-width:{w}px;height:auto;aspect-ratio:{w}/{h};margin:0 auto" if fluid else f"width:{w}px;height:{h}px"
        return (f'<img src="{esc(small(url))}" width="{w}" height="{h}" alt="{esc(name[:24])}" '
                f'style="display:block;{size};object-fit:cover;border-radius:{radius}px;border:0;background:{color};font-size:11px;color:{INK}">')
    size = f"width:100%;max-width:{w}px;margin:0 auto" if fluid else f"width:{w}px"
    return (f'<div style="{size};height:{h}px;line-height:{h}px;border-radius:{radius}px;background:{color};text-align:center;'
            f'font-size:{max(14, w // 3)}px;font-weight:800;color:{INK}">{esc(name[:1].upper())}</div>')


def round_cover(url, name, size):
    return cover(url, name, size, size, size // 2)


def shelf(items, cols, w, h):
    """A grid of covers: items are (image, title, caption)."""
    rows = ""
    for i in range(0, len(items), cols):
        cells = ""
        for image, title, caption in items[i:i + cols]:
            cap = f'<div style="font-size:11px;color:{MUTED};line-height:1.3">{esc(caption)}</div>' if caption else ""
            cells += (f'<td width="{100 // cols}%" valign="top" align="center" style="padding:6px 3px;overflow-wrap:anywhere">{cover(image, title, w, h, fluid=True)}'
                      f'<div style="font-size:12px;color:{INK};font-weight:600;line-height:1.3;margin-top:5px">{esc(title if len(title) <= 70 else title[:68] + "…")}</div>{cap}</td>')
        cells += f'<td width="{100 // cols}%"></td>' * (cols - len(items[i:i + cols]))
        rows += f"<tr>{cells}</tr>"
    return table(rows, "margin-top:6px;table-layout:fixed")


def pill(text, bg="#ffffff", color=INK):
    return f'<span style="display:inline-block;background:{bg};color:{color};border:2px solid {INK};border-radius:40px;padding:4px 18px;font-size:15px;font-weight:800">★ {esc(text)}</span>'


def card(title, color, body, big=None, caption=None):
    big_html = f'<div style="font-size:42px;line-height:1.05;font-weight:800;color:{color};margin:2px 0">{esc(big)}</div>' if big else ""
    cap_html = f'<div style="color:{MUTED};font-size:14px;margin-bottom:10px">{esc(caption)}</div>' if caption else ""
    return table(f'<tr><td style="background:#ffffff;border-radius:18px;border-top:6px solid {color};padding:20px 20px">'
                 f'<div style="font-size:12px;letter-spacing:.12em;text-transform:uppercase;color:{color};font-weight:800">{esc(title)}</div>{big_html}{cap_html}{body}</td></tr>', "margin:0 0 18px")


def slide(gradient, fallback, body):
    """A full-colour card, like one screen of a story."""
    return table(f'<tr><td align="center" bgcolor="{fallback}" style="background-color:{fallback};background-image:{gradient};border-radius:22px;padding:26px 20px">{body}</td></tr>', "margin:0 0 18px")


def heading(text):
    return f'<div style="margin-top:18px;font-weight:800;color:{INK};font-size:16px">{esc(text)}</div>'


def chart_list(items, start=1):
    """The numbered chart: (image, round?, name, sub, value)."""
    rows = ""
    for i, (image, is_round, name, sub, value) in enumerate(items, start):
        pic = round_cover(image, name, 54) if is_round else cover(image, name, 54, 54)
        sub_html = f'<div style="font-size:13px;color:{MUTED}">{esc(sub)}</div>' if sub else ""
        line = "" if i == start + len(items) - 1 else "border-bottom:1px dashed #c9cdd6;"
        rows += (f'<tr><td width="34" style="{line}padding:8px 0"><div style="width:30px;height:30px;line-height:30px;background:{INK};color:#fff;border-radius:6px;text-align:center;font-size:17px;font-weight:800">{i}</div></td>'
                 f'<td width="66" style="{line}padding:8px 0 8px 10px">{pic}</td>'
                 f'<td style="{line}padding:8px 8px"><div style="font-size:16px;font-weight:700;color:{INK};line-height:1.3">{esc(name)}</div>{sub_html}</td>'
                 f'<td align="right" style="{line}padding:8px 0;font-size:13px;color:{MUTED};white-space:nowrap">{esc(value)}</td></tr>')
    return table(rows, "margin-top:6px")


def facts(rows):
    rows = [r for r in rows if r]
    if not rows:
        return ""
    return f'<ul style="margin:14px 0 0;padding:0 0 0 18px;color:{INK};font-size:15px;line-height:1.55">' + "".join(f"<li>{r}</li>" for r in rows) + "</ul>"


def change(now, before):
    """Against the year before; a large jump reads better as a multiple than as a percentage."""
    if not before:
        return None
    r = now / before
    if r >= 3:
        return f"{r:.0f} volte l'anno prima"
    return f"{(r - 1):+.0%} rispetto all'anno prima".replace("-", "−")


# --- music ---------------------------------------------------------------------------------------------------------------------
def music_star(m):
    st = m["star"]
    d, c = st["best_day"]
    body = (f'<div style="font-size:13px;letter-spacing:.14em;text-transform:uppercase;font-weight:800;color:{INK}">Il tuo artista dell\'anno</div>'
            f'<div style="font-size:32px;font-weight:800;color:{INK};line-height:1.15;margin:6px 0 16px">{esc(st["name"])}</div>'
            f'<table role="presentation" cellpadding="0" cellspacing="0"><tr><td style="border:5px dotted {INK};border-radius:120px;padding:6px">{round_cover(st["image"], st["name"], 176)}</td></tr></table>'
            f'<table role="presentation" cellpadding="0" cellspacing="0" style="margin-top:18px"><tr><td align="center" style="background:#ffffff;border:2px solid {INK};padding:14px 18px;color:{INK};font-size:15px;line-height:1.55">'
            f'<b>Avete passato un bel po\' di tempo insieme.</b><br>{plural(st["plays"], "ascolto", "ascolti")}, {hm(st["minutes"])}, in {plural(st["days"], "giorno diverso", "giorni diversi")}.<br>'
            f'La prima volta {the_day(st["since"])}; {the_day(d)} ben {plural(c, "ascolto", "ascolti")} in un giorno.</td></tr></table>')
    return slide("linear-gradient(160deg,#bfe4ff,#e9dcff)", "#d3e0ff", body)


def music_artists(m, year):
    items = [(m["image"](a), True, a, "", plural(c, "ascolto", "ascolti")) for a, c in m["artists"].most_common(5)]
    body = (f'<div style="font-size:18px;color:{INK};font-weight:600;margin-bottom:8px">I tuoi artisti top del…</div>{pill(str(year))}'
            + table(f'<tr><td style="background:#ffffff;border-radius:14px;padding:6px 12px">{chart_list(items)}</td></tr>', "margin-top:16px;text-align:left", 'align="left"'))
    return slide("linear-gradient(180deg,#a9dcff,#eef5ff)", "#cfe8ff", body)


def music_tracks(m):
    if not m["tracks"]:
        return ""
    t = m["tracks"][0]
    body = (f'<div style="font-size:28px;font-weight:800;color:#1d5fa8;letter-spacing:.04em;margin-bottom:14px">BRANI TOP</div>'
            f'<table role="presentation" cellpadding="0" cellspacing="0"><tr><td align="center" bgcolor="#ffc9cf" style="background-color:#ffc9cf;background-image:linear-gradient(180deg,#ffffff,#ff9aa8);border-radius:10px;padding:16px">'
            f'{cover(t["image"], t["title"], 220, 220, 4)}<div style="font-size:18px;font-weight:800;color:{INK};margin-top:12px;max-width:220px">{esc(t["title"])}</div>'
            f'<div style="font-size:14px;color:{INK}">{esc(t["artist"])}</div><div style="font-size:14px;color:{MUTED}">{plural(t["plays"], "ascolto", "ascolti")}'
            f'{" · " + hm(t["minutes"]) if t["minutes"] else ""}</div></td></tr></table>')
    rest = [(x["image"], False, x["title"], x["artist"], f'{x["plays"]}×') for x in m["tracks"][1:]]
    if rest:
        body += table(f'<tr><td style="background:#ffffff;border-radius:14px;padding:6px 12px">{chart_list(rest, 2)}</td></tr>', "margin-top:16px;text-align:left")
    return slide("linear-gradient(180deg,#8fc4ff,#dcd6ff)", "#bcd2ff", body)


def music_change(m):
    c = m["change"]
    if not c:
        return ""

    def column(names, label, mark):
        rows = f'<tr><td colspan="3" align="center" style="padding:0 0 8px">{pill(label)}</td></tr>'
        for i, a in enumerate(names):
            arrow = ""
            if mark:
                before = c["pos"].get(a)
                if before is None:
                    arrow = '<span style="color:#b8328b;font-size:11px;font-weight:800">NEW</span>'
                elif before > i:
                    arrow = f'<span style="color:#178a4c;font-weight:800">↑{before - i}</span>'
                elif before < i:
                    arrow = f'<span style="color:#c23b3b;font-weight:800">↓{i - before}</span>'
                else:
                    arrow = f'<span style="color:{FAINT};font-weight:800">=</span>'
            rows += (f'<tr><td width="40" style="padding:4px 0">{round_cover(m["image"](a), a, 34)}</td><td style="padding:4px 6px;font-size:13px;color:{INK};line-height:1.25"><b>{i + 1}.</b> {esc(a)}</td>'
                     f'<td align="right" style="font-size:13px;white-space:nowrap">{arrow}</td></tr>')
        return table(rows)

    body = f'<div style="font-size:18px;color:{INK};font-weight:700;margin-bottom:12px">Vediamo com\'è cambiata la classifica!</div>'
    body += table(f'<tr><td width="48%" valign="top" style="background:#ffffff;border-radius:14px;padding:12px 8px">{column(c["old"], c["labels"][0], False)}</td><td width="4%"></td>'
                  f'<td width="48%" valign="top" style="background:#ffffff;border-radius:14px;padding:12px 8px">{column(c["new"], c["labels"][1], True)}</td></tr>')
    if c["climber"]:
        _, name, was, now = c["climber"]
        elided = (1, 8, 11)
        body += (f'<div style="margin-top:14px;font-size:15px;color:{INK}">Chi è salito di più: {b(name)}, '
                 f'{"dall\'" if was in elided else "dal "}{was}º {"all\'" if now in elided else "al "}{now}º posto.</div>')
    return slide("linear-gradient(180deg,#cfe9ff,#ffffff)", "#dff0ff", body)


def music_rest(m, s, color):
    body = heading("Gli album")
    body += shelf([(m["image"]((al, a)), al, f"{a} · {c}×") for (al, a), c in m["albums"][:3]], 3, 140, 140)
    body += heading("La colonna sonora, mese per mese")
    body += shelf([(m["image"](m["months"][k][0]), m["months"][k][0], f"{MONTHS[k - 1][:3]} · {m['months'][k][1]}×") for k in sorted(m["months"])], 4, 76, 76)
    out = []
    if m["genres"]:
        out.append("Generi: " + ", ".join(b(g) for g, _ in m["genres"]))
    best = max(((c, t, d) for t in m["tracks"] for d, c in t["days"].items()), key=lambda x: x[0], default=None)
    if best and best[0] >= 3:
        c, t, d = best
        out.append(f"Il campione delle ripetizioni: {b(t['title'])}, {c} volte {the_day(d)}")
    if m["top_day"]:
        d, c = m["top_day"]
        out.append(f"Il giorno più musicale: {b(day_name(d))}, {plural(c, 'ascolto', 'ascolti')}")
    d, album, artist = m["first"]
    out.append(f"Il primo ascolto dell'anno: {b(album)} di {esc(artist)}, {the_day(d)}")
    out.append(f"In media {m['per_active_day']:.0f} ascolti nei giorni in cui hai ascoltato")
    if m["discoveries"]:
        out.append(f"Nuovi artisti per te: {b(len(m['discoveries']))}; il primo per ascolti è {b(m['discoveries'][0])}")
    ch = change(m["minutes"], s["prev_by_kind"].get("music", 0))
    if ch:
        out.append(f"Tempo di ascolto: {esc(ch)}")
    caption = f"{plural(m['plays'], 'ascolto', 'ascolti')} · {plural(m['n_artists'], 'artista', 'artisti')} · {plural(m['n_tracks'], 'brano', 'brani')}"
    return card(LABEL["music"], color, body + facts(out), f"{hours(m['minutes'])} ore", caption)


def section_music(s):
    m = s["music"]
    return music_star(m) + music_artists(m, s["year"]) + music_tracks(m) + music_change(m) + music_rest(m, s, COLOR["music"])


# --- films and series ----------------------------------------------------------------------------------------------------------
def section_screen(kind, k, s):
    color = COLOR[kind]
    noun = {"movie": ("film", "film"), "tv": ("episodio", "episodi"), "anime": ("episodio", "episodi"), "podcast": ("episodio", "episodi"), "video": ("video", "video")}[kind]
    big = f"{num(k['n'])} {noun[0] if k['n'] == 1 else noun[1]}"
    cap = f"{hours(k['minutes'])} ore · {plural(len(k['titles']), 'titolo', 'titoli')}"
    body = ""
    if kind == "movie":
        order = sorted(k["titles"], key=lambda t: (-k["scores"].get(t, 0), -k["titles"][t]))
        items = []
        for t in order[:12]:
            tag = f"{k['scores'][t]:g}/10" if t in k["scores"] else (f"{k['titles'][t]} volte" if k["titles"][t] > 1 else "")
            items.append((k["images"].get(t), t, tag))
        body += shelf(items, 4, 92, 138)
        if len(order) > 12:
            body += f'<div style="font-size:13px;color:{MUTED};margin-top:6px">e altri {len(order) - 12}: {esc(", ".join(order[12:]))}</div>'
    else:
        body += heading("Quello che ti ha preso più tempo")
        body += chart_list([(k["images"].get(t), False, t, plural(k["titles"][t], "episodio", "episodi"), hm(m)) for t, m in k["titles_min"].most_common(5)])
        if k["finished"]:
            body += heading("Portate a termine")
            body += shelf([(image, title, "finita") for title, image in k["finished"][:8]], 4, 92, 138)
    out = []
    if k["genres"]:
        out.append("Generi: " + ", ".join(b(g) for g, _ in k["genres"]))
    if k["scores"]:
        out.append("Voto medio: " + b(dec(sum(k["scores"].values()) / len(k["scores"]))))
    first, last = k["first"].show or k["first"].title, k["last"].show or k["last"].title
    if k["n"] > 1 and first != last:
        out.append(f"Il primo dell'anno: {b(first)} ({day_name(k['first'].day)}); l'ultimo: {b(last)} ({day_name(k['last'].day)})")
    d, n, m = k["binge"]
    if n > 1:
        out.append(f"La giornata più piena: {b(day_name(d))}, {hm(m)} ({num(n)} {noun[1]})")
    if k["rewatched"]:
        t, c = k["rewatched"][0]
        out.append(f"Rivisto: {b(t)}, {c} volte" + (f" (e altri {len(k['rewatched']) - 1})" if len(k["rewatched"]) > 1 else ""))
    if kind == "movie" and k["longest"].minutes:
        out.append(f"Il più lungo: {b(k['longest'].title)}, {hm(k['longest'].minutes)}")
    ch = change(k["minutes"], s["prev_by_kind"].get(kind, 0))
    if ch:
        out.append(f"Tempo: {esc(ch)}")
    return card(LABEL[kind], color, body + facts(out), big, cap)


# --- games and reading ---------------------------------------------------------------------------------------------------------
def approx(t):
    return "≈ " if t.estimated else ""


def section_games(s):
    games = s["games"]
    if not games:
        return ""
    color = COLOR["game"]
    timed = [t for t in games if t.amount >= 1]
    total = sum(t.amount for t in timed)
    out_html = ""
    if timed:
        top = timed[0]
        note = f"dal {top.since.year}, qui solo la parte del {s['year']}" if top.estimated and top.since else ("finito" if top.finished else "")
        out_html += slide("linear-gradient(160deg,#10243f,#0f8fd1)", "#10243f",
                          '<div style="font-size:13px;letter-spacing:.14em;text-transform:uppercase;font-weight:800;color:#bfe9ff;margin-bottom:14px">Il gioco dell\'anno</div>'
                          f'{cover(top.image, top.title, 176, 235, 10)}<div style="font-size:26px;font-weight:800;color:#fff;margin-top:14px;line-height:1.2">{esc(top.title)}</div>'
                          f'<div style="font-size:34px;font-weight:800;color:#eaff7a">{approx(top)}{hm(top.amount)}</div><div style="font-size:14px;color:#d5eaf7">{esc(note)}</div>')
    body = ""
    if len(timed) > 1:
        body += heading("La classifica")
        body += chart_list([(t.image, False, t.title, f"dal {t.since.year}" if t.since and t.since.year < s["year"] else ("nuovo" if t.new else ""), approx(t) + hm(t.amount)) for t in timed[:8]])
        if len(timed) > 8:
            body += f'<div style="font-size:13px;color:{MUTED};margin-top:6px">e poi: {esc(", ".join(f"{t.title} ({hm(t.amount)})" for t in timed[8:]))}</div>'
    done = [t for t in games if t.finished]
    if done:
        body += heading(f"Finiti nel {s['year']}")
        body += shelf([(t.image, t.title, (approx(t) + hm(t.amount)) if t.amount >= 1 else "ore non segnate") for t in done[:12]], 4, 92, 123)
    out = []
    new = [t for t in games if t.new]
    if new:
        out.append(f"Cominciati quest'anno: {b(len(new))}")
    platforms = collections.Counter()
    for t in games:
        platforms.update(t.platforms)
    if platforms and sum(platforms.values()) > 0:
        out.append("Dove hai giocato: " + ", ".join(f"{b(p)} {v / sum(platforms.values()):.0%}" for p, v in platforms.most_common(4) if v > 0))
    ch = change(total, s["prev_by_kind"].get("game", 0))
    if ch and total:
        out.append(f"Tempo: {esc(ch)}")
    body += facts(out)
    if any(t.estimated for t in games):
        body += (f'<div style="margin-top:10px;font-size:12px;color:{FAINT};line-height:1.45">≈ partita a cavallo di più anni: le ore sono divise in parti uguali tra i giorni, dall\'inizio alla fine '
                 f'(o a oggi se è in corso), e qui conta solo il {s["year"]}.</div>')
    return out_html + card(LABEL["game"], color, body, f"{hours(total)} ore" if total else plural(len(games), "gioco", "giochi"), plural(len(games), "gioco", "giochi") if total else None)


def amount_text(t):
    if t.amount < 1:
        return ""
    one, many = UNIT.get(t.media_type, ("", ""))
    return approx(t) + plural(t.amount, one, many)


def section_shelf(title, kind, titles, s):
    """Books, comics, manga and board games: what moved in the year."""
    if not titles:
        return ""
    done = [t for t in titles if t.finished]
    other = [t for t in titles if not t.finished]
    body = ""
    if done:
        body += heading(f"Finiti nel {s['year']}") + shelf([(t.image, t.title, amount_text(t) or "finito") for t in done[:12]], 4, 92, 138)
    if other:
        body += heading("In lettura" if kind == "read" else "Giocati") + shelf([(t.image, t.title, amount_text(t)) for t in other[:12]], 4, 92, 138)
    pages = sum(t.amount for t in titles if t.media_type == "book")
    big = plural(len(done), "finito", "finiti") if done else plural(len(titles), "titolo", "titoli")
    return card(title, COLOR[kind], body, big, f"{plural(pages, 'pagina', 'pagine')} di libri" if pages >= 1 else None)


# --- the year as a whole -------------------------------------------------------------------------------------------------------
def month_chart(s):
    kinds = [k for k in COLOR if any(s["month"][m].get(k) for m in range(1, 13))]
    peak = max((sum(s["month"][m].values()) for m in range(1, 13)), default=0) or 1
    rows = []
    for m in range(1, 13):
        tot = sum(s["month"][m].values())
        cells = "".join(f'<td style="background:{COLOR[k]};height:12px;width:{max(100 * s["month"][m].get(k, 0) / peak, 0):.1f}%;font-size:1px;line-height:1px">&nbsp;</td>' for k in kinds if s["month"][m].get(k))
        bar = table(f'<tr>{cells}<td style="font-size:1px">&nbsp;</td></tr>') if tot else ""
        rows.append(f'<tr><td style="padding:3px 10px 3px 0;font-size:13px;color:{MUTED};width:40px">{MONTHS[m - 1][:3].capitalize()}</td><td style="padding:3px 0">{bar}</td>'
                    f'<td style="padding:3px 0 3px 10px;font-size:13px;color:{MUTED};text-align:right;white-space:nowrap;width:60px">{hours(tot) + " h" if tot else ""}</td></tr>')
    legend = " ".join(f'<span style="color:{COLOR[k]};font-weight:700;font-size:13px">■ {esc(LABEL[k])}</span>' for k in kinds)
    return table("".join(rows)) + f'<div style="margin-top:8px">{legend}</div>'


def clock_chart(s):
    peak = max(s["clock"]) or 1
    cols = "".join(f'<td valign="bottom" style="padding:0 1px"><div style="background:#7c5cff;border-radius:2px 2px 0 0;height:{max(2, int(56 * v / peak))}px"></div></td>' for v in s["clock"])
    labels = "".join(f'<td colspan="6" style="font-size:10px;color:{FAINT}">{h}:00</td>' for h in range(0, 24, 6))
    return table(f"<tr>{cols}</tr><tr>{labels}</tr>", "margin-top:8px;table-layout:fixed")


def counts(s):
    out = []
    if s["music"]:
        out.append((s["music"]["plays"], "brani"))
    for kind, noun in (("movie", "film"), ("tv", "episodi"), ("anime", "episodi anime"), ("podcast", "podcast")):
        if kind in s["screen"]:
            out.append((s["screen"][kind]["n"], noun))
    if s["games"]:
        out.append((len(s["games"]), "giochi"))
    if s["read"]:
        out.append((len(s["read"]), "letture"))
    return out


def build(s, name):
    year = s["year"]
    tot = s["total_minutes"]
    days = tot / 60 / 24
    comparable = sum(v for k, v in s["minutes"].items() if s["prev_by_kind"].get(k))
    ch = change(tot, s["previous_minutes"]) if comparable >= 0.9 * tot else None   # a kind tracked only from this year would look like growth
    chips = "".join(f'<span style="display:inline-block;background:#ffffff;color:{INK};border-radius:30px;padding:5px 12px;margin:4px;font-size:13px;font-weight:700">{num(n)} {esc(what)}</span>' for n, what in counts(s))
    parts = [slide("linear-gradient(150deg,#2a1463,#7c5cff 55%,#ff6ea9)", "#4a2a9c",
                   f'{pill(str(year), "#eaff7a")}<div style="font-size:15px;color:#e9e2ff;margin-top:18px">Quest\'anno hai passato</div>'
                   f'<div style="font-size:68px;line-height:1.02;font-weight:800;color:#fff;margin:4px 0">{esc(hours(tot))} ore</div>'
                   f'<div style="color:#fff;font-size:16px;line-height:1.5">tra le tue cose, in {plural(s["active_days"], "giorno", "giorni")}.'
                   f'{" Sono " + esc(dec(days)) + " giorni interi." if days >= 1 else ""}{(" " + esc(ch) + ".") if ch else ""}</div><div style="margin-top:14px">{chips}</div>')]

    order = sorted(s["minutes"].items(), key=lambda kv: -kv[1])
    if order:
        split = "".join(f'<td style="background:{COLOR[k]};height:16px;width:{100 * v / tot:.1f}%;font-size:1px">&nbsp;</td>' for k, v in order)
        rows = "".join(f'<tr><td style="padding:3px 0;font-size:15px;color:{COLOR[k]};font-weight:700">{esc(LABEL[k])}</td><td style="padding:3px 0;text-align:right;font-size:15px;color:{INK}">{esc(hm(v))}'
                       f'<span style="color:{FAINT}"> · {100 * v / tot:.0f}%</span></td></tr>' for k, v in order)
        parts.append(card("Dove è andato il tempo", "#4b5565", table(f"<tr>{split}</tr>", "margin:6px 0 8px") + table(rows)))

    if s["music"]:
        parts.append(section_music(s))
    for kind, k in s["screen"].items():
        parts.append(section_screen(kind, k, s))
    parts.append(section_games(s))
    parts.append(section_shelf(LABEL["read"], "read", s["read"], s))
    parts.append(section_shelf(LABEL["board"], "board", s["board"], s))

    out = []
    if s.get("busiest_day"):
        out.append(f"Il giorno più pieno: {b(day_name(s['busiest_day']))} ({esc(WEEKDAYS[s['busiest_day'].weekday()])}), {hm(s['busiest_minutes'])}, soprattutto {esc(LABEL[s['busiest_kind']].lower())}")
    if s["streak"] > 1:
        out.append(f"La serie più lunga: {b(plural(s['streak'], 'giorno', 'giorni'))} di fila, fino {'all' + chr(39) if s['streak_end'].day in (8, 11) else 'al '}{day_name(s['streak_end'])}")
    if s["timed_minutes"] > 0:
        h = max(range(24), key=lambda i: s["clock"][i])
        wd = max(range(7), key=lambda i: s["week"][i])
        out.append("L'ora in cui ti fermi di più: " + b(str(h) + ":00") + "; il giorno della settimana: " + b(WEEKDAYS[wd]))
    parts.append(card("L'anno, mese per mese", "#4b5565", month_chart(s) + facts(out)))
    if s["timed_minutes"] > 0:
        parts.append(card("L'orologio di un anno", "#4b5565", clock_chart(s), None, "Quanto tempo di film, serie, musica e podcast in ogni ora del giorno"))

    pers = "".join(f'<div style="margin-top:14px"><div style="font-size:34px;line-height:1.1">{icon}</div><div style="font-size:26px;font-weight:800;color:{INK}">{esc(n)}</div>'
                   f'<div style="color:{INK};font-size:14px">{esc(why)}</div></div>' for icon, n, why in s["persona"])
    parts.append(slide("linear-gradient(160deg,#eaff7a,#9ff0d0)", "#eaff7a", f'<div style="font-size:13px;letter-spacing:.14em;text-transform:uppercase;font-weight:800;color:{INK}">E tu, quest\'anno, sei…</div>{pers}'))

    foot = f'<div style="color:{FAINT};font-size:12px;text-align:center;margin:6px 0 24px;line-height:1.5">Calcolato sul tuo server dal tuo tracker, per il {year}.<br>{esc(name)}</div>'
    return (f'<!doctype html><html lang="it"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Il tuo {year}</title></head>'
            f'<body style="margin:0;background:#f1f2f6;font-family:-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif">'
            + table(f'<tr><td align="center" style="padding:18px 10px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px"><tr><td>{"".join(parts)}{foot}</td></tr></table></td></tr>')
            + "</body></html>")


def text_version(s):
    lines = [f"Il tuo {s['year']}", f"{hours(s['total_minutes'])} ore in {s['active_days']} giorni."]
    for k, v in sorted(s["minutes"].items(), key=lambda kv: -kv[1]):
        lines.append(f"- {LABEL[k]}: {hm(v)}")
    m = s["music"]
    if m:
        lines.append("Artisti: " + ", ".join(a for a, _ in m["artists"].most_common(5)))
        if m["tracks"]:
            lines.append("Brani: " + ", ".join(f"{t['title']} ({t['plays']}x)" for t in m["tracks"]))
    done = [t.title for t in s["games"] + s["read"] if t.finished]
    if done:
        lines.append("Finiti: " + ", ".join(done))
    lines.append("Il carattere: " + ", ".join(n for _, n, _ in s["persona"]))
    lines.append("Apri la versione HTML per il resto.")
    return "\n".join(lines)


# --- the covers, fetched once and carried along ----------------------------------------------------------------------------------
def public_https(url):
    """Only an https address on the public internet: the addresses come from what people typed into the tracker."""
    u = urllib.parse.urlsplit(url)
    if u.scheme != "https" or not u.hostname:
        return False
    try:
        found = socket.getaddrinfo(u.hostname, u.port or 443, proto=socket.IPPROTO_TCP)
    except (OSError, ValueError):
        return False
    return all(ipaddress.ip_address(a[4][0].split("%")[0]).is_global for a in found)


class PublicRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if newurl.startswith("http://"):
            newurl = "https://" + newurl[len("http://"):]
        return super().redirect_request(req, fp, code, msg, headers, newurl) if public_https(newurl) else None


def fetch_image(url, limit=600_000, attempts=3):
    if not public_https(url):
        return None
    opener = urllib.request.build_opener(PublicRedirects)
    for _ in range(attempts):   # the picture hosts are free services and now and then one request fails
        try:
            with opener.open(urllib.request.Request(url, headers={"User-Agent": "yearly-recap/1.0"}), timeout=30) as r:
                kind, data = r.headers.get_content_type(), r.read(limit + 1)
        except (OSError, ValueError, http.client.HTTPException):
            continue
        return (kind.split("/")[1], data) if kind.startswith("image/") and len(data) <= limit else None
    return None


def fetch_covers(page, budget=6_000_000):
    """{address as written in the page: (image subtype, bytes)}. What cannot be fetched stays a remote picture."""
    written = list(dict.fromkeys(re.findall(r'<img src="(https://[^"]+)"', page)))
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        got = pool.map(fetch_image, (html.unescape(u) for u in written))
    out, used = {}, 0
    for url, image in zip(written, got, strict=True):
        if image and used + len(image[1]) <= budget:
            out[url] = image
            used += len(image[1])
    return out


def with_sources(page, sources):
    for url, source in sources.items():
        page = page.replace(f'<img src="{url}"', f'<img src="{source}"')
    return page


def message(subject, sender, to, text, page, covers):
    m = EmailMessage()
    m["Subject"], m["From"], m["To"] = subject, sender, to
    m.set_content(text)
    cids = {url: f"cover{i}.{os.urandom(8).hex()}@recap" for i, url in enumerate(covers)}
    m.add_alternative(with_sources(page, {url: "cid:" + cid for url, cid in cids.items()}), subtype="html")
    part = m.get_payload()[1]
    for url, (subtype, data) in covers.items():
        part.add_related(data, maintype="image", subtype=subtype, cid=f"<{cids[url]}>")
    return m


# --- main ----------------------------------------------------------------------------------------------------------------------
def collect(base, token, year, tz, today):
    first, last = dt.date(year, 1, 1), dt.date(year, 12, 31)
    plays = []
    for media_type in LIBRARY:
        for row in fetch_library(base, token, media_type):
            item = row.get("item") or {}
            plays.extend(Play(media_type, item, c, tz) for c in fetch_consumptions(base, token, media_type, row))
    finished_series = {}
    for media_type in ("tv", "anime"):
        for row in fetch_library(base, token, media_type):
            end = local_date(row.get("end_date"), tz)
            item = row.get("item") or {}
            if STATUS.get(row.get("status"), row.get("status")) == "Completed" and end and end.year == year:
                finished_series[item.get("title")] = item.get("image")
    entries = history_entries(fetch_history(base, token, first, last), tz, year)
    tracks = track_plays(base, token, fetch_library(base, token, "music"), year, tz) if any(e.kind == "music" for e in entries) else []
    return {
        "entries": entries,
        "previous": history_entries(fetch_history(base, token, dt.date(year - 1, 1, 1), dt.date(year - 1, 12, 31)), tz),
        "older_music": history_entries(fetch_history(base, token, dt.date(1990, 1, 1), dt.date(year - 1, 12, 31), ["music"]), tz),
        "titles": library_titles(plays, year, today),
        "finished_series": list(finished_series.items()),
        "tracks": tracks,
        "top_tracks": top_tracks(base, token, tracks, year, tz),
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--year", type=int, default=dt.date.today().year)
    ap.add_argument("--url", default=os.environ.get("FLOPPY_URL"))
    ap.add_argument("--token-file", default=os.environ.get("FLOPPY_TOKEN_FILE"))
    ap.add_argument("--host-header", help="send this Host header (Floppy answers only to its own name: use it with --url http://127.0.0.1:PORT)")
    ap.add_argument("--tz", default=os.environ.get("TZ") or "UTC")
    ap.add_argument("--name", default="", help="shown in the footer")
    ap.add_argument("--out", help="write the HTML here")
    ap.add_argument("--send", action="store_true")
    ap.add_argument("--to"); ap.add_argument("--from", dest="sender")
    ap.add_argument("--smtp-host"); ap.add_argument("--smtp-port", type=int, default=587)
    ap.add_argument("--smtp-user"); ap.add_argument("--smtp-password-file")
    ap.add_argument("--smtp-plain", action="store_true", help="no TLS (a local mail sink)")
    ap.add_argument("--subject")
    a = ap.parse_args()
    if not a.url or not a.token_file:
        sys.exit("FLOPPY_URL and FLOPPY_TOKEN_FILE (or --url, --token-file) are needed")
    if a.host_header:
        EXTRA_HEADERS["Host"] = a.host_header
    base = a.url.rstrip("/")
    token = open(a.token_file).read().strip()
    tz = ZoneInfo(a.tz)
    y = a.year
    data = collect(base, token, y, tz, dt.datetime.now(tz).date())
    if not data["entries"] and not any(t.touched for t in data["titles"]):
        print(f"nothing tracked in {y}: no recap")
        return
    s = compute(data, y, tz)
    page = build(s, a.name)
    covers = fetch_covers(page) if a.out or a.send else {}
    if a.out:
        whole = with_sources(page, {u: f"data:image/{kind};base64,{base64.b64encode(data).decode()}" for u, (kind, data) in covers.items()})
        open(a.out, "w", encoding="utf-8").write(whole)
        print(f"wrote {a.out} ({len(whole)} bytes, {len(covers)} covers inside)")
    if a.send:
        if not (a.to and a.sender and a.smtp_host):
            sys.exit("--send needs --to, --from and --smtp-host")
        subject = a.subject or f"Il tuo {y}: {hours(s['total_minutes'])} ore tra musica, film, giochi e letture"
        m = message(subject, a.sender, a.to, text_version(s), page, covers)
        pw = open(a.smtp_password_file).read().strip() if a.smtp_password_file else None
        with smtplib.SMTP(a.smtp_host, a.smtp_port, timeout=60) as c:
            if not a.smtp_plain:
                c.starttls(context=ssl.create_default_context())
            if a.smtp_user and pw:
                c.login(a.smtp_user, pw)
            c.send_message(m)


if __name__ == "__main__":
    main()
