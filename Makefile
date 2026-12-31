# Spam pipeline test targets.
#
#   make spam-test-ci    Mocked tests; no Docker daemon or root required.
#   make spam-test-live  Read-only checks against the live mail host.
#                        There are no opt-in disruptive write checks:
#                        do not set SPAM_TEST_BAYES or SPAM_TEST_E2E
#                        expecting them to work (removed from the script).

.PHONY: help spam-test-ci spam-test-live

help: ## Show available spam pipeline test targets
	@echo "make spam-test-ci   - mocked CI tests (no Docker daemon/root needed)"
	@echo "make spam-test-live - read-only live checks on the mail host"

spam-test-ci: ## Run mocked spam pipeline tests (safe anywhere)
	bash tests/spam_pipeline_test.sh ci

spam-test-live: ## Run read-only spam pipeline checks on the live mail host
	bash tests/spam_pipeline_test.sh live
