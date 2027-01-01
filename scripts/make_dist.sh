#!/bin/sh
# scripts/make_dist.sh — package a relocatable Medaka install tree into
# medaka-<version>-<os>-<arch>.tar.gz (#74 D3: native distribution, Linux
# tarball arm; tracking #2514).
#
# The tree packaged is the flat 4-item layout already proven to work outside
# the repo with MEDAKA_ROOT unset (`exeDir` resolution,
# compiler/driver/build_cmd.mdk): `medaka`, `medaka_emitter`, `stdlib/`,
# `runtime/medaka_rt.c`, as siblings in one directory. `compiler/` is
# deliberately NOT shipped — `buildSources`
# (compiler/driver/staleness_guard.mdk) answers UnknownSources when <root>/compiler doesn't
# exist, so a shipped install emits no staleness warning without it.
#
# Beside them, `agent-service/` holds the MCP supervisor, compiled here, with the
# documents it serves and the installer (docs/ops/MCP.md). It is compiled under
# MEDAKA_STRICT=1, so a `medaka` older than its sources is refused, not packaged.
#
# `runtime/bdwgc/prefix` is the libgc this tree links (runtime/bdwgc/build.sh), so a build from
# the package needs none installed. MEDAKA_DIST_TOOLCHAIN names a directory made by
# scripts/fetch_toolchain.sh, which becomes `toolchain/`: the clang and lld that `medaka build`
# and `medaka test` then run. A Linux release has one; on macOS Apple's Command Line Tools give
# the compiler, and the SDK it needs, so a package there has none.
#
# Requires `medaka` and `medaka_emitter` already built (`make medaka`) — this
# script does not build them itself.
#
# Version: scraped from `medaka --version`'s second word (the bare
# medakaVersion literal, compiler/driver/version.mdk), the same single
# definition `--version`/MCP consume — so the archive name can never drift
# from the version the shipped binary reports. $MEDAKA_DIST_VERSION overrides
# it (used for a dev/CI build whose checked-out `medaka` predates this run).
#
# Usage: sh scripts/make_dist.sh [output-dir]
#   MEDAKA_DIST_VERSION    override the version string embedded in the artifact name
#   MEDAKA_DIST_TOOLCHAIN  the clang and lld to carry (Linux)
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ -z "${MEDAKA_DIST_VERSION:-}" ]; then
  if [ ! -x "$REPO_ROOT/medaka" ]; then
    echo "make_dist.sh: missing $REPO_ROOT/medaka — run 'make medaka' first" >&2
    exit 1
  fi
  MEDAKA_DIST_VERSION="$("$REPO_ROOT/medaka" --version | awk '{print $2}')"
  if [ -z "$MEDAKA_DIST_VERSION" ]; then
    echo "make_dist.sh: could not parse a version from '$REPO_ROOT/medaka --version'" >&2
    exit 1
  fi
fi
VERSION="$MEDAKA_DIST_VERSION"
OUT_DIR="${1:-$REPO_ROOT/dist}"

# ── OS/arch naming — dual-platform (B-DUAL-PLATFORM): Linux `uname -m` names
#    and macOS's arm64 naming both handled, though this need not actually run
#    on macOS today.
UNAME_S="$(uname -s)"
case "$UNAME_S" in
  Linux) OS_NAME="linux" ;;
  Darwin) OS_NAME="macos" ;;
  *) OS_NAME="$(printf '%s' "$UNAME_S" | tr '[:upper:]' '[:lower:]')" ;;
esac

UNAME_M="$(uname -m)"
case "$UNAME_M" in
  x86_64|amd64) ARCH_NAME="x86_64" ;;
  arm64|aarch64) ARCH_NAME="arm64" ;;
  *) ARCH_NAME="$UNAME_M" ;;
esac

ARTIFACT="medaka-${VERSION}-${OS_NAME}-${ARCH_NAME}"

for f in "$REPO_ROOT/medaka" "$REPO_ROOT/medaka_emitter" "$REPO_ROOT/stdlib" "$REPO_ROOT/runtime/medaka_rt.c" "$REPO_ROOT/runtime/medaka_process.c" "$REPO_ROOT/runtime/medaka_process.h" "$REPO_ROOT/runtime/medaka_stdio.c" "$REPO_ROOT/runtime/medaka_stdio.h" "$REPO_ROOT/runtime/medaka_runtime.h" "$REPO_ROOT/runtime/medaka_abi.h" "$REPO_ROOT/runtime/vm/enter.c" "$REPO_ROOT/runtime/vm/externs_table.h" "$REPO_ROOT/runtime/bdwgc/prefix/include/gc.h" "$REPO_ROOT/runtime/bdwgc/prefix/lib/libgc.a" "$REPO_ROOT/LICENSE" "$REPO_ROOT/LICENSE-bdwgc" "$REPO_ROOT/agent-service/main.mdk" "$REPO_ROOT/agent-service/install.sh" "$REPO_ROOT/agent-service/describe.mdk" "$REPO_ROOT/docs/spec/SYNTAX.md" "$REPO_ROOT/docs/guide" "$REPO_ROOT/docs/advanced" "$REPO_ROOT/compiler/DIAGNOSTIC-CODES-DESIGN.md"; do
  if [ ! -e "$f" ]; then
    echo "make_dist.sh: missing $f — run 'make medaka' first" >&2
    exit 1
  fi
done

TOOLCHAIN="${MEDAKA_DIST_TOOLCHAIN:-}"
if [ -n "$TOOLCHAIN" ] && { [ ! -x "$TOOLCHAIN/bin/clang" ] || [ ! -x "$TOOLCHAIN/bin/ld.lld" ]; }; then
  echo "make_dist.sh: $TOOLCHAIN holds no bin/clang and bin/ld.lld — make it with scripts/fetch_toolchain.sh" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

TREE="$STAGE/$ARTIFACT"
mkdir -p "$TREE/runtime"
cp "$REPO_ROOT/medaka" "$TREE/medaka"
cp "$REPO_ROOT/medaka_emitter" "$TREE/medaka_emitter"
cp -R "$REPO_ROOT/stdlib" "$TREE/stdlib"
cp "$REPO_ROOT/runtime/medaka_rt.c" "$TREE/runtime/medaka_rt.c"
cp "$REPO_ROOT/runtime/medaka_process.c" "$REPO_ROOT/runtime/medaka_process.h" "$REPO_ROOT/runtime/medaka_stdio.c" "$REPO_ROOT/runtime/medaka_stdio.h" "$REPO_ROOT/runtime/medaka_runtime.h" "$TREE/runtime/"
cp "$REPO_ROOT/runtime/medaka_abi.h" "$TREE/runtime/medaka_abi.h"
mkdir -p "$TREE/runtime/vm"
cp "$REPO_ROOT"/runtime/vm/*.c "$REPO_ROOT"/runtime/vm/*.h "$TREE/runtime/vm/"
mkdir -p "$TREE/runtime/bdwgc/prefix/lib"
cp -R "$REPO_ROOT/runtime/bdwgc/prefix/include" "$TREE/runtime/bdwgc/prefix/include"
cp "$REPO_ROOT/runtime/bdwgc/prefix/lib/libgc.a" "$TREE/runtime/bdwgc/prefix/lib/"
[ -z "$TOOLCHAIN" ] || cp -R "$TOOLCHAIN" "$TREE/toolchain"
cp "$REPO_ROOT/LICENSE" "$TREE/LICENSE"
cp "$REPO_ROOT/LICENSE-bdwgc" "$TREE/LICENSE-bdwgc"

# stdout is this script's result, the tarball's path, so the build's goes to stderr.
AGENT="$TREE/agent-service"
mkdir -p "$AGENT/docs/spec" "$AGENT/docs/guide" "$AGENT/docs/advanced"
env -u MEDAKA_ROOT MEDAKA_STRICT=1 "$REPO_ROOT/medaka" build "$REPO_ROOT/agent-service/main.mdk" -o "$AGENT/supervisor" >&2
cp "$REPO_ROOT/agent-service/install.sh" "$REPO_ROOT/agent-service/describe.mdk" "$AGENT/"

# The documents `medaka docs` and the supervisor read, laid out as
# compiler/tools/docs_catalog.mdk reads them. The library's pages are made here by the packed compiler from the
# packed library, so they cannot be of another version.
env -u MEDAKA_ROOT "$TREE/medaka" doc --out "$AGENT/docs/stdlib" "$TREE"/stdlib/*.mdk "$TREE"/stdlib/*/*.mdk >&2
cp "$REPO_ROOT/docs/spec/SYNTAX.md" "$AGENT/docs/spec/"
cp "$REPO_ROOT"/docs/guide/*.md "$AGENT/docs/guide/"
cp "$REPO_ROOT"/docs/advanced/*.md "$AGENT/docs/advanced/"
rm -f "$AGENT/docs/guide/OUTLINE.md"
if [ -f "$REPO_ROOT/docs/reference/errors.md" ]; then
  mkdir -p "$AGENT/docs/reference"
  cp "$REPO_ROOT/docs/reference/errors.md" "$AGENT/docs/reference/"
fi
{
  printf '# Diagnostic codes\n\n'
  sed -n '/<!-- registry:begin -->/,/<!-- registry:end -->/p' "$REPO_ROOT/compiler/DIAGNOSTIC-CODES-DESIGN.md"
} > "$AGENT/docs/diagnostic-codes.md"
env -u MEDAKA_ROOT "$TREE/medaka" --version |
  sed -n 's/^medaka \([^ ]*\) *(\(.*\))$/{"version":"\1","build":"\2"}/p' > "$AGENT/docs/release.json"

# Test scaffolding, not an install artifact — the repo's own golden fixtures,
# irrelevant once shipped (764 KB of the 8.6 MB tree, #2514 review F-7).
find "$TREE/stdlib" \( -name '*.lextok.golden' -o -name '*.test.golden' \) -delete

# The README promises a medaka that needs no libgc installed. `nm` exists on both
# platforms; Mach-O prefixes C symbols with `_`. Its output is read whole: a
# `grep -q` that stops early would fail `nm` on a closed pipe.
if [ "$(nm "$REPO_ROOT/medaka" 2>/dev/null | grep -Ec ' [Tt] _?GC_malloc$')" = 0 ]; then
  echo "make_dist.sh: $REPO_ROOT/medaka does not carry libgc inside it; build it where runtime/bdwgc/build.sh succeeds" >&2
  exit 1
fi

if [ "$OS_NAME" = macos ]; then
  BUILD_REQ="Apple's Command Line Tools: \`xcode-select --install\`."
elif [ -n "$TOOLCHAIN" ]; then
  BUILD_REQ="your system's C development files: \`apt install build-essential\`
  (Debian, Ubuntu) or \`dnf install gcc\` (Fedora, RHEL). The compiler and
  linker themselves are in \`toolchain/\`; \`CC\` names another clang."
else
  BUILD_REQ="\`clang\` on \$PATH and your system's C development files
  (\`apt install clang build-essential\`)."
fi

cat > "$TREE/README.md" <<README
# Medaka $VERSION ($OS_NAME-$ARCH_NAME)

A relocatable Medaka install: run \`./medaka run yourfile.mdk\` from this
directory, or move the whole directory anywhere and run it from there.

## Requirements

- \`medaka run\`, \`check\`, \`fmt\`, \`lint\`, \`repl\` and \`lsp\` need nothing more.
- \`medaka build\` and \`medaka test\` compile native code, and need
  $BUILD_REQ

## For coding agents

\`sh agent-service/install.sh\` installs Medaka's MCP server for your user,
with this release, and prints the command to give your MCP client. It needs
no network and no compiler. Linux only for now.

See LICENSE for the terms this software is distributed under, and
LICENSE-bdwgc for the Boehm GC's notice.
README

TARBALL="$OUT_DIR/$ARTIFACT.tar.gz"
# -C into the staging dir so the tarball's paths are relative
# (medaka-<version>-<os>-<arch>/...), not absolute.
tar -C "$STAGE" -czf "$TARBALL" "$ARTIFACT"

echo "$TARBALL"
