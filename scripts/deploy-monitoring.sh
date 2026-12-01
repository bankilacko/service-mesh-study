#!/usr/bin/env bash

set -Eeuo pipefail

# --------------------------------------------------
# Arguments
# --------------------------------------------------

SECRET_FILE=""
VALUES_FILE=""
DASHBOARD_DIR=""
DRY_RUN=false

usage() {
    cat << EOF
Usage:
  ./scripts/deploy-monitoring.sh [options]

Options:
  --secret-file  Path to grafana-admin.env
  --values       Path to Helm values.yaml
  --dashboards   Path to dashboard Kustomization directory
  --dry-run      Display deployment plan without changes
  --help         Display this help
EOF
}

while (($#)); do
    case "$1" in
        --secret-file)
            SECRET_FILE="${2:?Missing value for --secret-file}"
            shift 2
            ;;
        --values)
            VALUES_FILE="${2:?Missing value for --values}"
            shift 2
            ;;
        --dashboards)
            DASHBOARD_DIR="${2:?Missing value for --dashboards}"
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

# --------------------------------------------------
# Configuration
# --------------------------------------------------

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

MONITORING_NAMESPACE="monitoring"
RELEASE_NAME="prometheus"
CHART_REPOSITORY="https://prometheus-community.github.io/helm-charts"
CHART_REFERENCE="prometheus-community/kube-prometheus-stack"
CHART_VERSION="79.7.1"

SECRET_FILE="${SECRET_FILE:-$PROJECT_ROOT/monitoring/grafana-admin.env}"
VALUES_FILE="${VALUES_FILE:-$PROJECT_ROOT/monitoring/values.yaml}"
DASHBOARD_DIR="${DASHBOARD_DIR:-$PROJECT_ROOT/monitoring/dashboards}"

DASHBOARDS=(
    "api-service"
    "cpu-service"
    "db-service"
    "overview"
    "performance"
    "postgresql"
)

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# --------------------------------------------------
# Validation
# --------------------------------------------------

[[ -f "$SECRET_FILE" ]] ||
    die "Grafana Secret file not found: $SECRET_FILE"

[[ -f "$VALUES_FILE" ]] ||
    die "Helm values file not found: $VALUES_FILE"

[[ -f "$DASHBOARD_DIR/kustomization.yaml" ]] ||
    die "Dashboard Kustomization not found."

grep -Eq '^GRAFANA_ADMIN_USER=.+$' "$SECRET_FILE" ||
    die "Missing or empty GRAFANA_ADMIN_USER."

grep -Eq '^GRAFANA_ADMIN_PASSWORD=.+$' "$SECRET_FILE" ||
    die "Missing or empty GRAFANA_ADMIN_PASSWORD."

command -v kubectl > /dev/null 2>&1 ||
    die "kubectl was not found in PATH."

command -v helm > /dev/null 2>&1 ||
    die "helm was not found in PATH."

# --------------------------------------------------
# Deployment plan
# --------------------------------------------------

echo ""
echo "========================================"
echo "Service Mesh Study monitoring"
echo "========================================"
echo "Helm release:  $RELEASE_NAME"
echo "Chart:         $CHART_REFERENCE"
echo "Chart version: $CHART_VERSION"
echo "Namespace:     $MONITORING_NAMESPACE"
echo "Values:        $VALUES_FILE"
echo "Dashboards:    $DASHBOARD_DIR"
echo "Grafana Secret: $SECRET_FILE"
echo ""

echo "Dashboards:"
for dashboard in "${DASHBOARDS[@]}"; do
    echo "  - $dashboard"
done

if [[ "$DRY_RUN" == true ]]; then
    echo ""
    echo "DRY RUN: no Kubernetes or Helm resources were changed."
    exit 0
fi

# --------------------------------------------------
# Cluster connection
# --------------------------------------------------

CURRENT_CONTEXT="$(kubectl config current-context)" ||
    die "Could not determine Kubernetes context."

echo ""
echo "Active Kubernetes context: $CURRENT_CONTEXT"

kubectl cluster-info ||
    die "Could not connect to Kubernetes cluster."

# --------------------------------------------------
# Namespace
# --------------------------------------------------

if kubectl get namespace "$MONITORING_NAMESPACE" > /dev/null 2>&1; then
    echo "Monitoring namespace already exists."
else
    echo "Creating monitoring namespace..."

    kubectl create namespace "$MONITORING_NAMESPACE" ||
        die "Could not create monitoring namespace."
fi

# --------------------------------------------------
# Helm repository
# --------------------------------------------------

echo ""
echo "Configuring Prometheus Community Helm repository..."

helm repo add prometheus-community "$CHART_REPOSITORY" --force-update ||
    die "Could not add Prometheus Community Helm repository."

helm repo update prometheus-community ||
    die "Could not update Helm repository."

# --------------------------------------------------
# Grafana Secret
# --------------------------------------------------

echo ""
echo "Creating/updating Grafana admin Secret..."

kubectl create secret generic grafana-admin \
    --namespace "$MONITORING_NAMESPACE" \
    "--from-env-file=$SECRET_FILE" \
    --dry-run=client \
    -o yaml |
    kubectl apply -f - ||
    die "Could not create or update Grafana Secret."

# --------------------------------------------------
# Helm deployment
# --------------------------------------------------

echo ""
echo "Installing/upgrading kube-prometheus-stack..."

helm upgrade --install \
    "$RELEASE_NAME" \
    "$CHART_REFERENCE" \
    --version "$CHART_VERSION" \
    --namespace "$MONITORING_NAMESPACE" \
    --values "$VALUES_FILE" \
    --wait \
    --timeout 10m ||
    die "Helm deployment failed."

# --------------------------------------------------
# Grafana dashboard ConfigMaps
# --------------------------------------------------

echo ""
echo "Applying Grafana dashboard ConfigMaps..."

kubectl apply -k "$DASHBOARD_DIR" ||
    die "Could not apply dashboard ConfigMaps."

# --------------------------------------------------
# Verification
# --------------------------------------------------

echo ""
echo "Checking Grafana rollout..."

kubectl rollout status deployment/prometheus-grafana \
    --namespace "$MONITORING_NAMESPACE" \
    --timeout=180s ||
    die "Grafana rollout failed."

echo ""
echo "Checking dashboard ConfigMaps..."

for dashboard in "${DASHBOARDS[@]}"; do
    config_map="grafana-dashboard-$dashboard"

    kubectl get configmap "$config_map" \
        --namespace "$MONITORING_NAMESPACE" ||
        die "Dashboard ConfigMap not found: $config_map"
done

# --------------------------------------------------
# Final status
# --------------------------------------------------

echo ""
echo "========================================"
echo "Monitoring deployment successful"
echo "========================================"

helm status "$RELEASE_NAME" \
    --namespace "$MONITORING_NAMESPACE"

echo ""
echo "Grafana:    NodePort 30900"
echo "Prometheus: NodePort 30901"
echo "Dashboards: ${#DASHBOARDS[@]}"
echo ""
