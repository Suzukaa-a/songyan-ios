SHELL := /bin/bash

.PHONY: help fast test extended release structure ime-tests fixtures grammar-window lint format clean build-simulator build-device prune-scratch sim-stage sim-log sim-state sim-layout sim-probe sim-perf s0-probe s0-quickjs script-tests rimebridge-tests benchmark

help:
	@echo "Targets:"
	@echo "  fast             ProjectStructure, Swift packages and offline iOS probes (what CI runs)"
	@echo "  test             Alias of fast"
	@echo "  extended         fast + native harnesses + Debug simulator/device builds"
	@echo "  release          extended + installed RimeKit check + Release builds (output under CI_OUTPUT_ROOT, default .local/ci)"
	@echo "  structure        ProjectStructure tests only"
	@echo "  ime-tests        Standalone C++20 songyan_ime host test suite (no librime needed)"
	@echo "  fixtures         Built-in package schema and fixture static validator"
	@echo "  grammar-window   Plain and ASan+UBSan grammar-window bounds harness (no librime needed)"
	@echo "  lint             swift-format --strict, shellcheck and ruff on tracked sources"
	@echo "  format           Rewrite Swift sources with swift-format and apply ruff fixes"
	@echo "  clean            Remove Swift package .build directories and .local/ci"
	@echo "  build-simulator  Unsigned Debug generic simulator COMPILE CHECK only (no entitlements; not runnable, use sim-stage)"
	@echo "  build-device     Unsigned Debug generic device build"
	@echo "  sim-stage        Build Debug (ad-hoc signed, App Group entitlements), install on dedicated Songyan-Dev simulator"
	@echo "  sim-log          Stream extension/app logs from the dev simulator (LAST=2m to dump)"
	@echo "  sim-state        Print Debug state snapshots (phase/layout/latency/memory) as JSON"
	@echo "  sim-layout       Force keyboard layout on the dev simulator: make sim-layout LAYOUT=merged14|merged18|phone9|qwerty26|clear"
	@echo "  sim-probe        Toggle a Debug keyboard probe: make sim-probe PROBE=touch STATE=on|off"
	@echo "  s0-probe         Keyboard-extension S0 measurements (context lengths, Keychain, network, memory, in-extension QuickJS cost); S0_STEP=quickjs|device|device-log|serve|setup|launch|drive|fixture|collect|stop"
	@echo "  s0-quickjs       QuickJS cold start, footprint and memory-limit sweep in a plain simulator process; --library-out builds the archive a probe build links"
	@echo "  script-tests     Run the shared script contract and execution cases in an iOS simulator (XCTest)"
	@echo "  rimebridge-tests Run the RimeBridge Swift package tests in an iOS simulator (XCTest)"
	@echo "  benchmark        Release XCTest/XCUITest keyboard performance tests (DEBUG.md)"
	@echo "  sim-perf         typing runs native performance tests; cold prints engine-ready timings (DEBUG.md)"
	@echo "  prune-scratch    Remove .scratch entries older than 7 days"

fast:
	Tools/CI/ci.sh fast

test: fast

extended:
	Tools/CI/ci.sh extended

release:
	Tools/CI/ci.sh release

structure:
	python3 -m unittest discover -s Tests/ProjectStructure -p 'test_*.py' -v

ime-tests:
	Tools/CI/ci.sh ime-tests

fixtures:
	Tools/CI/ci.sh fixtures

grammar-window:
	Tools/CI/ci.sh grammar-window

lint:
	Tools/CI/ci.sh lint

format:
	Tools/CI/ci.sh format

# Build caches only; engine prefixes and other .local inputs are kept.
clean:
	rm -rf Packages/*/.build .local/ci

prune-scratch:
	Tools/CI/scripts/prune-scratch.sh

build-simulator:
	Tools/CI/scripts/build-app.sh Debug simulator

build-device:
	Tools/CI/scripts/build-app.sh Debug device

sim-stage:
	Tools/CI/scripts/sim-stage.sh

sim-log:
	Tools/CI/scripts/sim-log.sh $(if $(LAST),--last $(LAST)) $(CATEGORY)

sim-state:
	Tools/CI/scripts/sim-state.sh

sim-layout:
	@test -n "$(LAYOUT)" || { echo "LAYOUT is required" >&2; exit 64; }
	Tools/CI/scripts/sim-layout.sh $(LAYOUT)

sim-probe:
	@test -n "$(PROBE)" || { echo "PROBE is required (touch)" >&2; exit 64; }
	Tools/CI/scripts/sim-probe.sh $(PROBE) $(or $(STATE),on)

sim-perf:
	Tools/CI/scripts/sim-perf.sh $(or $(MODE),typing) $(ARG)

s0-probe:
	Tools/CI/scripts/s0-probe.sh $(or $(S0_STEP),run)

s0-quickjs:
	Tools/CI/scripts/s0-quickjs-probe.py

script-tests:
	Tools/CI/scripts/script-tests.sh

rimebridge-tests:
	Tools/CI/scripts/rimebridge-tests.sh

benchmark:
	Tools/CI/scripts/sim-benchmark.sh
