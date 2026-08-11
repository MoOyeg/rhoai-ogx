#!/usr/bin/env bash
# Tear down the stack. Deleting the LoadBalancer Service removes the AWS ELB.
set -uo pipefail
cd "$(dirname "$0")"
LBDNS=$(oc get svc traefik -n traefik -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
for f in 11-httproute 10-whoami-apps 05-gateway 04-gatewayclass 03-traefik-lb-service \
         02-traefik-deployment 01-traefik-rbac 00-namespaces; do
  echo ">>> oc delete -f ${f}.yaml"
  oc delete -f "${f}.yaml" --ignore-not-found
done
if [ -n "${LBDNS:-}" ]; then
  echo ">>> confirm the ELB is gone in AWS (default profile):"
  echo "    aws elb describe-load-balancers --query \"LoadBalancerDescriptions[?DNSName=='$LBDNS']\" --output text"
fi
