# Traefik Gateway API on OpenShift — own AWS LB, outside the service mesh

A working, live-validated replica of the RHOAI Gateway-API ingress pattern, but with
**Traefik** as the data plane (instead of the OpenShift Istio/Envoy controller or the
HAProxy router) and its **own dedicated internet-facing AWS ELB**. The routed app is a
plain Deployment with **no service-mesh sidecar**.

```
   internet ──▶ AWS ELB (:80, internet-facing)      ← dedicated LB, separate from the router
                     │                                 (Service type=LoadBalancer -> 03-...)
                     ▼
             Traefik pod :8000  (GatewayClass controller: traefik.io/gateway-controller)
                     │  reconciles Gateway + HTTPRoute (Gateway API v1)
        ┌────────────┼─────────────┐
        ▼            ▼             ▼
   /foo -> whoami-foo   /bar -> whoami-bar   / -> whoami-foo   (plain pods, NO sidecar)
```

## Why this satisfies "not in the mesh"

North–south Gateway API routing points at ordinary ClusterIP Services. The backend
never needs a sidecar or namespace injection — verified: every pod has exactly one
container and neither namespace carries `istio-injection` / `istio.io/rev`. The only
"proxy" is Traefik itself, which is a standalone Deployment, not a meshed workload.
It coexists with RHOAI's Istio gateway because each GatewayClass names a different
`controllerName`, and each controller only reconciles its own class.

## Files (apply in order)

| File | What |
|---|---|
| `00-namespaces.yaml` | `traefik` + `demo-app` (no injection labels) |
| `01-traefik-rbac.yaml` | SA + ClusterRole/Binding for the Gateway API controller |
| `02-traefik-deployment.yaml` | Traefik v3, `--providers.kubernetesGateway`, restricted-v2 safe |
| `03-traefik-lb-service.yaml` | **the dedicated AWS ELB** (Service type=LoadBalancer) |
| `04-gatewayclass.yaml` | new GatewayClass `traefik` (controller `traefik.io/gateway-controller`) |
| `05-gateway.yaml` | Gateway with an HTTP listener on :8000 (LB maps :80→:8000) |
| `10-whoami-apps.yaml` | two `traefik/whoami` backends on :8080 (non-root) |
| `11-httproute.yaml` | one HTTPRoute, multiple paths (`/foo`, `/bar`, `/`) |

## Deploy

```bash
export KUBECONFIG=/path/to/cluster1/kubeconfig
export AWS_PROFILE=default AWS_DEFAULT_REGION=us-east-2   # only used to VERIFY the ELB
./apply.sh          # or: oc apply -f 00-... through 11-... in order
```

## Verify (live-validated results)

```bash
LBDNS=$(oc get svc traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

oc get gatewayclass traefik                     # Accepted=True (reason Handled)
oc get gateway traefik -n traefik               # PROGRAMMED=True
oc get httproute demo -n demo-app               # Accepted=True, ResolvedRefs=True

# the AWS LB really exists (default profile):
aws elb describe-load-balancers \
  --query "LoadBalancerDescriptions[?DNSName=='$LBDNS'].{Name:LoadBalancerName,Scheme:Scheme}"
# -> internet-facing classic ELB

curl http://$LBDNS/foo    # -> "Name: FOO backend"  (whoami-foo)
curl http://$LBDNS/bar    # -> "Name: BAR backend"  (whoami-bar)
curl http://$LBDNS/       # -> "Name: FOO backend"  (catch-all)
```

Observed: ELB became healthy ~70s after creation; all four paths (`/foo`, `/bar`, `/`,
`/foo/subpath`) routed correctly.

## Exposure variants (LB vs NodePort vs HostNetwork)

Only the exposure Service changes — the GatewayClass/Gateway/HTTPRoute/app are identical.

| Strategy | File | How it listens | External reach on this AWS cluster |
|---|---|---|---|
| **LoadBalancer** | `03-traefik-lb-service.yaml` | AWS ELB → Traefik | ✅ internet-facing (billable ELB) |
| **NodePort** | `03b-traefik-nodeport-service.yaml` | kube-proxy high port on every node (`:30080`) | ⚠️ in-cluster / VPC only — workers have **no public IP** |
| **HostNetwork** | (see below) | pod binds node `:80/:443` **directly** — exactly the HAProxy router's on-prem model | ⚠️ only via nodes reachable on `:80/:443` |

The OpenShift HAProxy router on *this* cluster actually uses `endpointPublishingStrategy: LoadBalancerService` (its own ELB) — the "router binds the node" behaviour is the **HostNetwork** (or NodePortService) strategy used on bare-metal/on-prem. NodePort was validated in-cluster here: `curl <nodeIP>:30080/foo → FOO`, `/bar → BAR`.

HostNetwork variant (closest to the router) — patch `02-traefik-deployment.yaml`:
```yaml
spec:
  template:
    spec:
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      containers:
        - name: traefik
          args: [ --entryPoints.web.address=:80, ... ]   # bind node :80 directly
          securityContext:
            capabilities: { add: [NET_BIND_SERVICE] }     # needed for :80/:443
```
plus grant the SA the `hostnetwork-v2` SCC:
`oc adm policy add-scc-to-user hostnetwork-v2 -z traefik -n traefik`. Then reach it at
`http://<nodeIP>/foo` with no Service in front — that's the router's model exactly.

## Variations

- **NLB instead of classic ELB:** add to `03-...` annotations
  `service.beta.kubernetes.io/aws-load-balancer-type: "nlb"`.
- **Internal (no public IP):** add `service.beta.kubernetes.io/aws-load-balancer-internal: "true"`.
- **HTTPS:** add a `websecure` entryPoint (`:8443`) to `02-...`, a Gateway HTTPS
  listener with a `certificateRefs` Secret, and a `443→8443` port on `03-...`.
- **RHOAI-style edge auth:** front the Gateway with oauth2-proxy via a Traefik
  `Middleware`/`ForwardAuth` (Traefik's equivalent of the ext_authz EnvoyFilter).

## Teardown (removes the billable ELB)

```bash
./teardown.sh       # or: oc delete -f 11-... down to 00-...; then confirm the ELB is gone
```
