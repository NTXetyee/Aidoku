"""Thin HTTP clients for the MangaDex and AniList APIs (standard library only)."""

from __future__ import annotations

import json
import logging
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

log = logging.getLogger("sync.http")

USER_AGENT = "aidoku-sync-hub/1.0"


class HttpError(Exception):
    def __init__(self, status: int, body: str):
        super().__init__(f"HTTP {status}: {body[:300]}")
        self.status = status
        self.body = body


def _request(method: str, url: str, *, headers=None, body=None, form=None, retries=3):
    headers = dict(headers or {})
    headers.setdefault("User-Agent", USER_AGENT)
    data = None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    for attempt in range(retries + 1):
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read().decode()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            text = e.read().decode(errors="replace")
            if e.code == 429 and attempt < retries:
                wait = float(e.headers.get("Retry-After") or e.headers.get("X-RateLimit-Retry-After") or 5)
                # MangaDex sends an epoch timestamp in X-RateLimit-Retry-After
                if wait > 1e9:
                    wait = max(1.0, wait - time.time())
                log.warning("rate limited by %s, waiting %.0fs", urllib.parse.urlparse(url).netloc, wait)
                time.sleep(min(wait, 90))
                continue
            if e.code >= 500 and attempt < retries:
                time.sleep(2 * (attempt + 1))
                continue
            raise HttpError(e.code, text) from None
        except urllib.error.URLError:
            if attempt < retries:
                time.sleep(2 * (attempt + 1))
                continue
            raise


def _chunks(items, size):
    items = list(items)
    for i in range(0, len(items), size):
        yield items[i:i + size]


def _as_dict(value):
    # MangaDex returns [] instead of {} for empty objects
    return value if isinstance(value, dict) else {}


class MangaDex:
    API = "https://api.mangadex.org"
    AUTH = "https://auth.mangadex.org/realms/mangadex/protocol/openid-connect/token"
    CONTENT_RATINGS = ["safe", "suggestive", "erotica", "pornographic"]

    def __init__(self, username, password, client_id, client_secret, *, min_interval=0.25):
        self.username = username
        self.password = password
        self.client_id = client_id
        self.client_secret = client_secret
        self.min_interval = min_interval
        self._access = None
        self._refresh = None
        self._expires = 0.0
        self._last_call = 0.0
        # The sync loop and the MCP endpoint share one instance from different threads: the lock
        # guards the token state and the pacing timestamp (so calls stay ~4/s in total).
        self._lock = threading.RLock()
        self._tags = None

    # auth
    def _token(self):
        if self._access and time.time() < self._expires - 30:
            return self._access
        form = None
        if self._refresh:
            form = {
                "grant_type": "refresh_token",
                "refresh_token": self._refresh,
                "client_id": self.client_id,
                "client_secret": self.client_secret,
            }
            try:
                res = _request("POST", self.AUTH, form=form, retries=1)
            except HttpError:
                form = None  # refresh token expired, log in again
        if form is None:
            res = _request("POST", self.AUTH, form={
                "grant_type": "password",
                "username": self.username,
                "password": self.password,
                "client_id": self.client_id,
                "client_secret": self.client_secret,
            }, retries=1)
        self._access = res["access_token"]
        self._refresh = res.get("refresh_token", self._refresh)
        self._expires = time.time() + int(res.get("expires_in", 900))
        return self._access

    def _call(self, method, path, *, params=None, body=None, auth=True):
        with self._lock:
            wait = self.min_interval - (time.time() - self._last_call)
            if wait > 0:
                time.sleep(wait)
            self._last_call = time.time()
            url = self.API + path
            if params:
                url += "?" + urllib.parse.urlencode(params, doseq=True)
            headers = {"Authorization": f"Bearer {self._token()}"} if auth else {}
            return _request(method, url, headers=headers, body=body)

    # reads
    def reading_statuses(self) -> dict[str, str]:
        return _as_dict(self._call("GET", "/manga/status").get("statuses"))

    def manga_details(self, ids) -> dict[str, dict]:
        out = {}
        for chunk in _chunks(ids, 100):
            res = self._call("GET", "/manga", params={
                "ids[]": chunk, "limit": 100, "contentRating[]": self.CONTENT_RATINGS,
            }, auth=False)
            for item in res.get("data", []):
                out[item["id"]] = item["attributes"]
        return out

    def read_chapters(self, ids) -> dict[str, list[str]]:
        out = {}
        for chunk in _chunks(ids, 100):
            res = self._call("GET", "/manga/read", params={"ids[]": chunk, "grouped": "true"})
            out.update(_as_dict(res.get("data")))
        return out

    def ratings(self, ids) -> dict[str, int]:
        out = {}
        for chunk in _chunks(ids, 100):
            res = self._call("GET", "/rating", params={"manga[]": chunk})
            for manga_id, r in _as_dict(res.get("ratings")).items():
                out[manga_id] = int(r["rating"])
        return out

    def aggregate(self, manga_id) -> list[dict]:
        """Every chapter of a title: [{number, volume, ids}] (all groups/languages)."""
        res = self._call("GET", f"/manga/{manga_id}/aggregate", auth=False)
        chapters = []
        for vol_key, vol in _as_dict(res.get("volumes")).items():
            volume = _num(vol.get("volume", vol_key))
            for ch_key, ch in _as_dict(vol.get("chapters")).items():
                chapters.append({
                    "number": _num(ch.get("chapter", ch_key)),
                    "volume": volume,
                    "id": ch["id"],
                    "ids": [ch["id"], *ch.get("others", [])],
                })
        return chapters

    def search(self, title=None, limit=10, *, included_tags=(), excluded_tags=(), demographics=(),
               statuses=(), content_ratings=None, order=None, offset=0) -> list[dict]:
        """Search titles. Tags are tag ids (see ``tags()``); order is e.g. ``{"followedCount": "desc"}``."""
        params = {"limit": limit, "offset": offset,
                  "contentRating[]": list(content_ratings or self.CONTENT_RATINGS)}
        if title:
            params["title"] = title
        if included_tags:
            params["includedTags[]"] = list(included_tags)
            params["includedTagsMode"] = "AND"
        if excluded_tags:
            params["excludedTags[]"] = list(excluded_tags)
            params["excludedTagsMode"] = "OR"
        if demographics:
            params["publicationDemographic[]"] = list(demographics)
        if statuses:
            params["status[]"] = list(statuses)
        for key, direction in (order or {}).items():
            params[f"order[{key}]"] = direction
        res = self._call("GET", "/manga", params=params, auth=False)
        return [{"id": m["id"], **m["attributes"]} for m in res.get("data", [])]

    def tags(self) -> dict[str, dict]:
        """All MangaDex tags: {lowercase english name: {id, name, group}} (cached, they rarely change)."""
        if self._tags is None:
            res = self._call("GET", "/manga/tag", auth=False)
            tags = {}
            for t in res.get("data", []):
                name = (_as_dict(t["attributes"].get("name")).get("en") or "").strip()
                if name:
                    tags[name.lower()] = {"id": t["id"], "name": name, "group": t["attributes"].get("group")}
            self._tags = tags
        return self._tags

    def statistics(self, ids) -> dict[str, dict]:
        """Community stats per title: {id: {"rating": bayesian average or None, "follows": int}}."""
        out = {}
        for chunk in _chunks(ids, 100):
            res = self._call("GET", "/statistics/manga", params={"manga[]": chunk}, auth=False)
            for manga_id, st in _as_dict(res.get("statistics")).items():
                rating = _as_dict(st.get("rating"))
                out[manga_id] = {"rating": rating.get("bayesian"), "follows": st.get("follows")}
        return out

    # writes
    def set_status(self, manga_id, status):
        self._call("POST", f"/manga/{manga_id}/status", body={"status": status})

    def mark_read(self, manga_id, chapter_ids):
        for chunk in _chunks(chapter_ids, 100):
            self._call("POST", f"/manga/{manga_id}/read", body={"chapterIdsRead": chunk, "chapterIdsUnread": []})

    def set_rating(self, manga_id, rating):
        if rating:
            self._call("POST", f"/rating/{manga_id}", body={"rating": int(rating)})
        else:
            self._call("DELETE", f"/rating/{manga_id}")


def _num(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


class AniList:
    URL = "https://graphql.anilist.co"

    def __init__(self, token, *, min_interval=1.0):
        self.token = token
        self.min_interval = min_interval
        self._last_call = 0.0
        self._user_id = None
        self._lock = threading.RLock()  # shared by the sync loop and the MCP endpoint

    def _gql(self, query, variables=None):
        with self._lock:
            wait = self.min_interval - (time.time() - self._last_call)
            if wait > 0:
                time.sleep(wait)
            self._last_call = time.time()
            res = _request("POST", self.URL, headers={
                "Authorization": f"Bearer {self.token}", "Accept": "application/json",
            }, body={"query": query, "variables": variables or {}})
        if res.get("errors"):
            raise HttpError(400, json.dumps(res["errors"]))
        return res["data"]

    def user_id(self):
        if self._user_id is None:
            self._user_id = self._gql("query { Viewer { id } }")["Viewer"]["id"]
        return self._user_id

    def manga_list(self) -> dict[int, dict]:
        data = self._gql("""
            query ($userId: Int) {
              MediaListCollection(userId: $userId, type: MANGA) {
                lists { entries {
                  mediaId status progress progressVolumes score(format: POINT_100)
                  media { title { romaji english } chapters genres }
                } }
              }
            }""", {"userId": self.user_id()})
        out = {}
        for lst in data["MediaListCollection"]["lists"]:
            for e in lst["entries"]:
                out[e["mediaId"]] = {
                    "status": e["status"],
                    "progress": e["progress"] or 0,
                    "volumes": e["progressVolumes"] or 0,
                    "score": int(e["score"] or 0),
                    "titles": [t for t in (e["media"]["title"]["romaji"], e["media"]["title"]["english"]) if t],
                    "chapters": e["media"]["chapters"],
                    "genres": e["media"].get("genres") or [],
                }
        return out

    def save(self, media_id, *, status=None, progress=None, score_raw=None):
        variables = {"mediaId": media_id}
        if status is not None:
            variables["status"] = status
        if progress is not None:
            variables["progress"] = int(progress)
        if score_raw is not None:
            variables["scoreRaw"] = int(score_raw)
        self._gql("""
            mutation ($mediaId: Int, $status: MediaListStatus, $progress: Int, $scoreRaw: Int) {
              SaveMediaListEntry(mediaId: $mediaId, status: $status, progress: $progress, scoreRaw: $scoreRaw) { id }
            }""", variables)
