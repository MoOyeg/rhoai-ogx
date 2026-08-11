#!/usr/bin/env bash
# Apply the Traefik Gateway API stack in order. Requires KUBECONFIG set.
set -euo pipefail
cd "$(dirname "$0")"
for f in 00-namespaces 01-traefik-rbac 02-traefik-deployment 03-traefik-lb-service \
         04-gatewayclass 05-gateway 10-whoami-apps 11-httproute; do
  echo ">>> oc apply -f ${f}.yaml"
  oc apply -f "${f}.yaml"
done
echo ">>> waiting for Traefik + the AWS LB"
oc rollout status deploy/traefik -n traefik --timeout=180s
echo -n ">>> LB DNS: "
until oc get svc traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null | grep -q .; do sleep 5; done
oc get svc traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{"\n"}'
