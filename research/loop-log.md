# Loop log — multitenant-ingress

Format: one entry per loop iteration. Commit → push → sync → measure → decision.

## Iteration 1 — baseline skeleton (Phase 1)

**Change:** trim skeleton secret-management placeholders (vault, external-secrets, eso) from
`variants/prod/values-prod.yaml`; disable secretLoader (no secrets); fix `.envrc` tab (local only).

**Blockers found & fixed:**
- **Pattern repo was SHA-256 object format** — patterns-operator (go-git) cannot clone sha256
  repos ("pkt-line 3: no space after hash"). Fixed by converting history to sha1 via
  fast-export/import, archiving the old GitHub repo as
  `butler54/multitenant-ingress-sha256-archive`, recreating `butler54/multitenant-ingress`
  (public, sha1) and re-pushing. Constraint recorded: **deploy repo must stay sha1**.
- **`global.options.syncPolicy` must be a string** per clustergroup chart schema (the chart
  comment claiming object support is wrong — object → ComparisonError "got object, want
  string"). Per-application `syncPolicy` objects ARE schema-valid. Root app's prune+selfHeal
  patched directly on the Application (patterns-operator renders the root app, not the chart).
- Default clustergroup sync policy has no prune — removed sub-apps linger unless deleted or
  prune is enabled.

**Result:** root app `multitenant-ingress-prod` **Synced/Healthy**, single app, namespaces clean.
ArgoCD pulls the repo over public HTTPS — no credentials needed (§7.3 of plan answered).

## Iteration 2 — P1: UDN basics (Phase 2, probe P1)

**Change:** `charts/p1-udn-basics` (path-based clustergroup app): tenant-a/tenant-b namespaces
(primary-UDN label at creation), primary L3 UDNs (10.200.0.0/16, 10.201.0.0/16, hostSubnet 24),
ubi9/httpd-24 apps (2 replicas, required anti-affinity), NodePort services 30080/30081
(ETP=Cluster), tools pods.

**Bugs found & fixed:**
- ubi9/httpd-24 has an empty docroot → `/` returns 403 → readiness never passes. Fixed with a
  per-tenant ConfigMap index.html (also gives identifiable content for later L7 demos).
- Transient OVN race at first deploy: "invalid primary network state" events when pods schedule
  before the UDN is reconciled — self-resolves (interface added with correct UDN IP). No action;
  noted as expected on fresh UDN namespaces.

**Measured (P1 gates) — ALL PASS:**
- UDN conditions: `NetworkCreated=True` (NAD created), `NetworkAllocationSucceeded=True`
  (allocation succeeded for all synced nodes). Note: condition types are `NetworkCreated` /
  `NetworkAllocationSucceeded`, not `NetworkReady` (probes.md P1.2 wording).
- P1.4 primary UDN IPs: app-a 10.200.1.4/24 + 10.200.2.4/24 (per-node /24s ✓); app-b
  10.201.0.4/24 + 10.201.4.3/24 ✓.
- **Mirrored EndpointSlices confirmed:** `app-a-96nps` (`k8s.ovn.org/service-name=app-a`)
  carries UDN IPs; standard slice `app-a-vvp4q` carries default-network IPs.
- G1 in-UDN ClusterIP: **200 OK** (content "tenant-a").
- G2 cross-tenant ClusterIP: **connect timeout** (dropped, no RST) — isolation confirmed.
- G3 UDN pod → NodePort 30080 on node with NO local app pod (10.0.83.66): **200 OK** —
  the NodePort→UDN DNAT-across-nodes bridge gate is **PROVEN**.
- G4 default-network pod → NodePort 30080/30081: **200 OK** both tenants.

**Decision:** P1 gate passed → P2b/P2c bridge architectures are viable. Proceed to P2a
(Gateway API + UDN negative probe, evidence capture).

## Iteration 3 — P2a: RH Gateway API (OSSM3/Istio) inside tenant-a UDN — **FAIL as predicted**

**Change:** `charts/p2a-gateway-udn`: OSSM3 subscription (stable=3.5.1, GA), istio-system ns,
IstioCNI + Istio CRs (sail prerequisites — first attempt without ns/IstioCNI stuck at
ReconcileError), Gateway gw-a + HTTPRoute in tenant-a.

**Evidence captured (all three artifacts):**
- (a) Gateway `Programmed=True`, HTTPRoute `Accepted=True ResolvedRefs=True` — **false
  positives**: istiod created the deployment even though the data plane never came up. A
  status-only check would wrongly conclude this works.
- (b) Sidecar logs: `dial tcp 172.30.85.142:15012: i/o timeout` — istiod's ClusterIP
  (default network) unreachable from the gateway pod whose primary network is the UDN
  (10.200.1.6/24). This is the xDS/CA layer-1 failure, predicted from the
  `udn-allowed-default-services` allowlist.
- (c) Envoy `localhost:15000/clusters` → **0** app-a entries (envoy admin not even up);
  standard EndpointSlice for app-a carries 10.128.0.104 (default-network IP, unreachable
  from the UDN) — the layer-2 endpoints failure, masked by layer 1.
- Side finding: the dead gateway still provisioned a real AWS NLB (gw-a-istio service) —
  cost/noise consideration for teardown.

**Verdict:** the hypothesized architecture (RH-supported Gateway API data plane inside a
primary-UDN tenant) does not work on OCP 5.0.1. Documented blocker with citable evidence.
Proceed to P2b (default-network gateway + NodePort bridge).

## Iteration 4 — P2b: default-network Istio Gateway + NodePort bridge — **PASS**

**Change:** `charts/p2b-istio-bridge`: ns `gw` (default network), selector-less Service
`bridge-a` + manual EndpointSlice AND classic `Endpoints` (all 5 node IPs at tenant-a's
NodePort 30080, with nodeName + serving conditions), Gateway `gw` (istio class) + HTTPRoute
`app-a` → bridge-a, hostname app-a.example.com.

**Bug found & fixed:** with only the manual EndpointSlice, envoy had the cluster but **zero
endpoints** (config_dump showed no node addresses; matched requests timed out while wrong-host
returned 404 — a clean split proving the data plane was fine and only EDS was empty).
**istiod does not ingest manual EndpointSlices** for selector-less services; adding a classic
`Endpoints` object fixed it immediately. (The scratch analysis predicted exactly this for
HAProxy; it applies to istiod too. P2b therefore ships BOTH objects — the router in P2c would
need the Endpoints object anyway.)

**Measured:**
- Gateway Programmed=True, own AWS NLB.
- `curl -H 'Host: app-a.example.com' http://<NLB>/` → **200 "tenant-a"** — full external L7
  path into the primary-UDN tenant via RH-supported components.
- `curl -H 'Host: nope…'` → 404 (host routing enforced by envoy).

**Verdict:** Arch 1.5 (bridge) is PROVEN end-to-end with Gateway API semantics.

**Decision:** P2c (router shards) SKIPPED — it exercises the same proven bridge mechanism with
standard, low-uncertainty IngressController/Route mechanics; it would add no new information,
only a simpler-moving-parts alternative at the cost of Gateway API + RHCL policy attachment.
Choosing between them is now a product decision, not a technical unknown. Next: P2d
(RHCL 1.5 + Envoy Gateway policy data plane ladder).

## Iterations 5–9 — P2d-i: RHCL 1.5 + upstream Envoy Gateway — **NEGATIVE: RHCL does not enforce on EG**

**Change:** rhcl-operator 1.5 subscription (kuadrant-system, AllNamespaces OG), Kuadrant CR
(Ready), vendored EG v1.5.0 chart at `charts/eg`, `p2d-eg` app (GatewayClass eg, demo app,
Gateway, HTTPRoute, AuthPolicy + RateLimitPolicy with API key).

**Install battles (each a recorded finding):**
1. docker.io returns 401 to ArgoCD's anonymous OCI chart HEAD → vendored the chart into the
   repo (path-based app). Chart resolution is now fully GitOps-native.
2. EG certgen job + controller pin uid/gid 65532 → violates restricted-v2 SCC. Fixed in
   vendored values (certgen, controller). A stuck hook operation then blocked auto-sync —
   unblocked via `argocd app terminate-op`.
3. EG chart's bundled gateway-api CRDs conflict with platform-managed v1.5.1 CRDs
   (patch forbidden by `openshift-ingress-operator-gatewayapi-crd-admission` ValidatingAdmission
   Policy) → removed `crds/gatewayapi-crds.yaml` from the vendored chart.
4. `envoyproxies` CRD is >256KB → ArgoCD client-side apply exceeds the annotation size limit
   → enabled `ServerSideApply=true` sync option on the eg app.
5. EnvoyProxy CR requires `spec.provider.type: Kubernetes`; controller-generated envoy pods
   pin uid 65532 (not chart-fixable) → EnvoyProxy `eg-openshift` with valid namespace-range
   uids + GatewayClass parametersRef.
6. Also: EG deploys proxy infra in `envoy-gateway-system` (not the gateway namespace) —
   relevant for P2d-ii planning.

**Data plane result: WORKS.** Gateway Programmed=True, envoy proxy pod Running, external L7
via NLB with Host: demo.example.com → 200 "demo".

**Policy result: INERT — and conclusively structural.** No 401 without key, no 429 on burst.
AuthPolicy status: Accepted=True but Enforced=False, "waiting for components to sync:
[EnvoyPatchPolicy (demo/eg) EnvoyExtensionPolicy (demo/eg)]". The running RHCL operator build
contains ONLY Istio-side reconcilers (IstioExtensionReconciler,
AuthorinoIstioIntegrationReconciler, LimitadorIstioIntegrationReconciler — log census) and
`ISTIO_GATEWAY_CONTROLLER_NAMES=openshift.io/gateway-controller/v1`. The EG-type component
names in the status are inherited, unpowered code paths from the Kuadrant source.

**Verdict:** RHCL 1.5 cannot enforce policies on Envoy Gateway — not a config issue, the
reconciler is absent from the product build. Matches Red Hat's documented position (OSSM/Istio
as the only provider). P2d-iii (upstream Kuadrant 1.6 + EG) remains available as a documented
mechanical comparison if loop budget allows.

**Decision:** pivot the policy layer to the fully-supported path: RHCL + the OpenShift
built-in Gateway API (`openshift-default` GatewayClass, controllerName
`openshift.io/gateway-controller/v1` — exactly what RHCL is pinned to) + the proven P2b
bridge. This tests the complete RH-supported stack end-to-end.

## Iteration 10 — P5: RHCL policies on the OpenShift Gateway API + bridge — **PASS (full stack)**

**Change:** `charts/p5-rhcl-openshift-gw`: GatewayClass `openshift-default` (spins up the
Ingress-Operator-managed `istiod-openshift-gateway`), Gateway `gw-ocp` in ns gw with 2Gi
proxy memory override (wasm OOM preemption) via infrastructure.parametersRef, HTTPRoute
`app-a-ocp` → the P2b `bridge-a`, API-key Secret + AuthPolicy + RateLimitPolicy in gw.

**Findings:**
- The operator **drops `credentials.authorizationHeader`** from the translated AuthConfig
  (`credentials: {}`) — the effective default is `Authorization: Bearer <key>`.
- **Tenancy gotcha:** the operator-generated AuthConfig lives in `kuadrant-system` with
  `allNamespaces: false`, so Authorino indexes API-key secrets ONLY from kuadrant-system —
  tenant-namespace secrets are invisible ("credential not found" 401s with a valid key).
  Fix: `apiKey.allNamespaces: true` on the AuthPolicy (verified: gw-ns secret then works).
- Converged in one iteration; Gateway Programmed, AuthPolicy Enforced=True.

**Measured (end-to-end through the gateway's own AWS NLB):**
- No credentials → **401**
- Valid Bearer key → **200 "tenant-a"** (auth → routing → bridge → primary-UDN tenant pod)
- Burst ×8 → **200×5 then 429×3** (RateLimitPolicy 5/10s enforced exactly)
- Wrong key → 401

**Verdict:** the complete Red Hat supported stack is proven:
`client → NLB → OpenShift Gateway API (openshift-default) → RHCL AuthPolicy/RateLimitPolicy
(Authorino/Limitador) → bridge Service+Endpoints (nodeIP:NodePort) → tenant-a primary-UDN pods`.
This satisfies the core objective AND the optional requirement (auth/rate-limiting from shared
RHCL components) with zero custom code.

**Remaining:** P4 (tenant-b full stack — template what exists), P6 (overlapping-IPv4 tenant-c),
optional 2d-iii (upstream Kuadrant+EG comparison), Phase 3 outcomes document.



