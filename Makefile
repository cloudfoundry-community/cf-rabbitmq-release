# cf-rabbitmq-release — build automation
#
# Targets call uv-run python scripts in ./scripts/ (no file extension).
# Pass VERSION= to stamp a dev-release version, e.g. `make dev-release VERSION=4.2.0`.

VERSION ?=

.DEFAULT_GOAL := help

.PHONY: help download-blobs upload-blobs dev-release

help: ## Show this help
	@awk 'BEGIN { \
		FS = ":.*##"; \
		printf "\n\033[1mcf-rabbitmq-release\033[0m\n\nUsage:\n  make \033[36m<target>\033[0m [VERSION=x.y.z]\n\nTargets:\n"; \
	} \
	/^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2 } \
	END { print "" }' $(MAKEFILE_LIST)

download-blobs: ## Fetch upstream blobs and record them with bosh add-blob
	@uv run --script scripts/download-blobs

upload-blobs: ## Upload recorded blobs to the final blobstore
	@uv run --script scripts/upload-blobs

dev-release: ## Create a dev release tarball (VERSION= optional)
	@VERSION="$(VERSION)" uv run --script scripts/dev-release
