"""Unit tests for the static render assertions in render-assertions.py.

Run with: python3 -m unittest _tests/test_render_assertions.py -v

Standard library only. The fixtures are serialized with a tiny local YAML
writer so the tests exercise the same text path as `helm template`, without
depending on PyYAML.
"""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

_SCRIPT = Path(__file__).with_name("render-assertions.py")
_spec = importlib.util.spec_from_file_location("render_assertions", _SCRIPT)
render_assertions = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(render_assertions)

GATEWAY_GROUP = "gateway.networking.k8s.io"


def _scalar(value):
    if value is True:
        return "true"
    if value is False:
        return "false"
    if value is None:
        return "null"
    if value == "":
        return '""'
    return str(value)


def to_yaml(value, indent=0):
    """Serialize the simple dict/list/scalar fixtures as YAML."""
    pad = " " * indent
    if isinstance(value, dict):
        if not value:
            return pad + "{}"
        lines = []
        for key, val in value.items():
            if isinstance(val, dict):
                if not val:
                    lines.append("%s%s: {}" % (pad, key))
                else:
                    lines.append("%s%s:" % (pad, key))
                    lines.append(to_yaml(val, indent + 2))
            elif isinstance(val, list):
                if not val:
                    lines.append("%s%s: []" % (pad, key))
                else:
                    lines.append("%s%s:" % (pad, key))
                    lines.append(to_yaml(val, indent))
            else:
                lines.append("%s%s: %s" % (pad, key, _scalar(val)))
        return "\n".join(lines)
    if isinstance(value, list):
        if not value:
            return pad + "[]"
        lines = []
        for item in value:
            if isinstance(item, dict):
                sub = to_yaml(item, indent + 2).splitlines()
                lines.append("%s- %s" % (pad, sub[0].strip()))
                lines.extend(sub[1:])
            elif isinstance(item, list):
                lines.append("%s-" % pad)
                lines.append(to_yaml(item, indent + 2))
            else:
                lines.append("%s- %s" % (pad, _scalar(item)))
        return "\n".join(lines)
    return pad + _scalar(value)


def gateway_doc():
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "Gateway",
        "metadata": {"name": "drycc-gateway"},
        "spec": {
            "gatewayClassName": "eg",
            "allowedListeners": {"namespaces": {"from": "All"}},
            "listeners": [
                {"name": "tcp-9000", "port": 9000, "protocol": "TCP"},
                {"name": "http-80", "port": 80, "protocol": "HTTP"},
                {
                    "name": "https-443", "port": 443, "protocol": "HTTPS",
                    "tls": {
                        "mode": "Terminate",
                        "certificateRefs": [
                            {
                                "group": "",
                                "kind": "Secret",
                                "name": "drycc-tls",
                            },
                        ],
                    },
                },
            ],
        },
    }


def listenerset_doc():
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
            "listeners": [
                {
                    "name": "http-80-e2e-echo", "port": 80, "protocol": "HTTP",
                    "hostname": "echo.example.test",
                },
                {
                    "name": "https-443-e2e-echo", "port": 443,
                    "protocol": "HTTPS",
                    "hostname": "echo.example.test",
                    "tls": {
                        "mode": "Terminate",
                        "certificateRefs": [
                            {
                                "group": "",
                                "kind": "Secret",
                                "name": "drycc-tls",
                            },
                        ],
                    },
                },
            ],
        },
    }


def httproute_doc():
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "HTTPRoute",
        "metadata": {"name": "e2e-echo"},
        "spec": {
            "hostnames": ["echo.example.test"],
            "parentRefs": [{
                "group": GATEWAY_GROUP,
                "kind": "ListenerSet",
                "name": "drycc-listenerset",
                "sectionName": "https-443-e2e-echo",
            }],
            "rules": [{"backendRefs": [{"name": "e2e-echo", "port": 8080}]}],
        },
    }


def redirect_route_doc():
    return {
        "apiVersion": "gateway.networking.k8s.io/v1",
        "kind": "HTTPRoute",
        "metadata": {"name": "e2e-echo-https-redirect"},
        "spec": {
            "hostnames": ["echo.example.test"],
            "parentRefs": [{
                "group": GATEWAY_GROUP,
                "kind": "ListenerSet",
                "name": "drycc-listenerset",
                "sectionName": "http-80-e2e-echo",
            }],
            "rules": [{
                "filters": [{
                    "type": "RequestRedirect",
                    "requestRedirect": {
                        "port": 443,
                        "scheme": "https",
                        "statusCode": 301,
                    },
                }],
            }],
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
        "metadata": {"name": "drycc-tls"},
        "spec": {
            "dnsNames": ["echo.example.test"],
            "issuerRef": {"kind": "Issuer", "name": "drycc-issuer"},
            "secretName": "drycc-tls",
        },
    }


def issuer_doc(mode):
    if mode == "acme":
        return {
            "apiVersion": "cert-manager.io/v1",
            "kind": "Issuer",
            "metadata": {"name": "drycc-issuer"},
            "spec": {"acme": {"server": "https://acme.example.test/directory"}},
        }
    return {
        "apiVersion": "cert-manager.io/v1",
        "kind": "Issuer",
        "metadata": {"name": "drycc-issuer"},
        "spec": {"selfSigned": {}},
    }


def render_docs(mode):
    docs = [
        gateway_doc(),
        listenerset_doc(),
        httproute_doc(),
        redirect_route_doc(),
        tcproute_doc(),
    ]
    if mode != "external":
        docs += [certificate_doc(), issuer_doc(mode)]
    return docs


def render_yaml(mode):
    return "\n---\n".join(to_yaml(doc) for doc in render_docs(mode))


class CheckRenderTests(unittest.TestCase):
    def check(self, mode, docs):
        return render_assertions.check_render(
            mode, "\n---\n".join(to_yaml(doc) for doc in docs))

    def test_valid_self_signed_render_passes(self):
        self.assertEqual(
            self.check("self-signed", render_docs("self-signed")), [])

    def test_valid_acme_render_passes(self):
        self.assertEqual(self.check("acme", render_docs("acme")), [])

    def test_valid_external_render_passes(self):
        self.assertEqual(
            self.check("external", render_docs("external")), [])

    def test_bad_route_api_version_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                doc["apiVersion"] = "gateway.networking.k8s.io/v1beta1"
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("apiVersion" in v for v in violations), violations)

    def test_listenerset_missing_parent_ref_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "ListenerSet":
                del doc["spec"]["parentRef"]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("parentRef" in v for v in violations), violations)

    def test_service_route_attached_to_http_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "HTTPRoute" and doc["metadata"]["name"] == "e2e-echo":
                doc["spec"]["parentRefs"][0]["sectionName"] = "http-80-e2e-echo"
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("sectionName" in v for v in violations), violations)

    def test_service_route_missing_section_name_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "HTTPRoute" and doc["metadata"]["name"] == "e2e-echo":
                del doc["spec"]["parentRefs"][0]["sectionName"]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("sectionName" in v for v in violations), violations)

    def test_missing_redirect_route_is_a_violation(self):
        docs = [doc for doc in render_docs("self-signed")
                if doc["metadata"]["name"] != "e2e-echo-https-redirect"]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("https-redirect" in v for v in violations), violations)

    def test_redirect_route_with_backend_refs_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["metadata"]["name"] == "e2e-echo-https-redirect":
                doc["spec"]["rules"][0]["backendRefs"] = [
                    {"name": "e2e-echo", "port": 8080},
                ]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("backendRefs" in v for v in violations), violations)

    def test_redirect_route_wrong_section_name_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["metadata"]["name"] == "e2e-echo-https-redirect":
                doc["spec"]["parentRefs"][0]["sectionName"] = "https-443-e2e-echo"
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("sectionName" in v for v in violations), violations)

    def test_redirect_route_missing_redirect_filter_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["metadata"]["name"] == "e2e-echo-https-redirect":
                doc["spec"]["rules"] = [{}]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("RequestRedirect" in v for v in violations), violations)

    def test_redirect_route_wrong_scheme_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["metadata"]["name"] == "e2e-echo-https-redirect":
                doc["spec"]["rules"][0]["filters"][0]["requestRedirect"][
                    "scheme"] = "http"
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("scheme" in v for v in violations), violations)

    def test_certificate_missing_is_a_violation(self):
        docs = [doc for doc in render_docs("self-signed")
                if doc["kind"] != "Certificate"]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("Certificate" in v for v in violations), violations)

    def test_acme_issuer_in_self_signed_mode_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "Issuer":
                doc["spec"] = {"acme": {"server": "https://x/directory"}}
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(any("selfSigned" in v for v in violations), violations)

    def test_external_mode_with_certificate_is_a_violation(self):
        docs = render_docs("external") + [certificate_doc(), issuer_doc("self-signed")]
        violations = self.check("external", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("must not render cert-manager resources" in v
                for v in violations), violations)

    def test_self_signed_issuer_in_acme_mode_is_a_violation(self):
        docs = render_docs("acme")
        for doc in docs:
            if doc["kind"] == "Issuer":
                doc["spec"] = {"selfSigned": {}}
        violations = self.check("acme", docs)
        self.assertTrue(violations)
        self.assertTrue(any("acme" in v for v in violations), violations)

    def test_missing_gateway_https_listener_is_a_violation(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "Gateway":
                doc["spec"]["listeners"] = [
                    listener for listener in doc["spec"]["listeners"]
                    if listener["name"] != "https-443"
                ]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)

    def gateway_https_listener(self, docs):
        for doc in docs:
            if doc["kind"] == "Gateway":
                for listener in doc["spec"]["listeners"]:
                    if listener["name"] == "https-443":
                        return listener
        self.fail("no Gateway https-443 listener in fixture")

    def test_gateway_https_listener_missing_tls_is_a_violation(self):
        docs = render_docs("self-signed")
        del self.gateway_https_listener(docs)["tls"]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("Gateway/" in v and "https-443" in v and "tls" in v
                for v in violations), violations)

    def test_gateway_https_listener_wrong_cert_ref_is_a_violation(self):
        docs = render_docs("self-signed")
        listener = self.gateway_https_listener(docs)
        listener["tls"]["certificateRefs"] = [
            {"group": "", "kind": "Secret", "name": "wrong-secret"},
        ]
        violations = self.check("self-signed", docs)
        self.assertTrue(violations)
        self.assertTrue(
            any("Gateway/" in v and "certificateRefs" in v
                and "drycc-tls" in v for v in violations), violations)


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
        result = self.run_script("self-signed", render_yaml("self-signed"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_broken_render_exits_one_with_one_violation_per_line(self):
        docs = render_docs("self-signed")
        for doc in docs:
            if doc["kind"] == "HTTPRoute":
                doc["apiVersion"] = "gateway.networking.k8s.io/v1beta1"
        text = "\n---\n".join(to_yaml(doc) for doc in docs)
        result = self.run_script("self-signed", text)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        self.assertTrue(lines)
        self.assertTrue(any("apiVersion" in line for line in lines), lines)


if __name__ == "__main__":
    unittest.main()