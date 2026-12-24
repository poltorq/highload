#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in terraform helm kubeconform python3 plantuml; do
  command -v "$tool" >/dev/null || { echo "Не найден $tool" >&2; exit 2; }
done
terraform version
helm version --short
kubeconform -v
python3 -c 'import yaml; print("PyYAML", yaml.__version__)'
plantuml -checkonly docs/diagrams/deployment.puml

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
for dir in infra/terraform infra/platform; do
  (
    cd "$dir"
    export TF_DATA_DIR="$workdir/${dir##*/}"
    terraform fmt -check -recursive
    terraform init -backend=false -input=false
    terraform validate
    for env in dev prod; do
      terraform test -var-file="envs/$env.tfvars"
    done
    if [[ $dir == infra/terraform ]]; then
      terraform test -var-file=envs/prod.tfvars -var='cdn_secondary_region=c'
      terraform test -var-file=envs/prod.tfvars -var='cdn_primary_region=b' -var='cdn_secondary_region=c'
    fi
  )
done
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
python3 - "$workdir" <<'PY'
import json, sys, yaml
from pathlib import Path
root = Path(sys.argv[1])
for obj in yaml.safe_load_all((root / 'base.yaml').read_text()):
    if not obj or obj['kind'] != 'CustomResourceDefinition':
        continue
    spec = obj['spec']
    kind = spec['names']['kind'].lower()
    if spec['group'] == 'networking.istio.io' and kind in ('gateway', 'virtualservice'):
        for version in spec['versions']:
            if version['served']:
                schema = version['schema']['openAPIV3Schema']
                (root / f"{kind}_{version['name']}.json").write_text(json.dumps(schema))
PY
mkdir -p "$workdir/schemas"
schemas=(-schema-location default)
if [[ -n ${KUBECONFORM_SCHEMA_DIR:-} ]]; then
  schemas=(-schema-location "${KUBECONFORM_SCHEMA_DIR}/{{.ResourceKind}}.json")
fi
validate() {
  kubeconform -strict -summary -cache "$workdir/schemas" -kubernetes-version "$k8s" \
    -schema-location "$workdir/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "${schemas[@]}" "$1"
}

for name in video-api video-upload video-telemetry video-worker-encode video-worker-backup video-worker-jobs; do
  chart="$workdir/deploy/$name"
  helm dependency build "$chart"
  for env in dev prod prod-a prod-b prod-c; do
    values=(-f "$chart/values-${env%-*}.yaml")
    if [[ $env == prod-* ]]; then values+=(-f "$chart/values-$env.yaml"); fi
    helm lint "$chart" "${values[@]}"
    manifest="$workdir/$name-$env.yaml"
    helm template "$name" "$chart" -n video "${values[@]}" > "$manifest"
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
  render monitoring kube-prometheus-stack https://prometheus-community.github.io/helm-charts 93.4.0 monitoring \
    --include-crds --kube-version "$k8s" -f "infra/platform/monitoring-values-$env.yaml" > "$workdir/monitoring-$env.yaml"
  python3 scripts/check.py "$workdir" "$env"
done
echo 'Проверка завершена.'
