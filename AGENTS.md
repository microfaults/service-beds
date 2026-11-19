# service-beds

The system faults-lab measures: a Go port of Google's Online Boutique in `microservices-demo-go/` (eleven services, each its own Go module) with atropos embedded through `atropos.Serve`, plus its k3s manifests and the observability stack. `microservices-demo/` is the upstream original, kept only as reference.

## Workspace

<!-- Shared by the AGENTS.md of all five faults-lab repos; keep the copies in sync. Last verified 2026-11-16. -->
Five sibling git repos are checked out side by side in one workspace folder, written `faults-lab/` below (the folder itself is not a repo):

- `atropos-go`: Go SDK embedded in each service (faults, cache-box record/replay, OTel), plus the `atroposd` sidecar and the `atropos-agent` node agent.
- `manteion-go`: control plane in Go with Postgres. Holds rules and experiments and runs experiment phases.
- `zeus-go`: load generator. Runs k6 workflows and vegeta attacks when manteion asks.
- `service-beds`: the measured system, a Go port of Google's Online Boutique with atropos embedded.
- `manteion-ui`: React operator console for manteion.

zeus sends load to the bed. Each bed service embeds atropos, and every atropos instance long-polls manteion for its desired state; manteion never pushes rules. manteion calls zeus to start and stop load, and dials instance addresses only to read status and cache-box fidelity. The UI calls manteion's API (and, today, Prometheus directly).

Default checkouts lag by months. Before reading code, run `git worktree list` and `git branch -a --sort=-committerdate` and work in the newest tree. On 2026-11-16 those were: atropos-go `feat/atroposd` in `atropos-go/.claude/worktrees/elated-shannon-771fa0`; manteion-go and service-beds `feat/atropos-daemon` in `worktrees/manteion-atropos-daemon` and `worktrees/service-beds-atropos-daemon`; zeus-go `develop` in its main checkout; manteion-ui `mock-mode` in `manteion-ui/.claude/worktrees/mock-mode`. None of them was merged yet.

The lab is a single-node k3s on a home-LAN box at `10.0.0.250` (manteion, Postgres, the Go bed, Prometheus, an OTel collector agent). The owner's Mac runs zeus, the gateway collector, Tempo, Loki and Grafana. The UCSC VMs (vm1, vm2, `2262-cse115b-0*.be.ucsc.edu`) are retired, so docs, manifests and scripts that name them describe history. The box is unreachable off that LAN: run `nc -z -G 5 10.0.0.250 22` before any deploy step, and check on the host what is actually deployed.

The cross-repo knowledge base is `faults-lab/docs` (not under git). `research/` is still valid background. `ONBOARDING-TLDR.md`, `STATUS-2026-08-19.md`, `design/DESIGN-CALLS-cachebox-2026-07-30.md` and the generated `api/` pages predate the pull-based desired-state protocol and the new host; read them as history.

Remotes: `github` (github.com/microfaults, public) is the primary remote; `origin` (git.ucsc.edu) is legacy.

## Commands

Run from the repo root unless noted.

```bash
# What CI's go-verify does, per module (cartservice's module is src/cartservice/src):
(cd microservices-demo-go/src/productcatalogservice && go vet ./... && go build ./...)
# Unit tests exist only in frontend, productcatalogservice, shippingservice,
# recommendationservice and checkoutservice; CI does not run them.
(cd microservices-demo-go/src/frontend && go test ./...)

# Re-vendor every module (tidy + go mod vendor); "add" also writes the local atropos replace:
(cd microservices-demo-go && python3 manage_replace.py sync)

# The faults-lab stack (namespace faults-lab: manteion + Postgres, zeus, overlays/demo of the bed).
# Builds 13 linux/amd64 images tagged with each repo's short HEAD, loads them through a transient
# image-loader pod (no sudo), applies, waits. Sibling trees default to ../manteion-go, ../zeus-go, ../atropos-go.
LAB_SSH=<user>@10.0.0.250 MANTEION_GO=... ZEUS_GO=... ATROPOS_GO=... scripts/lab-up.sh all   # = build load apply
scripts/lab-up.sh render > /tmp/stack.yaml   # offline: retagged, checked stream; budget report on stderr
LAB_SSH=<user>@10.0.0.250 scripts/lab-up.sh status
bash scripts/test-lab-pg-secret.sh            # Postgres Secret script against a stub kubectl
# ALLOW_DIRTY=1 builds the bed from uncommitted changes as <sha>-dirty; the box's Secret
# manteion-postgres is created once by scripts/lab-pg-secret.sh (exit 3 if its PVC outlived it).

# Build the 11 bed images plus atroposd, atropos-init and atropos-agent, and import them into k3s
# with sudo. Serves only overlays/lab (images tagged :lab); faults-lab uses lab-up.sh above:
K3S_SSH=<user>@10.0.0.250 scripts/lab-images.sh   # IMPORT=0 builds only; ONLY_BED=1 skips the atropos images

# Render manifests offline (needs kubernetes-manifests/lab.env, see below):
kubectl kustomize microservices-demo-go/overlays/lab | grep -c 'image: .*:lab$'   # 14
```

- Deploy and verification steps (Mac gateway, `kubectl apply -k microservices-demo-go/overlays/lab`, Prometheus targets, a fault span in Tempo) are the numbered sections of `observability/README.md`. Its "Validating offline on the Mac" section needs no cluster.
- `microservices-demo-go/kubernetes-manifests/lab.env` and `observability/mac/.env` are gitignored; create them from the `.example` files. Left at `lab.env.example`'s `192.0.2.1`, the collector agent exports into a black hole.
- The k3s box has no git, curl, rsync or make. Images are built on the Mac and imported over ssh; nothing is built on the host.
- `microservices-demo-go/tests/endpoint_e2e_test.sh` is an in-cluster smoke test run from a curl pod; see `microservices-demo-go/tests/README.md`.

## Where the code misleads

- Edit `microservices-demo-go/`, not `microservices-demo/`.
- `vendor/` is gitignored, yet every service Dockerfile builds with `-mod=vendor`. The vendored atropos SDK is whatever was last vendored on this machine, not what `go.mod` names. On 2026-11-16 it matched `worktrees/atropos-pin`, while `scripts/lab-images.sh` built the sidecar and agent images from `worktrees/atropos-beds-pin` (through the `worktrees/atropos-go` symlink, overridable with `ATROPOS_GO`). The "pending re-sync" note in `observability/README.md` §3 tracks this.
- Each module's `go.mod` has `replace git.ucsc.edu/microfaults/atropos-go => ../../../../atropos-go`, which resolves to that same symlink. The differing `require` versions (v0.1.3 in most modules, v0.1.0 in cartservice) mean nothing because of the replace.
- CI's go-verify job does not clone atropos-go, so the local replace above has nothing to resolve against in CI.
- Only `recommendationservice` runs atropos as the `atroposd` sidecar with the node agent (lab overlay). `network/packet_loss` and netem latency can only execute there; the in-process services, on the older vendored SDK, fail to decode those rules.
- Every `main.go` sets `Version: "0.1.0"`, which overrides the `MANTEION_SERVICE_VERSION=1.0.0` the manifests set.
- Services register with manteion under their full names (`productcatalogservice`, `cartservice`, ...). The routes each service publishes are the `Routes` it passes to `atropos.Serve` in its `main.go`; for example checkout is `POST /placeorder` on checkoutservice, and `/cart/checkout` is a frontend route.
- The frontend routes with gorilla/mux, so its server spans are named by method alone (`POST`), not `POST /route`.
- In the RED dashboard, "Active services scraped" uses `up{job=~".+service"}`, which excludes `frontend` and always shows one short. `process_*` metrics for recommendationservice measure atroposd, not the app.
- Nothing runs `scripts/reset-online-boutique-state.sh` between phases. Older zeus docs say manteion does; manteion has no reference to it.
- `Walkthrough.md` documents APIs that no longer exist (`atropos.Init`, `FaultAdminHandler`, `MetricsHandler`, `IngressMiddleware`). `scripts/vm-prep/` and `kubernetes-manifests/legacy/` are from the VM era.
- The header comments in `overlays/lab/*.yaml` that say which atropos commit "the beds pin" are half right: the in-process SDK and the sidecar/agent images come from different pins (see above).
- On 2026-11-13 the deploy half of `observability/README.md` showed no sign of having been run on the box. Check the host before assuming which build is live.

## Conventions

- Run `go fmt` and `goimports` on changed Go files. Go 1.25 (the service images build with `golang:1.25.6-alpine`).
- Commits use conventional-commit subjects with a scope (`feat(k8s): ...`, `docs(observability): ...`); one commit per request, files staged by name. The owner manages branches and merges, so do not push or open pull or merge requests unless asked; when asked to push, use `github`.
- `docs/` describes current reality only. Brainstorming specs and implementation plans stay local under `docs/superpowers/`, which is not gitignored here: do not commit them. `docs/plans/` holds older plans, kept as history.
- `microservices-demo-go/src/currencyservice/AGENTS.md` is the original transcompiler brief from the port, not current guidance.

## Read these

- `observability/README.md`: topology, ports, Grafana dashboards and the deploy runbook.
- `microservices-demo-go/tests/README.md`: service ports and endpoint contracts.
- The SDK contract: `atropos-go` worktree `docs/plans/2026-10-30-desired-state-protocol.md`.
