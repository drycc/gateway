#!/usr/bin/env python3
"""Static render assertions for the Drycc gateway chart.

Usage: render-assertions.py --mode self-signed|acme|external <rendered.yaml>

Standard library only. The CI exec agent has python3 but no venv/ensurepip or
PyPI access, so this gate must not depend on PyYAML. Helm's output for this
chart is a small, regular YAML subset (maps, lists, scalars); the assertions
split documents and inspect indentation-aware blocks instead of running a full
parser.

Prints one violation per line and exits 1 if any; exits 0 otherwise.
"""

import argparse
import re
import sys

GATEWAY_GROUP = "gateway.networking.k8s.io"
ROUTE_API_VERSION = "gateway.networking.k8s.io/v1"
GATEWAY_NAME = "drycc-gateway"
LISTENERSET_NAME = "drycc-listenerset"
CERTIFICATE_NAME = "drycc-tls"
ISSUER_NAME = "drycc-issuer"
HTTP_APP = "e2e-echo"
REDIRECT_NAME = HTTP_APP + "-https-redirect"
HTTP_HOSTNAME = "echo.example.test"
TCP_APP = "e2e-tcp"
TCP_SECTION = "tcp-9000"
MODES = ("self-signed", "acme", "external")


def _indent(line):
    return len(line) - len(line.lstrip(" "))


def _documents(text):
    return [chunk for chunk in re.split(r"(?m)^---\s*$", text)
            if chunk.strip()]


def _top(doc, key):
    match = re.search(r"(?m)^%s:\s*(\S+)\s*$" % re.escape(key), doc)
    if match is None:
        return None
    return match.group(1).strip("\"'")


def _field(text, key):
    if text is None:
        return None
    match = re.search(r"(?m)^\s*(?:-\s*)?%s:\s*(\S+)\s*$" % re.escape(key),
                      text)
    if match is None:
        return None
    return match.group(1).strip("\"'")


def _metadata_name(doc):
    match = re.search(r"(?ms)^metadata:\s*\n(.*?)(?=^\S|\Z)", doc)
    if match is None:
        return None
    inner = re.search(r"(?m)^  name:\s*(\S+)\s*$", match.group(1))
    if inner is None:
        return None
    return inner.group(1).strip("\"'")


def _block(doc, header, indent):
    """Return the indented lines under a mapping key, or None."""
    lines = doc.splitlines()
    for index, line in enumerate(lines):
        if _indent(line) != indent or not re.match(header, line):
            continue
        collected = []
        for following in lines[index + 1:]:
            if not following.strip():
                collected.append(following)
                continue
            if _indent(following) <= indent:
                break
            collected.append(following)
        return "\n".join(collected)
    return None


def _list_block(doc, header, indent):
    """Return a list block under a mapping key, including the list markers."""
    lines = doc.splitlines()
    for index, line in enumerate(lines):
        if _indent(line) != indent or not re.match(header, line):
            continue
        collected = []
        for following in lines[index + 1:]:
            if not following.strip():
                collected.append(following)
                continue
            if _indent(following) < indent:
                break
            if (_indent(following) == indent
                    and not following.lstrip().startswith("- ")):
                break
            collected.append(following)
        return "\n".join(collected)
    return None


def _items(block, indent):
    items = []
    current = None
    if block is None:
        return items
    for line in block.splitlines():
        if not line.strip():
            if current is not None:
                current.append(line)
            continue
        if _indent(line) == indent and line.lstrip().startswith("- "):
            if current is not None:
                items.append("\n".join(current))
            current = [line]
        elif current is not None:
            current.append(line)
    if current is not None:
        items.append("\n".join(current))
    return items


def _item_name(item):
    match = re.match(r"^\s*-\s*name:\s*(\S+)", item)
    if match is None:
        return None
    return match.group(1).strip("\"'")


def _select(docs, kind, name=None):
    return [doc for doc in docs
            if _top(doc, "kind") == kind
            and (name is None or _metadata_name(doc) == name)]


def _one(docs, kind, name, violations):
    found = _select(docs, kind, name)
    if len(found) != 1:
        violations.append(
            "%s/%s: expected exactly one document, found %d"
            % (kind, name, len(found)))
        return None
    return found[0]


def _listener_map(doc, violations, label):
    block = _list_block(doc, r"^  listeners:", 2)
    if block is None:
        violations.append("%s: missing listeners" % label)
        return {}
    listeners = {}
    for item in _items(block, 2):
        name = _item_name(item)
        if name is None:
            violations.append("%s: listener without a name" % label)
            continue
        listeners[name] = item
    return listeners


def _check_https_listener(item, label, violations):
    if _field(item, "protocol") != "HTTPS":
        violations.append("%s: protocol must be 'HTTPS'" % label)
    # An HTTPS listener without TLS is marked Invalid per-listener by Envoy
    # Gateway; it must carry the platform certificate.
    if _field(item, "mode") != "Terminate":
        violations.append(
            "%s: tls.mode must be 'Terminate', got %r"
            % (label, _field(item, "mode")))
    if not re.search(r"(?m)^\s*name:\s*%s\s*$" % re.escape(CERTIFICATE_NAME),
                     item):
        violations.append(
            "%s: tls.certificateRefs must reference %s"
            % (label, CERTIFICATE_NAME))


def _check_gateway(docs, violations):
    gateway = _one(docs, "Gateway", GATEWAY_NAME, violations)
    if gateway is None:
        return
    if _field(gateway, "gatewayClassName") != "eg":
        violations.append(
            "Gateway/%s: gatewayClassName must be 'eg', got %r"
            % (GATEWAY_NAME, _field(gateway, "gatewayClassName")))
    allowed = _block(gateway, r"^  allowedListeners:", 2)
    if _field(allowed, "from") != "All":
        violations.append(
            "Gateway/%s: allowedListeners.namespaces.from must be 'All', got %r"
            % (GATEWAY_NAME, _field(allowed, "from")))
    listeners = _listener_map(gateway, violations, "Gateway/%s" % GATEWAY_NAME)
    if "http-80" not in listeners:
        violations.append("Gateway/%s: missing http-80 listener" % GATEWAY_NAME)
    if "https-443" not in listeners:
        violations.append(
            "Gateway/%s: missing https-443 listener" % GATEWAY_NAME)
    else:
        _check_https_listener(listeners["https-443"],
                              "Gateway/%s https-443" % GATEWAY_NAME,
                              violations)


def _check_listenerset(docs, violations):
    listenerset = _one(docs, "ListenerSet", LISTENERSET_NAME, violations)
    if listenerset is None:
        return
    parent = _block(listenerset, r"^  parentRef:", 2)
    if (_field(parent, "group") != GATEWAY_GROUP
            or _field(parent, "kind") != "Gateway"
            or _field(parent, "name") != GATEWAY_NAME):
        violations.append(
            "ListenerSet/%s: parentRef must target Gateway/%s in group %s"
            % (LISTENERSET_NAME, GATEWAY_NAME, GATEWAY_GROUP))
    listeners = _listener_map(listenerset, violations,
                              "ListenerSet/%s" % LISTENERSET_NAME)
    http_name = "http-80-%s" % HTTP_APP
    https_name = "https-443-%s" % HTTP_APP
    if http_name not in listeners:
        violations.append(
            "ListenerSet/%s: missing %s listener" % (LISTENERSET_NAME, http_name))
    if https_name not in listeners:
        violations.append(
            "ListenerSet/%s: missing %s listener"
            % (LISTENERSET_NAME, https_name))
    else:
        _check_https_listener(
            listeners[https_name],
            "ListenerSet/%s %s" % (LISTENERSET_NAME, https_name),
            violations)


def _check_parent_refs(route, expected_kind, expected_name, sections, label,
                       violations):
    block = _list_block(route, r"^  parentRefs:", 2)
    items = _items(block, 2)
    if not items:
        violations.append("%s: missing parentRefs" % label)
        return
    found_sections = set()
    for item in items:
        if (_field(item, "group") != GATEWAY_GROUP
                or _field(item, "kind") != expected_kind
                or _field(item, "name") != expected_name):
            violations.append(
                "%s: parentRef must target %s/%s in group %s"
                % (label, expected_kind, expected_name, GATEWAY_GROUP))
        section = _field(item, "sectionName")
        found_sections.add(section)
        if section not in sections:
            violations.append(
                "%s: parentRef sectionName must be one of %s, got %r"
                % (label, sorted(sections), section))
    for section in sections:
        if section not in found_sections:
            violations.append(
                "%s: missing parentRef with sectionName %s" % (label, section))


def _check_redirect_route(docs, violations):
    redirect = _one(docs, "HTTPRoute", REDIRECT_NAME, violations)
    if redirect is None:
        return
    label = "HTTPRoute/%s" % REDIRECT_NAME
    _check_parent_refs(redirect, "ListenerSet", LISTENERSET_NAME,
                       {"http-80-%s" % HTTP_APP}, label, violations)
    if "backendRefs" in redirect:
        violations.append(
            "%s: must not carry backendRefs (redirect only)" % label)
    if not re.search(r"(?m)^\s*(?:-\s*)?type:\s*RequestRedirect\s*$",
                     redirect):
        violations.append("%s: missing RequestRedirect filter" % label)
    if not re.search(r"(?m)^\s*scheme:\s*https\s*$", redirect):
        violations.append("%s: RequestRedirect scheme must be 'https'" % label)
    if not re.search(r"(?m)^\s*statusCode:\s*301\s*$", redirect):
        violations.append("%s: RequestRedirect statusCode must be 301" % label)
    if not re.search(r"(?m)^\s*port:\s*443\s*$", redirect):
        violations.append("%s: RequestRedirect port must be 443" % label)


def _check_routes(docs, violations):
    http_route = _one(docs, "HTTPRoute", HTTP_APP, violations)
    if http_route is not None:
        _check_parent_refs(http_route, "ListenerSet", LISTENERSET_NAME,
                           {"https-443-%s" % HTTP_APP},
                           "HTTPRoute/%s" % HTTP_APP, violations)
        if "backendRefs" not in http_route:
            violations.append(
                "HTTPRoute/%s: missing backendRefs" % HTTP_APP)
    _check_redirect_route(docs, violations)
    tcp_route = _one(docs, "TCPRoute", TCP_APP, violations)
    if tcp_route is not None:
        _check_parent_refs(tcp_route, "Gateway", GATEWAY_NAME, {TCP_SECTION},
                           "TCPRoute/%s" % TCP_APP, violations)


def _hostnames(docs):
    names = set()
    for route in _select(docs, "HTTPRoute"):
        block = _list_block(route, r"^  hostnames:", 2)
        for item in _items(block, 2):
            value = re.sub(r"^\s*-\s*", "", item.splitlines()[0]).strip("\"'")
            if value:
                names.add(value)
    return names


def _check_tls(mode, docs, violations):
    if mode == "external":
        for kind in ("Certificate", "Issuer"):
            if _select(docs, kind):
                violations.append(
                    "%s: external mode must not render cert-manager resources"
                    % kind)
        return
    certificate = _one(docs, "Certificate", CERTIFICATE_NAME, violations)
    if certificate is not None:
        dns_block = _list_block(certificate, r"^  dnsNames:", 2)
        dns_names = set()
        for item in _items(dns_block, 2):
            value = re.sub(r"^\s*-\s*", "", item.splitlines()[0]).strip("\"'")
            if value:
                dns_names.add(value)
        for hostname in sorted(_hostnames(docs) | {HTTP_HOSTNAME}):
            if hostname not in dns_names:
                violations.append(
                    "Certificate/%s: dnsNames missing hostname %s"
                    % (CERTIFICATE_NAME, hostname))
        issuer_ref = _block(certificate, r"^  issuerRef:", 2)
        if (_field(issuer_ref, "kind") != "Issuer"
                or _field(issuer_ref, "name") != ISSUER_NAME):
            violations.append(
                "Certificate/%s: issuerRef must target Issuer/%s"
                % (CERTIFICATE_NAME, ISSUER_NAME))
    issuer = _one(docs, "Issuer", ISSUER_NAME, violations)
    if issuer is None:
        return
    spec = _block(issuer, r"^spec:", 0) or ""
    has_acme = re.search(r"(?m)^  acme:", spec) is not None
    has_self_signed = re.search(r"(?m)^  selfSigned:", spec) is not None
    if mode == "acme":
        if not has_acme:
            violations.append(
                "Issuer/%s: acme mode requires an acme block" % ISSUER_NAME)
        if has_self_signed:
            violations.append(
                "Issuer/%s: acme mode must not render selfSigned" % ISSUER_NAME)
    else:
        if not has_self_signed:
            violations.append(
                "Issuer/%s: self-signed mode requires selfSigned: {}"
                % ISSUER_NAME)
        if has_acme:
            violations.append(
                "Issuer/%s: self-signed mode must not render acme"
                % ISSUER_NAME)


def check_render(mode, text):
    """Return a list of violation strings for a rendered helm output."""
    violations = []
    if mode not in MODES:
        return ["unknown mode %r; expected one of %s" % (mode, sorted(MODES))]
    docs = _documents(text)
    for doc in docs:
        kind = _top(doc, "kind") or ""
        if kind.endswith("Route") and _top(doc, "apiVersion") != ROUTE_API_VERSION:
            violations.append(
                "%s/%s: apiVersion must be %s, got %r"
                % (kind, _metadata_name(doc), ROUTE_API_VERSION,
                   _top(doc, "apiVersion")))
    _check_gateway(docs, violations)
    _check_listenerset(docs, violations)
    _check_routes(docs, violations)
    _check_tls(mode, docs, violations)
    return violations


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", required=True, choices=MODES)
    parser.add_argument("rendered", help="path to the helm template output")
    args = parser.parse_args(argv)
    with open(args.rendered, encoding="utf-8") as handle:
        violations = check_render(args.mode, handle.read())
    for violation in violations:
        print(violation)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())