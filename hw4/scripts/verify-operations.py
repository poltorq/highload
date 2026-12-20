"""Извлекает схемы CRD и проверяет правила Prometheus."""

import json
import subprocess
import sys
from pathlib import Path

import yaml


class ManifestLoader(yaml.SafeLoader):
    pass


# Некоторые схемы Prometheus используют знак «=» в списке допустимых значений.
ManifestLoader.add_constructor("tag:yaml.org,2002:value", ManifestLoader.construct_scalar)


def read_manifests(files):
    for path in files:
        with path.open() as stream:
            yield from filter(None, yaml.load_all(stream, Loader=ManifestLoader))


def close_schema_objects(schema):
    # Запрещаем неизвестные поля в объектах с заданной структурой.
    # Словари и поля с preserve-unknown-fields сохраняют свои правила.
    if "properties" in schema and not schema.get("x-kubernetes-preserve-unknown-fields"):
        schema.setdefault("additionalProperties", False)
    for field in schema.get("properties", {}).values():
        close_schema_objects(field)
    for key in ("items", "additionalProperties"):
        nested = schema.get(key)
        if isinstance(nested, dict):
            close_schema_objects(nested)


def write_crd_schemas(output, files):
    configmap_schema, *crd_files = files
    object_metadata = json.loads(configmap_schema.read_text())["properties"]["metadata"]
    for obj in read_manifests(crd_files):
        if obj["kind"] != "CustomResourceDefinition":
            continue
        spec = obj["spec"]
        group = output / spec["group"]
        group.mkdir(parents=True, exist_ok=True)
        kind = spec["names"]["kind"].lower()
        for version in spec["versions"]:
            if version["served"]:
                schema = version["schema"]["openAPIV3Schema"]
                fields = schema["properties"]
                # Подставляем стандартную схему метаданных Kubernetes, если CRD оставляет их открытыми.
                fields.setdefault("apiVersion", {"type": "string"})
                fields.setdefault("kind", {"type": "string"})
                if not fields.get("metadata", {}).get("properties"):
                    fields["metadata"] = object_metadata
                close_schema_objects(schema)
                target = group / f"{kind}_{version['name']}.json"
                target.write_text(json.dumps(schema))


def check_prometheus_rules(output, directories):
    files = sorted(
        path
        for directory in directories
        for path in directory.rglob("*")
        if path.suffix in (".yaml", ".yml")
    )
    rules = [obj for obj in read_manifests(files) if obj["kind"] == "PrometheusRule"]
    if not rules:
        raise SystemExit("PrometheusRule не найден")
    for rule in rules:
        metadata = rule["metadata"]
        filename = f"{metadata.get('namespace', 'default')}-{metadata['name']}"
        target = output / f"{filename}-rules.yaml"
        target.write_text(yaml.safe_dump(rule["spec"]))
        subprocess.run(["promtool", "check", "rules", str(target)], check=True)


if __name__ == "__main__":
    command, output, *inputs = sys.argv[1:]
    actions = {"schemas": write_crd_schemas, "prometheus": check_prometheus_rules}
    actions[command](Path(output), list(map(Path, inputs)))
