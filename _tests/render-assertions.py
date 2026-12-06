#!/usr/bin/env python3
"""Static render assertions for the Drycc gateway chart.

Usage: render-assertions.py --mode default|cert-manager <rendered.yaml>

Parses every YAML document of a `helm template` render and checks the
Gateway API wiring the e2e design depends on. Prints one violation per
line and exits 1 if any assertion fails; exits 0 otherwise.

Requires PyYAML (pinned to pyyaml==6.0.2; see _tests/README.md).
"""

import argparse
import sys

import yaml

GATEWAY_GROUP = "gateway.networking.k8s.io"
ROUTE_API_VERSION = "gateway.networking.k8s.io/v1"
GATEWAY_NAME = "drycc-gateway"
LISTENERSET_NAME = "drycc-listenerset"
CERTIFICATE_NAME = "drycc-auto-tls"
ISSUER_NAME = "drycc-issuer"
HTTP_APP = "e2e-echo"
HTTP_HOSTNAME = "echo.example.test"
TCP_APP = "e2e-tcp"
TCP_SECTION = "tcp-9000"


def _select(docs, kind, name=None):
    return [doc for doc in docs
            if doc.get("kind") == kind
            and (name is None
                 or (doc.get("metadata") or {}).get("name") == name)]


def _one(docs, kind, name, violations):
    found = _select(docs, kind, name)
    if len(found) != 1:
        violations.append(
            "%s/%s: expected exactly one document, found %d"
            % (kind, name, len(found)))
        return None
    return found[0]


def _listeners(doc):
    return {listener.get("name"): listener
            for listener in (doc.get("spec") or {}).get("listeners") or []}


def _check_gateway(mode, docs, violations):
    gateway = _one(docs, "Gateway", GATEWAY_NAME, violations)
    if gateway is None:
        return
    spec = gateway.get("spec") or {}
    if spec.get("gatewayClassName") != "eg":
        violations.append(
            "Gateway/%s: gatewayClassName must be 'eg', got %r"
            % (GATEWAY_NAME, spec.get("gatewayClassName")))
    allowed = ((spec.get("allowedListeners") or {}).get("namespaces") or {})
    if allowed.get("from") != "All":
        violations.append(
            "Gateway/%s: allowedListeners.namespaces.from must be 'All', got %r"
            % (GATEWAY_NAME, allowed.get("from")))
    listeners = _listeners(gateway)
    if "http-80" not in listeners:
        violations.append("Gateway/%s: missing http-80 listener" % GATEWAY_NAME)
    if mode == "cert-manager":
        if "https-443" not in listeners:
            violations.append(
                "Gateway/%s: missing https-443 listener in cert-manager mode"
                % GATEWAY_NAME)
        else:
            # An HTTPS listener without TLS is marked Invalid per-listener by
            # Envoy Gateway; it must carry the same certificate as the
            # ListenerSet's HTTPS listener.
            tls = listeners["https-443"].get("tls") or {}
            if tls.get("mode") != "Terminate":
                violations.append(
                    "Gateway/%s: https-443 tls.mode must be 'Terminate', got %r"
                    % (GATEWAY_NAME, tls.get("mode")))
            refs = tls.get("certificateRefs") or []
            if not any(ref.get("name") == CERTIFICATE_NAME for ref in refs):
                violations.append(
                    "Gateway/%s: https-443 tls.certificateRefs must reference %s"
                    % (GATEWAY_NAME, CERTIFICATE_NAME))
    if mode == "default" and "https-443" in listeners:
        violations.append(
            "Gateway/%s: https-443 listener must not render in default mode"
            % GATEWAY_NAME)


def _check_listenerset(mode, docs, violations):
    listenerset = _one(docs, "ListenerSet", LISTENERSET_NAME, violations)
    if listenerset is None:
        return
    spec = listenerset.get("spec") or {}
    parent = spec.get("parentRef") or {}
    if (parent.get("group") != GATEWAY_GROUP
            or parent.get("kind") != "Gateway"
            or parent.get("name") != GATEWAY_NAME):
        violations.append(
            "ListenerSet/%s: parentRef must target Gateway/%s in group %s, got %r"
            % (LISTENERSET_NAME, GATEWAY_NAME, GATEWAY_GROUP, parent))
    listeners = _listeners(listenerset)
    http_name = "http-80-%s" % HTTP_APP
    https_name = "https-443-%s" % HTTP_APP
    if http_name not in listeners:
        violations.append(
            "ListenerSet/%s: missing %s listener" % (LISTENERSET_NAME, http_name))
    if mode == "cert-manager":
        if https_name not in listeners:
            violations.append(
                "ListenerSet/%s: missing %s listener in cert-manager mode"
                % (LISTENERSET_NAME, https_name))
        else:
            tls = listeners[https_name].get("tls") or {}
            refs = tls.get("certificateRefs") or []
            if not any(ref.get("name") == CERTIFICATE_NAME for ref in refs):
                violations.append(
                    "ListenerSet/%s: %s tls.certificateRefs must reference %s"
                    % (LISTENERSET_NAME, https_name, CERTIFICATE_NAME))
    elif https_name in listeners:
        violations.append(
            "ListenerSet/%s: %s listener must not render in default mode"
            % (LISTENERSET_NAME, https_name))


def _check_parent_refs(route, expected_kind, expected_name, sections, label,
                       violations):
    parents = (route.get("spec") or {}).get("parentRefs") or []
    if not parents:
        violations.append("%s: missing parentRefs" % label)
        return
    found_sections = set()
    for parent in parents:
        if (parent.get("group") != GATEWAY_GROUP
                or parent.get("kind") != expected_kind
                or parent.get("name") != expected_name):
            violations.append(
                "%s: parentRef must target %s/%s in group %s, got %r"
                % (label, expected_kind, expected_name, GATEWAY_GROUP, parent))
        section = parent.get("sectionName")
        found_sections.add(section)
        if section not in sections:
            violations.append(
                "%s: parentRef sectionName must be one of %s, got %r"
                % (label, sorted(sections), section))
    for section in sections:
        if section not in found_sections:
            violations.append(
                "%s: missing parentRef with sectionName %s" % (label, section))


def _check_routes(mode, docs, violations):
    http_route = _one(docs, "HTTPRoute", HTTP_APP, violations)
    if http_route is not None:
        sections = {"http-80-%s" % HTTP_APP}
        if mode == "cert-manager":
            sections.add("https-443-%s" % HTTP_APP)
        _check_parent_refs(http_route, "ListenerSet", LISTENERSET_NAME,
                           sections, "HTTPRoute/%s" % HTTP_APP, violations)
    tcp_route = _one(docs, "TCPRoute", TCP_APP, violations)
    if tcp_route is not None:
        _check_parent_refs(tcp_route, "Gateway", GATEWAY_NAME, {TCP_SECTION},
                           "TCPRoute/%s" % TCP_APP, violations)


def _check_cert_manager(mode, docs, violations):
    if mode == "default":
        for doc in docs:
            if doc.get("kind") in ("Certificate", "Issuer"):
                violations.append(
                    "%s/%s: must not render in default mode"
                    % (doc.get("kind"),
                       (doc.get("metadata") or {}).get("name")))
        return
    certificate = _one(docs, "Certificate", CERTIFICATE_NAME, violations)
    if certificate is not None:
        spec = certificate.get("spec") or {}
        dns_names = spec.get("dnsNames") or []
        hostnames = {HTTP_HOSTNAME}
        for route in _select(docs, "HTTPRoute"):
            hostnames.update((route.get("spec") or {}).get("hostnames") or [])
        for hostname in sorted(hostnames):
            if hostname not in dns_names:
                violations.append(
                    "Certificate/%s: dnsNames missing hostname %s"
                    % (CERTIFICATE_NAME, hostname))
        issuer_ref = spec.get("issuerRef") or {}
        if (issuer_ref.get("kind") != "Issuer"
                or issuer_ref.get("name") != ISSUER_NAME):
            violations.append(
                "Certificate/%s: issuerRef must target Issuer/%s, got %r"
                % (CERTIFICATE_NAME, ISSUER_NAME, issuer_ref))
    _one(docs, "Issuer", ISSUER_NAME, violations)


def check_render(mode, docs):
    """Return a list of violation strings for a parsed helm render."""
    violations = []
    for doc in docs:
        kind = doc.get("kind") or ""
        if isinstance(kind, str) and kind.endswith("Route"):
            if doc.get("apiVersion") != ROUTE_API_VERSION:
                violations.append(
                    "%s/%s: apiVersion must be %s, got %r"
                    % (kind, (doc.get("metadata") or {}).get("name"),
                       ROUTE_API_VERSION, doc.get("apiVersion")))
    _check_gateway(mode, docs, violations)
    _check_listenerset(mode, docs, violations)
    _check_routes(mode, docs, violations)
    _check_cert_manager(mode, docs, violations)
    return violations


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", required=True,
                        choices=("default", "cert-manager"))
    parser.add_argument("rendered", help="path to the helm template output")
    args = parser.parse_args(argv)
    with open(args.rendered, encoding="utf-8") as handle:
        docs = [doc for doc in yaml.safe_load_all(handle) if doc]
    violations = check_render(args.mode, docs)
    for violation in violations:
        print(violation)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
