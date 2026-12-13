import unittest

from syncer import Syncer


def chapters(n, prefix="c"):
    return [{"number": float(i), "volume": None, "id": f"{prefix}{i}", "ids": [f"{prefix}{i}", f"{prefix}{i}-alt"]}
            for i in range(1, n + 1)]


class FakeMD:
    def __init__(self):
        self.statuses, self.links, self.read, self.rating_store, self.aggs, self.search_results = {}, {}, {}, {}, {}, {}
        self.calls = []

    def reading_statuses(self):
        return dict(self.statuses)

    def manga_details(self, ids):
        return {i: {"links": {"al": str(self.links[i])} if i in self.links else {}} for i in ids}

    def read_chapters(self, ids):
        return {i: list(self.read.get(i, [])) for i in ids}

    def ratings(self, ids):
        return {i: self.rating_store[i] for i in ids if i in self.rating_store}

    def aggregate(self, manga_id):
        self.calls.append(("aggregate", manga_id))
        return self.aggs.get(manga_id, [])

    def search(self, title):
        return self.search_results.get(title, [])

    def set_status(self, m, s):
        self.calls.append(("status", m, s))
        self.statuses[m] = s

    def mark_read(self, m, ids):
        self.calls.append(("read", m, sorted(ids)))
        self.read.setdefault(m, set()).update(ids)

    def set_rating(self, m, r):
        self.calls.append(("rating", m, r))
        if r:
            self.rating_store[m] = r
        else:
            self.rating_store.pop(m, None)


class FakeAL:
    def __init__(self, score_step=1):
        self.entries = {}
        self.calls = []
        self.score_step = score_step  # simulate list formats like 5 stars (step 20)

    def manga_list(self):
        return {k: dict(v) for k, v in self.entries.items()}

    def save(self, media_id, status=None, progress=None, score_raw=None):
        self.calls.append(("save", media_id, status, progress, score_raw))
        e = self.entries.setdefault(media_id, {"status": "CURRENT", "progress": 0, "volumes": 0, "score": 0, "titles": []})
        if status:
            e["status"] = status
        if progress is not None:
            e["progress"] = progress
        if score_raw is not None:
            e["score"] = int(round(score_raw / self.score_step) * self.score_step) if score_raw else 0


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.md = FakeMD()
        self.al = FakeAL()

    def syncer(self):
        return Syncer(self.md, self.al)

    def test_mangadex_reading_creates_anilist_entry_without_chapters(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.md.aggs["m1"] = chapters(20)
        self.md.read["m1"] = {"c1", "c2", "c3-alt"}
        self.md.rating_store["m1"] = 8
        self.syncer().run()
        # status and score are synced, chapter progress is never written to AniList
        self.assertEqual(self.al.entries[101]["progress"], 0)
        self.assertFalse([c for c in self.al.calls if c[3] is not None])
        self.assertEqual(self.al.entries[101]["status"], "CURRENT")
        self.assertEqual(self.al.entries[101]["score"], 80)

    def test_anilist_ahead_marks_mangadex_chapters(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.md.aggs["m1"] = chapters(10)
        self.md.read["m1"] = {"c1"}
        self.al.entries[101] = {"status": "CURRENT", "progress": 4, "volumes": 0, "score": 0, "titles": []}
        self.syncer().run()
        self.assertIn(("read", "m1", ["c2", "c3", "c4"]), self.md.calls)
        self.assertFalse([c for c in self.al.calls if c[3] is not None])

    def test_second_run_is_quiet(self):
        self.md.statuses["m1"] = "completed"
        self.md.links["m1"] = 101
        self.md.aggs["m1"] = chapters(5)
        self.md.read["m1"] = {"c5"}
        self.md.rating_store["m1"] = 7
        s = self.syncer()
        s.run()
        report = s.run()
        self.assertEqual(report["actions"], [])

    def test_lossy_anilist_score_format_does_not_loop(self):
        self.al = FakeAL(score_step=20)  # 5-star list: 70 is stored as 80
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.md.rating_store["m1"] = 7
        s = self.syncer()
        for _ in range(4):
            last = s.run()
        self.assertEqual(last["actions"], [])
        self.assertEqual(self.md.rating_store["m1"], 7)

    def test_score_changed_on_anilist_goes_to_mangadex(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.md.rating_store["m1"] = 6
        self.al.entries[101] = {"status": "CURRENT", "progress": 0, "volumes": 0, "score": 60, "titles": []}
        s = self.syncer()
        s.run()
        self.al.entries[101]["score"] = 90
        s.run()
        self.assertEqual(self.md.rating_store["m1"], 9)

    def test_first_run_conflict_mangadex_wins(self):
        self.md.statuses["m1"] = "on_hold"
        self.md.links["m1"] = 101
        self.md.rating_store["m1"] = 9
        self.al.entries[101] = {"status": "CURRENT", "progress": 0, "volumes": 0, "score": 50, "titles": []}
        self.syncer().run()
        self.assertEqual(self.al.entries[101]["status"], "PAUSED")
        self.assertEqual(self.al.entries[101]["score"], 90)

    def test_status_changed_on_anilist_goes_to_mangadex(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.al.entries[101] = {"status": "CURRENT", "progress": 0, "volumes": 0, "score": 0, "titles": []}
        s = self.syncer()
        s.run()
        self.al.entries[101]["status"] = "DROPPED"
        s.run()
        self.assertEqual(self.md.statuses["m1"], "dropped")

    def test_anilist_only_title_is_found_and_followed_on_mangadex(self):
        self.al.entries[202] = {"status": "CURRENT", "progress": 2, "volumes": 0, "score": 0, "titles": ["Foo"]}
        self.md.search_results["Foo"] = [{"id": "wrong", "links": {"al": "999"}}, {"id": "m2", "links": {"al": "202"}}]
        self.md.aggs["m2"] = chapters(5, "d")
        self.syncer().run()
        self.assertEqual(self.md.statuses.get("m2"), "reading")
        self.assertIn(("read", "m2", ["d1", "d2"]), self.md.calls)

    def test_removed_on_anilist_is_not_recreated(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        self.al.entries[101] = {"status": "CURRENT", "progress": 0, "volumes": 0, "score": 0, "titles": []}
        s = self.syncer()
        s.run()
        del self.al.entries[101]
        s.run()
        self.assertNotIn(101, self.al.entries)

    def test_unlinked_mangadex_title_is_skipped(self):
        self.md.statuses["m1"] = "reading"
        report = self.syncer().run()
        self.assertEqual(report["pairs"], 0)

    def test_dry_run_changes_nothing(self):
        self.md.statuses["m1"] = "reading"
        self.md.links["m1"] = 101
        s = Syncer(self.md, self.al, dry_run=True)
        report = s.run()
        self.assertTrue(report["actions"])
        self.assertEqual(self.al.entries, {})


if __name__ == "__main__":
    unittest.main()
