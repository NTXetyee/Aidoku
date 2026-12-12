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

## Endpoints

- `GET /health`: liveness check.
- `GET /status?key=…`: the last 20 runs, with every change made and every error.
- `POST /sync?key=…`: run a sync right away.

## Settings

| Variable | Default | |
| --- | --- | --- |
| `SYNC_INTERVAL_SECONDS` | `60` | Time between checks. |
| `DRY_RUN` | `false` | Log changes without making them. |
| `STATE_PATH` | `/tmp/aidoku-sync-state.json` | Snapshot used to tell which side changed. On the free plan it is lost on restart. That is harmless: the next run treats it as a first run. |

## Tests

```bash
cd sync-server && python3 -m unittest -v
```
