SHELL := /bin/sh

.PHONY: all test lint dist collect clean

all: test

test:
	sh tests/smoke.sh

lint:
	@command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck is required for lint" >&2; exit 1; }
	find . -name '*.sh' -not -path './dist/*' -print0 | sort -z | xargs -0 shellcheck -s sh
	@command -v python3 >/dev/null 2>&1 || { echo "python3 is required for lint" >&2; exit 1; }
	python3 -B -c 'import ast, sys; [ast.parse(open(p, encoding="utf-8").read(), filename=p) for p in sys.argv[1:]]' builder/make-up.py tests/check-es5.py tests/check-metadata.py
	python3 tests/check-es5.py app/js/opencmu.js tweaks/*/impl.js
	python3 tests/check-metadata.py

dist:
	sh builder/build-usb.sh
	sh builder/verify-usb.sh dist/opencmu-usb
	@command -v python3 >/dev/null 2>&1 || { echo "python3 is required for the .up builder" >&2; exit 1; }
	python3 builder/make-up.py --out dist/opencmu.up --force

# Separate, opt-in payload that only collects stock files for analysis.
collect:
	sh builder/build-collect.sh

clean:
	rm -rf dist
