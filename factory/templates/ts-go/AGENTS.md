# [[.Name]]

A TypeScript single-page frontend and a Go API, built into one image. The
factory seeded this repository from its template `ts-go` with a minimal app
that builds, passes its checks and deploys to staging as it is. Its CI
(`.forgejo/`) is fixed: agents cannot change `.forgejo/`, so keep to these
conventions; a change that breaks them turns the checks red, and no merge
happens without green checks.

## Before you end

Run `bash check`, the repository's checks, which CI runs too, or `bash
check changed`, the same checks with the Go tests of only the packages
your change since `origin/HEAD` reaches. When it passes, commit and end.
`check` is yours: extend it when the app needs more checked, never remove
what it runs (the pull request checks go red when it no longer names
`gosec` and `go test -race`). A change to `check` waits for a human's
approval before it merges, since the criteria gate reads the reports it
writes.

`CHECK_REPORT=<file> bash check test <suite> [<name>]` runs one suite, or
the one named test in it, and writes a JUnit report to the file. A suite
is a Go package pattern such as `./proofs/size_bound`, or `web` or a path
under it such as `web/src/proofs/size_bound.test.ts`, which vitest runs.
A vitest test is named by a `test` at the top level of its file.

## The criteria's proofs

A plan's criteria are proven by tests that a separate session writes on
main, before the cards build the feature. No workspace holds them until
the criteria gate has run each one once, on the integration card's head.
You read every criterion in full, its claim, its inputs and its expected
numbers, and you write your own tests as usual: CI runs them, and they
are not the proof. A proof that did not pass that first run comes to you
as a finding with its code and its output, and its file is in your clone
at its path. Commit it there and fix what is wrong, the code or the
test, or ask on the card when the criterion itself cannot hold. From
then on the gate runs that file at every head. Say in your summary why
you changed a proof: the review compares it with the original.

## Layout

- The Go module is at the root: `go.mod`, module `[[.Image]]`. It carries
  `ignore ./web/node_modules` (the directive Go 1.25 has), because
  `go vet ./...`, gosec and `go test ./...` would otherwise walk
  `web/node_modules`, where some npm packages ship `.go` files.
- `internal/server.New(server.Config)` returns the app's `http.Handler`:
  `/healthz`, the API under `/api/`, the single-page app under `/app/`, and
  `/` redirecting to `/app/`. Tests start it with `httptest.NewServer`;
  `cmd/server` serves it on 8080 and reads `DATA_DIR`.
- Each feature registers its routes in its own file
  `internal/server/routes_<feature>.go`, from an init that calls
  `register`: never add a route in `New` or in another feature's file. The
  foundation puts what every handler needs (the store, the logged-in user)
  into `Deps`.
- `web/dist` is embedded with `//go:embed all:dist` in package `web`
  (`web/embed.go`). `web/dist/.gitkeep` is committed so the embed compiles
  before a build; `npm run build` puts it back after Vite empties `dist`.
  The Go tests of `/app/` need the web build first, as `check` runs it.
- `web/` is a Vite, React and TypeScript app with the scripts `lint`
  (`tsc --noEmit`), `test` (vitest) and `build`, and `package-lock.json`
  committed. Install with `npm ci --ignore-scripts`: no install script runs.
  `src/App.tsx` exports the routes; `src/test/render.tsx` has
  `renderAt(path)`, which renders them in a memory router, and
  `src/test/fetch.ts` has `mockFetch`, which answers each fetch by method
  and path (204 and 304 with no body).
- Migrations are named `<UTC yyyymmddhhmmss>_<slug>.sql`, the time the file
  was written, slug `[a-z0-9_]+`, never by the next number. The checks
  refuse a new `.sql` file under any `migrations/` directory named
  otherwise.
- Acceptance tests live in `acceptance/`: plain Go tests over `httptest`
  and `server.New`, run by `go test ./...`.
- The `Dockerfile` at the root builds `web` in a Node stage and the Go
  binary in a Go stage, and runs it as uid 65532 on 8080. Its base images
  are the factory store's copies (`ARG UPSTREAM`), pinned by digest; CI
  pins the app image by digest when it rolls.
[[- if index .Namespaces "deploy/staging"]]
- `deploy/base/` holds the workload: a Deployment (one replica, `strategy:
  Recreate` for the ReadWriteOnce data volume at `/data`, `/tmp` writable,
  probes on `/healthz`), the `data` claim and a Service on 8080. It already
  meets the namespace's Pod Security (restricted) and names the pull
  secret `forgejo-registry`: change it only for what the app needs.
  `deploy/staging/` sets the namespace and the image digest, which only
  CI's roll commits change.
  `deploy/smoke.sh` runs in CI against staging after every merge to main:
  `/healthz`, the app page and `authenticated_write`. Only that job reaches
  staging; pull request runs cannot. The card that owns
  `deploy/` fills `authenticated_write` with the spec's write and reads its
  token from the environment, where the project's Secrets arrive as
  `KEY=value` lines.
[[- end]]
- `factory/update.yaml` names the update's two commands, which the factory
  runs with no model to move the Go modules and npm packages to newer
  versions: `node factory/update.mjs list` and `node factory/update.mjs
  apply [unit...]`. Extend them when the app pins something more. A unit
  is `go <module>` or `npm <package>`. On a card that adapts the code to
  such a move, a push that changes a file of its `pins` is refused.

## What the checks run

Pull requests (`.forgejo/workflows/pr.yml`): `bash check`, that `check`
still runs `gosec` and `go test -race`, then the names of added migrations, and with a `Dockerfile` the image build. Deleting
`check` or the `Dockerfile` once they exist on main turns the checks red.
On `main` (`.forgejo/workflows/ci.yml`) `bash check` runs again. When the
factory's project file registers staging, the image is pushed by digest,
staging rolls and the run waits until staging's pod runs that digest; when
it registers prod as well, prod follows after 15 minutes on staging without
an alert, unless the factory holds production while a plan is open on main.
