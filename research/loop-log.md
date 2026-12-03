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


