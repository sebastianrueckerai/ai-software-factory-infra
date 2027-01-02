#!/bin/sh
# Makes the backup before a change of the base layer or of a part that stores
# data, and restores the part's when its move fails, one step per run; a run that
# dies is taken up by the next.
# README.md in this directory tells the protocol, the steps and the way by hand.
#
# ConfigMap state, the answer to factoryd: id, deadline (of the ask it
# answers), phase (backed-up, restored or failed), why. And touched: the id
# whose restore passed the scale to 0, or is about to. factoryd reads it
# (README.md, "The rule for factoryd"). The guard's own: answered (the phase of
# the ask it answered), job (backup or restore while one runs), work_id,
# work_deadline, work_phase, part, key (names the job's objects), step, since
# (when the step began), tries and last (of the step: how many, and why the
# last one failed), base (the base backup of the database cluster), round (of an
# object that failed and is made again), refills (OpenBao's volume emptied again),
# replicas (the counts before the scale to 0), swapping (the id whose backup is
# taking the place of the live data, written before the change: a run that dies
# in it must not leave a doubt),
# swapped (the id whose backup is in that place, written after all of it is),
# restored (the id whose restore ended), held, held_part and held_since (the id
# whose restore suspended Flux), let_go (Flux may go on), fetch (when Flux was
# asked to read main again), stopped (the stop that stands, empty when none
# does: factoryd takes it for a guard that waits for a human). For the part flux
# replicas is [] once its controllers go back, and asked is when the old ones
# were told to reconcile.
set -eu
now=$(date +%s)
STALE=86400 HELD=10800 HELM=2100 STOP=1800 READY=1200 FLUX=1800 LONGEST=3900 TRIES=3
RESERVE=1048576 # KiB that stay free on a database's volume
BACKUPS=/backups
PGROOT=/var/lib/postgresql/data # the volume, beside the database's own directory
SNAP=/tmp/part-guard.snap
STORE=git.aisoftwarefactory.world/upstream/
CONTROLLERS="source-controller kustomize-controller helm-controller notification-controller"
ID='\A[A-Za-z0-9][A-Za-z0-9-]{0,62}\z'

say() { echo "$*"; }
get() { printf '%s' "$state" | jq -r --arg k "$1" '.data[$k] // ""'; }
# Every value is an argument of jq, so none can add a key. A key never starts
# with a dash, so none is an option either.
put() { # key=value...
  patch=$(jq -nc '{data: ($ARGS.positional | map(index("=") as $i | {key: .[:$i], value: (.[$i + 1:] | gsub("[\\x00-\\x1f\\x7f]"; " "))}) | from_entries)}' --args "$@")
  state=$(kubectl -n part-guard patch configmap state --type merge -p "$patch" -o json)
}
matches() { jq -en --arg v "$1" --arg p "$2" '$v | test($p)' >/dev/null; }
num() { printf '%s' "$state" | jq -r --arg k "$1" '.data[$k] // "" | if test("\\A[0-9]{1,12}\\z") then . else "0" end'; }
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
# Whether the cause of the stop that is in the state is still there. Every run
# asks once, before its work, so no path has to remember to take a stop back.
stands() {
  stop=$(get stopped)
  case $stop in
    state) ! known_job ;;
    step:*) [ "$stop" = "step:$job:$step" ] ;;
    ask:*) [ -n "$wrong" ] ;;
    held_part) [ -n "$held" ] && ! (part=$(get held_part) && facts) ;;
    held:*:*) [ "$stop:$ask_phase" = "held:$held:$ask_id:ended" ] || [ "$stop:$ask_phase" = "held:$held:$ask_id:reverted" ] ;;
    held:*) [ "$stop" = "held:$held" ] && [ "$(get let_go)" != yes ] ;;
    flux:*) [ "$stop" = "flux:$(get fetch)" ] ;;
    stale:*) [ "$stop:$ask_phase" = "stale:$ask_id:merge" ] && [ "$now" -ge $((until + STALE)) ] ;;
    *) false ;;
  esac
}

# --- the job's course

answer() { # <backed-up, restored or failed> <why> [<more of the state>...]
  said=$1 why=$2
  shift 2
  put "id=$work_id" "deadline=$work_deadline" "answered=$work_phase" "phase=$said" "why=$why" job= step= tries=0 last= "$@"
  say "$part: $said: $why"
}
# The end of a job that cannot be completed. A failed backup closes factoryd's
# card and changed nothing, a failed restore needs a human. Before the scale to
# 0 a restore has touched nothing: the part runs on and Flux goes on.
fail() { # <why>
  if [ "$job" = backup ]; then
    rm -rf "${dir:?}.new"
    rm_dumps || true
    answer failed "$1"
    exit 0
  fi
  if [ -z "$(get replicas)" ]; then
    answer failed "$1. The restore touched nothing: $part runs on as it is" touched= let_go=yes
    exit 1
  fi
  [ "$part" != flux ] || {
    answer failed "$1. Flux's part flux-system is held and its controllers stay as they are: k8s/platform/part-guard/README.md tells the way by hand"
    exit 1
  }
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
next() { # <step> <what happened and what comes next> [<more of the state>...]
  to=$1 what=$2
  shift 2
  put "step=$to" "since=$(date +%s)" tries=0 round=0 last= "$@"
  say "$part: $what"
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
  cluster=$(kubectl -n platform get clusters.postgresql.cnpg.io sf-cluster -o json) || return 1
  primary=$(printf '%s' "$cluster" | jq -r '.status.currentPrimary // ""')
  matches "$primary" '\Asf-cluster-[0-9]+\z'
}
pg() { kubectl -n platform exec "$primary" -c postgres -- "$@"; }
sql() { pg psql -U postgres -v ON_ERROR_STOP=1 -qtAc "$1"; }
exists_db() { [ "$(sql "SELECT count(*) FROM pg_database WHERE datname = '$1'")" = 1 ]; }
# A name per try: a pg_dump that outlived its killed run writes into its own
# file, which these lines unlink.
at() { echo "$PGROOT/part-guard-$key-$1.dump"; }
rm_dumps() {
  [ -n "$databases" ] || return 0
  find_primary || return 1
  pg rm -f "$(at 1)" "$(at 2)" "$(at 3)"
}
# A full volume stops every database of the instance, so each instance that is
# up needs the room: a load reaches the replicas too.
room() { # <KiB>
  for i in $(printf '%s' "$cluster" | jq -r '.status.instancesStatus.healthy // [.status.currentPrimary] | .[]'); do
    free=$(kubectl -n platform exec "$i" -c postgres -- df -Pk "$PGROOT") || trouble "the volume of $i does not tell its room"
    free=$(printf '%s\n' "$free" | awk 'NR == 2 {print $4}')
    [ "$free" -gt $(($1 + RESERVE)) ] || fail "the volume of $i has $free KiB free, and this needs $1 beside $RESERVE that stay free"
  done
}

dump_db() { # <database>
  file=$(at "$(num tries)")
  pg pg_dump -U postgres -Fc -f "$file" "$1" || return 1
  tables=$(pg pg_restore -l "$file") || return 1
  tables=$(printf '%s\n' "$tables" | grep -c ' TABLE DATA ') || return 1
  # reads and unpacks every row, which the list above does not
  pg pg_restore -f /dev/null "$file" || return 1
  fetch platform "$primary" postgres "$file" "$dir.new/$1.dump" || return 1
  kib=$(sql "SELECT (pg_database_size('$1') / 1024)::bigint") || return 1
  jq --arg d "$1" --argjson n "$tables" --argjson k "$kib" '.tables[$d] = $n | .kib[$d] = $k' "$dir.new/backup.json" >/tmp/backup.json || return 1
  cp /tmp/backup.json "$dir.new/backup.json"
  say "$1: $(wc -c <"$dir.new/$1.dump") bytes, $tables tables"
}

# Into a new database beside the live one, while the part still runs.
load_db() { # <database>
  file=$(at "$(num tries)")
  send platform "$primary" postgres "$dir/$1.dump" "$file" || return 1
  sql "DROP DATABASE IF EXISTS \"$1_restored\" WITH (FORCE)" || return 1
  sql "CREATE DATABASE \"$1_restored\" OWNER \"$part\" TEMPLATE template0" || return 1
  pg pg_restore -U postgres --exit-on-error -d "$1_restored" "$file" || return 1
  tables=$(pg psql -U postgres -v ON_ERROR_STOP=1 -d "$1_restored" -qtAc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'r' AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'") || return 1
  want=$(jq -r --arg d "$1" '.tables[$d]' "$dir/backup.json")
  [ "$tables" = "$want" ] || {
    say "$1_restored has $tables tables and the backup $want"
    return 1
  }
  say "$1_restored holds the backup, $tables tables"
}
# All databases of the part change places in one transaction. load took every
# older <name>_moved away, so one that exists is this restore's: it holds the
# data of the new version and stays, whatever is tried again.
swap_dbs() {
  names="" renames="" loaded=0 all=0
  for d in $databases; do
    all=$((all + 1))
    names="$names, '$d', '${d}_restored'"
    ! exists_db "${d}_restored" || loaded=$((loaded + 1))
  done
  if [ $loaded = 0 ]; then
    for d in $databases; do exists_db "$d" && exists_db "${d}_moved" || return 1; done
    say "the databases changed places in an earlier run"
    return 0
  fi
  [ $loaded = $all ] || return 1
  for d in $databases; do
    if exists_db "${d}_moved"; then
      sql "DROP DATABASE IF EXISTS \"$d\" WITH (FORCE)" || return 1
    else
      renames="$renames ALTER DATABASE \"$d\" RENAME TO \"${d}_moved\";"
    fi
    renames="$renames ALTER DATABASE \"${d}_restored\" RENAME TO \"$d\";"
  done
  sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname IN (${names#, })" >/dev/null || return 1
  sql "$renames"
}
drop_dbs() { # <suffix>
  [ -n "$databases" ] || return 0
  find_primary || return 1
  for copy in $databases; do sql "DROP DATABASE IF EXISTS \"$copy$1\" WITH (FORCE)" || return 1; done
}

# --- Helm, whose history lies in the cluster and needs no Forgejo

manifest_sum() { # <revision>
  helm -n "$ns" get manifest "$part" --revision "$1" >/tmp/manifest && sum /tmp/manifest
}
# revision: the newest one with the manifest of the backup, empty for none. A
# failed upgrade that Flux rolled back can have pushed the original out of the
# history. Fails when Helm does not answer.
find_revision() {
  wanted=$(jq -r .manifest "$dir/backup.json")
  history=$(helm -n "$ns" history "$part" -o json) || return 1
  for revision in $(printf '%s' "$history" | jq -r 'reverse | .[].revision | numbers'); do
    has=$(manifest_sum "$revision") || return 1
    [ "$has" != "$wanted" ] || return 0
  done
  revision=""
}
# A running upgrade goes on under a suspended HelmRelease and would start the
# part in the middle of the restore. One that a dead controller left stays
# pending for good.
settled() {
  release=$(helm -n "$ns" status "$part" -o json) || trouble "Helm gives no status of $part"
  release=$(printf '%s' "$release" | jq -r '.info.status // ""')
  case $release in
    "") trouble "Helm gives no status of $part" ;;
    pending-*)
      [ $((now - $(num held_since))) -gt $HELM ] || {
        say "$part: Flux is held, and Helm still works on the release ($release): the next run looks again"
        exit 0
      }
      ;;
  esac
}
workloads() {
  found=$(kubectl -n "$ns" get deployments,statefulsets -l "app.kubernetes.io/instance=$part" -o json) || return 1
  printf '%s' "$found" | jq -c '[.items[] | {kind: (.kind | ascii_downcase), name: .metadata.name, replicas: (.spec.replicas // 1)}]'
}
halt_part() {
  has=$(workloads) || return 1
  for w in $(printf '%s' "$has" | jq -r '.[] | "\(.kind)/\(.name)"'); do
    kubectl -n "$ns" scale "$w" --replicas=0 >/dev/null || return 1
  done
}
start_workloads() { # <the counts as JSON>
  printf '%s' "$1" | jq -r '.[] | "\(.kind)/\(.name) \(.replicas)"' >/tmp/workloads || return 1
  while read -r w count; do
    kubectl -n "$ns" scale "$w" --replicas="$count" >/dev/null </dev/null || return 1
  done </tmp/workloads
}
# pods: the part's own that are there, by name
find_pods() {
  pods=$(kubectl -n "$ns" get pods -l "app.kubernetes.io/instance=$part" -o json) || trouble "the pods of $part cannot be read"
  pods=$(printf '%s' "$pods" | jq -r '[.items[].metadata.name] | join(", ")')
}

# --- the backup

prepare() {
  [ "$part" != flux ] || {
    save_flux
    return
  }
  rm -rf "${dir:?}.new"
  mkdir -p "$dir.new"
  if [ -z "$ns" ]; then
    echo '{}' >"$dir.new/backup.json"
    return
  fi
  history=$(helm -n "$ns" history "$part" -o json) || trouble "Helm gives no history of $part"
  revision=$(printf '%s' "$history" | jq -r 'last | select(.status == "deployed") | .revision')
  [ -n "$revision" ] || fail "the newest Helm revision of $part is not deployed: repair the part before it moves"
  manifest=$(manifest_sum "$revision") || trouble "Helm gives no manifest of revision $revision"
  has=$(workloads) || trouble "the workloads of $part cannot be read"
  [ "$has" != "[]" ] || fail "no Deployment or StatefulSet has the label app.kubernetes.io/instance=$part"
  jq -n --arg id "$work_id" --arg part "$part" --arg manifest "$manifest" --argjson workloads "$has" \
    '{id: $id, part: $part, manifest: $manifest, workloads: $workloads, tables: {}, kib: {}}' >"$dir.new/backup.json"
}

seal_backup() { (cd "${dir:?}.new" && rm -f SHA256SUMS && sha256sum ./* >/tmp/sums && cp /tmp/sums SHA256SUMS); }
dump() {
  attempt
  prepare
  if [ "$part" = openbao ]; then
    save_openbao || trouble "OpenBao gave no sound snapshot"
    seal_backup
    next prove "the snapshot is on the volume, the next run restores it into a throwaway OpenBao"
  fi
  if [ -n "$databases" ]; then
    rm_dumps || trouble "Postgres does not answer"
    # shellcheck disable=SC2086 # one word per database
    list=$(printf "'%s'," $databases)
    need=$(sql "SELECT (sum(pg_database_size(datname)) / 1024)::bigint FROM pg_database WHERE datname IN (${list%,})") ||
      trouble "Postgres does not answer"
    free=$(df -Pk "$BACKUPS" | awk 'NR == 2 {print $4}')
    [ "$free" -gt "$need" ] || fail "the backup volume has $free KiB free and the databases of $part hold $need"
    room "$need"
    for d in $databases; do
      dump_db "$d" || {
        rm_dumps || true
        trouble "the dump of the database $d failed"
      }
      rm_dumps || trouble "the dump of $d stayed on the database's volume"
    done
  fi
  seal_backup
  next repos "its own data is saved, the next run dumps Forgejo's repositories"
}

# job_is: missing, running, complete or failed. message: the last word of its
# containers.
look_job() { # <namespace> <name>
  found=$(kubectl -n "$1" get job "$2" --ignore-not-found -o json) || trouble "the Job $1/$2 cannot be read"
  job_is=$(printf '%s' "${found:-null}" | jq -r 'if . == null then "missing"
    else ([.status.conditions[]? | select(.status == "True") | .type]
      | if index("Complete") then "complete" elif index("Failed") then "failed" else "running" end) end')
  message=""
  case $job_is in complete | failed)
    message=$(kubectl -n "$1" get pods -l "batch.kubernetes.io/job-name=$2" -o json) || trouble "the pods of the Job $1/$2 cannot be read"
    message=$(printf '%s' "$message" | jq -r '[.items[].status | (.initContainerStatuses // [])[], (.containerStatuses // [])[] | .state.terminated.message // empty] | last // ""')
    ;;
  esac
}
# An object that failed stays as evidence, and the next one has its own name.
again() { # <the step to go back to> <what failed>
  [ $(($(num round) + 1)) -lt $TRIES ] || fail "$2, $TRIES times"
  put "round=$(($(num round) + 1))" "step=$1" "since=$now" tries=0
  say "$part, step $step: $2: the next run starts another one"
  exit 0
}
# repos.py in a Job beside Forgejo's data. With <dump> it first gets that dump
# from the bucket, by the login and the bucket of forgejo-dump's own upload.
# Its image comes from its upstream: Forgejo, which serves the copy, can be
# down.
repos_job() { # <name> <dump or empty> <data: the volume is mounted> <arguments of repos.py as JSON>
  claim=$(kubectl -n forgejo get deployment forgejo -o json) || trouble "the Deployment forgejo cannot be read"
  claim=$(printf '%s' "$claim" | jq -r '.spec.template.spec.volumes[] | select(.name == "data") | .persistentVolumeClaim.claimName')
  image=$(own_image)
  cron=$(kubectl -n forgejo get cronjob forgejo-dump -o json) || trouble "the CronJob forgejo-dump cannot be read"
  [ -n "$claim" ] && [ -n "$image" ] || trouble "the volume of Forgejo or the image of this pod was not found"
  printf '%s' "$cron" | jq --arg name "$1" --arg dump "$2" --arg data "$3" --argjson args "$4" --arg claim "$claim" --arg image "$image" \
    --arg store "$STORE" --rawfile program /scripts/repos.py '
    .spec.jobTemplate.spec.template.spec.containers[0] as $upload
    | {apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "forgejo"}, spec: {
        backoffLimit: 0, activeDeadlineSeconds: 3600, ttlSecondsAfterFinished: 86400, template: {spec: {
          automountServiceAccountToken: false, restartPolicy: "Never", priorityClassName: "factory-platform",
          initContainers: (if $dump == "" then [] else [$upload + {name: "fetch", image: ($upload.image | ltrimstr($store)),
            env: ($upload.env + [{name: "DUMP", value: $dump}]),
            args: ["aws s3 cp --only-show-errors \"s3://$BUCKET/forgejo-dumps/$DUMP.zip\" /dump/forgejo-dump.zip"]}] end),
          containers: [{name: "repos", image: $image, command: (["python3", "-c", $program] + $args),
            securityContext: $upload.securityContext,
            volumeMounts: ([{name: "dump", mountPath: "/dump"}] + (if $data == "" then [] else [{name: "data", mountPath: "/data"}] end))}],
          volumes: ([{name: "dump", emptyDir: {}}] + (if $data == "" then [] else [{name: "data", persistentVolumeClaim: {claimName: $claim}}] end))}}}}' |
    kubectl create -f - >/dev/null || trouble "the Job $1 was not made"
}
own_image() { kubectl -n part-guard get pod "$POD_NAME" -o json | jq -r '.spec.containers[0].image'; }

dump_repos() {
  name=part-guard-dump-$key-$(num round)
  look_job forgejo "$name"
  case $job_is in
    missing)
      cron=$(kubectl -n forgejo get cronjob forgejo-dump -o json) || trouble "the CronJob forgejo-dump cannot be read"
      printf '%s' "$cron" | jq --arg name "$name" --arg dump "part-guard-$key-$(num round)" '{apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "forgejo"},
          spec: (.spec.jobTemplate.spec | .template.spec.containers[0].env += [{name: "DUMP", value: $dump}])}' |
        kubectl create -f - >/dev/null || trouble "the Job $name was not made"
      say "$part: the Job $name dumps the repositories into the bucket"
      ;;
    failed) again repos "the Job forgejo/$name failed" ;;
    complete)
      put step=test "since=$now"
      say "$part: the repositories are in the bucket, the next run gets them back from there and reads them"
      ;;
    *) say "$part: the Job $name still dumps the repositories" ;;
  esac
}
# What the bucket holds is what a restore gets, so that is what is read.
test_repos() {
  object=part-guard-$key-$(num round)
  name=part-guard-test-$key-$(num round)
  look_job forgejo "$name"
  case $job_is in
    missing)
      repos_job "$name" "$object" "" '["test"]'
      say "$part: the Job $name reads the dump of the bucket"
      ;;
    failed) again repos "the dump $object.zip is not whole (${message:-no reason given})" ;;
    complete)
      printf '%s' "$message" | jq -e '(.sha256 | test("\\A[0-9a-f]{64}\\z")) and .repositories > 0' >/dev/null 2>&1 ||
        again repos "the Job forgejo/$name gave no hash"
      jq --arg object "$object" --argjson read "$message" '.repos = ($read + {object: $object})' "$dir.new/backup.json" >/tmp/backup.json
      cp /tmp/backup.json "$dir.new/backup.json"
      seal_backup
      next etcd "forgejo-dumps/$object.zip holds $(printf '%s' "$message" | jq .repositories) repositories and every file of it reads, the next run looks for the etcd snapshot"
      ;;
    *) say "$part: the Job $name still reads the dump" ;;
  esac
}

# The backup counts from here on, with the one before it.
keep() {
  # a run that died after the move finds no new one
  if [ -d "$dir.new" ]; then
    rm -rf "${dir:?}"
    mv "$dir.new" "$dir"
    touch "$dir"
  fi
  # shellcheck disable=SC2012 # the names are ids that this script checked
  ls -1t "$BACKUPS/${part:?}" | tail -n +3 | while read -r old; do rm -rf "$BACKUPS/${part:?}/${old:?}"; done
}

# The last resort beside the part's own backup, which a human restores. It comes
# first: a restore to the time of Forgejo's dump needs a base backup that ended
# before that dump.
base_backup() {
  name=part-guard-$key-$(num round)
  found=$(kubectl -n platform get backups.postgresql.cnpg.io "$name" --ignore-not-found -o json) || trouble "the Backup $name cannot be read"
  case $(printf '%s' "${found:-null}" | jq -r 'if . == null then "missing" else .status.phase // "" end') in
    missing)
      # a part that is not fit to move fails here, before the long steps
      prepare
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
      ;;
    failed) again base "the Backup platform/$name failed" ;;
    completed) next dump "the base backup $name of the database cluster stands, the next run saves the part's own data" "base=$name" ;;
    *) say "$part: the Backup platform/$name still runs" ;;
  esac
}

# The job node-update, which alone reaches the nodes, makes the etcd snapshot for
# this backup's key. The restore point and its WAL come last, so the archive
# reaches past the whole backup.
finish_backup() {
  made=$(kubectl -n node-update get configmap state -o json) || trouble "the state of the job node-update cannot be read"
  snapshot=$(printf '%s' "$made" | jq -r --arg key "$key" '.data // {} | select(.snapshot_for == $key) | .snapshot // ""')
  [ -n "$snapshot" ] || wait_for $READY "the job node-update made no etcd snapshot yet, and its log in the namespace node-update says why"
  base=$(get base)
  find_primary || trouble "sf-cluster names no primary"
  wal=$(sql "SELECT pg_walfile_name(pg_create_restore_point('$base'))") || trouble "Postgres does not answer"
  matches "$wal" '\A[0-9A-F]{24}\z' || trouble "Postgres named no WAL file"
  sql "SELECT pg_switch_wal()" >/dev/null || trouble "Postgres did not switch its WAL file"
  waited=0
  until [ "$(sql "SELECT last_archived_wal COLLATE \"C\" >= '$wal' FROM pg_stat_archiver")" = t ]; do
    waited=$((waited + 1))
    [ $waited -lt 30 ] || trouble "the WAL file $wal is not in the archive after 5 minutes"
    sleep 10
  done
  object=$(jq -r .repos.object "$dir.new/backup.json" 2>/dev/null || jq -r .repos.object "$dir/backup.json")
  keep
  answer backed-up "the backup of $part stands: the base backup $base of the database cluster with its WAL up to $wal, Forgejo's repositories in forgejo-dumps/$object.zip and the etcd snapshot $snapshot"
}

# --- the restore

suspended() { # <kind> <namespace> <name> <true or false>
  # the field manager's name: Flux takes back what one named kubectl set
  kubectl -n "$2" patch "$1" "$3" --type merge --field-manager=part-guard -p "{\"spec\": {\"suspend\": $4}}" >/dev/null
}
# The first step proves every piece that it can without a touch: the files of
# the backup, Helm's revision and, for OpenBao, the key.
hold_flux() {
  put "held=$work_id" "held_part=$part" "held_since=$now" fetch= let_go=
  suspended kustomization flux-system "$root" true || trouble "Flux's part $root was not suspended"
  [ -z "$ns" ] || suspended helmrelease "$ns" "$part" true || trouble "the HelmRelease $part was not suspended"
  sound || fail "the backup on the volume is damaged"
  [ "$part" != flux ] || next undo "its part flux-system is held, the next run takes its controllers back"
  find_revision || trouble "Helm does not answer"
  [ -n "$revision" ] || fail "Helm's history of $part holds no revision like the one of the backup"
  settled
  if [ "$part" = openbao ]; then
    same_key
    next stop "Flux is held and the key is the one of the backup, the next run stops the part"
  fi
  next load "Flux is held, the next run loads the backup beside the live databases"
}

load() {
  attempt
  rm_dumps || trouble "Postgres does not answer"
  # one from an older move, which nobody took back
  [ "$(get swapping)" = "$work_id" ] || drop_dbs _moved || trouble "an old copy of a database was not deleted"
  drop_dbs _restored || trouble "an earlier load was not deleted"
  # the dump, the loaded rows and their WAL
  room "$(($(jq '[.kib[]] | add' "$dir/backup.json") * 3))"
  for d in $databases; do
    load_db "$d" || {
      rm_dumps && drop_dbs _restored || true
      trouble "the database $d was not loaded"
    }
    rm_dumps || trouble "the dump of $d stayed on the database's volume"
  done
  if [ "$part" = forgejo ]; then next unpack "the database is loaded beside the live one, the next run unpacks the repositories beside the live ones"; fi
  next stop "the databases are loaded beside the live ones, the next run stops the part"
}
unpack_repos() {
  name=part-guard-unpack-$key-$(num round)
  look_job forgejo "$name"
  case $job_is in
    missing)
      repos_job "$name" "$(jq -r .repos.object "$dir/backup.json")" data \
        "$(jq -c --arg key "$key" '["unpack", $key, .repos.sha256]' "$dir/backup.json")"
      say "forgejo: the Job $name unpacks the repositories beside the live ones"
      ;;
    failed) again unpack "the Job forgejo/$name failed (${message:-no reason given})" ;;
    complete) next stop "every piece of the backup is in place beside the live data, the next run stops the part" ;;
    *) wait_for $LONGEST "the Job forgejo/$name unpacks the repositories" ;;
  esac
}

asks_restore() {
  [ -n "$ask_id" ] && [ "$ask_id" = "$work_id" ] || return 1
  case $ask_phase in
    restore) ;;
    merge) [ "$now" -ge "$until" ] ;;
    *) return 1 ;;
  esac
}
cancel() {
  put job= step= touched= let_go=yes
  say "$part: factoryd no longer asks for the restore of $work_id: nothing was touched, and Flux goes on"
  exit 0
}

# The guard writes touched and only then reads the ask for the last time,
# factoryd writes ended and only then reads touched, so one of them sees the
# other. The other order lets factoryd lift the pause while the part stops.
stop_part() {
  settled
  if [ -z "$(get replicas)" ]; then
    put "touched=$work_id"
    read_ask || trouble "factoryd's ask cannot be read"
    asks_restore || cancel
    has=$(workloads) || trouble "the workloads of $part cannot be read"
    [ "$has" != "[]" ] || trouble "$part has no workload"
    put "replicas=$has"
  fi
  halt_part || trouble "the workloads of $part were not scaled to 0"
  # a migration of the new version may still run
  kubectl -n "$ns" delete jobs -l "app.kubernetes.io/instance=$part" --ignore-not-found --wait=false >/dev/null || trouble "the Jobs of $part were not deleted"
  # LiteLLM's own grace is 25 minutes
  kubectl -n "$ns" delete pods -l "app.kubernetes.io/instance=$part" --ignore-not-found --wait=false --grace-period=30 >/dev/null || trouble "the pods of $part were not deleted"
  waited=0
  while find_pods && [ -n "$pods" ]; do
    waited=$((waited + 1))
    [ $waited -lt 12 ] || wait_for $STOP "these pods still end: $pods"
    sleep 10
  done
  if [ "$part" = openbao ]; then next aside "it is stopped, the next run sets its store aside"; fi
  next swap "it is stopped, the next run puts the loaded databases in their places"
}
# Something started the part again: a Helm action that came late.
still_stopped() {
  find_pods
  [ -n "$pods" ] || return 0
  put step=stop "since=$now"
  say "$part runs again ($pods): the next run stops it again"
  exit 0
}

swap() {
  attempt
  still_stopped
  find_primary || trouble "sf-cluster names no primary"
  put "swapping=$work_id" swapped=
  swap_dbs || trouble "the loaded databases did not take their places"
  if [ "$part" = forgejo ]; then next repos "the database of the backup is in place, the next run puts the repositories in their place"; fi
  next start "the databases of the backup are in place, the next run starts the old version" "swapped=$work_id"
}
swap_repos() {
  name=part-guard-swap-$key-$(num round)
  look_job forgejo "$name"
  case $job_is in
    missing)
      still_stopped
      repos_job "$name" "" data "$(jq -nc --arg key "$key" '["swap", $key]')"
      say "forgejo: the Job $name puts the repositories of the backup in their place"
      ;;
    failed) again repos "the Job forgejo/$name failed (${message:-no reason given})" ;;
    complete) next start "the repositories of the backup are in place, the next run starts the old version" "swapped=$work_id" ;;
    *) wait_for $LONGEST "the Job forgejo/$name moves the repositories" ;;
  esac
}

# After the data: a rollback starts the pods, and the old version must not
# meet the new data.
start_part() {
  attempt
  find_revision || trouble "Helm does not answer"
  [ -n "$revision" ] || fail "Helm's history of $part holds no revision like the one of the backup"
  # Helm 4 writes by server-side apply, where the counts set above and the
  # fields of helm-controller belong to others
  force=""
  case $(helm version --short) in v4*) force="--server-side=true --force-conflicts" ;; esac
  # shellcheck disable=SC2086 # no word or two flags
  helm -n "$ns" rollback "$part" "$revision" --no-hooks $force || trouble "helm rollback to revision $revision failed"
  # a chart that names no replica count leaves the 0
  start_workloads "$(jq -c .workloads "$dir/backup.json")" || trouble "the workloads of $part were not scaled up"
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
    kubectl -n forgejo exec deploy/forgejo -c forgejo -- forgejo doctor check --run enable-push-options --fix >/tmp/doctor 2>&1 ||
      trouble "forgejo doctor failed: $(grep -v '^command terminated' /tmp/doctor | tail -1)"
    kubectl -n forgejo exec deploy/forgejo -c forgejo -- sh -c 'rm -rf /data/git/gitea-repositories.moved /data/git/gitea-repositories/.part-guard' ||
      trouble "the repositories of the new version were not deleted"
  fi
  if [ "$part" = openbao ]; then
    # the role lies in the snapshot alone
    with_login ':' || trouble "OpenBao is open and refuses the login of part-guard"
    in_bao 'rm -rf /openbao/data/part-guard-old' </dev/null || trouble "the store of the new version was not deleted"
  fi
  drop_dbs _moved || trouble "the databases of the new version were not deleted"
  answer restored "$part runs its old version on the data of the backup, and Flux is held until main holds the old version" "restored=$work_id" replicas=
}

# --- OpenBao, by exec: port 8200 needs no further client (openbao/unseal.yaml)

bao_pod=openbao-0
in_bao() { # <script>, stdin on its stdin
  kubectl -n platform exec -i "$bao_pod" -- sh -c "$1"
}
with_login() { # <script>
  in_bao "IFS= read -r jwt; BAO_TOKEN=\$(printf %s \"\$jwt\" | bao write -field=token auth/kubernetes/login role=part-guard jwt=-) || exit 1
export BAO_TOKEN; $1" </var/run/secrets/openbao/token
}
# seal: "initialized sealed parts-that-open/all-parts", or empty. bao status
# exits 2 while it is sealed.
seal_state() {
  seal=$(in_bao 'bao status -format=json' </dev/null 2>/dev/null) || true
  seal=$(printf '%s' "$seal" | jq -r '"\(.initialized) \(.sealed) \(.t)/\(.n)"' 2>/dev/null) || seal=""
}
# generation: which parts the nodes hold (scripts/openbao-parts writes it), a
# hash that opens nothing
find_generation() {
  generation=$(kubectl -n openbao-unseal get configmap key-generation --ignore-not-found -o json) || return 1
  generation=$(printf '%s' "${generation:-null}" | jq -r '.data.fingerprint // ""')
}
same_key() {
  find_generation || trouble "the key's generation cannot be read"
  [ "$generation" = "$(jq -r .generation "$dir/backup.json")" ] ||
    fail "the key of OpenBao was split or rotated after the backup, so the nodes' parts would not open the restored store"
}
save_openbao() {
  find_generation || return 1
  matches "$generation" '\A[0-9a-f]{16}\z' ||
    fail "no finished split of OpenBao's key is on the nodes (ConfigMap openbao-unseal/key-generation): run scripts/openbao-parts place, or finish the split"
  seal_state
  case $seal in "true false "*) ;; *) return 1 ;; esac
  with_login "bao operator raft snapshot save $SNAP >/dev/null" || return 1
  fetch platform openbao-0 "" $SNAP "$dir.new/openbao.snap" || return 1
  in_bao "rm -f $SNAP" </dev/null || return 1
  # a snapshot carries the hashes of its own files
  rm -rf /tmp/snap
  mkdir /tmp/snap
  tar -xzf "$dir.new/openbao.snap" -C /tmp/snap || return 1
  (cd /tmp/snap && [ -s state.bin ] && sha256sum -c SHA256SUMS >/dev/null) || return 1
  jq --arg g "$generation" --arg s "${seal##* }" '.generation = $g | .seal = $s' "$dir.new/backup.json" >/tmp/backup.json || return 1
  cp /tmp/backup.json "$dir.new/backup.json"
  say "openbao: snapshot of $(wc -c <"$dir.new/openbao.snap") bytes"
}
# <snapshot>: into the fresh, uninitialised OpenBao of $bao_pod. The throwaway
# key lives in this run's memory alone.
fill_store() {
  init=$(in_bao 'bao operator init -key-shares=1 -key-threshold=1 -format=json' </dev/null) || trouble "OpenBao was not initialised"
  printf '%s' "$init" | jq -r '.unseal_keys_b64[0]' | in_bao 'IFS= read -r k; printf %s "$k" | bao write sys/unseal key=- >/dev/null' ||
    trouble "OpenBao did not take its throwaway key"
  send platform "$bao_pod" "" "$1" $SNAP || trouble "the snapshot did not reach $bao_pod whole"
  # refused until the new raft has its leader
  printf '%s' "$init" | jq -r .root_token | in_bao "IFS= read -r BAO_TOKEN; export BAO_TOKEN; n=0
until bao operator raft snapshot restore -force $SNAP; do n=\$((n + 1)); [ \$n -lt 12 ] || exit 1; sleep 5; done" ||
    trouble "OpenBao did not take the snapshot"
}
# The snapshot goes into a throwaway OpenBao of the running image, on its own
# address and an empty directory. After a new start that must be a sealed store
# with the seal of the live one. The parts never leave the nodes, so that they
# open it rests on the key's generation (same_key).
prove() {
  attempt
  name=part-guard-proof-$key-$(num tries)
  set=$(kubectl -n platform get statefulset openbao -o json) || trouble "the StatefulSet openbao cannot be read"
  printf '%s' "$set" | jq --arg name "$name" '.spec.template.spec as $pod | {apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "platform"},
      spec: {backoffLimit: 0, activeDeadlineSeconds: 900, ttlSecondsAfterFinished: 3600, template: {spec: {
        automountServiceAccountToken: false, restartPolicy: "Never", terminationGracePeriodSeconds: 0, priorityClassName: "factory-platform",
        imagePullSecrets: ($pod.imagePullSecrets // []), securityContext: ($pod.securityContext // {}),
        containers: [{name: "openbao", image: $pod.containers[0].image,
          env: [{name: "BAO_ADDR", value: "http://127.0.0.1:8200"}, {name: "HOME", value: "/tmp"}],
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
          volumeMounts: [{name: "tmp", mountPath: "/tmp"}],
          command: ["sh", "-c", "mkdir -p /tmp/data; cat >/tmp/bao.hcl <<HCL\napi_addr = \"http://127.0.0.1:8200\"\ncluster_addr = \"http://127.0.0.1:8201\"\nlistener \"tcp\" {\n  address = \"127.0.0.1:8200\"\n  cluster_address = \"127.0.0.1:8201\"\n  tls_disable = 1\n}\nstorage \"raft\" {\n  path = \"/tmp/data\"\n  node_id = \"proof\"\n}\nHCL\nwhile :; do bao server -config=/tmp/bao.hcl; sleep 1; done"]}],
        volumes: [{name: "tmp", emptyDir: {}}]}}}}' |
    kubectl create -f - >/dev/null || trouble "the Job $name was not made"
  waited=0
  while :; do
    pod=$(kubectl -n platform get pods -l "batch.kubernetes.io/job-name=$name" -o json) || trouble "the pod of $name cannot be read"
    bao_pod=$(printf '%s' "$pod" | jq -r '[.items[] | select(.status.phase == "Running") | .metadata.name][0] // ""')
    seal=""
    [ -z "$bao_pod" ] || seal_state
    case $seal in "false "*) break ;; esac
    waited=$((waited + 1))
    [ $waited -lt 30 ] || trouble "the throwaway OpenBao of $name did not answer in 5 minutes"
    sleep 10
  done
  fill_store "$dir.new/openbao.snap"
  in_bao 'killall bao' </dev/null || trouble "the throwaway OpenBao did not stop"
  waited=0
  while sleep 5; do
    seal_state
    [ -z "$seal" ] || break
    waited=$((waited + 1))
    [ $waited -lt 24 ] || trouble "the throwaway OpenBao did not start on the snapshot"
  done
  [ "$seal" = "true true $(jq -r .seal "$dir.new/backup.json")" ] || trouble "the snapshot came up as '$seal', not as the live store's seal"
  kubectl -n platform delete job "$name" --wait=false >/dev/null || say "the Job $name stays for an hour"
  next repos "the snapshot starts as a store with the live seal, the next run dumps Forgejo's repositories"
}

# The live store moves into a directory of its own volume and stays there until
# the restored one is open and answers.
set_aside() {
  name=part-guard-aside-$key-$(num refills)-$(num round)
  look_job platform "$name"
  case $job_is in
    missing)
      sound || fail "the snapshot on the backup volume is damaged"
      same_key
      still_stopped
      image=$(own_image)
      set=$(kubectl -n platform get statefulset openbao -o json) || trouble "the StatefulSet openbao cannot be read"
      [ -n "$image" ] || trouble "the image of this pod was not found"
      put "swapping=$work_id" swapped=
      printf '%s' "$set" | jq --arg name "$name" --arg image "$image" --arg id "$work_id" --rawfile program /scripts/aside.sh '
        {apiVersion: "batch/v1", kind: "Job", metadata: {name: $name, namespace: "platform"},
          spec: {backoffLimit: 0, activeDeadlineSeconds: 900, ttlSecondsAfterFinished: 86400, template: {spec: {
            automountServiceAccountToken: false, restartPolicy: "Never", priorityClassName: "factory-platform",
            securityContext: (.spec.template.spec.securityContext // {}),
            containers: [{name: "aside", image: $image, command: ["sh", "-c", $program, "aside", $id],
              securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
              volumeMounts: [{name: "data", mountPath: "/openbao/data"}]}],
            volumes: [{name: "data", persistentVolumeClaim: {claimName: "data-openbao-0"}}]}}}}' |
        kubectl create -f - >/dev/null || trouble "the Job $name was not made"
      say "openbao: the Job $name sets the store of the new version aside"
      ;;
    failed) again aside "the Job platform/$name failed (${message:-no reason given})" ;;
    complete) next start "its store is set aside, the next run starts the old version on an empty volume" ;;
    *) wait_for $STOP "the Job platform/$name sets the store aside" ;;
  esac
}
# In one run from the throwaway key to the snapshot: a run that died here
# leaves an OpenBao that nobody can open, and the volume is emptied again.
fill() {
  seal_state
  case $seal in
    "false "*) ;;
    "true "*)
      [ "$(num refills)" -lt $TRIES ] || fail "the snapshot was not restored in $TRIES tries: $(get last)"
      put "refills=$(($(num refills) + 1))" step=stop "since=$now" tries=0 round=0
      say "openbao: a run ended before the snapshot was in: the next ones empty the volume and start over"
      exit 0
      ;;
    *) wait_for $READY "openbao-0 does not answer" ;;
  esac
  attempt
  fill_store "$dir/openbao.snap"
  kubectl -n platform delete pod openbao-0 --wait=false >/dev/null || trouble "openbao-0 did not start again"
  next check "the snapshot is restored, the next run checks that the nodes opened it" "swapped=$work_id"
}

# --- Flux itself: it stores nothing, but a broken Flux applies no revert, so its
# way back is the rollout before of its controllers

# live: a controller's Deployment
look_controller() { live=$(kubectl -n flux-system get deployment "$1" -o json) || trouble "the Deployment $1 cannot be read"; }
find_sets() { sets=$(kubectl -n flux-system get replicasets -o json) || trouble "Flux's ReplicaSets cannot be read"; }
revision_is='.metadata.annotations["deployment.kubernetes.io/revision"]'
running_set() {
  printf '%s\n%s' "$live" "$sets" | jq -rs ".[0] as \$d | [.[1].items[]
    | select(any(.metadata.ownerReferences[]?; .uid == \$d.metadata.uid) and $revision_is == (\$d | $revision_is)) | .metadata.name][0] // \"\""
}
rolled_out() {
  printf '%s' "$live" | jq -e '.spec.replicas as $n | .metadata.generation as $g | .status | .observedGeneration >= $g and ([.replicas, .updatedReplicas, .readyReplicas] | all(. == $n))' >/dev/null
}
# A set keeps its name for as long as its template is the same, and gets a new
# revision each time it runs again: so the name is what the backup holds.
save_flux() {
  ready=$(kubectl -n flux-system get kustomization flux-system -o json) || trouble "Flux's part flux-system cannot be read"
  printf '%s' "$ready" | jq -e '(.spec.suspend // false | not) and any(.status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null ||
    fail "Flux's part flux-system is not ready: repair it before Flux moves"
  find_sets
  rm -rf "${dir:?}.new"
  mkdir -p "$dir.new"
  list='[]'
  for controller in $CONTROLLERS; do
    look_controller "$controller"
    set=$(running_set)
    { [ -n "$set" ] && rolled_out; } || fail "$controller is not rolled out: repair it before Flux moves"
    # a way back that the admission refuses would show only when it is needed
    refused=$(kubectl -n flux-system patch deployment "$controller" --type json --dry-run=server \
      -p "$(printf '%s' "$live" | jq -c '[{op: "replace", path: "/spec/template", value: .spec.template}]')" 2>&1 >/dev/null) ||
      fail "the cluster does not let this job take $controller back ($refused): bring the policy part-guard-flux up to date first (admission.yaml)"
    list=$(printf '%s' "$live" | jq -c --argjson list "$list" --arg name "$controller" --arg set "$set" '$list + [{name: $name, set: $set, image: .spec.template.spec.containers[0].image}]')
  done
  jq -n --arg id "$work_id" --argjson list "$list" '{id: $id, part: "flux", controllers: $list}' >"$dir.new/backup.json"
}
controllers() { jq -r '.controllers[] | "\(.name) \(.set)"' "$dir/backup.json"; }

undo_flux() {
  # as in stop_part: written first, read after
  if [ -z "$(get replicas)" ]; then
    put "touched=$work_id"
    read_ask || trouble "factoryd's ask cannot be read"
    asks_restore || cancel
    put 'replicas=[]' "swapping=$work_id" swapped=
  fi
  attempt
  find_sets
  controllers >/tmp/controllers
  while read -r name set; do
    look_controller "$name"
    [ "$(running_set)" != "$set" ] || continue
    to=$(printf '%s' "$sets" | jq -r --arg set "$set" ".items[] | select(.metadata.name == \$set) | $revision_is")
    [ -n "$to" ] || fail "the ReplicaSet $set, which ran before the move, is gone"
    kubectl -n flux-system rollout undo "deployment/$name" --to-revision="$to" </dev/null || trouble "$name was not taken back"
  done </tmp/controllers
  next back "its controllers go back, the next run looks whether they are there"
}
check_flux() {
  find_sets
  controllers >/tmp/controllers
  bad=""
  while read -r name set; do
    look_controller "$name"
    # what the new Flux still had in hand came after the undo
    [ "$(running_set)" = "$set" ] || again undo "$name runs its new version again"
    rolled_out || bad="$bad $name"
  done </tmp/controllers
  [ -z "$bad" ] || wait_for $READY "not ready:$bad"
  { reconcile gitrepository flux-system && reconcile kustomization platform; } || trouble "Flux was not asked to reconcile"
  next answers "its old controllers are ready, the next run looks whether they reconcile" "asked=$now"
}
# A platform that is not healthy is no fault of Flux: that it took the request
# is enough.
flux_answers() {
  asked=$(num asked)
  { git=$(kubectl -n flux-system get gitrepository flux-system -o json) && platform=$(kubectl -n flux-system get kustomization platform -o json); } || trouble "Flux's objects cannot be read"
  printf '%s\n%s' "$git" "$platform" | jq -es --arg at "$asked" 'all(.[]; .status.lastHandledReconcileAt == $at)
    and any(.[0].status.conditions[]?; .type == "Ready" and .status == "True")' >/dev/null || wait_for $FLUX "the old controllers have not read main and reconciled the part platform"
  answer restored "the controllers from before the move run and reconcile, and Flux's part flux-system is held until main holds the old version" "restored=$work_id" "swapped=$work_id" replicas=
}

# --- Flux goes on, once main holds what the cluster should run

reconcile() { # <kind> <name>
  kubectl -n flux-system patch "$1" "$2" --type merge --field-manager=part-guard \
    -p "$(jq -nc --arg at "$now" '{metadata: {annotations: {"reconcile.fluxcd.io/requestedAt": $at}}}')" >/dev/null
}
release_flux() {
  part=$(get held_part) at=$(num fetch) key=$(get key)
  facts || halt "held_part" "ConfigMap state names no part whose restore holds Flux: README.md tells how to clear it"
  if [ "$at" = 0 ]; then
    { rm_dumps && drop_dbs _restored; } || say "a loaded copy of a database of $part stays until its next restore"
    reconcile gitrepository flux-system
    put "fetch=$now"
    say "the move of $part is over: Flux reads main again, the next run lets it go on"
    exit 0
  fi
  source=$(kubectl -n flux-system get gitrepository flux-system -o json)
  revision=$(printf '%s' "$source" | jq -r --arg at "$at" 'select(.status.lastHandledReconcileAt == $at)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .status.artifact.revision')
  what="Flux has not read main since"
  if [ -n "$revision" ]; then
    suspended kustomization flux-system "$root" false
    # nothing else waits for it, and whether Flux applies main is factoryd's to
    # judge: the reason why not belongs on its card
    if [ "$part" = flux ]; then
      put held= held_part= fetch= let_go= replicas= stopped=
      say "flux: Flux's part flux-system goes on with $revision"
      exit 0
    fi
    # The HelmRelease goes on only after the applied revision changed it and
    # its chart's source, or it would install the new version again. Its
    # suspension keeps the part platform from Ready, so the running health
    # check, which follows the apply, counts too.
    chart=""
    [ -z "$ns" ] || chart=$(kubectl -n flux-system get ocirepository "$part" --ignore-not-found -o json)
    applied=$(kubectl -n flux-system get kustomization "$root" -o json | jq -r --arg r "$revision" --argjson chart "${chart:-null}" '
      (.status.lastAppliedRevision == $r or any(.status.conditions[]?; (.message // "") | test("health check"; "i") and contains($r)))
      and ($chart == null or ($chart.metadata.generation == $chart.status.observedGeneration
        and any($chart.status.conditions[]?; .type == "Ready" and .status == "True")))')
    if [ "$applied" = true ]; then
      [ -z "$ns" ] || suspended helmrelease "$ns" "$part" false
      put held= held_part= fetch= let_go= replicas= stopped=
      say "$part: Flux applied $revision and runs again"
      exit 0
    fi
    what="Flux's part $root has not applied $revision"
  fi
  [ $((now - at)) -le $FLUX ] ||
    halt "flux:$at" "$what, 30 minutes after the move of $part ended: ${ns:+its HelmRelease stays suspended, and }the job goes on by itself when Flux is there"
  say "$what: the next run looks again"
}

# ns and databases of the part, none for a part without data of its own that this
# job restores, and root: the part of Flux that applies it
facts() {
  ns="" databases="" root=platform
  case $part in
    forgejo) ns=forgejo databases=forgejo ;;
    temporal) ns=platform databases="temporal temporal_visibility" ;;
    litellm) ns=platform databases=litellm ;;
    openbao) ns=platform ;;
    flux) root=flux-system ;;
    postgres | cnpg-operator | barman-plugin | cilium | cert-manager | local-path | talos | kubernetes | job-images) ;;
    # a change of the base layer that moves no part
    base-layer) ;;
    *) return 1 ;;
  esac
}
sound() { (cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1); }

begin() { # <backup or restore> <first step>
  job=$1 step=$2 work_id=$ask_id work_deadline=$ask_deadline work_phase=$ask_phase part=$ask_part
  key=$(printf '%s %s' "$ask_id" "$ask_deadline" | sha256sum | cut -c1-12)
  dir=$BACKUPS/$part/$work_id
  put "job=$job" "step=$step" "work_id=$work_id" "work_deadline=$work_deadline" "work_phase=$work_phase" "part=$part" "key=$key" \
    "since=$now" tries=0 round=0 last= refills=0 stopped=
}
# An ask that is answered without a job.
reply() { # <restored or failed> <why>
  work_id=$ask_id work_deadline=$ask_deadline work_phase=$ask_phase part=$ask_part
  answer "$1" "$2"
}
# A job that cannot begin. As in fail, only a restore needs a human.
refuse() { # <why>
  reply failed "$1. Nothing was changed"
  [ "$ask_phase" != backup ] || exit 0
  exit 1
}
# The operator and the Barman plugin hold no data of their own. Their way back is
# the revert of the merge, which Flux must apply, so nothing is held for it.
stores_nothing() {
  case $ask_part in cnpg-operator | barman-plugin) ;; *) return 1 ;; esac
}
begin_restore() {
  part=$ask_part dir=$BACKUPS/$ask_part/$ask_id
  facts
  [ -n "$ns" ] || [ "$part" = flux ] || refuse "the restore of the database cluster is a human's (docs/reseed-runbook.md, section 3): it rolls back every database"
  [ "$(jq -r .id "$dir/backup.json" 2>/dev/null)" = "$ask_id" ] || refuse "there is no backup of $ask_part for the move $ask_id"
  sound || refuse "the backup of $ask_part for the move $ask_id is damaged"
  begin restore hold
  hold_flux
}
# No work is left. Flux goes on when a restore that touched nothing held it.
idle() { # <what holds>
  if [ -n "$held" ]; then
    [ "$(get let_go)" != yes ] || {
      release_flux
      exit 0
    }
    [ $((now - $(num held_since))) -le $HELD ] ||
      halt "held:$held" "Flux is held for 3 hours since the restore of $(get held_part) and factoryd did not say that main holds the old version: a change of k8s/platform reaches the cluster only when it does (README.md)"
  fi
  say "$1"
  exit 0
}

# the state names no job, or one that this script wrote
known_job() (
  case $job in
    "") return 0 ;;
    backup | restore) matches "$work_id" "$ID" && matches "$key" '\A[0-9a-f]{12}\z' && facts ;;
    *) return 1 ;;
  esac
)
work() {
  facts
  dir=$BACKUPS/$part/$work_id
  say "$job of $part, step $step, Helm $(helm version --short 2>/dev/null || echo unknown)"
  case $job:$step in
    backup:dump) dump ;;
    backup:prove) prove ;;
    backup:repos) dump_repos ;;
    backup:test) test_repos ;;
    backup:base) base_backup ;;
    backup:etcd) finish_backup ;;
    restore:hold) hold_flux ;;
    restore:load) load ;;
    restore:unpack) unpack_repos ;;
    restore:stop) stop_part ;;
    restore:swap) swap ;;
    restore:repos) swap_repos ;;
    restore:aside) set_aside ;;
    restore:start) start_part ;;
    restore:fill) fill ;;
    restore:undo) undo_flux ;;
    restore:back) check_flux ;;
    restore:answers) flux_answers ;;
    restore:check) check ;;
    *) halt "step:$job:$step" "ConfigMap state names an unknown step: README.md tells how to clear it" ;;
  esac
}

# The ask, each field held to its pattern before anything uses it: these
# values name directories, objects and databases. wrong: the fields that are
# not, by name, since their content is not to be trusted in a log either.
read_ask() {
  raw=$(kubectl -n factory get configmap part-move --ignore-not-found -o json) || return 1
  ask=$(printf '%s' "${raw:-null}" | jq -c --arg id "$ID" '(.data // {}) as $d
    | def bad($k; $re): if ($d[$k] | type) == "string" and ($d[$k] | test($re)) then empty else $k end;
    if $d == {} then {wrong: []} else $d + {wrong: [
      bad("id"; $id), bad("part"; "\\A[a-z][a-z-]{0,40}\\z"), bad("phase"; "\\A(backup|merge|restore|reverted|ended)\\z"),
      bad("deadline"; "\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z"),
      (try ($d.deadline | fromdateiso8601 | empty) catch "deadline")]} end') || return 1
  wrong=$(printf '%s' "$ask" | jq -r '.wrong | unique | join(", ")')
  ask_id="" ask_part="" ask_phase="" ask_deadline="" until=0
  [ -z "$wrong" ] || return 0
  ask_id=$(printf '%s' "$ask" | jq -r '.id // ""') ask_part=$(printf '%s' "$ask" | jq -r '.part // ""')
  ask_phase=$(printf '%s' "$ask" | jq -r '.phase // ""') ask_deadline=$(printf '%s' "$ask" | jq -r '.deadline // ""')
  until=$(printf '%s' "$ask" | jq -r '.deadline // empty | fromdateiso8601')
}

# --- one run

# The lock is held by a pod's UID and is free once that pod no longer runs.
# replace carries the resourceVersion, so of two runs that saw it free one wins.
lease=$(kubectl -n part-guard get lease part-guard -o json)
holder=$(printf '%s' "$lease" | jq -r '.spec.holderIdentity // ""')
here=$(kubectl -n part-guard get pods -o json)
running=$(printf '%s' "$here" | jq -r --arg u "$holder" '.items[]
  | select(.metadata.uid == $u and .status.phase == "Running" and .metadata.deletionTimestamp == null) | .metadata.name')
[ -z "$running" ] || [ "$holder" = "$POD_UID" ] || {
  say "the run $running is at work: this one ends"; exit 0
}
refusal=$(printf '%s' "$lease" | jq --arg u "$POD_UID" '.spec.holderIdentity = $u' | kubectl replace -f - 2>&1 >/dev/null) || {
  case $refusal in *"the object has been modified"*)
    say "another run took the lock first: this one ends"; exit 0
    ;;
  esac
  say "the lock was not written, and nothing was done: $refusal"
  exit 1
}

state=$(kubectl -n part-guard get configmap state -o json)
read_ask || {
  say "factory/part-move cannot be read: the next run tries again"; exit 1
}
job=$(get job) step=$(get step) part=$(get part) key=$(get key) held=$(get held)
work_id=$(get work_id) work_deadline=$(get work_deadline) work_phase=$(get work_phase)
[ -z "$(get stopped)" ] || stands || put stopped=
# before anything uses the names in it as a path
known_job || halt "state" "ConfigMap state names no job that this script wrote: README.md tells how to clear it"

if [ -n "$wrong" ] && ! { [ "$job" = restore ] && [ -n "$(get replicas)" ]; }; then
  halt "ask:$(printf '%s' "$ask" | sha256sum | cut -c1-12)" "factory/part-move has fields that this job cannot read ($wrong): nothing is done"
fi

if [ "$job" = backup ]; then
  dir=$BACKUPS/${part:?}/${work_id:?}
  facts
  if [ "$ask_id $ask_phase $ask_deadline" != "$work_id backup $work_deadline" ]; then
    rm -rf "${dir:?}.new"
    rm_dumps || true
    put job= step=
    say "$part: factoryd no longer asks for the backup of $work_id: it is dropped, the next run reads the ask"
    exit 0
  fi
  [ "$now" -lt "$until" ] || fail "the backup was not ready at its deadline: it stood at the step $step $(get last)"
  work
  exit 0
fi
if [ "$job" = restore ]; then
  # Before the scale to 0 it ends with the ask. After it, it goes to its end
  # whatever the ask says, and answers the ask for it that is there by then:
  # factoryd can ask for the restore that the guard began by itself.
  if asks_restore; then
    [ "$ask_deadline $ask_phase" = "$work_deadline $work_phase" ] || {
      work_deadline=$ask_deadline work_phase=$ask_phase
      put "work_deadline=$work_deadline" "work_phase=$work_phase"
    }
  elif [ -z "$(get replicas)" ]; then
    cancel
  fi
  work
  exit 0
fi

[ -n "$ask_phase" ] || idle "factoryd asks nothing"
part=$ask_part
facts || {
  case $ask_phase in backup | merge | restore) ;; *) idle "the move of an unknown part is over" ;; esac
  [ "$(get id) $(get deadline) $(get answered)" != "$ask_id $ask_deadline $ask_phase" ] || idle "the ask is answered: failed"
  refuse "part-guard knows no part $ask_part"
}

if [ "$(get id) $(get deadline) $(get answered)" = "$ask_id $ask_deadline $ask_phase" ]; then
  idle "the ask $ask_phase of $ask_id is answered: $(get phase)"
fi

case $ask_phase in
  reverted | ended)
    [ -n "$held" ] && [ "$(get let_go)" != yes ] || idle "the move of $ask_part is over ($ask_phase): nothing to do"
    [ "$held" = "$ask_id" ] ||
      halt "held:$held:$ask_id" "Flux is held for the move $held of $(get held_part), and factoryd ended another move: README.md tells how to let Flux go on"
    # what was restored, whatever part the ask names
    part=$(get held_part)
    facts || halt "held_part" "ConfigMap state names no part whose restore holds Flux: README.md tells how to clear it"
    # Flux goes on only towards the version that fits the data in place.
    if [ "$(get restored)" = "$held" ]; then
      [ "$ask_phase" = reverted ] || {
        reply failed "the data is the one of the backup, so Flux stays held: say reverted once main holds the old version of $part"
        exit 1
      }
    elif [ "$ask_phase" = reverted ]; then
      reply failed "the restore of $part did not end, so Flux stays held: ask for the restore again"
      exit 1
    else
      if [ "$(get swapping)" = "$held" ]; then
        # the flag was written before the change, the databases tell the truth
        moved=""
        if [ -n "$databases" ]; then
          { find_primary && moved=$(sql "SELECT count(*) FROM pg_database WHERE datname = '${part}_moved'"); } || {
            say "Postgres does not answer: the next run tries again"; exit 0
          }
        fi
        [ "$moved" = 0 ] || {
          reply failed "the backup already took the place of the data of $part, so the new version cannot go on with it and Flux stays held: ask for the restore again"
          exit 1
        }
      fi
      start_workloads "$(get replicas)" || {
        say "the workloads of $part were not scaled up: the next run tries again"
        exit 0
      }
      say "$part keeps its new version and its data, and its workloads start again"
    fi
    put let_go=yes touched= replicas= swapping= swapped= stopped=
    release_flux
    ;;
  backup)
    [ "$now" -lt "$until" ] || idle "the ask for a backup of $ask_part ended at $ask_deadline: it is stale and ignored"
    if [ -n "$held" ]; then
      [ "$(get let_go)" != yes ] || idle ""
      refuse "Flux is still held for the move $held of $(get held_part)"
    fi
    put restored= touched= replicas= swapping= swapped=
    begin backup base
    work
    ;;
  merge)
    [ "$now" -ge "$until" ] || idle "$ask_part moves: without a verdict its backup is restored at $ask_deadline"
    if [ "$(get restored)" != "$ask_id" ]; then
      [ "$now" -lt $((until + STALE)) ] || [ "$(get let_go)" != yes ] || idle ""
      [ "$now" -lt $((until + STALE)) ] ||
        halt "stale:$ask_id" "the verdict on $ask_part was due at $ask_deadline, more than a day ago: the ask is stale and ignored, the part stays as it is"
      ! stores_nothing || idle "no verdict on $ask_part came until $ask_deadline: it stores nothing, so only the revert of its merge takes it back, which is factoryd's"
      say "no verdict on $ask_part came until $ask_deadline: its backup is restored"
      begin_restore
    fi
    reply restored "the backup of $ask_part is back since an earlier ask, and Flux is held until main holds the old version"
    ;;
  restore)
    if [ "$(get restored)" != "$ask_id" ]; then
      [ "$now" -lt $((until + STALE)) ] || idle "the ask for a restore of $ask_part ended at $ask_deadline, more than a day ago: it is stale and ignored"
      ! stores_nothing || {
        reply restored "$ask_part stores nothing, so nothing was restored and Flux runs on: the revert of the merge brings the old version back"
        exit 0
      }
      begin_restore
    fi
    reply restored "the backup of $ask_part is back since an earlier ask, and Flux is held until main holds the old version"
    ;;
esac
