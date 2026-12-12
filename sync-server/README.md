# Aidoku sync hub (MangaDex ⇄ AniList)

This is a small service that runs on Render and keeps your MangaDex and AniList accounts in step:

| What | Rule |
| --- | --- |
| Chapters | Whichever side has read further wins, and progress never goes backwards. A chapter read on MangaDex shows up on AniList, and AniList progress is marked read on MangaDex. |
| Status (reading, completed, …) | The side that changed since the last check wins. On the first run, or if both changed, MangaDex wins. |
| Score | MangaDex ratings (1–10) become AniList scores, in whatever score format your AniList list uses. A score changed only on AniList goes back to MangaDex. |
| Removed titles | A title you remove on one side is not added back from the other. |

Titles are paired through the AniList link that MangaDex stores on each title. AniList entries
that aren't followed on MangaDex are looked up by title and accepted only when the MangaDex
result links back to that exact AniList entry. Titles MangaDex has no AniList link for are skipped.

Aidoku itself writes to MangaDex and AniList directly as you read, through its MangaDex and
AniList trackers. This service catches everything done outside Aidoku, about once a minute.

## In Aidoku

Settings → Tracking:
- Log in to **AniList** and **MangaDex**. MangaDex asks for the same four values as the server, below.
  Both logins are saved in Aidoku's app data, so AltStore's backup brings them back after the app is
  deactivated and reactivated.
- **Auto-link MangaDex & AniList** (on by default): titles you add or read are linked automatically.
  **Link Library Now** does the same for everything already in your library.
- **Sync When Opening Aidoku** (on by default): every time the app opens or comes back to the foreground,
  it checks both logins, sends anything that failed while offline, and marks chapters read that you
  read elsewhere (from your AniList list, and from MangaDex for titles from the MangaDex source).

Everything is optional: with no accounts logged in, Aidoku works exactly as before, offline included.

## 1. Get the credentials

**MangaDex:** go to mangadex.org → Settings → API Clients → create a personal client.
MangaDex has to approve it, which can take a while. Then note its client ID and secret.
Your MangaDex username and password are needed too.

**AniList:**
1. Go to anilist.co → Settings → Developer → Create New Client, with the redirect URL
   `https://anilist.co/api/v2/oauth/pin`.
2. Open `https://anilist.co/api/v2/oauth/authorize?client_id=YOUR_CLIENT_ID&response_type=token`
   while logged in, approve it, and copy the token shown. It is valid for a year.

## 2. Deploy on Render

1. On render.com: New → Blueprint, then pick this repository and the branch that has
   `render.yaml` in it.
2. Fill in `MANGADEX_USERNAME`, `MANGADEX_PASSWORD`, `MANGADEX_CLIENT_ID`,
   `MANGADEX_CLIENT_SECRET` and `ANILIST_TOKEN` when asked. `SYNC_API_KEY` is generated for you.
3. To preview without changing anything, set `DRY_RUN` to `true` first, then open
   `https://<your-service>.onrender.com/status?key=<SYNC_API_KEY>` to see what it would do.
   Set it back to `false` once the plan looks right.

## 3. Keep it awake (free plan)

Render's free plan stops a service after 15 minutes without requests, which also stops the sync.
The `Keep sync hub awake` GitHub workflow pings it every 10 minutes. To turn it on, add a
repository variable `SYNC_SERVER_URL` = `https://<your-service>.onrender.com` (GitHub → Settings →
Secrets and variables → Actions → Variables). Scheduled workflows only run from the default
branch, so this needs to be merged into `main`. A paid Render instance doesn't need it.

## 4. Use it from Claude (MCP connector)

The same service also serves an [MCP](https://modelcontextprotocol.io) endpoint, so you can add it
to claude.ai as a custom connector. Claude can then read your lists, look titles up and search
MangaDex to recommend what to read next, and add the titles you pick to Plan to Read.
Recommending is Claude's job in the chat. The server only supplies the data and the write
actions.

| Tool | What it does |
| --- | --- |
| `get_lists` | Your titles grouped by status (MangaDex statuses, plus AniList entries not followed on MangaDex), with MangaDex/AniList ids, chapters read, your score (1–10) and tags. Cached for 5 minutes. |
| `get_title` | One title: description, genres/themes, publication status, demographic, year, community rating, AniList link, and your status, progress and score. |
| `search_manga` | Search MangaDex by title and/or tags (e.g. `Romance` + `Isekai`), filter by demographic/status/content rating (all ratings by default), sort by popularity or rating, and optionally hide what you already have. |
| `add_to_plan_to_read` | Sets the title to `plan_to_read` on MangaDex and `PLANNING` on AniList (if linked). Refuses titles you're reading, re-reading or have completed unless you explicitly confirm. Aidoku puts it in "Plan to Read" the next time it opens. |
| `set_status` | Sets any status (reading, completed, on hold, dropped, …) on both sites. |
| `rate` | Sets your 1–10 score on MangaDex, and on AniList if the title is on your list. |

With `DRY_RUN=true` the write tools report what they would do and change nothing.

### Add the connector

1. On Render, open the service → Environment and copy `MCP_SECRET` (the Blueprint generates it;
   on an existing service add it yourself, see below). The endpoint stays off while it is empty
   or shorter than 24 characters.
2. On claude.ai: **Customize → Connectors → + Add → Add custom connector**
   (https://claude.ai/customize/connectors).
3. Fill it in one of two ways:
   - **Recommended:** URL `https://<your-service>.onrender.com/mcp`, sign-in method
     **API key**, paste `MCP_SECRET` as the key, send as **Authorization: Bearer**.
   - **Or** URL `https://<your-service>.onrender.com/mcp/<MCP_SECRET>` with sign-in method
     **No sign-in**. This only works if the secret has no `/`, `+` or `=` in it;
     `/status?key=…` shows `"secret_usable_in_url"`. To get one that does, set `MCP_SECRET`
     to the output of `python3 -c "import secrets; print(secrets.token_urlsafe(32))"`.
4. Click **Add**, then enable it in a chat from **+ → Connectors**.

On the free plan the first request after the service has been asleep takes up to a minute while
it wakes up. If Claude reports the connector as unavailable, ask again, or keep it awake (section 3).

### What the secret protects, and what it doesn't

- Anyone who has the secret (or the full `/mcp/<secret>` URL) can read your lists and change
  statuses and ratings on your MangaDex and AniList accounts. They can't see your MangaDex
  password, client secret or AniList token, and they can't delete titles. Treat the secret
  like a password: don't paste the URL into chats, issues or screenshots.
- The bearer-header form keeps the secret out of the URL, so it doesn't end up in Render's request
  logs, proxies or browser history. The server never logs it either way (paths are logged as
  `/mcp/<secret>`), but Render's own HTTP logs may record full URLs. That is why the header form
  is preferred.
- It is one shared secret, not a per-user login. Everyone who uses the connector acts as you.
  There is no OAuth, so there is nothing to revoke per device. To cut off access, change
  `MCP_SECRET` on Render (the service restarts) and update the connector.
- Traffic is encrypted by Render's HTTPS. The service has no other users, so the secret is the
  only line of defence. Pick a long random value (the generated one is fine).

### Example prompts

- "Look at my manga lists and recommend 5 titles I haven't read, based on what I scored 8 or higher."
- "I loved *Frieren*. Find similar completed series on MangaDex that aren't on my lists yet."
- "What's on my Plan to Read list? Which of those are finished, so I can binge them?"
- "Add the 2nd and 4th recommendation to my Plan to Read."
- "Search MangaDex for seinen psychological thrillers sorted by rating, hide ones I already have."
- "Mark *Blue Lock* as on hold and rate *Vinland Saga* 10."

## Endpoints

- `GET /health`: liveness check.
- `GET /status?key=…`: the last 20 runs, with every change made and every error, and whether the MCP endpoint is on.
- `POST /sync?key=…`: run a sync right away.
- `POST /mcp` (header `Authorization: Bearer <MCP_SECRET>`) or `POST /mcp/<MCP_SECRET>`: the MCP
  endpoint (Streamable HTTP, JSON responses, protocol versions 2024-11-05 to 2025-11-25).

## Settings

| Variable | Default | |
| --- | --- | --- |
| `SYNC_INTERVAL_SECONDS` | `60` | Time between checks. |
| `DRY_RUN` | `false` | Log changes without making them. |
| `MCP_SECRET` | generated | Enables the MCP endpoint (at least 24 characters). Empty = off. |
| `MCP_CACHE_SECONDS` | `300` | How long `get_lists` reuses its data before asking MangaDex/AniList again. Writes clear it right away. |
| `STATE_PATH` | `/tmp/aidoku-sync-state.json` | Snapshot used to tell which side changed. On the free plan it is lost on restart. That is harmless: the next run treats it as a first run. |

## Tests

```bash
cd sync-server && python3 -m unittest -v
```

No dependencies are needed to run the service or the tests (standard library only). If the
official `mcp` Python SDK is installed (`pip install mcp`), one extra test also connects to the
endpoint with the SDK's own client. Otherwise it is skipped.
