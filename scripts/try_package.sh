#!/bin/sh
# scripts/try_package.sh TARBALL -- what a new user does with a release package, on a
# system that has never held a checkout. Installs software, so it is for a container or a
# CI runner.
#
# First with nothing installed: version, check, run, fmt and a new project. Then with the
# one thing the package's README asks for, a system's C development files: build, and test.
# No clang is installed on Linux, so the one that runs is the package's own.
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
tarball="$1"
work="$(mktemp -d)"
say() { printf '\n== %s\n' "$*"; }
die() { printf 'try_package: %s\n' "$*" >&2; exit 1; }
expect() { # WANT COMMAND...
  want="$1"; shift
  got="$("$@" 2>&1)" || die "$* failed: $got"
  [ "$got" = "$want" ] || die "$* printed '$got', not '$want'"
}

have() { command -v "$1" >/dev/null 2>&1; }
install_packages() { # Debian's name, Fedora's name
  if have apt-get; then apt-get update -qq && apt-get install -y -qq "$1" >/dev/null
  elif have dnf; then dnf install -y -q "$2" >/dev/null
  else die "no package manager is known here"; fi
}

if [ "$(uname -s)" = Linux ]; then
  have tar || install_packages tar tar
  have gzip || install_packages gzip gzip
fi

say "install"
mkdir "$work/project"
sh "$here/install.sh" --prefix "$work/install" --from "$tarball"
PATH="$work/install/bin:$PATH"
export PATH
cd "$work/project"

cat > hello.mdk <<'PROGRAM'
import map as M
import test.{expectEqual}

main = println "\{M.size (M.fromList [(1, "a"), (2, "b")])} \{sum [1..=100000]}"

test "a sum" = expectEqual 6 (sum [1..=3])
PROGRAM

say "nothing installed"
medaka --version
medaka check hello.mdk
expect "2 5000050000" medaka run hello.mdk
medaka fmt --check hello.mdk
medaka new fresh

if [ "$(uname -s)" = Linux ]; then
  have clang && die "this system has a clang, so the package's own would not be tried"
  if ! have gcc; then
    say "a build without C development files says what to install"
    if said="$(medaka build hello.mdk -o hello 2>&1)"; then die "the build should have failed"; fi
    case "$said" in
      *build-essential*) ;;
      *) die "no advice in: $said" ;;
    esac
    install_packages build-essential gcc
  fi
fi

say "build"
medaka build hello.mdk -o hello
expect "2 5000050000" ./hello
say "test"
medaka test hello.mdk

say "ok"
