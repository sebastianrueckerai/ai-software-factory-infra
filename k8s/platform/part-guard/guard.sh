#!/bin/sh
# Makes the backup before a part of the cluster moves and restores it when the
# move fails, one step per run; a run that dies is taken up by the next.
# README.md in this directory tells the protocol, the steps and the way by hand.
#
# ConfigMap state, the answer to factoryd: id, deadline (of the ask it
# answers), phase (backed-up, restored or failed), why. And the guard's own:
# job (backup or restore while one runs), work_id, work_deadline, part, key
# (names the job's objects), step, since (when the step began), tries and last
# (of the step: how many, and why the last one failed), refills (OpenBao's
# volume emptied again), restored (the id whose backup is back), held,
# held_part and held_since (the id whose restore suspended Flux), fetch (when
# Flux was asked to read main again), stopped (the last stop reported).
set -eu
now=$(date +%s)
STALE=86400 HELD=10800 HELM=2100 STOP=1800 READY=1200 FLUX=1800 LONGEST=3900 TRIES=3
# beside the database's own directory, on its volume
AT=/var/lib/postgresql/data/part-guard.dump
SNAP=/tmp/part-guard.snap
STORE=git.aisoftwarefactory.world/upstream/

say() { echo "$*"; }
get() { printf '%s' "$state" | jq -r --arg k "$1" '.data[$k] // ""'; }
put() { # key=value...
  patch=$(printf '%s\n' "$@" | jq -Rn '{data: ([inputs | capture("^(?<key>[^=]+)=(?<value>.*)$")] | from_entries)}')
  state=$(kubectl -n part-guard patch configmap state --type merge -p "$patch" -o json)
}
num() { get "$1" | grep . || echo 0; }
age() { echo $((now - $(num since))); }
sum() { sha256sum "$1" | cut -d' ' -f1; }
# A stop that a human must see: the run fails, which the alert "Job failed"
# files as a card. The same stop fails one run, not every run after it.
halt() { # <key> <what happened and what comes next>
  say "STOP: $2"
  [ "$(get stopped)" != "$1" ] || exit 0
  put "stopped=$1"
  exit 1
}

# --- the job's course

answer() { # <backed-up, restored or failed> <why>
  put "id=$work_id" "deadline=$work_deadline" "phase=$1" "why=$2" job= step= tries=0 last=
  say "$part: $1: $2"
}
# The end of a job that cannot be completed. A failed backup closes factoryd's
# card and changed nothing, a failed restore needs a human.
fail() { # <why>
  if [ "$job" = backup ]; then
    rm -rf "$dir.new"
    answer failed "$1"
    exit 0
  fi
  halt_part || say "the workloads of $part could not all be scaled to 0"
  answer failed "$1. The part $part is stopped and Flux is held: k8s/platform/part-guard/README.md tells the way by hand"
  exit 1
}
# Counts a try before its work, so that a killed run counts too.
attempt() {
  [ "$(num tries)" -lt $TRIES ] ||
    fail "the step $step did not succeed in $TRIES tries: $(get last | grep . || echo 'its runs were killed')"
  put "tries=$(($(num tries) + 1))"
}
trouble() { # <why>
  put "last=$1"
  [ "$(age)" -le $LONGEST ] || fail "the step $step did not succeed in $((LONGEST / 60)) minutes: $1"
  say "$part, step $step: $1. The next run tries again"
  exit 0
}
wait_for() { # <seconds this step may take> <what it waits for>
  [ "$(age)" -le "$1" ] || fail "after $(($1 / 60)) minutes the step $step still waits: $2"
  say "$part, step $step, $(($(age) / 60)) minutes so far: $2"
  exit 0
}
next() { # <step> <what happened and what comes next>
  put "step=$1" "since=$(date +%s)" tries=0 last=
  say "$part: $2"
  exit 0
}

# --- files in and out of a pod

# A copy through kubectl exec can end short with exit 0, so only equal hashes
# count.
fetch() { # <namespace> <pod> <container> <file there> <file here>
  want=$(kubectl -n "$1" exec "$2" -c "$3" -- sha256sum "$4") || return 1
  kubectl -n "$1" cp -c "$3" "$2:$4" "$5" >/dev/null || return 1
  [ -s "$5" ] && [ "$(sum "$5")" = "${want%% *}" ]
}
send() { # <namespace> <pod> <container> <file here> <file there>
  kubectl -n "$1" cp -c "$3" "$4" "$2:$5" || return 1
  have=$(kubectl -n "$1" exec "$2" -c "$3" -- sha256sum "$5") || return 1
  [ "$(sum "$4")" = "${have%% *}" ]
}

# --- Postgres

# primary: the instance that writes
find_primary() {
  primary=$(kubectl -n platform get clusters.postgresql.cnpg.io sf-cluster -o json | jq -r '.status.currentPrimary // ""') &&
    [ -n "$primary" ]
}
pg() { kubectl -n platform exec "$primary" -c postgres -- "$@"; }
sql() { pg psql -U postgres -v ON_ERROR_STOP=1 -qtAc "$1"; }

dump_db() { # <database>
  pg pg_dump -U postgres -Fc -f "$AT" "$1" || return 1
  tables=$(pg pg_restore -l "$AT" | grep -c ' TABLE DATA ') || return 1
  fetch platform "$primary" postgres "$AT" "$dir.new/$1.dump" || return 1
  pg rm -f "$AT" || return 1
  jq --arg d "$1" --argjson n "$tables" '.tables[$d] = $n' "$dir.new/backup.json" >/tmp/backup.json &&
    cp /tmp/backup.json "$dir.new/backup.json"
  say "$1: $(wc -c <"$dir.new/$1.dump") bytes, $tables tables"
}

# Into a new database beside the one that moved, so a load that fails leaves
# that one as it is.
load_db() { # <database>
  send platform "$primary" postgres "$dir/$1.dump" "$AT" || return 1
  sql "DROP DATABASE IF EXISTS \"$1_restored\" WITH (FORCE)" || return 1
  sql "CREATE DATABASE \"$1_restored\" OWNER \"$part\" TEMPLATE template0" || return 1
  pg pg_restore -U postgres --exit-on-error -d "$1_restored" "$AT" || return 1
  pg rm -f "$AT" || return 1
  tables=$(pg psql -U postgres -v ON_ERROR_STOP=1 -d "$1_restored" -qtAc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'r' AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'") || return 1
  want=$(jq -r --arg d "$1" '.tables[$d]' "$dir/backup.json")
  [ "$tables" = "$want" ] || {
    say "$1_restored has $tables tables and the backup $want"
    return 1
  }
  say "$1_restored holds the backup, $tables tables"
}
# All databases of the part change places in one transaction.
swap_dbs() {
  names="" renames=""
  for d in $databases; do
    sql "DROP DATABASE IF EXISTS \"${d}_moved\" WITH (FORCE)" || return 1
    names="$names, '$d', '${d}_restored'"
    renames="$renames ALTER DATABASE \"$d\" RENAME TO \"${d}_moved\"; ALTER DATABASE \"${d}_restored\" RENAME TO \"$d\";"
  done
  sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname IN (${names#, })" >/dev/null || return 1
  sql "$renames"
}

# --- Helm, whose history lies in the cluster and needs no Forgejo

manifest_sum() { # <revision>
  helm -n "$ns" get manifest "$part" --revision "$1" >/tmp/manifest && sum /tmp/manifest
}
# revision: the newest one with the manifest of the backup. A failed upgrade
# that Flux rolled back can have pushed the original out of the history.
find_revision() {
  want=$(jq -r .manifest "$dir/backup.json")
  revisions=$(helm -n "$ns" history "$part" -o json | jq -r 'reverse | .[].revision') || return 1
  for revision in $revisions; do
    [ "$(manifest_sum "$revision")" != "$want" ] || return 0
  done
  return 1
}
workloads() {
  kubectl -n "$ns" get deployments,statefulsets -l "app.kubernetes.io/instance=$part" -o json |
    jq -c '[.items[] | {kind: (.kind | ascii_downcase), name: .metadata.name, replicas: (.spec.replicas // 1)}]'
}
halt_part() {
  has=$(workloads)
  [ -n "$has" ] || return 1
  for w in $(printf '%s' "$has" | jq -r '.[] | "\(.kind)/\(.name)"'); do
    kubectl -n "$ns" scale "$w" --replicas=0 >/dev/null || return 1
  done
}

# --- the backup

prepare() {
  rm -rf "$dir.new"
  mkdir -p "$dir.new"
  if [ -z "$ns" ]; then
    echo '{}' >"$dir.new/backup.json"
    return
  fi
  history=$(helm -n "$ns" history "$part" -o json) || trouble "Helm gives no history of $part"
  revision=$(printf '%s' "$history" | jq -r 'last | select(.status == "deployed") | .revision')
  [ -n "$revision" ] || fail "the newest Helm revision of $part is not deployed: repair the part before it moves"
  manifest=$(manifest_sum "$revision") || trouble "Helm gives no manifest of revision $revision"
  has=$(workloads)
  [ -n "$has" ] || trouble "the workloads of $part cannot be read"
  [ "$has" != "[]" ] || fail "no Deployment or StatefulSet has the label app.kubernetes.io/instance=$part"
  jq -n --arg id "$work_id" --arg part "$part" --arg manifest "$manifest" --argjson workloads "$has" --arg repos "part-guard-$key" \
    '{id: $id, part: $part, manifest: $manifest, workloads: $workloads, repos: $repos, tables: {}}' >"$dir.new/backup.json"
}

dump() {
  attempt
  prepare
  if [ "$part" = openbao ]; then
    save_openbao || trouble "OpenBao gave no sound snapshot"
  elif [ -n "$databases" ]; then
    find_primary || trouble "sf-cluster names no primary"
    # shellcheck disable=SC2086 # one word per database
    list=$(printf "'%s'," $databases)
    need=$(sql "SELECT (sum(pg_database_size(datname)) / 1024)::bigint FROM pg_database WHERE datname IN (${list%,})") ||
      trouble "Postgres does not answer"
    free=$(df -Pk /backups | awk 'NR == 2 {print $4}')
    [ "$free" -gt "$need" ] || fail "the backup volume has $free KiB free and the databases of $part hold $need"
    for d in $databases; do
      dump_db "$d" || trouble "the dump of the database $d failed"
    done
  fi
  (cd "$dir.new" && sha256sum ./* >/tmp/sums && cp /tmp/sums SHA256SUMS)
  if [ "$part" = forgejo ]; then
    next repos "the database is dumped, the next run dumps the repositories"
  fi
  next base "the data is dumped, the next run makes the base backup of the database cluster"
}

# job_is: missing, running, complete or failed
look_job() { # <name>
  found=$(kubectl -n forgejo get job "$1" --ignore-not-found -o json) || trouble "the Job $1 cannot be read"
  job_is=$(printf '%s' "${found:-null}" | jq -r 'if . == null then "missing"
    else ([.status.conditions[]? | select(.status == "True") | .type]
      | if index("Complete") then "complete" elif index("Failed") then "failed" else "running" end) end')
}
# An object that failed stays as evidence, and the next try has its own name.
again() { # <what failed>
  [ $(($(num tries) + 1)) -lt $TRIES ] || fail "$1 failed $TRIES times"
  put "tries=$(($(num tries) + 1))" "since=$now"
  say "$part, step $step: $1 failed: the next run starts another one"
  exit 0
}

dump_repos() {
  name=part-guard-dump-$key-$(num tries)
  look_job "$name"
  case $job_is in
    missing)
      kubectl -n forgejo get cronjob forgejo-dump -o json |
        jq --arg name "$name" --arg dump "part-guard-$key" '{apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "forgejo"},
          spec: (.spec.jobTemplate.spec | .template.spec.containers[0].env += [{name: "DUMP", value: $dump}])}' |
        kubectl create -f - >/dev/null || trouble "the Job $name was not made"
      say "forgejo: the Job $name dumps the repositories into the bucket"
      ;;
    failed) again "the Job forgejo/$name" ;;
    complete) next base "the repositories are in the bucket as forgejo-dumps/part-guard-$key.zip, the next run makes the base backup of the database cluster" ;;
    *) say "forgejo: the Job $name still dumps the repositories" ;;
  esac
}

# The last resort beside the part's own backup, which a human restores.
base_backup() {
  name=part-guard-$key-$(num tries)
  found=$(kubectl -n platform get backups.postgresql.cnpg.io "$name" --ignore-not-found -o json) || trouble "the Backup $name cannot be read"
  case $(printf '%s' "${found:-null}" | jq -r 'if . == null then "missing" else .status.phase // "" end') in
    missing)
      kubectl create -f - >/dev/null <<YAML || trouble "the Backup $name was not made"
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: $name, namespace: platform}
spec:
  cluster: {name: sf-cluster}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
YAML
      say "$part: the Backup platform/$name runs"
      exit 0
      ;;
    failed) again "the Backup platform/$name" ;;
    completed) ;;
    *)
      say "$part: the Backup platform/$name still runs"
      exit 0
      ;;
  esac
  find_primary || trouble "sf-cluster names no primary"
  wal=$(sql "SELECT pg_walfile_name(pg_create_restore_point('$name'))") || trouble "Postgres does not answer"
  sql "SELECT pg_switch_wal()" >/dev/null || trouble "Postgres did not switch its WAL file"
  waited=0
  until [ "$(sql "SELECT last_archived_wal COLLATE \"C\" >= '$wal' FROM pg_stat_archiver")" = t ]; do
    waited=$((waited + 1))
    [ $waited -lt 30 ] || trouble "the WAL file $wal is not in the archive after 5 minutes"
    sleep 10
  done
  # a run that died after the move finds no new one
  if [ -d "$dir.new" ]; then
    rm -rf "$dir"
    mv "$dir.new" "$dir"
    touch "$dir"
  fi
  # shellcheck disable=SC2012 # the names are ids that this script checked
  ls -1t "/backups/$part" | tail -n +3 | while read -r old; do rm -rf "/backups/$part/$old"; done
  answer backed-up "the backup of $part stands, and so does the base backup $name of the database cluster with its WAL up to $wal"
}

# --- the restore

suspended() { # <kind> <namespace> <name> <true or false>
  # the field manager's name: Flux takes back what one named kubectl set
  kubectl -n "$2" patch "$1" "$3" --type merge --field-manager=part-guard -p "{\"spec\": {\"suspend\": $4}}" >/dev/null
}
hold_flux() {
  put "held=$work_id" "held_part=$part" "held_since=$now" fetch=
  suspended kustomization flux-system platform true || trouble "Flux's part platform was not suspended"
  suspended helmrelease "$ns" "$part" true || trouble "the HelmRelease $part was not suspended"
  # a running upgrade goes on under a suspended HelmRelease and would start
  # the part in the middle of the restore; one that a dead controller left
  # stays pending for good
  phase=$(helm -n "$ns" status "$part" -o json | jq -r .info.status)
  [ -n "$phase" ] || trouble "Helm gives no status of $part"
  case $phase in pending-*)
    [ "$(age)" -gt $HELM ] || {
      say "$part: Flux is held, and Helm still works on the release ($phase): the next run looks again"
      exit 0
    }
    ;;
  esac
  next stop "Flux is held, the next run stops the part"
}

stop_part() {
  halt_part || trouble "the workloads of $part were not scaled to 0"
  # a migration of the new version may still run
  kubectl -n "$ns" delete jobs -l "app.kubernetes.io/instance=$part" --ignore-not-found --wait=false >/dev/null
  # LiteLLM's own grace is 25 minutes
  kubectl -n "$ns" delete pods -l "app.kubernetes.io/instance=$part" --ignore-not-found --wait=false --grace-period=30 >/dev/null
  waited=0
  while :; do
    left=$(kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$part" -o json) || trouble "the pods of $part cannot be read"
    left=$(printf '%s' "$left" | jq -r '[.items[].metadata.name] | join(", ")')
    [ -n "$left" ] || break
    waited=$((waited + 1))
    [ $waited -lt 12 ] || wait_for $STOP "these pods still end: $left"
    sleep 10
  done
  if [ "$part" = openbao ]; then next wipe "it is stopped, the next run empties its volume"; fi
  next load "it is stopped, the next run loads its databases"
}

load() {
  attempt
  find_primary || trouble "sf-cluster names no primary"
  for d in $databases; do
    load_db "$d" || trouble "the database $d was not loaded"
  done
  swap_dbs || trouble "the loaded databases did not take their places"
  if [ "$part" = forgejo ]; then next repos "the database of the backup is in place, the next run puts the repositories back"; fi
  next start "the databases of the backup are in place, the next run starts the old version"
}

restore_repos() {
  name=part-guard-repos-$key-$(num tries)
  look_job "$name"
  case $job_is in
    missing)
      claim=$(kubectl -n forgejo get deployment forgejo -o json | jq -r '.spec.template.spec.volumes[] | select(.name == "data") | .persistentVolumeClaim.claimName')
      image=$(kubectl -n part-guard get pod "$POD_NAME" -o json | jq -r '.spec.containers[0].image')
      [ -n "$claim" ] && [ -n "$image" ] || trouble "the volume of Forgejo or the image of this pod was not found"
      # the upload's own login and bucket. Its image comes from its upstream:
      # Forgejo, which serves the copy, is down.
      kubectl -n forgejo get cronjob forgejo-dump -o json |
        jq --arg name "$name" --arg dump "$(jq -r .repos "$dir/backup.json")" --arg claim "$claim" --arg image "$image" --arg key "$key" \
          --arg store "$STORE" --rawfile swap /scripts/repos.py '
          .spec.jobTemplate.spec.template.spec.containers[0] as $upload
          | {apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "forgejo"}, spec: {
              backoffLimit: 0, activeDeadlineSeconds: 3600, ttlSecondsAfterFinished: 86400, template: {spec: {
                automountServiceAccountToken: false, restartPolicy: "Never", priorityClassName: "factory-platform",
                initContainers: [$upload + {name: "fetch", image: ($upload.image | ltrimstr($store)),
                  env: ($upload.env + [{name: "DUMP", value: $dump}]),
                  args: ["aws s3 cp --only-show-errors \"s3://$BUCKET/forgejo-dumps/$DUMP.zip\" /dump/forgejo-dump.zip"]}],
                containers: [{name: "swap", image: $image, command: ["python3", "-c", $swap, $key],
                  securityContext: $upload.securityContext,
                  volumeMounts: [{name: "dump", mountPath: "/dump"}, {name: "data", mountPath: "/data"}]}],
                volumes: [{name: "dump", emptyDir: {}}, {name: "data", persistentVolumeClaim: {claimName: $claim}}]}}}}' |
        kubectl create -f - >/dev/null || trouble "the Job $name was not made"
      say "forgejo: the Job $name puts the repositories of the dump back"
      ;;
    failed) again "the Job forgejo/$name" ;;
    complete) next start "the repositories of the backup are in place, the next run starts the old version" ;;
    *) wait_for 3900 "the Job forgejo/$name puts the repositories back" ;;
  esac
}

# After the data: a rollback starts the pods, and the old version must not
# meet the new data.
start_part() {
  attempt
  find_revision || trouble "Helm's history of $part holds no revision like the one of the backup"
  helm -n "$ns" rollback "$part" "$revision" --no-hooks || trouble "helm rollback to revision $revision failed"
  # a chart that names no replica count leaves the 0
  jq -r '.workloads[] | "\(.kind)/\(.name) \(.replicas)"' "$dir/backup.json" >/tmp/workloads
  while read -r w replicas; do
    kubectl -n "$ns" scale "$w" --replicas="$replicas" >/dev/null </dev/null || trouble "$w was not scaled to $replicas"
  done </tmp/workloads
  if [ "$part" = openbao ]; then next fill "revision $revision runs again on an empty volume, the next run restores the snapshot"; fi
  next check "revision $revision runs again on the data of the backup, the next run checks that it answers"
}

check() {
  live=$(kubectl -n "$ns" get deployments,statefulsets -l "app.kubernetes.io/instance=$part" -o json) || trouble "the workloads of $part cannot be read"
  bad=$(printf '%s' "$live" | jq -r --slurpfile b "$dir/backup.json" '[.items[] | {key: "\(.kind | ascii_downcase)/\(.metadata.name)", value: .}] | from_entries as $live
    | [$b[0].workloads[] | "\(.kind)/\(.name)" as $w | $live[$w] as $l
        | select($l == null or ($l.status.observedGeneration // 0) < ($l.metadata.generation // 0)
            or ($l.status.updatedReplicas // 0) < .replicas or ($l.status.readyReplicas // 0) < .replicas) | $w]
    | join(", ")')
  [ -z "$bad" ] || wait_for $READY "not ready: $bad"
  attempt
  if [ "$part" = forgejo ]; then
    for c in hooks enable-push-options; do
      kubectl -n forgejo exec deploy/forgejo -c forgejo -- forgejo doctor check --run $c --fix >/tmp/doctor 2>&1 ||
        trouble "forgejo doctor --run $c failed: $(tail -1 /tmp/doctor)"
    done
    kubectl -n forgejo exec deploy/forgejo -c forgejo -- sh -c 'rm -rf /data/git/gitea-repositories.moved /data/git/gitea-repositories/.part-guard' ||
      trouble "the repositories of the new version were not deleted"
  fi
  if [ "$part" = openbao ]; then
    # the role lies in the snapshot alone
    with_login ':' || trouble "OpenBao is open and refuses the login of part-guard"
  fi
  if [ -n "$databases" ]; then
    find_primary || trouble "sf-cluster names no primary"
    for d in $databases; do
      sql "DROP DATABASE IF EXISTS \"${d}_moved\" WITH (FORCE)" || trouble "the database ${d}_moved was not deleted"
    done
  fi
  put "restored=$work_id"
  answer restored "$part runs its old version on the data of the backup, and Flux is held until main holds the old version"
}

# --- OpenBao, by exec: port 8200 needs no further client (openbao/unseal.yaml)

in_bao() { # <script>, stdin on its stdin
  kubectl -n platform exec -i openbao-0 -- sh -c "$1"
}
with_login() { # <script>
  in_bao "IFS= read -r jwt; BAO_TOKEN=\$(printf %s \"\$jwt\" | bao write -field=token auth/kubernetes/login role=part-guard jwt=-) || exit 1
export BAO_TOKEN; $1" </var/run/secrets/openbao/token
}
save_openbao() {
  with_login "bao operator raft snapshot save $SNAP >/dev/null" || return 1
  fetch platform openbao-0 "" $SNAP "$dir.new/openbao.snap" || return 1
  in_bao "rm -f $SNAP" </dev/null || return 1
  # a snapshot carries the hashes of its own files
  rm -rf /tmp/snap
  mkdir /tmp/snap
  tar -xzf "$dir.new/openbao.snap" -C /tmp/snap || return 1
  (cd /tmp/snap && [ -s state.bin ] && sha256sum -c SHA256SUMS >/dev/null) || return 1
  say "openbao: snapshot of $(wc -c <"$dir.new/openbao.snap") bytes"
}
wipe() {
  sound || fail "the snapshot on the backup volume is damaged"
  waited=0
  while :; do
    claim=$(kubectl -n platform get persistentvolumeclaim data-openbao-0 --ignore-not-found -o json) || trouble "OpenBao's claim cannot be read"
    [ -n "$claim" ] || break
    [ $waited -gt 0 ] || kubectl -n platform delete persistentvolumeclaim data-openbao-0 --wait=false >/dev/null || trouble "OpenBao's claim was not deleted"
    waited=$((waited + 1))
    [ $waited -lt 12 ] || wait_for $STOP "the claim data-openbao-0 is still there"
    sleep 10
  done
  next start "its volume is gone, the next run starts the old version on an empty one"
}
# In one run from the throwaway key to the snapshot: the key lives in this
# run's memory alone, so a run that died here leaves an OpenBao that nobody
# can open, and the volume is emptied again.
fill() {
  answered=$(in_bao 'bao status -format=json' </dev/null 2>/dev/null) || true
  initialized=$(printf '%s' "$answered" | jq -r '.initialized | tostring' 2>/dev/null) || true
  case $initialized in
    false) ;;
    true)
      [ "$(num refills)" -lt $TRIES ] || fail "the snapshot was not restored in $TRIES tries: $(get last)"
      put "refills=$(($(num refills) + 1))" step=stop "since=$now" tries=0
      say "openbao: a run ended before the snapshot was in: the next ones empty the volume and start over"
      exit 0
      ;;
    *) wait_for $READY "openbao-0 does not answer" ;;
  esac
  attempt
  init=$(in_bao 'bao operator init -key-shares=1 -key-threshold=1 -format=json' </dev/null) || trouble "OpenBao was not initialised"
  printf '%s' "$init" | jq -r '.unseal_keys_b64[0]' | in_bao 'IFS= read -r k; printf %s "$k" | bao write sys/unseal key=- >/dev/null' ||
    trouble "OpenBao did not take its throwaway key"
  send platform openbao-0 "" "$dir/openbao.snap" $SNAP || trouble "the snapshot did not reach openbao-0 whole"
  # refused until the new raft has its leader
  printf '%s' "$init" | jq -r .root_token | in_bao "IFS= read -r BAO_TOKEN; export BAO_TOKEN; n=0
until bao operator raft snapshot restore -force $SNAP; do n=\$((n + 1)); [ \$n -lt 12 ] || exit 1; sleep 5; done" ||
    trouble "OpenBao did not take the snapshot"
  kubectl -n platform delete pod openbao-0 --wait=false >/dev/null || trouble "openbao-0 did not start again"
  next check "the snapshot is restored, the next run checks that the nodes opened it"
}

# --- Flux goes on, once main holds what the cluster should run

release_flux() {
  part=$(get held_part) at=$(get fetch)
  facts
  if [ -z "$at" ]; then
    kubectl -n flux-system patch gitrepository flux-system --type merge --field-manager=part-guard \
      -p "{\"metadata\": {\"annotations\": {\"reconcile.fluxcd.io/requestedAt\": \"$now\"}}}" >/dev/null
    put "fetch=$now"
    say "the move of $part is over: Flux reads main again, the next run lets it go on"
    exit 0
  fi
  source=$(kubectl -n flux-system get gitrepository flux-system -o json)
  revision=$(printf '%s' "$source" | jq -r --arg at "$at" 'select(.status.lastHandledReconcileAt == $at)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .status.artifact.revision')
  what="Flux has not read main since"
  if [ -n "$revision" ]; then
    suspended kustomization flux-system platform false
    # The HelmRelease goes on only after the applied revision changed it and
    # its chart's source, or it would install the new version again. Its
    # suspension keeps the part platform from Ready, so the running health
    # check, which follows the apply, counts too.
    chart=$(kubectl -n flux-system get ocirepository "$part" --ignore-not-found -o json)
    applied=$(kubectl -n flux-system get kustomization platform -o json | jq -r --arg r "$revision" --argjson chart "${chart:-null}" '
      (.status.lastAppliedRevision == $r or any(.status.conditions[]?; (.message // "") | test("health check"; "i") and contains($r)))
      and ($chart == null or ($chart.metadata.generation == $chart.status.observedGeneration
        and any($chart.status.conditions[]?; .type == "Ready" and .status == "True")))')
    if [ "$applied" = true ]; then
      suspended helmrelease "$ns" "$part" false
      put held= held_part= fetch= stopped=
      say "$part: Flux applied $revision and runs again"
      exit 0
    fi
    what="Flux's part platform has not applied $revision"
  fi
  [ $((now - at)) -le $FLUX ] ||
    halt "flux:$at" "$what, 30 minutes after the move of $part ended: its HelmRelease stays suspended, and the job goes on by itself when Flux is there"
  say "$what: the next run looks again"
}

# --- one run

# ns and databases of the part; none for the parts of the database cluster
facts() {
  ns="" databases=""
  case $part in
    forgejo) ns=forgejo databases=forgejo ;;
    temporal) ns=platform databases="temporal temporal_visibility" ;;
    litellm) ns=platform databases=litellm ;;
    openbao) ns=platform ;;
    postgres | cnpg-operator | barman-plugin) ;;
    *) return 1 ;;
  esac
}
sound() { (cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1); }

begin() { # <backup or restore> <first step>
  job=$1 step=$2 work_id=$ask_id work_deadline=$ask_deadline part=$ask_part
  key=$(printf '%s %s' "$ask_id" "$ask_deadline" | sha256sum | cut -c1-12)
  dir=/backups/$part/$work_id
  put "job=$job" "step=$step" "work_id=$work_id" "work_deadline=$work_deadline" "part=$part" "key=$key" "since=$now" tries=0 last= refills=0 stopped=
}
# A job that cannot begin. As in fail, only a restore needs a human.
refuse() { # <why>
  work_id=$ask_id work_deadline=$ask_deadline part=$ask_part
  answer failed "$1. Nothing was changed"
  [ "$ask_phase" != backup ] || exit 0
  exit 1
}
begin_restore() {
  part=$ask_part dir=/backups/$ask_part/$ask_id
  facts || refuse "part-guard knows no part $ask_part"
  [ -n "$ns" ] || refuse "the restore of the database cluster is a human's (docs/reseed-runbook.md, section 3): it rolls back every database"
  [ "$(jq -r .id "$dir/backup.json" 2>/dev/null)" = "$ask_id" ] || refuse "there is no backup of $ask_part for the move $ask_id"
  sound || refuse "the backup of $ask_part for the move $ask_id is damaged"
  find_revision || refuse "Helm's history of $ask_part holds no revision like the one of the backup"
  begin restore hold
  hold_flux
}

work() {
  dir=/backups/$part/$work_id
  facts
  case $job:$step in
    backup:dump) dump ;;
    backup:repos) dump_repos ;;
    backup:base) base_backup ;;
    restore:hold) hold_flux ;;
    restore:stop) stop_part ;;
    restore:wipe) wipe ;;
    restore:load) load ;;
    restore:repos) restore_repos ;;
    restore:start) start_part ;;
    restore:fill) fill ;;
    restore:check) check ;;
    *) halt "step:$job:$step" "ConfigMap state names the unknown step '$job:$step': README.md tells how to clear it" ;;
  esac
}

# The lock is held by a pod's UID and is free once that pod no longer runs.
# replace carries the resourceVersion, so of two runs that saw it free one wins.
lease=$(kubectl -n part-guard get lease part-guard -o json)
holder=$(printf '%s' "$lease" | jq -r '.spec.holderIdentity // ""')
running=$(kubectl -n part-guard get pods -o json | jq -r --arg u "$holder" '.items[]
  | select(.metadata.uid == $u and .status.phase == "Running" and .metadata.deletionTimestamp == null) | .metadata.name')
[ -z "$running" ] || [ "$holder" = "$POD_UID" ] || {
  say "the run $running is at work: this one ends"; exit 0
}
printf '%s' "$lease" | jq --arg u "$POD_UID" '.spec.holderIdentity = $u' | kubectl replace -f - >/dev/null || {
  say "another run took the lock first: this one ends"; exit 0
}

state=$(kubectl -n part-guard get configmap state -o json)
ask=$(kubectl -n factory get configmap part-move --ignore-not-found -o json)
asked() { printf '%s' "${ask:-null}" | jq -r --arg k "$1" '.data[$k] // ""'; }
ask_id=$(asked id) ask_part=$(asked part) ask_phase=$(asked phase) ask_deadline=$(asked deadline)
until=$(jq -rn --arg d "$ask_deadline" '$d | fromdateiso8601? // empty')
job=$(get job) step=$(get step) part=$(get part) key=$(get key) work_id=$(get work_id) work_deadline=$(get work_deadline)

if [ "$job" = backup ]; then
  dir=/backups/$part/$work_id
  if [ "$ask_id $ask_phase $ask_deadline" != "$work_id backup $work_deadline" ]; then
    rm -rf "$dir.new"
    put job= step=
    say "$part: factoryd no longer asks for the backup of $work_id: it is dropped, the next run reads the ask"
    exit 0
  fi
  [ "$now" -lt "$until" ] || fail "the backup was not ready at its deadline: it stood at the step $step $(get last)"
  work
  exit 0
fi
if [ "$job" = restore ]; then
  # A restore that began goes to its end, whatever the ask says by then:
  # factoryd can ask for the one that the guard began by itself.
  if [ "$ask_id" = "$work_id" ] && [ "$ask_deadline" != "$work_deadline" ]; then
    case $ask_phase in merge | restore)
      work_deadline=$ask_deadline
      put "work_deadline=$work_deadline"
      ;;
    esac
  fi
  work
  exit 0
fi

held=$(get held)
case $ask_phase in
  "")
    say "factoryd asks nothing"; exit 0
    ;;
  reverted | ended)
    [ -n "$held" ] || {
      say "the move of $ask_part is over ($ask_phase): nothing to do"; exit 0
    }
    [ "$held" = "$ask_id" ] ||
      halt "held:$held" "Flux is held for the move $held of $(get held_part), and factoryd ended the move $ask_id: README.md tells how to let Flux go on"
    release_flux
    exit 0
    ;;
  backup | merge | restore) ;;
  *) halt "ask:$ask_id:$ask_phase" "factory/part-move names the unknown phase '$ask_phase': nothing is done" ;;
esac
# the id names a directory
printf '%s\n' "$ask_id" | grep -qxE '[A-Za-z0-9][A-Za-z0-9._-]{0,62}' && [ -n "$until" ] ||
  halt "ask:$ask_id:$ask_deadline" "factory/part-move names the id '$ask_id' and the deadline '$ask_deadline', which this job cannot read: nothing is done"

if [ "$(get id) $(get deadline)" = "$ask_id $ask_deadline" ]; then
  [ -z "$held" ] || [ $((now - $(num held_since))) -le $HELD ] ||
    halt "held:$held" "Flux is held for 3 hours since the restore of $ask_part and factoryd did not say that main holds the old version: a change of k8s/platform reaches the cluster only when it does (README.md)"
  say "the ask $ask_phase of $ask_id is answered: $(get phase)"
  exit 0
fi

case $ask_phase in
  backup)
    [ "$now" -lt "$until" ] || {
      say "the ask for a backup of $ask_part ended at $ask_deadline: it is stale and ignored"; exit 0
    }
    part=$ask_part
    facts || refuse "part-guard knows no part $ask_part"
    [ -z "$held" ] || refuse "Flux is still held for the move $held of $(get held_part)"
    put restored=
    begin backup dump
    work
    ;;
  merge)
    [ "$now" -ge "$until" ] || {
      say "$ask_part moves: without a verdict its backup is restored at $ask_deadline"; exit 0
    }
    [ "$now" -lt $((until + STALE)) ] ||
      halt "stale:$ask_id" "the verdict on $ask_part was due at $ask_deadline, more than a day ago: the ask is stale and ignored, the part stays as it is"
    say "no verdict on $ask_part came until $ask_deadline: its backup is restored"
    begin_restore
    ;;
  restore)
    if [ "$(get restored)" = "$ask_id" ]; then
      work_id=$ask_id work_deadline=$ask_deadline part=$ask_part
      answer restored "the backup of $ask_part is back since an earlier ask, and Flux is held until main holds the old version"
      exit 0
    fi
    [ "$now" -lt $((until + STALE)) ] || {
      say "the ask for a restore of $ask_part ended at $ask_deadline, more than a day ago: it is stale and ignored"; exit 0
    }
    begin_restore
    ;;
esac
