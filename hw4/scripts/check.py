"""Сверяет рендер Helm с расчётами реплик и ресурсов из ДЗ 3."""

import json
import sys
from pathlib import Path

import yaml

root = Path(sys.argv[1])
env = sys.argv[2]
prod = env == "prod"


def read_rendered(name):
    with (root / f"{name}-{env}.yaml").open() as stream:
        loader = yaml.BaseLoader if name == "monitoring" else yaml.SafeLoader
        return [obj for obj in yaml.load_all(stream, Loader=loader) if obj]


def resource_spec(objects, kind):
    matches = [obj for obj in objects if obj["kind"] == kind]
    assert len(matches) == 1, (kind, len(matches))
    return matches[0]["spec"]


def resource_requests(container):
    values = container["resources"]["requests"]
    cpu = str(values["cpu"])
    memory = values["memory"]
    cpu_millicores = int(cpu[:-1]) if cpu.endswith("m") else int(cpu) * 1000
    memory_mib = int(memory[:-2]) * {"Gi": 1024, "Mi": 1}[memory[-2:]]
    return cpu_millicores, memory_mib


total_millicores = total_mib = 0
for name, minimum, maximum in [
    ("api", 99, 120), ("upload", 42, 54), ("telemetry", 42, 54),
    ("worker-encode", 543, 543), ("worker-backup", 240, 240), ("worker-jobs", 6, 6)
]:
    docs = read_rendered("video-" + name)
    deployment = resource_spec(docs, "Deployment")
    pod = deployment["template"]
    assert pod["metadata"]["annotations"]["sidecar.istio.io/nativeSidecar"] == "true"
    assert pod["metadata"]["annotations"]["sidecar.istio.io/proxyCPU"] == "100m"
    assert pod["metadata"]["annotations"]["sidecar.istio.io/proxyMemory"] == "128Mi"
    app = pod["spec"]["containers"][0]
    for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
        assert probe in app, (name, probe)
    if name == "api":
        routes = {route["name"]: route for route in resource_spec(docs, "VirtualService")["http"]}
        for route_name, size_class, timeout in (
            ("complete-upload-standard", "standard", "180s"),
            ("complete-upload-large", "large", "320s"),
        ):
            route = routes[route_name]
            match, = route["match"]
            assert match["method"]["exact"] == "POST"
            assert match["uri"]["regex"] == r"^/api/v1/uploads/[^/]+/complete$"
            assert match["headers"]["x-upload-size-class"]["exact"] == size_class
            assert route["timeout"] == timeout
            assert route["retries"]["attempts"] == 0
    millicores, mib = resource_requests(app)
    if name == "upload":
        assert mib == 8192 and app["resources"]["limits"]["memory"] == "12Gi"
    if name == "worker-jobs":
        assert mib == 4096 and app["resources"]["limits"]["memory"] == "6Gi"
    if prod:
        pdb = resource_spec(docs, "PodDisruptionBudget")
        assert pdb["unhealthyPodEvictionPolicy"] == "AlwaysAllow"
        assert pdb["selector"] == deployment["selector"]
        assert pdb["maxUnavailable"] == {"worker-encode": 20, "worker-backup": 6}.get(name, 1)
        assert pod["spec"]["topologySpreadConstraints"][0]["maxSkew"] == 1
    if prod and minimum != maximum:
        hpa = resource_spec(docs, "HorizontalPodAutoscaler")
        assert (hpa["minReplicas"], hpa["maxReplicas"]) == (minimum, maximum), name
        assert "replicas" not in deployment
        assert hpa["metrics"][0]["containerResource"]["target"]["averageUtilization"] == 70
    else:
        assert deployment["replicas"] == (maximum if prod else 1), name
        assert not any(d["kind"] == "HorizontalPodAutoscaler" for d in docs)
    count = maximum + int(name == "api") if prod else 1
    total_millicores += count * (millicores + 100)
    total_mib += count * (mib + 128)

for name, replicas in [("istiod", 2), ("gateway", 4)]:
    docs = read_rendered(name)
    assert not any(d["kind"] == "HorizontalPodAutoscaler" for d in docs)
    deployment = resource_spec(docs, "Deployment")
    count = deployment["replicas"]
    assert count == (replicas if prod else 1)
    template = deployment["template"]
    if name == "gateway":
        service = resource_spec(docs, "Service")
        assert service["type"] == ("LoadBalancer" if prod else "ClusterIP")
        if prod:
            assert [port["port"] for port in service["ports"]] == [443]
            annotations = next(obj for obj in docs if obj["kind"] == "Service")["metadata"]["annotations"]
            assert annotations["service.beta.kubernetes.io/aws-load-balancer-type"] == "nlb"
            assert annotations["service.beta.kubernetes.io/aws-load-balancer-scheme"] == "internet-facing"
            config = json.loads(template["metadata"]["annotations"]["proxy.istio.io/config"])
            assert config["terminationDrainDuration"] == "340s"
            assert template["spec"]["terminationGracePeriodSeconds"] == 360
            assert resource_spec(docs, "PodDisruptionBudget")["maxUnavailable"] == 1
    millicores, mib = resource_requests(template["spec"]["containers"][0])
    total_millicores += count * millicores
    total_mib += count * mib

docs = read_rendered("monitoring")
crds = {d["metadata"]["name"] for d in docs if d["kind"] == "CustomResourceDefinition"}
for kind in ("prometheuses", "servicemonitors", "podmonitors", "prometheusrules"):
    assert f"{kind}.monitoring.coreos.com" in crds, kind
operator = resource_spec(docs, "Deployment")["template"]["spec"]["containers"][0]
assert "operator" in operator["image"]
prometheus = resource_spec(docs, "Prometheus")
pvc = prometheus["storage"]["volumeClaimTemplate"]["spec"]
assert pvc["storageClassName"] == "ebs-gp3"
assert pvc["resources"]["requests"]["storage"] == ("750Gi" if prod else "10Gi")
if prod:
    assert prometheus["retention"] == "32d"
for selector in ("podMonitorSelector", "ruleSelector"):
    assert prometheus[selector]["matchLabels"]["release"] == "monitoring"
budget = (2000, 8192) if prod else (500, 1024)
components = zip(resource_requests(operator), resource_requests(prometheus), budget)
assert all(a + b <= limit for a, b, limit in components)
total_millicores += budget[0]
total_mib += budget[1]
print(f"{env}: {total_millicores / 1000} CPU, {total_mib / 1024} GiB")
assert (total_millicores, total_mib) == ((18109300, 35973.25 * 1024) if prod else (39100, 82.25 * 1024))

connections = {
    "api": {"DATABASE_URL", "OPENSEARCH_URL", "REDIS_URL", "MEDIA_BUCKET", "STAGING_BUCKET"},
    "upload": {"STAGING_BUCKET"},
    "telemetry": {"REDIS_URL"},
    "worker-encode": {"DATABASE_URL", "MEDIA_BUCKET"},
    "worker-backup": {"DATABASE_URL", "MEDIA_BUCKET", "VAULT_BUCKET"},
    "worker-jobs": {"DATABASE_URL", "OPENSEARCH_URL", "REDIS_URL", "MEDIA_BUCKET",
                    "STAGING_BUCKET", "VAULT_BUCKET"},
}
for name, local in connections.items():
    expected = local | {"REGION", "PAIR_EPOCH", "ACTIVE_REGION", "MIRROR_REGION"}
    if name == "worker-jobs":
        expected.add("OPENSEARCH_INDEX_REPLICAS")
        if prod:
            expected.add("REPAIR_EXECUTOR_LIMIT")
    if name == "worker-backup" and prod:
        expected.update({"REPAIR_MAX_IN_FLIGHT", "REPAIR_MAX_VIDEOS_IN_FLIGHT", "REPAIR_MAX_OBJECTS_PER_VIDEO"})
    if prod:
        expected.update("MIRROR_" + key for key in local & {"DATABASE_URL", "MEDIA_BUCKET", "STAGING_BUCKET"})
    base = resource_spec(read_rendered("video-" + name), "Deployment")
    for suffix in (["", "-a", "-b", "-c"] if prod else [""]):
        chart = root / f"video-{name}-{env}{suffix}.yaml"
        objects = list(filter(None, yaml.safe_load_all(chart.read_text())))
        deployment = resource_spec(objects, "Deployment")
        pod = deployment["template"]["spec"]
        variables = {entry["name"]: entry for entry in pod["containers"][0]["env"]}
        assert variables.keys() == expected, (chart, variables.keys() ^ expected)
        if name == "worker-jobs":
            assert variables["OPENSEARCH_INDEX_REPLICAS"]["value"] == ("2" if prod else "0"), chart
        assert variables["REGION"]["value"] == (suffix[-1:] or "a"), chart
        if name == "api":
            assert pod["terminationGracePeriodSeconds"] >= 345, chart
        # Между регионами меняется только значение REGION.
        variables["REGION"]["value"] = "a"
        assert deployment == base, chart
