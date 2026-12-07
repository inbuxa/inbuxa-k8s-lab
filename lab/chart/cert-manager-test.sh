#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Coffey Labs LLC
# SPDX-License-Identifier: Apache-2.0
#
# The mail certificate from cert-manager itself (server.certificates.
# certManager), as the Kubernetes guide's Certificates page says it works:
#   1. cert-manager (CERT_MANAGER_CHART) and a lab CA as a ClusterIssuer;
#   2. the chart asks for mx.lab.test with rotationPolicy Never: the
#      Certificate is issued, and IMAPS on the mail Service serves it;
#   3. a renewal (triggered as `cmctl renew` does): every connection gets
#      the new certificate within five minutes, no pod restarted, and the
#      key is the same one (Never, for DANE);
#   4. rotationPolicy Always and another renewal: a new key.
#
# On the lab's install as it runs now (its values read back from Helm), and
# puts them back afterwards. Leaves cert-manager installed, and removes the
# lab CA, the Certificate and its Secret.
#
#   lab/chart/cert-manager-test.sh
set -euo pipefail

cd "$(dirname "$0")"
. ../versions.env
CTX=kind-inbuxa-lab
K=(kubectl --context "$CTX" -n inbuxa)
H=(helm --kube-context "$CTX" -n inbuxa)
CHART="${CHART:-../../../inbuxa-charts/charts/inbuxa}"
NAME=mx.lab.test
CERT=inbuxa-mail-tls
fails=0
work=$(mktemp -d)

"${H[@]}" get values inbuxa -o yaml >"$work/values.yaml"
install() { # [helm args]: the lab's install as it was, plus these
  "${H[@]}" upgrade inbuxa "$CHART" -f "$work/values.yaml" "$@" --wait --timeout 10m >/dev/null
  for d in front mta core; do "${K[@]}" rollout status deploy/inbuxa-$d --timeout 5m >/dev/null; done
}
cleanup() {
  install >/dev/null 2>&1 || echo "!! couldn't put the chart back: helm upgrade with $work/values.yaml" >&2
  "${K[@]}" delete secret "$CERT" --ignore-not-found >/dev/null
  kubectl --context "$CTX" delete clusterissuer inbuxa-lab-ca inbuxa-lab-selfsigned --ignore-not-found >/dev/null
  kubectl --context "$CTX" -n cert-manager delete certificate inbuxa-lab-ca --ignore-not-found >/dev/null
  kubectl --context "$CTX" -n cert-manager delete secret inbuxa-lab-ca --ignore-not-found >/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

served() { # "<sha256 fingerprint> <sha256 of the public key>" IMAPS shows for $NAME
  openssl s_client -connect "$LB:993" -servername "$NAME" </dev/null 2>/dev/null >"$work/served" || true
  local fp key
  fp=$(openssl x509 -in "$work/served" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
  key=$(openssl x509 -in "$work/served" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | sha256sum | cut -c1-16)
  [ -n "$fp" ] && echo "$fp $key"
}
issuer_of_served() { openssl x509 -in "$work/served" -noout -issuer 2>/dev/null | sed 's/^issuer=//'; }
pods() { # the server pods not on their way out, with their restart counts
  "${K[@]}" get pods -l app.kubernetes.io/component=server \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.containerStatuses[0].restartCount} {.metadata.deletionTimestamp}{"\n"}{end}' |
    awk 'NF == 1 { printf "%s ", $1 }'
}
settle() { # until the last rollout's old pods are gone
  for _ in $(seq 60); do
    [ -z "$("${K[@]}" get pods -l app.kubernetes.io/component=server -o jsonpath='{.items[?(@.metadata.deletionTimestamp)].metadata.name}')" ] && return
    sleep 3
  done
}
check() { # <name> <got> <want>
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got $2, want $3"; fails=$((fails + 1)); fi
}
secret_cert() { "${K[@]}" get secret "$CERT" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2; }
renew() { # as cmctl renew does: the Issuing condition, set by hand
  local now; now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  "${K[@]}" patch certificate "$CERT" --subresource status --type json -p \
    "[{\"op\":\"add\",\"path\":\"/status/conditions/-\",\"value\":{\"type\":\"Issuing\",\"status\":\"True\",\"reason\":\"ManuallyTriggered\",\"message\":\"lab renewal\",\"lastTransitionTime\":\"$now\"}}]" >/dev/null
}
renewed() { # <old secret fingerprint>: until cert-manager writes a new one, then until IMAPS serves it everywhere
  local old="$1" new="" start streak=0
  for _ in $(seq 60); do new=$(secret_cert); [ "$new" != "$old" ] && break; sleep 2; done
  [ "$new" != "$old" ] || { echo "FAIL cert-manager didn't renew"; fails=$((fails + 1)); return; }
  start=$(date +%s)
  while [ $(($(date +%s) - start)) -lt 300 ] && [ "$streak" -lt 8 ]; do
    if [ "$(served | cut -d' ' -f1)" = "$new" ]; then streak=$((streak + 1)); else streak=0; sleep 5; fi
  done
  check "every connection gets the renewed certificate ($(($(date +%s) - start))s)" "$streak" 8
}

echo "== 1. cert-manager $CERT_MANAGER_CHART and a lab CA"
helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
helm --kube-context "$CTX" upgrade --install cert-manager jetstack/cert-manager --version "$CERT_MANAGER_CHART" \
  -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 10m >/dev/null
kubectl --context "$CTX" apply -f - >/dev/null <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: inbuxa-lab-selfsigned}
spec: {selfSigned: {}}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: inbuxa-lab-ca, namespace: cert-manager}
spec:
  isCA: true
  commonName: inbuxa lab CA
  secretName: inbuxa-lab-ca
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {name: inbuxa-lab-selfsigned, kind: ClusterIssuer}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: inbuxa-lab-ca}
spec: {ca: {secretName: inbuxa-lab-ca}}
EOF
kubectl --context "$CTX" -n cert-manager wait --for=condition=Ready certificate/inbuxa-lab-ca --timeout=120s >/dev/null
kubectl --context "$CTX" wait --for=condition=Ready clusterissuer/inbuxa-lab-ca --timeout=120s >/dev/null
echo "ok   ClusterIssuer inbuxa-lab-ca ready"

echo "== 2. the chart asks for $NAME, rotationPolicy Never"
LB=$("${K[@]}" get svc inbuxa-mail -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
CM=(--set server.certificates.certManager.enabled=true
    --set server.certificates.certManager.issuerRef.name=inbuxa-lab-ca
    --set server.certificates.certManager.issuerRef.kind=ClusterIssuer
    --set-json "server.certificates.certManager.dnsNames=[\"$NAME\"]")
install "${CM[@]}" --set server.certificates.certManager.rotationPolicy=Never
settle
"${K[@]}" wait --for=condition=Ready certificate/"$CERT" --timeout=180s >/dev/null &&
  echo "ok   Certificate $CERT ready" || { echo "FAIL Certificate $CERT not ready"; fails=$((fails + 1)); }
got=""
for _ in $(seq 40); do got=$(served); [ "${got%% *}" = "$(secret_cert)" ] && break; sleep 3; done
check "IMAPS serves cert-manager's certificate" "${got%% *}" "$(secret_cert)"
check "issued by the lab CA" "$(issuer_of_served)" "CN=inbuxa lab CA"
key1=${got##* }
before=$(pods)

echo "== 3. renewed (Never): same key"
renew
renewed "$(secret_cert)"
check "the key stayed" "$(served | cut -d' ' -f2)" "$key1"
check "no pod restarted or replaced" "$(pods)" "$before"

echo "== 4. rotationPolicy Always, renewed: a new key"
install "${CM[@]}" --set server.certificates.certManager.rotationPolicy=Always
settle
"${K[@]}" wait --for=condition=Ready certificate/"$CERT" --timeout=180s >/dev/null || true
before=$(pods)
renew
renewed "$(secret_cert)"
key2=$(served | cut -d' ' -f2)
[ -n "$key2" ] && [ "$key2" != "$key1" ] && echo "ok   a new key" || { echo "FAIL the key didn't change: $key2"; fails=$((fails + 1)); }
check "no pod restarted or replaced" "$(pods)" "$before"

echo
[ "$fails" = 0 ] && echo "== all pass" || { echo "== $fails failed"; exit 1; }
