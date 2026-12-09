SWIFT ?= swift
# The Command Line Tools toolchain on the local Macs lacks the SwiftUI macro
# plugins that the macOS 27 SDK property wrappers require. When the bundled
# macOS 26 SDK is present, build against it; Xcode toolchains ignore this.
SWIFT_SDK := $(shell p=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk; test -d "$$p" && echo "$$p")
ifneq ($(SWIFT_SDK),)
SWIFT_ENV := SDKROOT=$(SWIFT_SDK)
endif
REVMUX ?= revmux
APP_BUNDLE := dist/Agent Questions.app
# The release tags are made by CI (ci-main.yml), so the version comes from git,
# not from a number kept by hand in the sources: v0.2.1 -> 0.2.1, and a build
# between tags reads like 0.2.1-3-gabc1234.
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null | sed 's/^v//')
INSTALL_BIN_DIR ?= $(HOME)/.local/bin
INSTALL_APPLICATIONS_DIR ?= $(HOME)/Applications

.DEFAULT_GOAL := help
.PHONY: help build app install run test test-skill check local-check verify-local-check test-local-check review-config proto-app version

version:
	@echo "$(or $(VERSION),0.0.0-dev)"

help:
	@printf '%s\n' 'make build         Build the CLI and SwiftUI app' \
		'make app           Assemble and ad hoc sign the macOS app' \
		'make install       Install the CLI and app for the current user' \
		'make run           Open the app' \
		'make test          Run the CLI smoke checks' \
		'make test-skill    Validate the shared agent skill contract' \
		'make check         Check the CLI and signed app bundle' \
		'make local-check   Run make check on this Mac and record the pass for CI' \
		'make verify-local-check  Check that HEAD carries a passing local record' \
		'make review-config Print the resolved RevMux configuration' \
		'make version       Print the version a build would get from git'

build:
	$(SWIFT_ENV) $(SWIFT) build

app: build
	plutil -lint Resources/Info.plist
	xmllint --noout Resources/AgentQuestions.sdef
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	cp "$$($(SWIFT) build --show-bin-path)/AgentQuestions" "$(APP_BUNDLE)/Contents/MacOS/"
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	plutil -replace CFBundleShortVersionString -string "$(or $(VERSION),0.0.0-dev)" "$(APP_BUNDLE)/Contents/Info.plist"
	cp Resources/AgentQuestions.sdef "$(APP_BUNDLE)/Contents/Resources/AgentQuestions.sdef"
	codesign --force --sign - "$(APP_BUNDLE)"

install: app
	mkdir -p "$(INSTALL_BIN_DIR)" "$(INSTALL_APPLICATIONS_DIR)"
	cp "$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/agent-questions" "$(INSTALL_BIN_DIR)/agent-questions"
	ditto "$(APP_BUNDLE)" "$(INSTALL_APPLICATIONS_DIR)/Agent Questions.app"
	codesign --verify --strict "$(INSTALL_APPLICATIONS_DIR)/Agent Questions.app"
	@printf 'CLI: %s\nApp: %s\n' \
		"$(INSTALL_BIN_DIR)/agent-questions" \
		"$(INSTALL_APPLICATIONS_DIR)/Agent Questions.app"

run: app
	open "$(APP_BUNDLE)"

# One-command acceptance battery: opens the signed app with the synthetic
# 30-question fixture and waits for the submission. The CLI prints the session
# id and the output path; a quit mid-battery is resumed with
# `agent-questions resume <id>`.
# Battery: N ?= 30 questions (make acceptance N=5 for a short run).
N ?= 30
acceptance: app
	$(SWIFT_ENV) $(SWIFT) build --show-bin-path >/dev/null
	@mkdir -p "$(HOME)/.config/AgentQuestions"
	# battery fixture outside the checkout: first N questions, fresh session id
	python3 -c "import json,uuid,os; home=os.environ['HOME']; d=json.load(open('$(CURDIR)/Examples/acceptance-30.json')); d['questions']=d['questions'][:$(N)]; d['session_id']=str(uuid.uuid4()); json.dump(d, open(home+'/.config/AgentQuestions/battery.json','w'), ensure_ascii=False, indent=2)"
	"$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/agent-questions" run \
		--input "$(HOME)/.config/AgentQuestions/battery.json" \
		--output "$(HOME)/Desktop/agent-questions-acceptance.json" \
		--timeout 5400
	@printf 'Acceptance result: %s\n' "$(HOME)/Desktop/agent-questions-acceptance.json"

PROTO_APP_BUNDLE := dist/Prototype.app

proto-app: build
	plutil -lint Resources/Prototype-Info.plist
	mkdir -p "$(PROTO_APP_BUNDLE)/Contents/MacOS"
	cp "$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/agent-questions-prototype" "$(PROTO_APP_BUNDLE)/Contents/MacOS/"
	cp Resources/Prototype-Info.plist "$(PROTO_APP_BUNDLE)/Contents/Info.plist"
	codesign --force --sign - "$(PROTO_APP_BUNDLE)"

test: app test-skill
	@set -eu; \
		cli="$$($(SWIFT) build --show-bin-path)/agent-questions"; \
		version="$$(plutil -extract CFBundleShortVersionString raw "$(APP_BUNDLE)/Contents/Info.plist")"; \
		"$$cli" --help | grep -F 'Usage: agent-questions'; \
		test "$$(AGENT_QUESTIONS_APP_BUNDLE="$(APP_BUNDLE)" "$$cli" --version)" = "agent-questions $$version"; \
	$(SWIFT_ENV) $(SWIFT) run AgentQuestionsTestRunner; \
	$(SWIFT_ENV) $(SWIFT) run AgentQuestionsAppTestRunner; \
		exit_code=0; "$$cli" unknown >/dev/null 2>&1 || exit_code=$$?; \
		test "$$exit_code" -eq 64; \
	scripts/integration-test.sh "$$cli"

test-skill:
	scripts/skill-contract-test.sh

check: app test test-local-check
	codesign --verify --strict --verbose=2 "$(APP_BUNDLE)"

# The checks run here, on a Mac; CI only verifies the record (see README).
# Shared scripts from vinitu/github-workflows local-check/ (v1.2.0).
local-check:
	scripts/local-check/local-check.sh make check

verify-local-check:
	scripts/local-check/verify-local-check.sh HEAD

test-local-check:
	scripts/local-check/local-check-test.sh

review-config:
	@$(REVMUX) config
