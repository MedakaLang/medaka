# scripts

Repository tooling, not part of the language. `pr.sh` is the pull-request helper
(`docs/ops/PR-HELPER.md`) and `mr.sh` is its GitLab twin for the interim host (`docs/ops/MR-HELPER.md`) and `gitlab_sync_shards.sh` keeps
`.gitlab-ci.yml`'s shard lists equal to `ci.yml`'s; `sprint-*.sh`, `sprint-cost-report.py` and `sprint-surface-check.py` (the exact-surface check of a stdlib `SURFACE.md` against the inventory diff) support the agent sprint
workflow described in `AGENTS.md`; `make_dist.sh` builds a release tarball, `fetch_toolchain.sh` the clang and lld a Linux one
carries, `install.sh` installs one for a user, `try_package.sh` tries one on a clean system and `check_release_tag.sh` holds a tag to
the version the binary reports and to `CHANGELOG.md`, whose section `release_section.sh` prints; `docker-dev.sh`
and `medaka-mcp-wrapper.sh` are developer conveniences; `ci_shard_cost.sh` and
`cost_baseline_land.sh` maintain the CI gate-cost baseline; `callers.sh <name>` is the
whole-tree caller lookup that prints the `git grep` it ran; `review_bench/` is the cheap style
reviewer and its benchmark, with its own README.
