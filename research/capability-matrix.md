# Capability Matrix — L7 ingress into primary UDNs (OCP 5.0.1, AWS, OVN-K)

Cluster facts in this matrix were read live from `api.ocp.lf4k9.sandbox1266.opentlc.com:6443`
(read-only, `oc 4.22.15`, server `5.0.1`, Kubernetes `v1.36.5`, 5 nodes, `us-east-2`).
Every other claim cites a URL through the `[S…]` reference list at the bottom.

Status legend: **GA** = generally available and Red Hat supported · **TP** = Technology
Preview · **DevPreview** = feature-gated, off by default · **Upstream** = available but not
Red Hat supported · **Absent** = not present on this cluster · **Unsupported** = explicitly
documented as not working.

## Matrix

| # | Capability | Status | Source | Implication for this architecture |
|---|---|---|---|---|
| 1 | `UserDefinedNetwork` `k8s.ovn.org/v1`, namespaced, `topology: Layer3`, `layer3.role: Primary`, `subnets[].cidr` + `hostSubnet` | GA | [S1], [S14] | The baseline isolation primitive for P1/P6. Verified on-cluster: `oc explain userdefinednetwork.spec` exposes exactly `topology`, `layer3.subnets[].{cidr,hostSubnet}`, `role`. |
| 2 | `ClusterUserDefinedNetwork` `k8s.ovn.org/v1`, cluster-scoped, `namespaceSelector` | GA | [S1], [S12] | Lets one CRD own a multi-namespace tenant. Not needed for these probes (one namespace per tenant) but is the production shape. |
| 3 | Services on primary UDNs — ClusterIP auto-allocated and **isolated per network** | GA | [S1] ("When the service is created inside the blue namespace, the clusterIPs get automatically isolated from pods in other networks") | In-UDN `ClusterIP` reachability is a P1 pass criterion. ClusterIPs from `172.30.0.0/16` are only routable inside their own UDN. |
| 4 | **NodePort, LoadBalancer IP and ExternalIP are reachable across UDN boundaries** | GA | [S1] ("nodeports, loadbalancerIPs and externalIPs can be reached across UDNs") | This single sentence is the entire basis of the P2b/P2c/P3 bridge designs. It is also why node-level ingress (router shards) is the only *supported* L7 path today. |
| 5 | EndpointSlices mirror controller — duplicated slices labelled `k8s.ovn.org/service-name`, annotated `k8s.ovn.org/endpointslice-network`, `managed-by: endpointslice-mirror-controller.k8s.ovn.org` | GA | [S1] | P1 asserts the mirror slice exists and carries the `10.200.x` IP. Consumers must select on `k8s.ovn.org/service-name`, **not** `kubernetes.io/service-name`. |
| 6 | Default EndpointSlices for UDN pods keep the **default-network** pod IP (`10.128.0.0/14`) | GA | [S1] ("Pods that use a UDN as their primary network will still have the cluster default network IP in their status… the EndpointSlices providing the IPs of the cluster default network") | Root cause of the P2a failure: every Envoy/Istio data plane reads standard EndpointSlices, so it dials an address the UDN pod does not own. This is not a bug to route around at the kubelet level — it is the documented contract. |
| 7 | Overlapping PodIPs across two UDNs (per-UDN masquerade-IP SNAT avoids host conntrack collisions) | GA | [S1] ("Two networks can have the same subnet since they are completely isolated") | P6 can reuse `10.200.0.0/16` for `tenant-c` without touching `tenant-a`. |
| 8 | `udn-allowed-default-services` — allowlist of default-network Services a UDN pod may reach; this cluster = `default/kubernetes,openshift-dns/dns-default` | GA | [S13] (live `ovnkube.conf`), [S1] | Only the API server and cluster DNS are reachable from a UDN pod. **`istiod` and the Envoy Gateway xDS Service are not** — this is the hard failure point for P2a and P2d-ii, ahead of any endpoint problem. |
| 9 | `ClusterNetworkConnect` (CNC) — connect UDN ↔ UDN | **DevPreview / Absent** | [S2], [S13] | Feature gate `NetworkConnect` is **disabled** and no `clusternetworkconnect` CRD exists (`oc api-resources` shows only `podnetworkconnectivitychecks`). Not usable. |
| 10 | CNC `spec.networkSelectors` selects **only** CUDNs (by label) and primary UDNs (by namespace label) | GA where enabled | [S2] (User Facing API / Key Fields) | Even if the gate were enabled, CNC **cannot select the default network**, so it cannot be the bridge between an ingress data plane and a tenant. No configuration of CNC solves this problem. |
| 11 | Gateway API CRDs managed by the Ingress Operator, bundle **v1.5.1** | GA | [S5] (release notes), [S4], live: `oc get crd gateways… -o jsonpath='{…bundle-version}'` → `v1.5.1` | `Gateway`/`HTTPRoute` at `v1` are present with zero `GatewayClass` — P2a only needs a class, not new CRDs. |
| 12 | Gateway API on **user-defined networks** | **Unsupported** | [S4] ("Important: Gateway API does not support user-defined networks (UDN)"), [S15] (OKD mirror of the same statement) | The documented position from 4.19 through 5.0. P2a exists to measure *how* it fails, not whether it works. |
| 13 | `GatewayClass openshift-default`, `controllerName: openshift.io/gateway-controller/v1`; creating it makes the Ingress Operator install a lightweight OSSM-based Istio control plane (`istiod-openshift-gateway`) into `openshift-ingress` | GA | [S4] (§3.2.1), [S9] | Zero-OLM route to a Gateway API data plane. `controllerName` must be exactly this string or the Ingress Operator ignores the class and all attached routes. |
| 14 | OCP Gateway API data plane = **OSSM 3.4 / Istio 1.30** | GA | [S5] | Confirms the data plane is Envoy-from-Istio, so it inherits Istio's standard-EndpointSlice behaviour (row 6). |
| 15 | `servicemeshoperator3` in `redhat-operators`: `stable` → **3.5.1** (`candidates` → `3.0.0-tp.2`; also `stable-3.0…3.5`) | GA | [S10] (live packagemanifest), [S8] | **Correction to brief:** the default `stable` channel is GA 3.5.1, not a TP. Use `channel: stable`; the `candidates` channel is the only TP one. |
| 16 | `Istio` CR via Sail Operator (`sailoperator.io`) manages the control plane; the Sail Operator does **not** deploy Gateways | GA | [S8] | P2a needs `Istio` + a `Gateway`; a `VirtualService`/`IstioOperator` approach is explicitly out (row: `spec.components`/`spec.values.gateways` "will not work"). |
| 17 | `rhcl-operator` (Red Hat Connectivity Link) **1.5.0**, single channel `stable-1.5`, install mode **AllNamespaces only** | GA | [S11] (live packagemanifest) | P2d/P5 install: one `Subscription` in `kuadrant-system`. `OwnNamespace`/`SingleNamespace` install modes are *unsupported* by the CSV. |
| 18 | Kuadrant/RHCL Gateway API providers = **Istio and Envoy Gateway only** | GA | [S6], [S7] | No third supported provider. Any design must terminate on Istio or Envoy Gateway. |
| 19 | Kuadrant ↔ OSSM/OCP wiring requires `ISTIO_GATEWAY_CONTROLLER_NAMES=openshift.io/gateway-controller/v1` on the operator deployment, else WasmPlugins are never created | GA | [S6] | Silent-failure trap: policies apply "successfully" and enforce nothing. P2d-i / P5 must set this before asserting 401/429. |
| 20 | Envoy Gateway in `redhat-operators` | **Absent** | [S10] (live: `packagemanifests "envoy-gateway" not found`) | EG is upstream-only. Any RHCL-on-EG design is **Red Hat unsupported** even though Kuadrant supports it upstream. Materially changes the risk answer for P2d. |
| 21 | `EnvoyProxy.spec.routingType: Service \| Endpoint` (default `Endpoint`) — `Service` makes Envoy dial the Service **ClusterIP** instead of endpoint addresses; overridable per-route via a policy `routingType` | **Upstream** | [S16] | The only documented knob that could make an EG data plane honour UDN ClusterIP isolation (P2d-ii). It fixes the *backend* dial, but not the *xDS* dial. |
| 22 | Envoy Gateway bootstrap / xDS server address is **not configurable**; setting it makes the `EnvoyProxy` resource be rejected | **Upstream** | [S16] | Kills the naive "point Envoy at a NodePort xDS" workaround. P2d-ii must treat xDS reachability as the blocking question. |
| 23 | Kuadrant on Envoy Gateway requires `extensionApis.enableEnvoyPatchPolicy: true` in the `envoy-gateway-config` ConfigMap | GA (Kuadrant) | [S6] | Mandatory install step for P2d-i or no policy ever reaches Envoy. |
| 24 | `IngressController` router sharding via `spec.routeSelector` + `spec.namespaceSelector` | GA | [S17] | P2c/P3/P4: one router shard per tenant is the supported, HAProxy-based L7 path into a UDN (row 4 makes it work). |
| 25 | AWS NLB per shard via `spec.endpointPublishingStrategy.loadBalancer.providerParameters.aws.type: NLB` | GA | [S17], live: `router-default` is a classic ELB (`…elb.amazonaws.com`) | P3 gets one NLB DNS name per tenant. On AWS the address is a **hostname**, not an IP — P3 must be written as "per-tenant LB hostname", not "per-tenant LB IP". |
| 26 | `metallb-operator` 5.0.0 available in `redhat-operators` | GA | [S10] | Irrelevant on AWS (native LB). Do **not** add it; it would only be needed on bare metal. |
| 27 | Service CIDR `172.30.0.0/16`; cluster network `10.128.0.0/14` hostPrefix `23`; `udn-allowed-default-services="default/kubernetes,openshift-dns/dns-default"` | GA | [S13] (live `ovnkube.conf`) | Tenant UDN CIDRs must stay clear of `10.128.0.0/14`; `10.200.0.0/16` and `10.201.0.0/16` do. Every ClusterIP a probe touches is `172.30.x.x`. |
| 28 | Gateway `spec.addresses` is rejected on OCP ("the gateway enters an error state") | GA | [S4] (§3.4.1) | Probes must read `status.addresses` only. Do not pin LB IPs. |

## What the matrix says about the arc of the probe ladder

Three facts compose into the core constraint:

1. Row 4 — node-level entry points (NodePort/LB/ExternalIP) **do** cross the UDN boundary.
2. Rows 5/6 — pod-endpoint-level entry points do **not**, because every off-the-shelf L7
   data plane reads the default EndpointSlice.
3. Row 8 — a pod *inside* a UDN can reach almost nothing on the default network, which
   breaks control-plane (xDS) connectivity before it breaks backend connectivity.

So the only path that avoids both rows 6 and 8 is: **keep the L7 data plane on the default
network and give it a node-level address per tenant** (P2b/P2c/P3). Everything that moves the
data plane into the UDN (P2a, P2d-ii) fails at row 8 first.

## Sources

| Ref | URL |
|---|---|
| S1 | https://ovn-kubernetes.io/master/features/user-defined-networks/user-defined-networks/ |
| S2 | https://ovn-kubernetes.io/master/features/user-defined-networks/cluster-network-connect/ |
| S3 | https://ovn-kubernetes.io/master/okeps/okep-5193-user-defined-networks/ |
| S4 | https://docs.redhat.com/en/documentation/openshift_container_platform/5.0/html/ingress_and_load_balancing/configuring-gateway-api |
| S5 | https://docs.redhat.com/en/documentation/openshift_container_platform/5.0/html/release_notes/ocp-5-0-release-notes |
| S6 | https://docs.kuadrant.io/dev/install-olm/ |
| S7 | https://docs.kuadrant.io/1.5.x/architecture/docs/design/architectural-overview-v1/ |
| S8 | https://github.com/openshift-service-mesh/sail-operator/blob/main/docs/common/create-and-configure-gateways.adoc |
| S9 | https://developers.redhat.com/articles/2025/12/09/integrate-openshift-gateway-api-openshift-service-mesh |
| S10 | live cluster: `oc get packagemanifest <name> -o json` (catalog `redhat-operators`) |
| S11 | live cluster: `oc get packagemanifest rhcl-operator -o json` → `stable-1.5` / `rhcl-operator.v1.5.0`, `installModes: [AllNamespaces]` |
| S12 | live cluster: `oc api-resources --api-group=k8s.ovn.org` |
| S13 | live cluster: `oc get cm ovnkube-config -n openshift-ovn-kubernetes -o yaml` |
| S14 | live cluster: `oc explain userdefinednetwork.spec --recursive` |
| S15 | https://docs.okd.io/latest/networking/ingress_load_balancing/configuring_gateway_api/understand-gateway-api.html |
| S16 | https://gateway.envoyproxy.io/docs/api/extension_types/ (`EnvoyProxySpec.routingType`; bootstrap/xDS rejection note) |
| S17 | https://docs.redhat.com/en/documentation/openshift_container_platform/5.0/html/networking/ingress-and-load-balancing (IngressController `routeSelector`, `endpointPublishingStrategy`) |
| S18 | https://gateway-api.sigs.k8s.io/docs/implementations/list/ (Kuadrant: "works with both Istio and Envoy Gateway") |
| S19 | live cluster: `oc get featuregate cluster -o json` → `NetworkConnect` in `disabled[]` |

Notes on sourcing method: `docs.redhat.com` returns HTTP 403 from this network, so S4/S5/S17
were read through search-engine result text; S15 is the OKD mirror of the same OCP page and
carries the identical UDN sentence, which is why it is cited alongside S4.

## Addendum (2026-12-03, post-review findings)

- **RHCL 1.5.0 is built from `kuadrant-operator` v1.6.0** [S20]. This resolves the open
  compatibility question for P2d: the Envoy Gateway provider machinery inside RHCL 1.5 is at
  1.6 maturity (upstream EG support is ingress-only; egress is Istio-only).
- The RHCL 1.5 install documentation presents install paths **with and without OpenShift
  Service Mesh**; the without-SM path does not require the Service Mesh operator
  (user-observed on the install page; disconnected-install variant confirms the OpenShift
  `istio` controller can be the provider without OSSM). The Kuadrant CR blocks `Ready` until
  a Gateway API provider exists — its own error text names *"(istio / envoy gateway)"* [S21].
- RHCL 1.5 field-tested gotchas to pre-empt in P2d [S20]:
  - Authorino TLS service-ca annotation is stripped when the Authorino operator adopts the
    Service (CONNLINK-1976) — re-annotate after Authorino is running.
  - `kuadrant-operator` CSV memory limit (500Mi) runs close to OOM under Wasm reconcile load
    (CONNLINK-1878) — raise via Subscription `spec.config.resources`.
  - `Kuadrant` is a singleton; a second CR is silently ignored (CONNLINK-1713/1886).
  - On OpenShift 5 only the `stable-1.5` channel is published.
- Pattern install findings (Phase 1, this cluster): the patterns-operator (go-git) **cannot
  clone SHA-256 object-format repositories** ("pkt-line 3: no space after hash"). The pattern
  repo was recreated in sha1 format (history preserved via fast-export/import; original
  archived as `butler54/multitenant-ingress-sha256-archive`). Constraint for this project:
  the deploy repo must remain sha1.

| Ref | Source |
| --- | --- |
| S20 | https://rh-aiservices-bu.github.io/rhoai-maas-guide/modules/main/14-rhcl-15.html (RHCL 1.5.0 field notes; states RHCL 1.5.0 is built from kuadrant-operator v1.6.0) |
| S21 | https://rh-aiservices-bu.github.io/rhoai-maas-guide/modules/main/02-platform-config.html (Kuadrant MissingDependency error text; OpenShift built-in GatewayClass flow) |
