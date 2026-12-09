# lab4t-platform — CI/CD & Delivery Specification

**Version:** 0.4.0 · **Date:** 2026-12-08 · **Status:** active — M0 closed (decisions 1–17); M1 registry LIVE in auth mode (verified 2026-12-09, acceptance runs outstanding in #2); M3 in progress (runner registered & idle; publish pipeline drafted — decisions 21–22); no cluster changes yet · **Platform:** lab4t fleet — macOS 27 arm64 (MacBook Air dev host, Mac Studio "Bigmac" build/cluster host), kiac v0.14.0 Kubernetes (kiac-dev, 3 nodes), GitHub (lindblombr)

## 1. Vision & scope

A self-hosted, no-cost, no-public-service delivery platform for the lab4t fleet.
Today, deploying to the kiac cluster means building an image on a dev machine,
streaming it into node VMs with a GC-race-prone loader, and running helm from a
workstation — a chain that only works from one machine, keeps no record, and
cannot be triggered from a PR. This project replaces that chain with:

1. **A local OCI registry on Bigmac** (Zot) — the fleet's only image/artifact
   store, TLS-fronted by Macaddy at `registry.lab4t.xyz`, with native combined
   auth: Google SSO for the web UI, API keys for machine clients, optional
   secret-less GitHub OIDC workload identity for CI pushes, and per-repo
   access-control policies (§2.2).
2. **GitOps via Flux** (already bundled with kiac, not yet bootstrapped) —
   cluster state lives in git (`clusters/` in this repo); the cluster converges
   to it; nothing is deployed by hand from a workstation.
3. **GitHub Actions** — PR checks on hosted runners (Linux) and a self-hosted
   runner on Bigmac (macOS/Swift, builds), post-merge build → push → tag-bump
   commit → Flux reconcile, optionally accelerated by a GitHub webhook into the
   Flux notification-controller receiver.

Off-LAN access to the registry is in scope (decision 11): the same edge vhost
serves LAN and off-LAN clients, and the AUTH chain is what makes off-LAN
exposure acceptable. The merge of a PR **is** the deploy approval for
GitOps-managed apps (see §2.7).

**This is NOT:**

- A public CI platform or a replacement for GitHub Actions — it consumes them.
- A distribution channel for end users. PROD-4 is unchanged: users still
  install from source via the Homebrew tap. The registry is *internal* delivery
  only; no binaries are ever published for download. (Public site *images* are
  pullable anonymously — their content is the public website anyway — AUTH-3.)
- Multi-cluster, HA, or internet-open. Off-LAN means "authenticated to the
  fleet's identity providers", never anonymous write, and never anonymous read
  of non-public repos.
- Part of lab4t-framework. The framework standard is deliberately free of
  infrastructure specifics (STANDARD.md portability note); this repo is the
  infra-specific counterpart and consumes the standard.

## 2. Requirements

### 2.1 Registry (REG)

| ID | Level | Requirement |
|---|---|---|
| REG-1 | MUST | A Zot registry (official container image `ghcr.io/project-zot/zot:v2.1.24`, linux/arm64 manifest verified, digest-pinned at install time; **no homebrew formula exists** — brew's `zot` is an unrelated coding-agent harness, decision 18) runs on Bigmac as an apple/container container (decision 19): port published on loopback only (`-p 127.0.0.1:5000:5000`; host-IP binding verified supported — never 0.0.0.0 on a public interface), TLS terminated at Macaddy, config and blob data as bind mounts under `~/zot/`, boot persistence via a user LaunchAgent wrapping `container start`. The installed version MUST support the `openid`, `apikey`, `bearer.oidc`, and `accessControl` features documented in the project examples — feature-parity probe against the running image before any config is written. Verified: container runs, service survives reboot, config schema accepts the auth stanzas. |
| REG-2 | MUST | The registry is reachable at `registry.lab4t.xyz` over TLS (LE cert via Macaddy) from kiac node containerd, from fleet Macs on the LAN, and — with the AUTH chain active — from off-LAN clients. Node-side name resolution points at the Mac's edge directly (bridge/LAN override), not through router hairpin. Verified: a test image pushed from Bigmac is pulled by a pod scheduled on **each** of the 3 nodes, and the same pull succeeds from the Air off-LAN with valid credentials. |
| REG-3 | MUST | Bigmac can build and push with the native toolchain: `container build` (Containerfile, `linux/arm64`) + `container image push` against the registry, authenticated per AUTH-2 (API key) or AUTH-4 (OIDC workload identity). Verified: recorded acceptance run producing a digest that a node pulls. |
| REG-4 | SHOULD | The Air (or any fleet Mac) can push with podman against the same registry. Verified: `podman push` from the Air lands a digest visible via the registry API. |
| REG-5 | SHOULD | The registry serves as a pull-through cache for docker.io (and MAY other upstreams), so base images (`caddy`, distroless, etc.) are fetched once and survive upstream rate limits. Verified: build of a Containerfile `FROM caddy:...` succeeds with docker.io blocked/unavailable (recorded run). |
| REG-6 | MAY | Non-image artifacts (release tarballs, manuals, fixtures) are published as OCI artifacts via `zli`/`oras` to `artifacts/<name>:<tag>`, governed by the same accessControl policies. Verified: artifact pull returns byte-identical content. |
| REG-7 | SHOULD | Registry storage has a documented backup path (config, htpasswd/apikey store, session keys — blobs are reproducible from git). A prune/GC runbook exists for unreferenced blobs. Verified: dry-run recorded. |
| REG-8 | MUST | Registry exposure — LAN or off-LAN — exists ONLY with the full AUTH chain (AUTH-1..AUTH-3) live and verified, per decision 11 (amends the original "never exposed by default" wording of v0.1.0). Any future anonymous-read expansion is a SPEC amendment first. Verified: with auth config present, an unauthenticated request to any mutating or non-public path is rejected (recorded). |

### 2.2 Authentication & authorization (AUTH)

Zot's combined-authentication mode is the design (project docs: browsers, CLI
OCI clients, CI systems, and in-cluster workloads share one registry, each via
its natural credential style).

| ID | Level | Requirement |
|---|---|---|
| AUTH-1 | MUST | The web UI (zot's zui, if shipped by the pinned build — else the API surface) is protected by zot-native OIDC (`openid`) against Google — the fleet's existing IdP, same provider Macaddy uses. A dedicated Google OAuth client (or an added redirect URI on the fleet's client) is registered for the registry's redirect URI — verified pattern from zot source: `<externalURL>/zot/auth/callback/<provider>`, e.g. `https://registry.lab4t.xyz/zot/auth/callback/google`, plus the `:8443` port variant if the browser uses one; zot's `http.externalURL` must equal the origin the browser sees; the client credentials are stored in Bigmac's login **Keychain** (account `zot-registry`, services `lab4t-zot-google-client-id` / `lab4t-zot-google-client-secret`) and rendered into zot's local config (0600, outside any repo) by `scripts/registry/run-zot.sh` at start (decision 20; SAFETY-2/AUTH-6). Unauthenticated browser access to the UI yields the SSO redirect, never content. Verified: anonymous browser → Google SSO; SSO success admits only identities covered by the accessControl admin policy (AUTH-3). |
| AUTH-2 | MUST | Machine clients authenticate with **zot API keys** created from the SSO-authenticated UI. API keys work as Basic credentials for `container registry login`, `podman login`, and as containerd/kubelet pull secrets (`imagePullSecrets`) for node pulls that require auth. Keys are per-purpose named (e.g. `ci-runner`, `air-dev`), revocable, and never committed. Verified: push with an API key succeeds; anonymous push is rejected 401; a revoked key is rejected. |
| AUTH-3 | MUST | `accessControl` policies are per-repository: public-content repos (`lab4t-web/**`, `gameslop/**` — images whose content is already public) allow `anonymousPolicy: [read]`; all other repos require authentication for read; `create`/`update` everywhere require an authenticated user/key granted that action. Admin UI/API access is limited to the owner's identity (adminPolicy). Verified: anonymous pull of a lab4t-web image succeeds from a node; anonymous pull of an internal repo fails; anonymous push fails on every repo. |
| AUTH-4 | SHOULD | Secret-less CI: the publish workflow authenticates with GitHub OIDC **workload identity** (zot `bearer.oidc`, issuer `https://token.actions.githubusercontent.com`, audience per zot docs), with CEL claim mapping restricting pushes to `lindblombr/<project>` repos at `refs/heads/main`. No stored registry credential exists in any pipeline. Verified: recorded run pushing with an `id-token: write` job credential and zero registry secrets referenced. Fallback when a client cannot present the exchanged credential (see M1/M3 verification): AUTH-2 API key stored as an encrypted secret — supported, not deprecated. |
| AUTH-5 | MAY | Macaddy edge OIDC (caddy-security, per-route `oidc` + email allow-list, mac-gateway A-3/A-5) as a second layer on UI paths only, with `/v2/*` passed through to zot (which enforces AUTH-1..3). Accepts a double-login UX cost (edge session + zot session); recommended only if LAN-direct exposure of zot's port becomes a concern. Default: edge auth `none` on the registry vhost — zot's own SSO is the gate, and it holds even for clients reaching zot directly on the bridge/LAN. |
| AUTH-6 | MUST | Registry credentials (API keys, OIDC client secret, htpasswd entries) are never committed, echoed in logs, or written into any repo; CI credentials live in GitHub encrypted secrets or runner-local config only (SAFETY-2/IMG-6). Verified: repo grep + run-log scan clean at M1 acceptance. |
| AUTH-7 | MAY | CEL conditions on release-bearing repos (zot `accessControl` conditions): digest-only pushes for `releases/**`, time-boxed grants. Mirrors the docs' `prod/**` example; pairs with IMG-2. Verified: a mutable-tag push to a digest-only repo is rejected with the policy's message. |

### 2.3 Image build & publish (IMG)

| ID | Level | Requirement |
|---|---|---|
| IMG-1 | MUST | Post-merge (push to `main`) of a containerized project triggers a build on a self-hosted runner: `linux/arm64`, native (no qemu emulation), from the project's Containerfile/Dockerfile at the merged commit. Verified: run log shows the merged SHA and an arm64 manifest. |
| IMG-2 | MUST | Every pushed image carries **two tags**: a human tag (`:vN`, mutable, for continuity with existing fleet convention) and an immutable `:sha-<short>` tag; the push step records the digest in the run log. Verified: digest retrievable from registry API for the run. |
| IMG-3 | MUST | The publishing workflow records the bump as a **pull request against this repo** (`clusters/dev/apps/<project>/image.yaml`, the single-file published-version record), opened by CI with a fine-grained PAT scoped to this repo (Contents: write, Pull requests: write, expiry set) stored as a secret in the caller repo (decision 21). The PR body carries the change description forward from the build/publish: tags, digest, source SHA, commits since the last publish, run URL. The workflow's `GITHUB_TOKEN` is caller-scoped and cannot write here; the cluster is never given GitHub write access. Registry-push auth follows AUTH-2 (API key; login shape is a first-run verification item) with AUTH-4 (OIDC workload identity) queued behind its feasibility check. Verified: bump PR opened by the pipeline, human-merged (GOVMAP-2), record updated. |
| IMG-4 | MUST | Build tooling on Bigmac is `container build` (native, zero extra installs). The Air fallback is podman. `ko` MAY be used for pure-Go projects (mac-gateway) as a no-Dockerfile path. Docker/colima/podman-machine are NOT installed on Bigmac. |
| IMG-5 | MUST | Images are built for `linux/arm64` only until a real amd64 need exists; multi-arch is a SPEC amendment, not a silent expansion. |
| IMG-6 | MUST | No secrets (registry creds, tokens) appear in workflow logs or committed files; runner credentials are stored as GitHub encrypted secrets / runner config only (SAFETY-2, AUTH-6). |

### 2.4 GitOps / Flux (FLX)

| ID | Level | Requirement |
|---|---|---|
| FLX-1 | MUST | Cluster state for kiac-dev lives in this repo under `clusters/dev/` (HelmRelease(s), app config, and the flux bootstrap artifacts). The repo is the single source of truth; the cluster converges to it. Verified: manual drift (`kubectl scale`) is reverted by Flux within one interval. |
| FLX-2 | MUST | Flux is bootstrapped against this repo (`flux bootstrap github`, existing repo, path `clusters/dev`, read-only deploy key). The in-cluster flux components (v2.10.1, shipped with kiac) are managed by the bootstrap; controller versions are recorded in the bootstrap commit. Verified: `flux check --pre` and `flux get sources git` clean. **Approval gate: cluster mutation — exact commands shown first (SAFETY-1).** |
| FLX-3 | MUST | Polling is the baseline reconciliation trigger: `GitRepository` interval ≤ 1m. The system fully converges after a merge with webhooks absent/disabled. Verified: recorded run with receiver disabled. |
| FLX-4 | SHOULD | A GitHub webhook (lab4t-platform → `main`) drives the Flux notification-controller receiver, exposed at `hooks.lab4t.xyz` via a Macaddy vhost to the in-cluster receiver Service, with the receiver's shared secret as webhook secret. Verified: merge → reconcile completes in < 30s (recorded), and the webhook payload is rejected without a valid secret. **Approval gate: Macaddy vhost + cluster Service exposure.** |
| FLX-5 | MUST | Webhook failure degrades to FLX-3 silently: no deploy path depends on the webhook being reachable. |
| FLX-6 | MUST | Applications are deployed as HelmRelease(s) referencing registry images — no workstation helm, no `kiac load image` in the normal path. `kiac load image` (via `load-image.sh`) is demoted to bootstrap/disaster use and documented as such. |
| FLX-7 | SHOULD | Rollback = git revert of the bump commit (or `:sha-` tag pin), converged by Flux. Verified: recorded rollback run for lab4t-web. |

### 2.5 Continuous integration (CI)

| ID | Level | Requirement |
|---|---|---|
| CI-1 | MUST | PR checks run on **hosted** `ubuntu-latest` for Linux-buildable projects (lab4t-web, mac-gateway, gameslop): lint + tests, no secrets beyond repo-scoped `GITHUB_TOKEN` read. Free tier covers the fleet's volume. |
| CI-2 | MUST | PR checks for macOS/Swift projects (keelog-swift, teach-me-everything) run on the **self-hosted** Bigmac runner (arm64-native, free — hosted macOS minutes would cost money). Verified: a PR on keelog-swift runs `make test`/`make eval` on the runner. |
| CI-3 | MUST | Self-hosted runners execute **only** for owner-owned repositories (`lindblombr/*` — the whole fleet; decision 22): pushes/tags on `main`, and PR events guarded to same-repo heads (`pull_request.head.repo.full_name == github.repository` — fork PRs skip self-hosted jobs). A repository that ever accepts outside contributions never runs self-hosted jobs. Enforced by `runs-on` labels + caller-side guards; GitHub's first-time-contributor approval flow is the backstop. |
| CI-4 | MUST | The publish pipeline is a **reusable workflow** (`workflow_call`) in this repo; project repos carry a thin `.github/workflows/publish.yml` that calls it with inputs (image name, Containerfile path, tags). Project-specific logic (tests) stays in the project's check workflow. |
| CI-5 | MUST | Publish runs only on `main` (post-merge) or on tags, gated by a GitHub environment (`production`) — the environment's required-reviewer setting, if enabled, is an additional human gate; with it disabled, merge = approval per §2.7. |
| CI-6 | SHOULD | Check workflows record evidence the SPEC flow expects: test counts / pass state posted in the PR (job summary or comment). |
| CI-7 | MAY | Post-merge, when a project's *build shape* changes, a workflow opens a PR against the Homebrew tap formula (DIST-2). Head-based formulas otherwise need no edit. |

### 2.6 Runners (RUN)

| ID | Level | Requirement |
|---|---|---|
| RUN-1 | MUST | A self-hosted GitHub Actions runner runs on Bigmac as a user LaunchAgent (restart on boot/login), labeled `lab4t` + `bigmac` (GitHub adds `self-hosted`, `macOS`, `ARM64` automatically); jobs pin `runs-on: [self-hosted, lab4t, bigmac]`. User-scoped (not a root daemon) because apple/container, the Keychain, and the kubectl context are user-scoped. Registration is per-repo (GitHub has no account-level runners); first instance: `bigmac-lab4t-web` (2026-12-09, v2.338.2, online/idle). Verified: runner online; first job lands with the M3 pipeline. **Approval gate: service install on Bigmac.** |
| RUN-2 | SHOULD | Bigmac is the primary runner (always-on, native arm64, has `container` for builds, kubeconfig for break-glass). The Air MAY register as a secondary `air` runner for when Bigmac is busy; the Air must not be the only runner for any required job. |
| RUN-3 | MUST | Runner registration uses a short-lived registration token; the runner config (`.runner`, `.credentials`) never leaves Bigmac and is never committed (SAFETY-2, AUTH-6). |
| RUN-4 | SHOULD | The runner host has headroom for builds: documented disk/memory budget, and `container system prune`-style hygiene in a monthly runbook entry. |

### 2.7 Governance mapping

| ID | Level | Requirement |
|---|---|---|
| GOVMAP-1 | MUST | This SPEC conforms to the lab4t framework standard (SPEC-1..3, FLOW-1..7): repo with confirmed name (`lab4t-platform`, confirmed 2026-12-07), SPEC-first, PR flow, product surface N/A (platform repo — no user-facing product page; it MAY be linked from the lab4t index as a `section: pages` entry), AGENTS.md in-repo. |
| GOVMAP-2 | MUST | DEPLOY-2 (deploy requires explicit confirmation) is amended for GitOps-managed apps: **the reviewed-and-merged PR is the confirmation**. For publish-pipeline deploys the confirming PR is the **bump PR** in this repo (decision 21): merging it is the deploy confirmation. The amendment is recorded here and in the framework change-flow doc; break-glass manual deploys still require the exact-commands-shown-first loop (SAFETY-1). |
| GOVMAP-3 | MUST | GOV-9/10 (lab4t-web image pipeline with user confirmation) is superseded for lab4t-web by FLX-6/CI-5 once M3 lands; until then the old path remains and `kiac load image` stays available. |
| GOVMAP-4 | MUST | SAFETY-1/2/3 apply unchanged: live-system mutations (registry config, Google OAuth client, flux bootstrap, Macaddy vhosts, runner install) are proposed with exact commands and approved before execution; secrets never committed; lessons learned get written back into this SPEC. |

## 3. Milestones

| M | Scope | Exit criteria | Status |
|---|---|---|---|
| M0 | Decisions locked; repo created (name confirmed); repo populated with SPEC.md, AGENTS.md, `clusters/dev/` skeleton; remaining open questions (§5) resolved | Repo exists, SPEC active, decision log entries 1–17 accepted | DONE 2026-12-07 — repo created public (decision 13); SPEC v0.3.0 + AGENTS.md + skeleton pushed; open questions resolved in issue #1 comments; SPEC activated by the v0.3.0 change set |
| M1 | Registry live on Bigmac with full auth chain: zot running as an apple/container image (digest-pinned `ghcr.io/project-zot/zot:v2.1.24`, loopback publish, per REG-1/decision 19, feature-verified), launchd-wrapped `container start`, Google OAuth client registered, `openid` SSO, API keys issued, accessControl policies per AUTH-3, TLS via Macaddy `registry.lab4t.xyz` vhost, node containerd trust established | REG-1..REG-3 + AUTH-1..AUTH-3, AUTH-6 acceptance runs recorded: SSO login works, API-key push from Bigmac works, anonymous push rejected, anonymous read of `lab4t-web/**` succeeds from a node while an internal repo's anonymous read fails, pulls succeed on all 3 nodes and survive node restart, zui presence (or documented absence) recorded | IN PROGRESS (nearly complete) — registry LIVE 2026-12-09 (user-led): zot container running the pinned image, auth mode verified externally (GET /v2/ → 401 + `WWW-Authenticate: Basic`; LE cert CN=registry.lab4t.xyz via Macaddy; digest pinned; session keys persisted); run script + user LaunchAgent pattern proven. Remaining: acceptance runs recorded in #2 — browser SSO, API-key push from Bigmac, kiac node pull + REG-2 bridge override, zui presence |
| M2 | Flux bootstrap against `clusters/dev`; lab4t-web migrated to HelmRelease pulling from the registry; polling baseline | FLX-1..FLX-3, FLX-6 verified; lab4t-web live from registry image; rollback run recorded | NOT STARTED — **approval gate: cluster mutation (flux bootstrap, HelmRelease apply)** |
| M3 | Runner on Bigmac + reusable publish workflow; lab4t-web end-to-end; AUTH-4 feasibility verified (can `container`/podman present the OIDC-exchanged credential? if not, AUTH-2 fallback stands and AUTH-4 is descoped or deferred) | Merge to main → build → push (digest logged, auth per AUTH-4/2) → bump commit → Flux converges → gateway-verified live page; IMG-1..3, RUN-1 acceptance recorded | IN PROGRESS — runner registered & idle 2026-12-09 (`bigmac-lab4t-web`, user LaunchAgent, v2.338.2); publish pipeline drafted (reusable workflow + bump-PR mechanism, decisions 21–22). Remaining: caller secrets in lab4t-web (ZOT_USER, ZOT_PASSWORD, PLATFORM_BUMP_PAT), first e2e run recorded, AUTH-4 feasibility, `production` environment gate. **Approval gate: the first e2e run pushes images and opens PRs — triggered by a merge to lab4t-web main; show commands before the first trigger** |
| M4 | Webhook acceleration: notification receiver + `hooks.lab4t.xyz` vhost + GitHub webhook | FLX-4 recorded (< 30s merge→reconcile), FLX-5 verified with receiver disabled | NOT STARTED — **approval gate: Macaddy vhost + cluster Service exposure** |
| M5 | Fleet adoption: PR-check matrix (CI-1/CI-2) + publish workflows for mac-gateway, gameslop; tap-formula PR automation (CI-7, MAY) | Each containerized project publishes via the reusable workflow; Swift PR checks green on runner | NOT STARTED |
| M6 | Hardening: pull-through cache (REG-5), artifact publishing (REG-6), backup/prune runbook (REG-7), AUTH-7 CEL conditions, docs; `kiac load image` demoted in lab4t-web scripts/docs | REG-5..7 + AUTH-7 verified or explicitly descoped with decision-log entry | NOT STARTED |

## 4. Decision log

1. **Host-level registry on Bigmac, not in-cluster** (2026-12-07) — cluster
   recovery needs the registry *before* a cluster can pull anything; a
   host-level launchd service is independent of cluster lifecycle and simpler
   to back up. Rejected: in-cluster registry (bootstrap chicken-and-egg),
   registry-as-sidecar-of-Macaddy (no upstream support per Macaddy's current
   route model — Macaddy *fronts* the registry, it does not host it).
2. **Zot as registry software** (2026-12-07) — single homebrew-core binary
   covering OCI images, arbitrary OCI artifacts, pull-through cache, sync, GC,
   htpasswd auth — the whole stated wishlist in one maintained package,
   darwin-arm64 released. Rejected: distribution `registry:2/3` (no artifact
   story, weaker GC/cache, and no brew formula), Harbor (operator + multiple
   components — heavy for one node), GHCR/GitHub Packages (public registry —
   excluded by the no-public-service constraint). *Confirmed further by
   decision 11: zot's native combined auth covers the OIDC+API-token requirement
   that would otherwise argue for Harbor-class software.*
3. **TLS via Macaddy + Let's Encrypt for `registry.lab4t.xyz`** (2026-12-07) —
   reuses the existing edge (DDNS, LE cert management, Macaddy vhost model);
   nodes and clients trust a public CA root with zero per-host config; the same
   path serves LAN and off-LAN clients. Rejected: plain-HTTP + containerd
   `insecure_registries` on every node (per-node config that must survive node
   recreation; fragile), self-signed CA distributed to nodes + runners + Air
   (more moving parts, same trust problem). Node-side name resolution uses a
   bridge/LAN override so node pulls never hairpin through the router (REG-2).
4. **`container build`/`container image push` on Bigmac as the build path**
   (2026-12-07) — apple/container 1.7.1 (verified present) builds
   Containerfiles and pushes to registries natively; the fleet's own toolchain,
   zero installs, arm64-native. Rejected: installing docker/colima/podman on
   Bigmac (unnecessary), building on the Air only (sleeps; not always
   available). Podman-on-Air retained as SHOULD-level fallback (REG-4).
5. **CI commits the tag bump; the cluster never writes to GitHub**
   (2026-12-07) — post-merge workflow pushes the image, then commits the new
   tag into `clusters/` with the built-in `GITHUB_TOKEN`; Flux (read-only)
   converges. Keeps all write logic in one audited place, cluster credentials
   read-only. Rejected: Flux image-automation controller (requires a
   cluster→GitHub write credential and controller state for one line of YAML).
6. **Polling baseline + webhook enhancement, not webhook-only** (2026-12-07) —
   Bigmac is behind NAT/DDNS; a webhook path adds a failure mode that must
   never block deploys. Interval ≤ 1m polling (FLX-3) is the guarantee; the
   webhook (FLX-4) is a latency optimization and a manual "reconcile now"
   button. Rejected: webhook-only (fragile), no webhook at all (kept as a
   valid descoping — M4 is SHOULD, not MUST).
7. **One repo for platform + cluster state** (2026-12-07) — `clusters/dev/`,
   reusable workflows, registry/runner bootstrap scripts, and this SPEC live
   together; Flux watches one path in one repo. Rejected: separate
   config-repo/tooling-repo split (extra moving parts, no payoff at fleet
   scale), hosting in lab4t-framework (violates the standard's portability
   note), hosting in lab4t-web (an app, not the platform).
8. **Merge = deploy approval for GitOps-managed apps** (2026-12-07) — amends
   DEPLOY-2/GOV-10 for this domain: human review of the PR (which contains the
   exact diff that will converge) is the confirmation gate; SAFETY-1 still
   governs break-glass. Rejected: keeping a per-deploy chat confirmation (the
   PR *is* that confirmation, with better records).
9. **Runners: Bigmac primary, Air optional secondary** (2026-12-07) —
   always-on + native toolchain + kubeconfig for break-glass. Rejected:
   runner exclusively on the Air (sleeps, portability), hosted macOS runners
   (paid minutes — violates no-cost constraint).
10. **Repo name: `lab4t-platform`** (2026-12-07) — confirmed by the user
    (FLOW-2 gate satisfied). Rejected: `lab4t-infra`, `lab4t-cicd`,
    `lab4t-delivery` (proposed candidates).
11. **Auth architecture: zot-native combined auth, not edge-OIDC-only;
    off-LAN exposure enabled behind it** (2026-12-07) — zot documents combined
    auth as first-class (browsers/CLI/CI/in-cluster on one registry): `openid`
    SSO (Google — the fleet's existing IdP) gates the UI; **API keys** created
    from the SSO'd UI serve Docker/Podman/containerd/kubelet clients; per-repo
    `accessControl` gives anonymous-read for public-content repos and
    authenticated-everything-else; CEL conditions add policy teeth (AUTH-7).
    This closes the hole edge-OIDC leaves (clients reaching zot directly on the
    bridge/LAN bypass any edge gate) and avoids double-login UX, so Macaddy
    edge OIDC is demoted to an optional MAY layer (AUTH-5). Off-LAN access is
    in scope behind this chain, amending REG-8's v0.1.0 "never exposed by
    default" wording. Rejected: Macaddy-edge-OIDC-only as the sole gate
    (LAN-direct bypass + no API-key story tied to identity), htpasswd-only
    (no SSO, static shared secrets — retained only as bootstrap/legacy
    fallback), Harbor-class registries (robot accounts/PATs zot lacks, at
    Harbor's operational weight).
12. **Secret-less CI pushes via GitHub OIDC workload identity, API-key
    fallback** (2026-12-07) — zot `bearer.oidc` accepts OIDC ID tokens
    (docs' example issuer is literally `token.actions.githubusercontent.com`);
    the publish workflow requests a GitHub OIDC token (`id-token: write`) and
    CEL claim mapping scopes pushes to the project repo at `main` — zero stored
    registry credentials in any pipeline. MUST-level only after M3 verifies the
    client side (`container`/podman presenting the exchanged credential);
    until then AUTH-2 API keys (encrypted secret) are the supported path.
    Rejected: apikey-only (a stored secret in the pipeline — acceptable,
    strictly worse than ephemeral), per-run dynamic htpasswd mutation (no
    rotation API worth the race).
13. **Repo visibility: public** (2026-12-07) — user decision. Consistent with
    the fleet (every repo public; build-from-source transparency); nothing
    sensitive rides in the repo: cluster state is secret-free by SAFETY-2,
    registry credentials live in zot's local config / GitHub encrypted secrets
    / runner config only (AUTH-6). Rejected: private (agent-proposed default —
    overridden by the user).
14. **Tag convention: `:vN` + `:sha-<short>`** (2026-12-07) — user-confirmed
    (issue #1, Q4). Human tag for continuity with the fleet's existing
    convention; immutable sha tag for rollback and forensics (IMG-2 as
    drafted). `clusters/` manifests reference `:vN`; the digest is recorded in
    the publish run log. Rejected: digest-only pins in `clusters/` (breaks the
    `:vN` continuity and makes bump commits unreadable).
15. **Swift projects: checks only, no containerized surface** (2026-12-07) —
    user-confirmed (issue #1, Q5). keelog-swift/TME PR checks run on the
    self-hosted runner (CI-2); no images, no publish pipeline. Reopens only as
    a SPEC amendment if a containerized surface appears (e.g. a docs site).
16. **Webhook approach for M4: public `hooks.lab4t.xyz`** (2026-12-07) —
    user preference (issue #1, Q6). GitHub webhook → notification-controller
    receiver via Macaddy vhost (FLX-4 as drafted); polling stays the
    load-bearing baseline (FLX-3/FLX-5). Rejected: LAN-only receiver with
    runner-triggered reconcile (viable fallback, unnecessary — the DDNS edge
    already serves lab4t.xyz from the internet).
17. **DNS/edge for registry + hooks: Cloudflare CNAMEs, existing :8443
    listener** (2026-12-07) — user-confirmed (issue #1, Q2): user creates
    CNAMEs for `registry` and `hooks`; the existing listener on :8443 + router
    forward serve the new vhosts once added in Macaddy with their target
    backends (vhost creation is user-owned). No new port-forwards. Rejected:
    new router forwards (unnecessary).
18. **Registry install: GitHub release binary, not brew** (2026-12-07) —
    CORRECTS decision 2's install vehicle ("single homebrew-core binary"):
    the homebrew `zot` formula is an unrelated project ("Lightweight coding
    agent harness", zot.sh, v0.5.0) — a name collision caught by the user
    when M1 started. Verified: formula desc/homepage, project-zot org repo
    list (no tap), registry README (no brew instructions). The registry
    installs from the pinned release asset `zot-darwin-arm64` (full build;
    `-minimal` only if the REG-1 parity probe passes on it) plus
    `zli-darwin-arm64`, into a dedicated directory (proposal:
    `~/zot/{bin,config,data,logs}` with a user LaunchAgent on absolute
    paths — no sudo, no brew-prefix collision). Decision 2's software choice
    stands; only its install vehicle was wrong. Rejected: brew formula
    (does not exist for the registry), build-from-source (release binaries
    are official and versioned; source build only if an asset misbehaves).
19. **Run zot as an apple/container container on Bigmac** (2026-12-07) —
    supersedes decision 18's *install vehicle* (user choice; software choice
    of decision 2 and the auth design of decision 11 unchanged). Verified
    before committing: `ghcr.io/project-zot/zot` has `v2.1.24` with a
    linux/arm64 manifest (digest-pinnable; a `v2.1.24-nonroot` variant exists
    for later hardening); `container run -p` accepts `[host-ip:]host-port:
    container-port`, so loopback-only publishing preserves "Macaddy is the
    sole entry point" (REG-8); boot persistence via user LaunchAgent wrapping
    `container start zot` — the proven pattern on this machine (the hindsight
    container definition survived reboots and `container start` restored it).
    Compose is N/A: apple/container implements no Compose, docker stays
    uninstalled (IMG-4), and a single container needs no orchestration — the
    repo holds the exact run script as source of truth, aligned with M3's
    `container build` toolchain. Host-side `zli` admin CLI (release binary,
    `~/zot/bin`) remains useful for apikey/catalog operations. Rejected:
    release binary + launchd (decision 18's vehicle — retained as the
    documented fallback if virtiofs I/O or boot-time runtime readiness bites);
    Docker/Compose (no compose implementation; docker install rejected).
20. **Google OAuth client credentials: Bigmac login Keychain is the store of
    record; `scripts/registry/run-zot.sh` renders the zot config** (2026-12-07)
    — user design call. The run script (added with this change) reads
    `lab4t-zot-google-client-id` / `lab4t-zot-google-client-secret` (account
    `zot-registry`) via `security find-generic-password` and renders
    `~/zot/config/zot.json` (0600, outside any repo) before (re)creating the
    container; secrets never appear in argv, logs, or the repo (AUTH-6) —
    verified: render-path test with scratch credentials showed the secret in
    the 0600 file and absent from stdout/stderr. `seed-secrets` writes them
    interactively (prompt, not argv). Without credentials, `run` refuses
    unless `--allow-anonymous`, which renders a loopback-only bootstrap
    config (anonymous read of public repos + `tmp/**` playground) and warns
    that no Macaddy vhost may be created until the auth chain is live (REG-8).
    Mirrors the Macaddy A-7 pattern (keychain refs, fail-closed). Config
    stanza shapes verified against zot `main` source: `apikey` is a bool,
    `sessionKeysFile` persists UI session keys into the mounted config dir,
    `openid.providers.google` carries `clientid`/`clientsecret`/`claimMapping`
    (username := email so accessControl identities are human-readable).
    Rejected: secrets in a plain on-disk file as the store of record (no
    rotation story, backup leakage), secrets in the repo (SAFETY-2), zot
    reading the Keychain directly (zot runs inside a Linux VM — the macOS
    Keychain is unreachable from the container; render-at-start is the
    bridge).
21. **Bump = pull request via a scoped fine-grained PAT (user chose option
    B + PR twist)** (2026-12-08) — the publish pipeline records each published
    version as a **PR against this repo** editing the single-file record
    `clusters/dev/apps/<project>/image.yaml`, with the change description
    carried over from the build (tags, digest, source SHA, commits since the
    last publish, run URL). Auth: fine-grained PAT scoped to this repo
    (Contents: write, Pull requests: write, expiry set), stored as a secret in
    the caller repo. Long-lived by nature — rotation is a documented chore;
    the user accepted this trade-off explicitly. The human merge of the bump
    PR is the deploy confirmation (GOVMAP-2) — this restores the review gate
    that a direct push would have removed. Authorship is the PAT owner
    (`lindblombr`), not `github-actions[bot]`; the PR body carries full
    provenance. Note: the original IMG-3 premise (workflow's GITHUB_TOKEN
    commits the bump here) is impossible — a reusable workflow's token is
    scoped to the CALLER repo and cannot write cross-repo. Rejected: A
    (runner-local direct push — no review gate), C (workflow_dispatch —
    manual trigger or cross-repo auth), GITHUB_TOKEN direct commit (impossible).
22. **CI-3 amended: self-hosted runners allowed for owner-owned repos**
    (2026-12-08) — user decision ("they are all mine"): every `lindblombr/*`
    repo may run self-hosted jobs, under the trusted-event rules in CI-3
    (pushes/tags on `main` = owner-only writes; PR events guarded to
    same-repo heads; outside-contribution repos never). Runners register
    per-repo (GitHub has no account-level runners; reusable-workflow jobs
    execute in the caller's context) — first instance `bigmac-lab4t-web`,
    user-scoped LaunchAgent because apple/container, the Keychain, and the
    kubectl context are user-scoped (a root daemon would break `container
    build`). Rejected: the original CI-3 public-repo blanket ban (infeasible —
    the whole fleet is public by convention and M3/M5 require self-hosted),
    org-level runners (repo moves would touch tap formulas and product pages —
    revisit at M5 if per-repo instances get unwieldy).

## 5. Open questions — all resolved (2026-12-07, issue #1 comments)

1. ~~Repo name~~ — **resolved**: `lab4t-platform` (decision 10).
2. ~~Off-LAN registry access~~ — **resolved**: in scope behind the AUTH chain
   (decision 11). Sub-choice resolved (decision 17): user creates Cloudflare
   CNAMEs for `registry` and `hooks`; the existing :8443 listener + router
   forward serve the new vhosts — no new port-forwards.
3. ~~Zot vs distribution~~ — **resolved** by decision 11 (zot's native auth
   story settles it). Sub-verification stays in M1: release v2.1.24 feature
   parity with the documented `openid`/`apikey`/`bearer.oidc`/`accessControl`
   stanzas (install vehicle per decision 18).
4. ~~Tag convention~~ — **resolved**: keep `:vN` + `:sha-<short>` (decision 14).
5. ~~Swift project scope~~ — **resolved**: keelog-swift/TME get PR checks only
   (CI-2); no containerized surface (decision 15).
6. ~~Webhook exposure~~ — **resolved**: webhook approach, public
   `hooks.lab4t.xyz` (decision 16); polling remains the load-bearing baseline.
7. ~~Repo visibility~~ — **resolved**: public (2026-12-07, decision 13).

## Appendix A — verified environment facts (2026-12-07)

- **Air (dev host):** macOS 27.2.1 arm64; podman, helm, kubectl, flux CLI
  present; no docker, no gh CLI. Repos present: keelog-swift,
  teach-me-everything, keelog-site, games, sleigher/void-runner html.
- **Bigmac:** macOS 27.2.1 arm64; ssh reachable key-auth (`bigmac.local`);
  kiac v0.14.0; apple/container 1.7.1 with `build`, `image pull/push/save/load`,
  `registry login` (verified via `--help`); helm/kubectl/flux CLIs in
  `/opt/homebrew/bin` (login-shell PATH); `gh` CLI present and authenticated as
  `lindblombr` (ssh protocol); no docker/podman/colima; UTM.app; 696 GiB free.
- **Cluster kiac-dev:** v1.37.0, 3 nodes (control-plane 192.168.64.5, workers
  .3/.4), Debian 13 trixie arm64, containerd 2.3.4, node VMs run under Apple
  container runtime. Flux v2.10.1 in-cluster, helm-controller ready,
  **`bootstrapped: false`, no GitRepository sources** — greenfield GitOps.
- **zot:** the homebrew-core formula `zot` is an **unrelated coding-agent
  harness** (verified via formula desc/homepage, 2026-12-07: "Lightweight
  coding agent harness written in Go", zot.sh, v0.5.0) — a name collision,
  NOT the registry (decision 18). The registry (`project-zot/zot`) has no brew
  formula and no official tap (org repo list verified); latest release v2.1.24
  ships `zot-darwin-arm64` (full, ~195MB) / `zot-darwin-arm64-minimal` (~78MB)
  plus `zli-darwin-arm64`. Official container image `ghcr.io/project-zot/zot:v2.1.24`
  verified multi-arch (linux/arm64 manifest present; `v2.1.24-nonroot` variant
  exists) — install vehicle per decision 19. `container run -p` accepts
  `[host-ip:]host-port:container-port` (Bigmac `--help`, 2026-12-07):
  loopback-only publishing confirmed possible. `registry` (distribution) also
  has no brew formula (404).
  **Docs domains:** `zotregistry.io` has lapsed (parked spam site — do not
  follow its links); authoritative material is the GitHub repo's `examples/`
  dir (fetched 2026-12-07 from `main`: `README-COMBINED-AUTHENTICATION.md`,
  `README-OIDC-WORKLOAD-IDENTITY.md`, `config-policy.json`,
  `config-anonymous-authz.json`, `config-openid-google-credentials.json`,
  `config-bearer-auth.json`). Feature parity of release v2.1.24 with `main`
  docs is an M1 verification item (REG-1), not an assumption.
- **Zot auth facts (from repo examples, 2026-12-07):** combined auth is
  documented first-class (htpasswd/ldap + bearer + openid + apikey + mtls
  combinations); `openid`+`apikey` = browser SSO then API keys for
  Docker/Podman/containerd/kubelet/scripts; `bearer.oidc` = workload identity
  with OIDC issuers (example: `token.actions.githubusercontent.com`), CEL
  claim mapping, `realm`/`service` challenge settings for OCI clients, and
  `/zot/auth/token` exchange endpoint; `accessControl` = per-repo
  `policies`/`defaultPolicy`/`anonymousPolicy`/`adminPolicy` with `read/
  create/update/delete` actions, groups, and CEL `conditions` (examples
  include digest-only pushes and time-boxed access).
- **Zot OIDC paths (from source `main`, 2026-12-07):** `AppNamespacePath =
  /zot`; routes `/zot/auth/login`, `/zot/auth/callback/<provider>`,
  `/zot/auth/logout`, `/zot/auth/token`, `/zot/auth/apikey`; the redirect URI
  is `originFromConfig + /zot/auth/callback/<provider>`, where origin prefers
  `http.externalURL` (else scheme://address:port) — the Google Console entry
  must match the browser-visible origin exactly, port included.
- **Bigmac container CLI + zot config schema (2026-12-07, `--help`/source):**
  `container run` supports `--name` (name = container ID), `-d/--detach`,
  `--platform`, `-p [host-ip:]host-port:container-port`, `--mount
  type=bind,source=…,target=…`; `container list --all --quiet`, `stop`,
  `delete --force`, `logs -n`, `image pull`. zot `AuthConfig` (config.go):
  `APIKey` is a **bool**, `SessionKeysFile` a path, `OpenID.Providers` a map
  of `OpenIDProviderConfig{clientid, clientsecret, claimMapping{username},
  issuer/discoveryURL/authURL/tokenURL overrides}`, `accessControl.repositories`
  with `policies`/`defaultPolicy`/`anonymousPolicy`/`adminPolicy` (shapes per
  repo examples + source). Render-path acceptance run recorded on the Air
  (bash 3.2, scratch Keychain account): auth + anonymous configs valid JSON,
  0600, secret absent from stdout/stderr; refusal path exits 1.
- **CI/build facts (probes 2026-12-08/09):** Bigmac has python3, jq, gh, git,
  curl. `container registry login --password-stdin -u <user> <server>` (secret
  never in argv); `container build -f <path> -t <tag> --platform os/arch`
  (default output `type=oci` → local store); `container image push <ref>`.
  lab4t-web: `Containerfile` at root copies gitignored `build/site/` (needs
  `make sync` = `python3 scripts/sync.py sources.yaml`); `make image` =
  `container build -t lab4t-web:$(TAG) .` (bare name — CI builds
  registry-qualified refs directly); sources.yaml requires 4 sibling repos
  (mac-gateway/web, keelog-swift/site, teach-me-everything/site,
  gameslop/site — none `optional`) → the CI prebuild clones them shallow.
  Runner: v2.338.2 (`actions-runner-osx-arm64`), registered to lab4t-web,
  LaunchAgent `com.lab4t.actions-runner.lab4t-web`, labels self-hosted/macOS/
  ARM64/lab4t/bigmac. Registry live in auth mode: `GET /v2/` → 401 +
  `WWW-Authenticate: Basic realm`; LE cert CN=registry.lab4t.xyz (notAfter
  2027-03-08); zot digest pinned `sha256:d8e10654…`; session keys persisted.
- **Macaddy (mac-gateway) auth facts (from its SPEC.md on Bigmac, 2026-12-07):**
  caddy-security plugin (custom build); A-1 Google/Apple/generic OIDC; A-3
  per-route/per-vhost auth `none|oidc|oauth2` with 401-for-API-routes
  configurable; A-5 allow/deny by email domain/list/group; A-7 keychain-stored
  secrets; M4 auth engine DONE 2026-12-05 (92/92 tests; live login against a
  real IdP still outstanding in Macaddy's own milestones).
- **Edge:** Macaddy terminates lab4t.xyz TLS (LE, valid to 2027-03-05), vhost
  model with upstream routes, "backends that follow the cluster" (HTTPRoute
  resolver); router forwards :80→Mac:8080, TLS site on :8443; Cloudflare DNS,
  DDNS behind NAT.
- **Fleet conventions:** lab4t-web deploys today via
  `scripts/load-image.sh` + workstation helm (`--set-string image=...`);
  GOV-1..17 in lab4t-web SPEC Part II; framework STANDARD.md v0.1.0
  (SPEC/FLOW/PROD/DIST/AGENT/DEPLOY/SAFETY IDs).