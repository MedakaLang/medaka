# CI toolchain image for .gitlab-ci.yml. Everything the GitHub jobs install per run
# (.github/actions/setup-medaka) is baked in once: clang/lld/llvm 21 from apt.llvm.org,
# libgc-dev, sqlite3 (oracle for the sqlite gates), valgrind (ir_scaling gates),
# Node + wasm-tools (wasm arm). Bump IMAGE_TAG in .gitlab-ci.yml when this file changes;
# build-image runs automatically on any commit that touches this file.
FROM debian:trixie

ARG NODE_MAJOR=24
ARG WASM_TOOLS_VERSION=1.219.1
ENV DEBIAN_FRONTEND=noninteractive \
    LC_ALL=C.UTF-8 \
    CC=/usr/lib/llvm-21/bin/clang \
    MEDAKA_LLVM_BINDIR=/usr/lib/llvm-21/bin \
    PATH=/usr/lib/llvm-21/bin:$PATH

RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      ca-certificates curl gnupg make git procps pkg-config libgc-dev \
      jq sqlite3 valgrind python3 python3-yaml strace sudo xz-utils \
 && install -d -m 755 /etc/apt/keyrings \
 && curl -fsSL --retry 4 --retry-all-errors https://apt.llvm.org/llvm-snapshot.gpg.key \
      | gpg --dearmor -o /etc/apt/keyrings/apt.llvm.org.gpg \
 && echo "deb [signed-by=/etc/apt/keyrings/apt.llvm.org.gpg] https://apt.llvm.org/trixie/ llvm-toolchain-trixie-21 main" \
      > /etc/apt/sources.list.d/llvm.list \
 && curl -fsSL --retry 4 --retry-all-errors "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash - \
 && apt-get install -y -qq --no-install-recommends clang-21 lld-21 llvm-21 nodejs \
 && curl -fsSL --retry 4 --retry-all-errors -o /tmp/wt.tar.gz \
      "https://github.com/bytecodealliance/wasm-tools/releases/download/v${WASM_TOOLS_VERSION}/wasm-tools-${WASM_TOOLS_VERSION}-x86_64-linux.tar.gz" \
 && tar xzf /tmp/wt.tar.gz -C /tmp \
 && mv "/tmp/wasm-tools-${WASM_TOOLS_VERSION}-x86_64-linux/wasm-tools" /usr/local/bin/wasm-tools \
 && rm -rf /tmp/wt.tar.gz "/tmp/wasm-tools-${WASM_TOOLS_VERSION}-x86_64-linux" /var/lib/apt/lists/* \
 # The same assertions setup-medaka makes: a silently-different compiler is the failure to prevent.
 && test "$("$CC" -dumpversion | cut -d. -f1)" = 21 \
 && test "$("$CC" -print-prog-name=ld.lld)" = "$MEDAKA_LLVM_BINDIR/ld.lld" \
 && node --version && wasm-tools --version && valgrind --version && sqlite3 --version

# GitHub's runner is an unprivileged user with passwordless sudo. Some gates assert behaviour
# that only holds for a non-root caller (process_authority: a child may not read its parent's
# fds), so the gate commands run as `ci` while the job itself stays root.
RUN useradd --create-home --uid 1001 --shell /bin/bash ci \
 && echo 'ci ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ci && chmod 0440 /etc/sudoers.d/ci \
 && git config --system --add safe.directory '*'
