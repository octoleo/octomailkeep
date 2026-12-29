# SPDX-License-Identifier: Apache-2.0
PREFIX ?= /usr/local
DESTDIR ?=
VERSION := $(strip $(file <VERSION))
APP := octomailkeep
LIBDIR := $(DESTDIR)$(PREFIX)/lib/$(APP)
DOCDIR := $(DESTDIR)$(PREFIX)/share/doc/$(APP)
MANDIR := $(DESTDIR)$(PREFIX)/share/man/man1
TEMPLATES := config/rustic.toml config/octomailkeep.cron
DIST := $(CURDIR)/dist
MAKEPKG ?= makepkg

.PHONY: all test lint install uninstall source deb arch
all:
	@echo 'Targets: test lint install uninstall source deb arch'

test:
	bash tests/run.sh

lint:
	shellcheck bin/$(APP) lib/*.sh

# Only inert templates are installed. Credentials and scheduling are opt-in.
install:
	install -Dm0755 bin/$(APP) "$(DESTDIR)$(PREFIX)/bin/$(APP)"
	install -Dm0644 -t "$(LIBDIR)" lib/*.sh $(TEMPLATES) VERSION
	install -Dm0644 -t "$(DOCDIR)" README.md LICENSE
	install -Dm0644 man/$(APP).1 "$(MANDIR)/$(APP).1"
	gzip -n9f "$(MANDIR)/$(APP).1"

uninstall:
	rm -f -- "$(DESTDIR)$(PREFIX)/bin/$(APP)" "$(MANDIR)/$(APP).1.gz"
	for f in lib/*.sh $(TEMPLATES) VERSION; do rm -f -- "$(LIBDIR)/$${f##*/}"; done
	rm -f -- "$(DOCDIR)/README.md" "$(DOCDIR)/LICENSE"
	rmdir --ignore-fail-on-non-empty "$(LIBDIR)" "$(DOCDIR)" 2>/dev/null || true

# Build from a checkout or an unpacked archive without including local secrets.
source:
	mkdir -p "$(DIST)"
	tar --owner=0 --group=0 --sort=name --transform='s,^,$(APP)-$(VERSION)/,' \
		-czf "$(DIST)/$(APP)-$(VERSION).tar.gz" \
		LICENSE README.md VERSION Makefile bin/$(APP) lib/*.sh $(TEMPLATES) \
		man/$(APP).1 tests packaging/arch/PKGBUILD packaging/debian/control \
		.github/workflows/ci.yml

deb:
	mkdir -p "$(DIST)"
	+@set -eu; stage=$$(mktemp -d); trap 'rm -rf -- "$$stage"' EXIT; \
	$(MAKE) install PREFIX=/usr DESTDIR="$$stage"; \
	mv "$$stage/usr/share/doc/$(APP)/LICENSE" "$$stage/usr/share/doc/$(APP)/copyright"; \
	install -d -m0755 "$$stage/DEBIAN"; \
	sed 's/@VERSION@/$(VERSION)/g' packaging/debian/control > "$$stage/DEBIAN/control"; \
	chmod 0755 "$$stage"; \
	dpkg-deb --root-owner-group --build "$$stage" "$(DIST)/"

# makepkg must run as a regular user, with the Arch dependencies installed.
arch:
	mkdir -p "$(DIST)"
	cd packaging/arch && PKGDEST="$(DIST)" $(MAKEPKG) --clean --force
