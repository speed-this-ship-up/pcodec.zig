# Wraps `zig build` so that every run uses a fresh cache under tmp/ and
# leaves none behind. Nothing is written to the root of the repository.
#
#   make test            all tests
#   make build           the tool, the libraries and the header in $(PREFIX)
#   make check           what a change must pass before it is done
#   make ci              check, races, the reference and fuzzing, here and on a second machine
#   make help            every target

ZIG ?= zig
PREFIX ?= $(CURDIR)/tmp/zig-out
OPTIMIZE ?= ReleaseFast
# Fuzzing time per machine, in seconds.
FUZZ_SECONDS ?= 900
# The second machine of `make ci` (CI_REMOTE, CI_REMOTE_DIR, CI_REMOTE_ZIG)
# is a setting of this machine: tools/ci.sh reads it from .env, which is not
# committed; `make ci CI_REMOTE=` runs here only.

# $(call zig-build,<description>,<arguments of zig build>)
# One shell, so that the trap removes the cache however the build ends. The
# trap is installed only after mktemp has made the directory it removes.
define zig-build
	mkdir -p "$(CURDIR)/tmp" && \
	cache_dir=$$(mktemp -d "$(CURDIR)/tmp/XXXXXX-pcodec-zig-$(1)") && \
	trap 'status=$$?; rm -rf "$$cache_dir"; exit $$status' EXIT INT TERM && \
	mkdir -p "$$cache_dir/local" "$$cache_dir/global" && \
	ZIG_LOCAL_CACHE_DIR="$$cache_dir/local" \
	ZIG_GLOBAL_CACHE_DIR="$$cache_dir/global" \
	$(ZIG) build $(2)
endef

.PHONY: help build test test-pcodec test-pcodec-cli test-pcodec-c test-release \
	test-portable test-aarch64 test-cli test-race test-v4 test-cross fmt fmt-check check fuzz ci bench micro \
	ref-build difftest bench-compare bench-machine bench-threads

help:
	@sed -n 's/^## //p' $(MAKEFILE_LIST)

## build           build everything into $(PREFIX) (OPTIMIZE=ReleaseFast)
build:
	$(call zig-build,build,-Doptimize=$(OPTIMIZE) --prefix "$(PREFIX)")

## test            all tests, Debug
test:
	$(call zig-build,test,test --summary all --prefix "$$cache_dir/prefix")

## test-pcodec     the tests of the library
test-pcodec:
	$(call zig-build,pcodec,test-pcodec --summary all --prefix "$$cache_dir/prefix")

## test-pcodec-cli the tests of the command-line tool
test-pcodec-cli:
	$(call zig-build,pcodec-cli,test-pcodec-cli --summary all --prefix "$$cache_dir/prefix")

## test-pcodec-c   the C program that checks the header against the library
test-pcodec-c:
	$(call zig-build,pcodec-c,test-pcodec-c --summary all --prefix "$$cache_dir/prefix")

## test-release    all tests in ReleaseSafe and in ReleaseFast
test-release:
	$(call zig-build,test-safe,test -Doptimize=ReleaseSafe --summary all --prefix "$$cache_dir/prefix")
	$(call zig-build,test-fast,test -Doptimize=ReleaseFast --summary all --prefix "$$cache_dir/prefix")

## test-portable   all tests on the portable paths: Zig's own backend and no AVX2 on x86-64, a generic processor elsewhere
ifeq ($(shell uname -m),x86_64)
test-portable:
	$(call zig-build,test-nollvm,test -Dllvm=false --summary all --prefix "$$cache_dir/prefix")
	$(call zig-build,test-baseline,test -Dcpu=x86_64 --summary all --prefix "$$cache_dir/prefix")
else
# Zig's own backend is refused for AArch64 (see build.zig).
test-portable:
	$(call zig-build,test-generic,test -Dcpu=generic --summary all --prefix "$$cache_dir/prefix")
endif

## test-cli        the command-line tool end to end: exit codes, leftovers, pipes, permissions (needs build); once more for each processor level it carries a copy for and this processor runs
test-cli:
	tools/cli-test.sh "$(PREFIX)/bin/pcodec"
	for level in $$(sed -n 's/.*\.model = "\([a-z0-9_]*\)".*/\1/p' src/cpu_levels.zig); do \
		case "$$(PCODEC_CPU=$$level "$(PREFIX)/bin/pcodec" version 2>/dev/null)" in \
		*"($$level)") echo "== the copy for $$level"; PCODEC_CPU=$$level tools/cli-test.sh "$(PREFIX)/bin/pcodec" || exit 1 ;; \
		esac; \
	done

## test-v4         the copy for AVX-512 under Intel SDE in a container (needs SDE_DIR in .env, Docker, build)
test-v4:
	ZIG="$(ZIG)" tools/sde-test.sh

## test-cross      i386, armv7, s390x and Windows: the tests, and the tool writing this machine's bytes, under emulators in a container; macOS built only (needs build, Docker)
test-cross:
	ZIG="$(ZIG)" tools/cross-test.sh

## test-race       the tests of the threaded code under ThreadSanitizer
test-race:
	$(call zig-build,race,test-race --summary all --prefix "$$cache_dir/prefix")

## test-aarch64    compile everything for aarch64-linux (on an AArch64 host, `make test` runs there)
test-aarch64:
	$(call zig-build,aarch64,-Dtarget=aarch64-linux -Doptimize=ReleaseFast --prefix "$$cache_dir/prefix")

## fmt             format the sources
fmt:
	$(ZIG) fmt build.zig src tools/clickhouse

## fmt-check       fail if a source is not formatted
fmt-check:
	$(ZIG) fmt --check build.zig src tools/clickhouse

## check           fmt-check, test, test-release, test-portable, test-race, test-aarch64, build, test-cli
check: fmt-check test test-release test-portable test-race test-aarch64 build test-cli

## fuzz            every fuzz test for FUZZ_SECONDS, the corpus kept in tmp/fuzz/
fuzz:
	ZIG="$(ZIG)" tools/fuzz.sh $(FUZZ_SECONDS)

## ci              check, difftest and fuzz here and on CI_REMOTE of .env at the same time (needs Docker on both)
ci:
	ZIG="$(ZIG)" FUZZ_SECONDS=$(FUZZ_SECONDS) tools/ci.sh

## bench           speed and size on the synthetic datasets
bench:
	$(call zig-build,bench,bench -Doptimize=ReleaseFast --prefix "$$cache_dir/prefix")

## micro           the hot kernels, nanoseconds per number
micro:
	$(call zig-build,micro,micro -Doptimize=ReleaseFast --prefix "$$cache_dir/prefix")

## ref-build       build the reference implementation in a container (needs Docker)
ref-build:
	tools/rust-ref/run.sh build

## difftest        each implementation reads what the other writes (needs build, ref-build)
difftest:
	tools/difftest.sh

## bench-compare   speed and size against the reference on one processor (needs build, ref-build)
bench-compare:
	tools/bench-compare.sh

## bench-machine   the same with every processor loaded at once
bench-machine:
	BENCH_CPU=0-$$(( $$(getconf _NPROCESSORS_ONLN) - 1 )) tools/bench-compare.sh

## bench-threads   speed of the parallel compressor by the number of threads (needs build)
bench-threads:
	tools/bench-threads.sh
