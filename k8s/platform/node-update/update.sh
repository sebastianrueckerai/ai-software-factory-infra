#!/bin/sh
# Moves the nodes to TALOS and then the cluster to KUBERNETES (the two
# versions-*.env), one step per run; a run that dies is taken up by the next.
# talos/README.md tells the steps and how to clear a failed version.
#   update.sh nodes       Talos, node by node
#   update.sh kubernetes  Kubernetes, once every node runs TALOS
#
# ConfigMap state: phase (idle, waiting, booting, settling, canary, and
# k8s-upgrading, k8s-settling, k8s-canary), goal (upgrade or rollback), node,
# target, from, boot (the node's boot id before its restart), since (when the
# phase began), drained (when its first drain began), coredns (its hash before
# Kubernetes moved), etcd (the image that the node ran before), canary (the id asked), tries (0 until an upgrade ended
# without a restart), proven_talos (the target whose canary passed on the first
# node), retry_after, stopped_by (the mode that wrote stopped), snapshot_for (the
# key of the backup of part-guard whose etcd snapshot stands) and snapshot (its
# file), which part-guard reads. factoryd reads
# phase and seven more: seen_talos and seen_kubernetes, the wanted version that
# the part's job read last, the first thing its run writes; done_talos and
# done_kubernetes, the version that the whole part runs with its canary passed;
# failed_talos and failed_kubernetes, the one that did not get there, kept until
# the next target starts; and stopped, why the job stopped by itself, set exactly
# while that reason stands.
set -eu
mode=${1:?nodes or kubernetes}
now=$(date +%s)
image=${TALOS%@*} # the name and tag; Talos gets the whole reference
wanted=${image##*:}
schematic=${image%:*} schematic=${schematic##*/}
DAY=86400 HEALTHY=900 SETTLED=1800 CANARY=14400 DRAIN=3600 LANDED=600

say() { echo "$*"; }
get() { printf '%s' "$state" | jq -r --arg k "$1" '.data[$k] // ""'; }
put() { # key=value...
  patch=$(jq -n '{data: ([$ARGS.positional[] | index("=") as $i | {key: .[:$i], value: .[$i + 1:]}] | from_entries)}' --args "$@")
  state=$(kubectl -n node-update patch configmap state --type merge -p "$patch" -o json)
}
age() { echo $((now - $(get since))); }
# A stop that a human must see: the run fails, which the alert "Job failed"
# or, inside a move, factoryd's reading of stopped brings to a card. The same stop
# fails one run, not every run after it.
halt() { # <key> <what happened and what the job does next>
  say "STOP: $2"
  [ "$(get stopped)" != "$1" ] || exit 0
  put "stopped=$1" "stopped_by=$mode"
  exit 1
}
# The reason of the stop is gone. While a node goes back, its version's failure
# stands all the same.
past() { # <pattern of the stop>
  # shellcheck disable=SC2254 # a pattern on purpose
  case $(get stopped) in
    $1)
      left=""
      case "$(get goal) $(get phase)" in "rollback waiting" | "rollback booting") left="failed:talos:$(get target)" ;; esac
      put "stopped=$left"
      ;;
  esac
}
# The two jobs share the state, and only the one that stopped can tell that its
# reason is gone when it has nothing to start.
mine() { [ -n "$(get stopped)" ] && [ "$(get stopped_by)" = "$mode" ]; }

# The versions files change without a human, so they can name a release and its
# digest and nothing else: neither another host nor another image.
names_makers() {
  release='v[0-9]+[.][0-9]+[.][0-9]+' digest='@sha256:[0-9a-f]{64}'
  matches() { # <name> <value> <pattern> <what it must be> <file>
    # no line that differs: grep alone would pass a second line
    ! printf '%s\n' "$2" | grep -vqxE "$3" ||
      halt "refused:$1:$2" "$5 sets $1 to '$2', which is not $4: nothing was started and nothing goes on until it is"
  }
  matches TALOS "$TALOS" "factory[.]talos[.]dev/installer/[0-9a-f]{64}:$release$digest" "an installer of factory.talos.dev with its version and digest" versions-talos.env
  matches TALOSCTL "$TALOSCTL" "ghcr[.]io/siderolabs/talosctl:$release$digest" "ghcr.io/siderolabs/talosctl with its version and digest" versions-talos.env
  matches ETCD "$ETCD" "registry[.]k8s[.]io/etcd:$release$digest" "registry.k8s.io/etcd with its version and digest" versions-job.env
  matches PAUSE "$PAUSE" "registry[.]k8s[.]io/pause:[0-9]+[.][0-9]+([.][0-9]+)?$digest" "registry.k8s.io/pause with its version and digest" versions-job.env
  matches KUBERNETES "$KUBERNETES" "$release" "a release like v1.2.3" versions-kubernetes.env
}

# next: b is newer than a by at most one minor
compare() {
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    n = "^[0-9]+[.][0-9]+[.][0-9]+$"
    if (a !~ n || b !~ n) { print "unreadable"; exit }
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) { x[i] += 0; y[i] += 0 }
    if (y[1] < x[1] || y[1] == x[1] && (y[2] < x[2] || y[2] == x[2] && y[3] < x[3])) print "downgrade"
    else if (y[1] != x[1] || y[2] > x[2] + 1) print "jump"
    else print (a == b ? "same" : "next") }'
}
# A version that the job will never reach is a failed one: factoryd puts the
# old pin back on it.
refuse() { # <talos or kubernetes> <running> <wanted>
  case $(compare "$2" "$3") in
    next | same) return 0 ;;
    downgrade) why="older than the running $2: the job never goes back. Put a newer version there" ;;
    jump) why="more than one minor after the running $2: put the next minor there first" ;;
    *) why="which cannot be compared with the running '$2': it needs a release like v1.2.3" ;;
  esac
  put "failed_$1=$3"
  halt "refused:$1:$3" "versions-$1.env wants $1 $3, $why"
}
# Ends the run when nothing may start: the wanted version failed before, or it
# is the old one again after a newer one failed, and what is left of that one
# stays. Else done_<part> says that everything runs it.
settled() { # <talos or kubernetes> <wanted> <the versions that differ from it, a line each>
  failed=$(get "failed_$1")
  [ "$failed" != "$2" ] || {
    case $(get stopped) in *":$2" | *":$2:"*) ;; *) ! mine || put "stopped=failed:$1:$2" ;; esac
    say "$1 $2 is marked as failed: nothing to do until versions-$1.env names another version (talos/README.md tells how to clear it)"; exit 0
  }
  if [ -z "$3" ]; then
    ! mine || put stopped=
    [ "$(get "done_$1")" = "$2" ] || put "done_$1=$2"
    say "everything runs $1 $2: nothing to do"; exit 0
  fi
  [ "$(printf '%s\n' "$3" | sort -u)" != "$failed" ] || [ "$(compare "$failed" "$2")" != downgrade ] || {
    case $(get stopped) in *":$failed" | *":$failed:"*) ;; *) ! mine || put stopped= ;; esac
    say "versions-$1.env wants $1 $2 again after $failed failed, and what runs $failed stays there: nothing to do until a newer version"; exit 0
  }
}

# The wanted version may start: of the earlier stops only this job's own stand,
# and only those that a start still has to get past. One of the other job ends
# here too, or factoryd would take it for this move's; its failed mark stays.
fresh() { # <wanted>
  case $(get stopped) in
    cordoned:* | schematic:* | store:* | "images:$1:"* | "gaveup:"*":$1:"* | "snapshot:$1") mine || put stopped= ;;
    *) past '?*' ;;
  esac
}

facts() { nodes=$(kubectl get nodes -o json); }
node() { printf '%s' "$nodes" | jq -r --arg n "$1" ".items[] | select(.metadata.name == \$n) | $2"; }
ip() { node "$1" '[.status.addresses[] | select(.type == "InternalIP") | .address][0]'; }
is_ready() { [ "$(node "$1" '.status.conditions[] | select(.type == "Ready") | .status')" = True ]; }
names() { printf '%s' "$nodes" | jq -r '.items[].metadata.name'; }
versions() { printf '%s' "$nodes" | jq -r '.items[] | .metadata.name + " " + ((.status.nodeInfo.osImage | capture("\\((?<v>v[^)]*)\\)").v) // "unknown")'; }

# An image volume is mounted without execution, so the program is copied.
tools() {
  [ -s /talosctl/talosctl ] ||
    halt "no-talosctl" "the image of TALOSCTL in versions-talos.env holds no /talosctl: nothing was started"
  cp /talosctl/talosctl /tmp/talosctl
  chmod 755 /tmp/talosctl
  client=$(/tmp/talosctl version --client --short | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1)
  [ "$client" = "$wanted" ] ||
    halt "talosctl:$client:$wanted" "TALOSCTL in versions-talos.env is $client and TALOS is $wanted: they must be the same version, nothing was started"
  past no-talosctl
  past 'talosctl:*'
}
t() { # <node> <talosctl arguments>
  a=$(ip "$1"); shift
  /tmp/talosctl -e "$a" -n "$a" "$@"
}
# The version that the node itself answers, empty while it is away. The client
# prints its own first.
talos_of() {
  answer=$(timeout 60 /tmp/talosctl -e "$(ip "$1")" -n "$(ip "$1")" version --short 2>/dev/null) || return 0
  printf '%s\n' "$answer" | sed -n '/^Server:/,$p' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1 || true
}
schematic_of() { timeout 60 /tmp/talosctl -e "$(ip "$1")" -n "$(ip "$1")" get extensions 2>/dev/null | awk '$6 == "schematic" {print $7}'; }
# etcd's members agree, every node is Ready and schedulable: Talos's own check
healthy() {
  first=$(names | head -1)
  members=$(for n in $(names); do ip "$n"; done | paste -sd, -)
  t "$first" health --wait-timeout 2m --control-plane-nodes "$members" >/tmp/health 2>&1
}

# why: what is wrong on the node itself, empty when it is sound. Talos's own
# check above wants every node schedulable, and the node stays cordoned until
# it has proved itself.
node_sound() { # <node>
  why=$(kubectl -n kube-system get pods --field-selector "spec.nodeName=$1" -o json | jq -r '[.items[]
    | select(.status.phase == "Pending" or .status.phase == "Running")
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True") | not)
    | .metadata.name] | if . == [] then "" else "not ready on it: " + join(", ") end')
  [ -z "$why" ] || return 0
  etcd_whole "" || why="etcd on $away does not answer: $(tail -1 /tmp/etcd)"
}
# away: the first node, but for the named one, whose etcd does not answer
etcd_whole() { # <node to leave out, or empty>
  for away in $(names); do
    [ "$away" != "$1" ] || continue
    timeout 60 /tmp/talosctl -e "$(ip "$away")" -n "$(ip "$away")" etcd status >/tmp/etcd 2>&1 || return 1
  done
}

# bad: every workload of the platform that is not whole. A customer project's
# own workloads and the agents' namespaces do not count: a broken app of theirs
# must not hold the nodes back. A database whose primary is on its way to another
# instance is not whole. The timelines in its status say nothing: the operator
# reads them at a switchover and maybe not again for hours.
look() {
  objects=$(kubectl get namespaces,deployments,statefulsets,daemonsets -A -o json)
  clusters='{"items": []}'
  cnpg=$(kubectl api-resources --api-group=postgresql.cnpg.io -o name)
  [ -z "$cnpg" ] || clusters=$(kubectl get clusters.postgresql.cnpg.io -A -o json)
  bad=$(printf '%s\n%s' "$objects" "$clusters" | jq -rs '
    [.[].items[]] as $all
    | [$all[] | select(.kind == "Namespace") | .metadata
        | select((.name | startswith("factory-agents-")) or (.labels["factory/project"] != null and .labels["factory/objects"] != "seed"))
        | .name] as $skip
    | [$all[] | select(.kind != "Namespace") | select(.metadata.namespace | IN($skip[]) | not)
        | .status as $s
        | select(
            if .kind == "DaemonSet" then ($s.numberReady // 0) < ($s.desiredNumberScheduled // 0)
            elif .kind == "Cluster" then ($s.readyInstances // 0) < .spec.instances
              or $s.currentPrimary != $s.targetPrimary
            else ($s.readyReplicas // 0) < (.spec.replicas // 1) end)
        | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"]
    | join(", ")')
}

# The pods that leave a node last exist. Without them the drain would take the
# store away together with those that pull from it, and say nothing.
stored() { [ -n "$(kubectl get pods -A -l "app.kubernetes.io/name=$STORE" -o name)" ]; }

# other: the first image that the wanted Talos does not start with
fits() {
  starts=$(/tmp/talosctl image k8s-bundle)
  for other in "$ETCD" "$PAUSE"; do
    printf '%s\n' "$starts" | grep -qxF "${other%@*}" || return 1
  done
}

# No start while the database's backup and Forgejo's dump run (02:00 to 03:00 UTC).
in_window() {
  clock=$(date -u +%H%M)
  [ "$clock" -ge 0130 ] && [ "$clock" -lt 0330 ]
}
# Every fact that must hold before a node or Kubernetes starts to move.
ready_to_start() {
  # looked at before the waits below, which can last for hours
  stop=$(get stopped) n=${stop#*:}
  n=${n%%:*}
  case $stop in
    cordoned:*) [ "$(node "$n" '.spec.unschedulable // false')" = true ] || past 'cordoned:*' ;;
    schematic:*)
      tools
      [ "$stop" = "schematic:$n:$schematic" ] && [ "$(schematic_of "$n")" != "$schematic" ] || past 'schematic:*'
      ;;
    store:*) { [ "$stop" = "store:$STORE" ] && ! stored; } || past 'store:*' ;;
    images:*)
      tools
      ! fits || past 'images:*'
      ;;
  esac
  if [ "$now" -lt "$(get retry_after | grep . || echo 0)" ]; then
    say "the last try gave up: the next one starts after $(date -u -d "@$(get retry_after)" '+%F %H:%M') UTC"; exit 0
  fi
  ! in_window || {
    say "no start between 01:30 and 03:30 UTC, the time of the backups"; exit 0
  }
  for n in $(names); do
    is_ready "$n" || {
      say "$n is not Ready: nothing was started, the next run looks again"; exit 0
    }
    [ "$(node "$n" '.spec.unschedulable // false')" = false ] || {
      halt "cordoned:$n" "$n is cordoned, not by this job: nothing was started. The job waits and goes on by itself once $n is uncordoned"
    }
  done
  look
  [ -z "$bad" ] || {
    say "not ready: $bad: nothing was started, the next run looks again"; exit 0
  }
  tools
  healthy || {
    say "talosctl health fails: $(tail -1 /tmp/health): nothing was started, the next run looks again"; exit 0
  }
}

# The label keeps this job's pods off the node (cronjob.yaml). A lone node has
# no other place for them.
hold() {
  [ "$(names | wc -l)" = 1 ] || kubectl label node "$1" --overwrite "factory/node-update=$(get target)" >/dev/null
  kubectl cordon "$1" >/dev/null
}
release() {
  kubectl uncordon "$1" >/dev/null
  kubectl label node "$1" factory/node-update- >/dev/null
  put drained=
}

ask_canary() { # <phase> <node> <target>
  id="$3-$now"
  put "phase=$1" "canary=$id" "since=$now"
  kubectl -n factory patch configmap node-canary-request --type merge \
    -p "$(jq -n --arg id "$id" --arg node "$2" --arg target "$3" '{data: {id: $id, node: $node, target: $target}}')" >/dev/null
  say "canary $id asked on $2: the job waits for factory/node-canary-result, 4 hours at most"
}
# verdict: proven, failed or empty
canary_verdict() {
  # a canary asked by a run that died before the request is asked again
  asked=$(kubectl -n factory get configmap node-canary-request -o json | jq -r '.data.id // ""')
  [ "$asked" = "$(get canary)" ] || ask_canary "$(get phase)" "$(get node)" "$(get target)"
  answer=$(kubectl -n factory get configmap node-canary-result --ignore-not-found -o json)
  verdict=$(printf '%s' "${answer:-null}" | jq -r --arg id "$(get canary)" 'if .data.id == $id then .data.result // "" else "" end')
  case $verdict in proven | failed) ;; *) verdict="" ;; esac
  [ -n "$verdict" ] || [ "$(age)" -le $CANARY ] || verdict=failed
}

# --- the nodes

# The next node: the fewest volumes with one copy first, a database primary's last.
choose() {
  primaries=""
  pairs=$(printf '%s' "$clusters" | jq -r '.items[] | "\(.metadata.namespace)/\(.status.currentPrimary)"')
  for p in $pairs; do primaries="$primaries $(kubectl -n "${p%/*}" get pod "${p#*/}" -o jsonpath='{.spec.nodeName}')"; done
  claims=$(kubectl get persistentvolumeclaims -A -o json)
  next=$(printf '%s\n%s' "$nodes" "$claims" | jq -rs --arg v "($wanted)" --arg primaries "$primaries" '
    [.[1].items[] | select(.spec.storageClassName == "local-path" and .metadata.labels["cnpg.io/cluster"] == null)
      | .metadata.annotations["volume.kubernetes.io/selected-node"]] as $volumes
    | [.[0].items[] | select(.status.nodeInfo.osImage | contains($v) | not) | .metadata.name]
    | sort_by(. as $n | [($primaries | split(" ") | index($n) != null), ([$volumes[] | select(. == $n)] | length), $n])[0]')
}

start_node() {
  behind=$(versions | awk -v v="$wanted" '$2 != v')
  settled talos "$wanted" "$(echo "$behind" | awk '{print $2}')"
  for v in $(echo "$behind" | awk '{print $2}' | sort -u); do refuse talos "$v" "$wanted"; done
  fresh "$wanted"
  ready_to_start
  stored ||
    halt "store:$STORE" "no pod of the cluster has the label app.kubernetes.io/name=$STORE, so the job cannot tell the pods of the store that the nodes pull from. Set STORE in k8s/platform/node-update/cronjob.yaml to the label they have now: nothing was started"
  fits ||
    halt "images:$wanted:$other" "Talos $wanted does not start with ${other%@*}, which versions-job.env names: it must name the etcd and the pause of 'talosctl image k8s-bundle', nothing was started"
  for n in $(names); do
    runs=$(schematic_of "$n")
    [ "$runs" = "$schematic" ] ||
      halt "schematic:$n:$schematic" "$n runs schematic '$runs' and versions-talos.env names $schematic: an update in place must keep the extensions, nothing was started"
  done
  choose
  put phase=waiting goal=upgrade "node=$next" "target=$wanted" "from=$(versions | awk -v n="$next" '$1 == n {print $2}')" "since=$now" "etcd=$(t "$next" get etcdspec etcd -o jsonpath='{.spec.image}')" tries=0 drained= retry_after=0 stopped= failed_talos= done_talos=
  hold "$next"
  say "$next is cordoned for Talos $wanted (now $(get from)): the next run waits for its agent pods"
}

give_up() { # <why>
  [ "$goal" = upgrade ] || [ -z "$drained" ] ||
    halt "held:$node:$target" "$1: $node is not healthy on Talos $target and cannot go back to $from while they run. It stays cordoned, and the job goes on when they have ended"
  release "$node"
  if [ "$goal" = rollback ]; then
    put phase=idle
    halt "gaveup:$node:$target" "$1: $node stays on Talos $target, which is marked as failed. A human decides; the job starts no other node on $target"
  fi
  put phase=idle "retry_after=$((now + DAY))"
  halt "gaveup:$node:$target:$now" "$1: $node is uncordoned and still on Talos $from. The job tries again in 24 hours"
}

# What the new Talos starts with comes onto the node while the store serves.
# After the restart Talos asks for no image whose tag is there, and pulls one
# that is missing by its tag, from the maker where the store does not answer.
# The digest is looked at here, since that pull has none.
bring() { # <containerd's namespace> <name:tag@digest>
  has=$(digest_on_node "$1" "${2%@*}")
  [ "$has" != "${2#*@}" ] || return 0
  [ -z "$has" ] || t "$node" image remove --namespace "$1" "${2%@*}" || return 1
  t "$node" image pull --namespace "$1" "${2%@*}" || return 1
  has=$(digest_on_node "$1" "${2%@*}")
  [ "$has" = "${2#*@}" ] || {
    say "${2%@*} came with the digest '$has': it is not the store's"; return 1
  }
}
digest_on_node() { t "$node" image list --namespace "$1" | awk -v i="$2" '$2 == i {print $3}'; }

drain() { # <names of the pods that stay>
  # shellcheck disable=SC2086 # empty or one flag
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --force $evict --timeout 15m \
    --pod-selector "app.kubernetes.io/name notin ($1)"
}
# The pods that the drain sent away pull their images from the store, and it or
# its gateway may go with this node: those with a place elsewhere get ready
# there first, for 10 minutes at most. One that is tied to the node has none.
landed() {
  end=$(($(date +%s) + LANDED)) begun=$(date -u -d "@$drained" +%FT%TZ) coming="the API server did not answer"
  while sleep 5; do
    all=$(kubectl get pods -A -o json) || all=""
    [ -z "$all" ] || coming=$(printf '%s' "$all" | jq -r --arg begun "$begun" --arg node "$node" '[.items[]
      | select(.metadata.creationTimestamp >= $begun and .metadata.deletionTimestamp == null and .spec.nodeName != $node)
      | select(any(.metadata.ownerReferences[]?; .kind | IN("ReplicaSet", "StatefulSet", "Cluster")))
      | select(.status.phase == "Pending" or .status.phase == "Running")
      | select(any(.status.conditions[]?; .type == "PodScheduled" and .status == "False" or .type == "Ready" and .status == "True") | not)
      | "\(.metadata.namespace)/\(.metadata.name)"] | join(", ")')
    [ -n "$coming" ] || return 0
    [ "$(date +%s)" -lt "$end" ] || {
      say "not ready elsewhere after 10 minutes, $node restarts all the same: $coming"; return 0
    }
  done
}

restart_node() {
  if [ "$goal" = upgrade ] && [ "$target" != "$wanted" ]; then
    release "$node"
    put phase=idle stopped=
    say "versions-talos.env now wants Talos $wanted, not $target: $node is uncordoned, the next run starts again"; exit 0
  fi
  hold "$node"
  # Before the drain the node serves and may wait a day for its sessions. A
  # drain that began has taken down what is tied to the node, such as Forgejo:
  # the checks before the drain would see that and never go on, and an hour
  # of it is the most.
  drained=$(get drained)
  over=false
  if [ -n "$drained" ] && [ "$goal" = upgrade ]; then
    [ $((now - drained)) -le $DRAIN ] || over=true
  else
    [ "$(age)" -le $DAY ] || over=true
  fi
  pods=$(kubectl get pods -A --field-selector "spec.nodeName=$node" -o json | jq -r '[.items[]
    | select(.metadata.namespace | startswith("factory-agents-") and (startswith("factory-agents-gate-") | not))
    | select(.status.phase == "Pending" or .status.phase == "Running")
    | "\(.metadata.namespace)/\(.metadata.name)"] | join(", ")')
  if [ -n "$pods" ]; then
    ! $over || give_up "agent pods held $node too long ($pods)"
    say "$node waits for its agent pods, $(($(age) / 60)) minutes so far: $pods"; exit 0
  fi
  past 'held:*'
  if [ -z "$drained" ]; then
    ! in_window || {
      say "$node has no agent pod left, and no restart starts between 01:30 and 03:30 UTC: it waits, cordoned"; exit 0
    }
    [ "$goal" = rollback ] || look
    if [ "$goal" = upgrade ] && [ -n "$bad" ]; then
      ! $over || give_up "workloads were not ready for 24 hours ($bad)"
      say "$node has no agent pod left, but these are not ready: $bad: the next run looks again"; exit 0
    fi
  fi
  count=$(names | wc -l)
  [ "$count" = 1 ] || [ "$NODE_NAME" != "$node" ] || {
    say "this run is on $node itself: the next run should start on another node and restart it"; exit 0
  }
  tools
  # Talos 1.13 and newer restarts a node without a look at etcd's quorum. A
  # node that goes back may be the one whose etcd is ill.
  spared=""
  [ "$goal" != rollback ] || spared=$node
  etcd_whole "$spared" || {
    if $over; then
      [ "$goal" = rollback ] || give_up "etcd was not whole ($away did not answer)"
      halt "etcd:$node:$target" "etcd on $away does not answer, so $node cannot go back to $from: it stays cordoned, and the job goes on when etcd answers"
    fi
    say "etcd on $away does not answer: $(tail -1 /tmp/etcd): $node is not restarted, the next run looks again"; exit 0
  }
  past 'etcd:*'
  if [ "$goal" = rollback ]; then
    t "$node" image pull --namespace system "$(get etcd)" || say "the etcd of Talos $from did not come: the node pulls it itself"
  elif [ -z "$drained" ]; then
    { t "$node" image pull --namespace system "$TALOS" && bring system "$ETCD" && bring cri "$PAUSE"; } || {
      ! $over || give_up "the images for Talos $target did not come from the store"
      say "$node did not get the images for Talos $target (the lines above say why): the next run tries again"; exit 0
    }
  fi
  [ -n "$drained" ] || {
    drained=$now
    put "drained=$now"
  }
  # OpenBao's budget never lets its one server go and its volume ties it to
  # its node: it stops with the restart. A lone node has nowhere to move a
  # pod to, so there the drain deletes. With several, the store goes last.
  stay="openbao, node-update" evict=""
  if [ "$count" = 1 ]; then
    evict=--disable-eviction
    drain "$stay"
  else
    drain "$stay, $STORE" && landed && drain "$stay"
  fi || {
    if [ "$goal" = upgrade ]; then
      ! $over || give_up "the drain of $node did not end for an hour"
      say "the drain of $node did not end in 15 minutes (the lines above name the pods): the next run tries again"; exit 0
    fi
    say "the drain of $node did not end; its sessions have ended, so the way back does not wait for the rest"
  }
  put phase=booting "since=$(date +%s)" "boot=$(node "$node" .status.nodeInfo.bootID)"
  if [ "$goal" = rollback ]; then
    say "$node goes back to Talos $from"
    t "$node" rollback || say "talosctl rollback ended with an error: the next run reads the node"
    exit 0
  fi
  say "$node goes from Talos $from to $target"
  # without a wait: talosctl would wait 30 minutes for a node that comes back
  # sick, and the next run looks at it anyway
  if t "$node" upgrade --image "$TALOS" --drain=false --wait=false --progress plain; then
    say "$node restarts: the next run checks it"
  else
    say "talosctl upgrade ended with an error: the next run reads the node"
  fi
}

# While a node goes down, its kubelet turns every new pod away, and a DaemonSet
# waits longer before each new try, up to 15 minutes. Without Cilium's the node
# does not get Ready. Once the dead pod is gone the next one comes at once. A
# Job's pods stay: they hold its log. By UID, since an operator makes a pod
# again under the same name.
clear_dead() { # <node>
  dead=$(kubectl get pods -A --field-selector "spec.nodeName=$1,status.phase=Failed" -o json | jq -r '.items[]
    | select(all(.metadata.ownerReferences[]?; .kind != "Job"))
    | "/api/v1/namespaces/\(.metadata.namespace)/pods/\(.metadata.name) \(.metadata.uid)"')
  printf '%s\n' "$dead" | while read -r path uid; do
    [ -n "$path" ] || continue
    printf '{"preconditions": {"uid": "%s"}}' "$uid" | kubectl delete --raw "$path" -f - >/dev/null 2>&1 || continue
    say "deleted the dead pod ${path#/api/v1/namespaces/}"
  done
}

check_node() {
  tools
  clear_dead "$node"
  runs=$(talos_of "$node")
  restarted=false
  [ "$(node "$node" .status.nodeInfo.bootID)" = "$(get boot)" ] || restarted=true

  if [ "$goal" = rollback ]; then
    if [ "$runs" = "$from" ] && $restarted && is_ready "$node"; then
      release "$node"
      past 'norollback:*'
      put phase=idle
      say "$node is back on Talos $from, Ready and uncordoned: Talos $target stays marked as failed"; exit 0
    fi
    # sent again only while the node still runs the version it is to leave: a
    # second rollback of a node that went back would bring that version again
    if ! $restarted && [ "$runs" = "$target" ]; then
      say "$node did not restart yet: the rollback to $from is sent again"
      t "$node" rollback || say "talosctl rollback ended with an error"
    fi
    [ "$(age)" -le $HEALTHY ] ||
      halt "norollback:$node:$target" "$node answers Talos '$runs' and is not back on $from 15 minutes after the rollback: a human must look at it. It stays cordoned, and the job goes on when it is back"
    say "$node answers Talos '$runs' after the rollback, $(($(age) / 60)) minutes so far: the next run looks again"; exit 0
  fi

  why="its Talos API answers '$runs'"
  if [ "$runs" = "$target" ]; then
    has=$(schematic_of "$node")
    if [ "$has" != "$schematic" ]; then
      why="it runs schematic '$has', not $schematic"
    elif ! $restarted || ! is_ready "$node"; then
      why="Kubernetes does not see it restarted and Ready"
    else
      node_sound "$node"
      if [ -z "$why" ]; then
        release "$node"
        put phase=settling "since=$now" stopped=
        say "$node runs Talos $target with its extensions, Ready, etcd whole: uncordoned, the next run checks the workloads"; exit 0
      fi
    fi
  elif [ "$runs" = "$from" ] && $restarted && is_ready "$node"; then
    release "$node"
    put phase=idle "failed_talos=$target"
    halt "rolledback:$node:$target" "$node restarted and runs Talos $from again: $target did not boot and Talos went back by itself. $node is uncordoned, $target is marked as failed and no other node gets it"
  fi
  [ "$(age)" -gt $HEALTHY ] || {
    say "$node is not healthy yet, $(($(age) / 60)) minutes so far: $why"; exit 0
  }
  if [ "$runs" = "$target" ]; then
    put phase=waiting goal=rollback "since=$now" "failed_talos=$target"
    halt "unhealthy:$node:$target" "$node runs Talos $target and is not healthy after 15 minutes ($why): $target is marked as failed, no other node gets it, and the next runs roll $node back to $from once it has no agent pod"
  elif [ "$runs" = "$from" ] && is_ready "$node"; then
    if [ "$(get tries)" = 0 ]; then
      put phase=waiting tries=1 "since=$now" stopped=
      say "$node still runs Talos $from without a restart: the upgrade failed or its run was killed. The next run tries it once more"; exit 0
    fi
    release "$node"
    put phase=idle "failed_talos=$target"
    halt "norestart:$node:$target" "$node still runs Talos $from without a restart after two tries: the upgrade failed (the log of the run before says why). $node is uncordoned and $target is marked as failed. The new image may be installed already, then the next restart boots it"
  fi
  halt "gone:$node:$target" "$node is not healthy 15 minutes after its restart ($why), and without its Talos API the job cannot roll it back: a human must look at its console. It stays cordoned, no other node starts, and the job goes on when it answers"
}

# The nodes are free again. After the last one the part is done: Kubernetes can
# start before the next run for the nodes would say so.
free_nodes() {
  if [ -n "$(versions | awk -v v="$target" '$2 != v')" ]; then put phase=idle; else put phase=idle "done_talos=$target"; fi
}

settle_node() {
  look
  tools
  healthy || bad="${bad:+$bad, }talosctl health ($(tail -1 /tmp/health))"
  if [ -n "$bad" ]; then
    [ "$(age)" -le $SETTLED ] ||
      halt "unsettled:$node:$target" "30 minutes after $node came back on Talos $target these are not ready: $bad. No other node starts; the job goes on by itself when they are"
    say "$node is back on Talos $target, not ready yet: $bad"; exit 0
  fi
  past 'unsettled:*'
  if [ "$(get proven_talos)" = "$target" ]; then
    free_nodes
    say "$node is done, every workload is ready: the next run takes the next node"
  else
    ask_canary canary "$node" "$target"
  fi
}

judge_node() {
  canary_verdict
  case $verdict in
    proven)
      put "proven_talos=$target"
      free_nodes
      say "the canary proved Talos $target on $node: the next run takes the next node"
      ;;
    failed)
      put phase=waiting goal=rollback "since=$now" "failed_talos=$target"
      hold "$node"
      halt "canary:$node:$target" "the canary failed on $node with Talos $target, or gave no answer in 4 hours: $target is marked as failed, and $node goes back to $from once its agent pods end"
      ;;
    *) say "the canary $(get canary) has no answer yet, $(($(age) / 60)) minutes so far" ;;
  esac
}

# --- Kubernetes

# snapshot: the new file in the claim. etcd holds 116 MB (January 2027) and a night
# can move several parts, so the newest ten stay.
snapshot_etcd() {
  snapshot=/snapshots/etcd-$(server_version)-$(date -u +%Y%m%dT%H%M%S).db
  t "$(names | head -1)" etcd snapshot "$snapshot.new" && [ -s "$snapshot.new" ] || {
    rm -f "$snapshot.new"
    return 1
  }
  mv "$snapshot.new" "$snapshot"
  # shellcheck disable=SC2012 # the names are this script's own
  ls -1t /snapshots/etcd-*.db | tail -n +11 | xargs -r rm -f
  say "etcd snapshot $snapshot, $(wc -c <"$snapshot") bytes"
}
# part-guard makes a backup before a change of the base layer and has no way to
# the nodes: this job makes its etcd snapshot, once for each backup. A failed one
# is tried again by the next run, until part-guard gives up.
guard_snapshot() {
  asked=$(kubectl -n part-guard get configmap state --ignore-not-found -o json) || return 0
  asked=$(printf '%s' "${asked:-null}" | jq -r '.data // {} | select(.job == "backup") | .key // ""')
  [ -n "$asked" ] && [ "$asked" != "$(get snapshot_for)" ] || return 0
  tools
  if snapshot_etcd; then
    put "snapshot_for=$asked" "snapshot=${snapshot##*/}"
  else
    say "the etcd snapshot for part-guard failed (the lines above say why): the next run tries again"
  fi
}

server_version() { kubectl version -o json | jq -r .serverVersion.gitVersion; }
kubelets() { printf '%s' "$nodes" | jq -r '[.items[].status.nodeInfo.kubeletVersion] | unique | join(" ")'; }
# Flux's CoreDNS file by its content, or none where Flux does not hold it
coredns() {
  kubectl -n kube-system get configmap coredns -o json |
    jq -r 'if .metadata.labels["kustomize.toolkit.fluxcd.io/name"] then .data | tojson | @base64 else "none" end' | sha256sum | cut -d' ' -f1
}

start_kubernetes() {
  have=$(server_version)
  settled kubernetes "$KUBERNETES" "$(echo "$have $(kubelets)" | tr ' ' '\n' | grep -vxF "$KUBERNETES" || true)"
  behind=$(versions | awk -v v="$wanted" '$2 != v {print $1}' | paste -sd' ' -)
  [ -z "$behind" ] || {
    ! mine || put stopped=
    say "not every node runs Talos $wanted yet ($behind): Kubernetes waits"; exit 0
  }
  [ "$(get failed_talos)" != "$wanted" ] || {
    ! mine || put stopped=
    say "Talos $wanted is marked as failed: Kubernetes waits"; exit 0
  }
  for v in $have $(kubelets); do refuse kubernetes "$v" "$KUBERNETES"; done
  fresh "$KUBERNETES"
  ready_to_start
  snapshot_etcd ||
    halt "snapshot:$KUBERNETES" "the etcd snapshot failed (the lines above say why): Kubernetes stays at $have, the next run tries again"
  put phase=k8s-upgrading "node=$(names | head -1)" "target=$KUBERNETES" "from=$have" "since=$now" "coredns=$(coredns)" stopped= failed_kubernetes= done_kubernetes=
  move_kubernetes
}

# a run that died in the middle comes back here: upgrade-k8s goes on from
# where it was
move_kubernetes() {
  target=$(get target) from=$(get from)
  say "Kubernetes goes from $from to $target"
  # upgrade-k8s writes Talos's own CoreDNS file over Flux's, which leads git's
  # name to the gateway: put back at once, not at Flux's next round
  kubectl -n kube-system get configmap coredns -o json |
    jq 'select(.metadata.labels["kustomize.toolkit.fluxcd.io/name"]) | {data}' >/tmp/coredns.json
  moved=true
  t "$(names | head -1)" upgrade-k8s --to "${target#v}" --endpoint "https://$KUBERNETES_SERVICE_HOST:443" \
    --with-docs=false --with-examples=false || moved=false
  [ ! -s /tmp/coredns.json ] ||
    kubectl -n kube-system patch configmap coredns --type merge --patch-file /tmp/coredns.json >/dev/null
  $moved || {
    put phase=idle "failed_kubernetes=$target"
    halt "k8s:$target" "upgrade-k8s to $target failed (the lines above say why): the cluster may be between $from and $target, and there is no automatic way back. $target is marked as failed; clear the mark to let the job go on from there"
  }
  put phase=k8s-settling "since=$(date +%s)"
  say "Kubernetes $target is in place: the next run checks the workloads"
}

# The node with the most memory that no pod requests: the canary's session is
# pinned, and on a full node it would wait until the canary fails. The nodes'
# own canary needs no such look, since its node was just drained.
roomy() {
  {
    printf '%s\n' "$nodes"
    kubectl get pods -A -o json
  } | jq -rs '
    def bytes: capture("^(?<n>[0-9.]+)(?<unit>[A-Za-z]*)$")
      | (.n | tonumber) * ({"Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "k": 1000, "M": 1000000, "G": 1000000000}[.unit] // 1);
    [.[1].items[] | select(.status.phase == "Pending" or .status.phase == "Running")
      | {node: .spec.nodeName, asks: ([.spec.containers[]?.resources.requests.memory // "0" | bytes] | add // 0)}] as $pods
    | .[0].items | max_by(. as $n | (.status.allocatable.memory | bytes) - ([$pods[] | select(.node == $n.metadata.name) | .asks] | add // 0))
    | .metadata.name'
}

settle_kubernetes() {
  look
  server=$(server_version) lets=$(kubelets) why=""
  if [ "$server $lets" != "$target $target" ]; then
    why="the API server runs $server and the kubelets $lets"
  elif [ -n "$bad" ]; then
    why="not ready: $bad"
  elif [ "$(coredns)" != "$(get coredns)" ]; then
    why="kube-system/coredns is not the one from before: upgrade-k8s wrote Talos's own and Flux has not put k8s/platform/coredns.yaml back"
  else
    tools
    healthy || why="talosctl health fails: $(tail -1 /tmp/health)"
  fi
  if [ -n "$why" ]; then
    [ "$(age)" -le $SETTLED ] ||
      halt "k8s-unsettled:$target" "30 minutes after Kubernetes moved to $target: $why. There is no automatic way back; the job goes on by itself when this is right"
    say "Kubernetes $target, not settled yet: $why"; exit 0
  fi
  past 'k8s-unsettled:*'
  node=$(roomy)
  put "node=$node"
  ask_canary k8s-canary "$node" "$target"
}

judge_kubernetes() {
  canary_verdict
  case $verdict in
    proven)
      put phase=idle "done_kubernetes=$target"
      say "the canary proved Kubernetes $target: the update is done"
      ;;
    failed)
      put phase=idle "failed_kubernetes=$target"
      halt "k8s-canary:$target" "the canary failed on Kubernetes $target, or gave no answer in 4 hours. There is no automatic way back: the cluster stays on $target and a human decides. The etcd snapshot from before is in the claim etcd-snapshots"
      ;;
    *) say "the canary $(get canary) has no answer yet, $(($(age) / 60)) minutes so far" ;;
  esac
}

# --- one run

# The lock is held by a pod's UID and is free once that pod no longer runs.
# replace carries the resourceVersion, so of two runs that saw it free one wins.
lease=$(kubectl -n node-update get lease node-update -o json)
holder=$(printf '%s' "$lease" | jq -r '.spec.holderIdentity // ""')
running=$(kubectl -n node-update get pods -o json | jq -r --arg u "$holder" '.items[]
  | select(.metadata.uid == $u and .status.phase == "Running" and .metadata.deletionTimestamp == null) | .metadata.name')
[ -z "$running" ] || [ "$holder" = "$POD_UID" ] || {
  say "the run $running is at work: this one ends"; exit 0
}
printf '%s' "$lease" | jq --arg u "$POD_UID" '.spec.holderIdentity = $u' | kubectl replace -f - >/dev/null || {
  say "another run took the lock first: this one ends"; exit 0
}

state=$(kubectl -n node-update get configmap state -o json)
# before all else: until then factoryd takes stopped for the version before
case $mode in nodes) part=talos pin=$wanted ;; *) part=kubernetes pin=$KUBERNETES ;; esac
[ "$(get "seen_$part")" = "$pin" ] || put "seen_$part=$pin"
facts
names_makers
for n in TALOS TALOSCTL ETCD PAUSE KUBERNETES; do past "refused:$n:*"; done
# what tools stopped at, looked at in every phase
case $(get stopped) in no-talosctl | talosctl:*) tools ;; esac
phase=$(get phase) goal=$(get goal) node=$(get node) target=$(get target) from=$(get from)

case $mode in
  nodes)
    kept=$(kubectl -n node-update get persistentvolumeclaim etcd-snapshots --ignore-not-found -o name)
    [ -n "$kept" ] || kubectl create -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: etcd-snapshots, namespace: node-update}
spec:
  storageClassName: local-path
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 5Gi}}
EOF
    [ "$(get stopped)" = "phase:$phase" ] || past 'phase:*'
    case $phase in
      "" | idle) start_node ;;
      waiting) restart_node ;;
      booting) check_node ;;
      settling) settle_node ;;
      canary) judge_node ;;
      k8s-*) say "Kubernetes is being updated ($phase): the nodes wait" ;;
      *) halt "phase:$phase" "ConfigMap state names the unknown phase '$phase': set it to idle once no node is cordoned" ;;
    esac
    ;;
  kubernetes)
    guard_snapshot
    case $phase in
      "" | idle) start_kubernetes ;;
      k8s-upgrading)
        tools
        move_kubernetes
        ;;
      k8s-settling) settle_kubernetes ;;
      k8s-canary) judge_kubernetes ;;
      *) say "a node is being updated ($phase, $node): Kubernetes waits" ;;
    esac
    ;;
  *)
    echo "usage: update.sh nodes|kubernetes" >&2; exit 2
    ;;
esac
