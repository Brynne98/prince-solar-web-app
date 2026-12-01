# Prince Solar web app

## Where this lives

- **Code:** GitHub, account `Brynne98`, repo `Brynne98/prince-solar-web-app`.
- **Remote:** `origin` = `git@github.com:Brynne98/prince-solar-web-app.git`, SSH.
  `ssh -T git@github.com` must answer "Hi Brynne98!" before any push; this machine
  has two GitHub accounts and the wrong key authenticates as the wrong person.
- **Branch:** `main`. No feature branches; commits land on main.
- **Frontend host:** Cloudflare Pages project `prince-solar-web-app`, serving `public/`:
  the app at app.princesolarhub.co.za, the showcase at princesolarhub.co.za (a Cloudflare
  URL rewrite serves `/welcome` for `/`; www redirects to the apex). Since 2026-10-26
  (SOLAR-190) every princesolarhub.com address 301s to the same path on .co.za; keep
  .com renewing. .co.za is registered at xneelo (company account), DNS on Cloudflare. Published only by `npm run release` (SOLAR-679; build on push is off).
  Its settings are in the Cloudflare dashboard, not this repo.
  Build command `npm ci && npm run build` compiles `public/*.jsx` into `public/build/` (not in
  git; SOLAR-131). GitHub Pages is off
  (SOLAR-110); the old `brynne98.github.io/prince-solar-web-app` address is a 404.
- **Backend host:** Supabase project `pmakzojwhouamawgszrc` (see `public/config.js`).
  The Supabase CLI login stored on this machine reaches it directly.
- **Issues:** Plane, workspace `brynne98`, project **Prince Solar** (tickets
  `SOLAR-*`; older ones are `BP-*` in Linear).

## Releasing

One command, from this Mac, after the commit is on main and its GitHub checks are green:

```bash
npm run release
```

It ships the database, then the functions, then the frontend, and stops at the first failure.
A push to main publishes nothing (Cloudflare's build on push is off). `npm run release -- --frontend-only`
ships the frontend alone (no function deploy; stops if a migration is pending). Runbook: `DEPLOY.md`.

Nothing here is permission to run it. Push to main and release only on Brynne's explicit
say-so, every time.

## Reuse before you build

- Before writing any UI or helper, read `COMPONENTS.md`. If something there is close,
  use it or add a prop to it; a second version of the same thing is a bug.
- A new shared piece goes in the file `COMPONENTS.md` says it belongs to, and gets a
  line in `COMPONENTS.md` in the same change.
- `npm test` runs `scripts/reuse-check.mjs`. When you remake something it doesn't catch
  yet, add a rule for it there.

## Analytics

- Every new feature sends a PostHog event when it's used: `window.track('name_done', {...})`
  (snake_case, past tense). Set up in `public/config.js` (SOLAR-85).
- Never send emails, names, SunSynk logins or readings as event properties. The user is
  known by their Supabase user id only.
- New data collected goes in `public/privacy.html`.
- Event names, the properties every event carries and what the phone apps must send: `ANALYTICS.md`
  (SOLAR-423). A new event gets a line there.
