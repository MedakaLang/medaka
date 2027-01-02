# Installing Medaka

Medaka is experimental (0.1.0 preview), and there are no ready-made binaries yet. You build
it from source, on Linux or macOS. To try the language without building anything, use
[the playground](https://medaka-lang.dev).

## What you need

- On Linux, glibc 2.34 or later. Ubuntu 22.04 and AlmaLinux 9 are new enough.
- clang. On Linux use version 21, with the LLD and LLVM tools of the same version. On
  macOS use Apple's, from the Xcode Command Line Tools.
- `git`, `make`, `patch` and `gunzip`.
- On macOS, `bdw-gc` from Homebrew, which is how the macOS build is tested.

The build compiles its own copy of the Boehm garbage collector, so on Linux you do not need
a package for it.

On Debian or Ubuntu:

```
sudo apt install clang-21 lld-21 llvm-21 git make patch
export PATH="/usr/lib/llvm-21/bin:$PATH"
export CC=/usr/lib/llvm-21/bin/clang
export MEDAKA_LLVM_BINDIR=/usr/lib/llvm-21/bin
```

If your release has no `clang-21` package, add LLVM's own repository first, as described at
[apt.llvm.org](https://apt.llvm.org/). Put the three `export` lines in your shell's startup
file, because `medaka build` reads `CC` too. Do not substitute clang 22. On x86-64, programs
that Medaka builds with it can crash, and so can the build of Medaka itself
([issue 6301](https://github.com/MedakaLang/medaka/issues/6301)).

On macOS:

```
xcode-select --install
brew install bdw-gc
```

Every change to Medaka is tested on Linux. macOS is tested nightly, with a smaller set of
programs.

## Building

```
git clone https://github.com/MedakaLang/medaka
cd medaka
make medaka
export PATH="$PWD:$PATH"
```

The first build took just under four minutes on a 12-core Linux machine. Later builds
reuse most of that work.

The `medaka` binary finds the standard library next to itself, so leave it in the checkout
and put that directory on your `PATH`. Check that it runs:

```
$ printf 'main = println "Hello world!"\n' > hello.mdk
$ medaka run hello.mdk
Hello world!
```

To update, run `git pull` and then `make medaka`.

## Which commands need clang

`medaka build` and `medaka test` compile native code through clang, so they need it after
Medaka itself is built. `medaka test --engines vm` runs the tests without it, and `check`,
`run`, `fmt`, `lint`, `doc`, `new` and `repl` never use it.

## Editors

For VS Code and Cursor, the repository has an extension with syntax highlighting, errors as
you type, completion, go to definition and renaming. Install its one dependency, copy it into
place, and restart the editor:

```
(cd editors/vscode-medaka && npm install)
editors/install-vscode.sh
```

If the editor was not started from a shell that has `medaka` on its `PATH`, set
`medaka.serverPath` to the full path of the binary.

Neovim, Helix and Zed can highlight Medaka with the grammar in `tree-sitter-medaka/`. The
[editor setup notes](../ops/TOOLING-REFERENCE.md#editor-setup) have the configuration for
each. Any editor that speaks the Language Server Protocol can start `medaka lsp`, which
talks over standard input and output.

## Coding agents

`medaka new` writes an `AGENTS.md` into the project. It lists the commands, says how to look
things up with `medaka docs`, and covers the syntax that newcomers most often get wrong.

`medaka mcp` is a server with tools for finding every use of a name, renaming across a
project and asking for the type of an expression. To add it to Claude Code or Codex:

```
claude mcp add medaka -- medaka mcp
codex mcp add medaka -- medaka mcp
```

Run the first command in your project, or add `--scope user` after `add` to have the server
in every project. In any other client, register the command `medaka` with the argument `mcp`; it talks over
standard input and output.

Claude Code can also start the language server, which reports errors in a file after each
edit:

```
claude plugin marketplace add MedakaLang/medaka
claude plugin install medaka-lsp@medaka
```

Next, [Quick Start](01-quick-start.md) writes a first program.
