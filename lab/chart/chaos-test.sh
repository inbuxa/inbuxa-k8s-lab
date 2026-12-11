#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Coffey Labs LLC
# SPDX-License-Identifier: Apache-2.0
#
# K-L4: faults with mail flowing. For each scenario, mailflow.py sends a
# message a second over SMTP (retrying like an MTA when refused), the fault
# happens, the lab recovers, and every message the server accepted has to
# arrive exactly once:
#
#   pod-kill      an mta pod and a front pod killed outright (no grace)
#   drain         a worker with server pods drained, then uncordoned
#   pg-failover   the PostgreSQL primary deleted: CloudNativePG promotes the
#                 replica
#   nats-restart  NATS restarted, one pod at a time
#   s3-outage     Garage frozen for 60 s (SIGSTOP; requests hang, as a
#                 stuck S3 does), then thawed
#   node-off      on the soak cluster only (NODE_POWER, vmcluster/): a node
#                 from NODE_OFF_FROM without Garage on it has its plug
#                 pulled for NODE_OFF_FOR seconds (600), then starts again
#   rolling-upgrade
#                 the chart upgraded to server UPGRADE_TO (CHART, the chart's
#                 directory) or, with no UPGRADE_TO, every Deployment rolled
#
#   lab/chart/chaos-test.sh
#   SCENARIOS="pg-failover s3-outage" lab/chart/chaos-test.sh
#
# KCTX picks another cluster than the kind lab; NODE_SH runs a command on
# one of its nodes (cluster.sh sh), in place of docker exec into kind's.
#
# On the lab's seeded install; ends with chart/mailcheck.sh, so everything
# still works after the lot. The drain skips the nodes with the PostgreSQL
# primary and Garage (whose data is an emptyDir in the lab, so it can't
# move); a node it cordons, and a frozen Garage, are put back on any exit.
set -euo pipefail

cd "$(dirname "$0")"
. ../versions.env
KCTX="${KCTX:-kind-$KIND_CLUSTER}"
K=(kubectl --context "$KCTX")
STATE="${STATE:-$HOME/.cache/inbuxa-lab}"
SCENARIOS="${SCENARIOS:-pod-kill drain pg-failover nats-restart s3-outage}"
WORK="$(mktemp -d)"
FLOW="" CORDONED="" FROZEN="" UNPLUGGED=""
cleanup() {
  [ -n "$FLOW" ] && kill "$FLOW" 2>/dev/null || true
  [ -n "$CORDONED" ] && "${K[@]}" uncordon "$CORDONED" >/dev/null 2>&1 || true
  [ -n "$FROZEN" ] && node_sh "$FROZEN" 'kill -CONT $(pgrep -x garage)' 2>/dev/null || true
  [ -n "$UNPLUGGED" ] && $NODE_POWER on "$UNPLUGGED" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
fail() { echo "!! $*" >&2; exit 1; }

lb() { [ -n "${LB_ADDR:-}" ] && { echo "$LB_ADDR"; return; }; "${K[@]}" -n inbuxa get svc inbuxa-mail -o jsonpath='{.status.loadBalancer.ingress[0].ip}'; }
# A shell command on a node: kind's are containers here
node_sh() { if [ -n "${NODE_SH:-}" ]; then $NODE_SH "$1" "$2"; else docker exec "$1" sh -c "$2"; fi; }
# The server back to full strength: every Deployment rolled out and ready
healthy() {
  for d in front mta core; do
    "${K[@]}" -n inbuxa rollout status "deploy/inbuxa-$d" --timeout=300s >/dev/null
  done
}
data_ready() {
  "${K[@]}" -n data wait cluster.postgresql.cnpg.io/inbuxa-pg --for=condition=Ready --timeout=600s >/dev/null
  "${K[@]}" -n data rollout status statefulset/nats --timeout=300s >/dev/null
  "${K[@]}" -n data rollout status deploy/garage --timeout=120s >/dev/null
}
node_of() { "${K[@]}" -n "$1" get pod "$2" -o jsonpath='{.spec.nodeName}'; }
primary() { "${K[@]}" -n data get cluster inbuxa-pg -o jsonpath='{.status.currentPrimary}'; }
garage_node() { "${K[@]}" -n data get pod -l app=garage -o jsonpath='{.items[0].spec.nodeName}'; }

pod_kill() {
  local mta front
  mta="$("${K[@]}" -n inbuxa get pods -l app.kubernetes.io/component=server,app.kubernetes.io/instance=inbuxa -o name | grep -m1 inbuxa-mta)"
  front="$("${K[@]}" -n inbuxa get pods -l app.kubernetes.io/component=server,app.kubernetes.io/instance=inbuxa -o name | grep -m1 inbuxa-front)"
  echo "   killing ${mta#pod/} and ${front#pod/}"
  "${K[@]}" -n inbuxa delete "$mta" "$front" --grace-period=0 --force --wait=false >/dev/null 2>&1
  sleep 5
  healthy
}

drain() {
  local garage pnode node servers
  garage="$(garage_node)"
  pnode="$(node_of data "$(primary)")"
  # A node with server pods, busiest first, never Garage's (its data is in
  # an emptyDir). The PostgreSQL primary's node only when no other has server
  # pods: a cluster that lost a node keeps its server pods where they moved,
  # and on three nodes that can leave no other pick (the operator moves the
  # primary off a cordoned node). Then any node but Garage's.
  servers="$("${K[@]}" -n inbuxa get pods -l app.kubernetes.io/component=server -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' \
    | sort | uniq -c | sort -rn | awk '{print $2}' | grep -vxF "$garage" || true)"
  node="$(grep -vxF "$pnode" <<<"$servers" | head -1 || true)"
  [ -n "$node" ] || node="$(head -1 <<<"$servers")"
  [ -n "$node" ] || node="$("${K[@]}" get nodes -o name | sed 's|^node/||' | grep -vxF "$garage" | head -1 || true)"
  [ -n "$node" ] || { echo "   no node to drain but Garage's; skipped"; return 0; }
  if [ "$node" = "$pnode" ]; then
    echo "   draining $node, with the PostgreSQL primary on it (Garage is on $garage)"
  else
    echo "   draining $node (Garage is on $garage, the PostgreSQL primary on $pnode)"
  fi
  CORDONED="$node"
  "${K[@]}" drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=300s >/dev/null 2>"$WORK/drain.err" \
    || { cat "$WORK/drain.err" >&2; return 1; }
  healthy
  "${K[@]}" uncordon "$node" >/dev/null
  CORDONED=""
  data_ready
}

pg_failover() {
  local old new=""
  old="$(primary)"
  echo "   deleting the primary, $old"
  "${K[@]}" -n data delete pod "$old" --wait=false >/dev/null
  for _ in $(seq 1 100); do
    new="$(primary)"
    [ -n "$new" ] && [ "$new" != "$old" ] && break
    sleep 3
  done
  [ "$new" != "$old" ] || { echo "   no new primary"; return 1; }
  echo "   new primary $new"
  data_ready
  healthy
}

nats_restart() {
  "${K[@]}" -n data rollout restart statefulset/nats >/dev/null
  "${K[@]}" -n data rollout status statefulset/nats --timeout=300s >/dev/null
  healthy
}

s3_outage() {
  local node
  node="$(garage_node)"
  echo "   freezing Garage on $node for 60 s"
  FROZEN="$node"
  node_sh "$node" 'kill -STOP $(pgrep -x garage)'
  sleep 60
  node_sh "$node" 'kill -CONT $(pgrep -x garage)'
  FROZEN=""
  echo "   thawed"
  healthy
}

node_off() {
  [ -n "${NODE_POWER:-}" ] || { echo "   needs NODE_POWER (the soak cluster's cluster.sh)"; return 1; }
  local garage node
  garage="$(garage_node)"
  # Garage keeps its data in an emptyDir: a pod moved off a dead node would
  # start empty, so its node keeps power
  node="$(tr ' ' '\n' <<<"${NODE_OFF_FROM:-}" | grep -vxF "$garage" | grep . | shuf -n1 || true)"
  [ -n "$node" ] || { echo "   no node in NODE_OFF_FROM without Garage; skipped"; return 0; }
  echo "   pulling the plug on $node for ${NODE_OFF_FOR:-600} s (Garage is on $garage)"
  UNPLUGGED="$node"
  $NODE_POWER off "$node" >/dev/null
  # The node has to drop out, or nothing was unplugged (a cluster.sh that
  # looks for the machines in the wrong place says nothing and exits 0)
  local t gone=""
  for t in $(seq 1 24); do
    sleep 5
    [ "$("${K[@]}" get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] || { gone=1; break; }
  done
  [ -n "$gone" ] || { echo "   $node still Ready 2 min after the plug: it never went off"; return 1; }
  echo "   $node NotReady after ~$(( t * 5 )) s"
  sleep "${NODE_OFF_FOR:-600}"
  $NODE_POWER on "$node" >/dev/null
  UNPLUGGED=""
  "${K[@]}" wait node "$node" --for=condition=Ready --timeout=600s >/dev/null
  echo "   $node back"
  data_ready
  healthy
}

rolling_upgrade() {
  if [ -n "${UPGRADE_TO:-}" ]; then
    echo "   upgrading the server to $UPGRADE_TO"
    helm --kube-context "$KCTX" -n inbuxa upgrade inbuxa "${CHART:?CHART, the chart directory}" --reuse-values \
      --set server.image.tag="$UPGRADE_TO" --wait --timeout 20m >/dev/null
  else
    echo "   no UPGRADE_TO: rolling every Deployment on the same images"
    for d in front mta core webmail console; do
      "${K[@]}" -n inbuxa rollout restart "deploy/inbuxa-$d" >/dev/null 2>&1 || true
    done
    sleep 5
  fi
  healthy
  for d in webmail console; do
    "${K[@]}" -n inbuxa rollout status "deploy/inbuxa-$d" --timeout=300s >/dev/null 2>&1 || true
  done
}

declare -A RESULT TOOK
for sc in $SCENARIOS; do
  fn="${sc//-/_}"
  declare -F "$fn" >/dev/null || fail "no scenario $sc"
  echo "== $sc"
  start=$(date +%s)
  rm -f "$WORK/stop"
  ACCOUNT=alice@lab.test PASSWORD_FILE="$STATE/alice.password" STOP_FILE="$WORK/stop" WAIT=420 \
    python3 mailflow.py "$(lb)" > "$WORK/$sc.log" 2>&1 &
  FLOW=$!
  sleep 15
  fault=0
  "$fn" || fault=$?
  sleep 20
  touch "$WORK/stop"
  flow=0; wait "$FLOW" || flow=$?; FLOW=""
  # The retries too: why each send was refused says what the fault did
  sed 's/^/   /' "$WORK/$sc.log"
  TOOK[$sc]=$(( $(date +%s) - start ))
  # A message missing: what the server's logs say about it, by its queue id
  # (delivered late, deferred and why, or nothing at all)
  for id in $(sed -n 's/^  queue id [0-9]*: \([0-9][0-9]*\)$/\1/p' "$WORK/$sc.log"); do
    echo "   -- the server's logs on queue id $id"
    "${K[@]}" -n inbuxa logs -l app.kubernetes.io/component=server --prefix --tail=-1 --since=30m 2>/dev/null \
      | sed 's/\x1b\[[0-9;]*m//g' | grep -wF -- "$id" | tail -20 | cut -c1-400 | sed 's/^/      /' || true
  done
  if [ "$fault" != 0 ]; then RESULT[$sc]="FAIL (the fault or the recovery)"
  elif [ "$flow" != 0 ]; then RESULT[$sc]="FAIL (mail lost or doubled)"
  else RESULT[$sc]="ok"; fi
done

echo "== after it all: every client check"
after=0
PORTS="${PORTS:-18080}" STATE="$STATE" ./mailcheck.sh >"$WORK/after.log" 2>&1 || after=$?
grep -E '^  (ok|FAIL)|^== every' "$WORK/after.log" || tail -20 "$WORK/after.log"

echo "== chaos"
bad=0
for sc in $SCENARIOS; do
  printf '   %-13s %-34s %ss\n' "$sc" "${RESULT[$sc]}" "${TOOK[$sc]}"
  [ "${RESULT[$sc]}" = ok ] || bad=1
done
[ "$after" = 0 ] || { echo "   the client checks failed afterwards"; bad=1; }
exit "$bad"
