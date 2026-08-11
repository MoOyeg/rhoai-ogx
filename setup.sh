#!/bin/bash
# Quick setup for the rhoai-ogx installer (Podman-based, no local Ansible needed).

set -e

echo "=== rhoai-ogx — Setup ==="
echo ""

# Podman check
if ! command -v podman &> /dev/null; then
    echo "Error: Podman is required"
    echo "  RHEL/Fedora:   sudo dnf install -y podman"
    echo "  Ubuntu/Debian: sudo apt install -y podman"
    exit 1
fi
echo "Podman found: $(podman --version)"

# Build the Ansible container image
echo ""
echo "Building Ansible container image..."
"$(dirname "$0")/ansible-runner.sh" build

# Kubeconfig hint
echo ""
if [ -n "$KUBECONFIG" ] && [ -f "$KUBECONFIG" ]; then
    echo "KUBECONFIG detected: $KUBECONFIG"
elif [ -f "$(dirname "$0")/kubeconfig" ]; then
    echo "kubeconfig found in repo root."
else
    echo "NOTE: No kubeconfig found yet. Before running anything against a cluster:"
    echo "  export KUBECONFIG=/path/to/kubeconfig    # or copy it to ./kubeconfig"
fi

cat <<'EOF'

=== Setup Complete ===

Next steps:
  ./ansible-runner.sh gpu-scan     # see the cluster's GPUs and the largest one
  ./ansible-runner.sh operators    # install RHOAI + NFD (+ GPU operator if GPUs exist)
  ./ansible-runner.sh features     # pick RHOAI "Develop" features + OGX
  ./ansible-runner.sh models       # auto-fit / choose a model, obtain it, serve it
  ./ansible-runner.sh install      # do all of the above in order
  ./ansible-runner.sh validate     # verify the install

Standalone demo (no RHOAI needed):
  ./ansible-runner.sh devspaces-mcp  # Kubernetes MCP server + Dev Spaces + Continue

EOF
