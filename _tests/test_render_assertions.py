"""Unit tests for the static render assertions in render-assertions.py.

Run with: python3 -m unittest _tests/test_render_assertions.py -v
Requires PyYAML (pinned to pyyaml==6.0.2 in the test-render.sh venv).
"""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_SCRIPT = Path(__file__).with_name("render-assertions.py")
_spec = importlib.util.spec_from_file_location("render_assertions", _SCRIPT)
render_assertions = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(render_assertions)

GATEWAY_GROUP = "gateway.networking.k8s.io"


def gateway_doc(mode):
    listeners = [
        {"name": "tcp-9000", "port": 9000, "protocol": "TCP"},
        {"name": "http-80", "port": 80, "protocol": "HTTP"},
    ]
    if mode == "cert-manager":
        listeners.append({
            "name": "https-443", "port": 443, "protocol": "HTTPS",
            "tls": {
                "mode": "Terminate",
                "certificateRefs": [
                    {"group": "", "kind": "Secret", "name": "drycc-auto-tls"},
                ],
            },
        })
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "Gateway",
        "metadata": {"name": "drycc-gateway"},
        "spec": {
            "gatewayClassName": "eg",
            "allowedListeners": {"namespaces": {"from": "All"}},
            "listeners": listeners,
        },
    }


def listenerset_doc(mode):
    listeners = [
        {"name": "http-80-e2e-echo", "port": 80, "protocol": "HTTP",
         "hostname": "echo.example.test"},
    ]
    if mode == "cert-manager":
        listeners.append({
            "name": "https-443-e2e-echo", "port": 443, "protocol": "HTTPS",
            "hostname": "echo.example.test",
            "tls": {
                "mode": "Terminate",
                "certificateRefs": [
                    {"group": "", "kind": "Secret", "name": "drycc-auto-tls"},
                ],
            },
        })
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "ListenerSet",
        "metadata": {"name": "drycc-listenerset"},
        "spec": {
            "parentRef": {
                "group": GATEWAY_GROUP,
                "kind": "Gateway",
                "name": "drycc-gateway",
            },
            "listeners": listeners,
        },
    }


def httproute_doc(mode):
    parent_refs = [{
        "group": GATEWAY_GROUP,
        "kind": "ListenerSet",
        "name": "drycc-listenerset",
        "sectionName": "http-80-e2e-echo",
    }]
    if mode == "cert-manager":
        parent_refs.append({
            "group": GATEWAY_GROUP,
            "kind": "ListenerSet",
            "name": "drycc-listenerset",
            "sectionName": "https-443-e2e-echo",
        })
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "HTTPRoute",
        "metadata": {"name": "e2e-echo"},
        "spec": {
            "hostnames": ["echo.example.test"],
            "parentRefs": parent_refs,
            "rules": [{"backendRefs": [{"name": "e2e-echo", "port": 8080}]}],
        },
    }


def tcproute_doc():
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "TCPRoute",
        "metadata": {"name": "e2e-tcp"},
        "spec": {
            "parentRefs": [{
                "group": GATEWAY_GROUP,
                "kind": "Gateway",
                "name": "drycc-gateway",
                "sectionName": "tcp-9000",
            }],
            "rules": [{"backendRefs": [{"name": "e2e-tcp", "port": 9000}]}],
        },
    }


def certificate_doc():
    return {
        "apiVersion": "cert-manager.io/v1",
        "kind": "Certificate",
        "metadata": {"name": "drycc-auto-tls"},
        "spec": {
            "dnsNames": ["echo.example.test"],
            "issuerRef": {"kind": "Issuer", "name": "drycc-issuer"},
            "secretName": "drycc-auto-tls",
        },
    }


def issuer_doc():
    return {
        "apiVersion": "cert-manager.io/v1",
        "kind": "Issuer",
        "metadata": {"name": "drycc-issuer"},
        "spec": {"acme": {"server": "https://acme.example.test/directory"}},
    }


def render_docs(mode):
    docs = [gateway_doc(mode), listenerset_doc(mode),
            httproute_doc(mode), tcproute_doc()]
    if mode == "cert-manager":
        docs += [certificate_doc(), issuer_doc()]
    return docs


def render_yaml(mode):
    return "---\n".join(yaml.safe_dump(doc) for doc in render_docs(mode))


def load_yaml(text):
    return [doc for doc in yaml.safe_load_all(text) if doc]


class CheckRenderTests(unittest.TestCase):
    def check(self, mode, docs):
        return render_assertions.check_render(mode, docs)

    def test_valid_default_render_passes(self):
        self.assertEqual(self.check("default", load_yaml(render_yaml("default"))), [])

    def test_valid_cert_manager_render_passes(self):
        self.assertEqual(
            self.check("cert-manager", load_yaml(render_yaml("cert-manager"))), [])

    def test_bad_route_api_version_is_a_violation(self):
        docs = render_docs("default")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                doc["apiVersion"] = "gateway.networking.k8s.io/v1beta1"
        violations = self.check("default", docs)
        self.assertTrue(violations)
        self.assertTrue(any("apiVersion" in v for v in violations), violations)

    def test_listenerset_missing_parent_ref_is_a_violation(self):
        docs = render_docs("default")
        for doc in docs:
            if doc["kind"] == "ListenerSet":
                del doc["spec"]["parentRef"]
        violations = self.check("default", docs)
        self.assertTrue(violations)
        self.assertTrue(any("parentRef" in v for v in violations), violations)

    def test_httproute_wrong_section_name_is_a_violation(self):
        docs = render_docs("default")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                doc["spec"]["parentRefs"][0]["sectionName"] = "http-80-wrong"
        violations = self.check("default", docs)
        self.assertTrue(violations)
        self.assertTrue(any("sectionName" in v for v in violations), violations)

    def test_httproute_missing_section_name_is_a_violation(self):
        docs = render_docs("default")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                del doc["spec"]["parentRefs"][0]["sectionName"]
        violations = self.check("default", docs)
        self.assertTrue(violations)
        self.assertTrue(any("sectionName" in v for v in violations), violations)

    def test_cert_manager_render_missing_certificate_is_a_violation(self):
        docs = [doc for doc in render_docs("cert-manager")
                if doc["kind"] != "Certificate"]
        violations = self.check("cert-manager", docs)
        self.assertTrue(violations)
        self.assertTrue(any("Certificate" in v for v in violations), violations)

    def test_default_render_with_certificate_is_a_violation(self):
        docs = render_docs("default") + [certificate_doc(), issuer_doc()]
        violations = self.check("default", docs)
        self.assertTrue(violations)

    def test_cert_manager_render_missing_https_listener_is_a_violation(self):
        docs = render_docs("cert-manager")
        for doc in docs:
            if doc["kind"] == "Gateway":
                doc["spec"]["listeners"] = [
                    listener for listener in doc["spec"]["listeners"]
                    if listener["name"] != "https-443"
                ]
        violations = self.check("cert-manager", docs)
        self.assertTrue(violations)

    def gateway_https_listener(self, docs):
        for doc in docs:
            if doc["kind"] == "Gateway":
                for listener in doc["spec"]["listeners"]:
                    if listener["name"] == "https-443":
                        return listener
        self.fail("no Gateway https-443 listener in fixture")

    def test_gateway_https_listener_missing_tls_is_a_violation(self):
        docs = render_docs("cert-manager")
        del self.gateway_https_listener(docs)["tls"]
        violations = self.check("cert-manager", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("Gateway/" in v and "https-443" in v and "tls" in v
                for v in violations), violations)

    def test_gateway_https_listener_wrong_cert_ref_is_a_violation(self):
        docs = render_docs("cert-manager")
        listener = self.gateway_https_listener(docs)
        listener["tls"]["certificateRefs"] = [
            {"group": "", "kind": "Secret", "name": "wrong-secret"},
        ]
        violations = self.check("cert-manager", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("Gateway/" in v and "certificateRefs" in v
                and "drycc-auto-tls" in v for v in violations), violations)

    def test_gateway_https_listener_wrong_tls_mode_is_a_violation(self):
        docs = render_docs("cert-manager")
        self.gateway_https_listener(docs)["tls"]["mode"] = "Passthrough"
        violations = self.check("cert-manager", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("Gateway/" in v and "tls.mode" in v for v in violations),
            violations)


class CommandLineTests(unittest.TestCase):
    def run_script(self, mode, text):
        with tempfile.NamedTemporaryFile(
                "w", suffix=".yaml", delete=False) as handle:
            handle.write(text)
            path = handle.name
        try:
            return subprocess.run(
                [sys.executable, str(_SCRIPT), "--mode", mode, path],
                capture_output=True, text=True, check=False)
        finally:
            Path(path).unlink()

    def test_valid_render_exits_zero(self):
        result = self.run_script("default", render_yaml("default"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_broken_render_exits_one_with_one_violation_per_line(self):
        docs = render_docs("default")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                doc["apiVersion"] = "gateway.networking.k8s.io/v1beta1"
        text = "---\n".join(yaml.safe_dump(doc) for doc in docs)
        result = self.run_script("default", text)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        self.assertTrue(lines)
        self.assertTrue(any("apiVersion" in line for line in lines), lines)


if __name__ == "__main__":
    unittest.main()
