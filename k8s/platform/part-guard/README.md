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
`why`. An ask is its `id`, its `phase` and its `deadline`. An answered ask is
not done twice, and a backup of one `id` comes back once.

The guard holds each field to a pattern before it uses any of them. When one
does not fit, it does nothing, names the field and fails one run.

| `phase` of the ask | What the guard does | Answer |
|---|---|---|
| `backup` | Makes the backup. At the deadline it stops | `backed-up` or `failed` |
| `merge` | Nothing before the deadline, which factoryd sets 3 hours after the merge. At the deadline no verdict came, so it restores the backup | `restored` or `failed` |
| `restore` | Restores the backup | `restored` or `failed` |
| `reverted` | Main holds the old version again: Flux goes on | none, or `failed` when the restore did not end |
| `ended` | The move is over: Flux goes on. A stopped part starts again when its data is still the one of the new version | none, or `failed` when the backup already took the place of the data |

A `backup` is stale at its deadline. A `merge` or a `restore` is stale 24
hours after its deadline, for example when the factory was off. The guard
ignores a stale ask and says so in its log.

### The rule for factoryd

Until the scale to 0 a restore touches nothing and ends with the ask. From
there on it goes to its end, whatever the ask says. The key `touched` of
`part-guard/state` tells which side of that line it is on: the guard writes the
move's id into it, then reads the ask once more, and only then scales. So:

> After factoryd wrote `ended`, it reads `data.touched` of ConfigMap
> `part-guard/state`. When it equals the move's id, the restore is past the
> scale to 0: factoryd keeps the pause, counts the move as failed, asks
> `restore` and waits for the guard's answer. Only when it does not equal the
> id may factoryd lift the pause.

Each side writes first and reads after, so at least one sees the other.
If the guard read first, factoryd could lift the pause on an empty `touched`
while the guard, which read the ask just before `ended`, stops the part.

When both write at the same moment, factoryd can see a `touched` that the guard
then takes back. The move counts as failed although it was good, and the guard
does the restore that factoryd asks for.

What else factoryd may rely on in `part-guard/state`:

- `held` is the id of the move whose restore holds Flux. The guard clears it
  last: Flux read main and applied that revision, then the HelmRelease was
  allowed to go on, then `held` was cleared. The release's own upgrade starts
  only then, so `held` says nothing about its end.
- When the guard accepts `reverted` or `ended`, one write empties `touched` and
  sets `let_go` to `yes`. `held` stays until Flux went on.
- `ended` over restored data is answered `failed`, and Flux stays held until
  factoryd says `reverted`. The same holds after a failed restore whose backup
  is already in place, until a new `restore` ends well.
- Flux has 30 minutes from the moment at which the guard asked it to read main.
  Then `stopped` becomes `flux:<that moment>`. The guard goes on looking, and
  the stop goes when Flux has applied main.
- `stopped` is not empty exactly while a stop stands. The first run after its
  cause is gone clears it. A restore that failed is an answer and no stop.
- `swapped` is written after the backup took the place of all the data of the
  part, Forgejo's repositories and OpenBao's store included. `swapping` is
  written before the change starts and proves nothing about it.

## The backup

| Part | Its own backup | What is read before it counts |
|---|---|---|
| `forgejo` | `pg_dump` of `forgejo`, then a Job from CronJob `forgejo-dump` for the repositories | Every row of the dump. The zip comes back from the bucket: every file of it, at least one repository |
| `temporal` | `pg_dump` of `temporal` and `temporal_visibility` | Every row of both dumps |
| `litellm` | `pg_dump` of `litellm` | Every row of the dump |
| `openbao` | A raft snapshot | The hashes inside it, and a throwaway OpenBao of the running image starts on it and shows the seal of the live one |
| `postgres`, `cnpg-operator`, `barman-plugin` | None | |

Every backup ends with a CNPG `Backup` of the whole database cluster, a
restore point of the same name (`part-guard-<key>-<try>`) and a new WAL file,
which must reach the archive.

- **Place:** the dumps and snapshots lie on volume `part-guard/backups`, in
  `<part>/<id>/`, with their SHA-256 hashes, the hash of the running Helm
  manifest and the replica counts. A volume needs no bucket key and no
  internet. It ties the job to one node: when that node is lost, the base
  backup in the bucket is what remains.
- **Forgejo's repositories** go to the backup bucket as
  `forgejo-dumps/part-guard-<key>-<try>.zip`, because `forgejo-dump` and its
  login exist there already. The backup on the volume holds the zip's hash.
- **Time:** the two newest backups of each part stay on the volume. The
  bucket deletes a dump after 14 days and a base backup after 30.
- **Room:** a dump passes through the volume of the database's primary, and a
  load writes there and on each replica. The guard first makes sure that 1 GiB
  stays free: for a dump beside the size of the databases, for a load beside
  three times that size (the dump, the rows, their WAL).

### The database's operator and plugin

`cnpg-operator` and `barman-plugin` store nothing of their own. So their way
back after a failed move is the revert of the merge, and `restore: proven` in
the project file means for them that this way back was proven on a trial. An ask
to restore one of them is answered `restored` at once: nothing was restored,
nothing is held, and Flux runs on, since it must apply the revert. Without a
verdict nothing happens either, because only factoryd can land a revert. The
base backup before such a move is the last resort, and a human restores it.

A restore of `postgres` is refused: it would roll back every database. So its
major never gets `restore: proven`. A patch of it changes no stored data and
moves without the guard.

### OpenBao's key

A snapshot opens only with the parts of the unseal key from its own time.
**Do not split or rotate the key while a part moves.** The guard notices it:
`scripts/openbao-parts` writes a hash of the parts that the nodes hold into
ConfigMap `openbao-unseal/key-generation`, and `changing` while a split runs.
The backup records the hash. A backup refuses without one, and a restore
refuses, before it touches anything, when the hash is another one by then. The
hash opens nothing. A rotation by hand past that script changes no hash, so
the guard cannot see it.

## The restore

The first two steps prove every piece of the backup beside the live data,
while the part still runs. What fails there leaves the part as it is, and Flux
goes on.

1. `hold`: suspend Flux's part `platform` and the HelmRelease of the part.
   Check the hashes of the backup, find its revision in Helm's history, compare
   OpenBao's key, and wait until Helm has ended its work on the release.
2. `load`: load each dump into a new database `<name>_restored` and compare
   its tables. For Forgejo, `unpack` then gets the zip, compares its hash and
   unpacks it beside the live repositories (`repos.py`).
3. `stop`: look at Helm and at the ask again, scale the part to 0, end its
   Jobs, wait until its pods are gone.
4. `swap`: all databases of the part change places in one transaction. The
   ones of the new version stay as `<name>_moved`. For Forgejo, `repos` then
   does the same with the repositories (`gitea-repositories.moved`). For
   OpenBao this step is `aside`: its store moves into `part-guard-old` on its
   own volume (`aside.sh`).
5. `start`: `helm rollback` to the newest revision with the manifest of the
   backup, then the replica counts. The rollback comes after the data because
   it starts the pods, and the old version must not meet the new data. The
   history lies in the cluster and needs no Forgejo.
6. `fill`, OpenBao only: initialise it with a throwaway key, restore the
   snapshot, start the pod again. The nodes then open it with their parts.
7. `check`: every workload is ready, `forgejo doctor` sets the push options of
   the repositories, OpenBao takes the guard's login. Only then the data of the new
   version is deleted.

Flux stays held until factoryd says `reverted`. The guard then makes Flux read
main, lets `platform` go on, and lets the HelmRelease go on only after Flux
applied that revision.

A step that acts has 3 tries, and a killed run counts as one. When Helm, the
API or Postgres does not answer, the step waits for the next run, 65 minutes
at most. A step that waits has a bound (35 minutes for Helm, 30 for the stop,
20 for the start). A restore that fails after the scale to 0 answers `failed`,
leaves the part stopped and Flux held, and fails its run, which files a card.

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
change of this directory (`factory/policy.yaml`) but the image in
`versions.env`, which the admission policy holds to its maker, no file outside it changes
the namespace (`scripts/guarded-check`), the admission policy lets Flux's part
`part-guard` alone write workloads, rights and claims here, the job reaches only the DNS and the Kubernetes
API, and nothing reaches the job. In OpenBao its role may only read a
snapshot, which is encrypted. An ask can start only the steps above, and only
for a part that has a backup of that `id`.

## By hand

The log of the last runs:

    kubectl -n part-guard logs -l app.kubernetes.io/name=part-guard --prefix --tail=20

`factory/part-move` holds one ask, and a later card may have written its own
into it. So an ask by hand sets all four fields, with the `id` and the `part`
from the guard's state. Do it only while no card moves a part. These two
helpers write it:

    state() { kubectl -n part-guard get configmap state -o jsonpath="{.data.$1}"; }
    ask() { # <phase> <id> <part> <seconds until the deadline>
      kubectl -n factory patch configmap part-move --type merge -p "$(jq -nc \
        --arg phase "$1" --arg id "$2" --arg part "$3" --arg deadline "$(date -u -d "+$4 seconds" +%FT%TZ)" \
        '{data: {id: $id, part: $part, phase: $phase, deadline: $deadline}}')"
    }

**After a failed restore**, remove the cause that `why` names. Then ask again,
by the button on the card or by hand. The data of the new version stays
through every try:

    ask restore "$(state work_id)" "$(state part)" 3600

**When Flux is held and factoryd does not end the move** (`held` is not
empty): after an answer `restored`, make sure that main names the old version,
then say `reverted`. After an answer `failed`, say `ended` to keep the new
version. The guard refuses the one that does not fit the data in place:

    ask reverted "$(state held)" "$(state held_part)" 0

**When the state itself is wrong** (`stopped` is `state`, `step:...` or
`held_part`): only the job may write its state, so act as its account. For
`state` and `step:...`, clear the job. The next run then reads the ask:

    kubectl --as system:serviceaccount:part-guard:part-guard -n part-guard \
      patch configmap state --type merge -p '{"data": {"job": "", "step": ""}}'

For `held_part`, set `held_part` the same way to the part of the move in
`held`.

**OpenBao does not open after a failed restore, and the new version should run
again**: its store lies in `part-guard-old` on the claim `data-openbao-0`, and
the StatefulSet is at 0. Main must name the new version.

1. In a pod that mounts the claim, delete everything beside `part-guard-old`.
2. Delete `part-guard-old/.whole`, move the rest of that directory back and
   delete it.
3. As the job's account, clear `swapping` and `swapped`, which say that the
   backup took the place of the data. Without that the guard refuses the next
   step.
4. Say `ended`. The guard scales OpenBao up and lets Flux go on:

       ask ended "$(state held)" "$(state held_part)" 0

**The database cluster**: no program restores it, because that rolls back
every database, factoryd's own with its record of the move among them. Follow
section 3 of [the runbook](../../../docs/reseed-runbook.md). The recovery
target is the restore point that `why` of the backup names.

## Tests

`sh scripts/part-guard-test/test.sh` runs the script against stubs: every
phase, a run killed after each of its writes, and a failure in every step.
The proofs on a real cluster are `bases/local/base trial part-guard PART` and
`bases/local/base trial part-guard PART OLD NEW`
([the local base](../../../bases/local/README.md)).
A part's `restore: proven` in the project file waits for that proof.

OpenBao's part needs role `part-guard` in OpenBao first: run
`scripts/openbao-config-bootstrap.sh` once, then `scripts/openbao-parts
place`, which writes the key's hash.
