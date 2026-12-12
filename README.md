# Poker buy-in tracker

A single-page tracker for a home poker game: buy-ins, rebuys, cash-outs in chips and "who pays who", with a shared player list, permanent game history and an all-time leaderboard.

- **Frontend:** plain `index.html` (no build step), hosted on Netlify. `config.js` holds the Supabase URL and publishable key.
- **Backend:** Supabase (Postgres). Everything lives in `supabase/migrations/`.

## How it works

The app is **open**: there's no sign-in, and anyone with the link can use it.

| Piece | Where |
| --- | --- |
| The game being played | only on the phone running it (`localStorage` key `poker-buyin-tracker-v2`), like the original app |
| Player list | table `players`, shared, readable and editable by anyone with the link |
| Finished games | tables `games` + `game_players`, written once by the `record_game` function when you press **Confirm & save game** |
| Leaderboard / history | views `leaderboard`, `game_summaries`, `settled_results` |

What that means in practice:

- Buy-ins, rebuys and cash-outs save to the phone instantly and don't need a connection. Refreshing or closing the tab keeps the game. Clearing the browser's data, or switching phones, loses it.
- Nothing reaches the history until you press **Confirm & save game**. If two phones both track and confirm the same night, the history gets two entries.
- Pressing Confirm again on the same phone, for example after a dropped connection, is safe. The game has an id made on the phone, so the database returns the already-saved game instead of a second copy.

Guarantees enforced in the database, for everyone:

- Nobody can write `games` or `game_players` directly. `record_game` is the only way in.
- `record_game` works out every total itself from buy-in counts and chip cash-outs, never trusting amounts sent by the page.
- `record_game` saves the whole game or nothing. A chip mismatch (unless "Settle anyway" was used), an unknown player or the same player listed twice means nothing is saved.
- Settled games can't be edited.
- Players can't be hard-deleted, only deactivated. Player names are unique ignoring case and extra spaces, among active players.
- "Settle anyway" stores `force_settled = true` and the chip discrepancy.
- Each game stores the players' names as they were at the time, plus their seat order. Payment transfers are rebuilt from these with the same rule as before: losers pay the biggest winner, and the biggest winner pays the other winners.

Because it's open, anyone who has the link (or finds the public key in this repo) could add fake games or rename players. If that ever matters, see "Locking it down" below.

## One-time Supabase setup

1. Create a Supabase project, then link this repo:

   ```bash
   supabase login
   supabase link --project-ref <your-project-ref>
   ```

2. Apply the migrations:

   ```bash
   supabase db push
   ```

3. Put your project URL and **publishable** key in `config.js`. Never use the secret / service-role key.

No auth settings are needed. Under **Authentication → Sign In / Providers** you can turn off "Allow new users to sign up", since nothing uses accounts.

## Fixing a bad game in the history

Settled games can't be edited through the app. To remove one, for example a duplicate from two phones, run this in the SQL editor using the game's id. The id is in the address bar on its History page, after `#/history/`:

```sql
begin;
alter table public.games disable trigger games_guard;
alter table public.game_players disable trigger game_players_guard;
delete from public.game_players where game_id = '<game id>';
delete from public.games where id = '<game id>';
alter table public.game_players enable trigger game_players_guard;
alter table public.games enable trigger games_guard;
commit;
```

## Locking it down

Before `supabase/migrations/20261213000000_open_access.sql`, the app required an emailed sign-in link and a row in `group_members`. To go back to that, restore the membership checks in `private.is_group_member` / `private.is_group_admin` from the first migration, revoke the `anon` grants that migration added, and bring back the sign-in screen from git history.

## Local development

Any static file server works, for example:

```bash
python3 -m http.server 8000
```

Then open http://localhost:8000.

## Tests

`supabase/tests/rls_and_settlement.sql` runs as a visitor who isn't signed in. It checks:

- what can and can't be written directly
- `record_game`: bad submissions saving nothing, the chip check and force-settle, and retries
- that settled games are immutable
- renaming and deactivating players
- the leaderboard maths

It runs inside a transaction and rolls back, so it leaves no data behind:

```bash
supabase db query --remote -f supabase/tests/rls_and_settlement.sql
```

No error output means every assertion passed. A failure aborts with the failing message.

## Deploying (Netlify)

The site is static. In Netlify:

- Link the GitHub repo.
- Leave the build command empty.
- Set the publish directory to the repo root.

No environment variables are needed, because `config.js` contains only public values.

## Old browser data

The very first version of the app kept its game under `poker-buyin-tracker-v1`. This version uses a new key and leaves the old one alone. That old data isn't imported, and past games were never stored by the old app, so they can't be rebuilt.
