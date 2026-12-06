.PHONY: test-render test-e2e test-e2e-extended

test-render:
	_tests/test-render.sh

test-e2e: _tests/gateway-e2e.sh _tests/e2e_lib.sh
	PROFILE=core _tests/gateway-e2e.sh

test-e2e-extended: _tests/gateway-e2e.sh _tests/e2e_lib.sh
	PROFILE=extended _tests/gateway-e2e.sh
