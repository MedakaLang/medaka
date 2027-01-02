#!/bin/sh
# Installs Medaka for one user, from its GitHub releases. Linux and macOS.
#
#   curl -fsSL https://medaka-lang.dev/install.sh | sh
#   curl -fsSL https://medaka-lang.dev/install.sh | sh -s -- --version 0.1.0-preview.2
#
# The options are in `usage` below. A release goes to DIR/versions/V, and
# DIR/bin/medaka is a link into the one in use, so running this again upgrades,
# and --version goes back. It asks for no root and edits no shell file: it
# prints the PATH line to add. To uninstall, remove DIR.
#
# The whole script is a function called on its last line, so a download that was
# cut short runs nothing.
set -eu

REPO=MedakaLang/medaka

say() { printf '%s\n' "$*"; }
die() { printf 'medaka install: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
need() { have "$1" || die "this needs \`$1\`; install it and run this again"; }

usage() {
  cat <<'USAGE'
Installs Medaka for one user.

  --version V   install release V, and not the newest
  --prefix DIR  install under DIR; $MEDAKA_INSTALL or ~/.medaka without it
  --from FILE   install the package FILE, and download nothing
  --help        print this
USAGE
}

fetch() { # URL FILE
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$2" "$1"
}

sha256_of() {
  if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

platform() {
  os="$(uname -s)"
  arch="$(uname -m)"
  # A shell under Rosetta says x86_64 on an Apple Silicon Mac.
  if [ "$os" = Darwin ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
    arch=arm64
  fi
  case "$os-$arch" in
    Linux-x86_64|Linux-amd64) echo linux-x86_64 ;;
    Linux-aarch64|Linux-arm64) echo linux-arm64 ;;
    Darwin-arm64) echo macos-arm64 ;;
    *) die "there is no package for $os on $arch yet; build from source: https://github.com/$REPO#install" ;;
  esac
}

# Every release so far is a pre-release, which GitHub's `latest` leaves out, so the
# newest is the first of the list. The list is JSON, one key a line.
newest() {
  fetch "https://api.github.com/repos/$REPO/releases?per_page=1" "$work/releases.json" ||
    die "could not read the list of releases from api.github.com"
  sed -n 's/^ *"tag_name": *"v\([^"]*\)".*/\1/p' "$work/releases.json" | head -n 1
}

main() {
  version=
  from=
  prefix="${MEDAKA_INSTALL:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --version|--prefix|--from)
        [ $# -ge 2 ] || die "$1 needs a value"
        case "$1" in
          --version) version="${2#v}" ;;
          --prefix) prefix="$2" ;;
          --from) from="$2" ;;
        esac
        shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown option $1" ;;
    esac
  done
  [ -n "$prefix" ] || prefix="${HOME:?set HOME, or pass --prefix}/.medaka"
  [ -z "$from" ] || [ -f "$from" ] || die "$from is not a file"

  need tar
  need gzip
  system="$(platform)"
  mkdir -p -- "$prefix/versions" "$prefix/bin" || die "cannot write to $prefix"
  prefix="$(CDPATH='' cd -- "$prefix" && pwd -P)"
  work="$(mktemp -d "$prefix/versions/.new.XXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  trap 'exit 1' HUP INT PIPE TERM

  if [ -n "$from" ]; then
    package="$from"
  else
    need curl
    [ -n "$version" ] || version="$(newest)"
    [ -n "$version" ] || die "no release of Medaka is published yet"
    name="medaka-$version-$system.tar.gz"
    url="https://github.com/$REPO/releases/download/v$version"
    package="$work/$name"
    say "Downloading Medaka $version for $system"
    fetch "$url/$name" "$package" || die "could not download $url/$name"
    fetch "$url/SHA256SUMS" "$work/SHA256SUMS" || die "could not download $url/SHA256SUMS"
    want="$(awk -v name="$name" '$2 == name { print $1 }' "$work/SHA256SUMS")"
    [ -n "$want" ] || die "$url/SHA256SUMS does not list $name"
    [ "$(sha256_of "$package")" = "$want" ] ||
      die "$name does not match its published SHA-256; nothing was installed"
  fi

  mkdir "$work/tree"
  tar -C "$work/tree" --strip-components=1 -xzf "$package" || die "could not unpack $package"
  # The unpacked compiler is run before anything in use changes.
  said="$("$work/tree/medaka" --version 2>&1)" || die "the package does not run on this system: $said"
  installed="$(printf '%s\n' "$said" | awk '$1 == "medaka" { print $2; exit }')"
  [ -n "$installed" ] || die "the package's medaka --version printed: $said"
  [ -z "$version" ] || [ "$installed" = "$version" ] || die "the package for $version holds $installed"

  home="$prefix/versions/$installed"
  [ ! -e "$home" ] || mv -- "$home" "$work/old"
  if ! mv -- "$work/tree" "$home"; then
    [ ! -e "$work/old" ] || mv -- "$work/old" "$home"
    die "could not write $home"
  fi
  ln -s "../versions/$installed/medaka" "$work/medaka"
  mv -f -- "$work/medaka" "$prefix/bin/medaka"

  say "Installed $said"
  say "  in $home"
  case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *)
      say ""
      say "Add it to your PATH, in your shell's startup file:"
      say "  export PATH=\"$prefix/bin:\$PATH\""
      ;;
  esac
  if [ "$(uname -s)" = Darwin ]; then
    if ! xcode-select -p >/dev/null 2>&1; then
      say ""
      say "\`medaka build\` and \`medaka test\` also need Apple's Command Line Tools:"
      say "  xcode-select --install"
    fi
  elif ! have gcc; then
    say ""
    say "\`medaka build\` and \`medaka test\` also need your system's C development files:"
    if have dnf; then say "  sudo dnf install gcc"
    else say "  sudo apt install build-essential"; fi
  fi
  say ""
  say "To start: https://medaka-lang.dev/guide/"
}

main "$@"
