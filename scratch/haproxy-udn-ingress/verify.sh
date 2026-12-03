#!/usr/bin/env bash
# Checks the setup and sends test requests through HAProxy.
#   ./verify.sh               test from this machine via the LoadBalancer address (falls back to in-cluster)
#   ./verify.sh --in-cluster  test from a temporary pod inside the namespace (on the UDN), via the ClusterIP
set -euo pipefail
cd "$(dirname "$0")"
source ./config.env
N="$NAMESPACE"

echo "== 1. Demo app pods and their primary-UDN IPs (from the OVN pod-networks annotation)"
for p in $(oc -n "$N" get pods -l app=demo-app -o name); do
  udn_ip=$(oc -n "$N" get "$p" -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}' \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(v["ip_address"].split("/")[0] for v in d.values() if v.get("role")=="primary"))')
  echo "   ${p#pod/}  UDN IP: ${udn_ip}"
done

echo "== 2. EndpointSlices"
echo "   standard slice of demo-app (default-network IPs, NOT reachable from the UDN):"
oc -n "$N" get endpointslice -l kubernetes.io/service-name=demo-app -o jsonpath='{range .items[*].endpoints[*]}      {.addresses[0]}{"\n"}{end}'
echo "   shadow slice of demo-app-pods (written by udn-endpointslice-sync, should match the UDN IPs above):"
oc -n "$N" get endpointslice -l kubernetes.io/service-name=demo-app-pods -o jsonpath='{range .items[*].endpoints[*]}      {.addresses[0]}{"\n"}{end}'

echo "== 3. HAProxy pods"
oc -n "$N" get pods -l app.kubernetes.io/name=haproxy-ingress -o wide

summarise() { python3 -c '
import json, sys, collections
pods = collections.Counter(); xff = set()
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    d = json.loads(line); pods[d["pod"]] += 1; xff.add(d["x_forwarded_for"])
for p, c in pods.items(): print(f"      {p}: {c} requests")
print(f"      X-Forwarded-For seen by the app: {sorted(xff)}")'; }

ADDR=""
if [[ "${1:-}" != "--in-cluster" && "$SERVICE_TYPE" == "LoadBalancer" ]]; then
  ADDR=$(oc -n "$N" get svc haproxy-ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}')
fi

if [[ -n "$ADDR" ]]; then
  echo "== 4. Requests from this machine through the LoadBalancer ($ADDR)"
  echo "   (a new cloud LB can take a few minutes before it answers)"
  echo "   20 requests with Host: $APP_HOST"
  for i in $(seq 20); do curl -s --max-time 5 -H "Host: $APP_HOST" "http://$ADDR/" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)))'; done | summarise
  echo "   unknown host (expect 404): $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'Host: unknown.invalid' "http://$ADDR/")"
  echo "   full sample response:"
  curl -s --max-time 5 -H "Host: $APP_HOST" "http://$ADDR/" | sed 's/^/      /'
else
  echo "== 4. Requests from a temporary pod inside $N (on the UDN) to the HAProxy ClusterIP"
  oc -n "$N" run haproxy-verify --rm -i --restart=Never --quiet --image="$UBI_PYTHON_IMAGE" \
    --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"haproxy-verify","image":"'"$UBI_PYTHON_IMAGE"'","command":["bash","-c","for i in $(seq 20); do curl -s --max-time 5 -H \"Host: '"$APP_HOST"'\" http://haproxy-ingress/ | python3 -c \"import json,sys; print(json.dumps(json.load(sys.stdin)))\"; done; echo CODE=$(curl -s -o /dev/null -w %{http_code} --max-time 5 -H \"Host: unknown.invalid\" http://haproxy-ingress/)"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' \
    > /tmp/haproxy-verify.out 2> >(grep -v "couldn.t attach" >&2)
  echo "   20 requests with Host: $APP_HOST"
  grep -v '^CODE=' /tmp/haproxy-verify.out | summarise
  echo "   unknown host (expect 404): $(grep '^CODE=' /tmp/haproxy-verify.out | cut -d= -f2)"
fi
