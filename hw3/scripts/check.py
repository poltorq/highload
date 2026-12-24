"""Сверка манифестов с таблицами REPLICAS и REQUESTS."""
import json
import sys
from pathlib import Path

import yaml

root = Path(sys.argv[1])
env = sys.argv[2]
prod = env == "prod"


def read(name):
    with (root / f"{name}-{env}.yaml").open() as stream:
        loader = yaml.BaseLoader if name == "monitoring" else yaml.SafeLoader
        return [obj for obj in yaml.load_all(stream, Loader=loader) if obj]


def one(objects, kind):
    matches = [obj for obj in objects if obj["kind"] == kind]
    assert len(matches) == 1, (kind, len(matches))
    return matches[0]["spec"]


def requests(container):
    values = container["resources"]["requests"]
    cpu = str(values["cpu"])
    mem = values["memory"]
    return (int(cpu[:-1]) if cpu.endswith("m") else int(cpu) * 1000,
            int(mem[:-2]) * {"Gi": 1024, "Mi": 1}[mem[-2:]])


cpu = memory = 0
for name, minimum, maximum in [
    ("api", 99, 120), ("upload", 42, 54), ("telemetry", 42, 54),
    ("worker-encode", 543, 543), ("worker-backup", 240, 240), ("worker-jobs", 6, 6)
]:
    docs = read("video-" + name)
    deployment = one(docs, "Deployment")
    pod = deployment["template"]
    assert pod["metadata"]["annotations"]["sidecar.istio.io/nativeSidecar"] == "true"
    assert pod["metadata"]["annotations"]["sidecar.istio.io/proxyCPU"] == "100m"
    assert pod["metadata"]["annotations"]["sidecar.istio.io/proxyMemory"] == "128Mi"
    if prod and name in ("worker-encode", "worker-backup"):
        tolerations = pod["spec"]["tolerations"]
        assert {entry["key"] for entry in tolerations} == {
            "node.kubernetes.io/not-ready", "node.kubernetes.io/unreachable"
        }
        assert all(entry["tolerationSeconds"] == 60 for entry in tolerations)
    app = pod["spec"]["containers"][0]
    for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
        assert probe in app, (name, probe)
    if name == "upload":
        assert requests(app)[1] == 8192 and app["resources"]["limits"]["memory"] == "12Gi"
    if name == "worker-jobs":
        assert requests(app)[1] == 4096 and app["resources"]["limits"]["memory"] == "6Gi"
    if prod:
        pdb = one(docs, "PodDisruptionBudget")
        assert pdb["unhealthyPodEvictionPolicy"] == "AlwaysAllow"
        assert pdb["selector"] == deployment["selector"]
        assert pdb["maxUnavailable"] == {"worker-encode": 20, "worker-backup": 6}.get(name, 1)
        assert pod["spec"]["topologySpreadConstraints"][0]["maxSkew"] == 1
    if prod and minimum != maximum:
        hpa = one(docs, "HorizontalPodAutoscaler")
        assert (hpa["minReplicas"], hpa["maxReplicas"]) == (minimum, maximum), name
        assert "replicas" not in deployment
        assert hpa["metrics"][0]["containerResource"]["target"]["averageUtilization"] == 70
    else:
        assert deployment["replicas"] == (maximum if prod else 1), name
        assert not any(d["kind"] == "HorizontalPodAutoscaler" for d in docs)
    cores, mib = requests(pod["spec"]["containers"][0])
    count = maximum + int(name == "api") if prod else 1
    cpu += count * (cores + 100)
    memory += count * (mib + 128)

for name, replicas in [("istiod", 2), ("gateway", 4)]:
    docs = read(name)
    assert not any(d["kind"] == "HorizontalPodAutoscaler" for d in docs)
    deployment = one(docs, "Deployment")
    count = deployment["replicas"]
    assert count == (replicas if prod else 1)
    template = deployment["template"]
    if name == "gateway":
        service = one(docs, "Service")
        assert service["type"] == ("LoadBalancer" if prod else "ClusterIP")
        if prod:
            assert [port["port"] for port in service["ports"]] == [443]
            annotations = next(obj for obj in docs if obj["kind"] == "Service")["metadata"]["annotations"]
            assert annotations["service.beta.kubernetes.io/aws-load-balancer-type"] == "nlb"
            assert annotations["service.beta.kubernetes.io/aws-load-balancer-scheme"] == "internet-facing"
            config = json.loads(template["metadata"]["annotations"]["proxy.istio.io/config"])
            assert config["terminationDrainDuration"] == "340s"
            assert template["spec"]["terminationGracePeriodSeconds"] == 360
            assert one(docs, "PodDisruptionBudget")["maxUnavailable"] == 1
    cores, mib = requests(template["spec"]["containers"][0])
    cpu += count * cores
    memory += count * mib

docs = read("monitoring")
crds = {d["metadata"]["name"] for d in docs if d["kind"] == "CustomResourceDefinition"}
for kind in ("prometheuses", "servicemonitors", "podmonitors", "prometheusrules"):
    assert f"{kind}.monitoring.coreos.com" in crds, kind
operator = one(docs, "Deployment")["template"]["spec"]["containers"][0]
assert "operator" in operator["image"]
prom = one(docs, "Prometheus")
pvc = prom["storage"]["volumeClaimTemplate"]["spec"]
assert pvc["storageClassName"] == "ebs-gp3"
assert pvc["resources"]["requests"]["storage"] == ("100Gi" if prod else "10Gi")
budget = (2000, 8192) if prod else (500, 1024)
assert all(a + b <= limit for a, b, limit in zip(requests(operator), requests(prom), budget))
cpu += budget[0]
memory += budget[1]
print(f"{env}: {cpu / 1000} CPU, {memory / 1024} GiB")
assert (cpu, memory) == ((18109300, 35973.25 * 1024) if prod else (39100, 82.25 * 1024))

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
    if prod and name == "worker-backup":
        expected.update({"REPAIR_MAX_IN_FLIGHT", "REPAIR_MAX_VIDEOS_IN_FLIGHT", "REPAIR_MAX_OBJECTS_PER_VIDEO"})
    if prod:
        expected.update("MIRROR_" + key for key in local & {"DATABASE_URL", "MEDIA_BUCKET", "STAGING_BUCKET"})
    base = one(read("video-" + name), "Deployment")
    for suffix in (["", "-a", "-b", "-c"] if prod else [""]):
        chart = root / f"video-{name}-{env}{suffix}.yaml"
        objects = list(filter(None, yaml.safe_load_all(chart.read_text())))
        deployment = one(objects, "Deployment")
        pod = deployment["template"]["spec"]
        variables = {entry["name"]: entry for entry in pod["containers"][0]["env"]}
        assert variables.keys() == expected, (chart, variables.keys() ^ expected)
        if name == "worker-jobs":
            assert variables["OPENSEARCH_INDEX_REPLICAS"]["value"] == ("2" if prod else "0"), chart
            if prod:
                assert variables["REPAIR_EXECUTOR_LIMIT"]["value"] == "120", chart
        if prod and name == "worker-backup":
            assert {key: variables[key]["value"] for key in (
                "REPAIR_MAX_IN_FLIGHT", "REPAIR_MAX_VIDEOS_IN_FLIGHT", "REPAIR_MAX_OBJECTS_PER_VIDEO"
            )} == {
                "REPAIR_MAX_IN_FLIGHT": "512", "REPAIR_MAX_VIDEOS_IN_FLIGHT": "16",
                "REPAIR_MAX_OBJECTS_PER_VIDEO": "32"
            }, chart
        assert variables["REGION"]["value"] == (suffix[-1:] or "a"), chart
        if name == "api":
            assert pod["terminationGracePeriodSeconds"] >= 345, chart
        # Между регионами меняется только значение REGION.
        variables["REGION"]["value"] = "a"
        assert deployment == base, chart
