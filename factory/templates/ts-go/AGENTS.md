# [[.Name]]

A TypeScript single-page app in `web/` and a Go API, built into one image.
`bash check --help` prints how to run the checks.

- Each feature registers its routes in its own file
  `internal/server/routes_<feature>.go`, from an `init` that calls
  `register`. Never add a route in `New` or in another feature's file.
- What every route needs, such as the store and the logged-in user, goes
  into `Deps`.
- Web tests render a path with `renderAt` (`web/src/test/render.tsx`) and
  answer each fetch by method and path with `mockFetch`
  (`web/src/test/fetch.ts`).
- Run `npm ci` and `npm install` with `--ignore-scripts`: no install script runs.
[[- if index .Namespaces "deploy/staging"]]
- `deploy/smoke.sh` checks staging after every merge to main.
[[- end]]
