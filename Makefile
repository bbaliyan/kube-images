# SPDX-License-Identifier: Apache-2.0
# Every check lives here. The CI workflow only sets up the environment and
# calls a target, so a run on a laptop matches a run on GitHub.
#
# Run inside the kube-devenv image. Platform values arrive as Make variables:
#   BASE_REF  commit the branch started from; empty skips commit-messages

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c

CHECKS    ?= /usr/share/kube-devenv/checks
DEVBOX_ROLE := kube-devbox/ansible/roles/devbox_common
SCRIPTS   := $(wildcard scripts/*.sh) $(wildcard kube-node/scripts/*.sh) $(wildcard kube-node/packer/*/*.sh) $(wildcard kube-devbox/packer/*/*.sh) $(wildcard kube-devbox/scripts/*.sh) $(wildcard kube-devbox/tests/*.sh) $(wildcard kube-node/tests/*.sh) $(DEVBOX_ROLE)/files/devbox-firewall-apply $(DEVBOX_ROLE)/files/devbox-tailscale-up $(wildcard .devcontainer/*.sh) .githooks/pre-commit
BASE_REF  ?= $(shell git rev-parse --verify --quiet origin/main)

# This repo has no DCO, so commits need no Signed-off-by line.
export REQUIRE_SIGNOFF := 0

.PHONY: test-commit test-fast hooks fmt lint-scripts lint-yaml lint-ansible \
	lint-pipelines validate validate-devbox test-devbox test-devbox-container test-prune test-image \
	test-selinux-integration test-seccomp update-seccomp secrets commit-messages

test-commit: test-fast lint-scripts lint-yaml lint-ansible lint-pipelines validate test-devbox test-prune test-image commit-messages

test-fast: fmt secrets

hooks:
	git config core.hooksPath .githooks

fmt:
	packer fmt -check -recursive kube-node/packer kube-node/tests kube-devbox/packer kube-devbox/tests
	tofu fmt -check -recursive kube-node/packer/proxmox/seed

lint-scripts:
	bash -n $(SCRIPTS)
	shellcheck -S warning $(SCRIPTS)

lint-yaml:
	yamllint --strict .

lint-ansible:
	ansible-lint kube-node/ansible/
	ansible-lint -c kube-devbox/.ansible-lint kube-devbox/ansible/
	python3 -I kube-node/tests/ansible-args.py kube-node/ansible kube-devbox/ansible

lint-pipelines:
	$(CHECKS)/pipeline-lint.sh .
	tests/check-gitlab-ci.sh

# Fixture variables stand in for the real ones, so no cloud access is needed.
validate: validate-packer-proxmox validate-packer-aws validate-seed validate-devbox

# Packer reads the key file at validate time, so give it a throwaway one.
validate-packer-proxmox:
	rm -f /tmp/validate-key /tmp/validate-key.pub
	ssh-keygen -q -t ed25519 -N '' -f /tmp/validate-key
	cd kube-node/packer/proxmox && packer init . && packer validate 		-var-file=$(CURDIR)/kube-node/tests/proxmox.pkrvars.hcl -var ssh_private_key_file=/tmp/validate-key .

# The AWS template reads no credentials at validate time, so the fixture is enough.
validate-packer-aws:
	cd kube-node/packer/aws && packer init . && packer validate -var-file=$(CURDIR)/kube-node/tests/aws.pkrvars.hcl .

# The dev box template needs no cloud access either. It makes its own throwaway key.
validate-devbox:
	rm -f /tmp/validate-devbox-key /tmp/validate-devbox-key.pub
	ssh-keygen -q -t ed25519 -N '' -f /tmp/validate-devbox-key
	cd kube-devbox/packer/proxmox && packer init . && packer validate -var-file=$(CURDIR)/kube-devbox/tests/proxmox.pkrvars.hcl -var ssh_private_key_file=/tmp/validate-devbox-key .

# Needs Go, which kube-devenv does not hold, so it is not part of test-commit.
# Each run covers the architecture of its host.
test-seccomp:
	cd kube-node/tests/seccomp && go vet ./... && test -z "$$(gofmt -l .)" && go test -count=1 ./...

update-seccomp:
	cd kube-node/tests/seccomp && go test -count=1 ./... -update

# Needs a Docker daemon. Run it on a host with Docker.
test-selinux-integration:
	bash kube-node/tests/selinux-label.sh

# The prune scripts, against stand-in aws and curl commands.
test-prune:
	bash kube-node/tests/prune-images.sh

# image.sh against stand-in curl, tofu, packer, ssh and login commands.
test-image:
	bash kube-node/tests/image.sh

# Role checks and acceptance script tests that need no Docker daemon. The container test skips itself where
# there is none (inside kube-devenv), so run test-devbox-container on a Docker host.
test-devbox:
	bash kube-devbox/tests/role-static.sh
	bash kube-devbox/tests/role-container.sh
	bash kube-devbox/tests/acceptance.sh

test-devbox-container:
	DEVBOX_REQUIRE_DOCKER=1 bash kube-devbox/tests/role-container.sh

validate-seed:
	rm -rf /tmp/validate-seed && cp -r kube-node/packer/proxmox/seed /tmp/validate-seed
	cd /tmp/validate-seed && tofu init -backend=false -input=false && tofu validate

secrets:
	$(CHECKS)/secrets.sh .

commit-messages:
	$(CHECKS)/commit-messages.sh "$(BASE_REF)"
