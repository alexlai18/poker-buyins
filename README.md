# Poker buy-in tracker

A single-page tracker for a home poker game: buy-ins, rebuys, cash-outs in chips and "who pays who", with a shared player list, permanent game history, an all-time leaderboard and Monday–Sunday weekly results (Sydney time).

- **Frontend:** plain `index.html` (no build step), hosted on Netlify. `config.js` holds the Supabase URL and publishable key.
- **Backend:** Supabase (Postgres + Auth). Everything lives in `supabase/migrations/`.

## How it works

| Piece | Where |
| --- | --- |
| Players, games, participants | tables `players`, `games`, `game_players` |
| Who may sign in and what they can do | `group_members` + Row Level Security on every table |
| All game changes (add, rebuy, undo, cash-out, remove, settle, discard) | Postgres functions such as `settle_game`, called with `supabase.rpc` |
| Leaderboard / weekly / history | views `leaderboard`, `weekly_player_results`, `weekly_summaries`, `game_summaries`, `settled_results` |

Key guarantees, enforced in the database rather than the page:

- Signed-out visitors can't read or write anything. Signed-in users only see their own group.
- There's at most one active game per group.
- A player can't be in the same game twice. Player names are unique ignoring case and extra spaces, among active players.
- Settling is one transaction that computes the totals itself, never trusting numbers sent by the page. It's idempotent, so retrying returns the already-saved result.
- Settled and discarded games can't be edited.
- Every game change quotes the game's `version`. A device working from an old copy gets a "changed on another device" error instead of overwriting newer data.
- "Settle anyway" stores `force_settled = true` and the chip discrepancy.
- "Start a new game" during a game marks it `cancelled`. It stays in the database but never counts in results.
- Payment transfers are rebuilt from the stored per-player results in `seat_order`, using the same rule as before: losers pay the biggest winner, and the biggest winner pays the other winners.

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

3. **Authentication → URL Configuration**:
   - Site URL: your Netlify URL, e.g. `https://peppy-pie-42e239.netlify.app`.
   - Redirect URLs:
     - `https://peppy-pie-42e239.netlify.app/**`
     - `https://deploy-preview-*--peppy-pie-42e239.netlify.app/**`, if you use deploy previews
     - `http://localhost:8000/**`, for local development
4. **Authentication → Sign In / Providers**:
   - Leave Email enabled.
   - Turn **off** "Allow new users to sign up". The app also asks Supabase never to create users from the sign-in form, so only invited emails can sign in.
5. Put your project URL and **publishable** key in `config.js`. Never use the secret / service-role key.

## Adding and removing people who can use the app

Poker *players* don't need accounts. Only people who run the tracker do.

1. Invite them: **Authentication → Users → Invite user**, then enter their email.
2. Once they've accepted, add them to the group in the SQL editor:

   ```sql
   insert into public.group_members (group_id, user_id, role)
   select '00000000-0000-0000-0000-000000000001', id, 'admin'
   from auth.users where email = 'person@example.com';
   ```

   `admin` can manage games and players. `member` can only view.
3. To remove someone, delete their row:

   ```sql
   delete from public.group_members
   where user_id = (select id from auth.users where email = 'person@example.com');
   ```

   Also delete the user under **Authentication → Users** if they shouldn't be able to sign in at all.

## Local development

Any static file server works, for example:

```bash
python3 -m http.server 8000
```

Then open http://localhost:8000. Make sure `http://localhost:8000/**` is in the Supabase redirect URLs so the sign-in link comes back here.

## Tests

`supabase/tests/rls_and_settlement.sql` checks access rules, every game function, settlement (including the chip check, force-settle and retries), leaderboard and weekly maths, and Sydney week boundaries. It runs inside a transaction and rolls back, so it leaves no data behind:

```bash
supabase db query --remote -f supabase/tests/rls_and_settlement.sql
```

No output except the final `set_config` row means every assertion passed. A failure aborts with the failing message.

## Deploying (Netlify)

The site is static. In Netlify:

- Link the GitHub repo.
- Leave the build command empty.
- Set the publish directory to the repo root.

No environment variables are needed, because `config.js` contains only public values.

## Old browser data

Before this version, the current game was saved only in that browser's `localStorage` under `poker-buyin-tracker-v1`. The new app doesn't import or delete it. Past games were never stored by the old app, so they can't be rebuilt.
