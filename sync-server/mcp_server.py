"""MCP (Model Context Protocol) endpoint: lets Claude read the manga lists and add titles.

Two layers, both standard library only:

* ``MangaTools``: the tool implementations. They reuse the ``MangaDex``/``AniList`` clients from
  ``clients.py`` (the same instances as the sync loop; the clients lock their own token and
  pacing state) and keep a short cache so repeated calls don't hit the APIs again.
* ``McpServer``: the Streamable HTTP transport, JSON-RPC over ``POST``. Every request gets a
  single JSON response (no SSE stream, no session state), which the spec allows and which is all
  these tools need. Protocol revisions 2024-11-05 to 2025-11-25 (the ``initialize`` handshake).

Recommending titles is left to Claude: the server only supplies data and the write actions.
"""

from __future__ import annotations

import json
import logging
import re
import threading
import time

from syncer import AL_TO_MD, MD_TO_AL, al_score_to_md

log = logging.getLogger("mcp")

STATUSES = ["reading", "plan_to_read", "completed", "on_hold", "dropped", "re_reading"]
# a title in one of these is not moved to plan_to_read unless the user explicitly asked for it
PROTECTED = {"reading", "re_reading", "completed"}
DETAILS_MAX_AGE = 24 * 3600
TAG_GROUPS = ("genre", "theme", "format")
ORDERS = {
    "relevance": {"relevance": "desc"},
    "follows": {"followedCount": "desc"},
    "rating": {"rating": "desc"},
    "latest_chapter": {"latestUploadedChapter": "desc"},
    "newest": {"createdAt": "desc"},
    "year": {"year": "desc"},
}
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)


class ToolError(Exception):
    """A problem the caller can fix (bad id, unknown tag...): reported back as a tool error."""


def parse_manga_id(value) -> str:
    match = UUID_RE.search(str(value or ""))
    if not match:
        raise ToolError(f"not a MangaDex title id or URL: {value!r} (expected a UUID such as "
                        "'a1c7c817-4e59-43b7-9365-09675a149a6f')")
    return match.group(0).lower()


def _localized(value, *langs):
    value = value if isinstance(value, dict) else {}
    for lang in langs:
        if value.get(lang):
            return value[lang]
    return next(iter(value.values()), None)


def pick_title(attrs) -> str:
    title = _localized(attrs.get("title"), "en", "ja-ro", "ko-ro", "zh-ro")
    if not title:
        for alt in attrs.get("altTitles") or []:
            title = _localized(alt, "en")
            if title:
                break
    return title or "(untitled)"


def alt_titles(attrs, limit=5) -> list[str]:
    main = pick_title(attrs)
    out = []
    for alt in attrs.get("altTitles") or []:
        for lang in ("en", "ja-ro", "ja", "ko", "zh"):
            t = (alt or {}).get(lang)
            if t and t != main and t not in out:
                out.append(t)
    return out[:limit]


def tag_names(attrs, groups=TAG_GROUPS) -> list[str]:
    names = []
    for tag in attrs.get("tags") or []:
        a = tag.get("attributes") or {}
        if a.get("group") in groups:
            name = _localized(a.get("name"), "en")
            if name:
                names.append(name)
    return sorted(names)


def _al_link(attrs):
    al = (attrs.get("links") or {}).get("al") if isinstance(attrs.get("links"), dict) else None
    return int(al) if al and str(al).isdigit() else None


def _compact(text, limit):
    text = re.sub(r"\s+", " ", text or "").strip()
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


class MangaTools:
    def __init__(self, md, al, *, syncer=None, dry_run=False, on_change=None, cache_seconds=300,
                 clock=time.time):
        self.md = md
        self.al = al
        self.syncer = syncer
        self.dry_run = dry_run
        self.on_change = on_change
        self.cache_seconds = cache_seconds
        self.clock = clock
        self._lock = threading.Lock()  # one snapshot build at a time
        self._details: dict[str, tuple[float, dict]] = {}
        self._snapshot = None

    # data
    def _details_for(self, ids, *, fresh=False) -> dict[str, dict]:
        now = self.clock()
        missing = [i for i in ids if fresh or i not in self._details or now - self._details[i][0] > DETAILS_MAX_AGE]
        if missing:
            for manga_id, attrs in self.md.manga_details(missing).items():
                self._details[manga_id] = (now, attrs)
        return {i: self._details[i][1] for i in ids if i in self._details}

    def _anilist_id(self, manga_id, attrs):
        al_id = _al_link(attrs or {})
        if al_id is None and self.syncer is not None:
            # the sync loop also pairs titles it found by searching MangaDex
            al_id = self.syncer.state.get("links", {}).get(manga_id)
        return al_id

    def snapshot(self, refresh=False) -> dict:
        with self._lock:
            snap = self._snapshot
            if snap and not refresh and self.clock() - snap["at"] < self.cache_seconds:
                return snap
            statuses = self.md.reading_statuses()
            ids = list(statuses)
            details = self._details_for(ids)
            ratings = self.md.ratings(ids) if ids else {}
            read = self.md.read_chapters(ids) if ids else {}
            al_list = self.al.manga_list()
            snap = {"at": self.clock(), "statuses": statuses, "details": details, "ratings": ratings,
                    "read": read, "al": al_list}
            self._snapshot = snap
            return snap

    def invalidate(self):
        with self._lock:
            self._snapshot = None

    def _chapters_read(self, manga_id, read_ids, al_entry):
        """Highest chapter read: AniList progress, or MangaDex read markers matched against the
        sync loop's cached chapter list. Falls back to the number of chapters marked read."""
        best = al_entry["progress"] if al_entry else 0
        cache = (self.syncer.state.get("aggregates", {}).get(manga_id) if self.syncer is not None else None)
        read_ids = set(read_ids or [])
        if cache and read_ids:
            for ch in cache.get("chapters", []):
                if ch.get("number") is not None and read_ids & set(ch.get("ids", [])):
                    best = max(best, ch["number"])
        elif not best:
            best = len(read_ids)
        return int(best) if float(best).is_integer() else best

    def _mine(self, snap, manga_id, attrs):
        al_id = self._anilist_id(manga_id, attrs)
        al_entry = snap["al"].get(al_id) if al_id else None
        rating = snap["ratings"].get(manga_id)
        if rating is None and al_entry and al_entry.get("score"):
            rating = al_score_to_md(al_entry["score"])
        return {
            "status": snap["statuses"].get(manga_id),
            "anilist_id": al_id,
            "anilist_status": AL_TO_MD.get(al_entry["status"]) if al_entry else None,
            "chapters_read": self._chapters_read(manga_id, snap["read"].get(manga_id), al_entry),
            "my_score": rating,
        }

    # read tools
    def get_lists(self, status=None, include_tags=True, refresh=False):
        if status and status not in STATUSES + ["anilist_only"]:
            raise ToolError(f"unknown status {status!r}; use one of {STATUSES + ['anilist_only']}")
        snap = self.snapshot(refresh=refresh)
        lists = {s: [] for s in STATUSES}
        linked = set()
        for manga_id, md_status in snap["statuses"].items():
            attrs = snap["details"].get(manga_id, {})
            mine = self._mine(snap, manga_id, attrs)
            if mine["anilist_id"]:
                linked.add(mine["anilist_id"])
            if status and status != md_status:
                continue
            entry = {"title": pick_title(attrs), "mangadex_id": manga_id, "anilist_id": mine["anilist_id"],
                     "chapters_read": mine["chapters_read"], "my_score": mine["my_score"]}
            if mine["anilist_status"] and mine["anilist_status"] != md_status:
                entry["anilist_status"] = mine["anilist_status"]
            if include_tags:
                entry["tags"] = tag_names(attrs)
            lists.setdefault(md_status, []).append(entry)
        anilist_only = []
        for al_id, e in snap["al"].items():
            md_status = AL_TO_MD.get(e["status"])
            if al_id in linked or (status and status not in ("anilist_only", md_status)):
                continue
            entry = {"title": (e.get("titles") or ["(untitled)"])[0], "anilist_id": al_id,
                     "status": md_status, "chapters_read": e.get("progress", 0),
                     "my_score": al_score_to_md(e.get("score"))}
            if include_tags:
                entry["genres"] = e.get("genres", [])
            anilist_only.append(entry)
        for entries in lists.values():
            entries.sort(key=lambda x: x["title"].lower())
        anilist_only.sort(key=lambda x: x["title"].lower())
        if status and status != "anilist_only":
            lists = {status: lists[status]}
        elif status == "anilist_only":
            lists = {}
        return {
            "as_of": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(snap["at"])),
            "counts": {**{s: len(v) for s, v in lists.items()}, "anilist_only": len(anilist_only)},
            "mangadex": lists,
            "anilist_only": anilist_only,
            "notes": "my_score is 1-10 (null = unrated). chapters_read is the highest chapter read. "
                     "anilist_only = on the AniList list but not followed on MangaDex (or not linkable).",
        }

    def get_title(self, manga_id):
        manga_id = parse_manga_id(manga_id)
        attrs = self._details_for([manga_id], fresh=True).get(manga_id)
        if attrs is None:
            raise ToolError(f"no MangaDex title with id {manga_id}")
        try:
            stats = self.md.statistics([manga_id]).get(manga_id, {})
        except Exception as e:  # stats are a nice-to-have
            log.warning("statistics failed for %s: %s", manga_id, e)
            stats = {}
        snap = self.snapshot()
        mine = self._mine(snap, manga_id, attrs)
        al_id = mine["anilist_id"]
        mal = (attrs.get("links") or {}).get("mal") if isinstance(attrs.get("links"), dict) else None
        return {
            "title": pick_title(attrs),
            "alt_titles": alt_titles(attrs),
            "mangadex_id": manga_id,
            "mangadex_url": f"https://mangadex.org/title/{manga_id}",
            "anilist_id": al_id,
            "anilist_url": f"https://anilist.co/manga/{al_id}" if al_id else None,
            "myanimelist_url": f"https://myanimelist.net/manga/{mal}" if mal else None,
            "description": _compact(_localized(attrs.get("description"), "en"), 2500),
            "genres": tag_names(attrs, ("genre",)),
            "themes": tag_names(attrs, ("theme",)),
            "format": tag_names(attrs, ("format",)),
            "content_warnings": tag_names(attrs, ("content",)),
            "publication_status": attrs.get("status"),
            "demographic": attrs.get("publicationDemographic"),
            "year": attrs.get("year"),
            "content_rating": attrs.get("contentRating"),
            "original_language": attrs.get("originalLanguage"),
            "last_chapter": attrs.get("lastChapter") or None,
            "community_rating": round(stats["rating"], 2) if stats.get("rating") else None,
            "follows": stats.get("follows"),
            "mine": mine,
        }

    def search_manga(self, title=None, tags=(), exclude_tags=(), demographic=(), publication_status=(),
                     content_rating=None, order=None, limit=10, hide_my_titles=False):
        tags, exclude_tags = list(tags or []), list(exclude_tags or [])
        if not title and not tags:
            raise ToolError("give a title and/or at least one tag")
        known = self.md.tags() if (tags or exclude_tags) else {}
        unknown = [t for t in tags + exclude_tags if t.lower() not in known]
        if unknown:
            raise ToolError(f"unknown MangaDex tag(s) {unknown}. Valid tags: "
                            + ", ".join(sorted(t["name"] for t in known.values())))
        order = order or ("relevance" if title else "follows")
        if order == "relevance" and not title:
            order = "follows"
        limit = max(1, min(int(limit or 10), 50))
        snap = self.snapshot()
        mine = snap["statuses"]
        results = self.md.search(
            title, limit=min(100, limit * 3) if hide_my_titles else limit,
            included_tags=[known[t.lower()]["id"] for t in tags],
            excluded_tags=[known[t.lower()]["id"] for t in exclude_tags],
            demographics=demographic or (), statuses=publication_status or (),
            content_ratings=content_rating or None, order=ORDERS[order],
        )
        hidden = 0
        if hide_my_titles:
            kept = [r for r in results if r["id"] not in mine]
            hidden = len(results) - len(kept)
            results = kept
        results = results[:limit]
        try:
            stats = self.md.statistics([r["id"] for r in results]) if results else {}
        except Exception as e:
            log.warning("statistics failed: %s", e)
            stats = {}
        out = []
        for r in results:
            st = stats.get(r["id"], {})
            out.append({
                "title": pick_title(r),
                "mangadex_id": r["id"],
                "anilist_id": _al_link(r),
                "year": r.get("year"),
                "publication_status": r.get("status"),
                "demographic": r.get("publicationDemographic"),
                "content_rating": r.get("contentRating"),
                "tags": tag_names(r),
                "community_rating": round(st["rating"], 2) if st.get("rating") else None,
                "follows": st.get("follows"),
                "description": _compact(_localized(r.get("description"), "en"), 300),
                "my_status": mine.get(r["id"]),
            })
        res = {"results": out, "order": order}
        if hide_my_titles:
            res["hidden_already_on_my_lists"] = hidden
        return res

    # write tools
    def _write(self, report, description, fn, *args, **kwargs):
        report["actions"].append(("[dry run] " if self.dry_run else "") + description)
        if self.dry_run:
            return
        try:
            fn(*args, **kwargs)
        except Exception as e:
            report["errors"].append(f"{description}: {e}")
            log.error("failed: %s: %s", description, e)

    def _current(self, manga_id):
        """Fresh status on both sides (never decide a write from a stale cache)."""
        attrs = self._details_for([manga_id]).get(manga_id)
        if attrs is None:
            raise ToolError(f"no MangaDex title with id {manga_id}")
        md_status = self.md.reading_statuses().get(manga_id)
        al_id = self._anilist_id(manga_id, attrs)
        al_entry = self.al.manga_list().get(al_id) if al_id else None
        return attrs, md_status, al_id, al_entry

    def _finish(self, report):
        self.invalidate()
        if self.on_change and not self.dry_run and report["actions"]:
            self.on_change()  # let the sync loop pick it up right away
        report["result"] = "failed" if report["errors"] and len(report["errors"]) == len(report["actions"]) else (
            "partly_done" if report["errors"] else report["result"])
        return report

    def set_status(self, manga_id, status, allow_downgrade=True):
        manga_id = parse_manga_id(manga_id)
        if status not in STATUSES:
            raise ToolError(f"unknown status {status!r}; use one of {STATUSES}")
        attrs, md_status, al_id, al_entry = self._current(manga_id)
        al_status = AL_TO_MD.get(al_entry["status"]) if al_entry else None
        report = {"title": pick_title(attrs), "mangadex_id": manga_id, "anilist_id": al_id,
                  "previous": {"mangadex": md_status, "anilist": al_status},
                  "result": "done", "actions": [], "errors": []}
        if self.dry_run:
            report["dry_run"] = True
        if md_status == status and (not al_id or al_status == status):
            report["result"] = "unchanged"
            return report
        protected = [s for s in (md_status, al_status) if s in PROTECTED and s != status]
        if protected and not allow_downgrade:
            report["result"] = "refused"
            report["reason"] = (f"this title is already '{protected[0]}'. Moving it to '{status}' would downgrade "
                                "it; ask the user first and call again with allow_downgrade=true if they confirm.")
            return report
        if md_status != status:
            self._write(report, f"MangaDex: status {md_status} -> {status}", self.md.set_status, manga_id, status)
        if al_id and al_status != status:
            self._write(report, f"AniList {al_id}: status {al_status} -> {status}",
                        self.al.save, al_id, status=MD_TO_AL[status])
        if not al_id:
            report["note"] = "No AniList link on MangaDex for this title, so only MangaDex was changed."
        return self._finish(report)

    def add_to_plan_to_read(self, manga_id, allow_downgrade=False):
        report = self.set_status(manga_id, "plan_to_read", allow_downgrade=allow_downgrade)
        if report["result"] in ("done", "partly_done"):
            report["result"] = "added" if report["result"] == "done" else report["result"]
            report["aidoku"] = "Aidoku adds it to the 'Plan to Read' category the next time the app opens."
        elif report["result"] == "unchanged":
            report["result"] = "already_planned"
        return report

    def rate(self, manga_id, score):
        manga_id = parse_manga_id(manga_id)
        score = int(score)
        if not 0 <= score <= 10:
            raise ToolError("score must be 1-10, or 0 to remove the rating")
        attrs, _, al_id, al_entry = self._current(manga_id)
        report = {"title": pick_title(attrs), "mangadex_id": manga_id, "anilist_id": al_id,
                  "result": "done", "actions": [], "errors": []}
        if self.dry_run:
            report["dry_run"] = True
        self._write(report, f"MangaDex: rating -> {score or 'removed'}", self.md.set_rating, manga_id, score or None)
        if al_entry:
            self._write(report, f"AniList {al_id}: score -> {score * 10}/100", self.al.save, al_id,
                        score_raw=score * 10)
        return self._finish(report)


# tool definitions -----------------------------------------------------------------------------

_ID = {"type": "string", "description": "MangaDex title id (UUID) or a mangadex.org/title/... URL."}

TOOLS = [
    {
        "name": "get_lists",
        "title": "Get my manga lists",
        "description": (
            "The user's manga library: every title followed on MangaDex, grouped by reading status "
            "(reading, plan_to_read, completed, on_hold, dropped, re_reading), plus AniList entries that "
            "aren't followed on MangaDex ('anilist_only'). Each entry has title, mangadex_id, anilist_id, "
            "chapters_read, my_score (1-10, null if unrated) and tags/genres. MangaDex and AniList are kept in "
            "sync, so this is the whole picture. Use it to learn the user's taste before recommending, and to "
            "avoid recommending what they already have. Cached for a few minutes; pass a status to get one list "
            "only, include_tags=false for a shorter answer, refresh=true to bypass the cache."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "status": {"type": "string", "enum": STATUSES + ["anilist_only"],
                           "description": "Return only this list. Omit for all."},
                "include_tags": {"type": "boolean", "default": True},
                "refresh": {"type": "boolean", "default": False},
            },
        },
        "annotations": {"readOnlyHint": True, "openWorldHint": True},
    },
    {
        "name": "get_title",
        "title": "Get manga details",
        "description": (
            "Details for one MangaDex title: description, genres, themes, format, content warnings, publication "
            "status, demographic, year, community rating and follow count, AniList/MAL links, and the user's own "
            "status, chapters read and score ('mine'). Use it to check a candidate before recommending it or "
            "to answer questions about a title."
        ),
        "inputSchema": {"type": "object", "properties": {"manga_id": _ID}, "required": ["manga_id"]},
        "annotations": {"readOnlyHint": True, "openWorldHint": True},
    },
    {
        "name": "search_manga",
        "title": "Search MangaDex",
        "description": (
            "Search MangaDex by title and/or tags. Tags are MangaDex tag names such as 'Romance', 'Isekai', "
            "'Psychological', 'Slice of Life', 'Long Strip' (all must match; an unknown tag returns the list of "
            "valid ones). Each result has the user's my_status if it's already on their lists; set "
            "hide_my_titles=true when looking for recommendations. Results include community_rating (1-10) and "
            "follows to judge popularity. Use the mangadex_id with get_title or add_to_plan_to_read."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": "Title text to match (any language)."},
                "tags": {"type": "array", "items": {"type": "string"}, "description": "Tags that must all be present."},
                "exclude_tags": {"type": "array", "items": {"type": "string"}, "description": "Tags to exclude."},
                "demographic": {"type": "array", "items": {"type": "string",
                                "enum": ["shounen", "shoujo", "seinen", "josei", "none"]}},
                "publication_status": {"type": "array", "items": {"type": "string",
                                       "enum": ["ongoing", "completed", "hiatus", "cancelled"]}},
                "content_rating": {"type": "array", "items": {"type": "string",
                                   "enum": ["safe", "suggestive", "erotica", "pornographic"]},
                                   "description": "Default: all ratings, including erotica and pornographic."},
                "order": {"type": "string", "enum": list(ORDERS),
                          "description": "Default: relevance with a title, otherwise follows (most popular first)."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 10},
                "hide_my_titles": {"type": "boolean", "default": False,
                                   "description": "Leave out titles already on the user's MangaDex lists."},
            },
        },
        "annotations": {"readOnlyHint": True, "openWorldHint": True},
    },
    {
        "name": "add_to_plan_to_read",
        "title": "Add to Plan to Read",
        "description": (
            "Add a title to the user's Plan to Read list: sets the MangaDex status to plan_to_read and, if the "
            "title is linked to AniList, the AniList entry to PLANNING. Aidoku then adds it to its 'Plan to "
            "Read' category. Only call this for titles the user asked to add or agreed to. Titles the user is "
            "already reading, re-reading or has completed are refused (result 'refused'); call again with "
            "allow_downgrade=true only if the user explicitly confirms. Moving on_hold/dropped titles is allowed."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"manga_id": _ID, "allow_downgrade": {"type": "boolean", "default": False}},
            "required": ["manga_id"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True,
                        "openWorldHint": True},
    },
    {
        "name": "set_status",
        "title": "Set reading status",
        "description": (
            "Set a title's reading status on MangaDex (and AniList, if linked): reading, plan_to_read, completed, "
            "on_hold, dropped or re_reading. This overwrites the current status, so only use it when the user "
            "asked for this exact change. For adding new titles to read later, prefer add_to_plan_to_read."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"manga_id": _ID, "status": {"type": "string", "enum": STATUSES}},
            "required": ["manga_id", "status"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "idempotentHint": True,
                        "openWorldHint": True},
    },
    {
        "name": "rate",
        "title": "Rate a title",
        "description": (
            "Set the user's score for a title, 1-10 (0 removes it), on MangaDex and on AniList if the title is on "
            "their AniList list. Only use it when the user gave the score."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"manga_id": _ID, "score": {"type": "integer", "minimum": 0, "maximum": 10}},
            "required": ["manga_id", "score"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "idempotentHint": True,
                        "openWorldHint": True},
    },
]
_TOOLS_BY_NAME = {t["name"]: t for t in TOOLS}

INSTRUCTIONS = (
    "This server is the user's manga tracker (MangaDex and AniList, kept in sync, and read in the Aidoku app). "
    "To recommend titles: call get_lists to learn what they read and how they scored it, search_manga "
    "(hide_my_titles=true) for candidates by tags they like, check promising ones with get_title, then suggest "
    "a few with reasons. Only call add_to_plan_to_read, set_status or rate for titles the user picked."
)


def _check_args(schema, args):
    """Minimal JSON Schema check (types, enums, required, ranges): enough for these tools."""
    if not isinstance(args, dict):
        raise ToolError("arguments must be an object")
    props = schema.get("properties", {})
    for name in schema.get("required", []):
        if args.get(name) in (None, ""):
            raise ToolError(f"missing required argument '{name}'")
    for name, value in args.items():
        spec = props.get(name)
        if spec is None:
            raise ToolError(f"unknown argument '{name}'; expected {sorted(props)}")
        if value is None:
            continue
        kind = spec.get("type")
        ok = {
            "string": isinstance(value, str),
            "boolean": isinstance(value, bool),
            "integer": isinstance(value, int) and not isinstance(value, bool),
            "array": isinstance(value, list),
        }.get(kind, True)
        if not ok:
            raise ToolError(f"argument '{name}' must be a {kind}")
        values = value if kind == "array" else [value]
        enum = spec.get("items", {}).get("enum") if kind == "array" else spec.get("enum")
        for v in values:
            if kind == "array" and not isinstance(v, str):
                raise ToolError(f"argument '{name}' must be a list of strings")
            if enum and v not in enum:
                raise ToolError(f"argument '{name}': {v!r} is not one of {enum}")
        if kind == "integer" and not (spec.get("minimum", value) <= value <= spec.get("maximum", value)):
            raise ToolError(f"argument '{name}' must be between {spec['minimum']} and {spec['maximum']}")


# transport ------------------------------------------------------------------------------------

PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
PARSE_ERROR, INVALID_REQUEST, METHOD_NOT_FOUND, INVALID_PARAMS, INTERNAL_ERROR = -32700, -32600, -32601, -32602, -32603


class McpServer:
    def __init__(self, tools: MangaTools, *, name="aidoku-sync-hub", version="1.0.0"):
        self.tools = tools
        self.info = {"name": name, "title": "Aidoku manga sync hub", "version": version}

    def handle_http(self, method, body: bytes, headers) -> tuple[int, dict, bytes]:
        """One HTTP request on the MCP endpoint -> (status, headers, body)."""
        if method != "POST":
            # No server-initiated SSE stream and no sessions to delete.
            return 405, {"Allow": "POST", "Content-Type": "application/json"}, b'{"error": "use POST"}'
        version = headers.get("MCP-Protocol-Version")
        if version and version not in PROTOCOL_VERSIONS:
            return 400, {"Content-Type": "application/json"}, json.dumps(
                {"error": f"unsupported MCP-Protocol-Version {version}"}).encode()
        try:
            message = json.loads(body or b"")
        except ValueError:
            return 400, {"Content-Type": "application/json"}, json.dumps(
                _error(None, PARSE_ERROR, "invalid JSON")).encode()
        if isinstance(message, list):
            responses = [r for r in (self.handle_message(m) for m in message) if r is not None]
            payload = responses or None
        else:
            payload = self.handle_message(message)
        if payload is None:  # only notifications / responses
            return 202, {}, b""
        return 200, {"Content-Type": "application/json"}, json.dumps(payload, ensure_ascii=False).encode()

    def handle_message(self, msg):
        if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
            return _error(msg.get("id") if isinstance(msg, dict) else None, INVALID_REQUEST, "not JSON-RPC 2.0")
        if "method" not in msg:
            return None  # a response to something we never send
        msg_id, method, params = msg.get("id"), msg["method"], msg.get("params") or {}
        is_notification = "id" not in msg
        try:
            if method == "initialize":
                result = self._initialize(params)
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                result = self._call_tool(params)
            elif is_notification:
                return None  # notifications/initialized, cancelled, ...
            else:
                return _error(msg_id, METHOD_NOT_FOUND, f"method not found: {method}")
        except _RpcError as e:
            return None if is_notification else _error(msg_id, e.code, str(e))
        except Exception as e:
            log.exception("MCP %s failed", method)
            return None if is_notification else _error(msg_id, INTERNAL_ERROR, f"internal error: {e}")
        return None if is_notification else {"jsonrpc": "2.0", "id": msg_id, "result": result}

    def _initialize(self, params):
        requested = params.get("protocolVersion")
        return {
            "protocolVersion": requested if requested in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": self.info,
            "instructions": INSTRUCTIONS,
        }

    def _call_tool(self, params):
        name = params.get("name")
        tool = _TOOLS_BY_NAME.get(name)
        if tool is None:
            raise _RpcError(INVALID_PARAMS, f"unknown tool: {name}")
        args = params.get("arguments") or {}
        try:
            _check_args(tool["inputSchema"], args)
            result = getattr(self.tools, name)(**args)
        except ToolError as e:
            return _tool_result(str(e), is_error=True)
        except Exception as e:  # API down, rate limited... tell Claude instead of failing the request
            log.exception("tool %s failed", name)
            return _tool_result(f"{name} failed: {e}", is_error=True)
        return _tool_result(json.dumps(result, ensure_ascii=False, separators=(",", ":")))


class _RpcError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def _error(msg_id, code, message):
    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}}


def _tool_result(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}
