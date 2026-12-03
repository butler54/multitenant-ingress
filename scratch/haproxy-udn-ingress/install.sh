#!/usr/bin/env bash
# Renders manifests/ with the values from config.env into rendered/ and applies them.
#   ./install.sh            render + apply
#   ./install.sh --render   render only (review rendered/ first, apply later with: oc apply -f rendered/)
set -euo pipefail
cd "$(dirname "$0")"
source ./config.env

RENDER_ONLY=false
[[ "${1:-}" == "--render" ]] && RENDER_ONLY=true

case "$SERVICE_TYPE" in LoadBalancer|NodePort|ClusterIP) ;; *) echo "SERVICE_TYPE must be LoadBalancer, NodePort or ClusterIP" >&2; exit 1;; esac

rm -rf rendered && mkdir rendered
for f in manifests/*.yaml; do
  out="rendered/$(basename "$f")"
  sed -e "s|__NAMESPACE__|${NAMESPACE}|g" \
      -e "s|__APP_HOST__|${APP_HOST}|g" \
      -e "s|__SERVICE_TYPE__|${SERVICE_TYPE}|g" \
      -e "s|__HAPROXY_REPLICAS__|${HAPROXY_REPLICAS}|g" \
      -e "s|__HAPROXY_IMAGE__|${HAPROXY_IMAGE}|g" \
      -e "s|__UBI_PYTHON_IMAGE__|${UBI_PYTHON_IMAGE}|g" "$f" > "$out"
  # externalTrafficPolicy is only valid for LoadBalancer/NodePort
  [[ "$SERVICE_TYPE" == "ClusterIP" ]] && sed -i.bak '/# lb-only/d' "$out" && rm -f "$out.bak"
done
echo "Rendered manifests in ./rendered/"
$RENDER_ONLY && exit 0

echo "== Pre-checks"
oc get namespace "$NAMESPACE" >/dev/null
if ! oc get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels}' | grep -q 'k8s.ovn.org/primary-user-defined-network'; then
  echo "WARNING: namespace $NAMESPACE has no label k8s.ovn.org/primary-user-defined-network; this demo expects a primary UDN." >&2
fi

echo "== Default TLS certificate for HAProxy (self-signed, only used when an Ingress has no TLS secret)"
if ! oc -n "$NAMESPACE" get secret haproxy-ingress-default-cert >/dev/null 2>&1; then
  tmp=$(mktemp -d)
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=${APP_HOST}" \
    -keyout "$tmp/tls.key" -out "$tmp/tls.crt" 2>/dev/null
  oc -n "$NAMESPACE" create secret tls haproxy-ingress-default-cert --cert="$tmp/tls.crt" --key="$tmp/tls.key"
  rm -rf "$tmp"
fi

echo "== Applying"
for f in rendered/*.yaml; do oc apply -f "$f"; done

echo "== Waiting for rollouts"
for d in udn-endpointslice-sync demo-app haproxy-ingress; do
  oc -n "$NAMESPACE" rollout status deploy/"$d" --timeout=300s
done

echo
echo "Done. Run ./verify.sh to test routing."
