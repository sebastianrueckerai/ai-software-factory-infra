# The guard of the parts

A part is a piece of the cluster that moves to a new version as one: Forgejo,
Temporal, LiteLLM, OpenBao, Postgres, its operator, the Barman plugin, Flux. A new
version can change stored data. The base layer is what all else stands on: the
nodes, the network, the disks, the database, Forgejo. A bad change of it can take
the whole cluster away. CronJob `part-guard` makes a backup before such a move or
change, and restores a part's own data when its move fails. It runs every 2
minutes, does one step per run and needs no model. Without an ask it does nothing.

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

Every backup holds three pieces for a new cluster, whatever the `part` of the ask:

| Piece | Where | Who makes it |
|---|---|---|
| A base backup of the whole database cluster, its WAL and a restore point of the same name (`part-guard-<key>-<try>`) | The database's archive in the backup bucket, 30 days | CNPG, by a `Backup` object |
| Forgejo's repositories | `forgejo-dumps/part-guard-<key>-<try>.zip` in the backup bucket, 14 days | A Job from CronJob `forgejo-dump`. A second Job gets the zip back and reads every file of it |
| etcd, the store of the cluster's own objects | `etcd-<Kubernetes>-<time>.db` on the claim `node-update/etcd-snapshots`, the newest ten | The job `node-update`, which alone reaches the nodes. It reads `job` and `key` in `part-guard/state` and answers with `snapshot_for` and `snapshot` in `node-update/state`. Neither job gets a key or a way to the internet for it |

The steps, in this order: `base` (the base backup, after a look whether the part is
fit to move), `dump` (the part's own data), `prove` (OpenBao only), `repos`, `test`,
`etcd` (wait for the snapshot, set the restore point, archive its WAL). The base
backup comes first, because a restore of the database to the time of Forgejo's dump
needs a base backup that ended before that dump. The answer `why` names the three
pieces. Nothing stops while they are made.

factoryd gives a backup 75 minutes (`PartBackupBound`), and the `deadline` of the ask
says so. Without the answer `backed-up` by then it does not merge the move.

These parts have no data of their own that the guard restores: `cilium`,
`cert-manager`, `local-path`, `talos`, `kubernetes`, `job-images`, and `base-layer`,
which stands for a change of the base layer that moves no part. Their way back is the
revert of the merge. When the cluster is too broken for it, a local session uses the
skill `cluster-rollback` of the design repository.

Beside the three pieces a part has its own backup, which the guard restores by itself:

| Part | Its own backup | What is read before it counts |
|---|---|---|
| `forgejo` | `pg_dump` of `forgejo`, and the repositories of the three pieces | Every row of the dump. Every file of the zip, and at least one repository |
| `temporal` | `pg_dump` of `temporal` and `temporal_visibility` | Every row of both dumps |
| `litellm` | `pg_dump` of `litellm` | Every row of the dump |
| `openbao` | A raft snapshot | The hashes inside it, and a throwaway OpenBao of the running image starts on it and shows the seal of the live one |
| `postgres`, `cnpg-operator`, `barman-plugin` | None | |
| `flux` | The names of the ReplicaSets that its four controllers run | Each controller is rolled out, and the admission policy lets the guard take it back |

- **Place:** the dumps and snapshots lie on volume `part-guard/backups`, in
  `<part>/<id>/`, with their SHA-256 hashes, the hash of the running Helm
  manifest and the replica counts. A volume needs no bucket key and no
  internet. It ties the job to one node: when that node is lost, the base
  backup in the bucket is what remains.
- **Forgejo's repositories** go to the backup bucket, because `forgejo-dump` and its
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

### Flux itself

Flux stores nothing, but a broken Flux cannot apply the revert of its own move.
So the guard takes its controllers back, by `kubectl rollout undo` to the
ReplicaSets of the backup, and leaves the rest of the release to the revert:

1. `hold`: suspend Flux's part `flux-system`. Main still names the new version,
   and the old controllers would apply it again. `platform` waits for it and
   keeps what it has.
2. `undo`: each controller that does not run its old ReplicaSet goes back to it.
3. `back`: all four are ready on the old ReplicaSets. When one runs the new
   version again, `undo` is repeated.
4. `answers`: the old controllers read main and take a request to reconcile
   `platform`. Only then the answer is `restored`.

After `reverted` the guard makes Flux read main and lets `flux-system` go on. It
clears `held` right then: whether the old Flux applies main is factoryd's to
judge, by the chain.
A failed way back leaves the controllers as they are and `flux-system` held.

**The kinds stay new.** The undo does not touch Flux's CustomResourceDefinitions.
The old controllers work with the new ones as long as these serve the versions
that the old ones read, which Flux's minors do for the version before. But a
release that stores a kind in a new version cannot be reverted: Kubernetes
refuses a definition without a version that is in its `status.storedVersions`.
v2.10 is such a release, for Alert and Provider. No patch release from v2.9.4 to
v2.9.6 or from v2.10.0 to v2.10.2 changed a definition.

**So a failed move over such a step has no automatic way back**, as a failed move
of Kubernetes has none. Nothing stops such a move before it starts. When it
fails, the old controllers run again on the new kinds, main names the old
version, and Flux's part `flux-system` cannot apply it. `platform` waits for it,
so no change of the platform reaches the cluster. The card asks a human, and
"By hand" below tells the way.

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

A fourth right would be wider still: whoever may patch a Deployment of Flux could
run any program as a cluster admin, and whoever may patch Flux's objects could
make it apply another source. The admission policy `part-guard-flux` takes that
away. The guard changes `spec.suspend` of Flux's parts, asks for a reconcile, and
writes into the four controllers only a template with the maker's image by its
digest and the arguments of Flux's release. A backup of `flux` tries the running
templates against that policy, so a release with a new argument stops the next
move before it starts: add the argument to the policy then.

Whoever controls this job controls the platform. So a human approves every
change of this directory (`factory/policy.yaml`) but the image in
`versions.env`, which the admission policy holds to its maker, and every change of an
object in the namespace, whichever file makes it (`risk.objects.base` there). The admission policy lets Flux's part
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

**Flux does not come back after its own move** (part `flux`, answer `failed`):
`why` names the controller. Take it back as a cluster admin:

    kubectl -n flux-system rollout history deployment/kustomize-controller
    kubectl -n flux-system rollout undo deployment/kustomize-controller --to-revision=<n>

Then ask `restore` again. When all four are ready and reconcile, the guard
answers `restored`.

**Flux's old version cannot be applied** (the card of the part `flux` says that
main holds the old version and that `flux/flux-system` failed). This names the
reason:

    kubectl -n flux-system get kustomization flux-system

When it is `status.storedVersions`, make the kinds store the old version again,
as a cluster admin. For Alert and Provider after v2.10:

    for kind in alerts providers; do
      crd=$kind.notification.toolkit.fluxcd.io
      kubectl get crd $crd -o json | jq '.spec.versions[] |= (.storage = (.name == "v1beta3"))' | kubectl replace -f -
      kubectl get $kind.v1beta3.notification.toolkit.fluxcd.io -A -o json | kubectl replace -f -
      kubectl patch crd $crd --subresource status --type merge -p '{"status": {"storedVersions": ["v1beta3"]}}'
    done
    kubectl -n flux-system annotate kustomization flux-system reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite

When `flux-system` is Ready, choose "Merge the
revert" on the card: main holds the old version already, so the card only waits
for the green chain and ends.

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
