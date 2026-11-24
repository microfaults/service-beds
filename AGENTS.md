# service-beds

The system faults-lab measures: a Go port of Google's Online Boutique in `microservices-demo-go/` (eleven services, each its own Go module) with atropos embedded through `atropos.Serve`, plus its k3s manifests and the observability stack. `microservices-demo/` is the upstream original, kept only as reference.

## Workspace

<!-- Shared by the AGENTS.md of all five faults-lab repos; keep the copies in sync. Last verified 2026-11-18. -->
Five sibling git repos are checked out side by side in one workspace folder, written `faults-lab/` below (the folder itself is not a repo):

- `atropos-go`: Go SDK embedded in each service (faults, cache-box record/replay, OTel), plus the `atroposd` sidecar and the `atropos-agent` node agent.
- `manteion-go`: control plane in Go with Postgres. Holds rules and experiments and runs experiment phases.
- `zeus-go`: load generator. Runs k6 workflows and vegeta attacks when manteion asks.
- `service-beds`: the measured system, a Go port of Google's Online Boutique with atropos embedded.
- `manteion-ui`: React operator console for manteion.

zeus sends load to the bed. Each bed service embeds atropos, and every atropos instance long-polls manteion for its desired state; manteion never pushes rules. manteion calls zeus to start and stop load, and dials instance addresses only to read status and cache-box fidelity. The UI calls manteion's API (and, today, Prometheus directly).

Default checkouts lag by months. Before reading code, run `git worktree list` and `git branch -a --sort=-committerdate` and work in the newest tree. On 2026-11-16 those were: atropos-go `feat/atroposd` in `atropos-go/.claude/worktrees/elated-shannon-771fa0`; manteion-go and service-beds `feat/atropos-daemon` in `worktrees/manteion-atropos-daemon` and `worktrees/service-beds-atropos-daemon`; zeus-go `develop` in its main checkout; manteion-ui `mock-mode` in `manteion-ui/.claude/worktrees/mock-mode`. None of them was merged yet.

The lab is a single-node k3s on a home-LAN box at `10.0.0.250`. Since 2026-11-18 the lab runs there in namespace `faults-lab`: manteion with Postgres, zeus, the lean Go bed (service-beds overlay `demo`), Prometheus and an OTel collector agent, deployed only with service-beds' `scripts/lab-up.sh`. zeus runs in the cluster, not on the owner's Mac; Tempo, Loki and Grafana are not deployed. ssh works as a normal user (`<user>@10.0.0.250`, key auth) with no sudo, and kubectl works for that user. The box also runs the owner's unrelated services; leave everything outside `faults-lab` alone. The UCSC VMs (vm1, vm2, `2262-cse115b-0*.be.ucsc.edu`) are retired, so docs, manifests and scripts that name them describe history. The box is unreachable off that LAN: run `nc -z -G 5 10.0.0.250 22` before any deploy step, and check on the host what is actually deployed.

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

# Offline tests of the deploy scripts:
(cd scripts && /usr/bin/python3 -m unittest test_lab_manifests)   # the manifest gate (lab_manifests.py)
bash scripts/test-lab-pg-secret.sh                                 # Postgres Secret script against a stub kubectl
bash scripts/test-lab-demo-secret.sh                               # demo edge Secret script against a stub kubectl (sh, dash, bash)
bash scripts/test-lab-up-secrets.sh                                # lab-up.sh's Secret steps in apply and status, stubbed
```

## Deploying to the lab box

`scripts/lab-up.sh` is the only current path into the box (namespace `faults-lab`: manteion with Postgres, zeus, the `demo` overlay of the bed, Prometheus, the OTel collector agent). It builds everything on the Mac and runs only kubectl on the box, over ssh, with no sudo.

```bash
export LAB_SSH=<user>@10.0.0.250          # ssh destination; needed by load, apply and status
export ATROPOS_GO=<atropos-go tree>        # required, no default (the sibling path is an old pin)
export MANTEION_GO=<manteion-go tree> ZEUS_GO=<zeus-go tree>   # defaults: ../manteion-go, ../zeus-go
nc -z -G 5 10.0.0.250 22
bash scripts/lab-up.sh all                 # = build load apply
bash scripts/lab-up.sh tags                # the 13 image references this run would build and deploy
bash scripts/lab-up.sh render > stack.yaml # offline: retagged, checked stream; the gate's report on stderr
bash scripts/lab-up.sh status              # pods, services, PVCs, quota usage, the demo edge Secret by name, the two bootstrap facts
bash scripts/lab-smoke.sh [--out FILE]     # three-phase acceptance run through manteion's API
bash scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules] [--out FILE]   # the public demo routes (port 8090)
bash scripts/lab-demo-smoke.sh gate [--repeat N] [--scenario ID] [--out FILE]  # proves each demo scenario; release: gate --repeat 10
```

Stages run in the order given:

- `build`: 13 linux/amd64 images. The 11 bed images come from `scripts/lab-images.sh` (build only). manteion and zeus build from a `git archive` of the commit captured at start, with modules vendored from the file GOPROXY (`LAB_GOPROXY_DIR`, default `~/.cache/faults-lab/goproxy`, filled by `scripts/lab-goproxy-fill.sh`).
- `tags`: prints the 13 references. Tags name content, from commits captured once at start: bed `<src7>-v<vendor8>[-dirty-<diff8>]` (the last commit at or before the captured service-beds commit that touched the service's source directory, a hash of its gitignored `vendor/` tree, and for a dirty source directory a hash of the diff plus untracked files), manteion `<mg7>-a<ag7>` (manteion-go and atropos-go commits), zeus `<zg7>`. A commit outside a service's source directory does not re-tag it.
- `render`: the namespace, manteion-go's and zeus-go's `kubernetes-manifests` and `overlays/demo` as one stream, retagged and checked by `scripts/lab_manifests.py`. Render refuses uncommitted changes under manteion-go's or zeus-go's `kubernetes-manifests`, because their images come from the captured commit; build, load and apply also refuse uncommitted changes in a bed source directory. `ALLOW_DIRTY=1` overrides both. The gate fails on anything outside namespace `faults-lab`, cluster-scoped objects other than the namespace, NodePort or LoadBalancer Services, `externalIPs` or `loadBalancerIP`, `nodePort` or `hostPort`, hostPath, host namespaces, privileged containers, missing or zero resources, untagged or `latest` images, inline Secret data, a Deployment strategy other than Recreate, and a budget over 3900m CPU or 7680Mi memory (the quota is 4 CPU and 8Gi; 100m stays free for the image-loader). The render now totals `TOTAL cpu_req=2625m cpu_lim=3600m mem_req=3534Mi mem_lim=5422Mi`.
- `load`: starts the transient `image-loader` pod (`scripts/lab-image-loader.yaml`), sends only images whose config digest the box's containerd lacks, verifies them, then deletes the pod.
- `apply`: applies the namespace; refuses unless all 13 images are on the box with the local content (with Recreate and no registry, a missing tag would take a workload down); creates Secret `manteion-postgres` once with `scripts/lab-pg-secret.sh` (exit 3 if the Postgres PVC outlived it); creates Secret `manteion-demo-edge` once with `scripts/lab-demo-secret.sh`; applies the stack; restarts workloads whose image was re-sent under an unchanged tag; waits for every StatefulSet, Deployment and DaemonSet rollout.
- Readiness: after the rollouts, apply polls the zeus pod's `bootstrap` container until dataset `demo-products` exists in zeus with rows and workflow `demo-browse` answers 200 in manteion (`BOOTSTRAP_TIMEOUT` 600 s, `BOOTSTRAP_POLL` 10 s), then prints `lab ready`. Pod readiness alone does not show this: the bootstrap container does not gate it. `status` prints the same two facts.

Every bed service waits in its `wait-manteion` init container until manteion answers `/readyz`, so a cold start does not crash-loop the bed.

Secret `manteion-demo-edge` (key `EDGE_SECRET`) holds the value manteion's public demo routes require in the `X-Demo-Edge-Secret` header. manteion reads it at start-up, so apply creates it after the Postgres Secret and before the stack, and a replaced value takes effect only when manteion restarts. `scripts/lab-demo-secret.sh` generates it on the box (64 hex characters from 32 random bytes) and never prints it or puts it on a command line, in a file or in the environment. It never regenerates or rewrites an existing Secret, since the edge proxy holds a copy, and never reads its value; a kubectl that cannot answer is an error, not an absent Secret. Exit 0 when the Secret exists or was created (also when a concurrent run created it first), 3 when it exists without key `EDGE_SECRET` (nothing is changed: add the key, or delete the Secret and re-run, then give the edge proxy the new value), 1 otherwise; apply stops with that code.

`scripts/lab-smoke.sh` runs one experiment with phases `plain`, `catalog-latency-50ms` (+50 ms inline latency on productcatalogservice) and `plain-end`, and passes when all three complete with requests, the latency phase's p50 exceeds the larger plain p50 by at least `SMOKE_MIN_DELTA_MS` (25) and plain-end's p50 exceeds plain's by at most `SMOKE_MAX_RESIDUAL_MS` (25). It talks to `MANTEION` if set; otherwise it opens its own tunnel to `127.0.0.1:18080` through `LAB_SSH`, in `SMOKE_TUNNEL` mode `clusterip` (default: an `ssh -N -L` to Service `manteion`'s cluster IP, nothing runs on the box) or `port-forward` (`kubectl port-forward` on the box, for a box that does not route to cluster IPs). The rule it creates is served only during the latency phase and is disabled on every exit; on failure or interrupt the experiment is cancelled. After a PASS it deletes the rule and fault spec it created (a refused delete is a warning) and keeps the experiment. Exit 0 pass, 1 fail, 2 usage, 129/130/143 on HUP/INT/TERM; `--help` lists the other `SMOKE_*` settings.

`scripts/lab-demo-smoke.sh` drives manteion's public demo routes (Service port 8090) from the LAN. Each run opens one tunnel through `LAB_SSH` (required) to `127.0.0.1:18090` (demo routes) and `127.0.0.1:18080` (operator API), in the same `SMOKE_TUNNEL` modes as `lab-smoke.sh`, and closes it on exit. `full` (the default) touches all seven demo routes and checks, in order: health is 200; a `GET /api/v1/demo/state` without the edge secret is 200 (reads need none) and a POST with a wrong secret (made locally) is 403 `forbidden`; `GET /api/v1/rules` on the demo port is 404 `not_found` and the operator `/readyz` is 200; `GET /api/v1/demo/scenarios` lists at least 4 scenarios with exactly one default, unique ids and the phases `baseline`, `memory` and `cpu` (the two fault phases naming a target and an intensity), every id and target only letters, digits, `_` and `-`; a POST naming a made-up scenario is 400 `bad_request`; an enqueue as `smoke-a` with no body is 201 at position 0 (the queue must be empty when it starts) and reads back as the default scenario, and a second one is 429; `smoke-b` (naming the first scenario that is not the default) and `smoke-c` (body `{}`) are 201 and read back as that scenario and as the default, and a fourth enqueue is 429 `queue_full`, every 429 with a `Retry-After`; `smoke-a`'s event stream reaches its `end` event and the run is the default scenario, completed: phases `baseline`, `memory` and `cpu` in that order, each completed in 40 s with requests, no fault on `baseline` and the catalog's fault, target and intensity on the other two, `fault_observed` true on both (null, false or missing is a failure), at most `SMOKE_MAX_RUN_S` (210) seconds from start to end, and at least 20 samples with a request rate; then the queue drains (empty, with nothing running, on two polls in a row), `runs/recent` lists the run and the operator API's rule list has no enabled `demo-run-*` rule. The scenario checks need a manteion that serves `GET /api/v1/demo/scenarios`; against an older one `full` stops at that step and `gate` does not start. Every mode refuses to start while anything listens on `127.0.0.1:18090` or `:18080` (a tunnel left by `lab-smoke.sh` holds 18080) and sends nothing until `lsof` shows its own ssh holding both ports (without `lsof` it cannot prove that: it says so in a warning and waits until both ports accept a connection). Each request that carries the edge secret first checks that this ssh is still running. curl runs with `-q` and `--noproxy '*'`, so neither a `~/.curlrc` nor a proxy variable (`http_proxy`, `ALL_PROXY`, ...) can log or divert those requests. With the queue filled it waits for three runs (about 7 minutes); `SMOKE_FILL_QUEUE=0` queues only `smoke-a` (and so checks neither the queue limits nor a POST naming a scenario). A client may enqueue once per 5 minutes, so wait that long between `full` runs. `enqueue` (no body: the default scenario) prints `run_id=<id>`, `show RUN_ID` the Run JSON and `rules` `enabled_demo_rules=<n>`. `full`, `enqueue` and `gate` read the edge secret (Secret `manteion-demo-edge`) over ssh into a mode-600 header file that is never printed and is removed on every exit, and, as the public edge will, send it with a client id (`smoke-a` in `full`, `SMOKE_CLIENT` in `enqueue`, each run's own client in `gate`) on every request to the demo port, reads and the event stream included, so manteion counts those reads per client; requests to the operator port never carry it. `show` and `rules` send neither, so they are manteion's one shared client `local` and need no Secret read. The script changes nothing on the server but the runs it queues; they end by themselves (the demo API has no cancel route), and a run of the script that stops early lists them (`gate` only those it has not seen end). Exit 0 pass, 1 fail, 2 usage (also a `gate --scenario` the catalog does not list), 129/130/143 on HUP/INT/TERM.

`gate [--repeat N] [--scenario ID]` proves the demo's scenarios before release. For each scenario in the catalog's order (or only `ID`) it makes `N` runs (default 1, at most 100) one after another, each POSTed with `{"scenario": ID}` as a new client `gate-<scenario>-<n>-<random>`, so the five-minute enqueue limit never applies (a 429 is still waited out as its `Retry-After` asks), and follows each on its event stream to its end. It prints each run's queue position; a run queued at position `P` > 0 waits behind `P` others, so its stream may take `P + 1` times `SMOKE_STREAM_MAX_S`. Before the first run, after each run, and once more `SMOKE_GATE_SETTLE_S` (default 120) seconds after each scenario's last run, it reads every pod of `faults-lab` in one ssh call, read-only: name, UID and, per container, the restart count and the last termination's reason and time, plus `kubectl top pod` (best effort); it never reads a Secret there, and never makes one call per pod (the box's sshd throttled a burst of short connections during the trial). The last of those, the settle read, is there because memory peaks after its phase, so an OOM kill can come after a run's end; it is also the next scenario's "before". A pod gone or with a new UID, or a container whose restart count rose, is a restart; a last termination reason `OOMKilled` that is new since the read before is an OOM kill; either is charged to the scenario whose run or settle read saw it. A target pod whose working set (`kubectl top`) after a run or at the settle read is over `SMOKE_GATE_MEM_MAX_MI` (default 96, of the targets' 128 Mi limit) fails its scenario, and the figure is printed; a target `kubectl top` gives no figure for is reported as `n/a` and fails nothing. After the settle read, when `GET /api/v1/demo/state` shows no run queued or running, it reads the operator API's rules as `rules` does and fails the scenario on any enabled `demo-run-*` rule, naming it; with a run queued or running it says the check is skipped. Then it judges the scenario's proof: in each fault phase `fault_observed` must be true in at least `N - A` of the `N` runs, `A` being `SMOKE_GATE_NULL_ALLOWED` (default 0 when `N` < 10, 1 when `N` >= 10; it must be less than `N`), so a null is allowed `A` times and a false or missing one never. After a restart or an OOM kill (or a refused POST, or a pod read that fails) it starts no new run and makes no further settle read: look at the lab first. At the end, also after a failure or an interrupt (the settle wait included), it prints one line per scenario on stdout, `scenario=ID runs=N completed=N memory_observed=T/F/N cpu_observed=T/F/N null_allowed=A proof=ok|failed:PHASES|unjudged restarts=N oom_kills=N demo_rules=N|skipped|failed|n/a target_memory=SERVICE:BEFORE->AFTER target_memory_max=SERVICE:MAX` (each phase's `fault_observed` true/false/null counts; the phases that had too few true, or `unjudged` when the gate stopped before the scenario's settle read; the number of enabled `demo-run-*` rules; the targets' `kubectl top` memory before the scenario's first run and at its settle read, and the highest after a run or at the settle read, `n/a` without metrics), and `--out FILE` writes the same as JSON with the run ids and the enabled rules' names. It exits 1 when a run did not complete as the scenario it asked for, a `fault_observed` was false or missing, a fault phase had fewer than `N - A` true, a pod restarted or was OOM-killed, a target was over `SMOKE_GATE_MEM_MAX_MI`, or a `demo-run-*` rule was enabled with no run queued or running. A run takes about 2.5 minutes, and each scenario adds its settle wait. A scenario is released after ten clean runs on the box with no pod restart or OOM kill: `bash scripts/lab-demo-smoke.sh gate --repeat 10` (every scenario, about 110 minutes for four) exits 0, or `--scenario ID --repeat 10` for one.

History, not to be applied to the box: `overlays/lab`, the deploy runbook in `observability/README.md` and `scripts/lab-images.sh`'s import path (`IMPORT=1`, sudo on the target) come from the retired VMs. They use namespace `default`, a NodePort, a ClusterRole, hostPath volumes and a privileged DaemonSet. Do not run `kubectl apply -k` on `overlays/demo` either: it deploys untagged images, which cannot be pulled, after Recreate has stopped the running pods.

Notes:

- `microservices-demo-go/kubernetes-manifests/lab.env` and `observability/mac/.env` are gitignored; create them from the `.example` files (`lab-up.sh` copies `lab.env.example` when `lab.env` is missing). The demo overlay drops the gateway export, so `lab.env`'s address does not matter there.
- The k3s box has no git, curl, rsync or make. Images are built on the Mac and sent through the image-loader pod; nothing is built on the host.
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
- `observability/README.md` describes the retired-VM setup; its deploy half was never run on the box. Check the host before assuming which build is live.

## Conventions

- Run `go fmt` and `goimports` on changed Go files. Go 1.27: every module declares `go 1.27.3`, and the service images and CI's go-verify job build with `golang:1.27.4-alpine`.
- Commits use conventional-commit subjects with a scope (`feat(k8s): ...`, `docs(observability): ...`); one commit per request, files staged by name. The owner manages branches and merges, so do not push or open pull or merge requests unless asked; when asked to push, use `github`.
- `docs/` describes current reality only. Brainstorming specs and implementation plans stay local under `docs/superpowers/`, which is not gitignored here: do not commit them. `docs/plans/` holds older plans, kept as history.

## Read these

- `observability/README.md`: the retired-VM observability topology, ports and Grafana dashboards (history; its deploy runbook must not be applied to the box).
- `microservices-demo-go/tests/README.md`: service ports and endpoint contracts.
- The SDK contract: `atropos-go` worktree `docs/plans/2026-10-30-desired-state-protocol.md`.
