"""Tests for the MCP tools and endpoint, with fake MangaDex/AniList clients (no network)."""

import importlib
import json
import os
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

import clients
from mcp_server import MangaTools, McpServer

A = "aaaaaaaa-0000-4000-8000-000000000001"  # reading, linked to AniList 101
B = "bbbbbbbb-0000-4000-8000-000000000002"  # completed, linked to AniList 102
C = "cccccccc-0000-4000-8000-000000000003"  # not followed, linked to AniList 103
D = "dddddddd-0000-4000-8000-000000000004"  # not followed, no AniList link
E = "eeeeeeee-0000-4000-8000-000000000005"  # on hold, no AniList link

TAGS = {"romance": "t-rom", "action": "t-act", "isekai": "t-ise", "gore": "t-gore"}


def tag(name, group="genre"):
    return {"id": TAGS.get(name.lower(), name), "attributes": {"name": {"en": name}, "group": group}}


def attrs(title, al=None, tags=(), **extra):
    return {
        "title": {"en": title},
        "altTitles": [{"ja-ro": title + " (romaji)"}],
        "description": {"en": f"About {title}."},
        "links": {"al": str(al)} if al else [],  # MangaDex sends [] for empty objects
        "tags": [tag(*t) if isinstance(t, tuple) else tag(t) for t in tags],
        "status": "ongoing", "publicationDemographic": "shounen", "year": 2020,
        "contentRating": "safe", "originalLanguage": "ja", "lastChapter": "",
        **extra,
    }


class FakeMD:
    def __init__(self):
        self.statuses = {A: "reading", B: "completed", E: "on_hold"}
        self.db = {
            A: attrs("Alpha", 101, ["Action", ("Isekai", "theme")]),
            B: attrs("Beta", 102, ["Romance"]),
            C: attrs("Gamma", 103, ["Action"]),
            D: attrs("Delta", None, ["Romance", ("Gore", "content")]),
            E: attrs("Epsilon", None, ["Action"]),
        }
        self.read = {A: ["a1", "a2", "a3"], E: ["e1", "e2"]}
        self.rating_store = {A: 8}
        self.calls = []

    def reading_statuses(self):
        self.calls.append(("statuses",))
        return dict(self.statuses)

    def manga_details(self, ids):
        self.calls.append(("details", tuple(ids)))
        return {i: self.db[i] for i in ids if i in self.db}

    def ratings(self, ids):
        return {i: self.rating_store[i] for i in ids if i in self.rating_store}

    def read_chapters(self, ids):
        return {i: list(self.read[i]) for i in ids if i in self.read}

    def statistics(self, ids):
        return {i: {"rating": 8.1234, "follows": 1000} for i in ids}

    def tags(self):
        return {name: {"id": tid, "name": name.title(), "group": "genre"} for name, tid in TAGS.items()}

    def search(self, title=None, limit=10, **filters):
        self.calls.append(("search", title, limit, filters))
        hits = [{"id": i, **a} for i, a in self.db.items()
                if (not title or title.lower() in a["title"]["en"].lower())
                and all(t in [x["id"] for x in a["tags"]] for t in filters.get("included_tags", []))]
        return hits[:limit]

    def set_status(self, manga_id, status):
        self.calls.append(("set_status", manga_id, status))
        self.statuses[manga_id] = status

    def set_rating(self, manga_id, rating):
        self.calls.append(("set_rating", manga_id, rating))
        if rating:
            self.rating_store[manga_id] = rating
        else:
            self.rating_store.pop(manga_id, None)


class FakeAL:
    def __init__(self):
        self.entries = {
            101: {"status": "CURRENT", "progress": 12, "score": 80, "titles": ["Alpha"], "genres": ["Action"]},
            102: {"status": "COMPLETED", "progress": 50, "score": 90, "titles": ["Beta"], "genres": ["Romance"]},
            200: {"status": "PLANNING", "progress": 0, "score": 0, "titles": ["Only On AniList"], "genres": ["Drama"]},
        }
        self.calls = []

    def manga_list(self):
        self.calls.append(("list",))
        return {k: dict(v) for k, v in self.entries.items()}

    def save(self, media_id, status=None, progress=None, score_raw=None):
        self.calls.append(("save", media_id, status, score_raw))
        e = self.entries.setdefault(media_id, {"status": None, "progress": 0, "score": 0, "titles": [], "genres": []})
        if status:
            e["status"] = status
        if score_raw is not None:
            e["score"] = score_raw


class FakeSyncer:
    def __init__(self):
        self.state = {"links": {}, "aggregates": {
            E: {"at": 0, "chapters": [{"number": 1.0, "ids": ["e1"]}, {"number": 2.0, "ids": ["e2"]},
                                      {"number": 3.0, "ids": ["e3"]}]},
        }}


class ToolsTestCase(unittest.TestCase):
    def setUp(self):
        self.md, self.al = FakeMD(), FakeAL()
        self.now = 1000.0
        self.changed = []
        self.tools = MangaTools(self.md, self.al, syncer=FakeSyncer(), on_change=lambda: self.changed.append(1),
                                cache_seconds=300, clock=lambda: self.now)
        self.server = McpServer(self.tools)

    def writes(self):
        return [c for c in self.md.calls if c[0].startswith("set_")] + [c for c in self.al.calls if c[0] == "save"]


class GetListsTests(ToolsTestCase):
    def test_groups_titles_by_status(self):
        res = self.tools.get_lists()
        self.assertEqual(res["counts"], {"reading": 1, "plan_to_read": 0, "completed": 1, "on_hold": 1,
                                         "dropped": 0, "re_reading": 0, "anilist_only": 1})
        alpha = res["mangadex"]["reading"][0]
        self.assertEqual(alpha, {"title": "Alpha", "mangadex_id": A, "anilist_id": 101, "chapters_read": 12,
                                 "my_score": 8, "tags": ["Action", "Isekai"]})
        beta = res["mangadex"]["completed"][0]
        self.assertEqual(beta["my_score"], 9)  # no MangaDex rating: falls back to AniList 90/100
        eps = res["mangadex"]["on_hold"][0]
        self.assertIsNone(eps["anilist_id"])
        self.assertEqual(eps["chapters_read"], 2)  # from the sync loop's cached chapter list
        self.assertEqual(res["anilist_only"], [{"title": "Only On AniList", "anilist_id": 200,
                                                "status": "plan_to_read", "chapters_read": 0, "my_score": None,
                                                "genres": ["Drama"]}])

    def test_differing_anilist_status_is_shown(self):
        self.al.entries[101]["status"] = "PAUSED"
        alpha = self.tools.get_lists()["mangadex"]["reading"][0]
        self.assertEqual(alpha["anilist_status"], "on_hold")

    def test_status_filter_and_no_tags(self):
        res = self.tools.get_lists(status="plan_to_read", include_tags=False)
        self.assertEqual(list(res["mangadex"]), ["plan_to_read"])
        self.assertEqual([e["anilist_id"] for e in res["anilist_only"]], [200])
        self.assertNotIn("genres", res["anilist_only"][0])
        only = self.tools.get_lists(status="anilist_only")
        self.assertEqual(only["mangadex"], {})

    def test_cached_until_expiry_or_refresh(self):
        self.tools.get_lists()
        self.tools.get_lists()
        self.assertEqual(self.md.calls.count(("statuses",)), 1)
        self.now += 301
        self.tools.get_lists()
        self.assertEqual(self.md.calls.count(("statuses",)), 2)
        self.tools.get_lists(refresh=True)
        self.assertEqual(self.md.calls.count(("statuses",)), 3)
        # title details are cached much longer than the lists
        self.assertEqual(len([c for c in self.md.calls if c[0] == "details"]), 1)

    def test_link_found_by_sync_loop_is_used(self):
        self.tools.syncer.state["links"][E] = 200
        res = self.tools.get_lists()
        self.assertEqual(res["mangadex"]["on_hold"][0]["anilist_id"], 200)
        self.assertEqual(res["anilist_only"], [])


class GetTitleTests(ToolsTestCase):
    def test_details_and_my_progress(self):
        res = self.tools.get_title(f"https://mangadex.org/title/{A}/alpha")
        self.assertEqual(res["title"], "Alpha")
        self.assertEqual(res["anilist_url"], "https://anilist.co/manga/101")
        self.assertEqual(res["genres"], ["Action"])
        self.assertEqual(res["themes"], ["Isekai"])
        self.assertEqual(res["community_rating"], 8.12)
        self.assertEqual(res["mine"]["status"], "reading")
        self.assertEqual(res["mine"]["chapters_read"], 12)
        self.assertIsNone(res["last_chapter"])

    def test_not_on_lists(self):
        res = self.tools.get_title(D)
        self.assertEqual(res["content_warnings"], ["Gore"])
        self.assertIsNone(res["mine"]["status"])
        self.assertIsNone(res["anilist_id"])


class SearchTests(ToolsTestCase):
    def test_tags_are_mapped_and_my_titles_marked(self):
        res = self.tools.search_manga(tags=["action"])
        self.assertEqual(res["order"], "follows")
        call = [c for c in self.md.calls if c[0] == "search"][0]
        self.assertEqual(call[3]["included_tags"], ["t-act"])
        self.assertEqual(call[3]["order"], {"followedCount": "desc"})
        self.assertIsNone(call[3]["content_ratings"])  # client default: every rating
        by_id = {r["mangadex_id"]: r for r in res["results"]}
        self.assertEqual(by_id[A]["my_status"], "reading")
        self.assertIsNone(by_id[C]["my_status"])
        self.assertEqual(by_id[C]["anilist_id"], 103)

    def test_hide_my_titles(self):
        res = self.tools.search_manga(tags=["Action"], hide_my_titles=True)
        self.assertEqual([r["mangadex_id"] for r in res["results"]], [C])
        self.assertEqual(res["hidden_already_on_my_lists"], 2)

    def test_title_search_uses_relevance(self):
        res = self.tools.search_manga(title="delta")
        self.assertEqual(res["order"], "relevance")
        self.assertEqual([r["title"] for r in res["results"]], ["Delta"])

    def test_unknown_tag_lists_valid_ones(self):
        res = self.server._call_tool({"name": "search_manga", "arguments": {"tags": ["Romcom"]}})
        self.assertTrue(res["isError"])
        self.assertIn("Romcom", res["content"][0]["text"])
        self.assertIn("Romance", res["content"][0]["text"])

    def test_needs_title_or_tags(self):
        res = self.server._call_tool({"name": "search_manga", "arguments": {}})
        self.assertTrue(res["isError"])


class WriteTests(ToolsTestCase):
    def test_add_new_linked_title(self):
        self.tools.get_lists()
        res = self.tools.add_to_plan_to_read(C)
        self.assertEqual(res["result"], "added")
        self.assertEqual(self.writes(), [("set_status", C, "plan_to_read"), ("save", 103, "PLANNING", None)])
        self.assertEqual(self.changed, [1])
        # the cached lists were dropped, so the new title shows up right away
        self.assertEqual([e["mangadex_id"] for e in self.tools.get_lists()["mangadex"]["plan_to_read"]], [C])

    def test_add_unlinked_title_only_touches_mangadex(self):
        res = self.tools.add_to_plan_to_read(D)
        self.assertEqual(res["result"], "added")
        self.assertEqual(self.writes(), [("set_status", D, "plan_to_read")])
        self.assertIn("note", res)

    def test_refuses_to_downgrade_reading_or_completed(self):
        for manga_id, current in ((A, "reading"), (B, "completed")):
            res = self.tools.add_to_plan_to_read(manga_id)
            self.assertEqual(res["result"], "refused")
            self.assertIn(current, res["reason"])
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.changed, [])

    def test_refuses_when_only_anilist_has_it_completed(self):
        self.md.statuses.pop(B)
        res = self.tools.add_to_plan_to_read(B)
        self.assertEqual(res["result"], "refused")
        self.assertEqual(self.writes(), [])

    def test_downgrade_when_explicitly_allowed(self):
        res = self.tools.add_to_plan_to_read(A, allow_downgrade=True)
        self.assertEqual(res["result"], "added")
        self.assertEqual(res["previous"], {"mangadex": "reading", "anilist": "reading"})
        self.assertEqual(self.writes(), [("set_status", A, "plan_to_read"), ("save", 101, "PLANNING", None)])

    def test_on_hold_can_move_to_plan_to_read(self):
        self.assertEqual(self.tools.add_to_plan_to_read(E)["result"], "added")

    def test_already_planned(self):
        self.md.statuses[C] = "plan_to_read"
        self.al.entries[103] = {"status": "PLANNING", "progress": 0, "score": 0, "titles": ["Gamma"]}
        self.assertEqual(self.tools.add_to_plan_to_read(C)["result"], "already_planned")
        self.assertEqual(self.writes(), [])

    def test_decides_on_fresh_status_not_the_cache(self):
        self.tools.get_lists()
        self.md.statuses[C] = "reading"  # changed elsewhere after the lists were cached
        self.assertEqual(self.tools.add_to_plan_to_read(C)["result"], "refused")

    def test_dry_run_writes_nothing(self):
        self.tools.dry_run = True
        res = self.tools.add_to_plan_to_read(C)
        self.assertTrue(res["dry_run"])
        self.assertEqual(len(res["actions"]), 2)
        self.assertEqual(self.writes(), [])
        self.assertEqual(self.changed, [])

    def test_failed_write_is_reported(self):
        def boom(*a, **k):
            raise clients.HttpError(500, "down")
        self.al.save = boom
        res = self.tools.add_to_plan_to_read(C)
        self.assertEqual(res["result"], "partly_done")
        self.assertIn("down", res["errors"][0])

    def test_set_status(self):
        res = self.tools.set_status(A, "dropped")
        self.assertEqual(res["result"], "done")
        self.assertEqual(self.writes(), [("set_status", A, "dropped"), ("save", 101, "DROPPED", None)])

    def test_rate(self):
        self.tools.rate(B, 7)
        self.tools.rate(D, 6)  # not on AniList: MangaDex only
        self.tools.rate(A, 0)
        self.assertEqual(self.writes(), [
            ("set_rating", B, 7), ("set_rating", D, 6), ("set_rating", A, None),
            ("save", 102, None, 70), ("save", 101, None, 0),
        ])


class ProtocolTests(ToolsTestCase):
    def post(self, payload, headers=None):
        status, hdrs, body = self.server.handle_http("POST", json.dumps(payload).encode(), headers or {})
        return status, (json.loads(body) if body else None)

    def test_initialize_negotiates_version(self):
        status, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "1"}}})
        self.assertEqual(status, 200)
        self.assertEqual(res["result"]["protocolVersion"], "2025-06-18")
        self.assertIn("tools", res["result"]["capabilities"])
        _, res = self.post({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "1999"}})
        self.assertEqual(res["result"]["protocolVersion"], "2025-11-25")

    def test_notification_gets_202(self):
        self.assertEqual(self.post({"jsonrpc": "2.0", "method": "notifications/initialized"}), (202, None))

    def test_tools_list(self):
        _, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        names = [t["name"] for t in res["result"]["tools"]]
        self.assertEqual(names, ["get_lists", "get_title", "search_manga", "add_to_plan_to_read", "set_status", "rate"])
        for t in res["result"]["tools"]:
            self.assertEqual(t["inputSchema"]["type"], "object")
            self.assertGreater(len(t["description"]), 80)

    def test_tools_call(self):
        _, res = self.post({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                            "params": {"name": "get_lists", "arguments": {"status": "reading"}}})
        self.assertEqual(res["id"], 7)
        self.assertFalse(res["result"]["isError"])
        data = json.loads(res["result"]["content"][0]["text"])
        self.assertEqual(data["mangadex"]["reading"][0]["title"], "Alpha")

    def test_argument_errors_are_tool_errors(self):
        for args in ({"manga_id": "nope"}, {}, {"manga_id": A, "extra": 1}):
            _, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                "params": {"name": "get_title", "arguments": args}})
            self.assertTrue(res["result"]["isError"], args)
        _, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                            "params": {"name": "rate", "arguments": {"manga_id": A, "score": 11}}})
        self.assertTrue(res["result"]["isError"])
        self.assertEqual(self.writes(), [])

    def test_api_failure_is_a_tool_error(self):
        def boom():
            raise clients.HttpError(503, "maintenance")
        self.md.reading_statuses = boom
        _, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_lists"}})
        self.assertTrue(res["result"]["isError"])
        self.assertIn("maintenance", res["result"]["content"][0]["text"])

    def test_unknown_tool_and_method(self):
        _, res = self.post({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "nope"}})
        self.assertEqual(res["error"]["code"], -32602)
        # newer clients probe server/discover first and fall back to initialize on this error
        _, res = self.post({"jsonrpc": "2.0", "id": 2, "method": "server/discover"})
        self.assertEqual(res["error"]["code"], -32601)

    def test_batch_and_bad_requests(self):
        status, res = self.post([{"jsonrpc": "2.0", "id": 1, "method": "ping"},
                                 {"jsonrpc": "2.0", "method": "notifications/initialized"}])
        self.assertEqual((status, res), (200, [{"jsonrpc": "2.0", "id": 1, "result": {}}]))
        self.assertEqual(self.server.handle_http("POST", b"{oops", {})[0], 400)
        self.assertEqual(self.server.handle_http("GET", b"", {})[0], 405)
        self.assertEqual(self.post({"jsonrpc": "2.0", "id": 1, "method": "ping"},
                                   {"MCP-Protocol-Version": "1999-01-01"})[0], 400)


class ClientLockTests(unittest.TestCase):
    def test_calls_from_several_threads_are_serialized(self):
        active, peak = [0], [0]
        guard = threading.Lock()

        def fake_request(*a, **k):
            with guard:
                active[0] += 1
                peak[0] = max(peak[0], active[0])
            time.sleep(0.02)
            with guard:
                active[0] -= 1
            return {"data": {}}

        original = clients._request
        clients._request = fake_request
        try:
            md = clients.MangaDex("u", "p", "id", "secret", min_interval=0)
            al = clients.AniList("token", min_interval=0)
            threads = [threading.Thread(target=md._call, args=("GET", "/x"), kwargs={"auth": False}) for _ in range(4)]
            threads += [threading.Thread(target=al._gql, args=("query {}",)) for _ in range(4)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
        finally:
            clients._request = original
        self.assertEqual(peak[0], 2)  # at most one MangaDex and one AniList call at a time


SECRET = "s3cret-for-tests-0123456789abcdef"


class HttpEndpointTests(unittest.TestCase):
    """The real app.py handler on a local port, with the tools swapped for fakes."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        env = {"MANGADEX_USERNAME": "u", "MANGADEX_PASSWORD": "p", "MANGADEX_CLIENT_ID": "i",
               "MANGADEX_CLIENT_SECRET": "s", "ANILIST_TOKEN": "t", "SYNC_API_KEY": "sync-key",
               "MCP_SECRET": SECRET, "STATE_PATH": os.path.join(cls.tmp.name, "state.json")}
        cls.saved_env = {k: os.environ.get(k) for k in env}
        os.environ.update(env)
        import app
        cls.app = importlib.reload(app)
        cls.app.mcp = McpServer(MangaTools(FakeMD(), FakeAL()))
        from http.server import ThreadingHTTPServer
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), cls.app.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        for k, v in cls.saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        cls.tmp.cleanup()

    def request(self, path, payload=None, headers=None, method=None):
        data = json.dumps(payload).encode() if payload is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method or ("POST" if data else "GET"),
                                     headers={"Content-Type": "application/json",
                                              "Accept": "application/json, text/event-stream", **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                body = r.read()
                return r.status, json.loads(body) if body else None
        except urllib.error.HTTPError as e:
            return e.code, None

    PING = {"jsonrpc": "2.0", "id": 1, "method": "ping"}

    def test_secret_path(self):
        self.assertEqual(self.request(f"/mcp/{SECRET}", self.PING), (200, {"jsonrpc": "2.0", "id": 1, "result": {}}))
        self.assertEqual(self.request(f"/mcp/{SECRET[:-1]}x", self.PING)[0], 404)

    def test_bearer_header(self):
        ok = self.request("/mcp", self.PING, {"Authorization": f"Bearer {SECRET}"})
        self.assertEqual(ok[0], 200)
        self.assertEqual(self.request("/mcp", self.PING)[0], 401)
        self.assertEqual(self.request("/mcp", self.PING, {"Authorization": "Bearer wrong"})[0], 401)

    def test_get_and_delete_not_allowed(self):
        self.assertEqual(self.request(f"/mcp/{SECRET}")[0], 405)
        self.assertEqual(self.request(f"/mcp/{SECRET}", method="DELETE")[0], 405)

    def test_existing_endpoints_still_work(self):
        req = urllib.request.urlopen(self.base + "/health", timeout=10)
        self.assertEqual(req.read(), b"ok")
        self.assertEqual(self.request("/status?key=sync-key")[0], 200)
        self.assertEqual(self.request("/status?key=bad")[0], 401)

    def test_secret_is_not_logged(self):
        with self.assertLogs("app", level="INFO") as logs:
            self.request(f"/mcp/{SECRET}", self.PING)
        self.assertTrue(any("/mcp/<secret>" in line for line in logs.output))
        self.assertFalse(any(SECRET in line for line in logs.output))

    @unittest.skipUnless(importlib.util.find_spec("mcp"), "official mcp SDK not installed")
    def test_official_sdk_client(self):
        import asyncio
        from mcp import Client

        async def run(mode):
            async with Client(f"{self.base}/mcp/{SECRET}", mode=mode) as client:
                tools = await client.list_tools()
                result = await client.call_tool("get_title", {"manga_id": A})
                return [t.name for t in tools.tools], result

        for mode in ("auto", "legacy"):
            names, result = asyncio.run(run(mode))
            self.assertIn("add_to_plan_to_read", names)
            self.assertFalse(result.is_error)
            self.assertEqual(json.loads(result.content[0].text)["title"], "Alpha")


if __name__ == "__main__":
    unittest.main()
