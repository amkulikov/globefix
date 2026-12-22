.PHONY: build test doctor run install status on off uninstall clean

BIN := .build/release/globefix

build:
	swift build -c release

test:
	swift test

doctor: build
	$(BIN) doctor

run: build
	$(BIN) run --verbose

install: build
	$(BIN) install

status: build
	$(BIN) status

on: build
	$(BIN) on

off: build
	$(BIN) off

uninstall: build
	$(BIN) uninstall

clean:
	swift package clean
