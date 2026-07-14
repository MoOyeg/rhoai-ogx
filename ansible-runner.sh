#!/bin/bash
# Run the rhoai-ogx Ansible playbooks inside a Podman container.
# No local Ansible install required — everything runs in the built image and
# talks to your OpenShift cluster over the mounted KUBECONFIG.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="localhost/rhoai-ogx-ansible:latest"

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
print_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
print_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# --- podman present? --------------------------------------------------------
if ! command -v podman &> /dev/null; then
    print_error "Podman is required but not installed"
    echo "Install podman:"
    echo "  RHEL/Fedora:   sudo dnf install -y podman"
    echo "  Ubuntu/Debian: sudo apt install -y podman"
    exit 1
fi

# --- resolve KUBECONFIG ------------------------------------------------------
# Precedence: existing $KUBECONFIG env  ->  ./kubeconfig in the repo root.
resolve_kubeconfig() {
    if [ -n "$KUBECONFIG" ] && [ -f "$KUBECONFIG" ]; then
        return 0
    fi
    if [ -f "$SCRIPT_DIR/kubeconfig" ]; then
        export KUBECONFIG="$SCRIPT_DIR/kubeconfig"
        return 0
    fi
    return 1
}

# --- build image ------------------------------------------------------------
build_image() {
    if podman image exists "$IMAGE_NAME"; then
        print_info "Ansible container image already exists ($IMAGE_NAME)"
        return 0
    fi
    print_info "Building Ansible container image..."
    cd "$SCRIPT_DIR"
    if [ ! -f "Containerfile" ]; then
        print_error "Containerfile not found in $SCRIPT_DIR"; exit 1
    fi
    local ocp_version
    ocp_version=$(grep -E '^\s*openshift_version:' "$SCRIPT_DIR/inventory/group_vars/all.yml" 2>/dev/null \
        | head -1 | sed 's/.*"\(.*\)".*/\1/' || echo "4.19")
    [ -z "$ocp_version" ] && ocp_version="4.19"
    print_info "Building with oc client version: $ocp_version"
    podman build --build-arg OPENSHIFT_VERSION="$ocp_version" -t "$IMAGE_NAME" -f Containerfile .
    print_info "Image built successfully"
}

# --- run a playbook in the container ----------------------------------------
run_ansible() {
    local playbook="$1"; shift
    local extra_args="$@"

    if [ ! -f "$SCRIPT_DIR/$playbook" ]; then
        print_error "Playbook not found: $playbook"; exit 1
    fi

    if ! resolve_kubeconfig; then
        print_error "No kubeconfig found."
        echo "Provide one of:"
        echo "  export KUBECONFIG=/path/to/kubeconfig   (recommended)"
        echo "  or copy it to $SCRIPT_DIR/kubeconfig"
        exit 1
    fi
    print_info "Using KUBECONFIG=$KUBECONFIG"
    print_info "Running playbook: $playbook"

    local volumes=(
        "-v" "$SCRIPT_DIR:/workspace:Z"
        # Mount the kubeconfig read-write at a fixed in-container path (some oc
        # flows write cache/token refreshes back to it).
        "-v" "$KUBECONFIG:/workspace/.kubeconfig:Z"
    )
    local env_vars=(
        "-e" "KUBECONFIG=/workspace/.kubeconfig"
    )

    # Use an interactive TTY only when we actually have one (real terminal).
    # In CI / automation (no TTY), -t mangles output — fall back to -i so the
    # playbook still streams cleanly. Interactive prompts need a real terminal.
    local tty_flags="-i"
    if [ -t 0 ] && [ -t 1 ]; then
        tty_flags="-it"
    fi

    podman run --rm $tty_flags \
        "${volumes[@]}" \
        "${env_vars[@]}" \
        --network host \
        "$IMAGE_NAME" \
        -i /workspace/inventory/hosts \
        "$playbook" \
        $extra_args
}

# --- dispatch helper: strip a flag, switch playbook on --destroy ------------
dispatch() {
    local default_pb="$1"; local destroy_pb="$2"; shift 2
    local playbook="$default_pb"; local filtered=()
    for arg in "$@"; do
        if [ "$arg" = "--destroy" ] && [ -n "$destroy_pb" ]; then
            playbook="$destroy_pb"
        else
            filtered+=("$arg")
        fi
    done
    run_ansible "$playbook" "${filtered[@]}"
}

usage() {
    cat << EOF
Usage: $0 <command> [ansible-options]

rhoai-ogx installs Red Hat OpenShift AI (RHOAI) 3.5 + OGX on an EXISTING
OpenShift cluster using Ansible in a Podman container.

Commands:
    build           Build the Ansible container image
    install         Full install: operators -> features -> models (site.yml)
    operators       Install RHOAI + NFD + (if GPUs) the NVIDIA GPU operator
    features        Choose & enable RHOAI "Develop" features (DataScienceCluster) + OGX
    gpu-scan        Scan the cluster for GPUs and report the largest one
    models          Auto-fit / choose a model, obtain it, and serve it (KServe + vLLM)
    ogx             Serve a model and deploy an externally-available OGX / Llama Stack
                    server (LlamaStackDistribution + Route). Needs the RHOAI
                    operator present (run 'operators'/'features' or 'install' first).
    ai-playground-example
                    Find an available GPU, enable model serving, auto-select a model
                    that fits the GPU, serve it + deploy OGX, and enable the Gen AI
                    Playground so the model is usable in the dashboard playground.
    mcp-examples    Deploy example MCP servers + enable the OpenShift AI MCP catalog
                    (mcpCatalog) and register them as OGX/Llama Stack toolgroups.
    validate        Pre-flight + post-install verification summary
    destroy         Remove serving, DataScienceCluster, OGX (use with --destroy to confirm)
    run <playbook>  Run an arbitrary playbook in the repo
    shell           Open a shell in the Ansible container

Options are passed straight through to ansible-playbook, e.g.:
    -e key=value        Set a variable (also bypasses the matching interactive prompt)
    --syntax-check      Parse-only
    -v / -vvv           Verbose

Kubeconfig:
    export KUBECONFIG=/path/to/kubeconfig     (or copy it to ./kubeconfig)

Examples:
    $0 build
    $0 gpu-scan
    $0 operators
    $0 features
    $0 features -e 'rhoai_enabled_features=dashboard,workbenches,model_serving,ogx'
    $0 models
    $0 models -e 'selected_models=RedHatAI/Meta-Llama-3.1-8B-Instruct-FP8-dynamic' -e model_storage=modelcar
    $0 install
    $0 validate
    $0 destroy --destroy
EOF
}

case "${1:-}" in
    build)      build_image ;;
    install)    build_image; shift; run_ansible "site.yml" "$@" ;;
    operators)  build_image; shift; dispatch "operators.yml" "destroy.yml" "$@" ;;
    features)   build_image; shift; run_ansible "features.yml" "$@" ;;
    gpu-scan)   build_image; shift; run_ansible "gpu-scan.yml" "$@" ;;
    models)     build_image; shift; dispatch "models.yml" "destroy.yml" "$@" ;;
    ogx)        build_image; shift; run_ansible "models.yml" -e ogx_deploy_distribution=true "$@" ;;
    ai-playground-example)
                build_image; shift; run_ansible "ai-playground.yml" "$@" ;;
    mcp-examples)
                build_image; shift; run_ansible "mcp-examples.yml" "$@" ;;
    validate)   build_image; shift; run_ansible "validate.yml" "$@" ;;
    destroy)
        build_image; shift
        confirmed="no"; filtered=()
        for arg in "$@"; do
            if [ "$arg" = "--destroy" ] || [ "$arg" = "--yes" ] || [ "$arg" = "-y" ]; then
                confirmed="yes"
            else
                filtered+=("$arg")
            fi
        done
        if [ "$confirmed" != "yes" ]; then
            print_warn "destroy removes the DataScienceCluster, model serving, and OGX."
            print_warn "Re-run with --destroy to confirm:  $0 destroy --destroy"
            exit 1
        fi
        run_ansible "destroy.yml" -e force_destroy=true "${filtered[@]}"
        ;;
    run)
        if [ -z "$2" ]; then print_error "Specify a playbook to run"; usage; exit 1; fi
        build_image; shift; playbook="$1"; shift
        run_ansible "$playbook" "$@"
        ;;
    shell)
        build_image
        resolve_kubeconfig || true
        print_info "Opening shell in Ansible container..."
        podman run --rm -it \
            -v "$SCRIPT_DIR:/workspace:Z" \
            ${KUBECONFIG:+-v "$KUBECONFIG:/workspace/.kubeconfig:Z" -e "KUBECONFIG=/workspace/.kubeconfig"} \
            --network host --entrypoint /bin/bash "$IMAGE_NAME"
        ;;
    -h|--help|help|"") usage ;;
    *) print_error "Unknown command: ${1:-}"; echo ""; usage; exit 1 ;;
esac
