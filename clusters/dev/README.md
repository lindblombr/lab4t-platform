# clusters/dev — Flux GitOps source for kiac-dev

Intentionally a skeleton until **M2** (see `../SPEC.md`): `flux bootstrap
github` against this repo/path, then HelmRelease(s) + app config land here
and the cluster converges to git. Until then nothing in this directory is
applied to any cluster.

- Cluster: `kiac-dev` (Mac Studio "Bigmac", kiac v0.14.0, 3 nodes)
- Source path: `clusters/dev` on `main` of `lindblombr/lab4t-platform`
- Baseline trigger: polling, interval ≤ 1m (FLX-3); webhook acceleration
  is M4 (FLX-4) and must never be load-bearing (FLX-5)