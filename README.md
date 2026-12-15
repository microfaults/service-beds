# service-beds

service-beds is the system that faults-lab measures. It is a Go port of Google's [Online Boutique](https://github.com/GoogleCloudPlatform/microservices-demo) in `microservices-demo-go/`: eleven services, each its own Go module, each calling `atropos.Serve` from its `main.go` so that faults can be injected into it and its traffic recorded. The repository also holds the Kubernetes manifests for the bed and the scripts that deploy the whole lab stack to a single-node k3s box.

The services talk to each other over plain HTTP; no module imports gRPC. Several keep upstream's port numbers anyway.

| Service | Service port | Notes |
|---|---|---|
| `frontend` | 80 (container 8080) | the only service with HTML; routes with gorilla/mux |
| `adservice` | 9555 | |
| `cartservice` | 7070 | module lives in `src/cartservice/src`; the manifest also deploys `redis-cart` |
| `checkoutservice` | 5050 | has a Kafka producer; the `demo` overlay removes Kafka |
| `currencyservice` | 7000 | |
| `emailservice` | 5000 (container 8080) | |
| `paymentservice` | 50051 | |
| `productcatalogservice` | 3550 | |
| `recommendationservice` | 8080 | |
| `shippingservice` | 50051 | |
| `shoppingassistantservice` | 80 (container 8080) | |

`microservices-demo-go/tests/README.md` lists the endpoint contracts.

## Where it sits in faults-lab

Five repositories make up the system, checked out side by side in one folder:

- `atropos-go`: the Go SDK embedded in each service here (faults, cache-box record and replay, OpenTelemetry), plus the `atroposd` sidecar and the `atropos-agent` node agent.
- `manteion-go`: the control plane, in Go with Postgres. It holds rules and experiments and runs experiment phases.
- `zeus-go`: the load generator. It runs k6 workflows and vegeta attacks when manteion asks.
- `service-beds`: this repository.
- `manteion-ui`: the React operator console for manteion.

zeus sends load to the bed. Every atropos instance long-polls manteion for its desired state, and manteion never pushes rules; it dials instance addresses only to read status and cache-box fidelity. Services register with manteion under their full names (`productcatalogservice`, `cartservice`), and the routes a service publishes are the `Routes` it passes to `atropos.Serve`.

## Layout

| Path | Status |
|---|---|
| `microservices-demo-go/src/` | Live. The eleven services. |
| `microservices-demo-go/kubernetes-manifests/` | Live. The kustomize base: one file per service, the OTel collector, Prometheus, Kafka. |
| `microservices-demo-go/overlays/demo`, `overlays/demo-namespace` | Live. What the lab runs: namespace `faults-lab` with its quota, and the lean bed. |
| `scripts/lab-*.sh`, `scripts/lab_manifests.py` | Live. Build, render, apply and smoke-test the lab. |
| `microservices-demo-go/tests/` | An endpoint smoke test run from a curl pod inside the cluster. Its README still names namespace `default`. |
| `microservices-demo-go/overlays/lab` | History. The retired-VM deployment: namespace `default`, a NodePort, a ClusterRole, hostPath volumes, a privileged DaemonSet. |
| `microservices-demo-go/kubernetes-manifests/legacy/`, `scripts/vm-prep/` | History, from the same VMs. |
| `Walkthrough.md` | History. It documents atropos APIs that no longer exist (`atropos.Init`, `FaultAdminHandler`, `MetricsHandler`, `IngressMiddleware`). |
| `observability/` | `README.md` describes the retired-VM topology, and its deploy runbook must not be applied to the lab box. `mac/` is the Docker Compose gateway stack (Tempo, Loki, Grafana) that topology used; the `demo` overlay does not export to it. |
| `docs/plans/` | Executed plans, kept as history. |

`overlays/lab` is also the only place where a service (`recommendationservice`) runs atropos as the `atroposd` sidecar with the node agent. In the `demo` overlay all eleven services run atropos in process, so network rules such as `network/packet_loss` are skipped there as unsupported.

## Building and checking a service

Go 1.27: every service module declares `go 1.27.3`, and the Dockerfiles build with `golang:1.27.4-alpine`.

Each service's `go.mod` replaces the atropos module with a local path, `../../../../atropos-go` (one `../` more for cartservice). That resolves to a directory named `atropos-go` next to this repository's root, so nothing builds without an atropos-go checkout or symlink there. The `require` versions in `go.mod` (v0.1.3 in most modules, v0.1.0 in cartservice) have no effect because of the replace; the code you get is whatever that directory holds.

```bash
# vet and build one module (cartservice's module is src/cartservice/src)
(cd microservices-demo-go/src/productcatalogservice && go vet ./... && go build ./...)

# unit tests exist in frontend, productcatalogservice, shippingservice,
# recommendationservice and checkoutservice
(cd microservices-demo-go/src/frontend && go test ./...)
```

Images are a separate matter. `vendor/` is gitignored, yet every Dockerfile builds with `-mod=vendor`, so the vendor trees must exist before any image build:

```bash
cd microservices-demo-go
python3 manage_replace.py sync     # go mod tidy, then go mod vendor, in every module
python3 manage_replace.py add      # the same, after (re)writing the atropos replace
python3 manage_replace.py remove   # drop the replace, then tidy and vendor
```

`run_vendor.sh` (called by all three) puts `${GO_BIN_DIR:-/usr/local/go/bin}` at the front of `PATH`. The atropos code an image contains is whatever was last vendored on the building machine, which can differ from the sibling checkout if nobody re-ran `sync`. The lab's image tags include a hash of the vendor tree for that reason.

## Script tests

The deploy scripts have offline tests that need neither Docker nor the box:

```bash
(cd scripts && /usr/bin/python3 -m unittest test_lab_manifests)   # the manifest gate
bash scripts/test-lab-pg-secret.sh      # Postgres Secret script, against a stub kubectl
bash scripts/test-lab-demo-secret.sh    # demo edge Secret script, against a stub kubectl
bash scripts/test-lab-up-secrets.sh     # lab-up.sh's Secret steps in apply and status
```

## Continuous integration

The workflows run on [Blacksmith](https://www.blacksmith.sh) runners.

| Workflow | Runs on | What it does |
|---|---|---|
| `ci.yml` | every pull request, every push to `develop` or `main` | the checks, on arm64 |
| `ci-x64.yml` | a pull request labelled `ci:x64`, or started by hand | the same checks, on x64 |

The checks live in `checks.yml`:

- `modules` checks this repository out beside atropos-go, at the commit named by `ATROPOS_REF` in the workflow, and runs `go vet`, `go build` and `go test` in every module under `microservices-demo-go/src`, without `vendor/` trees.
- `scripts` runs the four script tests above.

No job builds a service image, because the Dockerfiles need the gitignored `vendor/` trees. Nothing is versioned or published either: `main` is simply the branch `develop` is merged into, and the lab builds its own images with `scripts/lab-up.sh`.

Actions are pinned by commit and Dependabot proposes updates for them. Base images and shared Go dependencies are not on Dependabot: they are brought over when upstream Online Boutique is compared.

## Deploying the lab

`scripts/lab-up.sh` is the only supported way to deploy. It puts manteion with Postgres, zeus, the `demo` overlay of the bed, Prometheus and an OTel collector into namespace `faults-lab` on the k3s box, under a ResourceQuota of 4 CPU and 8Gi. The machine that runs the script prepares the sources and renders the manifests, and needs Go but no Docker. The images are built on the box, in a pod. Everything on the box goes through `kubectl`, over ssh, as a normal user without sudo, and the box is reachable only from its own LAN.

```bash
export LAB_SSH=<user>@<lab-host>     # needed by build, apply, status and restore
export MANTEION_GO=<manteion-go tree> ZEUS_GO=<zeus-go tree>   # defaults: ../manteion-go, ../zeus-go

bash scripts/lab-up.sh all           # build, apply
bash scripts/lab-up.sh tags          # print the 13 image references
bash scripts/lab-up.sh render > stack.yaml
bash scripts/lab-up.sh status
```

Stages run in the order given on the command line.

- `build` builds, on the box, those of the 13 linux/amd64 images whose tag the box lacks: the eleven bed images from each service's source directory, and manteion and zeus from a `git archive` of the commit captured when the script started. While it builds, every Deployment in `faults-lab` is scaled to 0, because the build does not fit the quota beside the running stack; Postgres and the collector stay up. The build runs in a transient `lab-builder` pod (rootless BuildKit), which imports each image into k3s's containerd; there is no registry. `REBUILD=1` builds all 13 again.
- `tags` prints the image references. A bed tag is built from the last commit that touched that service's source directory and a hash of its `vendor/` tree, so a commit elsewhere in the repository re-tags nothing. manteion's tag names its commit and the atropos-go version its `go.mod` requires.
- `render` writes the whole stack as one YAML stream, retagged and checked by `scripts/lab_manifests.py`. The check rejects, among other things, anything outside `faults-lab`, NodePort and LoadBalancer Services, hostPath volumes, privileged containers, untagged or `latest` images, inline Secret data and a resource total over 3900m CPU or 7680Mi memory. Rendering needs no access to the box.
- `apply` refuses to proceed unless all 13 images are on the box, creates the Postgres and demo-edge Secrets once, applies the stack, waits for every rollout and then for the zeus bootstrap, and prints `lab ready`.
- `status` shows pods, Services, PVCs, quota usage and the two bootstrap facts.
- `restore` scales the Deployments back and deletes the `lab-builder` pod. `build` does both itself, also when it fails; `restore` is for a build that was killed before it could.

`build` and `apply` refuse uncommitted changes in a bed service's source directory, and `render` refuses them under manteion-go's or zeus-go's `kubernetes-manifests`; `ALLOW_DIRTY=1` overrides both. Do not run `kubectl apply -k` on `overlays/demo` directly. Every Deployment there uses the Recreate strategy, and a direct apply names untagged images that cannot be pulled, so it stops the running pods and replaces them with nothing.

Two scripts check a deployed lab:

- `scripts/lab-smoke.sh [--out FILE]` runs one experiment through manteion's API with phases `plain`, `catalog-latency-50ms` (+50 ms on `productcatalogservice`) and `plain-end`. It passes when all three complete with requests, the latency phase's p50 rises by at least 25 ms and the last phase comes back to within 25 ms of the first. It needs `MANTEION` (a base URL) or `LAB_SSH`, through which it opens its own tunnel.
- `scripts/lab-demo-smoke.sh [full|enqueue|show RUN_ID|rules|gate]` exercises manteion's public demo routes.

[`AGENTS.md`](AGENTS.md) has the full account: the tag formats, every gate rule, the Secret handling, exit codes, the `SMOKE_*` settings and a list of places where this code misleads a reader.

## Upstream and licence

The services derive from Google's Online Boutique, which is published under the Apache License 2.0. Several dozen files here, mostly manifests and frontend sources, still carry upstream's `Copyright Google LLC` Apache-2.0 header. This repository is licensed under the [Apache License 2.0](LICENSE) too; `NOTICE` records the derivation. Upstream was last compared at its state of 2026-12-14 (after release v0.10.7).

## Project report

This repository is the measured target mesh in Part II of the UCSC master's project report *Safe Evolution and Interventional Fault Attribution in Microservice Meshes* (2026).
