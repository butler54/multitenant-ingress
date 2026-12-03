#!/usr/bin/env bash
# Removes everything install.sh created. The namespace and the UDN are left untouched.
set -euo pipefail
cd "$(dirname "$0")"
source ./config.env
[[ -d rendered ]] || ./install.sh --render
for f in $(ls rendered/*.yaml | sort -r); do oc delete -f "$f" --ignore-not-found; done
oc -n "$NAMESPACE" delete secret haproxy-ingress-default-cert --ignore-not-found
