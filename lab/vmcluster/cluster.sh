#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Coffey Labs LLC
# SPDX-License-Identifier: Apache-2.0
#
# The soak cluster (K-L11, the plan's section 7): three k3s nodes and a sink,
# as KVM machines on this host. No root and no change to the host's network:
#
#   - each machine has two network cards. The first is QEMU's user network:
#     the internet (image pulls), and SSH from this host on 127.0.0.1.
#   - the second joins a private segment, 10.77.0.0/24, carried by multicast
#     on the host's loopback, so nothing reaches the LAN. The nodes are
#     .11-.13, the sink .20, the egress address .50 (on soak-1), and MetalLB
#     hands out .100-.119 (the mail Service .100, the lab's sink .101).
#
# k3s runs all three nodes as servers (embedded etcd, so one can be powered
# off), with Cilium in place of flannel and kube-proxy, and Cilium's egress
# gateway sending the server's mail for the sink out from 10.77.0.50.
#
# The sink machine stands in for the internet (sink-proxy.py):
#   - mail in: this host's 127.0.0.1:12525/12465/12993 reach it, and it
#     passes each connection to the mail Service with a PROXY v2 header.
#   - mail out: it takes SMTP on 10.77.0.20:25 only from 10.77.0.50, and
#     passes it to the lab's sink (chart/mail-sink.yaml) at 10.77.0.101. Mail
#     from any other address is refused, so mail that skips the egress
#     gateway never arrives, and the soak counts it lost.
#
#   lab/vmcluster/cluster.sh up         machines, k3s, Cilium, the egress policy,
#                                       CoreDNS on two nodes
#   lab/vmcluster/cluster.sh install    then the data layer and the chart (e2e.sh)
#   lab/vmcluster/cluster.sh status
#   lab/vmcluster/cluster.sh down       power everything off (disks kept)
#   lab/vmcluster/cluster.sh destroy    power off and delete the disks
#   lab/vmcluster/cluster.sh off NODE   pull the plug on a node (chaos)
#   lab/vmcluster/cluster.sh on NODE    start it again
#   lab/vmcluster/cluster.sh sh NODE 'command'   as root on a node
#   lab/vmcluster/cluster.sh ssh NODE
#
# NODE is a Kubernetes node name: soak-1, soak-2, soak-3 (or soak-sink).
# VMDIR holds the disks and state (default ~/.cache/inbuxa-lab/vmcluster).
# Needs, cached under LAB_CACHE (~/.cache/inbuxa-lab): a Debian 13
# genericcloud image (debian13/base.qcow2), the k3s binary and its airgap
# images (k3s/$K3S_VERSION/), and the Cilium chart (cilium/).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../versions.env"
LAB_CACHE="${LAB_CACHE:-$HOME/.cache/inbuxa-lab}"
VMDIR="${VMDIR:-$LAB_CACHE/vmcluster}"
NODE_MEM="${NODE_MEM:-6144}"
NODE_CPUS="${NODE_CPUS:-3}"
NODE_DISK_GB="${NODE_DISK_GB:-40}"
SINK_MEM="${SINK_MEM:-768}"
KCTX="${KCTX:-inbuxa-soak}"
KUBECONFIG_FILE="$VMDIR/kubeconfig"
SEGMENT="230.0.77.1:7701"
NODES=(soak-1 soak-2 soak-3)
declare -A IP=([soak-1]=10.77.0.11 [soak-2]=10.77.0.12 [soak-3]=10.77.0.13 [soak-sink]=10.77.0.20)
declare -A SSHP=([soak-1]=2231 [soak-2]=2232 [soak-3]=2233 [soak-sink]=2234)
declare -A MACN=([soak-1]=11 [soak-2]=12 [soak-3]=13 [soak-sink]=20)
EGRESS_IP=10.77.0.50
MAIL_LB=10.77.0.100
SINK_LB=10.77.0.101
API_PORT=16443

say() { printf '== %s\n' "$*"; }
fail() { echo "!! $*" >&2; exit 1; }
known() { [ -n "${IP[$1]:-}" ] || fail "no machine $1 (soak-1, soak-2, soak-3, soak-sink)"; }
pidfile() { echo "$VMDIR/$1/qemu.pid"; }
running() { local p; p="$(cat "$(pidfile "$1")" 2>/dev/null)" && kill -0 "$p" 2>/dev/null; }
ssh_() {
  local m="$1"; shift
  ssh -i "$VMDIR/id_ed25519" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=5 -o BatchMode=yes -o LogLevel=ERROR -p "${SSHP[$m]}" lab@127.0.0.1 "$@"
}
scp_() {
  local m="$1"; shift
  scp -q -i "$VMDIR/id_ed25519" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o BatchMode=yes -o LogLevel=ERROR -P "${SSHP[$m]}" "$@"
}
wait_ssh() {
  for _ in $(seq 1 120); do ssh_ "$1" true 2>/dev/null && return 0; sleep 2; done
  fail "$1 never answered on SSH (console: $VMDIR/$1/console.log)"
}

seed() { # <machine>: the cloud-init seed, made once
  local m="$1" d="$VMDIR/$1" extra="" files=""
  [ -f "$d/seed.iso" ] && return 0
  [ "$m" = soak-1 ] && extra="          - $EGRESS_IP/24"
  if [ "$m" = soak-sink ]; then
    files="  - path: /usr/local/bin/sink-proxy.py
    permissions: '0755'
    encoding: b64
    content: $(base64 -w0 "$HERE/sink-proxy.py")
  - path: /etc/systemd/system/sink-proxy.service
    content: |
      [Unit]
      Description=The soak's internet: mail in with PROXY v2, mail out from the egress address only
      After=network-online.target
      Wants=network-online.target
      [Service]
      ExecStart=/usr/bin/python3 -u /usr/local/bin/sink-proxy.py
      Environment=MAIL_LB=$MAIL_LB SINK_LB=$SINK_LB SINK_ADDR=${IP[soak-sink]} EGRESS_IP=$EGRESS_IP
      Restart=always
      RestartSec=2
      [Install]
      WantedBy=multi-user.target
runcmd:
  - [systemctl, daemon-reload]
  - [systemctl, enable, --now, sink-proxy.service]"
  fi
  cat >"$d/meta-data" <<EOF
instance-id: $m
local-hostname: $m
EOF
  cat >"$d/network-config" <<EOF
version: 2
ethernets:
  eth0:
    match: {macaddress: "52:54:00:77:01:${MACN[$m]}"}
    set-name: eth0
    dhcp4: true
  eth1:
    match: {macaddress: "52:54:00:77:00:${MACN[$m]}"}
    set-name: eth1
    addresses:
          - ${IP[$m]}/24
$extra
EOF
  cat >"$d/user-data" <<EOF
#cloud-config
users:
  - name: lab
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$VMDIR/id_ed25519.pub")
growpart: {mode: auto, devices: ['/']}
resize_rootfs: true
write_files:
  - path: /etc/inbuxa-lab
    content: |
      A soak node (inbuxa-k8s-lab, lab/vmcluster). Nothing on it is kept.
$files
EOF
  cloud-localds -N "$d/network-config" "$d/seed.iso" "$d/user-data" "$d/meta-data"
}

start() { # <machine>
  local m="$1" d="$VMDIR/$1" mem="$NODE_MEM" cpus="$NODE_CPUS" fwd
  running "$m" && return 0
  fwd="hostfwd=tcp:127.0.0.1:${SSHP[$m]}-:22"
  [ "$m" = soak-1 ] && fwd="$fwd,hostfwd=tcp:127.0.0.1:$API_PORT-:6443"
  if [ "$m" = soak-sink ]; then
    mem="$SINK_MEM" cpus=1
    fwd="$fwd,hostfwd=tcp:127.0.0.1:12525-:25,hostfwd=tcp:127.0.0.1:12465-:465,hostfwd=tcp:127.0.0.1:12993-:993"
  fi
  # Each machine in its own systemd scope when there's a user manager: a
  # machine started from a service (the soak's node-off, a boot-time
  # starter) would otherwise die with that service's cgroup when it ends
  local scope=()
  if command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
    scope=(systemd-run --user --scope --quiet --collect --unit "inbuxa-vm-$m-$(date +%s)")
  fi
  "${scope[@]}" qemu-system-x86_64 -name "$m" -enable-kvm -cpu host -m "$mem" -smp "$cpus" \
    -drive "file=$d/disk.qcow2,if=virtio,format=qcow2" \
    -drive "file=$d/seed.iso,if=virtio,format=raw,readonly=on" \
    -netdev "user,id=n0,$fwd" -device "virtio-net-pci,netdev=n0,mac=52:54:00:77:01:${MACN[$m]}" \
    -netdev "socket,id=n1,mcast=$SEGMENT,localaddr=127.0.0.1" \
    -device "virtio-net-pci,netdev=n1,mac=52:54:00:77:00:${MACN[$m]}" \
    -display none -serial "file:$d/console.log" \
    -monitor "unix:$d/monitor.sock,server,nowait" \
    -pidfile "$(pidfile "$m")" -daemonize
}

machine() { # <machine>: disk, seed, started, answering
  local m="$1" d="$VMDIR/$1" gb="$NODE_DISK_GB"
  mkdir -p "$d"
  [ "$m" = soak-sink ] && gb=8
  [ -f "$d/disk.qcow2" ] || qemu-img create -q -f qcow2 -F qcow2 -b "$VMDIR/base.qcow2" "$d/disk.qcow2" "${gb}G"
  seed "$m"
  start "$m"
  wait_ssh "$m"
}

k3s() { # <node>: k3s as a server, from the cached binary and images
  local n="$1" kdir="$LAB_CACHE/k3s/$K3S_VERSION" join=""
  if ssh_ "$n" 'systemctl is-active --quiet k3s'; then return 0; fi
  [ "$n" = soak-1 ] && join="cluster-init: true" || join="server: https://${IP[soak-1]}:6443"
  ssh_ "$n" 'sudo mkdir -p /var/lib/rancher/k3s/agent/images /etc/rancher/k3s && sudo chown lab /var/lib/rancher/k3s/agent/images'
  ssh_ "$n" 'test -x /usr/local/bin/k3s' || {
    scp_ "$n" "$kdir/k3s" "lab@127.0.0.1:/tmp/k3s"
    ssh_ "$n" 'sudo install -m 0755 /tmp/k3s /usr/local/bin/k3s && rm /tmp/k3s'
  }
  ssh_ "$n" 'test -f /var/lib/rancher/k3s/agent/images/k3s-airgap-images-amd64.tar.zst' ||
    scp_ "$n" "$kdir/k3s-airgap-images-amd64.tar.zst" "lab@127.0.0.1:/var/lib/rancher/k3s/agent/images/"
  ssh_ "$n" "sudo tee /etc/rancher/k3s/config.yaml >/dev/null" <<EOF
token-file: /etc/rancher/k3s/token
$join
node-name: $n
node-ip: ${IP[$n]}
advertise-address: ${IP[$n]}
tls-san: [127.0.0.1, ${IP[$n]}]
flannel-backend: none
disable-network-policy: true
disable-kube-proxy: true
disable: [traefik, servicelb]
write-kubeconfig-mode: "0600"
EOF
  ssh_ "$n" "umask 077; sudo tee /etc/rancher/k3s/token >/dev/null" <"$VMDIR/token"
  ssh_ "$n" "sudo tee /etc/systemd/system/k3s.service >/dev/null" <<'EOF'
[Unit]
Description=k3s (the soak cluster)
Wants=network-online.target
After=network-online.target
[Service]
Type=notify
KillMode=process
Delegate=yes
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
TimeoutStartSec=0
Restart=always
RestartSec=5s
ExecStartPre=-/sbin/modprobe br_netfilter
ExecStartPre=-/sbin/modprobe overlay
ExecStart=/usr/local/bin/k3s server
[Install]
WantedBy=multi-user.target
EOF
  # Type=notify: returns once this server has joined (etcd and the API up)
  ssh_ "$n" 'sudo systemctl daemon-reload && sudo systemctl enable --now k3s'
}

kubeconfig() {
  ssh_ soak-1 'sudo cat /etc/rancher/k3s/k3s.yaml' \
    | sed -e "s|https://127.0.0.1:6443|https://127.0.0.1:$API_PORT|" -e "s|: default$|: $KCTX|" >"$VMDIR/kubeconfig.new"
  chmod 600 "$VMDIR/kubeconfig.new"
  mv "$VMDIR/kubeconfig.new" "$KUBECONFIG_FILE"
}
K() { kubectl --kubeconfig "$KUBECONFIG_FILE" --context "$KCTX" "$@"; }

cilium() {
  local chart="$LAB_CACHE/cilium/cilium-$CILIUM_VERSION.tgz"
  [ -f "$chart" ] || fail "no Cilium chart at $chart"
  # ipam kubernetes: the nodes' own pod ranges (10.42.0.0/16), not Cilium's
  # default 10.0.0.0/8, which holds QEMU's user network (10.0.2.0/24)
  helm --kubeconfig "$KUBECONFIG_FILE" --kube-context "$KCTX" upgrade --install cilium "$chart" -n kube-system \
    --set kubeProxyReplacement=true --set k8sServiceHost=127.0.0.1 --set k8sServicePort=6443 \
    --set ipam.mode=kubernetes --set routingMode=tunnel --set tunnelProtocol=vxlan \
    --set 'devices={eth0,eth1}' --set nodePort.directRoutingDevice=eth1 \
    --set bpf.masquerade=true --set egressGateway.enabled=true \
    --set operator.replicas=1 --wait --timeout 15m >/dev/null
}

egress() {
  K apply -f - >/dev/null <<EOF
# The server's mail for the sink leaves from $EGRESS_IP, on soak-1
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata: {name: inbuxa-mail-out}
spec:
  selectors:
    - podSelector:
        matchLabels:
          io.kubernetes.pod.namespace: inbuxa
          app.kubernetes.io/component: server
  destinationCIDRs: ["${IP[soak-sink]}/32"]
  egressGateway:
    nodeSelector: {matchLabels: {kubernetes.io/hostname: soak-1}}
    egressIP: $EGRESS_IP
EOF
}

# Cluster DNS on two nodes. k3s runs one CoreDNS; when the node it's on
# loses power, no pod can resolve a name (the PostgreSQL Service, say) until
# Kubernetes gives up on the node and starts it elsewhere, about six minutes.
# k3s's manifest has no replica count and already spreads the pods across
# nodes, so the count set here stays; the budget keeps a drain from taking
# both at once.
coredns() {
  K -n kube-system scale deploy/coredns --replicas=2 >/dev/null
  K apply -f - >/dev/null <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: coredns, namespace: kube-system}
spec:
  minAvailable: 1
  selector: {matchLabels: {k8s-app: kube-dns}}
EOF
  K -n kube-system rollout status deploy/coredns --timeout=300s >/dev/null
}

up() {
  command -v cloud-localds >/dev/null || fail "needs cloud-localds (cloud-image-utils)"
  [ -w /dev/kvm ] || fail "no writable /dev/kvm"
  mkdir -p "$VMDIR" && chmod 700 "$VMDIR"
  [ -f "$VMDIR/base.qcow2" ] || cp "$LAB_CACHE/debian13/base.qcow2" "$VMDIR/base.qcow2"
  [ -f "$VMDIR/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C soak-lab -f "$VMDIR/id_ed25519"
  [ -f "$VMDIR/token" ] || (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$VMDIR/token")
  say "machines"
  for m in "${NODES[@]}" soak-sink; do machine "$m" & done
  wait
  say "k3s"
  k3s soak-1
  kubeconfig
  for n in soak-2 soak-3; do k3s "$n"; done
  say "Cilium $CILIUM_VERSION"
  cilium
  K wait node --all --for=condition=Ready --timeout=600s >/dev/null
  egress
  coredns
  K get nodes -o wide | awk '{print "   " $1, $2, $6}'
  say "up: KUBECONFIG=$KUBECONFIG_FILE kubectl --context $KCTX"
}

install() {
  # The data layer, MetalLB on the segment, the chart with PROXY v2 from the
  # sink: lab/e2e.sh, stopping after the client checks
  KUBECONFIG="$KUBECONFIG_FILE" KCTX="$KCTX" LAB_CLUSTER=existing \
    LB_POOL="10.77.0.100-10.77.0.119" LB_INTERFACE=eth1 \
    E2E_VALUES="$HERE/values-soak.yaml" E2E_INSTALL_ONLY=1 \
    LB_ADDR=127.0.0.1 MAIL_PORTS="25=12525,465=12465,993=12993" \
    SINK_HOST="${IP[soak-sink]}" SINK_LB_IP="$SINK_LB" \
    STATE="${STATE:-$VMDIR/state}" "$HERE/../e2e.sh"
}

status() {
  for m in "${NODES[@]}" soak-sink; do
    if running "$m"; then echo "   $m up (ssh 127.0.0.1:${SSHP[$m]})"; else echo "   $m off"; fi
  done
  [ -f "$KUBECONFIG_FILE" ] && running soak-1 && K get nodes 2>/dev/null | sed 's/^/   /' || true
  running soak-sink && ssh_ soak-sink 'cat /run/sink-proxy.json 2>/dev/null' | sed 's/^/   sink: /' || true
}

powerdown() { # <machine>: a clean shutdown, or the plug after 60 s
  local m="$1"
  running "$m" || return 0
  printf 'system_powerdown\n' | timeout 5 nc -U "$VMDIR/$m/monitor.sock" >/dev/null 2>&1 || true
  for _ in $(seq 1 60); do running "$m" || return 0; sleep 1; done
  kill "$(cat "$(pidfile "$m")")" 2>/dev/null || true
}

case "${1:-}" in
  up) up ;;
  install) install ;;
  status) status ;;
  down) for m in soak-sink "${NODES[@]}"; do powerdown "$m"; done ;;
  destroy)
    for m in soak-sink "${NODES[@]}"; do powerdown "$m"; done
    rm -rf "${VMDIR:?}"/soak-* "$KUBECONFIG_FILE"
    echo "   disks removed (base image, key and token kept in $VMDIR)" ;;
  off) known "$2"; running "$2" || exit 0; kill -KILL "$(cat "$(pidfile "$2")")"; rm -f "$(pidfile "$2")"; echo "   $2: plug pulled" ;;
  on) known "$2"; start "$2"; wait_ssh "$2"; echo "   $2: started" ;;
  sh) known "$2"; ssh_ "$2" sudo sh -c "$(printf '%q' "$3")" ;;
  ssh) known "$2"; ssh_ "$2" ;;
  *) sed -n '4,40p' "$0"; exit 2 ;;
esac
