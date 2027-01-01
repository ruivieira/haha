ZIG ?= zig
PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
DESTDIR ?=
ARGS ?=

.PHONY: all check test lint build run install clean

all: build

check:
	$(ZIG) build

test:
	$(ZIG) build test

lint:
	$(ZIG) fmt --check src build.zig
	$(ZIG) build

build:
	$(ZIG) build -Doptimize=ReleaseSafe
	cp zig-out/bin/haha haha

run:
	$(ZIG) build run -- $(ARGS)

install: build
	install -d "$(DESTDIR)$(BINDIR)"
	install -m 0755 haha "$(DESTDIR)$(BINDIR)/haha"

clean:
	rm -rf haha zig-out .zig-cache zig-cache
