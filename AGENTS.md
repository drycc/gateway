# Drycc Gateway — Agent Instructions

> Component of the Drycc Workflow platform. `../workflow/AGENTS.md` defines
> the platform-wide rules — Language, commit format, design and test
> discipline, the Controller API contract, CI-injected build variables
> (DEV_REGISTRY/CODENAME), and the integration architecture — and they
> apply in full here. This file adds only the rules specific to this
> repository; update it in the same commit that changes them.

## Project

Gateway chart that integrates cert-manager. All routes use the Gateway
API GA `v1` apiVersions; the data plane is provided by Envoy Gateway,
which provisions one Envoy proxy per Gateway in the Gateway's own
namespace.

## Build and Test

- `make test-render` — chart rendering assertions
- `make test-e2e`, `make test-e2e-extended` — kind-based suites for the
  `core` and `extended` profiles
