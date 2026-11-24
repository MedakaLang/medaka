# scripts

Repository tooling, not part of the language. `pr.sh` is the pull-request helper
(`docs/ops/PR-HELPER.md`) and `mr.sh` is its GitLab twin for the interim host (`docs/ops/MR-HELPER.md`) and `gitlab_sync_shards.sh` keeps
`.gitlab-ci.yml`'s shard lists equal to `ci.yml`'s; `sprint-*.sh` and `sprint-cost-report.py` support the agent sprint
workflow described in `AGENTS.md`; `make_dist.sh` builds a release tarball; `docker-dev.sh`
and `medaka-mcp-wrapper.sh` are developer conveniences; `ci_shard_cost.sh` and
`cost_baseline_land.sh` maintain the CI gate-cost baseline; `callers.sh <name>` is the
whole-tree caller lookup that prints the `git grep` it ran; `review_bench/` is the cheap style
reviewer and its benchmark, with its own README.
