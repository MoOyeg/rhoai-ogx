#!/bin/bash
# Run the rhoai-ogx Ansible playbooks inside a Podman container.
# No local Ansible install required — everything runs in the built image and
# talks to your OpenShift cluster over the mounted KUBECONFIG.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="localhost/rhoai-ogx-ansible:latest"

# Extra podman -v / -e flags contributed by a command (see prepare_aws_hack).
EXTRA_MOUNTS=()
EXTRA_ENV=()
# Commands that CREATE a cluster set this — they have no kubeconfig to mount yet.
KUBECONFIG_OPTIONAL=0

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
        | head -1 | sed 's/.*"\(.*\)".*/\1/' || echo "4.22")
    [ -z "$ocp_version" ] && ocp_version="4.22"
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

    local have_kubeconfig="no"
    if resolve_kubeconfig; then have_kubeconfig="yes"; fi
    if [ "$have_kubeconfig" = "no" ] && [ "$KUBECONFIG_OPTIONAL" != "1" ]; then
        print_error "No kubeconfig found."
        echo "Provide one of:"
        echo "  export KUBECONFIG=/path/to/kubeconfig   (recommended)"
        echo "  or copy it to $SCRIPT_DIR/kubeconfig"
        exit 1
    fi
    print_info "Running playbook: $playbook"

    # ':z' (shared SELinux label), NOT ':Z'. ':Z' relabels the mount with a
    # PRIVATE MCS category pair unique to one container, so a second runner
    # revokes the first one's access to the repo mid-run — the first then dies
    # with "PermissionError: [Errno 13] Permission denied: /workspace/...".
    # These mounts are a repo checkout shared across runs, so share the label.
    local volumes=("-v" "$SCRIPT_DIR:/workspace:z")
    local env_vars=()
    if [ "$have_kubeconfig" = "yes" ]; then
        print_info "Using KUBECONFIG=$KUBECONFIG"
        # Mount the kubeconfig read-write at a fixed in-container path (some oc
        # flows write cache/token refreshes back to it).
        volumes+=("-v" "$KUBECONFIG:/workspace/.kubeconfig:z")
        env_vars+=("-e" "KUBECONFIG=/workspace/.kubeconfig")
    else
        print_warn "No kubeconfig — this command creates the cluster (and its kubeconfig)."
    fi
    volumes+=("${EXTRA_MOUNTS[@]}")
    env_vars+=("${EXTRA_ENV[@]}")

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

# --- hack/aws-compact-gpu: AWS creds + install assets into the container -----
# openshift-install needs AWS credentials, a pull secret and an SSH key, and it
# writes install assets (including metadata.json, without which the cluster
# cannot be destroyed) that must outlive the container. Everything lands in
# $OGX_ASSET_ROOT on the host, bind-mounted at /assets. That default lives in the
# repo under hack/aws-compact-gpu/clusters/ (gitignored — it holds the kubeconfig,
# the kubeadmin password and a copy of the pull secret).
prepare_aws_hack() {
    local asset_root="${OGX_ASSET_ROOT:-$SCRIPT_DIR/hack/aws-compact-gpu/clusters}"
    mkdir -p "$asset_root"
    chmod 700 "$asset_root"

    # AWS credentials: prefer resolving them on the host (handles profiles, SSO
    # and assume-role) and passing them in as env vars, so ~/.aws is never
    # relabelled or exposed to the container.
    if [ -z "$AWS_ACCESS_KEY_ID" ] && command -v aws &> /dev/null; then
        print_info "Resolving AWS credentials via the host aws CLI (profile ${AWS_PROFILE:-default})"
        while IFS='=' read -r key value; do
            [ -n "$key" ] && export "$key=$value"
        done < <(aws configure export-credentials --format env-no-export 2>/dev/null || true)
    fi
    if [ -n "$AWS_ACCESS_KEY_ID" ]; then
        EXTRA_ENV+=("-e" "AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID")
        EXTRA_ENV+=("-e" "AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY")
        [ -n "$AWS_SESSION_TOKEN" ] && EXTRA_ENV+=("-e" "AWS_SESSION_TOKEN=$AWS_SESSION_TOKEN")
    elif [ -d "$HOME/.aws" ]; then
        print_warn "No AWS_ACCESS_KEY_ID and no aws CLI — mounting $HOME/.aws read-only"
        EXTRA_MOUNTS+=("-v" "$HOME/.aws:/root/.aws:ro,z")
        [ -n "$AWS_PROFILE" ] && EXTRA_ENV+=("-e" "AWS_PROFILE=$AWS_PROFILE")
    else
        print_error "No AWS credentials found."
        echo "Provide one of:"
        echo "  aws configure                            (or aws sso login)"
        echo "  export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=..."
        exit 1
    fi

    local region="${AWS_REGION:-$AWS_DEFAULT_REGION}"
    if [ -z "$region" ] && command -v aws &> /dev/null; then
        region=$(aws configure get region 2>/dev/null || true)
    fi
    if [ -n "$region" ]; then
        EXTRA_ENV+=("-e" "AWS_REGION=$region" "-e" "AWS_DEFAULT_REGION=$region")
        print_info "AWS region: $region"
    else
        print_warn "No AWS region resolved — pass -e compact_aws_region=<region>"
    fi

    KUBECONFIG_OPTIONAL=1

    # Pull secret (https://console.redhat.com/openshift/install/pull-secret).
    local pull_secret="$PULL_SECRET"
    if [ -z "$pull_secret" ]; then
        for candidate in "$SCRIPT_DIR/pull-secret.json" "$HOME/pull-secret.json" \
                         "$HOME/.docker/config.json"; do
            [ -f "$candidate" ] && { pull_secret="$candidate"; break; }
        done
    fi
    if [ ! -f "$pull_secret" ]; then
        print_error "No pull secret found."
        echo "Download one from https://console.redhat.com/openshift/install/pull-secret and:"
        echo "  export PULL_SECRET=/path/to/pull-secret.json"
        echo "  or save it to $SCRIPT_DIR/pull-secret.json"
        exit 1
    fi
    print_info "Using pull secret: $pull_secret"
    install -m 600 "$pull_secret" "$asset_root/.pull-secret.json"

    # SSH public key — optional, gives core@ access to the RHCOS nodes.
    local ssh_key="$SSH_PUBLIC_KEY"
    if [ -z "$ssh_key" ]; then
        for candidate in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
            [ -f "$candidate" ] && { ssh_key="$candidate"; break; }
        done
    fi
    if [ -f "$ssh_key" ]; then
        print_info "Using SSH public key: $ssh_key"
        install -m 644 "$ssh_key" "$asset_root/.ssh-key.pub"
    else
        print_warn "No SSH public key found — nodes will have no core@ access"
        rm -f "$asset_root/.ssh-key.pub"
    fi

    # ':z' for the same reason as the /workspace mount — and doubly so here: the
    # asset root is nested INSIDE the repo, so it is relabelled twice per run.
    EXTRA_MOUNTS+=("-v" "$asset_root:/assets:z")
    EXTRA_ENV+=("-e" "COMPACT_ASSET_ROOT_HOST=$asset_root")
    print_info "Install assets: $asset_root"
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
    devspaces-mcp   RHOAI-FREE demo: deploy containers/kubernetes-mcp-server in-cluster
                    (read-only, cluster-reader, no Route) and drive it from OpenShift
                    Dev Spaces via the Continue VS Code extension, so a developer chats
                    with the cluster. Installs the Dev Spaces operator + CheCluster and
                    pushes a Continue model+MCP config into every workspace. Resolves an
                    LLM automatically: free GPUs -> a plain vLLM Deployment (no KServe),
                    else an existing InferenceService, else any OpenAI-compatible
                    endpoint. Optionally installs OpenShift Lightspeed wired to the same
                    model with both MCP servers. Add --destroy to tear it down.
    autorag         Set up Red Hat AI's AutoRAG example (Documents RAG Optimization
                    Pipeline) against the OGX Llama Stack: Llama-stack connection,
                    upload sample data to S3, import the pipeline (auto-patching the
                    entitled autorag image), and launch an optimization run. Needs
                    'ogx' + the pipelines feature first.
    validate        Pre-flight + post-install verification summary
    destroy         Remove serving, DataScienceCluster, OGX (use with --destroy to confirm)
    hack-aws-compact-gpu
                    hack: CREATE a cluster to install onto — a compact OpenShift
                    cluster on AWS (3 schedulable control-plane nodes, 0 workers)
                    where 2 of the 3 nodes are GPU instances. Needs AWS credentials
                    and a pull secret, NOT a kubeconfig. Add --destroy to tear it
                    down, or --yes / -y to run unattended (no prompts).
                    See hack/aws-compact-gpu/README.md.
    run <playbook>  Run an arbitrary playbook in the repo
    shell           Open a shell in the Ansible container

Options are passed straight through to ansible-playbook, e.g.:
    -e key=value        Set a variable (also bypasses the matching interactive prompt)
    --syntax-check      Parse-only
    -v / -vvv           Verbose

Kubeconfig:
    export KUBECONFIG=/path/to/kubeconfig     (or copy it to ./kubeconfig)

hack-aws-compact-gpu inputs (it has no cluster yet):
    AWS credentials   aws configure / aws sso login, or AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY
    PULL_SECRET       path to a Red Hat pull secret (default: ./pull-secret.json,
                      ~/pull-secret.json, ~/.docker/config.json)
    SSH_PUBLIC_KEY    optional, default ~/.ssh/id_ed25519.pub or ~/.ssh/id_rsa.pub
    OGX_ASSET_ROOT    where install assets + kubeconfig are written on the host
                      (default ./hack/aws-compact-gpu/clusters, gitignored)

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
    $0 devspaces-mcp                              # Dev Spaces + Kubernetes MCP demo (no RHOAI)
    $0 devspaces-mcp --destroy
    $0 destroy --destroy
    $0 hack-aws-compact-gpu
    $0 hack-aws-compact-gpu --yes                 # unattended — no prompts
    $0 hack-aws-compact-gpu -e compact_cluster_name=ogx1 -e compact_gpu_instance_type=g6e.4xlarge
    $0 hack-aws-compact-gpu --destroy -e compact_cluster_name=ogx1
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
    devspaces-mcp)
                build_image; shift; dispatch "devspaces-mcp.yml" "devspaces-mcp-destroy.yml" "$@" ;;
    autorag)    build_image; shift; run_ansible "autorag.yml" "$@" ;;
    validate)   build_image; shift; run_ansible "validate.yml" "$@" ;;
    hack-aws-compact-gpu)
        build_image; shift
        hack_playbook="hack/aws-compact-gpu/create.yml"; filtered=()
        for arg in "$@"; do
            if [ "$arg" = "--destroy" ]; then
                hack_playbook="hack/aws-compact-gpu/destroy.yml"
                filtered+=("-e" "force_destroy=true")
            elif [ "$arg" = "--yes" ] || [ "$arg" = "-y" ]; then
                # Non-interactive: skip the billable-resources confirmation and
                # take the first Route53 public hosted zone when the account has
                # more than one. Everything else is already answered by defaults
                # or -e. (destroy.yml is unconditionally non-interactive — the
                # runner passes force_destroy=true for --destroy.)
                filtered+=("-e" "compact_auto_approve=true")
            else
                filtered+=("$arg")
            fi
        done
        prepare_aws_hack
        run_ansible "$hack_playbook" "${filtered[@]}"
        ;;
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
            -v "$SCRIPT_DIR:/workspace:z" \
            ${KUBECONFIG:+-v "$KUBECONFIG:/workspace/.kubeconfig:z" -e "KUBECONFIG=/workspace/.kubeconfig"} \
            --network host --entrypoint /bin/bash "$IMAGE_NAME"
        ;;
    -h|--help|help|"") usage ;;
    *) print_error "Unknown command: ${1:-}"; echo ""; usage; exit 1 ;;
esac
