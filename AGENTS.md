# AGENTS.md — lab4t-platform

> Instructions for AI agents (and humans) working in this repository.
> This file is a projection of the [lab4t-framework STANDARD](https://github.com/lindblombr/lab4t-framework)
> — where this file and the standard disagree, the standard wins and this
> file is a bug.

## What this project is

The lab4t fleet's CI/CD & delivery platform: a local Zot OCI registry on
Bigmac, Flux GitOps for the kiac-dev cluster (`clusters/dev/`), and GitHub
Actions PR-check/publish pipelines. Normative spec: `SPEC.md` (v0.4.0,
active — M0/M1 landed, M3 in progress). This repo is infrastructure, not a
product: no product page, no end-user binaries.

## The rules (from the framework standard)

1. **Spec first.** Material changes update `SPEC.md` in the same change set.
   Code that contradicts the spec is a bug — fix code or amend spec, never
   diverge.
2. **Issue-driven.** Work starts as a GitHub issue (problem, approach,
   acceptance criteria). Branches reference it; PRs close it (`Closes #<n>`).
3. **Humans merge.** Agents prepare branches and PR content and stop at
   *ready for review*. Never self-merge without explicit approval.
4. **Verify before claiming done.** Report real output tails, not summaries
   of what should have passed. Acceptance runs are recorded against the
   requirement IDs in `SPEC.md`.
5. **Deploy loop:** after merge, GitOps converges the cluster (FLX); nothing
   is deployed by hand from a workstation. Break-glass deploys follow the
   GOVMAP-2 amendment: show exact commands, get explicit confirmation.
6. **Push to origin is the final step**, after verification: remote reachable,
   fast-forward (or divergence surfaced), nothing sensitive in history.
7. **Live systems are read-only until proven otherwise.** Any state change
   (Bigmac services, Google Cloud Console, Macaddy config, cluster, runners)
   is shown and approved first, every time (SAFETY-1). Macaddy vhost creation
   for this project is user-owned (2026-12-07); agents propose the vhost
   spec, the user applies it.
8. **Secrets never ride along.** Never committed, echoed, or written to any
   file (AUTH-6). Google OAuth client secret, zot API keys, runner config:
   live on Bigmac or in GitHub encrypted secrets only.

## Project-specific commands

No build yet (M0 — repo scaffold). Commands land with the milestones that
introduce them; planned shape:

```bash
# M1: registry bootstrap        scripts/registry/  (zot config, launchd plist)
# M2: force reconcile           flux --verbose reconcile source git flux-system
# M3: publish pipeline          .github/workflows/publish.yml (reusable, workflow_call)
```

## Repo map

| Path | What's there |
|---|---|
| `SPEC.md` | The normative specification (REG/AUTH/IMG/FLX/CI/RUN/GOVMAP requirements, milestones M0–M6, decision log, verified-facts appendix) |
| `AGENTS.md` | This file |
| `clusters/dev/` | Flux GitOps source for kiac-dev — HelmReleases + app config land here at M2 (skeleton for now) |
| `.github/workflows/publish.yml` | Reusable publish workflow (`workflow_call`, decision 21): build linux/arm64 on the Bigmac runner → push `:vN` + `:sha-<short>` → open the bump PR. Callers: thin `publish.yml` in each project repo (lab4t-web first). PR-check workflows land at M5. |
| `scripts/registry/run-zot.sh` | Registry container manager (M1, decisions 19–20): `seed-secrets`, `render`, `run`, `boot-start` (LaunchAgent entry), `stop`, `status`, `logs`. Runs on Bigmac. |
| `scripts/clusters/bump-pr.sh` | Opens the bump PR in this repo from a publish run (decision 21) — `gh api` with the caller-repo fine-grained PAT; never a direct push (GOVMAP-2). |
| `docs/` | M1+: runbooks (registry setup, backup/prune, break-glass) |

## Known pitfalls

- **`zotregistry.io` is dead** — the domain lapsed into a parked spam site.
  Authoritative zot material: the GitHub repo's `examples/` dir (configs +
  READMEs, including combined auth and OIDC workload identity). See SPEC
  Appendix A.
- **brew's `zot` is NOT the registry** — the homebrew formula `zot` is an
  unrelated coding-agent harness (zot.sh). The OCI registry (project-zot/zot)
  has no brew formula and no official tap; it runs as an apple/container
  container from `ghcr.io/project-zot/zot` (digest-pinned, loopback-only port
  publish, SPEC decisions 18–19). Lesson: verify a formula's identity (desc/
  homepage), never just its existence.
- **zot feature parity is a version question** — the auth stanzas
  (`openid`/`apikey`/`bearer.oidc`/`accessControl`) are verified against
  `main` docs/source, not yet against the running image. REG-1 gates this at
  M1; never assume the installed version has them.
- **Google redirect URIs are origin-exact** — zot builds
  `<externalURL>/zot/auth/callback/<provider>`; a port mismatch (`:8443`) or
  trailing-slash difference breaks the flow. Set `http.externalURL` to
  exactly the origin the browser uses and register that URI in Google
  Console (plus the port variant if applicable).
- **Node pulls must not hairpin the router** — kiac nodes resolve
  `registry.lab4t.xyz` to the Mac's bridge/LAN address (REG-2); router NAT
  loopback is not the design.
- **The historical deploy path is frozen, not extended** — `kiac load image`
  + workstation helm (how lab4t-web deploys today) is bootstrap/disaster-only
  once FLX-6 lands; don't fix bugs in it after M3.
- **A reusable workflow's GITHUB_TOKEN is scoped to the CALLER repo** — it
  cannot write cross-repo. That's why the bump is a PR opened with a
  fine-grained PAT scoped to this repo (decision 21), never a direct commit.
- **Runner jobs must stay user-scoped** — apple/container, the Keychain, and
  the kubectl context are user-scoped on Bigmac; a root LaunchDaemon would
  break `container build` (decision 22).

## Distribution

None — internal platform repo. Not distributed to end users; the fleet's
user-facing distribution remains the Homebrew tap (lindblombr/homebrew),
which CI-7 MAY automate formula PRs for.