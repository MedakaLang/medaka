# sqlite3 links the system SQLite through `[foreign-libraries] sqlite3 = "vendor"`.
# `make -C sqlite3 vendor` makes vendor/libsqlite3.so, a link to the installed
# runtime library libsqlite3.so.0, so neither the -dev package nor sqlite3.h is
# needed to build. The binary records the soname and loads the system copy at run time.
#
# The runtime library is found with `ldconfig -p` (Linux). Elsewhere, or to pick
# one, name it: make -C sqlite3 vendor SQLITE3_LIB=/path/to/libsqlite3.so.0
# Running it again changes nothing: a link that already names the library is left
# alone, because gates run concurrently and a replaced link has a moment with no target.

SQLITE3_LIB ?=

.PHONY: vendor
vendor:
	@lib='$(SQLITE3_LIB)'; \
	if [ -z "$$lib" ]; then \
	  case "$$(uname -m)" in \
	    x86_64) arch='x86-64' ;; \
	    aarch64|arm64) arch='AArch64' ;; \
	    *) arch='.' ;; \
	  esac; \
	  lib="$$(ldconfig -p 2>/dev/null | awk -v arch="$$arch" '$$1 == "libsqlite3.so.0" && $$0 ~ arch { print $$NF; exit }')"; \
	fi; \
	if [ -z "$$lib" ] || [ ! -e "$$lib" ]; then \
	  echo "sqlite3: no libsqlite3.so.0 found (install libsqlite3-0, or pass SQLITE3_LIB=/path/to/libsqlite3.so.0)" >&2; \
	  exit 1; \
	fi; \
	if [ "$$(readlink vendor/libsqlite3.so 2>/dev/null)" = "$$lib" ]; then \
	  echo "sqlite3: vendor/libsqlite3.so -> $$lib"; \
	else \
	  mkdir -p vendor && ln -sfn "$$lib" vendor/libsqlite3.so && echo "sqlite3: vendor/libsqlite3.so -> $$lib"; \
	fi
