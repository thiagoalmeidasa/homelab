#!/usr/bin/env python3
"""Render the Copier app template in both modes and register the results.

Used by .github/workflows/copier-validate.yaml to prove the template renders
into a tree that flate can build:
- ci-sample/ci-sample: component dir "app", namespace.yaml generated
- ci-other/ci-apps: component dir "ci-other", no namespace.yaml
"""

import os
import sys

import yaml
from copier import run_copy

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class KustomizationDumper(yaml.SafeDumper):
    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


def render(app_name, namespace):
    component_dir = "app" if namespace == app_name else app_name
    target = os.path.join(ROOT, "kubernetes", "apps", namespace)
    run_copy(
        os.path.join(ROOT, "templates", "app"),
        target,
        data={"app_name": app_name, "namespace": namespace},
        overwrite=True,
    )
    expected = [os.path.join(component_dir, "ks.yaml")]
    if namespace == app_name:
        expected.append("namespace.yaml")
        assert os.path.exists(os.path.join(target, "namespace.yaml")), \
            f"{target}: namespace.yaml missing"
    else:
        assert not os.path.exists(os.path.join(target, "namespace.yaml")), \
            f"{target}: namespace.yaml must not exist when namespace != app_name"
    for rel in expected + [
        os.path.join(component_dir, "app", "helmrelease.yaml"),
        os.path.join(component_dir, "app", "kustomization.yaml"),
        os.path.join(component_dir, "app", "pvc.yaml"),
    ]:
        assert os.path.exists(os.path.join(target, rel)), f"{target}: {rel} missing"

    kustomization = os.path.join(target, "kustomization.yaml")
    doc = {}
    if os.path.exists(kustomization):
        with open(kustomization, encoding="utf-8") as fh:
            doc = yaml.safe_load(fh) or {}
    doc["apiVersion"] = "kustomize.config.k8s.io/v1beta1"
    doc["kind"] = "Kustomization"
    resources = list(doc.get("resources") or [])
    if namespace == app_name:
        resources = ["./namespace.yaml"] + resources
    resources.append(f"./{component_dir}/ks.yaml")
    doc["resources"] = list(dict.fromkeys(resources))
    with open(kustomization, "w", encoding="utf-8") as fh:
        fh.write("---\n")
        yaml.dump(doc, fh, Dumper=KustomizationDumper, default_flow_style=False, sort_keys=False)


if __name__ == "__main__":
    render("ci-sample", "ci-sample")
    render("ci-other", "ci-apps")
    print("Rendered and registered both modes", file=sys.stderr)
