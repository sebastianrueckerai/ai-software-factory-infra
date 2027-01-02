# Seed bundle checklist

The bundle lives in the offline password manager plus a printed copy.
No value below ever enters Git. Re-seed restores from Git plus S3 plus
this bundle.

- [ ] Hetzner Cloud API token (lives in terraform.tfvars on the seed
      machine, never in Git)
- [x] Hetzner Object Storage access keys (S3)
- [ ] Namecheap account access, the registrar of aisoftwarefactory.world
- [x] Cloudflare account access, the DNS of aisoftwarefactory.world, and
      its token (`CLOUDFLARE_DNS_TOKEN` in `.env.tools`: Edit zone DNS, this
      zone only). `scripts/seed-secrets.sh` creates the secret
      cloudflare-dns-token (key api-token, namespace platform) from it for
      cert-manager's proof over DNS; `scripts/dns-address` sets the three
      A records with it
- [ ] Model provider key: Alibaba (Model Studio, `ALIBABA_CLOUD_KEY`)
- [ ] Tool provider keys: Replicate, Firecrawl, fal.ai, and TypeSafe AI
      (`TYPESAFE_AI_KEY`, the label model Jev's), all in secret
      gateway-tool-keys (namespace factory)
- [x] Hetzner agent project token (`HETZNER_AGENT_KEY` in `.env.tools`,
      task 53): secret hetzner-agent (key token, namespace factory),
      mounted by the gateway only; the project holds nothing but
      agent-commissioned resources, and the gateway's collector deletes
      anything there its registry does not know.
- [x] OpenBao unseal keys: `OPENBAO_PART_0_OF_3` to `_2_OF_3` in `.env.seed`, two of
      which open OpenBao (`scripts/openbao-parts split` writes them), and
      `OPENBAO_UNSEAL_KEY`, the one key from before, which older snapshots
      need. The last lines count; older ones stay, in their order
- [x] Talos secrets bundle (created in Stage 1, secrets.yaml)
- [x] CNPG passwords (app, forgejo, litellm, temporal,
      gateway — `SF_PG_GATEWAY_PASSWORD`, the imperative `gateway` role — and
      factory_reader — `SF_PG_FACTORY_READER_PASSWORD`, the imperative
      read-only role)
- [x] Forgejo admin password
- [x] LiteLLM master key (created in Stage 2, secret litellm-master-key
      in namespace platform)
- [x] Forgejo SECRET_KEY — imperative secret forgejo-secret-key in
      namespace forgejo, value `FORGEJO_SECRET_KEY` in the seed env;
      re-PUT the Actions secrets after any key change
      (Task 34)
- [x] Forgejo bot account `factory-agent` (`FORGEJO_BOT_PASSWORD`): the
      factory's task-token minting identity — write collaborator on the
      code repo, password in secret forgejo-bot-creds (namespace
      factory). The live wire mints per-task tokens via basic auth on
      /api/v1/users/factory-agent/tokens (Task 36); recreate with the
      admin API before factoryd starts.
- [x] Object-storage bucket aisoftwarefactory-sessions (fsn1) — session
      records; access keys in secret factory-s3-creds (namespace
      factory). The CronJob `sessions-bucket` sets its lifecycle rule
      (expire `sessions/` after 180 days) on every run.
- [ ] Object-storage bucket signoz-cold (fsn1) — SigNoz's cold tier
      (ClickHouse disk `s3`, prefix `data/`), lifecycle rule: expire
      objects after 31 days; access keys in secret signoz-s3 (key s3.xml,
      namespace platform), made by `scripts/seed-secrets.sh` from the
      same S3 key pair.
- [ ] Object-storage bucket aisoftwarefactory-gomod (fsn1) — the Athens
      module proxy's cache. `scripts/seed-secrets.sh` sets its policy
      from `k8s/platform/athens/bucket-policy.json`, and the CronJob
      `athens-bucket` sets its lifecycle rule, so the bucket needs
      neither by hand.
- [ ] A second Hetzner project that holds no bucket, with one S3 key for
      Athens: `ATHENS_S3_PROJECT_ID` (the number in the project's
      address), `ATHENS_S3_ACCESS_KEY_ID` and
      `ATHENS_S3_SECRET_ACCESS_KEY` in `.env.tools`. A key reaches every
      bucket of its own project, so this one reaches the cache bucket
      alone, by the bucket's policy. Secret athens-s3-creds (namespace
      platform) holds it.
- [x] factoryd intake token — secret factoryd-intake (key token,
      namespace factory). Not a seed value: generate a fresh one on
      re-seed (`openssl rand -hex 32`) before factoryd starts; callers
      read it from the secret.
- [x] Forgejo CI registrar token (Tasks 41, 46) —
      secret forgejo-ci-registrar (key token, namespace factory). Not a
      seed value: the dedicated user `factory-ci` (member of org `sf`'s
      Owners team, because Forgejo's repository runner API demands the
      owner; not in `main`'s push/merge whitelist, which applies to
      admins) comes back with the database restore; mint it a fresh
      `write:repository` token scoped to the code repo only before
      factoryd starts. The spawner registers ephemeral `pr-untrusted`
      runner pods with it and never mounts it into one; the intake
      reads the code repository's collaborators and assignees with it.
- [x] Forgejo CI org-read token (Task 47) — secret
      forgejo-ci-org-read (key token, namespace factory). Not a seed
      value: mint `factory-ci` a fresh token with the single scope
      `read:organization` and no repository (Forgejo refuses that scope on
      a repository-limited token) before factoryd starts. factoryd's trust
      gate reads org `sf`'s teams, their repositories and members with it.
- [x] Forgejo merge token (Task 55) — secret forgejo-merge
      (key token, namespace factory). Not a seed value: the dedicated user
      `factory-merge` (a write collaborator on the code and the infra
      repository, on each `main`'s merge whitelist and not its push whitelist) and `main`'s
      protection come back with the database restore; mint it a fresh
      `write:repository` token scoped to those two repositories (admin
      basic auth with `?sudo=factory-merge`) before factoryd starts.
      factoryd's `Merge` activity merges approved pull requests with it;
      Forgejo refuses the merge without an approval from `main`'s
      approvals whitelist.
- [x] Forgejo gate token — secret forgejo-gate (key token,
      namespace factory). Not a seed value: the approver bot
      `factory-gate` (a write collaborator on the code and the infra
      repository, on each `main`'s approvals whitelist and on neither its merge nor its push
      whitelist) comes back with the database restore; mint it a fresh
      `write:repository` token scoped to those two repositories (admin
      basic auth with `?sudo=factory-gate`).
- [x] Forgejo chat token — secret forgejo-chat (key token, namespace
      factory). Not a seed value: the project agent's own user
      `factory-chat` (a write collaborator on the code and the infra
      repository, on none of `main`'s whitelists) comes back with the
      database restore; mint it a fresh `write:repository` and
      `write:issue` token scoped to those two repositories (admin basic
      auth with `?sudo=factory-chat`) before factoryd starts. Every
      Forgejo call of a chat turn no human started goes out with it.
      `scripts/setup-factory-merge.sh` mints the three bot tokens.
- [x] Forgejo webhook secret (Task 42) — secret factoryd-webhook (key
      secret, namespace factory), value `FORGEJO_WEBHOOK_SECRET` in the
      seed env: the code repo's `POST /webhooks/forgejo` webhook lives
      in Forgejo's database and comes back with the restore holding the
      same value. A fresh value must also be set on that webhook
      (HMAC-SHA256 signing secret) so deliveries verify.
- [x] SigNoz root login — secret signoz-root (keys email, password,
      namespace platform), value `SIGNOZ_ADMIN_PASSWORD` in the seed env;
      `scripts/seed-secrets.sh` creates it. The SigNoz HelmRelease fails until it
      exists.
- [x] Console OAuth2 client — secret console-oauth (keys client_id,
      client_secret, session_key, namespace factory). Not a seed value:
      CronJob `console-oauth` in `forgejo` makes it from the Forgejo
      OAuth2 app `factory-console` (regenerates its client secret, mints
      the session_key) and restarts factoryd.
- [x] GitHub push mirror token — secret github-mirror (key token,
      namespace forgejo), value `GITHUB_MIRROR_PAT` in `.env.tools`: a
      fine-grained GitHub token, the two repositories only, contents
      read and write. `scripts/seed-secrets.sh` creates it,
      or prints one line and skips it when the key is missing; CronJob
      `push-mirrors` fails until it exists.
