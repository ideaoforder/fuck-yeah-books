# Handoff: deploying Shelf (fuck-yeah-books) with Kamal

Written 2026-12-25 to move this work from a cloud session into the IDE. Read
this, then **settle the open decision first**: everything else follows from it.

## Goal

Run the app on the VPS that already runs **arcade** (live, docker compose),
deployed with **Kamal 2** like **dropbox-playlists**, images on **ghcr.io**,
served at `https://books.<domain>`.

## Where things stand

| Repo / branch | State |
|---|---|
| `fuck-yeah-books` `main` (`a5a1ae7`) | The app: accounts (users + per-person reading data), lists, genres, etc. 95 tests pass. Mark's local DB has already run migration 007 and has accounts. |
| `fuck-yeah-books` `kamal-deploy` (this branch) | Deploy work: Dockerfile, `config/deploy.yml`, `.kamal/secrets`, `/up`, backups, `bin/console`. **Not deployed, image never built.** Has two `TODO` placeholders. |
| `arcade` `caddy-extra-sites` (`4cb1ab5`) | Pushed, **PR not opened** (session lacked permission). Only needed for option A below. **Don't merge until the decision is made.** https://github.com/ideaoforder/arcade/pull/new/caddy-extra-sites |

## Open decision: what owns ports 80/443 on the VPS?

Arcade **does not use Kamal**. It's docker compose, and in public mode its
Caddy container publishes **80/443** and handles TLS
(`docker-compose.public.yml`). Kamal 2's `kamal-proxy` also wants 80/443 by
default. Two things can't hold the same ports.

**First, look at how dropbox-playlists is deployed** (the cloud session
couldn't access that repo). Key questions:

1. Is dropbox-playlists already on this same VPS? If so, kamal-proxy is either
   already on 80/443, which means arcade isn't actually in public mode there,
   or it's running with `proxy.run.publish: false` / other ports. Check on the
   server:
   ```sh
   docker ps --format 'table {{.Names}}\t{{.Ports}}'
   ss -ltnp | grep -E ':(80|443)\b'
   docker network ls | grep kamal
   ```
2. What conventions does its `config/deploy.yml` use (ssh user, builder,
   registry, secrets source, aliases)? Copy them into this repo's config.

Then pick one:

- **A. Arcade's Caddy stays the front door** (what this branch is built for).
  kamal-proxy runs with `proxy.run.publish: false`; arcade's Caddy joins the
  `kamal` network and proxies `books.<domain>` → `kamal-proxy:80`. Needs the
  arcade branch. Kamal still does zero-downtime deploys; TLS stays in Caddy.
- **B. kamal-proxy is the front door.** In `config/deploy.yml`: remove
  `proxy.run`, set `proxy.ssl: true`. Arcade's Caddy must stop publishing
  80/443 and sit behind kamal-proxy, e.g. as a target on the `kamal` network
  registered with `kamal-proxy deploy`, or by deploying arcade itself with
  Kamal. That's a bigger arcade change and a brief cutover on a live service.
  Probably right if dropbox-playlists already put kamal-proxy on 80/443.
- **C. No Kamal.** A compose stack behind arcade's Caddy. Unlikely given the
  goal.

Note: `proxy.run` settings are per *server*, shared by every Kamal app on it.
If dropbox-playlists boots kamal-proxy with different `run` settings, Kamal
will complain. Make them agree.

## What's on this branch

| File | Purpose |
|---|---|
| `Dockerfile` | Multi-stage, `ruby:3.3-slim`, build-essential only in the build stage, non-root `app` (uid 1000), `/data` for SQLite, Puma on :3000. |
| `.dockerignore` | Keeps `.env*`, `db/*.sqlite3*`, `.kamal/`, `.git`, `test/` out of the image. **Important:** the local `.env` holds the dev `SESSION_SECRET` and Google key. |
| `config/deploy.yml` | `service: books`, image `ideaoforder/fuck-yeah-books` on ghcr.io, `builder.arch: amd64`, volume `books_data:/data`, `proxy` (option A settings), env, aliases (`user`, `console`, `backup`, `enrich`, `shell`, `logs`). **TODOs:** `SERVER_IP`, `proxy.host`. |
| `.kamal/secrets` | No values. Reads `gh auth token` and two macOS Keychain items (setup commands in the file). Swap for dropbox-playlists' approach if it differs. |
| `config/puma.rb` | **Single process on purpose** (`workers 0`): login throttling and background metadata lookups keep state in memory. Threads 3–5. |
| `config.ru` | Starts the daily backup thread when `SHELF_DAILY_BACKUP` is set (production). |
| `lib/shelf/backup.rb`, `bin/backup` | `VACUUM INTO` snapshots to `<db dir>/backups/` (consistent while running), newest 14 kept; daily ~03:17 server time. |
| `bin/console` | IRB with the app loaded (`Current.user = User.first(email: …)` for personal fields). |
| `app.rb` | `GET /up` (public health check: app up + `SELECT 1`), request logging to stderr. |

## Verified vs. not

Verified in the cloud session:
- Full test suite (95 runs).
- Production boot (`APP_ENV=production`, file DB) behind simulated
  Caddy → kamal-proxy headers: `/up` 200 without login; anonymous `/` →
  `https://books.example.com/login`; session cookie `secure; httponly;
  samesite=lax`; share links come out as `https://books.example.com/l/…`
  (Rack trusts `X-Forwarded-Proto` from Docker's private IPs); the request log
  shows the real client IP; `bin/backup` works; boot **aborts** without
  `SESSION_SECRET`.
- `config/deploy.yml` parses. The proxy keys were checked against the Kamal
  docs: `proxy.run.publish: false`; with `ssl: false`, `X-Forwarded-*` are
  forwarded.
- Arcade branch: `caddy validate` (v2.8.4) passes in LAN-HTTP, LAN-HTTPS and
  public modes, and with a `books.caddy` site, books gets its own host route
  (outside the invite gate). `docker compose config` merges: caddy is on
  `default` + `kamal` in public mode only.

**Not verified** (the sandbox couldn't reach Docker Hub, RubyGems or the VPS):
- `docker build` / `kamal build`. The first real build is yours.
- `kamal setup` / any server step.
- Live Open Library / Google Books lookups (tested against canned responses).

## Runbook (option A; adjust for B)

1. **Back up first.** `cp db/shelf.sqlite3 db/shelf.$(date +%F).sqlite3`
2. **Lockfile with Linux.** The image needs a committed `Gemfile.lock`:
   `bundle lock --add-platform x86_64-linux` (keep your Mac platform too), then commit it.
3. **Fill the TODOs** in `config/deploy.yml` (server IP, `proxy.host`) and
   align with dropbox-playlists' conventions.
4. **Secrets** (see `.kamal/secrets`): `gh auth refresh -h github.com -s write:packages`,
   then add the two Keychain items. Use a **new** session secret for
   production, not the one in your local `.env`.
5. **DNS**: `A` record `books.<domain>` → VPS.
6. **Build locally first** to shake out Dockerfile issues:
   `docker build --platform linux/amd64 -t books-test .`, then
   `docker run --rm -e APP_ENV=production -e SESSION_SECRET=$(openssl rand -hex 64) -p 3000:3000 books-test`
   and `curl localhost:3000/up`.
7. `kamal setup`. This creates the `kamal` network and starts kamal-proxy (no
   host ports under option A).
8. **Arcade** (option A): merge `caddy-extra-sites`; on the server, in the
   arcade checkout: create `caddy/sites/books.caddy`
   ```
   books.<domain> {
   	encode zstd gzip
   	reverse_proxy kamal-proxy:80
   }
   ```
   then `docker compose -f docker-compose.yml -f docker-compose.public.yml up -d`
   (recreates caddy on the `kamal` network; Caddy fetches the cert).
9. **Move the library in** (stop using the local app first):
   ```sh
   scp db/shelf.sqlite3 root@SERVER:/tmp/shelf.sqlite3
   ssh root@SERVER 'c=$(docker ps -qf label=service=books) &&
     docker cp /tmp/shelf.sqlite3 $c:/data/shelf.sqlite3 &&
     docker exec -u root $c chown app:app /data/shelf.sqlite3 && rm /tmp/shelf.sqlite3'
   kamal app boot
   ```
   (`docker cp` writes files as root; the app runs as `app`, hence the chown.)
10. Log in at `https://books.<domain>`. Accounts came with the DB
    (`kamal user list`).
11. **Off-server backups**: pull `/var/lib/docker/volumes/books_data/_data/backups/`
    to the Synology NAS nightly (rsync over ssh).

After that, a deploy is just `kamal deploy`.

## Gotchas

- **Migration 007 is irreversible** (it moved personal data into `user_books`
  and dropped columns from `books`). Keep the pre-accounts backup.
- **Code reload:** Sinatra doesn't reload, so restart after pulling. A stale
  server against a migrated DB gives `no such column: status`.
- **Secure cookies** mean production must be reached over HTTPS, or logins
  silently fail.
- **SQLite + rolling deploy:** old and new containers briefly share the file.
  That's fine at household scale, and new migrations should stay additive.
- **Auth surface:** `PUBLIC_PATHS` in `app.rb` (`/up`, `/login`, `/l/<token>`
  + `.json`). Static files are served before the login filter. Everything
  else redirects to `/login` (or 401 for `/api/*` and JSON).
- **Puma must stay single-process** unless throttling and enrichment state
  move out of memory.
- **`host_authorization`** is wide open (`permitted_hosts: []`), which is fine
  behind proxies. Tighten to the domain if you like.

## App context (for whoever picks this up)

- Sinatra + Sequel + SQLite, no Rails. `bundle exec rake` runs the tests.
  The test helper logs in a user and sets `Shelf::Current.user`.
- **Per-person data:** `Book#status/rating/review/reviewed_on/notes/reads` read
  and write the *current user's* `user_books` row via `Shelf::Current`. Use
  `Book.with_entries(user)` to filter/sort on those in SQL, and
  `Book.preload_entries(books)` to avoid N+1 queries on list pages.
- **Accounts:** `bin/user` (`kamal user …` on the server). Passwords use
  scrypt via OpenSSL (no native gem).
