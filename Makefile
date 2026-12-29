# SPDX-License-Identifier: Apache-2.0
PREFIX ?= /usr/local
DESTDIR ?=
APP := octomailkeep
VERSION := $(shell sed -n 's/^version = "\([^"]*\)"/\1/p' Cargo.toml | head -1)
DOCDIR := $(DESTDIR)$(PREFIX)/share/doc/$(APP)
MANDIR := $(DESTDIR)$(PREFIX)/share/man/man1
DIST := $(CURDIR)/dist
MAKEPKG ?= makepkg

.PHONY: all version build test lint install uninstall source deb arch
all: build

version:
	@echo "$(VERSION)"

# CI can package the exact executable that passed the recovery test.
ifeq ($(strip $(BINARY)),)
BINARY := $(or $(CARGO_TARGET_DIR),target)/release/$(APP)
build:
	cargo build --locked --release
else
build:
	test -x "$(BINARY)"
endif

test:
	cargo test --locked

lint:
	cargo fmt --check
	cargo clippy --locked --all-targets -- -D warnings
	shellcheck tests/*.sh scripts/*.sh

# The example cron entry is documentation. Scheduling is opt-in.
install: build
	install -Dm0755 "$(BINARY)" "$(DESTDIR)$(PREFIX)/bin/$(APP)"
	install -Dm0644 -t "$(DOCDIR)" README.md LICENSE config/$(APP).cron
	install -Dm0644 man/$(APP).1 "$(MANDIR)/$(APP).1"
	gzip -n9f "$(MANDIR)/$(APP).1"

uninstall:
	rm -f -- "$(DESTDIR)$(PREFIX)/bin/$(APP)" "$(MANDIR)/$(APP).1.gz"
	rm -f -- "$(DOCDIR)/README.md" "$(DOCDIR)/LICENSE" "$(DOCDIR)/$(APP).cron"
	rmdir --ignore-fail-on-non-empty "$(DOCDIR)" 2>/dev/null || true

source:
	mkdir -p "$(DIST)"
	tar --owner=0 --group=0 --sort=name --transform='s,^,$(APP)-$(VERSION)/,' \
		-czf "$(DIST)/$(APP)-$(VERSION).tar.gz" \
		LICENSE README.md Makefile Cargo.toml Cargo.lock src config/$(APP).cron \
		man/$(APP).1 tests scripts packaging/arch/PKGBUILD packaging/debian/control \
		.gitignore .github/workflows

deb: build
	mkdir -p "$(DIST)"
	+@set -eu; stage=$$(mktemp -d); trap 'rm -rf -- "$$stage"' EXIT; \
	$(MAKE) install BINARY="$(BINARY)" PREFIX=/usr DESTDIR="$$stage"; \
	mv "$$stage/usr/share/doc/$(APP)/LICENSE" "$$stage/usr/share/doc/$(APP)/copyright"; \
	install -d -m0755 "$$stage/DEBIAN"; \
	sed -e 's/@VERSION@/$(VERSION)/g' -e "s/@ARCH@/$$(dpkg --print-architecture)/g" \
		packaging/debian/control > "$$stage/DEBIAN/control"; \
	chmod 0755 "$$stage"; \
	dpkg-deb --root-owner-group --build "$$stage" "$(DIST)/"

# Run makepkg as a regular user with the Arch base-devel tools.
arch: build
	mkdir -p "$(DIST)"
	cd packaging/arch && PKGDEST="$(DIST)" OCTOMAILKEEP_BINARY="$(abspath $(BINARY))" \
		$(MAKEPKG) --clean --force
