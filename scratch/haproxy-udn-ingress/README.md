# L7 ingress to a primary-UDN namespace with an in-tenant HAProxy Ingress Controller

This package deploys a basic, working example of HTTP host routing from outside the cluster to an
application running on a **primary User-Defined Network (UDN)** in OpenShift.

OpenShift's default router (Routes) and the OpenShift Gateway API implementation cannot reach pods on a
primary UDN. This solution runs the proxy **inside the tenant namespace**, so the proxy is on the same
UDN as the application:

```
 client ──► LoadBalancer Service ──► HAProxy Ingress pods ──► demo-app pods
            (ETP=Local)               (in the namespace, on    (UDN IPs, picked from the
                                       the primary UDN)          shadow EndpointSlices)
```

## What gets deployed

All objects go into your existing namespace, except the cluster-scoped ones marked with *.

| File | Objects | Purpose |
|------|---------|---------|
| `00-cluster-prereqs.yaml` | ServiceAccount, RoleBinding to SCC `nonroot-v2`, ClusterRole*, ClusterRoleBinding*, IngressClass* `haproxy-<namespace>` | Permissions for the HAProxy controller and a per-namespace IngressClass |
| `10-endpointslice-sync.yaml` | `udn-endpointslice-sync` Deployment + ConfigMap + namespaced Role | Copies the pods' **UDN IPs** into standard EndpointSlices of a "shadow" Service (see below) |
| `20-haproxy-controller.yaml` | `haproxy-ingress` Deployment (2 replicas), Service, ConfigMap | HAProxy Kubernetes Ingress Controller 3.4.1, watching only this namespace |
| `30-demo-app.yaml` | `demo-app` Deployment (2 replicas), Service | A small echo application that returns the pod name, pod IP and `X-Forwarded-For` |
| `40-shadow-service-ingress.yaml` | `demo-app-pods` Service (no selector), Ingress `demo-app` | Routes host `APP_HOST` to the application pods |

**Why the sync controller and "shadow" Service?** On a primary UDN, a Service's standard EndpointSlices
list the pods' *default-network* IPs, which a proxy inside the UDN cannot reach. OVN-Kubernetes also
keeps "mirrored" EndpointSlices that hold the pods' *UDN* IPs, but ingress controllers don't read those.
`udn-endpointslice-sync` copies the mirrored slices into standard EndpointSlices of the selector-less
Service `demo-app-pods` (opted in with the annotation `udn-sync.ocp-udn-test.io/source-service: demo-app`).
The Ingress points at `demo-app-pods`, so HAProxy load-balances straight across the pods' UDN IPs and
follows scale-up, scale-down and rollouts automatically.

## Prerequisites

- OpenShift 4.18 or later with OVN-Kubernetes. Tested on 4.21.
- An existing namespace attached to a **primary** UDN (`UserDefinedNetwork` or `ClusterUserDefinedNetwork`).
- `cluster-admin` for the install (ClusterRole, IngressClass and the SCC RoleBinding are cluster-level).
- `oc`, `openssl` and `python3` on the machine that runs the scripts.
- A way to provide `type: LoadBalancer` Services (MetalLB on bare metal/vSphere, or the cloud provider's
  load balancer). Without one, set `SERVICE_TYPE=NodePort` (or `ClusterIP` for an in-cluster test only).
- Image access: `docker.io/haproxytech/kubernetes-ingress:3.4.1` and
  `registry.access.redhat.com/ubi9/python-311:latest`. Mirror both for disconnected clusters and update
  `config.env`.

## Install

1. Edit `config.env`: at minimum `NAMESPACE` and `APP_HOST`.
2. Optional: add load balancer annotations to the `haproxy-ingress` Service in
   `manifests/20-haproxy-controller.yaml` (examples for AWS NLB and MetalLB are in the comments there),
   and uncomment `loadBalancerSourceRanges` if you want to restrict client source IPs.
3. Run:

   ```bash
   ./install.sh --render   # optional: renders into ./rendered/ for review, applies nothing
   ./install.sh            # renders and applies, then waits for the 3 deployments
   ```

   `install.sh` also creates a self-signed default TLS certificate secret (`haproxy-ingress-default-cert`)
   that HAProxy needs to start its HTTPS listener. The demo itself uses plain HTTP.

## Verify

```bash
./verify.sh               # via the LoadBalancer address, from this machine
./verify.sh --in-cluster  # from a temporary pod inside the namespace, via the ClusterIP
```

The script shows:

1. The demo pods' UDN IPs.
2. The standard EndpointSlice of `demo-app` (default-network IPs) next to the shadow EndpointSlice of
   `demo-app-pods` (UDN IPs). The shadow IPs must match step 1.
3. HAProxy pods running.
4. 20 requests with `Host: APP_HOST`, spread across both pods; a request with an unknown host returns **404**.

Expected result (in-cluster example):

```
== 2. EndpointSlices
   standard slice of demo-app (default-network IPs, NOT reachable from the UDN):
      10.128.0.31
      10.129.0.41
   shadow slice of demo-app-pods (written by udn-endpointslice-sync, should match the UDN IPs above):
      10.200.0.6
      10.200.0.8
== 4. Requests from a temporary pod inside my-udn-namespace (on the UDN) to the HAProxy ClusterIP
   20 requests with Host: demo.example.com
      demo-app-84548cd767-fzrb5: 10 requests
      demo-app-84548cd767-ksr48: 10 requests
   unknown host (expect 404): 404
```

Through a LoadBalancer, `X-Forwarded-For` shows the **real external client IP**, because the Service uses
`externalTrafficPolicy: Local`.

Manual test from a client:

```bash
LB=$(oc -n <namespace> get svc haproxy-ingress -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}')
curl -H "Host: demo.example.com" http://$LB/
```

## Using it for your own application

1. Keep the application's normal Service (with a selector and **named** ports).
2. Create a shadow Service with no selector, the annotation
   `udn-sync.ocp-udn-test.io/source-service: <your-service>`, and the **same port names**.
3. Create an Ingress with `ingressClassName: haproxy-<namespace>` that points at the shadow Service.

> **Always set `ingressClassName`.** Without it, OpenShift's ingress-to-route controller turns the Ingress
> into an OpenShift Route, and the default router can't reach primary-UDN pods.

TLS termination, redirects, re-encryption, passthrough, header routing, weighted canaries and cookie
affinity were also tested with this setup. Ask us for the extended examples.

## Known behaviour and recommendations

- **Create the HAProxy Service as `LoadBalancer` from the start.** Changing an existing ClusterIP Service to
  LoadBalancer with `externalTrafficPolicy: Local` was once seen to leave the LB health-check node port
  unserved, so traffic was dropped on nodes without HAProxy. Workaround: switch
  `externalTrafficPolicy` to `Cluster` and back to `Local` once.
- **Proxy pod restarts:** with `externalTrafficPolicy: Local`, when a HAProxy pod is deleted, a small share
  of new connections (around 1–2 % in tests) can be refused until the external load balancer's health check
  marks that node down. With 2 failed checks at a 10 s interval, that took about 20 s. To reduce this, use
  shorter LB health-check intervals, add a PodDisruptionBudget, or run more replicas.
- **NetworkPolicy:** if the namespace has a default-deny policy, allow ingress to the `haproxy-ingress` pods
  (ports 8080/8443) from the load balancer or node sources, and from `haproxy-ingress` to the application
  pods.
- The sync controller runs as one replica. If it is down, HAProxy keeps the last known endpoints; changes
  are picked up again when it restarts (it does a full resync every 60 s).
- **Support:** the HAProxy Kubernetes Ingress Controller (community edition) is not a Red Hat product.
  Commercial support is available from HAProxy Technologies. `udn-endpointslice-sync` is a sample
  controller provided as-is.

## Uninstall

```bash
./uninstall.sh
```

Removes everything created by `install.sh`. The namespace and the UDN are not touched.
