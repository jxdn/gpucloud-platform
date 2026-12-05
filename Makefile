.PHONY: workspace lint test dev-up dev-down e2e e2e-llamacpp e2e-pods demo trust-ca

SCRIPTS := $(wildcard scripts/*.sh) $(wildcard scripts/lib/*.sh) $(wildcard deploy/*.sh) $(wildcard deploy/compose/*.sh) $(wildcard deploy/kubernetes/*.sh)

workspace:
	./scripts/workspace.sh

lint:
	shellcheck -x $(SCRIPTS)

test: lint
	@for f in $(SCRIPTS); do bash -n "$$f" || exit 1; done
	python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' scripts/lib/wsprobe.py

# Local dev environment (spec 09 §11.3, doc 11 §2.5). LOCAL=1 builds the images
# and hubctl from the sibling repos (the default while versions.env says dev).
dev-up:
	./scripts/dev-up.sh

dev-down:
	./scripts/dev-down.sh

# The acceptance test against a running dev-up (spec 09 §11.4, doc 10 AUTH-11).
e2e:
	./scripts/e2e.sh

# The same flow with llama.cpp on CPU and a real model (15 min, not in CI).
e2e-llamacpp:
	./scripts/e2e-llamacpp.sh

# GPU pods (spec 13) on the dev cluster with fake GPUs, against a running dev-up.
e2e-pods:
	./scripts/e2e-pods.sh

# dev-up, e2e, then dev-down; KEEP=1 keeps the environment running. The
# environment is removed even when e2e fails, and the e2e result is kept.
demo:
	./scripts/dev-up.sh
	@status=0; ./scripts/e2e.sh || status=$$?; \
	if [ "$(KEEP)" != 1 ]; then ./scripts/dev-down.sh; fi; \
	exit $$status

# Trust the dev CA (.dev/ca.pem) in the macOS login keychain, so browsers stop
# warning about https://localhost:8443. macOS asks for your password: run it
# yourself, scripts never do. Undo in Keychain Access ("Caddy Local Authority").
trust-ca:
	@test -s .dev/ca.pem || { echo "no .dev/ca.pem: run make dev-up first" >&2; exit 1; }
	security add-trusted-cert -r trustRoot -k "$$HOME/Library/Keychains/login.keychain-db" .dev/ca.pem
