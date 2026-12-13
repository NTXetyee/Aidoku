"""Two-way MangaDex <-> AniList reconciliation.

Rules
-----
* Chapters: AniList -> MangaDex only. Chapters you log on AniList are marked read on MangaDex, but
  MangaDex progress is not copied to AniList (every AniList progress update posts to its activity
  feed, so it is updated by hand).
* Status and score: the side that changed since the last run wins. When both changed, or on
  the very first run when there is nothing to compare against, MangaDex wins.
* Removing a title on one side is respected: it is not re-added from the other side.

Titles are paired through MangaDex's own AniList link (``links.al``). AniList entries with no
followed MangaDex title are looked up on MangaDex by title, and only accepted when the
MangaDex result links back to that exact AniList id.
"""

from __future__ import annotations

import json
import logging
import math
import os
import time

log = logging.getLogger("sync")

MD_TO_AL = {
    "reading": "CURRENT",
    "on_hold": "PAUSED",
    "plan_to_read": "PLANNING",
    "dropped": "DROPPED",
    "re_reading": "REPEATING",
    "completed": "COMPLETED",
}
AL_TO_MD = {v: k for k, v in MD_TO_AL.items()}

AGGREGATE_MAX_AGE = 6 * 3600
LOOKUP_RETRY_AFTER = 7 * 24 * 3600


def md_score_to_al(rating):
    return int(rating) * 10 if rating else 0


def al_score_to_md(raw):
    if not raw:
        return None
    return max(1, min(10, int(math.floor(raw / 10 + 0.5))))


class Syncer:
    def __init__(self, md, al, *, state_path=None, dry_run=False, lookups_per_run=15, clock=time.time):
        self.md = md
        self.al = al
        self.state_path = state_path
        self.dry_run = dry_run
        self.lookups_per_run = lookups_per_run
        self.clock = clock
        self.state = {"snapshot": {}, "links": {}, "lookups": {}, "aggregates": {}}
        self.last_report = {}
        self._load()

    # persistence
    def _load(self):
        if self.state_path and os.path.exists(self.state_path):
            try:
                with open(self.state_path) as f:
                    self.state.update(json.load(f))
            except (OSError, ValueError) as e:
                log.warning("ignoring unreadable state file: %s", e)

    def _save(self):
        if not self.state_path:
            return
        tmp = self.state_path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.state, f)
        os.replace(tmp, self.state_path)

    # actions
    def _act(self, report, description, fn, *args, **kwargs):
        report["actions"].append(description)
        log.info("%s%s", "[dry run] " if self.dry_run else "", description)
        if self.dry_run:
            return True
        try:
            fn(*args, **kwargs)
            return True
        except Exception as e:  # keep going with the other titles
            report["errors"].append(f"{description}: {e}")
            log.error("failed: %s: %s", description, e)
            return False

    # main entry
    def run(self):
        started = self.clock()
        report = {"started": started, "actions": [], "errors": [], "pairs": 0}

        statuses = self.md.reading_statuses()
        al_list = self.al.manga_list()

        # MangaDex -> AniList links for followed titles
        links = self.state["links"]
        unknown = [m for m in statuses if m not in links]
        if unknown:
            for manga_id, attrs in self.md.manga_details(unknown).items():
                al_id = (attrs.get("links") or {}).get("al")
                links[manga_id] = int(al_id) if al_id and str(al_id).isdigit() else None
            for manga_id in unknown:
                links.setdefault(manga_id, None)

        pairs = {m: links[m] for m in statuses if links.get(m)}

        # AniList entries that have no followed MangaDex title: look them up
        paired_al = set(pairs.values())
        lookups = self.state["lookups"]
        budget = self.lookups_per_run
        for al_id, entry in al_list.items():
            key = str(al_id)
            if al_id in paired_al:
                continue
            cached = lookups.get(key)
            if cached and cached.get("md"):
                pairs.setdefault(cached["md"], al_id)
                continue
            if cached and self.clock() - cached.get("at", 0) < LOOKUP_RETRY_AFTER:
                continue
            if budget <= 0:
                continue
            budget -= 1
            found = self._find_on_mangadex(al_id, entry.get("titles", []))
            lookups[key] = {"md": found, "at": self.clock()}
            if found:
                links[found] = al_id
                pairs.setdefault(found, al_id)

        report["pairs"] = len(pairs)
        if pairs:
            ids = list(pairs)
            read = self.md.read_chapters(ids)
            ratings = self.md.ratings(ids)
            for manga_id, al_id in pairs.items():
                try:
                    self._reconcile(
                        report, manga_id, al_id,
                        md_status=statuses.get(manga_id),
                        md_read=set(read.get(manga_id, [])),
                        md_rating=ratings.get(manga_id),
                        al=al_list.get(al_id),
                    )
                except Exception as e:
                    report["errors"].append(f"{manga_id}: {e}")
                    log.exception("reconcile failed for %s", manga_id)

        report["finished"] = self.clock()
        self.last_report = report
        self._save()
        return report

    def _find_on_mangadex(self, al_id, titles):
        for title in titles:
            try:
                results = self.md.search(title)
            except Exception as e:
                log.warning("MangaDex search failed for %r: %s", title, e)
                return None
            for result in results:
                if str((result.get("links") or {}).get("al")) == str(al_id):
                    return result["id"]
        return None

    def _chapters(self, manga_id, read_ids):
        cache = self.state["aggregates"].get(manga_id)
        known = set()
        if cache:
            for ch in cache["chapters"]:
                known.update(ch["ids"])
        stale = not cache or self.clock() - cache["at"] > AGGREGATE_MAX_AGE
        if stale or not read_ids <= known:
            chapters = self.md.aggregate(manga_id)
            cache = {"at": self.clock(), "chapters": chapters}
            self.state["aggregates"][manga_id] = cache
        return cache["chapters"]

    def _reconcile(self, report, manga_id, al_id, *, md_status, md_read, md_rating, al):
        snap = self.state["snapshot"]
        prev = snap.get(manga_id)
        al_status = AL_TO_MD.get(al["status"]) if al else None
        al_progress = al["progress"] if al else 0
        al_score = al["score"] if al else 0

        # removed on one side since last run: leave the title alone
        md_removed = prev and prev.get("md_status") and not md_status
        al_removed = prev and prev.get("al_status") and not al_status
        if md_removed or al_removed:
            snap[manga_id] = {"md_status": md_status, "al_status": al_status,
                              "md_score": md_rating, "al_score": al_score}
            return

        label = f"{manga_id} (AniList {al_id})"
        al_update = {}

        # chapters
        chapters = self._chapters(manga_id, md_read) if (md_read or al_progress) else []
        md_progress = max(
            (ch["number"] for ch in chapters if ch["number"] is not None and md_read & set(ch["ids"])),
            default=0,
        )
        # Chapter progress is never written to AniList automatically (each update shows up in the AniList
        # activity feed); it is set by hand in Aidoku. AniList progress is still marked read on MangaDex.
        if al_progress > md_progress:
            missing = [
                ch["id"] for ch in chapters
                if ch["number"] is not None and ch["number"] <= al_progress and not (md_read & set(ch["ids"]))
            ]
            if missing:
                self._act(report, f"MangaDex {label}: mark {len(missing)} chapter(s) up to {al_progress:g} read",
                          self.md.mark_read, manga_id, missing)

        # status
        target = None
        if md_status != al_status:
            if not al_status:
                target = md_status
            elif not md_status:
                target = al_status
            else:
                al_changed = prev is not None and prev.get("al_status") != al_status
                md_changed = prev is not None and prev.get("md_status") != md_status
                target = al_status if (al_changed and not md_changed) else md_status
        if target and target != al_status:
            al_update["status"] = MD_TO_AL[target]
        new_md_status = md_status
        if target and target != md_status:
            if self._act(report, f"MangaDex {label}: status {md_status} -> {target}",
                         self.md.set_status, manga_id, target):
                new_md_status = target

        # score (AniList stores scores in the user's format, so 7/10 may come back as 80/100 on
        # a 5-star list: a value we just wrote is accepted as-is on the next run)
        new_md_rating, new_al_score, al_pending = md_rating, al_score, False
        in_sync = al_score_to_md(al_score) == md_rating
        accept_al = prev and prev.get("al_pending") and prev.get("md_score") == md_rating
        if not in_sync and not accept_al:
            md_changed = prev is not None and prev.get("md_score") != md_rating
            al_changed = prev is not None and prev.get("al_score") != al_score
            if prev is not None and not al_changed and not md_changed:
                pass  # already accepted as equivalent (rounding on AniList's side)
            elif al_changed and not md_changed:
                if self._act(report, f"MangaDex {label}: rating {md_rating} -> {al_score_to_md(al_score)}",
                             self.md.set_rating, manga_id, al_score_to_md(al_score)):
                    new_md_rating = al_score_to_md(al_score)
            elif md_rating or (prev and prev.get("md_score")):
                al_update["score_raw"] = md_score_to_al(md_rating)

        if al_update:
            desc = ", ".join(f"{k} {v}" for k, v in al_update.items())
            if self._act(report, f"AniList {label}: {desc}", self.al.save, al_id, **al_update):
                if "status" in al_update:
                    al_status = AL_TO_MD[al_update["status"]]
                if "score_raw" in al_update:
                    new_al_score, al_pending = al_update["score_raw"], True

        snap[manga_id] = {
            "md_status": new_md_status,
            "al_status": al_status,
            "md_score": new_md_rating,
            "al_score": new_al_score,
            "al_pending": al_pending,
        }
