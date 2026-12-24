#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in terraform helm kubeconform python3 curl promtool; do
  command -v "$tool" >/dev/null || { echo "Не найден $tool" >&2; exit 2; }
done
terraform version
helm version --short
kubeconform -v
python3 -c 'import yaml; print("PyYAML", yaml.__version__)'
promtool --version

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
cp -R deploy "$workdir/deploy"

stack=infra/platform/modules/stack
k8s=1.36.0
istio=https://blob.istio.io/istio-release/charts
render() {
  local release=$1 chart=$2 repo=$3 version=$4 namespace=$5
  shift 5
  if [[ -n ${HELM_CHART_DIR:-} ]]; then
    local file="$HELM_CHART_DIR/$chart-$version.tgz"
    helm show chart "$file" | grep -Fx "version: $version" >/dev/null
    helm template "$release" "$file" --namespace "$namespace" "$@"
  else
    helm template "$release" "$chart" --repo "$repo" --version "$version" --namespace "$namespace" "$@"
  fi
}

render istio-base base "$istio" 1.31.5 istio-system > "$workdir/base.yaml"
prometheus_repo=https://prometheus-community.github.io/helm-charts
for env in dev prod; do
  render monitoring kube-prometheus-stack "$prometheus_repo" 93.4.0 monitoring \
    --include-crds --kube-version "$k8s" -f "infra/platform/monitoring-values-$env.yaml" > "$workdir/monitoring-$env.yaml"
done
crds=("$workdir/base.yaml" "$workdir/monitoring-prod.yaml")
argo_crds=https://raw.githubusercontent.com/argoproj/argo-cd/v3.2.0/manifests/crds
for kind in application applicationset appproject; do
  file="$workdir/$kind-crd.yaml"
  if [[ -n ${ARGO_CRD_DIR:-} ]]; then
    cp "$ARGO_CRD_DIR/$kind-crd.yaml" "$file"
  else
    curl --fail --silent --show-error --location "$argo_crds/$kind-crd.yaml" -o "$file"
  fi
  crds+=("$file")
done
mkdir -p "$workdir/schemas"
schemas=(-schema-location default)
if [[ -n ${KUBECONFORM_SCHEMA_DIR:-} ]]; then
  schemas=(-schema-location "${KUBECONFORM_SCHEMA_DIR}/{{.ResourceKind}}.json")
  configmap_schema="$KUBECONFORM_SCHEMA_DIR/configmap.json"
else
  configmap_schema="$workdir/configmap.json"
  kubernetes_schemas=https://raw.githubusercontent.com/yannh/kubernetes-json-schema/master
  curl --fail --silent --show-error --location \
    "$kubernetes_schemas/v$k8s-standalone-strict/configmap.json" -o "$configmap_schema"
fi
python3 scripts/verify-operations.py schemas "$workdir/crds" "$configmap_schema" "${crds[@]}"
validate() {
  kubeconform -strict -summary -cache "$workdir/schemas" -kubernetes-version "$k8s" \
    -schema-location "$workdir/crds/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "${schemas[@]}" "$@"
}

echo 'Проверяем чарты приложений и шаблоны платформы.'
for name in video-api video-upload video-telemetry video-worker-encode video-worker-backup video-worker-jobs; do
  chart="$workdir/deploy/$name"
  helm dependency build "$chart"
  for env in dev prod prod-a prod-b prod-c; do
    values=(-f "$chart/values-${env%-*}.yaml")
    if [[ $env == prod-* ]]; then values+=(-f "$chart/values-$env.yaml"); fi
    helm lint "$chart" --kube-version "$k8s" "${values[@]}"
    manifest="$workdir/$name-$env.yaml"
    helm template "$name" "$chart" -n video --kube-version "$k8s" "${values[@]}" > "$manifest"
    grep -qx 'kind: Deployment' "$manifest"
    validate "$manifest"
  done
done
helm lint "$stack/storageclass"
helm template ebs-storageclass "$stack/storageclass" -n kube-system > "$workdir/storageclass.yaml"
validate "$workdir/storageclass.yaml"
for env in dev prod; do
  pair=()
  for key in pair_epoch active_region mirror_region; do
    value=$(awk -v key="$key" '$1 == key {gsub(/"/, "", $3); print $3}' "infra/platform/envs/$env.tfvars")
    test -n "$value"
    case "$key" in
      pair_epoch) field=pairEpoch ;;
      active_region) field=activeRegion ;;
      mirror_region) field=mirrorRegion ;;
    esac
    pair+=(--set-string "$field=$value")
  done
  regions=(a)
  if [[ $env == prod ]]; then regions+=(b c); fi
  for region in "${regions[@]}"; do
    helm lint "$stack/pair-config" "${pair[@]}" --set-string region="$region"
    helm template video-pair "$stack/pair-config" -n video "${pair[@]}" --set-string region="$region" > "$workdir/pair.yaml"
    validate "$workdir/pair.yaml"
  done
  render istiod istiod "$istio" 1.31.5 istio-system -f "$stack/istiod-values-$env.yaml" > "$workdir/istiod-$env.yaml"
  render istio-ingressgateway gateway "$istio" 1.31.5 istio-ingress -f "$stack/gateway-values-$env.yaml" > "$workdir/gateway-$env.yaml"
  PYTHONOPTIMIZE=0 python3 scripts/check.py "$workdir" "$env"
done

echo 'Проверяем манифесты Argo CD и правила Prometheus.'
validate deploy/argocd/projects deploy/argocd/applicationsets monitoring
python3 scripts/verify-operations.py prometheus "$workdir" monitoring
cp scripts/tests/search-burn-rate.yaml "$workdir/"
promtool test rules "$workdir/search-burn-rate.yaml"

echo 'Проверяем Terraform для dev и prod.'
(
  cd infra/platform
  export TF_DATA_DIR="$workdir/platform"
  terraform fmt -check -recursive
  terraform init -backend=false -input=false -lockfile=readonly
  terraform validate
  for env in dev prod; do
    terraform test -var-file="envs/$env.tfvars"
  done
)
echo 'Проверка завершена.'
