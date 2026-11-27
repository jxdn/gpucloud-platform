.PHONY: workspace lint test

workspace:
	./scripts/workspace.sh

lint:
	shellcheck scripts/*.sh

test: lint
