# ai-software-factory-infra

What the cluster is: OpenTofu for Hetzner Cloud servers, Talos machine
configs, Flux-managed platform manifests. Design lives in the
ai-software-factory repo. No coding agent writes here: a human does, and the
factory merges its own mechanical pull requests (schema copies, image pins
and the moves that follow the upstream lists).

## Flux layout

Flux reads
`https://git.aisoftwarefactory.world/sf/ai-software-factory-infra`,
sync path `clusters/sf`:

- `clusters/sf/flux-system/` — Flux's controllers and the flux-system sync.
  `gotk-components.yaml` is `install.yaml` of the flux2 release, unedited, and
  its kustomization leaves out the controllers that the factory does not run.
  `flux bootstrap` writes that file in another form, so nothing runs it any more.
  The part `flux-rolled` is Ready once the four controllers are rolled out, and
  `platform` waits for it, so each push reaches `platform` up to a minute later.
  `k8s/platform/flux-probe` is a release of one ConfigMap that holds Flux's
  version: each move of Flux changes it, so `platform` is Ready only once the new
  helm-controller has upgraded it.
- `clusters/sf/platform.yaml` — the Kustomization that owns the platform
  tree; `clusters/sf/kustomization.yaml` is the sync build root. `platform`
  and `factory` set `wait: true`: each is Ready, and `platform` posts its
  commit status `flux/platform`, only once every object it applied is
  healthy by kstatus, the HelmReleases included. `platform`'s timeout of
  20 minutes leaves its slowest HelmRelease its own 15 (SigNoz, Forgejo);
  past it the Kustomization reads False and tries again at its next
  interval. `factory` waits for `platform` to be Ready, so while a
  HelmRelease upgrades or has failed, what the code repository ships to
  `factory` waits too.
- `clusters/sf/factory.yaml` — the GitRepository `factory-code` (the code
  repo, secret `forgejo-pat`) and the Kustomization `factory` that applies
  the code repo's `k8s/` tree (namespace `factory`, prune on, after
  `platform`).
- `clusters/sf/notifications.yaml` — the Provider `forgejo-infra` (type
  `gitea`, secret `forgejo-commit-status`) and its Alert: every
  reconciliation of the Kustomizations `flux-system` and `platform` posts
  a commit status on the revision it applied, contexts `flux/flux-system`
  and `flux/platform` (success, or failure on an error), which the infra
  project's chain requires. The contexts name the Kustomization only,
  through `commitStatusExpr`: Flux's default ends in the Provider's UID,
  which a rebuild changes. The infra project file's `chain.requires` and
  the Alert's `eventSources` change together: a Kustomization renamed in
  or removed from the Alert posts no more, and the head stalls by design.
- `k8s/platform/` — the platform tree: chart sources, Gateway API edge,
  cert-manager and Forgejo HelmReleases, CNPG, local-path (and its class
  `factory-cache`: the per-project Go build and npm caches of agent
  sessions and CI runs, a directory per claim name under
  /var/lib/factory-cache on EPHEMERAL, not the noexec user volume, that
  Retain keeps; only factoryd may claim it; local-path's `setup.sh`
  prunes them at each claim: a cache unclaimed for 14 days goes, one
  above 10 GiB loses its files unchanged for 3 days; tested by
  `scripts/cache-setup-test/test.sh`), and the
  CoreDNS Corefile. The Corefile's rewrite sends in-cluster git DNS to
  the gateway Service; prune is on, so deleting coredns.yaml from the
  tree deletes the rewrite and re-breaks the Flux sync. From here on,
  platform changes ship as commits to this tree and Flux applies them;
  nothing is applied by hand.
- `k8s/platform/node-update/` — the job that moves the nodes to the Talos
  and Kubernetes of its versions files, which the factory's cards change
  (`talos/README.md`, "The job that updates the nodes"; tested by `scripts/node-update-test/test.sh`). It is a Flux part of its own
  (`clusters/sf/node-update.yaml`), and its admission policy refuses an
  object that any other part writes into its namespace. Its Talos ServiceAccount needs the nodes'
  KubeTalosAPIAccessConfig document first.
- `k8s/platform/part-guard/` — the job that makes a backup before the base
  layer changes or a part of the cluster moves to a version that can change its
  data, and restores that data when the move fails ([its README](k8s/platform/part-guard/README.md); tested
  by `scripts/part-guard-test/test.sh`). It is a Flux part of its own
  (`clusters/sf/part-guard.yaml`), guarded like `node-update`: its account
  reads every Secret of `platform` and `forgejo`.
- Seeded secrets (`app-secret`, `pg-*`,
  `cnpg-s3-creds`, `athens-s3-creds` (Athens's own S3 key pair, `ATHENS_S3_ACCESS_KEY_ID` and `ATHENS_S3_SECRET_ACCESS_KEY`, of a second Hetzner project without a bucket), `forgejo-admin-secret` (keys `username` `factory-admin`, `password` `FORGEJO_FACTORY_ADMIN_PASSWORD`: the chart's site admin, see Accounts), `forgejo-db-creds`,
  `hetzner-s3-creds`, `litellm-master-key`,
  `litellm-zai` (key ZAI_CODING_KEY, z.ai's GLM models, the model of each text class), `litellm-qwen` (key ALIBABA_CLOUD_KEY, Alibaba's Qwen model behind the `vision` alias), `cloudflare-dns-token` (namespace `platform`, key `api-token`: cert-manager's token for the proof over DNS, value `CLOUDFLARE_DNS_TOKEN` in `.env.tools`), `signoz-root` (namespace `platform`, keys `email`, `password`: SigNoz's root login, value `SIGNOZ_ADMIN_PASSWORD` in the seed env, created by `scripts/seed-secrets.sh`; the SigNoz HelmRelease fails until it exists), `signoz-clickhouse` (namespace `platform`, key `password`: ClickHouse's user `admin`, as which SigNoz's server, collector and schema migrator log in; the SigNoz HelmRelease's post-renderer swaps the chart's plain values for references to it, in the installation (`k8s_secret_password`) and in the env of the three SigNoz workloads, since the chart's default is public; no stored value, `scripts/seed-secrets.sh` generates it with `openssl rand -hex 32`, hex because it stands in their DSNs; the SigNoz HelmRelease fails until it exists), `signoz-clickhouse-operator-password` (namespace `platform`, key `password`: the password of the operator's own ClickHouse user, taken through `valuesFrom`; generated by the same script), `signoz-webhook` (namespaces `factory` and `platform`, key `password`: the basic auth of SigNoz's webhook channel to factoryd, which factoryd needs to boot; `scripts/seed-secrets.sh` mints it with `openssl rand -hex 30` plus a suffix that meets SigNoz's password rule (upper, lower, digit, symbol), or copies the one that exists into the namespace that lacks it), `signoz-factoryd` (namespaces `factory` and `platform`, keys `email`, `password`: factoryd's SigNoz viewer, which the `signoz-objects` job creates from the `platform` copy; seeded the same way), `signoz-s3` (namespace `platform`, key `s3.xml`: the S3 key pair `HETZNER_S3_ACCESS_KEY_ID`/`HETZNER_S3_SECRET_ACCESS_KEY` from `.env.tools` wrapped in the XML ClickHouse reads through `include_from`, created by `scripts/seed-secrets.sh`; the ClickHouse pod does not start until it exists, see Telemetry), `forgejo-secret-key` (namespace `forgejo`, the pinned Forgejo `SECRET_KEY`; a new key makes every stored Actions secret unreadable), `github-mirror` (namespace `forgejo`, key `token`: the fine-grained GitHub token of the push mirrors, the two repositories only, contents read and write; value `GITHUB_MIRROR_PAT` in `.env.tools`)) are imperative and stay out of the tree. In `factory`: `factory-db-creds` (keys `username`/`password`, the CNPG `gateway` role), `factory-reader-creds` (keys `username`/`password`, the read-only role `factory_reader` the factory's gate reads the database as, value `SF_PG_FACTORY_READER_PASSWORD` in the seed env), a copy of `litellm-master-key` (key `masterkey`), and the `forgejo-registry` pull secret (username `factory-registry-read`, the `read:package` token of `forgejo-registry-read`, which reads `sf`'s packages only and can push nothing; `scripts/seed-secrets.sh` writes it in its Forgejo pass and again whenever it differs from `forgejo-registry-read`; factoryd copies it into every CI and agent namespace. factoryd gives each job of CI the logins of its one run (see The logins of CI's jobs), and OpenBao signs what the jobs push, see Image signing), `forgejo-registry-read` (key `token`: the `read:package` token of user `factory-registry-read` the roller reads main CI's images with; minted by `scripts/seed-secrets.sh`, see Rebuild step 8), `factoryd-intake` (key `token`, the bearer token for factoryd's task intake; no stored value, a re-seed generates a fresh one with `openssl rand -hex 32`), `factoryd-webhook` (key `secret`, task 42: the HMAC-SHA256 secret shared with Forgejo's webhook config for `POST /webhooks/forgejo`; value `FORGEJO_WEBHOOK_SECRET` in the seed env, because the webhook itself lives in Forgejo's database and comes back with the restore; a fresh value must be set on the webhook too), and `forgejo-ci-registrar` (key `token`, tasks 41 and 46: a `write:repository` token of the dedicated Forgejo user `factory-ci` scoped to the code repository; Forgejo's repository runner API demands the repository owner, so `factory-ci` is a member of org `sf`'s Owners team, and `main`'s push and merge whitelist, which applies to admins, excludes it, so the token can neither push nor merge `main`; factoryd's CI spawner uses it to stand up the ephemeral `pr-untrusted` runner pods and its intake uses it to read the code repository's collaborators and assignee list; no stored value: the user comes back with the database restore, mint a fresh token on re-seed, never mount it into a runner pod itself), `forgejo-ci-org-read` (key `token`: a second `factory-ci` token with the single scope `read:organization` and no repository, because Forgejo refuses that scope on a repository-limited token; factoryd's trust gate reads org `sf`'s teams, their repositories and their members with it; no stored value: mint a fresh token on re-seed), `gateway-tool-keys` (task 52: keys `FIRECRAWL_KEY`, `REPLICATE_KEY`, `FAL_AI_KEY`, the MCP tools' provider keys, and `TYPESAFE_AI_KEY`, the label model's (Jev, TypeSafe AI's), mounted by the gateway only, which cannot start without any of them; created from `.env.tools` without printing it: `set -a; . .env.tools; set +a; kubectl -n factory create secret generic gateway-tool-keys --from-literal=FIRECRAWL_KEY="$FIRECRAWL_KEY" --from-literal=REPLICATE_KEY="$REPLICATE_KEY" --from-literal=FAL_AI_KEY="$FAL_AI_KEY" --from-literal=TYPESAFE_AI_KEY="$TYPESAFE_AI_KEY"`; a key added to the secret that exists: `kubectl -n factory patch secret gateway-tool-keys --type merge -p "{\"stringData\":{\"TYPESAFE_AI_KEY\":\"$TYPESAFE_AI_KEY\"}}"`), `gateway-factoryd` (task 52: key `token`, the bearer the gateway presents on factoryd's `POST /internal/escalations`; both deployments mount it; no stored value, a re-seed generates a fresh one with `openssl rand -hex 32`), and `hetzner-agent` (task 53: key `token`, the API token of the Hetzner project `agent` that holds only agent-commissioned servers, firewalls and volumes; mounted by the gateway only, never by factoryd; value `HETZNER_AGENT_KEY` in `.env.tools`: `set -a; . .env.tools; set +a; kubectl -n factory create secret generic hetzner-agent --from-literal=token="$HETZNER_AGENT_KEY"`), and `hetzner-ci` (task 49: key `token`, the API token of the Hetzner project `ci` that holds only the throwaway PR build VMs and their firewalls; mounted by factoryd only, whose collector deletes anything in that project it does not know; value `HETZNER_CI_KEY` in `.env.tools`: `set -a; . .env.tools; set +a; kubectl -n factory create secret generic hetzner-ci --from-literal=token="$HETZNER_CI_KEY"`), and `console-oauth` (keys `client_id`, `client_secret`, `session_key`, the console's Forgejo OAuth2 app `factory-console`; not seeded: CronJob `console-oauth` in `forgejo` makes it, see Rebuild step 8), and `factoryd-messengers` (roadmap 145: keys `telegram_bot_key`, `discord_client_id`, `discord_client_secret`, `discord_bot_token`, `discord_guild_id`, the notification messengers, each mounted by factoryd as an optional env so an empty key seats no messenger; `scripts/seed-secrets.sh` writes it from `.env.tools` when any of `TELEGRAM_BOT_KEY`, `DISCORD_CLIENT_ID`, `DISCORD_CLIENT_SECRET`, `DISCORD_BOT_TOKEN`, `DISCORD_GUILD_ID` is set, else skips it and notifications stay off) — pods cannot read secrets across namespaces, so the master key exists in `platform` and `factory` and rotation must replace both. `gate-keys` in `factory-agents-gate-factory` (the factory's own gate, the code repository's `k8s/gate-factory.yaml`: keys `sf_ai-software-factory-code`, `sf_ai-software-factory-infra` and `sf_ai-software-factory`, the private halves of the read-only deploy keys `factory-read-gate` of `sf`'s three repositories, `known_hosts` of Forgejo's SSH, and `pg`, the `factory_reader` password (a copy of `factory-reader-creds`, which the gate's pgbouncer logs in with); `scripts/seed-secrets.sh` makes them once Flux applied the namespace, and the gate's pod pulls its image with that namespace's `forgejo-registry`, which the script writes beside them. Key `signoz` is the gate's SigNoz key, the key of the service account `factory-gate` (role `signoz-viewer`), which the gate's proxy adds to every request it passes: the `signoz-objects` job makes the account and writes the key into the Secret once the Secret is there, and shows it nowhere else, since SigNoz shows a key once, at its creation. To replace it, delete the Secret's key; the job deletes the account's other keys and makes a new one.) `flux-system` and `forgejo-pat` in `flux-system` (keys `username`, `password`: `read:repository` tokens of `factory-config`, the first limited to this repository, the second to the code repository; `scripts/flux-logins` mints them) are the logins of the GitRepositories `flux-system` and `factory-code`. Neither is a site admin's or can write. `forgejo-commit-status` in `flux-system` (key `token`: a `write:repository` token of `factory-chat`, limited to this repository; `scripts/flux-logins`, which `scripts/seed-secrets.sh` runs, mints it, see Rebuild step 8. Forgejo takes a commit status from a writer of the repository alone, and `factory-chat` is a writer on none of `main`'s whitelists, so a reader of the Secret can bring nothing onto `main`) is the login Flux posts its commit statuses with (`clusters/sf/notifications.yaml`). The `gateway` role itself and the read-only `factory_reader` role were created imperatively on `sf-cluster` (`CREATE ROLE <name> LOGIN PASSWORD ...`, values `SF_PG_GATEWAY_PASSWORD` and `SF_PG_FACTORY_READER_PASSWORD` in the seed env); CNPG's Database CR cannot create its owner role. `factory_reader` must exist before a factoryd or gateway that carries its grant migration (the code repository's `*_factory_reader.sql`) first boots, since a migration applies once, and only when the role is there. The S3
  keys exist in four secrets — `cnpg-s3-creds` in `platform` for CNPG
  backups, `signoz-s3` in `platform` for SigNoz's cold storage,
  `hetzner-s3-creds` in `forgejo` for the nightly dump, `factory-s3-creds`
  in `factory` for the artifact store — and rotation must replace all
  four; ClickHouse reads `signoz-s3` at start, so delete pod
  `chi-signoz-clickhouse-cluster-0-0-0` after rotating it. Rotating `litellm-master-key` or
  `litellm-qwen` also requires `kubectl -n platform rollout restart
  deployment/litellm`, because no reloader watches those secrets.

## Configuration

`factory/` is factoryd's configuration, read straight from
this repository's `main`; no ConfigMap, no custom resource. Git is the
editing surface, the console shows it read-only.

- `policy.yaml`: per-task default and maximum budget and the per-day cap
  over all tasks (UTC day); `limits` (`sessions`, the round cap;
  `agent_time`, the agent's working time across a task's sessions;
  `supervisor_timeout` per supervisor or
  review call, at most 15m; `stronger_after`, the returns from one stage
  that keep the model; `steps`, the model turns per agent session, 200
  when absent; `nudge_after` and `nudges`, the loop nudge: that many
  identical tool calls in a row get the running session a message to
  change approach, that many times per repetition, 3 and 1 when absent;
  `same_call`, the identical tool calls per session that trip the
  same_call detector once the nudges are spent, above `nudge_after`, 4
  when absent); the capability classes (the model aliases and
  tools a task class may use: a paid tool with per-task `max_requests`
  and `max_eur`, a free one, `escalate` and the commissioning
  tools, as `{}`; a tool no class of the task lists is refused);
  `prices`, the tool prices no provider API reports (Firecrawl's
  EUR per credit, Replicate's EUR per second by hardware SKU and the SKU
  of each usable model, fal's megapixel bound), each with its source
  URL; `risk`, the rules that classify an agent pull request by its
  changed paths (ordered globs to a class, most severe class wins;
  `forbidden` fails the task, `requires_approval` waits for a human
  before `factory-merge` merges; `migration: true` flags schema
  migrations for the human's review), and `risk.objects`, the lists that
  sort a change of this repository by the cluster's objects that it changes
  (path rules, base layer, harmless fields, a human's objects); `envelope_default`, the resource
  envelope of a project whose file sets none; `project_default`, the
  quota and standing block of one that sets none (both are also caps:
  stricter wins, a project file may only tighten them, and a looser
  value or an unlisted server type rejects the commit); and
  `approvers`, the Forgejo users who may authorize spend in
  the console; a merge approver must also be on main's approvals
  whitelist; `link_hosts`, the hosts (with their subdomains) links in
  agent-written text factoryd posts on Forgejo may point at besides the
  Forgejo host and the project's own hosts, any other link defanged. A Replicate model runs only once it is listed under
  `prices.replicate.models`.
- `commands.yaml` (optional): the chat's commands (roadmap 239), each a
  `name` the human types after a slash, the `words` the palette shows
  and the `message` the chat sends for it. A name is a lowercase letter,
  then lowercase letters, digits and dashes, at most 24, and never
  `compact` or `new`, the chat's own commands.
- `processes/<name>.yaml`: the processes a project's cards pass
  (roadmap 225), four blocks each: `tracks` (`direct`
  and an optional `plan`, each naming a class of `policy.yaml`; the plan
  track carries the plan's bounds; whoever files a card sets its track),
  `dependencies` (only with a plan track),
  `stages` (the stages a task's work passes, in order, each with
  `on_findings: agent | human | fail`, `enabled` and an optional `when:
  outsider`) and `merge: {queue: none | project}`.
  `maintenance` is the factory's flow for existing code, `spec` builds
  from a spec. A class's `session` (`code`, `report`, `plan`) chooses the
  program its tasks run. `factoryd config explain <process> <card kind>`
  prints the path of a card kind through a process.
- `projects/<name>.yaml`: one file per project, the only place its
  settings live: repository, merge rule,
  `objects: factory | seed` (who makes the repository objects:
  factoryd's registration, or this repository and the seed; of a seed
  project factoryd keeps the labels and, for agents coder, the bot's fork,
  and only reports its webhook and namespace labels), `agents: coder | none` (`none`: every
  issue and alert goes to the human lane, `POST /tasks` answers 422),
  `process` (for agents coder, the name of a file under `processes/`),
  `template` (a factory project's, the name of a directory under
  `templates/`: registration seeds the empty repository's `main` with it),
  notify, namespaces, environments, quota, secrets, `envelope` (the task
  block) and `standing`. `messengers: false` (roadmap 145) keeps the
  project's notifications off Telegram and Discord. `accepted_vulnerabilities`
  lists the known vulnerabilities a human accepted, each with `id`, `reason`,
  `accepted` (the day of the decision) and `until` (the day it ends, at most
  one year later): until then the daily scan names it apart from its open
  findings and keeps no card open for it. A seed project names the seeded secrets
  factoryd reaches it with in `tokens` (`read`; `actions`, with which the
  chain poller reads its push runs and runs a red one again, and for agents
  coder its CI; `merge`, which merges; values `forgejo-ci-registrar`,
  `forgejo-merge`, `forgejo-config`, never `forgejo-projects`; `actions`
  takes `forgejo-chat` too and never `forgejo-config`, which only reads,
  since Forgejo runs a job again for a writer alone; `gate`, only
  `forgejo-gate`, the merge gate's approval, also of the factory's own pull
  requests and of a human's change from the console; `chat`, only `forgejo-chat`,
  the project agent's own identity in a turn no human started); a
  factory project's are registration's. The code repository's file lists the namespace
  `factory`, factoryd's own: that makes it the factory's own project
  (its rolls, its CI runs, the console's login). A new factory project:
  add its file (the console's new-project button files it as a pull
  request); once it is on `main`, factoryd's reconcile registers it with
  the Forgejo site admin factory-admin's login from OpenBao
  (`factory/forgejo-admin`); `factoryd register-project --name <name> --rotate` mints
  its tokens again. The console shows every project and envelope
  read-only with a link here. The load test's project is
  `projects/loadtest.yaml`, a standing factory project (`loadtest/loadtest`,
  seeded from `ts-go`) whose `model_alias_target: scripted` maps every
  model call of its cards to LiteLLM's `scripted` deployment, the fake
  provider (The load test's model, below): the gateway holds each call at
  the real alias's price and books LiteLLM's cost of the scripted
  deployment, a trillionth of a euro a token, so a run costs no model
  money.
- `templates/<name>/`: the files registration commits as a new factory
  project's first commit on `main` (stage11-design.md section 6), rendered
  with Go's `text/template` between `[[` and `]]` (so `${{ }}` of Actions
  passes through; a file never writes `[[` or `]]` otherwise) with the
  project's `.Name`, `.Repository`, `.Image` and `.Namespaces` (namespace
  by environment path). Every template carries `.forgejo/workflows/pr.yml`,
  `.forgejo/workflows/ci.yml`, `.forgejo/roll.sh` and
  `deploy/base/kustomization.yaml`; the check renders each file with sample
  data. `ts-go` is a TypeScript single-page frontend and a Go API in one
  image: a minimal app that passes `bash check` (the repository's one
  check, which CI and the agents run), builds its image and deploys to
  staging as seeded. A main run judges a roll with the template's `watch.sh`:
  the script watches the environment's alerts and whether its pods are ready,
  and then says whether the roll holds. When the project file registers
  `deploy/prod` too, a main run waits 15 minutes on staging and judges
  staging. Then it rolls prod, watches it for 10 minutes and judges it. The
  run takes its own roll back in each of these cases:
  - The environment does not run the image within 5 minutes (`ROLLOUT_SECONDS`
    in `ci.yml`, one bound for both environments).
  - The smoke test fails.
  - An alert began after the roll and before the run judged it.
  - The run ended before it had judged prod.

  Then it ends red. factoryd records a roll of prod that the run judged good on
  the branch `deploy`, and no re-run takes it back. The way out is a fix, or the job
  `staging` run again while main is still at the commit: a re-run of `smoke` or
  `revert` alone stays red. An alert in staging from before the roll keeps prod as
  it is and takes nothing back. A push to main does not cancel the run before it, so
  each run judges its own roll.
  `scripts/project-ci-test/test.py` runs these jobs against a stand-in of
  factoryd, in `bash check static` and, when the template changed, in
  `bash check changed`. It also fails when a build of the template gives the build
  machine a login, or when Forgejo's pod keeps its signing secret at a start.
  When a change of the template needs new code, the code goes live first. The template with `deploy/prod` needs the factoryd that
  leaves this directory out of a project without prod, and that starts a red
  run again from the job `staging`. The `AGENTS.md` of `ts-go` holds the
  conventions no check enforces, and `bash check --help` prints the check's
  usage.
- `schema/`: the JSON Schemas `factoryd schema --out factory/schema
  --commit <sha>` generates from factoryd's Go types, and `commit`, the
  code commit they come from, which factoryd orders the copies by
  against its own build. Each YAML file's first line
  references its schema (`# yaml-language-server:
  $schema=schema/policy.schema.json`, `../schema/project.schema.json`
  under `projects/`, `../schema/process.schema.json` under `processes/`), so an editor with the YAML language server
  completes keys, lists every enumerated value and marks mistakes.

To change it: edit, run `factoryd config check factory` (the image's
binary, or `go run ./cmd/factoryd config check <path>` in the code
repository), commit, push to main. factoryd polls the head of `main`
every 30 s with the read-only `forgejo-config` token, and records a
valid tree as an immutable `policy_versions` row keyed by the commit;
the gateway enforces the new version from Postgres within 30 s more and
names it in every audit row. A task pins the version its workflow
started under: its session cap, agent time and stronger rung, and in
every session, gate-supervisor call and model review the agent time,
`steps`, the loop nudge, `supervisor_timeout` and the `no_write` detector
come from that version, and so do the activity bounds of those three.
Everything else is read from the version in force when used: the risk
rules, the factoryd model aliases, what the gateway enforces (classes,
tool caps, prices, the day cap), the budget at intake, the approvers,
the other activities' bounds and the envelope defaults. An
invalid commit (unknown key, second YAML
document, a value outside its enumeration, a missing required key, a
missing schema header, an unknown file, a `coder` class that leaves out
a model of factoryd's ladder `MODEL`, `STRONGER_MODEL`) is logged
(`CONFIG REJECTED`), the previous version stays in force, and factoryd
files one issue here per refused commit (a human-lane task, source
`config`) with an alerts row of kind `config_rejected`; the next valid
commit comments on it, closes it, ends the task and judges the alert
real. Ten failed reads in a row (a revoked `forgejo-config` token,
Forgejo unreachable; about five minutes) raise one `config_rejected`
alert of source `read`, without an issue. The workflow
`.forgejo/workflows/config-check.yml` runs the same check on every push
to main and is red for such a commit; it also fails when `schema/`
differs from what the live factoryd generates. factoryd makes a pod for this
job (label `main-config-check`) and deletes it after. The pod holds no login:
it reads the store with the token that Forgejo makes for each job, and an init
container gives it the program of the live factoryd. The runner image holds the
other tools: kubectl, helm and Python with PyYAML. Flux applies a push to main
before that verdict, so the workflow's check is one script,
`scripts/config-check`, and `.githooks/pre-push` runs it on the pushed
commit first (`git config core.hooksPath .githooks`; it runs the image of the
live factoryd, so it needs kubectl, docker and a login at the forge's registry,
see `scripts/config-check-docker`). It builds the cluster's objects, and refuses a
manifest under `k8s/` that no build reads. The hook
leaves out what reads the store: the charts, and whether the store holds
what the lists name. After it the hook runs `bash check static`, the checks
of the shell scripts, the Python scripts, the YAML files, the Dockerfiles,
the manifests and the Terraform files: it needs `shellcheck`, `hadolint`,
`ruff`, `pyright`, `tofu`, `kubectl` and Go on the PATH. It also renders the
trial cluster (`clusters/trial`) and refuses a rendering that names the live
factory's storage or mirror, by the pattern in `bases/local/live-names`.

A merge in Forgejo passes no hook. So `.forgejo/workflows/pr.yml` runs the same two
checks on the head of each pull request and posts them as the status
`pr / checks (pull_request)`. It runs the pull request's own workflow and scripts, so it
catches mistakes, and a green status proves nothing about a change whose author you do
not trust. Its pod is an ordinary CI pod
with no login, sized by `ci` in `factory/projects/ai-software-factory-infra.yaml`. An
init container gives it the program of the live factoryd, and `scripts/check-tools`
fetches the programs that the runner image lacks. A part is one piece of the cluster
that the factory moves to a new version by a card, such as Forgejo or the database.
When the new version fails, the factory opens a pull request that brings the old
version back, on a branch `factory/part-return-…`. That pull request skips
`bash check static`, which needs the module proxy, the store and npm. factoryd waits
for this status before it merges its schema copies and the moves of the cluster's parts.
It merges the pins of project images on its own check of the configuration, and so do the
console's changes of a project file. Forgejo does not require the status on `main`:
a required status would refuse those changes of the console, which merge at once. So
Forgejo also lets a merge by hand pass before the status is there: wait for the status
before you merge.

`day_eur: 0` stops all spend.
Every activation is an append-only `policy_activations` row, so the
history of what was in force when stays in Postgres. `GET /policy` on
factoryd and the console's Policy page show the version in force.

## Accounts

No tool of the factory logs in as a human, so sebastian may switch TOTP on
at any time: Forgejo then refuses his password's basic auth on the API and
on git over https without the `X-Forgejo-OTP` header, and nothing else
notices.

- `sebastian`: the human, a site admin, password `FORGEJO_ADMIN_PASSWORD`
  in `.env.seed`, used by no tool. `scripts/seed-secrets.sh` creates the
  account only when it is missing and never touches it otherwise; a reset
  of his password is factory-admin's `PATCH /api/v1/admin/users/sebastian`
  by hand.
- `factory-admin`: the machine admin, a site admin the chart makes at
  Forgejo's start from `forgejo-admin-secret` (password
  `FORGEJO_FACTORY_ADMIN_PASSWORD`, synced at every start). The seed
  scripts, the CronJobs `console-oauth` and `push-mirrors`, and factoryd's
  registration (OpenBao `factory/forgejo-admin`) log in as it; it owns the
  console's OAuth app `factory-console` and Flux's token. No CI job holds
  a token of it. The hand-made tokens of the Rebuild (`forgejo-ci-registrar`, `forgejo-ci-org-read`,
  `forgejo-projects` in step 8) are minted with its basic auth
  (`FORGEJO_FACTORY_ADMIN_PASSWORD`) and `?sudo=`.
- `controller`: the controller's own account, password
  `FORGEJO_CONTROLLER_PASSWORD`, no admin: a write collaborator on `sf`'s
  three repositories (`scripts/seed-secrets.sh`), with no token in the
  cluster, on the push and approvals
  whitelists of code and infra `main`, on infra `main`'s merge whitelist
  and a policy approver, so factoryd's reconcile
  makes it a writer and approver on every factory project. The
  controller's scripts, console login and git pushes use it.
- The bots (`factory-agent`, `factory-merge`, `factory-gate`,
  `factory-chat`, `factory-ci`, `factory-projects`, `factory-config`,
  `factory-registry-read`, `ci-<project>`) have random passwords nobody
  keeps and tokens minted with `?sudo=`.
- The run accounts (`run-<time>-<8 hex digits>`): factoryd makes one for each
  run that writes to the store, and deletes it when the run ends ("The logins
  of CI's jobs").

`scripts/seed-secrets.sh` appends `FORGEJO_FACTORY_ADMIN_PASSWORD` and
`FORGEJO_CONTROLLER_PASSWORD` to `.env.seed` when they are missing (32
random hex characters, never printed).

### The logins of CI's jobs

No workflow of `sf`'s repositories or of the project template names a secret, and
`sf`'s repositories hold none. factoryd makes a pod for each job. A job that needs a login gets it from
factoryd for its one run, and factoryd ends it when the pod ends. The store is
the registry of images and packages in Forgejo. For each run that writes to it,
factoryd makes a Forgejo account of its own, the run account, and puts it into
one team, which may only write the packages of one organisation:

| login | account | rights of the account | who holds it |
|---|---|---|---|
| a token of the store, `write:package` | a run account in the team `factory-package-push` of `sf` | writes the packages of `sf` | the pods of the code repository's jobs `images` and `project-image` |
| a token of OpenBao | made by the role `main-images` or `project-images` | signatures with one key ("Image signing") | the same two pods, each its own |
| a token of the store, `write:package` | a run account in the team `ci` of the project's organisation | writes the packages of that project | the pod of the project's job `image` |
| a token of factoryd | none. It lies only in the pod's own Secret | asks factoryd to roll or revert the project's own environments, and reads its alerts and its hold | the pods of the project's jobs `staging`, `promote` and `revert`, each its own |
| the lines of staging's secrets | none | the project's own values, for its smoke test | the pod of the project's job `smoke` |
| a token of the store, `write:package` | a run account in the team `upstream-copy` of `upstream` | writes the packages of `upstream` | factoryd's copy pod and its database pod, which stores the list of known vulnerabilities. No workflow starts them |

A project's row goes only to a job of its `ci.yml` in a run that a push to its
`main` started. Every other job holds only the token that Forgejo makes for each job and ends
with it. factoryd puts the files of this repository that the job `check` of the
code repository reads into its pod.

factoryd makes the teams at the first run that needs them. `scripts/seed-secrets.sh`
makes no account and no team for these logins. It removes what CI held before:
the accounts `factory-package-push` and `factory-upstream-copy`, the write tokens
of `ci-<project>`, the other standing tokens, the Actions secrets and the cosign
key pairs in OpenBao. A restored database or snapshot can bring them back. The
script stops at an account of these two names that is an admin, has another email
or sits in another team, and a human looks at it.

The pod of the job pushes the image. A build machine of `sf`'s repositories gets
no login of the store. A build machine of a project can still get the token that
Forgejo makes for the job, until the project's card "Template update" has merged.

No runner stands ready. factoryd registers one for each job, in the job's
repository, and Forgejo removes it after that job. The seed deletes every other
runner and ends every registration token, since a foreign runner could take a job
of `main` and report it green. An owner of an organisation or a repository can
still ask Forgejo for a new registration token, with a token that only reads:
`forgejo-ci-org-read` is one. So factoryd raises an alert for each runner that it
did not register.

factoryd reads the jobs of a repository with a token named `ci-read
<repository>`, which reads that repository alone. It registers a runner with a
token named `ci-write <repository>`, which it makes for that call and revokes
after it. They belong to `factory-ci` for `sf` and to `factory-projects` for a
project. factoryd keeps them in memory and revokes them when it stops.

A login of the store ends when factoryd deletes the run's account. The store
swaps a token for a bearer, a signed ticket, and a bearer outlives its token. But
the store looks up the account at every request, so without the account it
refuses the bearer too. A restored database can bring an account back or give its
number to another one. So Forgejo makes a new signing secret at each new start of its
pod (`initPreScript` in `k8s/platform/forgejo/helmrelease.yaml`) and refuses every
bearer from before. A push with such a bearer fails: run its job again.

Until its run ends, a login of `upstream` can also replace a Helm chart
archive in the store. A HelmRelease names such a chart by its version alone, so
a replaced archive reaches the cluster at the next fetch of the chart. The
charts of SigNoz, Temporal and `k8s-infra` come this way. A manifest names an
image by its digest, so a replaced image does not reach it.

## The merge bot

An approved agent pull request is merged by factoryd's `Merge` activity as
the dedicated Forgejo user `factory-merge`, never by the agent's bot. At
full auto, when the merge gate decides that an agent pull request merges
without a human, the approval comes from a second bot, `factory-gate`,
and the merge still comes from `factory-merge`.
Forgejo enforces the approval: `main` of `sf/ai-software-factory-code`
carries exactly this protection (branch protection `main`, set through
`PATCH /repos/sf/ai-software-factory-code/branch_protections/main`):

| field | value |
|---|---|
| `enable_push`, `enable_push_whitelist` | true |
| `push_whitelist_usernames` | `[sebastian, controller]` |
| `enable_merge_whitelist` | true |
| `merge_whitelist_usernames` | `[sebastian, factory-merge]` |
| `enable_approvals_whitelist` | true |
| `approvals_whitelist_username` | `[sebastian, controller, factory-gate]` |
| `required_approvals` | 1 |
| `apply_to_admins` | true |
| `block_on_rejected_reviews` | true |
| `dismiss_stale_approvals`, `ignore_stale_approvals` | true |
| `push_whitelist_deploy_keys` | false |
| `protected_file_patterns`, `unprotected_file_patterns` | empty |
| `enable_status_check` | false |

`factory-merge` (created with the admin API, `POST /admin/users`, a random
password nobody keeps) is a `write` collaborator on the code and the infra
repository and on the projects' own; its token for the two, named
`factory-merge-<time>`, is `write:repository` scoped to them only (minted with
admin basic auth and `?sudo=factory-merge`) and lives in secret
`factory/forgejo-merge`, key `token`. Its merge is refused (405) until
an APPROVED review of sebastian, the controller or `factory-gate` is on
the head. The console submits a human's approval through the approver's
own OAuth token. A new push dismisses the approval, and an approval of an
older head that arrives after the push counts for nothing. Its push
to `main` is refused (git: "Not allowed to push to protected branch main";
contents API: 403).

`factory-gate` is the approver bot, made the same way: a
`write` collaborator on the same repositories, on the
approvals whitelist and not on the merge or push whitelists. Its
token for the code and the infra repository, named `factory-gate-<time>`, is
`write:repository` scoped to them only and lives in secret
`factory/forgejo-gate`, key `token`. It may approve a pull request, never merge one. A leaked gate token can
approve but not merge, and a leaked merge token can merge only what an
approver approved.

`factory-chat` is the project agent's own user: every Forgejo call of a
turn no human started (a wake) goes out as it, so the agent's bounded
funding and its answers work while no human is logged in. It is made the
same way, a `write` collaborator on the code and the infra repository
(the infra project has a chat too) and on none of `main`'s whitelists. Its
one token, named `factory-chat-<time>`, is `write:repository` and `write:issue`
scoped to those two repositories (Forgejo puts issues and comments under
the issue scope) and lives in secret `factory/forgejo-chat`, key `token`.
factoryd's trust gate hears its comments as a writer's, as a human's: an
answer to an escalation, a steering comment. A leaked chat token can
comment on, close and file issues on the two repositories. It can push any
branch but `main` carrying a workflow, and it can post commit statuses that
the checks trust. `factory-merge`, `factory-gate` and every human writer hold
the same two powers. Such a workflow finds no secret: the two repositories
hold no Actions secret, its job runs in a pod with no login, and factoryd
gives a login only to a job that a push to `main` started. The chat's token
can never push to `main` or merge, and no Forgejo
review of its counts: an approval the project agent decides goes through
factoryd, and the merge gate's review carries it on the merge rule `auto`
only.

`main` of `sf/ai-software-factory-infra` carries the same protection, and
`controller` is on its merge whitelist too. `factory-agent`, the account that
pushes agents' work, merges on neither `main`. The factory's own pull requests
there are schema copies, image pins, and the moves of the cluster's parts with
their returns: `factory-gate` approves each at the head that factoryd checked,
and `factory-merge` merges it. Forgejo takes no approval of an own pull request.
So `factory-gate` also approves a change that a human makes with a button of the
console, such as a new project or the autonomy level, at the commit that the
console checked and made, and the human merges it. Any other pull request of a
human needs the approval of another account. A push to `main` by sebastian or
the controller needs none.

`scripts/setup-factory-merge.sh` does all of this idempotently as
factory-admin: it first requires `controller` to be a writer on both
repositories (Forgejo silently drops a user without write from a
whitelist; `scripts/seed-secrets.sh` makes it one) and changes nothing
otherwise. Then, for each of the three bots, it makes the user and its
collaborations when they are missing, and keeps the token in the secret
while that token reads `main` of each of the bot's repositories and
carries exactly the bot's scopes; otherwise it writes a new one into the
secret. No token and no
password goes on a command line: curl and kubectl read them from a pipe.
It PATCHes the protection of each `main` when a field differs. A run that
finds everything in place prints `no change` on every line. It prints both
protections and fails when a field read back differs. factoryd reads the bots'
tokens at boot and does not start without them: run the script before a
factoryd that reads a new bot's token rolls. When a bot has older tokens, the
script restarts factoryd and revokes them only after every old pod of factoryd
is gone, since such a pod finishes its work first. So factoryd merges all the
time. Run the script while no roll is open and no part moves: the restart can
count as a fault of either. A run that broke off, at any line, is run again. To
replace a token, delete its secret and run the script. On a
rebuild the users, their collaborations and the protections come back
with Forgejo's database; run the script anyway, since the new cluster has
none of the secrets.

## Build cache

`k8s/platform/build-cache/` is the pull-request image builds' layer cache
a `registry:3` Deployment and Service `build-cache:5000` in
namespace `forgejo`, plain HTTP, on a 20Gi `local-path` volume. Main CI
(its job `images`) exports each image's BuildKit cache to
`cache/<image>:main` (`factory-gateway`, `opencode-worker`, `ci-runner`);
an untrusted PR runner pod copies it into a local OCI layout and streams
it to its build VM, which never reaches the cache itself. No credential
exists: the CiliumNetworkPolicy `build-cache-ingress` lets
pods in namespaces labelled
`factory.ai/ci=true` (factoryd's CI namespaces) only GET and HEAD, so a
write from a PR job answers 403. The pod of main's check of the code
repository, in a namespace that factoryd also labels
`factory.ai/ci-main=true`, writes `cache/go-build` and nothing else. The pod
of main's job `images`, in such a namespace too, writes every cache.
Nothing else connects, and the registry itself has no egress. The API's
DELETE is off.

Each main run moves the tags and orphans the old cache's blobs. On
2026-12-03 that was 24 GB in 17 hours beside 4.8 GB of live caches (five
caches, the sandbox images' included), and a daily collection let the
store reach 31 GB. The CronJob `build-cache-gc` restarts the registry
every 4 hours from 03:30 UTC; its initContainer runs `registry
garbage-collect --delete-untagged` on the idle volume (strategy Recreate)
and deletes them, so the store holds the live caches plus 4 hours of
churn. A build during the restart misses the cache and builds cold. The
collector deletes through the file system and needs no API DELETE. local-path does not enforce the 20Gi; the node's disk is
the hard limit.

The cache is disposable and nothing restores it: after a rebuild it is
empty, PR builds log "no cache" and build cold until the next main CI
run fills it. To empty it by hand, delete the PVC and the pod.

## The module proxy

`k8s/platform/athens/` is the factory's own Go module proxy: an Athens
Deployment and the Service `athens.platform.svc.cluster.local:3000` in
namespace `platform`, plain HTTP, in-cluster only. Every sandbox and CI
build fetches its modules through it (`GOPROXY` and `GOSUMDB` in the
image env point at its service), because `proxy.golang.org` redirects
module downloads to `storage.googleapis.com`, which serves any file, so
no sandbox egress list admits either host any more. Athens fetches from
`proxy.golang.org`, whose downloads redirect to `storage.googleapis.com`,
and the checksum database `sum.golang.org`, and fills its cache in bucket
`aisoftwarefactory-gomod` on the S3 endpoint (path-style, so every
request stays on the endpoint's own host); its CiliumNetworkPolicy admits
exactly those four hosts and the DNS to ask for them. Ingress admits
the pods of the `factory.ai/ci=true` namespaces
and the `opencode-worker` pods of the task namespaces, those labelled
`factory.ai/task`: the agents' sessions and reproductions. One replica
serves it, and the modules stay in the bucket: while a drain moves the
pod, a module download fails. An old and a new pod share the bucket during
a roll, and Athens's S3 single flight, a lock object per module version
written with `If-None-Match`, lets one of them fetch and save it.

The bucket has two bounds, since the object storage sets none by itself.
The CronJob `athens-bucket` sets the bucket's lifecycle rule on every
run: a cached object expires after 90 days, and Athens fetches it again
from upstream. The same run adds up the bucket and fails above 50 GiB,
and the alert "Job failed" files the card. A session cannot write to the
bucket. It can only make Athens fetch a public module, which the sandbox
checks against `go.sum` and the checksum database.

Athens holds its own S3 key. A Hetzner key reaches every bucket of its
project, so the key belongs to a second project that holds no bucket.
The bucket's policy, `k8s/platform/athens/bucket-policy.json`, set by
`scripts/seed-secrets.sh`, allows that key the objects, the listing and
the lifecycle rule, and denies every other key the objects and the
listing. The Hetzner Console therefore shows no object of this bucket.
The bucket's own project keeps the right to set the policy.

The cache is disposable and nothing restores it: an empty bucket serves
cold until a build fills it. The rebuild needs the bucket and secret
`athens-s3-creds` (step 4) and the store's copy of the Athens image
(step 6) before the Deployment rolls, and the proxy serving before the
first sandbox image is built: a build that needs a module and cannot
reach the proxy fails.

## The load test's model

The load test's model is the Service
`fake-provider.factory.svc.cluster.local:8080` in namespace `factory`, a
Deployment of the code repository's `cmd/fake-provider` (`sf/fake-provider`,
built by its main CI): a server without state that answers
OpenAI-compatible chat completions from its request alone, from canned
answers. Its manifest is the code repository's `k8s/fake-provider.yaml`,
which the Kustomization `factory` applies and the roller rolls like the
factory's other images. LiteLLM's `scripted` deployment points at it, and
`factory/projects/loadtest.yaml` maps every alias of that project's keys
to that deployment; no network policy stands between LiteLLM and it. With
the load test gone, delete the code repository's manifest, the LiteLLM
deployment and the project file.

## The store of outside images (roadmap 203)

Every image the factory uses and does not build is a line of the code
repository's `upstream-images.txt`, pinned by its linux/amd64 digest.
factoryd's copy pod copies each line of that repository's main, and of each of
its pull requests, that the store lacks into
Forgejo's registry, org `upstream` (`scripts/upstream-copy`,
with the account of its run), at
`git.aisoftwarefactory.world/upstream/<the image's registry and path>`,
and every manifest here names the copy by its digest: the HelmReleases'
image values and the raw manifests. Org
`upstream` is public (Sebastian, 2026-10-16): a build's `ADD` and `wget`
fetch the store's packages without a login, its copies hold only
digest-pinned public bytes, and every other org and repository stays
private. Every pod that runs a copy names the pull secret
`forgejo-registry` all the same, which `scripts/seed-secrets.sh`
writes into `factory`, `platform`, `forgejo`, `k8s-infra` and
`flux-system`. The charts come from the store as well, each at one
version: an OCI chart as a copy by its digest (an OCIRepository with
`forgejo-registry`), an HTTP chart repository's archive from the store's
Helm repository (`k8s/platform/charts.yaml`, login `forgejo-charts`).
A line marked `bootstrap` is pinned by its digest at its upstream:
Forgejo, its database (CNPG, the barman plugin, cert-manager for the
plugin's webhook certificate), local-path and Flux run before the store
can serve, and a rebuild installs Forgejo's and cert-manager's charts by
hand from their upstreams by the list's digests. The nodes pull those
through registry mirrors of the store (`talos/patches.yaml`: docker.io,
ghcr.io, quay.io, registry.k8s.io, code.forgejo.org, factory.talos.dev),
Talos's own images by tag, which the copy carries at the list's digest,
Cilium by the amd64 digests `scripts/cilium-install` installs it with: a pull the
store misses, or a store that is not up yet, falls back to the
upstream. `talos/registry-mirrors.sh <node>...` gives the nodes the
store's read login (RegistryAuthConfig, from
`factory/forgejo-registry-read`, never in a file here) and the mirrors,
without a reboot: after the seed's Forgejo pass, again when the seed
mints the token anew, and once on nodes generated before the mirrors.
`sh scripts/upstream-images-test/test.sh [list]` renders the platform
and every chart and checks each image and chart against the list (the
charts from their upstreams as the list pins them); without a list it
reads the store with `REGISTRY_USER` and `REGISTRY_PASSWORD` (any login of this Forgejo), checks
every reference is in it and renders the charts from it, as
`config-check` does on every push to main, with `scripts/helmrelease-check`
and `scripts/cronjob-check` (every CronJob sets
`ttlSecondsAfterFinished`, so its finished runs go by themselves).

Each reference here sits under a marker, a comment line directly above the
line that holds it: `# pin <name>` names the image or chart line of the
list by its reference without tag and digest, and the program that follows
the list rewrites the marked line (tag and digest, the digest alone, or a
chart's version, by the shape of the value). Where one name has several
lines the marker carries the whole tag with `*` for a run of digits, for
example `# pin docker.io/library/golang:*.*.*`. `# pin chart <name>`
marks a chart's `version` of the store's Helm repository, `# pin image-of
<archive>` the image the store made of a file, and `# pin file <package>`
a version, URL or sha256 of `upstream-files.txt` in an `images.yaml`; in
go.mod the marker reads `// pin file golang`, above the toolchain line. A
vendored manifest (the CNPG operator, the Barman plugin, local-path) is the
maker's file unedited under a name without a version, listed under
`# pin copy <package>`; its images are kustomize `images:` entries and every
other local change a kustomize patch, never an edit of the copy. Forgejo's
image is `image.fullOverride` for the same reason: one marked line holds
tag and digest, and `image.tag` stays only for the chart's version label.
No digest stands in prose: the runbook reads its digests from the files
that hold them.

A bump: the code repository's lists first (the bump's copy fills the
store before its checks run). The factory then copies both lists to the
root of this repository, and the routine `update` of this project moves the
references here each night, a card for each part. The parts are `parts:` in
`factory/projects/ai-software-factory-infra.yaml`:

- A part without further words: the factory moves it, judges the move on the
  running cluster and takes a failed one back.
- `data: patch`, `minor` or `major`: the smallest version step that can change
  what the part stores. The factory makes such a move only with
  `restore: proven`, after a restore of the part was proven on a trial.
- `by_hand: true`: a human moves the part by the runbook and moves its line of
  the list in the same change. The list holds such a line with the word
  `hold`, and the update's text names the newer version.
- A part of the base layer, which is what all else stands on (the nodes, the network,
  the disks, the database, Forgejo, Temporal, OpenBao, Flux and the images of their jobs):
  every version step waits for a fresh backup, under a pause of new sessions and checks.
  The code repository holds the list (`BaseParts` in `internal/upkeep/partmove.go`).
- `node_job: true`: the job `node-update` carries the move to the nodes, and
  the factory waits for its `done_<part>` or `failed_<part>`. These parts are
  `talos` and `kubernetes`, and Kubernetes waits while Talos is behind.

`factoryd follow .` prints what is behind, and `factoryd follow check .`
is the check of the markers that `config-check` runs.

The store's copies live where the other
packages do: their blobs in bucket `aisoftwarefactory-forgejo`, their
rows in Forgejo's database, so a rebuild that restores both keeps them
(the dump skips package data; the CNPG recovery brings the rows). A
rebuild without them starts from an empty store: copy into it from a
workstation before Flux's first platform sync (Rebuild step 6), since
the runner of each CI job runs from the store. The factory's own images
(org `sf`) are gone with it, and the same step builds them.

Each build of an image adds up to three tags to the store: the commit, and
one or two that start with `sha256-` and belong to the signature and the
build record. Without a rule nothing removes them: the two largest images
held 866 GiB after ten weeks. Forgejo has a clean-up rule for each
organisation and no API for it, so CronJob `package-cleanup` writes the
rules into Forgejo's database every day at 23:15 UTC. It asks the database
for the organisations, so the organisation of a new project gets its rule in
the next run. Forgejo removes the tags at midnight UTC and at each start.

| organisation | newest tags of each image that stay | a tag beyond them goes after | unless it was read within |
|---|---|---|---|
| `sf` and each project's | 750 | 7 days | 7 days |
| `upstream` | 50 | 30 days | 30 days |

The newest tags stay whatever their age. A pin is an image reference by
digest in a manifest. Forgejo cannot serve a digest after its last tag is
gone, and an image that does not change keeps its old pin while each build
adds newer tags. Two things keep a pinned image:

- **The factory's own images (`sf`):** the job writes the tags of every image
  that a Deployment of namespace `factory` pins, `factoryd`'s environment
  included, into the rule as tags that always stay. The rules are rows of the
  database, so a cluster built again from a restored database keeps these
  images from Forgejo's first start on.
- **Every other pin relies on the count.** A project's own pin is safe while
  fewer than 750 newer tags of its image exist. A pin in `upstream` is safe
  while fewer than 50 newer tags exist, which is 25 copied versions, since
  each copy has two tags.

The job fails and changes no rule in two cases: the base has no `factoryd`,
so the job does not know the pins, or the list of pinned tags is longer than
the 255 characters that the rule holds. The log names the second case.

After a start of the machine the job tries again until the database answers,
for 30 minutes at most. CronJob `forgejo-buckets` measures the store's bucket
at 04:15 UTC and fails once it holds more than 250 GiB. Either failure raises
the alert "Job failed". Merge a change that lowers this bound together with
the rule between 04:15 and 23:15 UTC. Then the job writes the rule and Forgejo
removes the tags before the next measurement. A later merge measures the
bucket before the first removal and raises a false alert.

## OpenBao opens itself

OpenBao seals itself at every start. Its unseal key is split into one part
per node, and more than half of the parts open it: two of three. Each part
lies on its node's disk in `/var/lib/openbao-unseal/part` (root, mode
0400), never in a machine configuration, a Secret or git. DaemonSet
`unseal` ([k8s/platform/openbao/unseal.yaml](k8s/platform/openbao/unseal.yaml))
sends its node's part whenever OpenBao is sealed. The seed file keeps all
parts, the root token and every older key as the break-glass copy. ConfigMap
`openbao-unseal/key-generation` holds a hash of the parts on the nodes, by
which the job `part-guard` sees that a snapshot fits them.
[scripts/openbao-parts](scripts/openbao-parts) does the rest:

- `split` makes a new key in one part per node, writes the parts into the
  seed file, puts them on the nodes and only then lets the change take
  effect. It takes a raft snapshot before and after. Run it again after any
  failure. A split to fewer parts needs `--fewer`: `split 1 --fewer` goes
  back to one key. When a node is missing, bring it back first: two nodes
  get two parts, and both must then be up.
- `place` puts the parts on the nodes again: after a node was replaced or
  its disk was wiped, or when a part is wrong.
- `wait` gives the nodes 5 minutes, then opens OpenBao from the seed file.
  The switch-on and the local base's start call it.

One node may be down. When the node with OpenBao's volume is lost, restore
the snapshot (Rebuild step 7). Rules:

- Do not split while a part of the cluster moves (`k8s/platform/part-guard`).
- Do not delete or reorder `OPENBAO_*` lines of the seed file while a snapshot or
  a saved state from their time exists: only they open it.
- A copy of a node's disk (`base save`, a switch-off snapshot) holds its
  part. Copies of two nodes' disks open OpenBao: guard them like the disks.
  The raft snapshot in the bucket holds no part.
- On the local base one machine holds all three disks and the seed file, so
  there the split protects nothing against that machine.

Port 8200 answers only the DaemonSet, factoryd, its removal Job, the
gateway, CronJob `openbao-config` and, for the two requests of a signature,
the pod of main's job `images`. A new client needs a line
in policy `openbao` of the same file.

## OpenBao SSH CA

Commissioned servers (task 53) trust one SSH CA in OpenBao, and the
factory gateway signs sandbox keys with it; factoryd reads the Forgejo site
admin's login there to register projects.
[k8s/platform/openbao/config.sh](k8s/platform/openbao/config.sh) sets it
up idempotently: the `ssh-client-signer` engine and its CA if missing,
role `factory-agent`, policy `factory-gateway-ssh`, the kv-v2 engine
`factory` if missing, policy `factoryd-forgejo-admin` (read of
`factory/data/forgejo-admin` only), `auth/kubernetes/config`, role
`factory-gateway` and role `factoryd` (ServiceAccounts `factoryd` and
`factoryd-remove`, the project removal's Job, in `factory`, audience `openbao`, policy `factoryd-forgejo-admin`, tokens of
1h), and what signs the factory's images ("Image signing" below). CronJob `openbao-config` in `platform` runs it
every 10 minutes and logs one line, `openbao-config: wrote <paths>` or
`openbao-config: no change`; a run while OpenBao is sealed fails and the
next one succeeds. It logs in as Kubernetes auth role `openbao-config`
(ServiceAccount `openbao-config` in `platform`, audience `openbao`), whose
policy reaches only the paths the script writes: reads of `sys/auth`,
`sys/mounts` and `ssh-client-signer/config/ca`, read and write on
`ssh-client-signer/roles/factory-agent`, and read and write on
`sys/policies/acl/factory-gateway-ssh`, `sys/policies/acl/factoryd-forgejo-admin`,
`auth/kubernetes/config`, `auth/kubernetes/role/factory-gateway`,
`auth/kubernetes/role/factoryd` and the objects of "Image signing", with
every parameter pinned by `allowed_parameters` to the value config.sh writes. Anything else answers
403: another policy text, another ServiceAccount, audience or policy on
the gateway role, another `kubernetes_host`, a new CA, its own role and
policy. Unpinned, the identity could rewrite either policy to
`path "*"` and bind either role to itself (checked on 2.6.3, 2026-09-30:
both answer 403). The root token
never enters the cluster:
[scripts/openbao-config-bootstrap.sh](scripts/openbao-config-bootstrap.sh)
runs config.sh in `openbao-0` with the root token and then writes role
and policy `openbao-config`, and role and policy `part-guard`, which may only
read a raft snapshot (`k8s/platform/part-guard`), the token passed over stdin and never
printed:

    set -a; . ~/repos/ai-software-factory/.env.seed; set +a
    BAO_TOKEN="$OPENBAO_ROOT_TOKEN" scripts/openbao-config-bootstrap.sh

Run it once on a new OpenBao (Rebuild step 7 has the fresh init); after
that the raft snapshot carries the role; run it again when its pinned
values change (the role `factoryd` of 2026-09-30 is one) or it gets a new role (`part-guard`). The CronJob's policy only reads `sys/mounts`, `sys/auth`,
`ssh-client-signer/config/ca` and the two keys under `transit/keys/`, so enabling
an engine or the auth method, and generating the CA or a key, is the
bootstrap's job.

The kv-v2 secret `factory/forgejo-admin` (`username`, `password`) is the
Forgejo site admin factory-admin's login, written by
`scripts/seed-secrets.sh` from `FORGEJO_FACTORY_ADMIN_PASSWORD` with the
root token over stdin, never printed, and left alone when it exists and
names factory-admin (delete it to replace it); one that names another user
(a snapshot from before factory-admin holds sebastian's) loses all its
versions and is written anew. factoryd reads it
at each registration into memory and never logs it; nothing else reads
it. config.sh generates a CA
only on OpenBao's exact "no default issuer currently configured" answer
and fails the run on any other read error: a second write to `config/ca`
makes a new CA the default and locks out every running agent server.

The engine at `ssh-client-signer` holds an ed25519 CA; its public key is
served unauthenticated at `/v1/ssh-client-signer/public_key`. Role
`factory-agent` signs user certificates, at most 30 minutes, extension
`permit-pty` only. A certificate opens one server: the
gateway signs for principal `resource-<row id>` of the task's own server,
and that server's cloud-init lists exactly that principal in
`AuthorizedPrincipalsFile` for root. OpenBao 2.6.3's `allowed_users`
takes no glob (`resource-*` refuses `resource-5`, with or without
`allowed_users_template`, verified 2026-09-28), so the role allows any
principal (`*`). The binding is the server's
`AuthorizedPrincipalsFile` plus the gateway signing only for the task's
own server. Checked live on 2.6.3 (2026-09-28) with the gateway's login:
a request that omits `valid_principals` is signed for `unassigned`
(`default_user`), and one that sends `valid_principals=""` is signed with
no principals ("Principals: (none)"; `allow_empty_principals` false does
not stop it). sshd refuses both: neither matches the server's principals
file. The gateway always sends the server's principal.
Kubernetes auth role `factory-gateway` admits the `factory-gateway`
ServiceAccount in `factory` only, with audience `openbao` (the gateway
mounts a projected token with that audience; OpenBao reviews it with its
own ServiceAccount, bound to `system:auth-delegator` by the chart), and
its policy `factory-gateway-ssh` may only sign with `factory-agent`:
reading the role, longer TTLs and CA changes answer 400 or 403. The
role must carry `audience=openbao` whenever a gateway with that token
runs: OpenBao refuses its login otherwise, and commissioning and signing
fail. A change of the audience goes into config.sh and into the pinned
values of the bootstrap's policy in the same infra commit as the roll
that changes the token; run the bootstrap once for the new policy, then
check with one signing. OpenBao
is reached over plain HTTP inside the cluster: Cilium's WireGuard
encrypts pod traffic between nodes.
All of it lives in the raft storage, so the snapshot carries it.

## Image signing

### The keys in OpenBao

Two keys of OpenBao's transit engine sign images, so no signature of one kind
can pass for the other:

| key | signs | in the code repository's job | verified by |
|---|---|---|---|
| `factory-images` | the factory's own images | `images` of `ci.yml` | factoryd's roller, before a roll |
| `project-images` | the projects' sandbox images, `sf/sandbox-<project>.<image>` | `project-image` of `project-image.yml` | factoryd's imager, before a pin and before each session's pod |

OpenBao made the keys and signs with them. It gives out only the public halves,
so nobody can carry a key away and sign later. `k8s/platform/openbao/config.sh`
sets up:

| object | what it is |
|---|---|
| `transit/keys/<key>` | the key, ECDSA on P-256, not exportable |
| policies `main-images-sign` and `project-images-sign` | the signature path of the one key, its public half, and the end of the token itself |
| token roles `main-images` and `project-images` | make tokens with that policy alone: 13 or 3 uses, at most 75 minutes, no renewal, and no parent whose end would end them |
| policy `factoryd-images` | makes tokens by the two roles, and reads the public halves |
| Kubernetes auth role `factoryd-images` | gives that policy to the ServiceAccount `factoryd` alone |

factoryd makes one such token for each run of the job, puts it into the job's
pod and ends it when the pod ends. The uses are what one run needs: cosign
reads the key and signs once for each image, six in `images` and one in
`project-image`, and factoryd ends the token. A job that needs a second try of a
signature fails, and its re-run gets a new token.

factoryd reads the public halves from OpenBao, so no file holds a copy. While
OpenBao is sealed, factoryd rolls no image and starts no session on a project
image that it did not verify within the last hour.

- **A rebuild with a snapshot** keeps the keys: the raft snapshot holds them.
- **A rebuild with a fresh OpenBao** gets new keys from the bootstrap. Nothing
  else has to change. Nothing verifies an image of the factory again after its
  roll, so the images that run stay. factoryd builds each project image again,
  since the new key did not sign the pinned one.
- **A new version of a key**: `bao write -f transit/keys/<key>/rotate`
  with the root token. The next run signs with it, and factoryd accepts every
  version that OpenBao lists. To refuse the old ones, set
  `min_decryption_version` in `transit/keys/<key>/config`.
- **A change of config.sh or of the pinned values** needs one run of the
  bootstrap ("OpenBao SSH CA" above) from the change's checkout. A change that
  only adds objects gets it before the merge, and no run of `openbao-config`
  fails. Any other change gets it right after the merge: until then each run
  fails with a 403.

### What OpenBao records

OpenBao writes one JSON line for each request and one for its answer to the
stdout of pod `openbao-0` (the `audit` stanza in
`k8s/platform/openbao/helmrelease.yaml`), also for a request that it refuses.
SigNoz keeps the lines for 30 days, as every log. The two lines of one
signature:

- `type` is `request` or `response`, with `time`, and `request.id` joins the two.
- `request.path` is `transit/sign/<key>/sha2-256`, and
  `request.remote_address` is the address of the pod that asked.
- `auth.policies` is `main-images-sign` or `project-images-sign`, and `auth.accessor` names the token. It
  stands as an HMAC, the same one in `response.auth.accessor` of the line in
  which factoryd made that token (`auth/token/create/<role>`).
- `request.data.input`, the digest to sign, and `response.data.signature` are
  HMACs too.

Tokens, secrets and every other string of a request's or an answer's body stand
as HMACs, with a salt that OpenBao keeps. Names of fields and policies, paths,
numbers and true or false stand in plain. So a line holds no secret. To find a
known value, ask OpenBao for its HMAC with the root token:
`bao write sys/audit-hash/stdout input=<value>`.

    kubectl -n platform logs openbao-0 | grep '"path":"transit/sign/factory-images/sha2-256"'

OpenBao answers no request that it cannot record, and this is its only audit
device. containerd reads the pod's stdout and goes on reading when the node's
disk is full: lines are lost then, and OpenBao answers on.

## Telemetry

SigNoz (`k8s/platform/signoz/`, chart 0.151.0) is the one telemetry
store. Two collectors of the `k8s-infra` chart (0.17.1, HelmRelease in
`k8s/platform/k8s-infra/`) feed its collector
`signoz-otel-collector.platform` on OTLP HTTP port 4319, theirs alone, from namespace
`k8s-infra` (Pod Security `privileged`: the agent mounts host paths,
which the cluster's baseline profile forbids elsewhere):

- `otel-agent`, a DaemonSet: host metrics (CPU, memory, load, disk I/O,
  read from `/proc`; the host's root filesystem is not mounted; the
  local-path user volume's fill, from statfs of the empty directory
  `/var/mnt/local-path-provisioner/.statfs` mounted read-only, so it sees
  no claim's data), kubelet stats (node, pod, container and volume, node
  network and filesystem included; a pod's labels `factory.ai/step` and
  `factory.ai/job` become the attributes `factory.step` and `factory.job`)
  and container log lines, read from `/var/log/pods` as uid 0
  without capabilities. It receives one stream: its node's kernel log,
  Talos's own lines included (the memory guard's `Sending SIGKILL to
  cgroup`, the kernel's `oom-kill:`). Talos's `KmsgLogConfig`
  (`talos/patches.yaml`) sends it as JSON lines to `127.0.0.1:5170`, the
  agent's hostPort, which Cilium serves on the loopback. The records carry
  resource `service.name` `talos-kmsg` and `k8s.node.name`, the line as
  body, `talos-time` as their time, and `facility`, `priority`, `seq`,
  `clock` and `talos-level` as attributes. No OTLP receiver, no other host
  port. Its ClusterRole reads pods, namespaces, nodes, volumes,
  ReplicaSets and Jobs, and the kubelet's `nodes/stats` and `nodes/pods`;
  no `nodes/proxy`, which would allow exec into any pod on the node.
  Log files it never opens:
  - the agent sandboxes `factory-agents-*` (CI included): an agent's
    transcript must not land in SigNoz;
  - SigNoz's own pods and `k8s-infra` itself: every insert would log
    lines that are inserted next.
- `otel-deployment`, one replica: cluster metrics from the Kubernetes API
  (node conditions, Job counts, container readiness, ..., but no pod
  phase and no container or pod status reason, which nobody read) and
  the Kubernetes
  events as logs (reason in attribute `k8s.event.reason`, namespace in
  `k8s.namespace.name`, the object in resource attributes
  `k8s.object.kind` and `k8s.object.name`, the message as body).

CiliumNetworkPolicies `otel-agent` and `otel-deployment` admit their
egress only to DNS, the API server, SigNoz's collector on 4319 and, for
the agent, its own node's kubelet (10250); `otel-deployment` admits no
ingress, `otel-agent` only its own node's host on 5170.

Every other sender (the projects' apps, factoryd, the gateway) sends OTLP
to the collector's 4317 or 4318, whose pipelines may not keep the
namespace the sender names: a project's rules and factoryd's alert
routing read `k8s.namespace.name`, so an app naming another namespace
would raise that project's alerts. These pipelines delete
`k8s.namespace.name` and `k8s_namespace_name` from the resource and from
every span, log record and data point, then `k8sattributes` sets
`k8s.namespace.name` from the pod the connection comes from (none for an
address no pod has); it keeps a value it finds, which is why the deletion
runs first. It waits for the pods and namespaces before the receivers
open (`wait_for_metadata`, 60 s), so a restarted collector takes nothing
it cannot name; a wait that times out leaves this build in its start with
its health check at 503 until the liveness probe restarts it. The running
collector's config, with what SigNoz's OpAMP has added, is
`/var/tmp/collector-config.yaml` in its container (`--copy-path`):
`kubectl -n platform exec deploy/signoz-otel-collector -- cat
/var/tmp/collector-config.yaml`. The pipelines of 4319 keep what the k8s-infra collectors
send, the namespace of what they measure. CiliumNetworkPolicy
`signoz-otel-collector` admits 4319 only from `k8s-infra`, the other
receivers' ports from the cluster, and the node.
`scripts/collector-namespace-test/test.sh` runs these pipelines, as the
HelmRelease writes them, in the pinned collector image against a stub
Kubernetes API: a pod's OTLP that names namespace `victim` arrives with
its own pod's namespace and no record naming one, an address no pod has
with none, and 4319 keeps what it is sent.

CronJob `signoz-objects` in `platform` (every 10 minutes, one log line
per object, `no change` once converged) writes into SigNoz what it keeps
on its volumes: factoryd's viewer account (secret `signoz-factoryd`,
role `signoz-viewer`; its login proves it, otherwise it is created or its
password reset), the webhook channel `factoryd` (POST to factoryd's
`/webhooks/signoz` with the basic auth of secret `signoz-webhook`, user
`signoz`), the dashboards in `signoz/dashboards/*.json` (by title),
the alert rules in `signoz/alerts/*.json` (by name; a file holds the rule
as SigNoz returns it, so an untouched rule compares equal), every
project's alert rules and the retention of traces, metrics and logs
through SigNoz's TTL settings API, and keeps the key the factory's gate
reads SigNoz with: the service account `factory-gate` (role
`signoz-viewer`), whose key it makes once and writes into Secret
`gate-keys` key `signoz` in `factory-agents-gate-factory` (the code
repository's `k8s/gate-factory.yaml`), once that namespace and Secret
are there. Edits made in the UI are overwritten on the next run.

The factory's own namespaces are projects' too:
`namespaces.yaml` labels `factory` for `ai-software-factory-code` (its
rules in that repository's `k8s/alerts`) and `platform` and `forgejo` for
`ai-software-factory-infra` (`signoz/project-rules`: a CNPG instance not
ready for 5 minutes, Forgejo's 5xx rate from its router log, and `Job
failed` bound to each; the two disk rules below), each with
`factory/objects: seed`, which keeps factoryd's admission policy out of
them. The infra project is on agents none: its alerts file human-lane
issues here; the label `noise` on such an issue when it is closed makes
the alert noise, any other close by a writer real.

A project's alert rules are project code: a ConfigMap in its
deploy directory labelled `factory/signoz-rules: "true"`, one rule per
key in SigNoz v0.157.2's `v2alpha1` shape. The job lists these
ConfigMaps in the namespaces labelled `factory/project` (ClusterRole
`signoz-objects`: get and list namespaces, list ConfigMaps; ClusterRole
`signoz-objects-gate`, bound in the gate's namespace alone, reads and
patches Secret `gate-keys`) and binds each rule to
its namespace: every builder query's filter becomes
`(resource.k8s.namespace.name = '<ns>' OR attribute.k8s.namespace.name = '<ns>') AND (<the rule's filter>)` (Kubernetes events carry the namespace as a log attribute only), the labels
`namespace` and `project` are set from the namespace, annotation `value`
carries `{{$value}}` unless the rule sets it, and every threshold
notifies the channel `factoryd` (`usePolicy: false`). Only builder
queries and formulas on metrics, traces and logs are taken, with filters
whose brackets and quotes close within themselves and no backslash, so no
filter reaches past the bound. factoryd files a firing alert as a `bug`
issue on the project's repository, found by the label `namespace`. The
bound rule's sha256 in annotation `factory_rule_sha256` tells an
unchanged rule; a rule no ConfigMap holds any more is deleted. A refused
rule (also a second key naming an alert already taken in the namespace)
is logged and its namespace's rules stay as they are; the run does not
fail on it, since the platform's `Job failed` alert is not the project's
to answer. Edits
made in the UI to a project's rule stay until its ConfigMap changes.
SigNoz's links (`ruleSource`, the webhook's `generatorURL`) name
`https://signoz.aisoftwarefactory.world` through
`signoz_alertmanager_signoz_external__url` in the HelmRelease. The run fails, and
so fires the alert below, when SigNoz records a retention set as failed
(it is set again) or still pending ten minutes on: a SigNoz restart in
the middle of a set leaves a row that SigNoz never ages out, and it
refuses every later set. Recovery: delete that row, then the next run
sets the TTL:
`kubectl -n platform debug -it signoz-0 --image=alpine --target=signoz`,
then `apk add sqlite && sqlite3 /proc/1/root/var/lib/signoz/signoz.db
"DELETE FROM ttl_setting WHERE status = 'pending'"`.

- Alert rule `Job failed`: the Job controller's Warning
  event `BackoffLimitExceeded` or `DeadlineExceeded` on a Job, a CronJob
  run included, at least once in the last 15 minutes, per namespace and
  Job name, severity `warning`. It clears by itself 15 minutes after the
  failure; a failed Job the CronJob keeps does not hold it. Its label
  `event: "true"` marks the failure as an event: factoryd closes no card
  when the alert clears, so the card waits until it is handled. It notifies
  no channel: the rule's state in SigNoz is the signal, and factoryd's
  alerts endpoint counts it for a project namespace (a project's failed
  Job holds its promotion for those 15 minutes). The rule routes by
  notification policy (`usePolicy`), because SigNoz refuses a rule that
  routes to its thresholds' channels when they list none.
- Alert rule `HelmRelease failed or went back`: helm-controller's Warning
  event `InstallFailed`, `UpgradeFailed`, `RollbackFailed` or
  `UninstallFailed`, or its Normal event `RollbackSucceeded` (the release
  went back to the one before), on a HelmRelease at least once in the last
  15 minutes, per namespace and HelmRelease name. It is a platform rule
  like `Job failed` and clears by itself 15 minutes after the last event.
- Alert rule `Volume claim not provisioned`: a provisioner's Warning event
  `ProvisioningFailed` on a PersistentVolumeClaim at least once in the last
  15 minutes, per namespace and claim name. The pod that names the claim
  stays Pending, so a CI run or a session does not start. It is a platform
  rule like `Job failed` and clears by itself 15 minutes after the last
  event.
- Alert rule `A node is not ready or gone`: fewer than the cluster's three
  nodes report themselves ready for five minutes, read as
  `k8s.node.condition_ready` summed over the nodes against the formula
  `3 - A`. A node that says it is not ready counts 0 and a node whose
  machine is gone reports nothing, so one rule carries both. Measured on
  2026-12-07 with three ready nodes: the sum is 3 and the formula 0, and
  the rule stands inactive. A new node in the cluster moves the 3 in the
  formula. Cards whose session pod needs room wait in the board's queued
  column meanwhile, with their reason on their face, and no card is blamed
  for the wait. A cluster that is wholly gone cannot report itself, since
  SigNoz runs in it.
- Alert rules `Node disk above 80 %` and `Local-path volume above 80 %`,
  one per filesystem of a node: they read what no namespace holds, so no
  bound rule can; the label `namespace: platform` in their files routes
  them to factoryd, which files a human-lane issue on this repository.
  Node disk reads each node's EPHEMERAL
  (`/var`: the images, the pods' writable layers and emptyDirs, the
  factory caches) through kubeletstats `k8s.node.filesystem.*`, averaged
  over 5 minutes, per node. The images lie on it too, so the kubelet's
  `imagefs.available<15%` sets DiskPressure at 85 % and evicts pods; its
  image garbage collection starts at 60 % (`talos/patches.yaml`). On the
  local base the DaemonSet `trim` (`k8s/platform/local-path`) gives the
  deleted blocks back to the host each week.
  Local-path volume reads each node's local-path user volume (every
  local-path claim on it: ClickHouse's disk `default`, the CNPG instance,
  OpenBao, ZooKeeper, SigNoz's database; a claim's size is no limit), a
  host path the kubelet reports no stats for, through the otel-agent's
  hostmetrics `system.filesystem.utilization` of mountpoint
  `/var/mnt/local-path-provisioner`, averaged over 5 minutes, per node.
- Alert rule `Chain poller stopped`, a platform rule like the two above:
  factoryd's gauge `factory.chain.poll_age` (seconds since the chain
  poller's last successful tick of a repository, computed at each
  30-second export, so a poller that stopped reads older at every export)
  above 60 for a repository over a 2-minute window. The poller ticks
  every 15 seconds; three ticks are 45 seconds, and the threshold is the
  next whole number of exports above, 60, so a healthy poller (age at
  most about 15) never reaches it and a dead one passes it within two
  exports.
- Alert rule `Factory telemetry stopped`, a platform rule like the three
  above, on absent data: no point of `factory.chain.poll_age`, which
  factoryd exports every 30 seconds, in the 2-minute window for 2 minutes
  past the last evaluation that held one. SigNoz then fires it as
  `[No data] Factory telemetry stopped`, within about 5 minutes of the
  last point, and at its first evaluation without data after SigNoz
  itself restarted. A collector that takes no data, a pipeline that
  stops or a factoryd that exports nothing silences every other rule,
  which reads the same telemetry; this one fires, so the follow routine
  does not judge such a move settled within its 10 minutes of settling.
  Its threshold, below 0 seconds, never holds while data arrives.
- Retention: 7 days hot on ClickHouse's local-path volume, then moved to
  volume `s3` (disk `s3`, bucket `signoz-cold` on
  `fsn1.your-objectstorage.com`, prefix `data/`), deleted after 30 days
  (`HOT_DAYS`, `RETENTION_DAYS` in `signoz/objects.yaml`). A TTL change
  applies to parts written after it, so the first objects reach the
  bucket 7 days after a rebuild or a change. ClickHouse's
  `config.d/storage.xml` in the SigNoz HelmRelease defines the disk and
  the storage policy `tiered`; the key pair comes from secret `signoz-s3`
  through `include_from`, so it lands in no ConfigMap and no custom
  resource, and `hide_in_preprocessed` keeps it out of the preprocessed
  config on the data volume. Once the local volume is 90 % full, the
  oldest parts move to S3 early. The disk skips its access check, so
  ClickHouse starts even when the bucket is unreachable or the key wrong;
  parts then stay local, and a full user volume (the 20 Gi claim is no
  limit) stops every insert (ClickHouse's log names the failed moves).
  ClickHouse keeps no system log table: `config.d/system_log.xml` in
  the SigNoz HelmRelease removes every one the image and the operator
  configure, `zookeeper_log` included. Nobody read them, and they held
  8 GiB of the local volume. A log turned off leaves its table as it
  is; `docs/clickhouse-system-logs.md` drops them once. The memory
  profiler is off too, the queries' (`memory_profiler_step` 0 in
  profile `default`) and the server's (`total_memory_profiler_step` 0).
  ClickHouse keeps the S3
  disk's metadata on the local volume, so after a rebuild the bucket's
  objects belong to nobody: the bucket's lifecycle rule (expire after 31
  days) removes them. For logs, SigNoz reports the retention from its own
  database, not from ClickHouse: if ClickHouse's volume alone is lost,
  the job says `no change` while ClickHouse runs its defaults. Then run
  the recovery above with `DELETE FROM ttl_setting`: the next run sets
  all three again.

The rebuild needs: bucket `signoz-cold` with that lifecycle rule, and
secret `signoz-s3` seeded (step 4) before the SigNoz HelmRelease rolls
ClickHouse. Everything else converges by itself.

## Cilium

`scripts/cilium-install` installs Cilium once, at the seed, before Flux and the
store run. `k8s/platform/cilium` holds the same release for Flux, which takes it
over and moves it from then on, a card for each new version like any other
part's. `values.yaml` there serves both, and `helmrelease.yaml` adds what the CLI
finds by itself at the install. The cluster's name is the one that matters:
another name gives every pod a new identity.

Shown on `trial3` on 28 December 2026:

- The takeover makes the next revision of the same release with the same values.
  It rolls the pods of `cilium`, `cilium-envoy` and the operator once, one agent
  at a time: helm-controller adds the chart's digest to the chart's version, and
  the chart writes that version into a label of its pods. Before it, compare
  `helm -n kube-system get values cilium` with `values.yaml` plus the inline
  values: nothing else may differ.
- Every roll closes port 443 of the edge's node for some seconds, since Envoy
  restarts there.
- A value that breaks the agents stops the roll at the first node, and the
  release goes back by itself. If that node is the edge's, Forgejo is away until
  then, so a fix pushed to `main` reaches Flux only after the way back. Flux's
  part `platform` first waits for the health of the revision before, 20 minutes
  at most.
- Under a release name that does not exist, Flux installs over the running
  objects and owns them. **A delete of a HelmRelease of Cilium then uninstalls the
  network.** Suspend it first, then the delete leaves every object. Afterwards
  delete the Secret of its Helm release and force the right one:

      now=$(date +%s)
      kubectl -n kube-system annotate helmrelease cilium --overwrite \
        reconcile.fluxcd.io/requestedAt=$now reconcile.fluxcd.io/forceAt=$now

## Home address change

Both firewalls admit the Kubernetes API (6443) and the Talos API (50000)
from the home address only: the Hetzner firewall (`home_cidr` in
`terraform.tfvars`) and the Talos `NetworkRuleConfig` `api-from-home` in
every machine config. When the home address changes, the controller is
locked out of both while git and the edge keep working. Recovery
(2026-09-29): set `home_cidr` to the new address and `tofu apply` (one
firewall change); then create a throwaway Hetzner server in the cluster's
private network (`node-mesh-tcp` admits 10.0.1.0/24) with its own SSH key
and a firewall for port 22 from the new address, copy `talos/talosconfig`
to it, and from there run `talosctl -e <node private ip> -n <same> patch
mc --mode=no-reboot --patch @patch.yaml` on each node, where the patch is a
`NetworkRuleConfig` document named `api-from-home` with the new subnet
under `ingress` (a strategic merge, so the old subnet may stay listed until
the next full apply). Delete the server, its firewall and its key.

Trap (2026-09-29, it cost the cluster): `hcloud_server.node` takes its
`user_data` from `talos/controlplane-*.yaml`, and Hetzner cannot change a
server's user data, so any edit of those files makes the next `tofu apply`
destroy and re-create the three nodes with empty disks. Never edit the
Talos config files while the cluster runs, and never apply a plan that
says anything other than "0 to add, 1 to change, 0 to destroy" for a
firewall change: read the "must be replaced" lines. Keep the home subnet
in the files equal to what the running nodes carry only through
`talosctl apply-config`, or leave the files alone until the next rebuild
and carry the subnet in `home_cidr` (`talos/README.md` regenerates the
configs from it).

## Rebuild

The cluster is disposable. `tofu destroy` is the off-switch, and this is
the way back. Every step below was run at least twice (Stage 3 drill,
Stage 5 rebuild); the traps in brackets each cost hours once. The
detailed commands live in the design repo's plan (Stages 1 and 2 tasks,
Stage 3 outline) and in the ledger. A pause that keeps the cluster
restorable as it was costs less than a destroy:
[factory-off-runbook](docs/factory-off-runbook.md) (`scripts/factory-off`,
`scripts/factory-on`).

Forgejo is 17.0.1 since 2026-10-28, upgraded from 15.0.9 in one step by the
image pin of `k8s/platform/forgejo/helmrelease.yaml` (the chart, 17.1.7,
ships Forgejo 15 by default and runs 17 unchanged). The migration is one
way: a 15 against the migrated database refuses to start, so a restore
installs the pinned 17.0.1, never an older image. The upgrade's recipe: the
backup round below without the destroy, `forgejo manager flush-queues` on
the old pod (the queues' serialised data is not backward compatible), the
pin, then `forgejo doctor check --all`. Forgejo 17's hook PATCH ignores the
workflow run events and the secret, so factoryd recreates a hook whose
events or secret differ; 17.0 is supported until 2027-01-28, 18 is due by
then.

A generation is one server directory of the database's backup store,
`sf-cluster-v<number>`. Each rebuild makes a new one. The recovery pair is two
lines in `k8s/platform/cnpg/cluster.yaml`: the origin, which is the generation
that a new cluster recovers from, and the archive, which is the generation
that it writes.

Before a destroy that must keep Postgres state: a completed CNPG
`Backup` of the live generation, a WAL switch, an OpenBao raft snapshot,
a Forgejo dump, factoryd scaled to 0
(`kubectl -n factory scale deployment factoryd --replicas=0`: while it
runs, factoryd undoes a suspend of flux-system/factory within 15
seconds), `flux suspend kustomization --all`, and the edit of
the recovery pair (origin = the newest generation with a completed base
backup, archive = the number after the highest generation). Make the edit only
after the suspend: Flux would move the running cluster's archive at once.
`scripts/recovery-pair` compares the pair with the backup store, prints the
edit that is missing and changes nothing. While the cluster runs, it always
prints one, and no edit is due. While no database cluster exists,
`scripts/seed-secrets.sh` runs it and stops at a wrong pair, before it makes
the secret that a recovery needs. Without `ATHENS_S3_PROJECT_ID`, as on the
trial, it skips the check and says so.

1. A destroy releases the primary IPs, so first
   `tofu apply -target=hcloud_primary_ip.node`, point the `git`, `console`
   and `signoz` A records at the new node-0 address with
   `scripts/dns-address $(tofu output -raw api_endpoint_ip)` (Cloudflare's
   API, DNS only, the token `CLOUDFLARE_DNS_TOKEN` in `.env.tools`), and
   regenerate the Talos configs per `talos/README.md` with the
   new API endpoint. Then the full `tofu apply`. The image selector
   requires the `schematic` label, so only the gVisor snapshot from
   `talos/build-snapshot.sh` can boot. Wait for the nodes, `talosctl
   bootstrap`, fetch the kubeconfig (strip stale `sf*` entries first);
   the generated `talosconfig` names no endpoint, so pass `-e <node-0>
   -n <node-0>` to both.
   The generated configs carry no control-plane taint (`talos/README.md`
   strips it); a node that still registers with it needs it removed by
   hand.
2. Cilium, imperatively: `scripts/cilium-install`. The connectivity suite is optional;
   its one known failure is the node-to-node DNS check.
3. local-path, cert-manager, then, before any Certificate can be issued,
   restore the edge TLS secrets from the newest `tls/edge-tls-*.yaml` in the
   backups bucket into `forgejo` (`kubectl create -f`; `kubectl apply` would copy the private keys into the last-applied annotation): Let's Encrypt allows five
   certificates per exact name set in seven days, and the rebuilds of one week
   hit that limit once (2026-09-28, an interim certificate under another name
   set bridged it). A restored secret whose names differ from its
   Certificate's `dnsNames` does not stop an order: cert-manager issues
   at once and the issue counts against the limit (2026-09-30: the interim
   console+git secret, a fresh git-only certificate). Then the CNPG operator and plugin, `cluster.yaml`. [cert-manager's CRDs must exist before the plugin
   manifest applies: it carries a Certificate and an Issuer for its own
   webhook, and applying the plugin first drops them silently, leaves
   the plugin pod ContainerCreating and the Cluster reporting an unknown
   plugin. Re-apply the plugin manifest once cert-manager is up. Cost
   about six minutes in the drill.] The recovery runs from the origin
   generation. [Origin and archive must differ, or the plugin refuses
   with an empty-archive error.] Apply the four Database CRs. The
   recovered sequences run up to 32 values ahead, so new ids skip past
   the last row (2026-09-30: policy version 240 then 271, approval 192
   then 225); no row is lost. The barman plugin's retention (30 days,
   `k8s/platform/cnpg/objectstore.yaml`) bounds the live generation
   only. The older ones need no hand: CronJob `cnpg-backups` removes each one
   once the new one reaches back 30 days by itself and the last write to the
   older one is 30 days old. Until then only they can restore the days before the rebuild, so
   never run `aws s3 rm` on one.
4. The bootstrap slice by hand: namespaces, every seeded secret from the
   list above (`forgejo-secret-key` first; `scripts/seed-secrets.sh`
   first appends the keys `FORGEJO_FACTORY_ADMIN_PASSWORD` and
   `FORGEJO_CONTROLLER_PASSWORD` to `.env.seed` when they are missing,
   then creates the missing secrets from `.env.tools` and `.env.seed`
   without printing a value and leaves existing ones alone, so it also
   adds a new secret to a running cluster; to replace a secret, delete it
   and run it again), Forgejo. Its start makes the site admin
   `factory-admin` from `forgejo-admin-secret` when the database lacks it
   and syncs its password otherwise (see Accounts).
   `scripts/cluster-facts hetzner` writes the nodes' public addresses
   into ConfigMap `factory/cluster-facts`, the only sources the CI build
   VMs' and the agent servers' firewalls admit (a stale list makes every
   PR image build time out), and `build_machines: hetzner`, which factoryd
   needs to start; `scripts/factory-on` writes it again at every
   switch-on. On the local base the address is the one the home
   connection leaves through and `build_machines` is `none`: no PR image
   build there (`bases/local/README.md`). Restore the
   repositories from the dump's `repos/` into `/data/git/gitea-repositories`
   (a fresh volume lacks the directory: create it first). The container
   runs as uid 1000 and has `tar`: unzip `repos/*` and `data/ssh/*`
   locally, then `tar -C <dir>/repos --owner=1000 --group=1000 -cf - . |
   kubectl -n forgejo exec -i <pod> -c forgejo -- tar -xf - -C
   /data/git/gitea-repositories`. Copy the dump's `data/ssh/gitea.rsa` and
   `gitea.rsa.pub` over the new ones in `/data/ssh` (mode 600) and delete
   the pod, so Forgejo serves the old SSH host key and the projects'
   pinned `FACTORY_SSH_HOST_KEY` stays valid. Then `forgejo doctor check
   --run enable-push-options --fix`. Never run
   `fix-push-mirrors-without-git-remote`: the restored repositories carry
   their mirror remotes, and the mirror rows keep working.
   Without a dump (2026-09-29: the close lost the nodes first), every
   repository row stands with no bare repository behind it, and a push
   fails with "Could not read from remote repository". Forgejo has no
   command that re-creates one (`doctor`'s checks repair settings; "adopt" is the reverse case). For each row
   (`select u.lower_name, r.lower_name from repository r join "user" u
   on u.id = r.owner_id`): `git init --bare --initial-branch=main
   /data/git/gitea-repositories/<owner>/<name>.git` in the forgejo
   container, then `forgejo doctor check --run enable-push-options --fix`. `fix-push-mirrors-without-git-remote --fix`
   deletes the push mirror rows (none has its remote now); CronJob
   `push-mirrors` makes them anew. The merged pull requests' refs are
   gone too, and factoryd's revert pass fails on their diffs (500):
   `git update-ref refs/pull/<index>/head <merged_commit_id>^2` in the
   bare repository for each merged row of `pull_request`. A project's
   `deploy` branch needs no hand: factoryd makes it again, without an environment,
   so what runs stays. A re-run of the project's newest main run rolls staging,
   and prod after it, again.
5. Fast-forward push every repository from the local clones to `origin`
   NOW, before Flux's first sync. [Pushes made while Forgejo was down
   reached GitHub only; Flux otherwise converges to the dump's stale
   tree.]
6. When the store of outside images came back empty (see that section),
   fill it from a workstation first: `scripts/seed-secrets.sh` (its
   Forgejo pass makes org `upstream`), `crane auth login
   git.aisoftwarefactory.world -u factory-admin` (the password from the
   seed env on stdin), then the code repository's `scripts/upstream-copy`
   and `scripts/upstream-files`. Such a store also lacks the factory's own
   images, and main CI cannot build them: factoryd makes the pod of each job, on
   the CI runner's image. So the code
   repository's `scripts/bootstrap-images` builds and pushes every image that
   `k8s/` pins and writes their digests there. Commit that and push it to
   `main` before Flux starts (runbook, section 6).
   Start Flux (runbook, section 6), let the cascade converge. No runner
   stands ready: factoryd makes a pod for each CI job, so no job runs before
   factoryd does. The Actions secrets of the projects stay readable because the
   `SECRET_KEY` is pinned.
   Flux clones with the Secrets `flux-system` and `forgejo-pat`, two
   `read:repository` tokens of `factory-config`, one for each repository,
   which `scripts/flux-logins` writes in the seed's Forgejo pass before Flux
   starts (Flux's first
   platform sync rolls the Forgejo release, which answers 503 for about a
   minute: retry then). Then run
   `scripts/seed-secrets.sh` again (the `factory` pods, and the
   platform's that run the store's copies, pull their images once their
   namespace's `forgejo-registry` exists):
   with Forgejo up its Forgejo pass logs in as factory-admin, creates
   `sebastian` (site admin) and `controller` when missing, makes
   `controller` a write collaborator on `sf`'s three repositories,
   creates org `upstream` (public) when missing, and
   writes the registry logins (`forgejo-registry` in `factory`,
   `platform`, `forgejo` and `k8s-infra`) and the accounts of the logins of
   CI's jobs, and, once Flux has applied the factory's gate
   (`k8s/gate-factory.yaml` of the code repository, namespace
   `factory-agents-gate-factory`), its pull secret and Secret
   `gate-keys`: a read-only deploy key `factory-read-gate` on each of
   `sf`'s three repositories with its private half in the Secret, and
   `known_hosts` of Forgejo's SSH. Before the namespace exists it says
   `skipped`: run the script again after Flux applied it. On the local
   base the script's tools image is `factory-local-tools:2`, which
   `bases/local/shell` builds when it is missing and never rebuilds: bump
   the tag there and in `bases/local/factory.sh` whenever
   `Dockerfile.tools` changes, as it did for the gate's `openssh-client`.
7. OpenBao: throwaway init, ship the snapshot, `bao operator raft
   snapshot restore -force`, restart, then `scripts/openbao-parts wait`,
   which opens it with the seed file's keys, and `scripts/openbao-parts
   split`, which gives each node its part ("OpenBao opens itself" above).
   Pass the throwaway root token over stdin (`kubectl exec -i ... -- sh
   -c 'BAO_TOKEN="$(cat)" bao ...'`); without `-i` the token is empty.
   The snapshot carries the SSH CA (its signing key too), the gateway's and
   factoryd's Kubernetes auth, the Forgejo admin's login
   `factory/forgejo-admin` (a snapshot from before factory-admin holds
   sebastian's) and role `openbao-config`. After the unseal, on this path
   and the fresh one below, run `scripts/seed-secrets.sh` again: it
   rewrites a login that names another user for factory-admin
   (`rewritten for factory-admin`), or says `exists`. Within 10 minutes of the
   unseal CronJob `openbao-config` logs `no change` or the paths it
   rewrote (`kubectl -n platform logs job/<newest openbao-config job>`).
   If its login fails instead, run `scripts/openbao-config-bootstrap.sh`
   once ("OpenBao SSH CA" above). A new CA key needs nothing else:
   servers read it at creation.
   Without a snapshot of the current seed (none taken at the close, or
   one older than the tokens), start a fresh OpenBao instead (2026-09-29):
   `kubectl -n platform exec openbao-0 -- bao operator init
   -key-shares=1 -key-threshold=1 -format=json` into a mode-600 file;
   append its unseal key and root token to `.env.seed` as
   `OPENBAO_UNSEAL_KEY` and `OPENBAO_ROOT_TOKEN` (the last line of a name
   counts), and keep the old lines for as long as a snapshot taken under
   them is kept (it cannot be unsealed without them); shred the file; run
   `scripts/openbao-parts wait` and `scripts/openbao-parts split`; run `scripts/openbao-config-bootstrap.sh` with the new root
   token. It writes the engines, a new CA, the roles and the policies;
   the next `openbao-config` run logs `no change`. Then run
   `scripts/seed-secrets.sh` again: it writes `factory/forgejo-admin`
   (its line says `created`; before the engine exists it says `skipped`).
   The keys that sign images are new too: the bootstrap made them, and
   factoryd reads their public halves ("Image signing"). The seed and the
   bootstrap are the whole restore.
   After an infra change to config.sh's engines, policies or roles (and
   the bootstrap's pinned values with it), whether on a restored or a
   running OpenBao: run `scripts/openbao-config-bootstrap.sh` once with the
   root token, then `scripts/seed-secrets.sh`, before a factoryd that reads
   `factory/forgejo-admin` rolls. Until the bootstrap runs, every
   `openbao-config` run fails with a 403 on the new paths; until the seed
   runs, every unregistered project's reconcile fails its registration.
   The first such change is the role `factoryd` (2026-09-30): both scripts
   run before Stage 12's Roll 1.
8. Every token minted by hand in this step logs in as factory-admin
   (`FORGEJO_FACTORY_ADMIN_PASSWORD`) with `?sudo=<user>`, never as
   sebastian. Re-create what restores do not carry: the `factory` namespace
   secrets, a fresh `factoryd-intake`
   token, `factoryd-webhook` from `FORGEJO_WEBHOOK_SECRET`, and a freshly
   minted `forgejo-ci-registrar` token (user `factory-ci`,
   `write:repository`, scoped to the code repository only) and a freshly
   minted `forgejo-ci-org-read` token (user `factory-ci`, scope
   `read:organization` only, no repository), a freshly minted
   `forgejo-projects` token (user `factory-projects`, `write:repository`,
   token name `factory-projects`: revoke the restored one first; factoryd
   cannot boot without it), a freshly minted
   `forgejo-config` token (user `factory-config`, a read collaborator on
   this and the code repository, `read:repository` limited to this one: factoryd reads
   `factory/` with it and cannot boot without it, nor without a project
   file listing its own namespace `factory` (`projects/ai-software-factory-code.yaml`), a freshly minted
   `forgejo-docs` token (user `factory-docs`, a write collaborator on
   `sf/ai-software-factory` only, `write:repository` limited to it: the
   chat's `write_doc` and the `agentdoc` routine commit with it; stored only after a
   write probe on a throwaway branch passes; factoryd boots without it);
   `scripts/seed-secrets.sh`
   makes the users, the collaborators, the tokens and the secrets once Forgejo
   answers, lets `factory-agent` read this repository to file the
   `config_rejected` issues, makes `factory-projects` a read collaborator
   here and on the code repository (the projects token needs read on both
   project repositories: the chain poller sees each with it, its workflow
   list and `RepoVisible`, while the run list reads with the project
   file's `tokens.actions`; the grant holds without the account's
   membership in `sf`'s Owners team), runs
   `scripts/flux-logins`, which mints `factory-chat`'s `forgejo-commit-status`
   token (`write:repository`, this repository only) into `flux-system` when
   that secret holds no live one and then revokes the older ones (Flux's commit
   statuses, `clusters/sf/notifications.yaml`;
   to replace it, delete the secret and run again), makes
   this repository's webhook to factoryd (issue events, the intake secret;
   factoryd reports it) and the team `factory-issues-infra` in org `sf`
   (units `repo.issues` write, `repo.code` read, set again and read back on
   every run, this repository only, member `factory-agent`; other members
   or repositories are logged, not removed): with it factoryd, as the bot,
   creates this repository's labels and sets the `state/*` labels on its
   human-lane issues; code read and `main`'s unchanged push whitelist keep
   it from pushing), and a freshly minted `forgejo-registry-read` token
   (user `factory-registry-read`, the single scope `read:package`, no
   repository; member of team `factory-registry-read` in org `sf`, whose
   one unit is `repo.packages` read on no repository, set again and read
   back on every run, since org `sf` is private and Forgejo 15 grants its
   packages to team members only; the script makes the user, the team,
   the membership, the token and the secret, key `token`; factoryd's
   roller reads main CI's images with it and cannot overwrite a tag,
   and the `forgejo-registry` pull secret carries the same token;
   factoryd cannot boot without it and reads it once at boot, so a
   rotation is: delete the secret, rerun the script (it rewrites
   `forgejo-registry` too), restart
   factoryd; agent and CI namespaces made before keep their copy of the
   old token until they go), `gateway-tool-keys`,
   `hetzner-agent` and `hetzner-ci` from `.env.tools` and a fresh
   `gateway-factoryd` token. Three CronJobs (every 10 minutes, one log
   line per run, `no change` once converged) take the rest: `console-oauth`
   in `forgejo` finds `console-oauth` missing (or its client secret
   rejected by Forgejo's token endpoint), regenerates the client
   secret of factory-admin's OAuth app `factory-console` with `PATCH
   /api/v1/user/applications/oauth2/{id}` (or creates the app), mints a
   `session_key`, writes the secret and restarts factoryd, which cannot
   start without it; `push-mirrors` in `forgejo` keeps one healthy
   push mirror to GitHub on both repositories (sync_on_commit,
   8 h interval) with the token from `github-mirror` (step 4's seed; until
   that secret exists the job idles and logs `push-mirrors: secret
   github-mirror missing, nothing to do`). The mirror pushes `main` only
   (`branch_filter`): Forgejo pushes a filtered mirror with
   `--mirror`, so the GitHub copy holds `main` and no other branch. The
   job recreates a mirror with another branch filter, since Forgejo cannot
   change one, and a mirror whose `last_error` is a credential failure
   (`Authentication failed`, `Repository not found`, `could not read
   Username`, `Invalid username or token`, `Permission to ... denied`,
   `returned error: 401` or `403`). Any other error a new
   token cannot fix: the run logs `<mirror> left alone, sync failing:
   <first line>` and exits 0, and the mirror retries on its next sync. A
   still-valid old token never fails, so after a change of
   `GITHUB_MIRROR_PAT` delete both mirrors once (Settings -> Mirror
   Settings); the next run posts them with the new token, and the Forgejo
   dump after that point carries it. A restore from a dump with the token
   unchanged needs nothing: the job logs `no change` and both mirrors
   sync with an empty `last_error`. A sync fails with `GH007: Your push would
   publish a private email address` until GitHub's email privacy block on
   the account is lifted or the pushed commits carry a noreply address;
   the job leaves such a mirror alone, and only the run that creates a
   mirror whose sync then fails with a credential failure or an empty
   `last_error` ends Failed (`Job failed` alert); `signoz-objects` in `platform` writes SigNoz's
   viewer account for factoryd, the webhook channel, dashboards, alert
   rules (the platform's and every project's), retention (see
   Telemetry) and the factory gate's SigNoz key, which SigNoz loses with its volumes. Let the CronJob run
   `signoz-objects` rather than a job made by hand: two runs at once
   (a hand job near a :x0 schedule) collide on the retention set, one
   fails with a 400, and the platform's `Job failed` rule files an infra
   issue (2026-09-30, infra #8). The same goes for `console-oauth`: a
   hand job beside a scheduled run regenerates the client secret twice,
   the second run fails on the secret the first wrote (`Job failed`,
   infra #31 on 2026-10-10) and the stored client secret is the
   overwritten one; the next run finds Forgejo rejecting it and
   regenerates. `signoz-root` came with step 4's seed (`scripts/seed-secrets.sh`
   from `SIGNOZ_ADMIN_PASSWORD`), `signoz-clickhouse` with it; create them
   now if SigNoz's HelmRelease reports one missing. ConfigMap `cluster-facts`
   (namespace `factory`, key `node_public_ips`, step 4) feeds factoryd
   (build VM firewalls, the CI collector's interlock) and the gateway
   (commissioned servers' firewalls, the agent collector's interlock),
   which read it only at boot; `scripts/cluster-facts` restarts both
   when it changes the value. Check what the database restore should have
   brought back, and create it only if missing: the `gateway` role and the
   read-only `factory_reader` role (the seed env's `SF_PG_GATEWAY_PASSWORD`
   and `SF_PG_FACTORY_READER_PASSWORD`, and `factory_reader` before any
   factoryd or gateway that carries its grant migration boots, then
   `ALTER ROLE factory_reader SET statement_timeout = '30s'`, which bounds
   every query of the factory's gate), the
   `factory-agent` bot as a write collaborator on the code repository,
   the `factory-ci` user in org `sf`'s Owners team (Forgejo's repository
   runner API demands the owner), the code
   repository's webhook to factoryd (task
   42, all issue and pull-request events, JSON), the `factory-merge` user
   as a write collaborator on the code and the infra repository, and the branch
   protection of each `main` exactly as in "The merge bot" above, the `factory-gate`
   user the same way, and the `factory-chat` user as a write collaborator
   on the code and the infra repository. Mint `factory-merge` a fresh
   token into `forgejo-merge`, `factory-gate` one into `forgejo-gate` and
   `factory-chat` one into `forgejo-chat` either way (none of the secrets
   is in any restore): `scripts/setup-factory-merge.sh`, after the seed's Forgejo
   pass (it whitelists `controller`, which must be a collaborator by
   then).
   factoryd itself recreates, at boot, the issue labels (`agent`,
   `human`, `state/*`, `priority/*`, `severity/*`) and the bot's private fork
   `factory-agent/ai-software-factory-code` that agent PRs come from.
   Its first boot also reconciles every project file under
   `projects/` on infra `main`: a project whose row in the gateway's
   `projects` table holds its tokens finds everything in Forgejo
   unchanged and gets its staging namespace back (RBAC, network policy,
   quota, limit range, the `forgejo-registry` pull secret, the Flux
   GitRepository and the Kustomization on its `deploy` branch), so its
   staging Deployment runs again on the digest `deploy` pins; it registers
   nothing and reads nothing from OpenBao. A row without tokens is
   registered in that reconcile (OpenBao's `factory/forgejo-admin`, step
   7). factoryd boots only once `console-oauth` exists, so the reconcile
   runs after that CronJob's first run.
9. Gate: every restored repository's HEAD matches the last pushed commit
   on both Forgejo and GitHub, the Stage 2 exit tests pass, CI on `main`
   is green (a dump that already holds the code repository's `main`
   starts no run: push a commit that changes a file outside `k8s/`, since an
   empty commit starts none either; runbook, section 9), and one task through the authenticated intake runs to a
   fork PR whose checks run on the untrusted runner: the workflow
   completes with `job-env-audit` green (the job token's push refused).
   [The CI, build and sandbox egress allowlists must admit the Athens
   proxy's in-cluster service: a fork PR's build fetches its Go modules
   through it and fails without it.]
   Merged by the human, the task ends `done` and Finish deletes the fork
   branch. The ledger's `spent_eur` must equal the LiteLLM key's own
   recorded spend.

Budget about five hours.

## Push ritual

After every task commit:

    git push origin main && git push github main

Forgejo (`origin`) is primary and is what Flux reads; GitHub (`github`)
is the off-site backup.

## Licence

Source available under the [PolyForm Noncommercial License 1.0.0](LICENSE). Non-commercial use is free as the licence defines it: personal use, research, education, charities and public bodies. Any commercial use, a company's evaluation included, needs a commercial licence: write to mail@sebastianruecker.com. Outside contributions are not accepted yet.

Files copied from other projects keep their own licences. `k8s/platform/gateway-api/crds.yaml`, `k8s/platform/local-path/local-path-storage.yaml` and Flux's `clusters/sf/flux-system/gotk-components.yaml` are under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).
