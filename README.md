# Drycc Gateway

[![Build Status](https://woodpecker.drycc.dev/api/badges/drycc/gateway/status.svg)](https://woodpecker.drycc.dev/drycc/gateway)

Drycc (pronounced DAY-iss) Workflow is an open source Platform as a Service (PaaS) that adds a developer-friendly layer to any [Kubernetes](http://kubernetes.io) cluster, making it easy to deploy and manage applications on your own servers.

## Prerequisites

- Kubernetes 1.34+ (Envoy Gateway v1.10 compatibility baseline)
- Helm 4.0+
- Gateway API standard channel v1.6+ (installed by the workflow installer)
- Envoy Gateway as the GatewayClass implementation (GatewayNamespace mode)

## Description

Drycc Gateway is a gateway chart that integrates cert-manager. All routes
use the Gateway API GA `v1` apiVersions; the data plane is provided by
Envoy Gateway, which provisions one Envoy proxy per Gateway in the
Gateway's own namespace.
