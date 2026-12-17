<p align="center">
  <img src="./img/brand/inbuxa-lockup-light.svg" alt="inbuxa" height="140">
</p>

<h3 align="center">
  The test lab for inbuxa on Kubernetes
</h3>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-2dd4bf?style=flat-square"></a>
  <a href="https://github.com/inbuxa/inbuxa-k8s-lab/actions/workflows/e2e.yml"><img alt="End to end" src="https://img.shields.io/github/actions/workflow/status/inbuxa/inbuxa-k8s-lab/e2e.yml?branch=main&label=e2e&style=flat-square"></a>
  <a href="https://community.coffeylabs.org/c/inbuxa/5"><img alt="Forum: community.coffeylabs.org" src="https://img.shields.io/badge/forum-community.coffeylabs.org-0f766e?style=flat-square"></a>
  <a href="https://discord.gg/nqcY4TKfAn"><img alt="Chat on Discord" src="https://img.shields.io/discord/1523538164084637797?label=discord&logo=discord&logoColor=white&color=5865f2&style=flat-square"></a>
</p>

---

> [!NOTE]
> Development happens on [git.coffeylabs.org/inbuxa/inbuxa-k8s-lab](https://git.coffeylabs.org/inbuxa/inbuxa-k8s-lab); the copy on GitHub is a read-only mirror, and where the end-to-end runs happen.
> Report issues at **[git.coffeylabs.org/inbuxa/inbuxa-k8s-lab/issues](https://git.coffeylabs.org/inbuxa/inbuxa-k8s-lab/issues)**, join discussions at **[community.coffeylabs.org](https://community.coffeylabs.org)**, or chat on **[Discord](https://discord.gg/nqcY4TKfAn)**.

Where [the inbuxa Helm chart](https://git.coffeylabs.org/inbuxa/inbuxa-charts)
is tested on real clusters: end to end, upgrades, failures and load. It's
for developing the chart, not for running mail; the chart's repository says
how to install it.

`lab/e2e.sh` is the whole lab from nothing: the cluster, the chart with the
images the next chart release names (inbuxa-charts `release/suite.yaml`),
seeded, then mail, the webmail and the console, timing each part. It wants
inbuxa-charts checked out next to this repository (or `CHART_REPO=`), and
kind, kubectl and Helm, which `lab/tools.sh` installs at pinned versions,
each checked against its published checksum. CI runs it on GitHub's amd64
and arm64 runners on each Kubernetes minor in `lab/kubernetes.json`, nightly
and on every push (`.github/workflows/e2e.yml`), and each chart branch in
inbuxa-charts calls the same workflow for its own commit.

`lab/chart/mailcheck.sh` is every client check against an installed chart,
in one command: SMTP in, submission, IMAP, JMAP, SMTP out to an outside
server (an SMTP sink in the cluster, `lab/chart/mail-sink.yaml`), CalDAV,
CardDAV, the webmail signing in across both replicas and the console. It's
what `e2e.sh` runs after the install, and what to run after changing the
lab by hand.

`lab/chart/singleton-test.sh` checks the two core pods take turns with the
scheduler's and the alerts' work (server #437): each role has exactly one
holder; when the holder's server process is killed (SIGKILL, from its kind
node) its roles are taken over once the lease runs out, within two lease
periods; and when the holder is deleted, as a rollout or a drain would,
its leases are handed over at the next round. `e2e.sh` runs it after the
client checks.

`lab/chart/chaos-test.sh` breaks things with mail flowing, a message a
second, and checks that every message the server accepted arrived exactly
once: a server pod killed, a node drained, the PostgreSQL primary failed
over, NATS restarted, S3 frozen for 60 s. CI runs it nightly on the newest
Kubernetes minor, both architectures (`CHAOS=1 lab/e2e.sh`).

`INSTALL_WITH=argocd lab/e2e.sh` (or `flux`) installs the chart through
Argo CD or Flux instead of Helm, from a Helm repository in the cluster
(`lab/gitops/gitops.sh`), then checks what GitOps can get wrong
(`lab/gitops/gitops-test.sh`). Nothing is applied again unchanged and no
Secret changes across refreshes. The controller puts a hand edit back. An
upgrade with every image pinned by digest rolls everything without signing
out webmail tabs left open across it or failing one of their requests. Then the 27.1 crossing from a 2026.x
store, as changes to the controller's spec: refused, then acknowledged.
Under Argo CD the chart's generated secrets are off and the Secrets are
made first; Flux runs Helm, so the chart keeps its own. CI runs both
nightly, on the newest minor and both architectures.

`lab/chart/webmail-restart-test.sh` restarts the webmail under open tabs
and checks no request failed and every live-update stream came back.
`RESTART=` names other Deployments to restart under them instead, such as
the server's groups or the console.

`lab/soak/soak.sh start` is the soak: a week (`SOAK_DAYS`) of steady load
on an installed chart, with a different chaos scenario each day. Mail in
every 10 s and out to the sink every minute, two IMAP clients in IDLE (all
from this host, through the load balancer), and three webmail tabs in a pod.
Each day ends with a report (`day-N.md` in `~/.cache/inbuxa-lab/soak`):
mail sent, arrived, late, lost or doubled, IDLE notices and drops, webmail
failures, and every pod restart or replacement, planned (during chaos) or
not. `report.md` sums up the run, and the run's history is kept from its
first minute: every total at the start of each hour (`hourly.jsonl`) and
each node's and pod's CPU and memory every five minutes (`resources.jsonl`,
when the cluster has the metrics API). It passes with no message lost or
doubled, no unplanned restart, and every chaos scenario recovered. It runs as a systemd user unit, so
`soak.sh status` and `stop` work from any shell, and `start` resumes a
stopped run. `SOAK_DAY=1800 SOAK_DAYS=2 CHAOS_AFTER=300` tries it in an
hour.

`lab/vmcluster/cluster.sh` is the release soak's cluster: three k3s nodes
and a sink as KVM machines on one host, with no root and no change to the
host's network. The nodes run Cilium in place of flannel and kube-proxy,
and its egress gateway sends the server's outbound mail from one address.
The sink machine stands in for the internet: mail in reaches the mail
Service through it with a PROXY v2 header, and it takes mail out only from
the egress address, so mail that skips the gateway counts as lost.
`cluster.sh up` runs CoreDNS on two nodes, as a single copy takes the
cluster's DNS with it when its node loses power.
`cluster.sh up`, then `cluster.sh install` (the data layer and the chart,
through `e2e.sh`), then the soak with `lab/vmcluster/soak.env` sourced. On
these machines a day's faults can include pulling a node's plug for ten
minutes (`node-off`) and a rolling upgrade (`rolling-upgrade`). It needs a
Debian 13 cloud image, k3s's binary and airgap images, and Cilium's chart,
cached under `~/.cache/inbuxa-lab` (the header of `cluster.sh` says where),
and about 19 GB of memory.

`lab/report.sh` is for release-candidate testers on their own cluster: the
Kubernetes version and distribution, the nodes' OS, kernel, runtime and
architecture, the network plugin and load balancer, the Pod Security level
and anything it refused, the chart and image versions, each component's
pods, and any test results (`--results FILE`), as a block to paste into a
report. It only reads. Names, registries, addresses and hostnames are left
out, and the block is scrubbed of anything shaped like an IP address or a
hostname, unless `--include-names`.

`lab/up.sh` is just the cluster: kind, Kyverno and the policies, MetalLB,
and the data layer (CloudNativePG, NATS, Garage). It adds the Helm
repositories it needs; the versions are pinned in `lab/versions.env`.
`lab/down.sh` removes it all.

The `inbuxa` namespace enforces Pod Security "restricted" and the policies in
`lab/policy/defaults.yaml`: a read-only root, no service-account token (except
the upgrade Job's), secrets never in the environment, and a deny-all
NetworkPolicy over every pod. `lab/policy/policy-test.sh` checks that the
chart passes them and that a bad value is refused.

## License

Free software under the [Apache License 2.0](LICENSE), and a Coffey Labs
project.
