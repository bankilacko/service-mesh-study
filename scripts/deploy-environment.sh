#!/usr/bin/env bash

set -Eeuo pipefail

# --------------------------------------------------
# Arguments
# --------------------------------------------------

MODE=""
CONFIG_PATH=""
SECRET_FILE=""
DRY_RUN=false

usage() {
    cat << EOF
Usage:
  ./scripts/deploy-environment.sh --mode baseline [options]
  ./scripts/deploy-environment.sh --mode istio [options]

Options:
  --mode         baseline or istio (required)
  --config       Path to benchmark.config.json
  --secret-file  Path to postgres-secret.env
  --dry-run      Display deployment plan without changes
  --help         Display this help
EOF
}

while (($#)); do
    case "$1" in
        --mode)
            MODE="${2:?Missing value for --mode}"
            shift 2
            ;;
        --config)
            CONFIG_PATH="${2:?Missing value for --config}"
            shift 2
            ;;
        --secret-file)
            SECRET_FILE="${2:?Missing value for --secret-file}"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage
            exit 2
            ;;
    esac
done

if [[ "$MODE" != "baseline" && "$MODE" != "istio" ]]; then
    echo "Error: --mode must be baseline or istio." >&2
    usage
    exit 2
fi

# --------------------------------------------------
# Paths and configuration
# --------------------------------------------------

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
KUBERNETES_DIR="$PROJECT_ROOT/kubernetes"

CONFIG_PATH="${CONFIG_PATH:-$PROJECT_ROOT/load-testing/benchmark.config.json}"
SECRET_FILE="${SECRET_FILE:-$PROJECT_ROOT/kubernetes/postgres-secret.env}"

MANIFEST_FILES=(
    "postgres.yaml"
    "cpu-service.yaml"
    "db-service.yaml"
    "api-service.yaml"
)

die() {
    echo "ERROR: $*" >&2
    exit 1
}

if [[ ! -f "$CONFIG_PATH" ]]; then
    die "Benchmark configuration not found: $CONFIG_PATH"
fi

if [[ ! -f "$SECRET_FILE" ]]; then
    die "PostgreSQL Secret file not found: $SECRET_FILE"
fi

command -v jq > /dev/null 2>&1 ||
    die "jq is required to read benchmark.config.json."

NAMESPACE="$(jq -er '.namespace | strings | select(length > 0)' "$CONFIG_PATH")" ||
    die "Invalid or missing namespace in benchmark configuration."

BASE_URL="$(jq -er '.baseUrl | strings | select(length > 0)' "$CONFIG_PATH")" ||
    die "Missing baseUrl in benchmark configuration."

PROMETHEUS_URL="$(jq -er '.prometheusUrl | strings | select(length > 0)' "$CONFIG_PATH")" ||
    die "Missing prometheusUrl in benchmark configuration."

if [[ ${#NAMESPACE} -gt 63 ]] ||
    [[ ! "$NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
    die "Invalid Kubernetes namespace: $NAMESPACE"
fi

for manifest in "${MANIFEST_FILES[@]}"; do
    if [[ ! -f "$KUBERNETES_DIR/$manifest" ]]; then
        die "Kubernetes manifest not found: $KUBERNETES_DIR/$manifest"
    fi
done

# --------------------------------------------------
# Validate PostgreSQL environment file
# --------------------------------------------------

REQUIRED_KEYS=(
    "POSTGRES_USER"
    "POSTGRES_PASSWORD"
    "POSTGRES_DB"
)

for key in "${REQUIRED_KEYS[@]}"; do
    if ! grep -Eq "^${key}=.+$" "$SECRET_FILE"; then
        die "Missing or empty $key in PostgreSQL Secret file."
    fi
done

# --------------------------------------------------
# Deployment mode
# --------------------------------------------------

if [[ "$MODE" == "baseline" ]]; then
    MESH_LABEL="disabled"
    MODE_DESCRIPTION="Baseline (Istio injection disabled)"
else
    MESH_LABEL="enabled"
    MODE_DESCRIPTION="Istio (sidecar injection enabled)"
fi

# --------------------------------------------------
# Display deployment plan
# --------------------------------------------------

echo ""
echo "========================================"
echo "Service Mesh Study deployment"
echo "========================================"
echo "Mode:       $MODE_DESCRIPTION"
echo "Namespace:  $NAMESPACE"
echo "Config:     $CONFIG_PATH"
echo "Secret:     $SECRET_FILE"
echo ""
echo "Manifests:"

for manifest in "${MANIFEST_FILES[@]}"; do
    echo "  - $manifest"
done

echo ""

if [[ "$DRY_RUN" == true ]]; then
    echo "DRY RUN: no Kubernetes resources were changed."
    exit 0
fi

# --------------------------------------------------
# Kubernetes checks
# --------------------------------------------------

command -v kubectl > /dev/null 2>&1 ||
    die "kubectl was not found in PATH."

CURRENT_CONTEXT="$(kubectl config current-context)" ||
    die "Could not determine the Kubernetes context."

echo "Active Kubernetes context: $CURRENT_CONTEXT"

kubectl cluster-info ||
    die "Could not connect to the Kubernetes cluster."

# Istio mode requires a running Istiod deployment.
if [[ "$MODE" == "istio" ]]; then
    kubectl get deployment istiod -n istio-system ||
        die "Istiod deployment was not found."

    kubectl rollout status deployment/istiod \
        -n istio-system \
        --timeout=120s ||
        die "Istiod is not ready."
fi

# --------------------------------------------------
# Check NodePort availability
# --------------------------------------------------

# NodePorts are cluster-wide, not namespace-specific.

API_NODE_PORT=30000

SERVICES_JSON="$(kubectl get services --all-namespaces -o json)" ||
    die "Could not retrieve Kubernetes Services."

NODEPORT_CONFLICTS="$(
    jq -r \
        --arg namespace "$NAMESPACE" \
        --argjson nodePort "$API_NODE_PORT" \
        '
        .items[]
        | select(.metadata.namespace != $namespace or .metadata.name != "api-service")
        | select(any(.spec.ports[]?; .nodePort == $nodePort))
        | "\(.metadata.namespace)/\(.metadata.name)"
        ' <<< "$SERVICES_JSON"
)"

if [[ -n "$NODEPORT_CONFLICTS" ]]; then
    echo "NodePort $API_NODE_PORT is already in use:" >&2
    echo "$NODEPORT_CONFLICTS" >&2

    die "The NodePort must be released before deployment."
fi

# --------------------------------------------------
# Create namespace
# --------------------------------------------------

if kubectl get namespace "$NAMESPACE" > /dev/null 2>&1; then
    echo "Namespace already exists: $NAMESPACE"
else
    echo "Creating namespace: $NAMESPACE"

    kubectl create namespace "$NAMESPACE" ||
        die "Could not create namespace."
fi

# --------------------------------------------------
# Configure Istio injection
# --------------------------------------------------

if [[ "$MODE" == "istio" ]]; then
    echo "Enabling Istio sidecar injection..."

    kubectl label namespace "$NAMESPACE" \
        istio-injection=enabled \
        --overwrite ||
        die "Could not enable Istio injection."
else
    CURRENT_INJECTION_LABEL="$(
        kubectl get namespace "$NAMESPACE" \
            -o jsonpath='{.metadata.labels.istio-injection}' 2> /dev/null || true
    )"

    if [[ "$CURRENT_INJECTION_LABEL" == "enabled" ]]; then
        echo "Removing Istio injection label..."

        kubectl label namespace "$NAMESPACE" \
            istio-injection- ||
            die "Could not disable Istio injection."
    else
        echo "Istio injection is already disabled."
    fi
fi

# --------------------------------------------------
# Create or update PostgreSQL Secret
# --------------------------------------------------

echo ""
echo "Creating/updating PostgreSQL Secret..."

kubectl create secret generic postgres-secret \
    --namespace "$NAMESPACE" \
    "--from-env-file=$SECRET_FILE" \
    --dry-run=client \
    -o yaml |
    kubectl apply -f - ||
    die "Could not create or update PostgreSQL Secret."

# --------------------------------------------------
# Apply application manifests
# --------------------------------------------------

for manifest in "${MANIFEST_FILES[@]}"; do
    echo ""
    echo "Applying manifest: $manifest"

    kubectl apply \
        --namespace "$NAMESPACE" \
        -f "$KUBERNETES_DIR/$manifest" ||
        die "Could not apply manifest: $manifest"
done

# --------------------------------------------------
# Restart deployments
# --------------------------------------------------

DEPLOYMENTS=(
    "api-service"
    "cpu-service"
    "db-service"
    "postgres"
)

echo ""
echo "Restarting deployments..."

kubectl rollout restart \
    "${DEPLOYMENTS[@]/#/deployment/}" \
    --namespace "$NAMESPACE" ||
    die "Could not restart deployments."

# --------------------------------------------------
# Wait for rollouts
# --------------------------------------------------

for deployment in "${DEPLOYMENTS[@]}"; do
    echo ""
    echo "Checking rollout: $deployment"

    kubectl rollout status "deployment/$deployment" \
        --namespace "$NAMESPACE" \
        --timeout=180s ||
        die "Deployment rollout failed: $deployment"
done

# --------------------------------------------------
# Verify sidecar injection
# --------------------------------------------------

echo ""
echo "Verifying Istio sidecar injection..."

PODS_JSON="$(kubectl get pods -n "$NAMESPACE" -o json)" ||
    die "Could not retrieve application pods."

for app in "${DEPLOYMENTS[@]}"; do
    POD_COUNT="$(
        jq --arg app "$app" \
            '[.items[] | select(.metadata.labels.app == $app)] | length' \
            <<< "$PODS_JSON"
    )"

    PROXY_COUNT="$(
        jq --arg app "$app" \
            '[
                .items[]
                | select(.metadata.labels.app == $app)
                | .spec.containers[]?
                | select(.name == "istio-proxy")
            ] | length' \
            <<< "$PODS_JSON"
    )"

    if [[ "$POD_COUNT" -eq 0 ]]; then
        die "No pods found for $app."
    fi

    if [[ "$MODE" == "istio" && "$PROXY_COUNT" -ne "$POD_COUNT" ]]; then
        die "Istio proxy is missing from one or more $app pods."
    fi

    if [[ "$MODE" == "baseline" && "$PROXY_COUNT" -ne 0 ]]; then
        die "Unexpected Istio proxy found in $app pods during baseline mode."
    fi

    echo "$app: $POD_COUNT pod(s), $PROXY_COUNT Istio proxy container(s)"
done

# --------------------------------------------------
# Final status
# --------------------------------------------------

echo ""
echo "========================================"
echo "Deployment successful"
echo "========================================"
echo "Mode:      $MODE"
echo "Namespace: $NAMESPACE"
echo "NodePort:  $API_NODE_PORT"
echo ""

kubectl get pods -n "$NAMESPACE" -o wide

echo ""
echo "API endpoint: $BASE_URL"
echo "Prometheus:   $PROMETHEUS_URL"
echo ""
