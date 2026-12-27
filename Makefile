SWIFT ?= swift
ifeq ($(shell test -x /opt/swift/usr/bin/swift && echo yes),yes)
export PATH := /opt/swift/usr/bin:$(PATH)
endif

.PHONY: build test smoke

build:
	$(SWIFT) build

test:
	$(SWIFT) test

smoke: build
	scripts/smoke.sh
