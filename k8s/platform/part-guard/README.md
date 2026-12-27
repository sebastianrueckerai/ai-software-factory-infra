# The guard of the parts

A part is a piece of the cluster that moves to a new version as one: Forgejo,
Temporal, LiteLLM, OpenBao, Postgres, its operator, the Barman plugin. A new
version can change stored data. CronJob `part-guard` makes a backup before
such a move and restores it when the move fails. It runs every 2 minutes,
does one step per run and needs no model. Without an ask it does nothing.

## The protocol

factoryd writes ConfigMap `factory/part-move`: `id` (the card), `part`,
`phase` and `deadline` (UTC). The guard answers in ConfigMap
`part-guard/state`: `id`, `deadline` (of the ask it answers), `phase` and
`why`. An ask is its `id` and its `deadline`. An answered ask is not done
twice.

| `phase` of the ask | What the guard does | Answer |
|---|---|---|
| `backup` | Makes the backup. At the deadline it stops | `backed-up` or `failed` |
| `merge` | Nothing before the deadline, which factoryd sets 3 hours after the merge. At the deadline no verdict came, so it restores the backup | `restored` or `failed` |
| `restore` | Restores the backup. When the backup of this `id` is back already, it only answers | `restored` or `failed` |
| `reverted`, `ended` | When its restore holds Flux, it lets Flux go on | none |

A restore that began goes to its end, whatever the ask says by then. A
`backup` is stale at its deadline. A `merge` or a `restore` is stale 24 hours
after its deadline, for example when the factory was off. The guard ignores a
stale ask and says so in its log.

## The backup

| Part | Its own backup |
|---|---|
| `forgejo` | `pg_dump` of `forgejo`, then a Job from CronJob `forgejo-dump` for the repositories |
| `temporal` | `pg_dump` of `temporal` and `temporal_visibility` |
| `litellm` | `pg_dump` of `litellm` |
| `openbao` | A raft snapshot |
| `postgres`, `cnpg-operator`, `barman-plugin` | None |

Every backup ends with a CNPG `Backup` of the whole database cluster, a
restore point of the same name (`part-guard-<key>-<try>`) and a new WAL file,
which must reach the archive.

- **Place:** the dumps and snapshots lie on volume `part-guard/backups`, in
  `<part>/<id>/`, with their SHA-256 hashes, the hash of the running Helm
  manifest and the replica counts. A volume needs no bucket key and no
  internet. It ties the job to one node: when that node is lost, the base
  backup in the bucket is what remains.
- **Forgejo's repositories** go to the backup bucket as
  `forgejo-dumps/part-guard-<key>.zip`, because `forgejo-dump` and its login
  exist there already.
- **Time:** the two newest backups of each part stay on the volume. The
  bucket deletes a dump after 14 days and a base backup after 30.

## The restore

1. `hold`: suspend Flux's part `platform` and the HelmRelease of the part, and
   wait until Helm has ended its work on the release.
2. `stop`: scale the part to 0, end its Jobs, wait until its pods are gone.
3. `load`: load each dump into a new database `<name>_restored` and compare
   its tables. Then all databases of the part change places in one
   transaction. The database of the new version stays as `<name>_moved`.
   For OpenBao this step is `wipe`: delete its volume claim.
4. `repos`, Forgejo only: a Job puts the repositories of the dump in the place
   of the live ones (`repos.py`).
5. `start`: `helm rollback` to the newest revision with the manifest of the
   backup, then the replica counts. The rollback comes after the data because
   it starts the pods, and the old version must not meet the new data. The
   history lies in the cluster and needs no Forgejo.
6. `fill`, OpenBao only: initialise it with a throwaway key, restore the
   snapshot, start the pod again. The nodes then open it with their parts.
7. `check`: every workload is ready and, for Forgejo, `forgejo doctor` repairs
   the hooks. Then the `_moved` databases go.

Flux stays held until factoryd says `reverted`. The guard then makes Flux read
main, lets `platform` go on, and lets the HelmRelease go on only after Flux
applied that revision.

A step that acts has 3 tries, and a killed run counts as one. A step that
waits has a bound (35 minutes for Helm, 30 for the stop, 20 for the start). A
restore that cannot be completed answers `failed`, leaves the part stopped and
Flux held, and fails its run, which files a card.

What a restore does not bring back:

- Forgejo: issues, comments and pushes after the backup. Packages and
  attachments lie in the bucket and are in no dump.
- Temporal: the steps since the backup, which run again.
- LiteLLM: the spend rows since the backup.

## The rights, and what they mean

[access.yaml](access.yaml) lists each right with its reason. Three of them are
wide:

- **Every Secret of `platform` and `forgejo`.** Helm keeps its history in
  Secrets, and Kubernetes cannot limit a right to names with a prefix. So the
  guard can read the providers' keys, the databases' passwords, LiteLLM's
  master key, the admin login of Forgejo and the login of the backup bucket.
- **Execution in every pod of both namespaces.** In a database pod it is the
  superuser of every database, factoryd's own among them.
- **Jobs in both namespaces.** A Job can mount every Secret and volume there.

Whoever controls this job controls the platform. So a human approves every
change of this directory (`factory/policy.yaml`), no file outside it changes
the namespace (`scripts/guarded-check`), the admission policy lets Flux's part
`part-guard` alone write here, the job reaches only the DNS and the Kubernetes
API, and nothing reaches the job. In OpenBao its role may only read a
snapshot, which is encrypted. An ask can start only the steps above, and only
for a part that has a backup of that `id`.

## By hand

The log of the last runs:

    kubectl -n part-guard logs -l app.kubernetes.io/name=part-guard --prefix --tail=20

**After a failed restore**, remove the cause that `why` names. Then ask again,
by the button on the card or with a new deadline:

    kubectl -n factory patch configmap part-move --type merge \
      -p "{\"data\": {\"phase\": \"restore\", \"deadline\": \"$(date -u -d '+1 hour' +%FT%TZ)\"}}"

**When Flux is held and factoryd does not end the move**, make sure that main
names the version that should run. Then:

    kubectl -n factory patch configmap part-move --type merge -p '{"data": {"phase": "reverted"}}'

**An unknown step or a wrong state**: only the job may write its state, so act
as its account:

    kubectl --as system:serviceaccount:part-guard:part-guard -n part-guard \
      patch configmap state --type merge -p '{"data": {"job": "", "step": ""}}'

**The database cluster**: no program restores it, because that rolls back
every database, factoryd's own with its record of the move among them. Follow
section 3 of [the runbook](../../../docs/reseed-runbook.md). The recovery
target is the restore point that `why` of the backup names.

## Tests

`sh scripts/part-guard-test/test.sh` runs the script against stubs: every
phase, a run killed after each of its writes, and a failure in every step.
The proof on a real cluster is `bases/local/base trial part-guard PART`
([the local base](../../../bases/local/README.md)).
A part's `restore: proven` in the project file waits for that proof.

OpenBao's part needs role `part-guard` in OpenBao first: run
`scripts/openbao-config-bootstrap.sh` once.
