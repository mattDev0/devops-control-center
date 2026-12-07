# Serial CI/deploy pipelines, uncached Rust crate, and missing Leptos dependency layer

| | |
|---|---|
| Date | 2026-12-07 |
| Severity | Low (slow PR checks and deploys; no outage, no user impact) |
| Status | Resolved (warm-cache post-merge Portfolio deploy timing still to be measured on next change, see Open items) |
| Fix | [DCC PR #117](https://github.com/mattDev0/devops-control-center/pull/117), [portfolio PR #85](https://github.com/mattDev0/portfolio-monorepo/pull/85) |

## Summary
After the November Docker layer cache fix brought deploys down from ~12 minutes, per-step timing audits on both repositories showed several remaining CI and deployment bottlenecks: serial test jobs blocking feedback and deploys, a missing `apps/spotify-service` workspace in `Swatinem/rust-cache`, compiling `kubeconform` from Go source on every run, a missing Rust/Wasm dependency prebuild layer in `frontend-leptos/Dockerfile`, and `deploy-gcp.yml` running `build` after `test` while rebuilding and redeploying unchanged Cloud Run services serially. This was a CI/CD performance issue rather than an outage. I parallelized the workflows behind the existing branch-protection check names, fixed the Rust cache workspaces and job-ID alignment, added a Leptos Wasm dependency layer, and added safe same-day skip logic for unchanged Cloud Run services.

## Impact
PR checks on DevOps Control Center (DCC) took nearly 3 minutes (`172 s`) even for small changes, and portfolio deploys took `4m20s` warm (`9m23s` on a dependency bump) because tests ran serially before image builds even started. Production uptime and application availability were unaffected.

## Timeline
- 2026-12-04 18:17 UTC: Baseline DCC CI [run 47396088371](https://github.com/mattDev0/devops-control-center/actions/runs/47396088371) took `172 s` (`2m56s`) in a single serial job (`Verify Grafana Alert Delivery` `42 s`, `Test Spotify Service` `25 s` uncached vs `Test Agent` `15 s`, `Test Orchestrator` `20 s`, `Set up Go` + `Install Kubeconform` `14 s`). Baseline warm DCC deploy [run 47396088239](https://github.com/mattDev0/devops-control-center/actions/runs/47396088239) took `3m10s` (`Test Before Deploy` `106 s`); code-change deploy [run 47259733676](https://github.com/mattDev0/devops-control-center/actions/runs/47259733676) took `4m51s` (`Test Before Deploy` `111 s`).
- 2026-12-06 07:48 UTC: Baseline portfolio CI [run 47624664688](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47624664688) took `73 s` (`Lint and Test Services` `73 s`, `Lint and Test Leptos Frontend` `72 s`). Baseline portfolio deploy [run 47624664669](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47624664669) took `4m20s` (`Test Before Deploy` `105 s` -> `Build and Scan` `106 s` -> `Deploy` `42 s`, with untouched `portfolio-frontend` still burning `85 s` build/scan + `9 s` deploy); dependency-bump deploy [run 47259243069](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47259243069) took `9m23s`.
- 2026-12-07 08:03–08:31 UTC: Opened [DCC PR #117](https://github.com/mattDev0/devops-control-center/pull/117) and [portfolio PR #85](https://github.com/mattDev0/portfolio-monorepo/pull/85). Pre-merge review caught two subtle issues in PR #85 before merging: checking Artifact Registry alone for unchanged images could skip Trivy if an earlier push had failed Trivy, and skipping purely on the live `:sha` tag would prevent daily `OS_PATCH_DATE` rebuilds on unchanged services. Both were fixed before merge (`e864a72`, `2811880`).
- 2026-12-07 08:37 UTC: Merged DCC PR #117 (`9bc2f0c`) and portfolio PR #85 (`4113865`).
- 2026-12-07 08:38–08:42 UTC: Post-merge runs finished cleanly: DCC CI [run 47782018001](https://github.com/mattDev0/devops-control-center/actions/runs/47782018001) (`1m36s` cold on the new `test-rust` cache key), DCC deploy [run 47782018207](https://github.com/mattDev0/devops-control-center/actions/runs/47782018207) (`3m17s` cold `test-rust` + daily `OS_PATCH_DATE` rebuild), portfolio CI [run 47782034565](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47782034565) (`1m51s` cold `test-rust`), and portfolio deploy [run 47782034651](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47782034651) (`5m09s`, one-time cold build of the new Leptos Wasm dependency layer + daily `OS_PATCH_DATE` rebuild).
- 2026-12-07, after the deploys: All four production endpoints (`devops.mattdev0.tech`, `mattdev0.tech`, Rust `/health`, Java `/actuator/health`) returned HTTP 200.

## Root cause
Step-level timing data from GitHub Actions exposed five separate bottlenecks across both repositories:
1. **Serial test execution:** DCC `test.yml` ran backup/sync scripts, 4 separate `hadolint` steps, Go + `kubeconform`, Grafana alert verification (`42 s`), two Rust crates, Maven, and Node sequentially in one job. Both deploy workflows (`deploy-compose.yml` and `deploy-gcp.yml`) also ran their pre-deploy test suites sequentially.
2. **Uncached Rust workspace (`apps/spotify-service`):** In DCC `test.yml` and `deploy-compose.yml`, `Swatinem/rust-cache@v2` only declared `apps/agent -> target`, omitting `apps/spotify-service -> target`. Every run compiled `rusqlite` (bundled SQLite C sources) and its dependencies from scratch (`25–27 s` vs `6 s` cached for `agent`).
3. **Compiling Kubeconform from source:** Both DCC workflows ran `actions/setup-go` (`go-version: '1.21'`) plus `go install github.com/yannh/kubeconform/cmd/kubeconform@v0.6.3` (`14–17 s` per run) instead of fetching the prebuilt binary.
4. **Serial test-then-build and redundant Cloud Run deploys in `deploy-gcp.yml`:** `build` waited on `needs: test` only because it pushed an unused `:latest` tag, leaving build runners idle for `105 s` on every deploy. Unchanged services were also rebuilt, scanned, and deployed serially (`9 s + 8 s + 15 s = 32 s`).
5. **Missing Wasm dependency prebuild layer:** After the React-to-Leptos migration, `frontend-leptos/Dockerfile` copied all frontend source before running `trunk build --release`, invalidating all compiled Rust/Wasm dependencies on every source edit.

## Fix
In [DCC PR #117](https://github.com/mattDev0/devops-control-center/pull/117):
- Parallelized [.github/workflows/test.yml](../../.github/workflows/test.yml) into 5 concurrent jobs (`lint-and-scripts`, `alerting`, `test-rust`, `java`, `frontend`) behind a fail-closed `Lint and Test Services` aggregator gate job so branch protection required no changes.
- Parallelized pre-deploy tests in [.github/workflows/deploy-compose.yml](../../.github/workflows/deploy-compose.yml) (`test-lint`, `test-rust`, `test-java`, `test-frontend`) running alongside the 4-image `build` matrix, with `deploy` requiring all test and build/scan jobs.
- Added `apps/spotify-service -> target` to `Swatinem/rust-cache@v2` and aligned the `test-rust` job ID across `test.yml` and `deploy-compose.yml` so CI and Deploy share warm Rust caches.
- Replaced `setup-go` + `go install` with a SHA-256 verified `kubeconform` v0.6.7 download (`--retry 3 --retry-all-errors`) and consolidated 4 Hadolint calls into one `recursive: true` pass.

In [portfolio PR #85](https://github.com/mattDev0/portfolio-monorepo/pull/85):
- Split `test.yml` service checks behind the existing `Lint and Test Services` gate job, added `--retry 3 --retry-all-errors` to all `curl` downloads, and upgraded Kubeconform to SHA-256 verified v0.6.7.
- Split `deploy-gcp.yml` tests into 3 parallel jobs (`frontend-leptos`, `test-java`, `test-rust`) with job IDs, toolchains, and `Swatinem/rust-cache` workspaces aligned with `test.yml`.
- Dropped the unused `:latest` push tag from `deploy-gcp.yml` so `build` runs in parallel with tests while `deploy` still requires every test and Trivy scan to pass.
- Added safe same-day skip logic for unchanged services: `build` skips rebuilding/scanning only when the live Cloud Run revision already matches the exact Artifact Registry digest for `:<component_sha>` **and** that image's `UPDATE_TIME` (`TZ=UTC`) is today's date (preserving daily `OS_PATCH_DATE` rebuilds and preventing any previously failed-Trivy image from bypassing scans). `deploy` compares the live revision's `status.imageDigest` against Artifact Registry's `fully_qualified_digest` and runs Cloud Run updates in parallel.
- Added a `wasm32-unknown-unknown` dependency prebuild layer against placeholder `src/lib.rs` and `src/main.rs` in `frontend-leptos/Dockerfile`.

## Verification
- **Leptos Dockerfile verification (before merge):** Built `frontend-leptos/Dockerfile` with Docker on `dev-workspace`. The prebuild layer compiled all dependencies once; the subsequent `trunk build --release --locked --offline` step compiled only `frontend-leptos` in `23.3 s` and produced the full `519,503 B` `.wasm` bundle (confirming it was not the placeholder stub).
- **Portfolio warm PR CI:** On PR #85 (`e864a72`, warm `test-rust` cache), `Test Rust API` dropped from `1m37s` cold to `17 s`, `Test Java API` ran in `24 s`, `Lint, Scan & Manifests` in `27 s`, and the `Lint and Test Services` gate finished in `~30 s` total (down from `73 s` baseline).
- **Post-merge DCC CI ([run 47782018001](https://github.com/mattDev0/devops-control-center/actions/runs/47782018001)) & warm PR CI ([run 47783921013](https://github.com/mattDev0/devops-control-center/actions/runs/47783921013)):** Cold `main` CI dropped from `172 s` (`2m56s`) to `96 s` (`1m36s`). On the subsequent warm-cache PR run (`47783921013`), total CI dropped to **`57 s`** (`Lint & Script Tests` `12 s`, `Frontend` `21 s`, `Orchestrator` `30 s`, `Test Rust Services` `33 s` for both crates combined, `Grafana Alert` `49 s`, gate `3 s`) — a **3.0× speedup** over baseline.
- **Post-merge DCC Deploy ([run 47782018207](https://github.com/mattDev0/devops-control-center/actions/runs/47782018207)):** Parallel test jobs finished before `Build and Scan` (`84–110 s` on Dec 7 `OS_PATCH_DATE`), eliminating tests from the deploy critical path (`3m17s` total).
- **Post-merge Portfolio Deploy ([run 47782034651](https://github.com/mattDev0/portfolio-monorepo/actions/runs/47782034651)):** Parallel tests (`18 s` Java, `66 s` Leptos, `78 s` cold Rust) completed entirely inside the build window instead of adding `105 s` upfront, and parallel Cloud Run deployment of all 3 services took `23 s` (down from `32 s` serial).
- **Live endpoints:** `devops.mattdev0.tech`, `mattdev0.tech`, Rust `/health`, and Java `/actuator/health` all returned HTTP 200.

## What I learned
- `Swatinem/rust-cache` keys caches by `github.job` ID and workspace list; aligning job IDs, toolchains, and workspace ordering across CI and Deploy workflows prevents maintaining duplicate cold caches.
- Skipping CI image builds based solely on registry tag existence is a subtle security and patching trap: an image pushed before a failed scan still exists in the registry, and skipping across days silently freezes `OS_PATCH_DATE` updates. Gating skips on the live service's running digest plus a same-day UTC timestamp closes both holes.
- Always verify Dockerfile dependency-prebuild changes with a real Docker build and inspect the resulting artifact sizes before merging, since PR CI alone does not build production container images.

## Open items
- Measure a warm-cache `main` deploy on `portfolio-monorepo` (incremental Leptos layer + same-day unchanged-service skip) on the next code change.
