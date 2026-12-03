# Probes — L7 ingress into primary UDNs (OCP 5.0.1, AWS, OVN-K)

Companion to `research/capability-matrix.md` (row numbers `[M…]` refer to it) and
`research/scratch-analysis.md` (`[S-risk…]` refers to its risk table).

Cluster: `https://api.ocp.lf4k9.sandbox1266.opentlc.com:6443`, admin, **read-write in probes only**.
5 schedulable nodes (3 × `control-plane,master,worker`, 2 × `worker`), all in `us-east-2`:

| node | InternalIP | zone |
|---|---|---|
| `ip-10-0-10-158` | `10.0.10.158` | us-east-2c |
| `ip-10-0-22-236` | `10.0.22.236` | us-east-2b |
| `ip-10-0-44-80` | `10.0.44.80` | us-east-2a |
| `ip-10-0-49-95` | `10.0.49.95` | us-east-2b |
| `ip-10-0-83-66` | `10.0.83.66` | us-east-2c |

Fixed values used throughout: app image `registry.access.redhat.com/ubi9/httpd-24:1`
(listens on **8080**), tooling image `registry.access.redhat.com/ubi9/ubi-minimal` (has
`curl`), tenant-a UDN `10.200.0.0/16`, tenant-b `10.201.0.0/16`, hostSubnet `24`,
nodePorts **30080** (tenant-a) / **30081** (tenant-b) / **30082** (tenant-c).
Service CIDR `172.30.0.0/16`, cluster network `10.128.0.0/14/23` `[M27]`.

## Probe order is a gate chain, not a menu

```
P1 ──GATE──► P2b ──► P2c ──► P3 ──► P4 ──► P5
                         └──► P2d-i (independent, default network only)
P2a  (expected fail, characterises the blocker)     P2d-ii (expected fail at xDS)
P6   (needs P1 green)
```

**The gate is `P1.5 NodePort → UDN pod`.** The entire bridge design (P2b, P2c, P3, P4, P5)
rests on one OVN-K behaviour: a NodePort programmed on *any* node DNATs to a primary-UDN pod
*on any other node*. That is asserted in the upstream doc `[M4]` and nowhere else. If P1.5
fails, P2b/P2c/P3/P4/P5 are dead and the deliverable becomes "document the blocker" — do not
proceed to P2b on faith. P1.5 is therefore written as a 5×5 matrix, not a single curl.

## `externalTrafficPolicy` — read before writing any YAML

`ETP` only has meaning on `NodePort` / `LoadBalancer` / `ExternalIP` Services, and it is the
sharpest trap in this design `[S-risk 1]`:

- **Default to `externalTrafficPolicy: Cluster`** on the tenant app `Service` (type `NodePort`)
  and on any bridge `Service` that is ever given a node-level address. With `Cluster`, every
  node accepts the nodePort and DNATs it — so a bridge endpoint list of **all 5 node IPs** is
  correct.
- With `ETP: Local`, **only nodes that own a local endpoint serve the nodePort**. For a
  selector-less Service, "local endpoint" is decided from `endpoints[].nodeName` **in the
  slices we hand-write**. A missing or wrong `nodeName` ⇒ no node serves the port at all; a
  correct `nodeName` on only 2 of 5 entries ⇒ 3 of 5 bridge endpoints blackhole (≈60% errors,
  which looks like flakiness rather than a config bug).
- So: a probe that tests `ETP: Local` **must** carry a correct `nodeName` (and `zone`) on every
  endpoint, matching the node that actually hosts the app pod. Only P4.4 does this, and only
  because it tests client-IP preservation.
- Everywhere else the relation is: `ETP: Cluster` ⇔ bridge endpoints may be any node IP;
  `ETP: Local` ⇔ bridge endpoints must be `{ip, nodeName}` pairs of app-hosting nodes.

The scratch used `ETP: Local` unconditionally `[S-risk 1]`; we invert that default.

## Manifest layout proposal (not created in this phase)

Kustomize, because the only variable per tenant is `{name, cidr, nodePort, host}` — four
substitutions per overlay, no templating engine needed.

```
manifests/
  base/
    tenant/            # namespace, UDN, Deployment(2, anti-affine), NodePort Service
    bridge/            # selector-less Service + EndpointSlice (+ Endpoints for P2c)
    gateway-api/       # Gateway + HTTPRoute
  tenants/
    a/ b/ c/           # 4-line kustomization.yaml each (namePrefix + patches)
  platform/
    ossm3/             # Subscription + Istio + GatewayClass
    eg/                # helm values + EnvoyProxy
    rhcl/              # Subscription + OperatorGroup + Kuadrant CR
  probes/
    p1/ p2a/ p2b/ p2c/ p2d-i/ p2d-ii/ p3/ p4/ p5/ p6/
```

`base/` is parameterised by kustomize `namePrefix` + a JSON6902 patch for `cidr`/`nodePort`;
`probes/*` are thin overlays that add exactly the objects a probe needs. Nothing here is
created yet — this section is the layout contract.

---

## P1 — UDN basics

**Goal:** establish two isolated primary-L3 tenants, prove in-UDN Service routing works, prove
cross-tenant isolation, and **gate the rest of the ladder** on NodePort→UDN DNAT.

### P1.1 Namespaces

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-a
  labels:
    k8s.ovn.org/primary-user-defined-network: ""
---
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-b
  labels:
    k8s.ovn.org/primary-user-defined-network: ""
```

The label is what makes the namespace's *default* pod network the UDN; without it the pods
land on the default network and every later probe silently proves nothing `[S-risk 17]`.
Make the check fatal, not a warning.

```bash
oc apply -f p1-namespaces.yaml
oc get ns tenant-a tenant-b -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.k8s\.ovn\.org/primary-user-defined-network}{"\n"}{end}'
```

**Pass:** both namespaces exist with the label key present (empty value is correct).

### P1.2 UDNs

```yaml
apiVersion: k8s.ovn.org/v1
kind: UserDefinedNetwork
metadata:
  name: udn-a
  namespace: tenant-a
spec:
  topology: Layer3
  layer3:
    role: Primary
    subnets:
    - cidr: 10.200.0.0/16
      hostSubnet: 24
---
apiVersion: k8s.ovn.org/v1
kind: UserDefinedNetwork
metadata:
  name: udn-b
  namespace: tenant-b
spec:
  topology: Layer3
  layer3:
    role: Primary
    subnets:
    - cidr: 10.201.0.0/16
      hostSubnet: 24
```

```bash
oc apply -f p1-udns.yaml
oc wait --for=condition=NetworkReady userdefinednetwork/udn-a -n tenant-a --timeout=120s
oc wait --for=condition=NetworkReady userdefinednetwork/udn-b -n tenant-b --timeout=120s
```

**Pass:** both `NetworkReady=True`. Fields confirmed against the live CRD `[M1]`, `[M14]`.

### P1.3 App + NodePort Service (per tenant)

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-a
  namespace: tenant-a
spec:
  replicas: 2
  selector:
    matchLabels: {app: app-a}
  template:
    metadata:
      labels: {app: app-a}
    spec:
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
          - topologyKey: kubernetes.io/hostname
            labelSelector:
              matchLabels: {app: app-a}
      containers:
      - name: httpd
        image: registry.access.redhat.com/ubi9/httpd-24:1
        ports: [{containerPort: 8080}]
        readinessProbe:
          httpGet: {path: /, port: 8080}
---
apiVersion: v1
kind: Service
metadata:
  name: app-a
  namespace: tenant-a
spec:
  type: NodePort
  externalTrafficPolicy: Cluster   # P1.5 gate depends on this; see the ETP section
  selector: {app: app-a}
  ports:
  - name: http
    port: 80
    targetPort: 8080
    nodePort: 30080
---
apiVersion: v1
kind: Pod
metadata:
  name: tools-a
  namespace: tenant-a
spec:
  containers:
  - name: tools
    image: registry.access.redhat.com/ubi9/ubi-minimal
    command: ["sleep", "86400"]
```

`replicas: 2` + **required** anti-affinity guarantees the app occupies exactly 2 of the 5
nodes, which is what makes P1.5's "node without a local app pod" deterministic.

Duplicate for tenant-b with `app-a→app-b`, `udn-a→(implicit)`, `30080→30081`, `tools-a→tools-b`.

**Pass:** `oc wait --for=condition=Available deploy/app-a -n tenant-a`; `app-a` and `tools-a`
pods `Running`; `oc get svc app-a -n tenant-a` shows `172.30.x.x` + `30080:...`.

### P1.4 Verification — UDN addressing

```bash
# primary-network IP, from the authoritative OVN-K annotation
oc get pod -n tenant-a -l app=app-a -o json | jq -r '.items[] |
  "\(.metadata.name) \(.spec.nodeName) " +
  ([.metadata.annotations["k8s.ovn.org/pod-networks"] | fromjson | .[] |
    select(.role=="primary") | .ip_address] | join(","))'

# same thing via the CNI network-status annotation, family by family
oc get pod -n tenant-a -l app=app-a -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}{"\n"}{end}'
```

**Pass:** every app pod's `role=primary` address is inside `10.200.0.0/16` with a `/24` mask,
i.e. `10.200.<node-index>.x/24`; `network-status` reports `"default":true` with the same
`10.200.x` IP. **Fail** if any address is `10.128.0.0/14` — that means the namespace label or
the UDN role is wrong, and P1.5 would "pass" for the wrong reason.

### P1.5 GATE — NodePort → UDN pod, from a node with no app pod, across all nodes

```bash
APP_NODES=$(oc get pod -n tenant-a -l app=app-a -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
echo "app runs on: $APP_NODES"

FREE_NODE=$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -vxF "$APP_NODES" | head -1)
echo "gate pod pinned to (no local app pod): $FREE_NODE"

oc run np-gate -n default --image=registry.access.redhat.com/ubi9/ubi-minimal \
  --restart=Never --command -- sleep 86400 \
  --overrides="{\"spec\":{\"nodeName\":\"$FREE_NODE\"}}"
oc wait --for=condition=Ready pod/np-gate -n default --timeout=120s

for ip in $(oc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'); do
  printf '%-14s ' "$ip"
  oc exec np-gate -n default -- curl -sS -o /dev/null -w '%{http_code} %{time_total}s\n' --max-time 5 "http://$ip:30080"
done
```

**Pass — this is the gate, hold it to a high bar:**

1. All **5** rows return `200` (not `000`, not `28`/timeout).
2. The pod's own node (`$FREE_NODE`) is **not** in `$APP_NODES`, so success on that row proves
   the NodePort DNATs to a pod on a *different* node — the exact behaviour `[M4]` claims.
3. Repeat the loop from a tooling pod *inside* `tenant-b` (`oc exec tools-b -n tenant-b -- curl ...`)
   and record the result. It is expected to also work `[M4]`, but it is a different code path
   (UDN-originated → node) and worth knowing before writing P6.

**Fail ⇒ stop.** Record which nodes failed. If exactly the app-hosting nodes pass, `ETP` was
`Local` (or the Service was edited) — re-check `spec.externalTrafficPolicy`. If *none* pass,
the bridge design has no foundation: skip to "Document the blocker" and do not run P2b–P5.

### P1.6 Verification — in-UDN ClusterIP and DNS

```bash
oc exec tools-a -n tenant-a -- curl -sS -o /dev/null -w '%{http_code}\n' http://app-a.tenant-a.svc.cluster.local:80
oc exec tools-a -n tenant-a -- curl -sS -o /dev/null -w '%{http_code}\n' "http://$(oc get svc app-a -n tenant-a -o jsonpath='{.spec.clusterIP}'):80"
```

**Pass:** both `200`. This is the in-UDN ClusterIP path required by `[M3]`, and it also proves
cluster DNS is reachable because `openshift-dns/dns-default` is in the UDN allowlist `[M8]`.

### P1.7 Verification — cross-tenant isolation FAILS (as required)

```bash
B_POD=$(oc get pod -n tenant-b -l app=app-b -o jsonpath='{.items[0].status.podIP}')
B_SVC=$(oc get svc app-b -n tenant-b -o jsonpath='{.spec.clusterIP}')

oc exec tools-a -n tenant-a -- curl -sS --max-time 5 "http://${B_POD}:8080"; echo "pod-ip exit=$?"
oc exec tools-a -n tenant-a -- curl -sS --max-time 5 "http://${B_SVC}:80";    echo "clusterip exit=$?"
```

**Pass:** both fail — `exit=28` (timeout) is the expected signature, because OVN ACLs **drop**
rather than reject. `exit=7`/connection-refused also counts as isolated but note it, since it
suggests something answered. Any `200` is a hard fail of the isolation claim.

### P1.8 Verification — mirrored EndpointSlices

```bash
echo '--- mirror slices (k8s.ovn.org/service-name) ---'
oc get endpointslice -n tenant-a -o json | jq -r '.items[] |
  select(.metadata.labels["k8s.ovn.org/service-name"]=="app-a") |
  "\(.metadata.name) net=\(.metadata.annotations["k8s.ovn.org/endpointslice-network"]) " +
  "src=\(.metadata.annotations["k8s.ovn.org/source-endpointslice"]) " +
  "addrs=\([.endpoints[].addresses[]]|join(","))"'

echo '--- standard slices (kubernetes.io/service-name) ---'
oc get endpointslice -n tenant-a -o json | jq -r '.items[] |
  select(.metadata.labels["kubernetes.io/service-name"]=="app-a") |
  "\(.metadata.name) addrs=\([.endpoints[].addresses[]]|join(","))"'
```

**Pass:**

- exactly one mirror slice per address family, `managed-by=endpointslice-mirror-controller.k8s.ovn.org`,
  addresses inside `10.200.0.0/16`, `endpointslice-network` non-empty `[M5]`;
- standard slice addresses inside `10.128.0.0/14` **and different** from the mirror `[M6]`.

Recording both families side by side is the single most valuable artifact of P1: it is the
documented root cause of P2a and it is what makes the bridge's "wrong endpoint list" argument
concrete rather than theoretical.

If mirror slices carry `10.128.x`, the whole bridge premise is wrong — stop and re-read `[M6]`.

---

## P2a — Gateway API + UDN (expected FAIL; characterise it)

**Goal:** produce evidence of *where* the OCP-supported Gateway API path breaks against a
primary UDN, since `[M12]` states it is unsupported but not how it fails. Two independent
failure layers are predicted; capture both.

### P2a.1 Install OSSM 3 (blocking, one-off)

```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: servicemeshoperator3
  namespace: openshift-operators
spec:
  channel: stable                # 3.5.1 GA. NOT `candidates` (3.0.0-tp.2) — see [M15]
  installPlanApproval: Automatic
  name: servicemeshoperator3
  source: redhat-operators
  sourceNamespace: openshift-marketplace
```

```bash
oc apply -f p2a-sub.yaml
oc wait --for=jsonpath='{.status.phase}'=Succeeded \
  csv -n openshift-operators -l operators.coreos.com/servicemeshoperator3.openshift-operators --timeout=15m
oc api-resources --api-group=sailoperator.io     # confirm the served version before writing the Istio CR
```

### P2a.2 Istio control plane

```yaml
apiVersion: sailoperator.io/v1        # confirm from the previous command; 3.0.x served v1alpha1
kind: Istio
metadata:
  name: default
spec: {}
```

```bash
oc apply -f p2a-istio.yaml
oc wait --for=condition=Ready istio/default --timeout=10m
oc get gatewayclass                    # Sail Operator publishes `istio`
```

### P2a.3 Gateway + HTTPRoute **inside** tenant-a

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gw-a
  namespace: tenant-a
spec:
  gatewayClassName: istio
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes:
      namespaces: {from: Same}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: app-a
  namespace: tenant-a
spec:
  parentRefs: [{name: gw-a}]
  hostnames: ["app-a.example.com"]
  rules:
  - backendRefs: [{name: app-a, port: 80}]
```

Do **not** set `spec.addresses` — it is rejected on OCP and puts the Gateway in an error state
`[M28]`.

### P2a.4 Capture the failure

```bash
oc get gateway gw-a -n tenant-a -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
oc get pods -n tenant-a -l gateway.networking.k8s.io/gateway-name=gw-a

GW_POD=$(oc get pod -n tenant-a -l gateway.networking.k8s.io/gateway-name=gw-a -o jsonpath='{.items[0].metadata.name}')
echo "gateway pod UDN IP:"; oc get pod "$GW_POD" -n tenant-a -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}'

# layer 1: can the sidecar reach istiod at all?
oc logs -n tenant-a "$GW_POD" -c istio-proxy --tail=60

# layer 2: how many upstream clusters did it ever learn about?
oc exec -n tenant-a "$GW_POD" -c istio-proxy -- curl -s localhost:15000/clusters 2>&1 | grep -c 'app-a' || true

# the data-plane service, if one was provisioned
oc get svc -n tenant-a -l gateway.networking.k8s.io/gateway-name=gw-a -o wide
```

**Predicted result — two layers, in this order:**

1. **xDS unreachable (fatal, first).** The gateway pod's only interface is the UDN. `istiod`'s
   ClusterIP is on the default network, and the UDN allowlist is
   `default/kubernetes,openshift-dns/dns-default` only `[M8]`. So the sidecar never receives
   config. Signature: `istio-proxy` logs cycling on `failed to connect to istiod` /
   `connection refused` to `istiod.istio-system.svc:15012`; `localhost:15000/clusters` returns
   **0** `app-a` entries; Gateway conditions never reach `Programmed=True`.
2. **Wrong endpoints (masked by layer 1).** Even given config, the `app-a` cluster would be
   built from the standard EndpointSlice and contain `10.128.x` addresses that the UDN pod
   cannot route to `[M6]` — compare against the P1.8 dump.

**Pass:** the probe is a success when **all three** artifacts exist and layer 1 is confirmed:
(a) Gateway/HTTPRoute status conditions, (b) sidecar log excerpt, (c) `clusters` count == 0
plus the P1.8 endpoint comparison. That is the citable evidence for "there is no supported L7
path into a UDN".

**If P2a unexpectedly PASSES** (curl through the gateway returns 200): the Red Hat position has
changed. Stop the ladder, re-read `[M12]`/`[S5]` for the current release, and re-plan P2b–P5
around the in-tenant Gateway instead of the bridge.

---

## P2b — Istio bridge: default-network Gateway → NodePort on the UDN app

**Goal:** keep the L7 data plane off the UDN entirely; reach the tenant through the one thing
that crosses the boundary (`[M4]`) — a NodePort — using a selector-less Service fed by a
hand-written EndpointSlice of node IPs.

**Preconditions:** P1.5 gate green. Gateway + HTTPRoute + bridge Service all live in the *same*
default-network namespace, so **no `ReferenceGrant` is needed** (a cross-namespace `backendRef`
would require one, and `Route` backends cannot cross namespaces at all).

### P2b.1 Namespace + bridge

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: gw
---
apiVersion: v1
kind: Service
metadata:
  name: bridge-a
  namespace: gw
spec:
  # no selector: the endpoint list is ours. `type` stays ClusterIP — ETP does not apply here.
  ports:
  - name: http
    port: 80
    targetPort: 8080
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: bridge-a-1
  namespace: gw
  labels:
    kubernetes.io/service-name: bridge-a
    endpointslice.kubernetes.io/managed-by: probe
addressType: IPv4
ports:
- name: http
  port: 30080          # the NODEPORT, not 8080: Envoy dials address:slicePort
  protocol: TCP
endpoints:
- addresses: ["10.0.10.158"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-10-158.us-east-2.compute.internal
  zone: us-east-2c
- addresses: ["10.0.22.236"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-22-236.us-east-2.compute.internal
  zone: us-east-2b
- addresses: ["10.0.44.80"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-44-80.us-east-2.compute.internal
  zone: us-east-2a
- addresses: ["10.0.49.95"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-49-95.us-east-2.compute.internal
  zone: us-east-2b
- addresses: ["10.0.83.66"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-83-66.us-east-2.compute.internal
  zone: us-east-2c
```

Notes that are load-bearing, not cosmetic:

- **`ports[].port` is `30080`.** A selector-less Service does not resolve `targetPort`; the
  serving port comes from the slice `[S-risk 5]`. `targetPort: 8080` above is inert and exists
  only so the Service reads normally and so the port **name** matches the slice.
- **`nodeName` is present even though `ETP: Cluster`** makes it unnecessary for serving. It
  costs one line per endpoint and it is what lets this same object survive an `ETP: Local` test
  (P4.4) without being rewritten. Wrong `nodeName` with `ETP: Local` silently kills the port.
- **`conditions.serving: true`**, not just `ready` — Envoy honours both, and the scratch's
  writer copied them for this reason `[S-risk 14]`.
- All 5 node IPs are listed **because** the app Service is `ETP: Cluster`. If anyone flips that
  Service to `ETP: Local`, this list must shrink to the 2 app-hosting nodes or 3 of 5 entries
  blackhole.

### P2b.2 Gateway + HTTPRoute (default network)

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gw
  namespace: gw
spec:
  gatewayClassName: istio
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes:
      namespaces: {from: Same}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: app-a
  namespace: gw
spec:
  parentRefs: [{name: gw}]
  hostnames: ["app-a.example.com"]
  rules:
  - backendRefs: [{name: bridge-a, port: 80}]
```

### P2b.3 Verify

```bash
oc wait --for=condition=Programmed gateway/gw -n gw --timeout=5m

GW_HOST=$(oc get svc -n gw gw-istio -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
echo "gateway LB: $GW_HOST"

# positive: routes to a tenant-a pod via its Host header
curl -sS -H 'Host: app-a.example.com' "http://${GW_HOST}/" | grep -Eo 'pod[^<]*|<title>[^<]*'
echo "http=$?"

# negative control: unknown host must not reach the tenant
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: nope.example.com' "http://${GW_HOST}/"

# prove the endpoints Envoy actually holds are node IPs:30080, not 10.128.x / 10.200.x
GW_POD=$(oc get pod -n gw -l gateway.networking.k8s.io/gateway-name=gw -o jsonpath='{.items[0].metadata.name}')
oc exec -n gw "$GW_POD" -c istio-proxy -- curl -s localhost:15000/clusters | grep -A2 'outbound.*bridge-a' | head -20
```

**Pass:**

1. `Programmed=True`, and the `clusters` dump shows upstream hosts `10.0.x.x:30080` — if it
   shows `10.128.x:8080` the wrong Service was referenced; if it shows `10.200.x:8080` someone
   pointed the route straight at the UDN Service, which is the P2a failure.
2. Positive request returns `200` and the body names a pod that `oc get pod -n tenant-a` also
   knows (tenant boundary actually crossed).
3. Negative control returns `404`.
4. Repeat the positive request 10× and assert **10/10** `200` — a mix here means some node IPs
   are not serving the nodePort, i.e. the P1.5 gate was not actually green.

**Known limitation to record, not fix:** this bridge is *not* topology-aware — Envoy sends every
request from a gateway pod to a random node in the region, then OVN forwards again. That is a
second network hop and it discards the pod-level load balancing Envoy would otherwise do
(`bridge-a` has 5 endpoints — nodes — not 2 — pods). It is the price of `[M4]` being the only
cross-boundary path.

---

## P2c — Router shards: IngressController per tenant → same bridge

**Goal:** the fully Red Hat supported L7 path: HAProxy router on the default network, one shard
per tenant, backend reached over NodePort.

**Key difference from P2b:** HAProxy reads **`Endpoints`**, not `EndpointSlice`, so this probe
creates both objects for the same Service. Creating only the slice is the single most likely
way to get a 503 with no useful error.

### P2c.1 Tenant edge namespace + bridge

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: edge-a
  labels:
    ingress: tenant-a          # must be seen by BOTH selectors below
---
apiVersion: v1
kind: Service
metadata:
  name: bridge-a
  namespace: edge-a
spec:
  ports:
  - name: http
    port: 80
    targetPort: 8080
---
apiVersion: v1
kind: Endpoints
metadata:
  name: bridge-a
  namespace: edge-a
subsets:
- addresses:
  - {ip: 10.0.10.158, nodeName: ip-10-0-10-158.us-east-2.compute.internal}
  - {ip: 10.0.22.236, nodeName: ip-10-0-22-236.us-east-2.compute.internal}
  - {ip: 10.0.44.80,  nodeName: ip-10-0-44-80.us-east-2.compute.internal}
  - {ip: 10.0.49.95,  nodeName: ip-10-0-49-95.us-east-2.compute.internal}
  - {ip: 10.0.83.66,  nodeName: ip-10-0-83-66.us-east-2.compute.internal}
  ports:
  - name: http
    port: 30080
    protocol: TCP
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: bridge-a-1
  namespace: edge-a
  labels:
    kubernetes.io/service-name: bridge-a
    endpointslice.kubernetes.io/managed-by: probe
addressType: IPv4
ports: [{name: http, port: 30080, protocol: TCP}]
endpoints:
- addresses: ["10.0.10.158"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-10-158.us-east-2.compute.internal
- addresses: ["10.0.22.236"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-22-236.us-east-2.compute.internal
- addresses: ["10.0.44.80"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-44-80.us-east-2.compute.internal
- addresses: ["10.0.49.95"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-49-95.us-east-2.compute.internal
- addresses: ["10.0.83.66"]
  conditions: {ready: true, serving: true, terminating: false}
  nodeName: ip-10-0-83-66.us-east-2.compute.internal
```

### P2c.2 Router shard + Route

```yaml
apiVersion: operator.openshift.io/v1
kind: IngressController
metadata:
  name: tenant-a
  namespace: openshift-ingress-operator
spec:
  domain: tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com
  replicas: 2
  endpointPublishingStrategy:
    type: LoadBalancer
    loadBalancer: {scope: External}
  routeSelector:
    matchLabels: {ingress: tenant-a}
  namespaceSelector:
    matchLabels: {ingress: tenant-a}
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: app-a
  namespace: edge-a
spec:
  host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com
  to: {kind: Service, name: bridge-a, weight: 100}
  port: {targetPort: http}
  wildcardPolicy: None
```

`domain` must not collide with the default shard's `apps.ocp.lf4k9…`; the NLB hostname is what
we actually curl, and DNS for `tenant-a.apps…` is never created. That is fine for a probe and
must be fixed for P3 by wiring `*.tenant-a.apps…` CNAME → NLB.

Gotcha, live-verified: in the **spec** the strategy type is `LoadBalancer`, but in **status** the
same field reads `LoadBalancerService`, and the LB hostname is not on the IngressController at
all — it is on the shard's own Service, `router-tenant-a` (the default shard's Service is
`router-default`). Scripts that grep status for `LoadBalancer` or for a `hostname` find neither.

### P2c.3 Verify

```bash
oc wait --for=condition=Available ingresscontroller/tenant-a -n openshift-ingress-operator --timeout=10m

# The shard address is NOT on the IngressController status. A shard named `tenant-a`
# owns a router Service called `router-tenant-a` (same pattern as `router-default`).
SHARD_HOST=$(oc get svc router-tenant-a -n openshift-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
echo "shard LB: $SHARD_HOST"

# the Route must be admitted BY THIS SHARD, not by `default`
oc get route app-a -n edge-a -o jsonpath='{.status.ingress[0].routerName} {.status.ingress[0].conditions[?(@.type=="Admitted")].status}{"\n"}'

curl -sS -o /dev/null -w '%{http_code}\n' \
  -H 'Host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://${SHARD_HOST}/"
curl -sS -H 'Host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://${SHARD_HOST}/" | grep -o '<title>[^<]*'
```

**Pass:** `routerName` is **`tenant-a`** (if it says `default`, the Route matched the wrong shard
— `[S-risk 2]`), `Admitted=True`, `http=200`, and the body is the tenant-a httpd page.

**Also assert the default shard did not pick it up:**
```bash
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com' \
  "http://$(oc get svc router-default -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')/"
```
Expect `404` — the default router has no such route.

---

## P2d-i — RHCL + Envoy Gateway on the **default** network

**Goal:** prove the RHCL policy plane (401 without API key, 429 over limit) works at all, with
every component on the default network. Deliberately avoids UDNs — this is the control that
makes P2d-ii's failure meaningful.

Upstream only: `envoy-gateway` is **not** in `redhat-operators` `[M20]`, so this combination is
*not* Red Hat supported even though Kuadrant supports it `[M18]`. Record that in the outcome.

### P2d-i.1 Envoy Gateway (helm, upstream)

```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm --version v1.5.0 \
  -n envoy-gateway-system --create-namespace --wait
oc wait --for=condition=Available deploy/envoy-gateway -n envoy-gateway-system --timeout=5m
```

Kuadrant needs `EnvoyPatchPolicy`, which is off by default `[M23]`:

```bash
TMP=$(mktemp -d)
oc get cm envoy-gateway-config -n envoy-gateway-system -o jsonpath='{.data.envoy-gateway\.yaml}' > "$TMP/eg.yaml"
yq -i '.extensionApis.enableEnvoyPatchPolicy = true' "$TMP/eg.yaml"
oc create cm envoy-gateway-config -n envoy-gateway-system \
  --from-file=envoy-gateway.yaml="$TMP/eg.yaml" --dry-run=client -o yaml | oc replace -f -
oc rollout restart deploy/envoy-gateway -n envoy-gateway-system
oc wait --for=condition=Available deploy/envoy-gateway -n envoy-gateway-system --timeout=5m
```

### P2d-i.2 RHCL 1.5 + Kuadrant instance

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: kuadrant-system
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: kuadrant
  namespace: kuadrant-system
spec: {}                     # empty spec = AllNamespaces, the only supported install mode [M17]
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: rhcl-operator
  namespace: kuadrant-system
spec:
  channel: stable-1.5
  installPlanApproval: Automatic
  name: rhcl-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
---
apiVersion: kuadrant.io/v1beta1
kind: Kuadrant
metadata:
  name: kuadrant
  namespace: kuadrant-system
spec: {}
```

cert-manager is already installed on this cluster (`cert-manager-operator v1.21.0`, `Succeeded`),
which Kuadrant requires.

```bash
oc wait --for=jsonpath='{.status.phase}'=Succeeded \
  csv -n kuadrant-system -l operators.coreos.com/rhcl-operator.kuadrant-system --timeout=15m
oc get kuadrant -n kuadrant-system
```

No `ISTIO_GATEWAY_CONTROLLER_NAMES` patch is needed for EG — its controller name is already the
Kuadrant default, `gateway.envoyproxy.io/gatewayclass-controller` `[M19]`. This is exactly the
trap P5 walks into if the winner turns out to be Istio-based.

### P2d-i.3 Class, app, gateway, route

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
---
apiVersion: v1
kind: Namespace
metadata:
  name: demo
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: demo
  namespace: demo
spec:
  replicas: 2
  selector: {matchLabels: {app: demo}}
  template:
    metadata: {labels: {app: demo}}
    spec:
      containers:
      - name: httpd
        image: registry.access.redhat.com/ubi9/httpd-24:1
        ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata:
  name: demo
  namespace: demo
spec:
  selector: {app: demo}
  ports: [{name: http, port: 80, targetPort: 8080}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: eg
  namespace: demo
spec:
  gatewayClassName: eg
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes: {namespaces: {from: Same}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: demo
  namespace: demo
spec:
  parentRefs: [{name: eg}]
  hostnames: ["demo.example.com"]
  rules:
  - backendRefs: [{name: demo, port: 80}]
```

### P2d-i.4 Policies

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: api-key-1
  namespace: demo
  labels:
    group: friends
    authorino.kuadrant.io/managed-by: authorino
stringData:
  api_key: ndyBzreUzF4zqDQsqSPMHkRhriEOtcRx
type: Opaque
---
apiVersion: kuadrant.io/v1
kind: AuthPolicy
metadata:
  name: api-key
  namespace: demo
spec:
  targetRef: {group: gateway.networking.k8s.io, kind: HTTPRoute, name: demo}
  rules:
    authentication:
      friends:
        apiKey:
          selector: {matchLabels: {group: friends}}
          credentials:
            authorizationHeader: {prefix: APIKEY}
---
apiVersion: kuadrant.io/v1
kind: RateLimitPolicy
metadata:
  name: five-per-ten
  namespace: demo
spec:
  targetRef: {group: gateway.networking.k8s.io, kind: HTTPRoute, name: demo}
  limits:
    low:
      rates: [{limit: 5, window: 10s}]
      counters: [{expression: request.path}]
```

### P2d-i.5 Verify

```bash
GW_HOST=$(oc get svc -n demo -l gateway.envoyproxy.io/owning-gateway-name=eg \
  -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')
echo "eg LB: $GW_HOST"

# 1. no credentials -> 401
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: demo.example.com' "http://${GW_HOST}/"
# 2. with the API key -> 200
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: demo.example.com' \
  -H 'Authorization: APIKEY ndyBzreUzF4zqDQsqSPMHkRhriEOtcRx' "http://${GW_HOST}/"
# 3. burst -> 200,200,200,200,200 then 429
for i in $(seq 1 8); do
  curl -sS -o /dev/null -w '%{http_code} ' -H 'Host: demo.example.com' \
    -H 'Authorization: APIKEY ndyBzreUzF4zqDQsqSPMHkRhriEOtcRx' "http://${GW_HOST}/"
done; echo
```

**Pass:** `401`; then `200`; then exactly five `200` followed by `429`.

**Diagnostic if policies are inert** (everything returns `200`): confirm the WasmPlugin exists —
`oc get wasmplugin -A`. Absent ⇒ the controller-name/env configuration is wrong `[M19]`, or
`enableEnvoyPatchPolicy` was not applied `[M23]`.

---

## P2d-ii — EG data plane **inside** tenant-a with `routingType: Service`

**Goal:** test whether `routingType: Service` `[M21]` can make an EG data plane that sits *in* the
UDN work — it would dial the UDN Service's ClusterIP, which is the correct address, and would
restore NodePort-free operation.

**Predicted outcome: FAIL, at xDS, before routing is ever exercised.** Do the diagnostic first.

### P2d-ii.1 Read the actual bootstrap (do this before changing anything)

```bash
oc get cm -n envoy-gateway-system -o yaml | grep -B3 -A10 'xds_cluster'
```

This prints the address EG's data plane is compiled to dial. Everything below depends on it,
and it is **not configurable** `[M22]` — the API docs state that setting the xDS cluster makes
the `EnvoyProxy` resource be rejected. Record the literal value in the probe log.

### P2d-ii.2 Tenant-side EnvoyProxy + Gateway

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: udn-a
  namespace: tenant-a
spec:
  routingType: Service       # dial the Service ClusterIP, not endpoint addresses [M21]
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: eg-a
  namespace: tenant-a
spec:
  gatewayClassName: eg
  infrastructure:
    parametersRef:
      group: gateway.envoyproxy.io
      kind: EnvoyProxy
      name: udn-a
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes: {namespaces: {from: Same}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: app-a
  namespace: tenant-a
spec:
  parentRefs: [{name: eg-a}]
  hostnames: ["app-a.example.com"]
  rules:
  - backendRefs: [{name: app-a, port: 80}]
```

### P2d-ii.3 Capture the failure

```bash
oc get pods -n tenant-a -l gateway.envoyproxy.io/owning-gateway-name=eg-a -o wide
oc logs -n tenant-a -l gateway.envoyproxy.io/owning-gateway-name=eg-a --tail=60
oc get gateway eg-a -n tenant-a -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

Expected: envoy pods `Running` but not ready, log cycling on connect failure to the xDS address
from P2d-ii.1, Gateway never `Programmed=True`. Same root cause as P2a layer 1 `[M8]` — a UDN
pod may reach only `default/kubernetes` and `openshift-dns/dns-default`.

### P2d-ii.4 NodePort xDS workaround — attempt, then document

Three options in ascending cost. **Try (a), expect (b) to be the real answer.**

**(a) Publish xDS on a NodePort and override the bootstrap.**

```bash
oc patch svc envoy-gateway -n envoy-gateway-system \
  -p '{"spec":{"type":"NodePort"}}'
oc get svc envoy-gateway -n envoy-gateway-system -o jsonpath='{.spec.ports[?(@.name=="xds")].nodePort}{"\n"}'
```

Then add `spec.bootstrap` to the `EnvoyProxy` with the xDS cluster rewritten to a node IP and
that nodePort, and re-apply. **Expected: rejected** by EG validation `[M22]`. Capture the
admission error verbatim — that error *is* the finding, because it proves the workaround is
architecturally closed, not merely undocumented. Revert the Service patch afterwards.

**(b) Extend `udn-allowed-default-services`** to include `envoy-gateway-system/envoy-gateway`.
This is the only configuration-level fix, it is cluster-scoped, it loosens isolation for *every*
UDN on the cluster, and it is a platform-team change — document it as a request, do not do it in
a probe. Note for the write-up: it also has to be repeated for `istiod`, so an Istio-in-UDN design
needs the same concession.

**(c) Per-tenant EG control plane inside the UDN.** Run a second `envoy-gateway` deployment in
`tenant-a` so control plane and data plane share the network. Functionally plausible, but it is
one control plane per tenant — a scaling and upgrade story, not a probe. Record as a rejected
option unless (b) is refused.

### P2d-ii.5 What would be different if xDS worked

Worth stating once so the finding is precise: with `routingType: Service`, Envoy would dial
`app-a`'s **ClusterIP** (`172.30.x`), which *is* reachable from inside tenant-a — so the P2a
layer-2 problem genuinely disappears. The blocker is purely the control-plane connection. That
makes this the most attractive future option if Red Hat ever ships a UDN-aware EG/Istio control
plane, and it belongs in the outcomes doc as "one gate away".

---

## P3 — Per-tenant load balancers, external curl

**Goal:** one LB hostname per tenant, reachable from outside the cluster.

**Correct the brief:** on AWS this is a per-tenant LB **hostname**, not an IP `[M25]`. The
sandbox's default router is a classic ELB (`…elb.amazonaws.com`), so NLB must be requested
explicitly and expectations about "IPs" dropped.

Reuse P2c's `IngressController` with the AWS provider parameters added:

```yaml
apiVersion: operator.openshift.io/v1
kind: IngressController
metadata:
  name: tenant-a
  namespace: openshift-ingress-operator
spec:
  domain: tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com
  replicas: 2
  endpointPublishingStrategy:
    type: LoadBalancer
    loadBalancer:
      scope: External
      providerParameters:
        type: AWS
        aws:
          type: NLB
          crossZoneLoadBalancing: {enabled: true}
  routeSelector: {matchLabels: {ingress: tenant-a}}
  namespaceSelector: {matchLabels: {ingress: tenant-a}}
```

```bash
oc apply -f p3-ic.yaml
oc wait --for=condition=Available ingresscontroller/tenant-a -n openshift-ingress-operator --timeout=15m

A=$(oc get svc router-tenant-a -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
B=$(oc get svc router-tenant-b -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
echo "tenant-a: $A"; echo "tenant-b: $B"

# confirm the AWS provider honoured `type: NLB` (default on this cluster is Classic)
oc get ingresscontroller tenant-a -n openshift-ingress-operator \
  -o jsonpath='{.status.endpointPublishingStrategy.providerParameters.aws.type}{"\n"}'

curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://$A/"
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: app-b.tenant-b.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://$B/"

# cross-check: tenant-a's LB must NOT serve tenant-b's hostname
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: app-b.tenant-b.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://$A/"
```

**Pass:** two distinct NLB hostnames; each returns `200` for its own host; the cross-check
returns `404`. Run from outside the cluster (this workstation) — an in-cluster curl does not
prove external reachability.

**Cost note to record:** each `IngressController` with `LoadBalancer` provisions a real ELB.
P2c + P3 across two tenants = 2 extra ELBs on top of `router-default`. Tear down
`oc delete ingresscontroller tenant-a tenant-b -n openshift-ingress-operator` when done.

---

## P4 — Full tenant stack (2 apps, host/path routing, isolation)

**Goal:** the shape we would actually ship: 2 apps per tenant, one hostname per tenant with
path-based routing, and isolation proven at both L3 and L7.

### P4.1 Second app per tenant

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-a2
  namespace: tenant-a
spec:
  replicas: 2
  selector: {matchLabels: {app: app-a2}}
  template:
    metadata: {labels: {app: app-a2}}
    spec:
      containers:
      - name: httpd
        image: registry.access.redhat.com/ubi9/httpd-24:1
        ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata:
  name: app-a2
  namespace: tenant-a
spec:
  type: NodePort
  externalTrafficPolicy: Cluster
  selector: {app: app-a2}
  ports: [{name: http, port: 80, targetPort: 8080, nodePort: 30083}]
```

### P4.2 Path routing on one host

```yaml
apiVersion: v1
kind: Service
metadata:
  name: bridge-a2
  namespace: edge-a
spec:
  ports: [{name: http, port: 80, targetPort: 8080}]
---
apiVersion: v1
kind: Endpoints
metadata:
  name: bridge-a2
  namespace: edge-a
subsets:
- addresses:
  - {ip: 10.0.10.158, nodeName: ip-10-0-10-158.us-east-2.compute.internal}
  - {ip: 10.0.22.236, nodeName: ip-10-0-22-236.us-east-2.compute.internal}
  - {ip: 10.0.44.80,  nodeName: ip-10-0-44-80.us-east-2.compute.internal}
  - {ip: 10.0.49.95,  nodeName: ip-10-0-49-95.us-east-2.compute.internal}
  - {ip: 10.0.83.66,  nodeName: ip-10-0-83-66.us-east-2.compute.internal}
  ports: [{name: http, port: 30083, protocol: TCP}]
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: app-a2
  namespace: edge-a
spec:
  host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com
  path: /v2
  to: {kind: Service, name: bridge-a2, weight: 100}
  port: {targetPort: http}
  wildcardPolicy: None
```

`path: /v2` + the existing `app-a` route with no path gives longest-prefix matching on the same
host — no new hostname, no wildcard cert work.

### P4.3 Verify

```bash
H=app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com
SHARD=$(oc get svc router-tenant-a -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

curl -sS -o /dev/null -w 'root=%{http_code} ' -H "Host: $H" "http://$SHARD/"
curl -sS -o /dev/null -w 'v2=%{http_code}\n'   -H "Host: $H" "http://$SHARD/v2/"

# isolation: tenant-b's app must not be reachable through tenant-a's edge
oc exec tools-a -n tenant-a -- curl -sS --max-time 5 "http://$(oc get pod -n tenant-b -l app=app-b -o jsonpath='{.items[0].status.podIP}'):8080"; echo "x-tenant exit=$?"

# isolation at L7: tenant-a's route must not serve tenant-b's host
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: app-b.tenant-b.apps.ocp.lf4k9.sandbox1266.opentlc.com' "http://$SHARD/"
```

**Pass:** `root=200`, `v2=200`; `x-tenant exit=28`; wrong-host `404`.

### P4.4 Optional — `ETP: Local` and client-IP preservation

Only run this if client-IP preservation is a requirement. Flip **both** tenant-a app Services to
`externalTrafficPolicy: Local`, then **immediately shrink the bridge endpoint lists to the two
app-hosting nodes and confirm `nodeName` is correct on each**:

```bash
for s in app-a app-a2; do oc patch svc "$s" -n tenant-a -p '{"spec":{"externalTrafficPolicy":"Local"}}'; done
oc get pod -n tenant-a -l 'app in (app-a,app-a2)' -o jsonpath='{range .items[*]}{.metadata.labels.app}{" "}{.spec.nodeName}{"\n"}{end}' | sort -u
```

**Pass:** after the endpoints are corrected, 10/10 requests `200` and the app logs/echo a real
client IP. **Any 5xx or timeout means the endpoint list still contains a node that owns no local
pod** — that is the failure mode this probe exists to demonstrate, and it is why `Cluster` is the
default everywhere else.

---

## P5 — RHCL policies on the winning architecture

**Goal:** the same 401/429 assertions as P2d-i, but attached to whatever won P2c/P3.

### P5.1 Wire Kuadrant to the OCP Gateway controller (Istio path)

Required **only** if the winner is OSSM/OCP-Gateway-API based. Without it, policies report
`Enforced` and enforce nothing `[M19]`:

```bash
oc patch subscription rhcl-operator -n kuadrant-system --type=json \
  -p='[{"op":"add","path":"/spec/config","value":{"env":[
      {"name":"ISTIO_GATEWAY_CONTROLLER_NAMES","value":"openshift.io/gateway-controller/v1"}]}}]'
oc rollout status deploy/kuadrant-operator-controller-manager -n kuadrant-system --timeout=5m
```

### P5.2 Attach to an `HTTPRoute`

`AuthPolicy`/`RateLimitPolicy` target Gateway API objects; a `Route` (P2c) cannot be a target, so
the policy-carrying probe uses the P2b/P4 `HTTPRoute`. Reuse the P2d-i.4 objects with
`namespace: gw` and `name: app-a`.

### P5.3 Verify

```bash
H=app-a.example.com
GW_HOST=$(oc get svc -n gw gw-istio -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

oc get authpolicy,ratelimitpolicy -n gw
oc get wasmplugin -A                                          # must be non-empty
curl -sS -o /dev/null -w 'anon=%{http_code} ' -H "Host: $H" "http://${GW_HOST}/"
curl -sS -o /dev/null -w 'key=%{http_code} '  -H "Host: $H" -H 'Authorization: APIKEY ndyBzreUzF4zqDQsqSPMHkRhriEOtcRx' "http://${GW_HOST}/"
for i in $(seq 1 8); do curl -sS -o /dev/null -w '%{http_code} ' -H "Host: $H" \
  -H 'Authorization: APIKEY ndyBzreUzF4zqDQsqSPMHkRhriEOtcRx' "http://${GW_HOST}/"; done; echo
```

**Pass:** `anon=401`, `key=200`, then five `200` and a `429`. **And** re-run P4 isolation checks
after policies are attached — a WasmPlugin that fails open would show up as `anon=200`.

**Policy enforcement point matters:** the Wasm shim runs in the gateway pod, which is on the
default network in this design. That is exactly why P5 works and P2d-ii would not — worth one
sentence in the outcomes doc.

---

## P6 — Overlapping IPv4: tenant-c reuses `10.200.0.0/16`

**Goal:** prove two tenants can share an address plan — `[M7]` says they can, per-UDN masquerade
IPs prevent host conntrack collisions.

### P6.1 Third tenant, same CIDR as tenant-a

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-c
  labels:
    k8s.ovn.org/primary-user-defined-network: ""
---
apiVersion: k8s.ovn.org/v1
kind: UserDefinedNetwork
metadata:
  name: udn-c
  namespace: tenant-c
spec:
  topology: Layer3
  layer3:
    role: Primary
    subnets:
    - cidr: 10.200.0.0/16      # identical to tenant-a, intentionally
      hostSubnet: 24
```

Then the same Deployment/Service/tools trio as P1.3 with `app-c`, `nodePort: 30082`.

### P6.2 Verify

```bash
oc wait --for=condition=NetworkReady userdefinednetwork/udn-c -n tenant-c --timeout=120s

# 1. same subnet, different IPs -- the UDN must not collide with tenant-a
oc get pod -n tenant-a -l app=app-a -o json | jq -r '.items[] | .metadata.annotations["k8s.ovn.org/pod-networks"] | fromjson | .[] | select(.role=="primary") | .ip_address'
oc get pod -n tenant-c -l app=app-c -o json | jq -r '.items[] | .metadata.annotations["k8s.ovn.org/pod-networks"] | fromjson | .[] | select(.role=="primary") | .ip_address'

# 2. isolation still holds despite identical CIDRs
C_POD=$(oc get pod -n tenant-c -l app=app-c -o jsonpath='{.items[0].status.podIP}')
oc exec tools-a -n tenant-a -- curl -sS --max-time 5 "http://${C_POD}:8080"; echo "a->c exit=$?"

# 3. both bridges work at the same time (two NodePorts, two shards)
curl -sS -o /dev/null -w 'a=%{http_code} ' -H 'Host: app-a.tenant-a.apps.ocp.lf4k9.sandbox1266.opentlc.com' \
  "http://$(oc get svc router-tenant-a -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')/"
curl -sS -o /dev/null -w 'c=%{http_code}\n' -H 'Host: app-c.tenant-c.apps.ocp.lf4k9.sandbox1266.opentlc.com' \
  "http://$(oc get svc router-tenant-c -n openshift-ingress -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')/"
```

**Pass:** both tenants' pods report `10.200.x.x` (overlap is real, not silently re-sequenced);
`a->c exit=28`; both L7 endpoints return `200` **simultaneously**. The last one is the real test
— it proves the per-UDN SNAT keeps two identically-addressed tenants apart on the shared node
datapath.

**Watch for:** if tenant-c's pods come up with `10.201.x` or with a `NetworkReady=False`
condition citing overlap, `[M7]` does not hold on 5.0.1 and the multi-tenant address plan needs
per-tenant CIDRs. Capture the condition message either way.

---

## Teardown

```bash
oc delete ns tenant-a tenant-b tenant-c gw edge-a demo kuadrant-system --wait=false
oc delete ingresscontroller tenant-a tenant-b tenant-c -n openshift-ingress-operator
oc delete gc openshift-default eg istio
oc delete istio default
oc delete -n openshift-operators subscription servicemeshoperator3
helm uninstall eg -n envoy-gateway-system
```

Order matters: `IngressController` deletions first (they own the ELBs and cost money), then the
namespaces. `udn-*` CRs are namespace-scoped and go with their namespace; the UDN
`NetworkAttachmentDefinition`-derived OVN state is garbage-collected by OVN-K on CR deletion — if
a namespace hangs in `Terminating`, check `oc get userdefinednetwork -A` for a finalizer.

## Security constraint carried over from the false start

`research/scratch-analysis.md` `[S-risk 3]` found that the scratch's `00-cluster-prereqs.yaml`
grants `get,list,watch,create,patch,update` on `secrets` in a **ClusterRole** bound by a
**ClusterRoleBinding**. That is a cluster-takeover path from a tenant namespace. It also happens
to be attached to a community HAProxy image, which gives the "Red Hat supported components only"
rule a second, independent justification:

> **Constraint:** every component in this architecture must be Red Hat supported, and no
> component may hold cluster-scoped RBAC. Nothing in P1–P6 creates a `ClusterRole`,
> `ClusterRoleBinding`, or `IngressClass`. The only cluster-scoped objects are the platform-owned
> `GatewayClass`, the per-tenant `IngressController` (platform-owned by necessity), and the
> `ClusterUserDefinedNetwork` shape reserved for later — none of which touch Secrets.

`GatewayClass` and `IngressController` are platform-owned for the same reason the scratch's
per-tenant `IngressClass` was wrong: a tenant that can create a cluster-scoped routing class can
also claim another tenant's class name `[S-risk 4]`.

## Evidence checklist (what must exist for the phase to be "done")

| Probe | Minimum artifact |
|---|---|
| P1 | 5×5 nodePort matrix (incl. a node with no app pod); mirror vs standard EndpointSlice dump; `exit=28` cross-tenant |
| P2a | Gateway conditions + sidecar log + `clusters` count 0 + P1.8 endpoint comparison |
| P2b | `clusters` dump showing `10.0.x:30080`; 10/10 `200` with Host header; `404` control |
| P2c | `routerName=tenant-a`, `Admitted=True`, `200` from shard NLB, `404` from default router |
| P2d-i | `401` / `200` / `429` triple + non-empty `wasmplugin` list |
| P2d-ii | literal bootstrap xDS address + rejection error from the override attempt |
| P3 | two distinct NLB hostnames + external (off-cluster) `200`s + cross-host `404` |
| P4 | `root=200`, `v2=200`, `exit=28`, wrong-host `404` |
| P5 | `401`/`200`/`429` on the winner + isolation re-check still green |
| P6 | two `10.200.x` tenants live simultaneously, `exit=28`, both L7 `200` |
