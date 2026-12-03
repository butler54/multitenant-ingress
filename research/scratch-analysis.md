# Scratch analysis — `scratch/haproxy-udn-ingress`

Analysis date: 2026-12-03. Source tree: `scratch/haproxy-udn-ingress/` (902 lines of
manifest/script/README text, excluding `.DS_Store`).

**Verdict up front:** the scratch is a coherent, readable *design sketch* with a genuinely
useful core idea (a selector-less Service whose EndpointSlices are fed the pods' UDN IPs).
It contains **zero validation artifacts** — no captured output, no logs, no CI, no `rendered/`
directory, no test fixtures, no issue links. Every behavioural claim, including "Tested on
4.21", is unverified. Two of its choices are outright unacceptable for us (community HAProxy
image, custom Python controller) and one is a **cluster-wide privilege escalation**.

---

## 1. Component inventory

| File | LOC | Scope | What it does |
|------|-----|-------|--------------|
| `README.md` | 144 | docs | Architecture diagram, object table, prereqs, install/verify flow, expected output sample, "Using it for your own application", "Known behaviour" list. |
| `config.env` | 16 | config | 5 knobs: `NAMESPACE`, `APP_HOST`, `SERVICE_TYPE` (LoadBalancer\|NodePort\|ClusterIP), `HAPROXY_REPLICAS`, `HAPROXY_IMAGE`, `UBI_PYTHON_IMAGE`. Bash-sourceable, no schema, no validation beyond a `case` on `SERVICE_TYPE`. |
| `install.sh` | 53 | script | `sed`-substitutes `__TOKEN__` placeholders from `config.env` into `rendered/`, strips `# lb-only` lines for `ClusterIP`, pre-checks the namespace for the primary-UDN label (warn only), generates a self-signed TLS secret if absent, `oc apply`s each file in order, waits on 3 Deployments. `--render` stops before apply. |
| `verify.sh` | 57 | script | 4 checks: UDN IPs parsed out of the `k8s.ovn.org/pod-networks` pod annotation (`role == "primary"`), standard vs. shadow EndpointSlice addresses side by side, HAProxy pod list, then 20 requests via LoadBalancer / in-cluster pod with an unknown-host 404 probe. Summarises per-pod counts and the `X-Forwarded-For` set with an inline Python one-liner. |
| `uninstall.sh` | 8 | script | Reverse-order `oc delete -f rendered/*.yaml`, then deletes the TLS secret. Namespace and UDN untouched. Delegates to `install.sh --render` if `rendered/` is missing. |
| `manifests/00-cluster-prereqs.yaml` | 76 | cluster | ServiceAccount `haproxy-ingress`; RoleBinding to `system:openshift:scc:nonroot-v2`; **cluster-scoped** ClusterRole + ClusterRoleBinding (Helm chart 1.58.0 rules); IngressClass `haproxy-<ns>` with controller string `haproxy.org/ingress-controller/haproxy-<ns>`. |
| `manifests/10-endpointslice-sync.yaml` | 324 | namespaced | ConfigMap containing a **256-line Python stdlib controller** (`sync.py`, lines 15–270), ServiceAccount, namespaced Role (services `get/list/watch`; endpointslices full CRUD), RoleBinding, Deployment (1 replica, `Recreate`, UBI `python-311`). |
| `manifests/20-haproxy-controller.yaml` | 115 | namespaced | ConfigMap (syslog→stdout), `Service type=__SERVICE_TYPE__` with `externalTrafficPolicy: Local`, Deployment 2 replicas, HAProxy Kubernetes Ingress Controller **3.4.1** (community), `--ingress.class=haproxy-<ns>`, `--namespace-whitelist`, `--publish-service`, unprivileged binds 8080/8443, UID/GID 1000, probes on 1042, memory `emptyDir`. |
| `manifests/30-demo-app.yaml` | 77 | namespaced | ConfigMap with a 24-line Python echo server (returns pod, pod IP, `seen_client`, `X-Forwarded-For`, `Host`), Deployment 2 replicas, normal selector Service `demo-app:80→8080`. |
| `manifests/40-shadow-service-ingress.yaml` | 32 | namespaced | Selector-less `demo-app-pods` Service annotated `udn-sync.ocp-udn-test.io/source-service: demo-app`; Ingress with `ingressClassName: haproxy-<ns>` → `demo-app-pods`, port name `http`. |

Control flow: client → LB Service (`ETP=Local`) → HAProxy pods (in the tenant namespace, therefore
on the primary UDN) → **shadow Service's EndpointSlices, populated by `sync.py` from OVN-K's
mirrored slices** → app pods via UDN IPs.

Total: 5 manifests, 3 scripts, 1 config, 1 README. No Helm chart, no kustomize, no GitOps
wiring, no tests. `rendered/` is absent and not in `.gitignore`, i.e. `install.sh` appears never
to have been run in this checkout.

---

## 2. Claims vs. what was actually validated

There is **no evidence of execution anywhere in the repo**. Concretely: no `rendered/`
output, no captured `verify.sh` output file, no `oc` logs, no screenshots, no CI workflow,
no commit history for the directory beyond the scratch drop, and the README's "expected
result" block is illustrative text — it is the only place the output appears.

| # | Claim (README/manifest) | Evidence in repo | Status |
|---|--------------------------|------------------|--------|
| 1 | "Tested on 4.21", requires 4.18+ with OVN-K | none | **unverified** |
| 2 | Standard EndpointSlices for a UDN Service list *default-network* pod IPs, unreachable from the UDN | none (also see risk 6 — the reasoning is shaky) | **unverified** |
| 3 | OVN-K writes "mirrored" EndpointSlices labelled `k8s.ovn.org/service-name` containing UDN IPs | asserted in 3 places, no API dump | **unverified** (this is the load-bearing assumption) |
| 4 | `sync.py` copies them and HAProxy then routes to UDN IPs, following scale/rollout | none | **unverified** |
| 5 | 20 requests split 10/10 across two pods; unknown host → 404 | sample text only | **unverified** |
| 6 | `X-Forwarded-For` carries the real client IP thanks to `ETP=Local` | none | **unverified** |
| 7 | TLS termination, redirects, re-encryption, passthrough, header routing, weighted canaries, cookie affinity "were also tested" | **no manifests exist** ("ask us for the extended examples") | **unverified and unreproducible** |
| 8 | Transitioning ClusterIP→LoadBalancer+`ETP=Local` once left the health-check nodePort unserved | none | **unverified anecdote** — treat as a caution, not a fact |
| 9 | ~1–2 % refused connections for ~20 s after a proxy pod deletion | none | **unverified anecdote** |
| 10 | Sync controller recovers within one 60 s resync | code says so (`RESYNC_SECONDS=60`), no runtime evidence | **plausible from code, unvalidated** |
| 11 | Controller only acts on "its own namespace" despite cluster-scoped RBAC | `--namespace-whitelist` is set, but the *grant* is cluster-wide (risk 3) | **claim contradicted by the RBAC it ships** |
| 12 | community HAProxy + sample controller are unsupported | README admits this | **true, and disqualifying for us** |

To promote any row above to "validated" we would need: target OCP version, the actual
`oc get endpointslice -o yaml` of both slice families, `verify.sh` output, and the
NetworkPolicy/LB variant used. None of that exists.

---

## 3. Reuse assessment for the new architecture

Target: per-tenant, **Red Hat supported** L7 into primary UDNs — either a selector-less
Service + NodePort bridge, or Istio/Envoy gateways in-tenant.

### (a) Reusable verbatim

| Item | Where | Why |
|------|-------|-----|
| EndpointSlice inspection recipes | `verify.sh:19-21` | `labelSelector` by `kubernetes.io/service-name` and address extraction are exactly what our e2e checks need, whatever writes the slices. |
| UDN-IP extraction from pods | `verify.sh:10-15` | `k8s.ovn.org/pod-networks` → pick entries with `role == "primary"`, strip the CIDR. Version-independent and the only supported way to read a pod's UDN IP from the API. |
| Echo app | `30-demo-app.yaml:11-35` | 24 lines, stdlib, UBI image, returns pod/IP/XFF/Host. Good conformance fixture; nothing to change. |
| Readiness/anti-affinity shape | `20-...:55-59`, `30-...:46-47` | `topologySpreadConstraints` + `ScheduleAnyway` is the right default for a per-tenant proxy with 2 replicas. |
| Layered manifest numbering + verify/uninstall symmetry | whole tree | Cheap ordering discipline; keep it even if we move to Helm. |
| "Create the LB Service as LoadBalancer from the start" | `20-...:14-16` | Correct operational rule for any per-tenant LB (see risk 1). |
| NetworkPolicy allow-list (ports 8080/8443, LB/nodes → proxy, proxy → app) | README:129-131 | Applies unchanged to Envoy/Istio listeners (adjust ports). |

### (b) Reusable with modification

| Item | Modification needed |
|------|---------------------|
| **Core bridge idea**: selector-less Service + externally supplied EndpointSlices carrying UDN IPs | The *shape* is right and is the only way a standard proxy dataplane can reach UDN pods. What must change is **who writes the slices**. Options, in order of supportability: (i) a Red Hat supported component that already produces UDN-IP endpoints; (ii) Gateway API with `routingType: Endpoint` (the docstring in `10-...:22` names exactly this for Envoy Gateway) — still needs UDN-IP slices; (iii) our own controller **only** if no supported producer exists, in which case the Python controller becomes a *reference contract* (§5), not shipped code. Decide (i)/(ii) before writing anything. |
| Per-tenant unique routing class (`haproxy-<ns>`, `00-...:70-76`) | Keep the naming idea (`<product>-<namespace>`) but move to `GatewayClass` (platform-owned) + namespaced `Gateway`/listener per tenant. The cluster-scoped per-tenant `IngressClass` is an anti-pattern for self-service (risk 4). |
| `install.sh` templating (`__NAMESPACE__` via `sed`) | Works, but it renders outside git and cannot represent per-tenant promotion. Replace with Helm values / kustomize overlays; keep `--render` as a review affordance if cheap. |
| Pre-flight namespace check (`install.sh:30-33`) | Keep the check, drop the `grep`-the-labels-objectstring heuristic (risk 17): match `k8s.ovn.org/primary-user-defined-network` as a key in `.metadata.labels` via jsonpath, and fail (not warn) — a proxy installed into a non-UDN namespace silently "works" while proving nothing. |
| `ETP=Local` + LB health-check guidance | Reuse the guidance, but re-decide the policy per topology: `ETP=Local` requires a *local* endpoint on each serving node; with hand-written EndpointSlices that means `nodeName` must be populated correctly (risk 1/13). |
| `verify.sh` request-distribution test | Keep the 20-request spread + unknown-host 404, add a rollout test (delete a backend pod, assert zero 5xx) — the scratch only asserts steady state. |
| Uninstall via rendered manifests | Fine for a demo; in the real pattern, deletion must be owned by the same controller that created the objects (ArgoCD prune), or orphans accumulate (risk 10). |

### (c) Obsolete for us

| Item | Why |
|------|-----|
| HAProxy Kubernetes Ingress Controller 3.4.1 image, `20-haproxy-controller.yaml` entirely | Community edition, not a Red Hat product (README:134 admits it). |
| `udn-endpointslice-sync` as a **shipped** component | Custom Python, "provided as-is". Not acceptable as a product dependency. Keep as spec/reference only. |
| ClusterRole/ClusterRoleBinding/IngressClass + SCC `nonroot-v2` RoleBinding (`00-...`) | Cluster-admin install, cluster-wide secret access, fixed UID 1000 plumbing — all consequences of the community image. A Red Hat proxy runs under `restricted-v2` with a random UID and needs no SCC binding. |
| `Ingress` + `ingressClassName` as the routing API (`40-...:19-32`) | Target is Gateway API (Istio/Envoy); also see risk 2 for why Ingress on OCP is a trap. |
| `--namespace-whitelist` one-controller-per-tenant deployment model | Correct isolation instinct, wrong mechanism at scale: prefer one gateway/controller deployment with per-tenant Gateway listeners, or per-tenant gateway instances managed by the platform, and enforce separation with RBAC + NetworkPolicy, not controller flags. |
| Self-signed default TLS secret generated by `install.sh` | Do not require a default cert for a listener to start; cert lifecycle belongs to cert-manager/service-ca in the real design. |
| `SERVICE_TYPE=ClusterIP` path and the `# lb-only` sed hack (`install.sh:23-24`) | ClusterIP-only proves nothing about UDN reachability from outside; drop the mode. |

**Gap the new architecture must close:** a supported producer of EndpointSlices (or an
equivalent endpoint source) that yields **pod UDN IPs** for a namespaced Service, plus a
supported L7 dataplane that reads them. Nothing in the scratch substitutes for that; the
scratch just proves the shape of the hole.

---

## 4. Risks / gotchas that apply to ANY in-tenant proxy architecture

| # | Risk | Source | Applies to us |
|---|------|--------|---------------|
| 1 | **`ETP=Local` + LB health checks.** With `ETP=Local` the external LB only targets nodes that have a local endpoint; the nodePort is unserved elsewhere → dropped traffic. Anecdote: switching an existing ClusterIP Service to LoadBalancer+`Local` left the health-check nodePort unserved; workaround was flipping `Cluster`→`Local`. | README:121-128, `20-...:14-16,32` | **Yes, both designs.** For the NodePort bridge this is sharper: with a selector-less Service, "local endpoint" is decided by `endpoints[].nodeName` in our slices. Wrong/absent `nodeName` ⇒ no node serves the nodePort. Validate explicitly; prefer creating the LB Service already `LoadBalancer`. |
| 2 | **Always bind the route object to the in-tenant class.** On OCP an `Ingress` with no `ingressClassName` is adopted by the cluster default class, converted to a `Route`, and sent to the default router — which cannot reach primary-UDN pods. | `40-...:6-7`, README:113-114 | **Yes, generalised:** any Ingress/Gateway we create must name its class/parent explicitly, and two controllers must never both claim the same object. Also version-dependent (the ingress-to-route controller's default-class behaviour changed across 4.x) — verify on the target version rather than trusting the note. |
| 3 | **Cluster-wide secret read/write via the tenant SA.** `00-...:43-45` grants `secrets: get,list,watch,create,patch,update` in a **ClusterRole** bound with a **ClusterRoleBinding** → the proxy SA can read and overwrite *every* Secret in the cluster. That is a full cluster compromise path from a tenant namespace. | `00-cluster-prereqs.yaml:29-68` | **Yes — do not copy this shape.** All proxy RBAC must be namespaced `Role`s. If a controller genuinely needs cluster-scoped reads, keep them to non-secret, read-only resources and split them into a separate, platform-owned binding. |
| 4 | **Cluster-scoped artefacts break self-service.** `IngressClass` and `ClusterRole(Binding)` require `cluster-admin` (`README:40`), so a tenant cannot onboard itself, and per-tenant names are only unique by convention — nothing stops a tenant creating `haproxy-<other-ns>`. | `00-...:70-76`, README:40 | **Yes.** Platform owns the class/GatewayClass; only namespaced objects are created per tenant. Namespace-derived names must be validated/immutable. |
| 5 | **Selector-less Service port resolution.** With no selector, `targetPort` is not resolved by an endpoint controller — the serving port comes from the EndpointSlice `ports[]`. A port **name** mismatch between the shadow Service, the Ingress backend and the slice yields 503s with no obvious error. | `40-...:17`, `10-...:204-206,230-235` | **Yes.** Use numeric ports where possible, or assert name equality in a test. |
| 6 | **Standard EndpointSlices for UDN pods contain the pod's primary-netns IP.** Any proxy that reads `kubernetes.io/service-name` slices (Envoy, Istio, EG, HAProxy) gets unreachable addresses. Note the scratch's own topology implies OVN still DNATs correctly for the *proxy's* LoadBalancer Service — that path works because OVN-K translates, not because the slice IPs are right. | README:28-34, inference | **Yes — this is the central problem.** Confirm the actual slice contents on the target version before designing around it; "the slices are wrong" and "the slices are merely unreachable" lead to different fixes. |
| 7 | **Proxy restart window.** With `ETP=Local`, ~1–2 % of new connections refused for ~20 s (2 failed health checks × 10 s) until the LB marks the node down. | README:125-128 | **Yes, worse per-tenant:** 2 replicas per tenant with a 20–30 s blip is a higher blast radius than one shared router. Mandate a PDB, ≥2 replicas, short LB health checks, and `terminationGracePeriodSeconds` long enough to drain. |
| 8 | **Default-deny NetworkPolicy.** Must allow LB/node → proxy (8080/8443) and proxy → app pods. The scratch omits the policy itself and only mentions it in prose. | README:129-131 | **Yes.** Ship the policies as code; also remember probe port 1042. |
| 9 | **Single-writer sync, no leader election.** 1 replica, `Recreate`; if it dies, endpoints go stale and traffic goes to dead pods until restart + 60 s resync. Scaling it to 2 would create conflicting writers. | `10-...:301`, README:132-133 | **Yes for any custom sync.** If a supported producer exists, this risk disappears — another reason to prefer one. |
| 10 | **Owner-reference GC semantics.** Shadow slices are `controller: true`-owned by the shadow Service, so deleting the Service cleans up; a writer that omits the ownerRef leaks slices, and a writer that deletes by label can delete another writer's slices if `managed-by` is not in the selector. | `10-...:201-202`, `230-235` | **Yes.** Any slice writer must be a single owner per slice name and must scope its garbage collection by `endpointslice.kubernetes.io/managed-by`. |
| 11 | **Name construction.** `<shadow>-from-<mirror>` truncated to 253 chars **without a hash** → silent collisions for long names; the shadow name is also pinned to the mirror slice's name. | `10-...:186` | Yes, if we ever author slices. Add a short hash. |
| 12 | **Dual-stack / multiple mirrors.** One shadow slice per mirrored slice, `addressType` copied verbatim. A single-family listener will use only one family, and nothing in `verify.sh` notices. | `10-...:184-207` | Yes on dual-stack clusters. Assert address family coverage. |
| 13 | **`nodeName` / `targetRef` copied verbatim** — good for topology-aware routing and for `ETP=Local`, but they must describe the node where the UDN pod actually lives. | `10-...:30-32` | Yes; see risk 1. |
| 14 | **Readiness vs. serving conditions.** The writer copies `ready/serving/terminating`; a proxy that only honours `ready` will route to terminating pods during rollouts (or vice versa). | `10-...:29-32`, `211-217` | Yes — choose a policy and test rollouts, not just steady state. |
| 15 | **Fixed UID image + SCC.** HAProxy needs UID 1000 and NET_BIND_SERVICE, hence the `nonroot-v2` binding; a Red Hat proxy must run under `restricted-v2` with a random UID and high ports. | `00-...:4-7`, `20-...:61-64,80` | Yes as a *design rule*: no image that requires a fixed UID or added capabilities. |
| 16 | **Default TLS cert required to start.** HAProxy will not start its HTTPS listener without a default cert, hence the generated secret; that couples pod start-up to secret existence and to manual rotation. | `install.sh:35-42` | Yes — the listener must start certless and add certificates dynamically. |
| 17 | **UDN detection heuristic.** `oc get namespace -o jsonpath='{.metadata.labels}' \| grep -q ...` is a string match over a serialised map, and it only *warns*. | `install.sh:31-33` | Yes — the probe must be exact and fatal. |
| 18 | **Demo `Service` vs. real app ports.** The demo app listens on 8080 and the normal Service maps 80→8080; the shadow Service repeats `targetPort: 8080`. Copying this shape to an app that listens on a different port, or that uses named ports on one side only, reproduces risk 5. | `30-...:57,77`, `40-...:17` | Yes. |
| 19 | **Tooling assumptions.** `sed -i.bak`, `bash` process substitution (`verify.sh:53`), local `openssl`/`python3`, and writes to `/tmp/haproxy-verify.out`. Fine for a laptop demo, not for CI. | `install.sh:24`, `verify.sh:51-53` | Minor; rewrite as containerised tests. |

---

## 5. The sync controller's exact contract (reference for §3b)

### 5.1 Annotation / label schema

| Kind | Key | Value | Where enforced |
|------|-----|-------|----------------|
| **Opt-in annotation**, on the shadow Service | `udn-sync.ocp-udn-test.io/source-service` | name of the real (selector-bearing) Service, e.g. `demo-app` | `10-...:25,44,93,180`; `40-...:15` |
| Opt-in **precondition** (not an annotation) | — | shadow Service must have **no `spec.selector`** | `10-...:97-99` |
| **Source label**, on OVN-K's mirrored EndpointSlices | `k8s.ovn.org/service-name` | real Service name | `10-...:46,128,182,269` (also the watch `labelSelector`, i.e. "label exists") |
| **Output label**, on generated slices | `kubernetes.io/service-name` | shadow Service name | `10-...:47,193,230` |
| **Output label**, on generated slices | `endpointslice.kubernetes.io/managed-by` | `udn-endpointslice-sync` | `10-...:48,193,230` |
| Output annotation (provenance) | `udn-sync.ocp-udn-test.io/source-service` | real Service name | `10-...:195` |
| Output annotation (provenance) | `udn-sync.ocp-udn-test.io/source-endpointslice` | mirror slice name | `10-...:196` |
| Output annotation (provenance) | `udn-sync.ocp-udn-test.io/source-resource-version` | mirror slice RV | `10-...:197` |
| Output annotation (provenance) | `udn-sync.ocp-udn-test.io/network` | copied from mirror's `k8s.ovn.org/endpointslice-network` | `10-...:198-199` |
| Pod annotation (read-only, for verification) | `k8s.ovn.org/pod-networks` | JSON map; entries with `role == "primary"` → `ip_address` (CIDR) | `verify.sh:12-13` |

Note the naming inconsistency: the opt-in marker is an **annotation** on the Service, while the
discovery marker is a **label** on the EndpointSlice. If we reimplement any of this, make both
labels (label selectors are queryable server-side; annotations are not).

### 5.2 Generated object shape

- Name: `f"{shadow}-from-{mirror}"[:253]` (`10-...:186`). One slice per mirror slice.
- `metadata.ownerReferences`: `{kind: Service, name: shadow, uid: shadow.uid, controller: true}` → cascade GC.
- `addressType`, `ports`, `endpoints` copied **verbatim** from the mirror (`10-...:204-206`); endpoints
  therefore keep `conditions.{ready,serving,terminating}`, `nodeName`, `targetRef`, `zone`, and
  `hostname` if present.
- Write path: **server-side apply** `PATCH ...?fieldManager=udn-endpointslice-sync&force=true`
  with `application/apply-patch+yaml` (`10-...:227-228`).
- Garbage collection: list by `kubernetes.io/service-name=<shadow>,endpointslice.kubernetes.io/managed-by=udn-endpointslice-sync`,
  delete anything not in the desired set (`10-...:230-235`).
- Ordering guards: `synced_services` and `synced_mirrors` events must both fire before the worker
  reconciles, otherwise an empty cache would delete all shadow slices (`10-...:79-80,239`).
- Watch mechanics: raw HTTPS watch, `allowWatchBookmarks=true`, `timeoutSeconds=300`, tracked
  `resourceVersion`, `410 Gone` → full relist, other errors → 2 s backoff (`10-...:151-175`).
  Token re-read from disk on every call (`10-...:65`). No work queue rate limiter beyond a
  single in-flight name set (`10-...:77-88`), no leader election, `Recreate` strategy.
- RBAC: `services: get,list,watch`; `endpointslices: get,list,watch,create,patch,update,delete`,
  **namespaced Role only** (`10-...:281-289`). This part is the good example to keep.

### 5.3 OVN-Kubernetes behaviours it depends on

1. A namespace labelled `k8s.ovn.org/primary-user-defined-network` has its pods' UDN addresses
   exposed in `k8s.ovn.org/pod-networks` with `role: primary` (`verify.sh:12`).
2. For a Service **with a selector** in such a namespace, OVN-K creates **mirrored EndpointSlices**
   labelled `k8s.ovn.org/service-name=<svc>` containing the pods' **UDN** IPs, in the same namespace.
   *(Unverified, load-bearing.)*
3. Those mirrors carry `k8s.ovn.org/endpointslice-network` identifying the network, and the mirror
   controller owns KubeVirt live-migration endpoint swapping — which the sync controller inherits by
   copying endpoints verbatim (`10-...:30-32,198-199`).
4. The **standard** `kubernetes.io/service-name` slices for the same Service do **not** contain UDN
   IPs (README:28-30: they hold default-network IPs), so ingress controllers cannot use them.
5. Mirroring is per address family → N mirrors for dual-stack.
6. No selector-less Service ever gets endpoints from OVN-K; slices must be written by a third party
   (this controller) for the shadow Service to have any backends.
7. Neither the mirrored slices nor any OVN CRD are consumed by the proxy — the mirror is a *pure API
   surface*: copy the IPs, and normal datapath routing to UDN IPs does the rest.

### 5.4 What any replacement must reproduce (or make unnecessary)

- A namespaced Service whose endpoints are the pods' **UDN** IPs, with correct `nodeName`,
  conditions, ports and per-family `addressType`.
- Lifecycle: create on scale-up, delete on scale-down/rollout, GC with the Service, no orphans,
  no cross-writer conflicts.
- A single owner per slice name, and a garbage-collection selector that includes `managed-by`.
- Behaviour under: controller restart (stale endpoints until resync), mirror absent (must not wipe
  the shadow), app rollout (ready/terminating), and dual-stack.

If a Red Hat supported component already satisfies the first bullet, the other three are its
problem and the scratch's entire `10-...` file becomes documentation of a solved problem.

---

## 6. Bottom line

- Take: the **selector-less Service + EndpointSlice-fed endpoint bridge** as an architectural
  concept, the verification recipes, the echo-app fixture, and the operational cautions (1, 2, 5–8).
- Leave: the community HAProxy image, the shipped Python controller, and — emphatically — the
  cluster-wide ClusterRole with secret write, which is a cluster takeover vector disguised as a
  convenience.
- Open decision that blocks implementation: **who produces UDN-IP endpoints in a supported way.**
  Until that is answered (supported component vs. Gateway API `routingType: Endpoint` with a
  supported producer vs. building our own), none of the fine detail in `10-...yaml` should be
  ported. If we do build it, §5 is the spec.
