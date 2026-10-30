# Observability Stack (k3s agent + Mac gateway) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the bed's single-node in-cluster telemetry stack with a collector *agent* on the k3s host (10.0.0.250) that forwards traces and container logs to a *gateway* stack on the user's Mac (collector gateway + Tempo + Loki + Grafana), keep Prometheus in k3s with exemplars, and wire the bed to the atropos-go `feat/atroposd` branch (one service behind the atroposd sidecar, the atropos-agent DaemonSet) so a fault span, a trace-correlated log line and an exemplar are all visible in Grafana.

**Architecture:** k3s keeps a Service named `otel-collector:4317` in front of a `otel/opentelemetry-collector-contrib` DaemonSet (OTLP + `filelog`, `k8sattributes`, `resourcedetection`, `memory_limiter`, `batch`) that exports OTLP to `${MAC_GATEWAY_ADDR}:4317`; Prometheus stays in k3s (static targets, `--enable-feature=exemplar-storage`, NodePort 30090) and additionally scrapes the sidecar control port 16020 and the gateway's spanmetrics endpoint `${MAC_GATEWAY_ADDR}:8889`. The Mac runs docker compose: a gateway collector (tail sampling that always keeps `atropos.*`/error traces, `spanmetrics` + `servicegraph` connectors, OTLP → Tempo, OTLP/HTTP → Loki `/otlp`, Prometheus exporter on :8889), Tempo 2.8 (local storage), Loki 3.5 (single binary, OTLP ingestion, structured metadata), Grafana 12 with provisioned datasources and the three existing dashboards. The bed's `go.mod`s point at the branch through the existing `manage_replace.py`/`run_vendor.sh` toggle; images are cross-built on the Mac and imported with `k3s ctr images import`; a kustomize overlay `overlays/lab` adds image tags, the atropos-agent DaemonSet and the recommendationservice sidecar.

**Tech Stack:** k3s (containerd, cgroup v2), kustomize (`kubectl kustomize`, v5.8.1), OpenTelemetry Collector Contrib 0.136.0, Prometheus v2.53.0, Grafana Tempo 2.8.1, Grafana Loki 3.5.3, Grafana 12.1.0, Docker Desktop (buildx, compose v5), Go 1.25.6 (Dockerfiles) / Go 1.27.2 (Mac), Python 3 + PyYAML 6.0.3 (local extraction helpers only).

**Spec:** The brief for this plan (decided topology and scope, restated under "Decisions from the brief" below) plus ADR-3 in `/Users/pronei/work/faults-lab/atropos-go/.claude/worktrees/elated-shannon-771fa0/docs/plans/2026-09-27-daemon-design-review-2.md` §4 (items 1, 5, 6, 7, 10) and §5 ("Dashboards `by (service)`; `tracesToLogs` datasource"). Current-state facts with line numbers: research notes section C (`research-review-facts.md`, 2026-09-27), re-verified against the worktree on 2026-10-30 and cited inline below.

## Decisions from the brief

- Host `10.0.0.250`: k3s single node, namespace `default`, already runs manteion + Postgres. It gets: the Go bed, Prometheus, the collector **agent** DaemonSet, the atroposd sidecar (one service) and the atropos-agent DaemonSet.
- The user's Apple Silicon Mac runs the load generator and the **gateway** stack via docker compose. Its LAN address is the parameter `MAC_GATEWAY_ADDR` (unknown now; set in two files, see Task 2 and Task 5). Telemetry from 10.0.0.250 reaches `MAC_GATEWAY_ADDR:4317` (insecure, LAN).
- Prometheus NodePort: **30090** (Grafana on the Mac reads `http://10.0.0.250:30090`). Legacy Grafana kept NodePort 30030 under `legacy/`.
- The in-cluster Tempo, Grafana and the old collector move to `kubernetes-manifests/legacy/` (still applicable on their own, never together with the base).
- Sidecar target service: **recommendationservice** (reuses the branch's patch `deploy/sidecar/kustomize/recommendationservice-sidecar.yaml`; port 8080, no raw-TCP dependencies).

## Repository layout facts the plan relies on (verified 2026-10-30)

- Worktree: `/Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon`, branch `feat/atropos-daemon` at `f1fda1d` (== `develop`). All paths below are relative to it unless absolute.
- atropos-go branch worktree: `/Users/pronei/work/faults-lab/atropos-go/.claude/worktrees/elated-shannon-771fa0` (branch `feat/atroposd`, `go.mod` says `go 1.25.5`; deploy assets under `deploy/sidecar/` and `deploy/agent/`).
- `microservices-demo-go/manage_replace.py:6-7` computes `ATROPOS_GO_PATH = <two dirs above microservices-demo-go>/atropos-go`. In this worktree that is `/Users/pronei/work/faults-lab/worktrees/atropos-go`, which today is a **stale symlink → `atropos-refactor`** (July 2026). Task 8 re-points it to the `feat/atroposd` worktree.
- `manage_replace.py:40-47` (`add`) runs `go mod edit -replace`, `go mod tidy` per module under `src/`, then `run_vendor.sh:7-19` vendors the 11 service modules. Every service Dockerfile builds with `go build -mod=vendor` from a `COPY . .` context (e.g. `src/frontend/Dockerfile:10-15`) and is cross-build ready (`--platform=$BUILDPLATFORM`, `TARGETARCH`).
- Service `go.mod`s require `git.ucsc.edu/microfaults/atropos-go v0.1.3` (cartservice: `v0.1.0`, `src/cartservice/src/go.mod:6`); no `replace` lines today.
- Base manifests: `kubernetes-manifests/kustomization.yaml:17-35` lists the resources; service manifests set `COLLECTOR_SERVICE_ADDR=otel-collector:4317`, `MANTEION_URL`, `MANTEION_ADVERTISE_ADDR=$(POD_IP):<port>` (e.g. `frontend.yaml:66-99`, `recommendationservice.yaml:61-77`). Pods run `runAsNonRoot: true, runAsUser: 1000` (`recommendationservice.yaml:32-36`).
- Current stack: `otel-collector.yaml:7-28,45` (contrib 0.100.0, no processors, no logs pipeline, spanmetrics + prometheus :8889), `tempo.yaml:38` (2.6.1), `prometheus.yaml:6-50,67-69,80-90` (v2.53.0, static targets, ClusterIP), `grafana.yaml:17-34,70,136-140` (11.6.0; Tempo `tracesToLogs`/`lokiSearch` point at the Prometheus UID; NodePort 30030), `grafana-dashboards.yaml` (710 lines: `atropos-overview` :6-384, `boutique-services-red` :386-618, `experiment-hypothesis` :620-710; templating datasource as a bare string :22; spanmetrics names `calls_total`/`duration_milliseconds_bucket` :569,585; atropos panels `sum … by (service)` :693-705).
- SDK facts (branch): OTLP endpoint precedence config > `OTEL_EXPORTER_OTLP_ENDPOINT` > `COLLECTOR_SERVICE_ADDR` > `localhost:4317` (`internal/instrument/telemetry.go:51-65`); the **gRPC branch passes the value verbatim to `otlptracegrpc.WithEndpoint` (`telemetry.go:89-91`)**, which needs `host:port`; only the (unused) HTTP branch strips a scheme (`:74-79`). No log exporter, no metric SDK (`go.mod:8-13`); logs are `slog`/logrus to stdout. `ATROPOS_HOST=sidecar` makes an embedded `Serve` passive, tracing only (`serve.go:151-163`). Series: `http_server_*{method,status_code,service}`, `http_client_*{method,status_code,target}`, `atropos_cachebox_{hits,misses,records}_total` (no labels), `atropos_fault_injections_total{fault_type,injection_point}`, `atropos_proxy_overhead_seconds{point}`, `atropos_rules_unsupported_total{category}` (`internal/metrics/metrics.go:19-86`). Sidecar env: `internal/atroposd/config.go:123-146` (`ATROPOS_SERVICE`, `ATROPOSD_CAPTURE`, `ATROPOSD_INBOUND_PORTS`, `ATROPOSD_RAW_TCP_PORTS`, `ATROPOSD_AGENT_SOCKET`, `ATROPOS_POD_UID`, …); control port `:16020` serves `/metrics`, `/atropos/health`, `/admin/*` (`internal/instrument/control_surface.go:43-59`). The agent creates its socket `0666` (`internal/agent/server.go:104`). Admin faults match every request regardless of injection point (`internal/instrument/admin_fault.go:39`) and are reaped after `max(3×poll, 30s)` while connected to manteion (`admin_fault.go:156-162`).
- No bed service logs a trace id today (grep `trace_id|TraceID` over `src/` is empty); the frontend request log is `src/frontend/middleware.go:57-83` (logrus JSON, fields `timestamp`/`severity`/`message`, `src/frontend/main.go:57-65`).
- Mac tooling: `kubectl` v1.37.0 (bundled kustomize v5.8.1), `docker` 29.8.1 + compose v5.5.1 + buildx, `skaffold` v2.25.0, `go` 1.27.2, `jq`, `python3` 3.14 with PyYAML 6.0.3 (import works **without** `-I`). No `yq`, no standalone `kustomize`, no `promtool` (use the Prometheus image).

## Global Constraints

- Work only on branch `feat/atropos-daemon` in `/Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon`; never touch `.claude/`, `worktrees/`, `gus/`, `docs/superpowers/`.
- Conventional commits; every commit message ends with the trailer line `Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>`.
- Image tags are pinned and verified with `docker manifest inspect` before first use: `otel/opentelemetry-collector-contrib:0.136.0`, `prom/prometheus:v2.53.0`, `grafana/tempo:2.8.1`, `grafana/loki:3.5.3`, `grafana/grafana:12.1.0`, `busybox:1.37.0`. If a tag does not exist, take the newest patch tag of the same minor from the registry, use it everywhere the plan names the old one, and record the substitution in the commit body.
- The Service name `otel-collector` with port `4317` is preserved (every service manifest's `COLLECTOR_SERVICE_ADDR=otel-collector:4317` keeps working).
- `OTEL_EXPORTER_OTLP_ENDPOINT` is set as **`otel-collector:4317` (no scheme)** on apps and sidecars: the branch's gRPC exporter does not strip a scheme (`telemetry.go:89-91`), so the brief's `http://otel-collector:4317` form would break trace export. `OTEL_LOGS_EXPORTER=otlp` is set as requested but is a no-op for the current SDK (no log exporter); logs reach Loki through the agent's `filelog` receiver.
- Spanmetrics metric names stay `calls_total` / `duration_milliseconds_bucket` with labels `service_name`, `span_kind`, `span_name`, `status_code` (the gateway connector sets `namespace: ""` and histogram unit `ms`); all three dashboards keep those names.
- Every Prometheus scrape job sets `honor_labels: true` and a static `service: <name>` label, so the atropos counters carry `service` while the SDK's own `service` label on `http_*` series is never renamed to `exported_service`.
- Validity gates run in every YAML task: `kubectl kustomize <dir>`, collector `validate --config`, `promtool check config`, `loki -verify-config`, `docker compose config`, `jq -e`.
- Prometheus NodePort 30090; Grafana/Tempo/Loki UI ports bind to `127.0.0.1` on the Mac; only 4317/4318/8889 bind to all interfaces.
- `kubernetes-manifests/lab.env` and `observability/mac/.env` are git-ignored; their `.example` twins are committed.

## Review Focus

1. **Gateway unreachable (Mac asleep, wrong `MAC_GATEWAY_ADDR`, firewall).** Expected: the agent keeps running, buffers in its sending queue, logs retries, drops after `max_elapsed_time`; no app pod restarts; Prometheus shows `otel-gateway` down. Pinned by Task 2's `sending_queue`/`retry_on_failure` config and Task 12 check 9 (stop/start the gateway).
2. **Non-JSON container log lines** (atroposd `slog` text, adservice/productcatalog std `log`). Expected: ingested verbatim, never dropped, no parser error spam. Pinned by the `if:` guards in Task 2's filelog operators and Task 12 check 7b.
3. **JSON log lines without `trace_id`** (checkoutservice, before/without the SDK log bridge). Expected: parsed body/severity/timestamp, no trace fields, no collector error per line. Pinned by Task 2's guarded `trace_parser` and Task 12 check 7c (`kubectl logs ds/otel-collector` has no parse errors).
4. **Placeholder `MAC_GATEWAY_ADDR` left in `lab.env`** (`192.0.2.1`). Expected: a loud failure before traffic flows, not a silent black hole. Pinned by Task 12 check 2 (reachability probe from the host before `kubectl apply`).
5. **A scrape target that exposes its own `service` label with a different value** (e.g. the sidecar's `ATROPOS_SERVICE` typo). Expected: the exposed label wins and no `exported_service` label ever appears. Pinned by Task 3's `honor_labels: true` and Task 12 check 4b.

---

## File Structure

k3s side (`microservices-demo-go/kubernetes-manifests/`):

| Path | Responsibility |
|---|---|
| `kustomization.yaml` (modify) | base resource list without Tempo/Grafana; `configMapGenerator` for `lab-endpoints` from `lab.env`; OTEL env patch for the 11 services |
| `otel-collector.yaml` (rewrite) | collector agent: ConfigMap `otel-collector-conf`, ServiceAccount + ClusterRole + ClusterRoleBinding `otel-collector`, DaemonSet, Service `otel-collector` (4317/4318/8888) |
| `prometheus.yaml` (rewrite) | ConfigMap `prometheus-conf` (`prometheus.yml`: globals, `scrape_config_files`, `otel-agent`, `otel-gateway` via `file_sd`), Deployment (init container renders the gateway target, exemplar storage), Service NodePort 30090 |
| `prometheus-scrape-services.yaml` (new) | ConfigMap `prometheus-scrape-services`: one `<service>.yml` key per scraped bed service (overlays patch a single key) |
| `otel-env-patch.yaml` (new) | JSON6902 patch: `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_LOGS_EXPORTER`, `ATROPOS_POD_NAME` on every service's `server` container |
| `lab.env.example` (new) | `MAC_GATEWAY_ADDR=…` template; `lab.env` git-ignored |
| `legacy/kustomization.yaml` (new) + moved `otel-collector.yaml`, `tempo.yaml`, `grafana.yaml`, `grafana-dashboards.yaml` | frozen in-cluster stack |
| `overlays/lab/kustomization.yaml` (new) | base + image tags `:lab` + atropos-agent + sidecar patches |
| `overlays/lab/atropos-agent-daemonset.yaml` (new) | copy of atropos-go `deploy/agent/daemonset.yaml` with `image: atropos-agent:lab` |
| `overlays/lab/recommendationservice-sidecar.yaml` (new) | Deployment patch: init container (NET_ADMIN, root, `runAsNonRoot: false`), `atroposd` container, `ATROPOS_HOST=sidecar`, emptyDir marker + hostPath agent socket |
| `overlays/lab/recommendationservice-service.yaml` (new) | Service patch: adds port `atropos` 16020 |
| `overlays/lab/prometheus-scrape-recommendationservice.yaml` (new) | ConfigMap patch: scrape `recommendationservice:16020` |

Mac side (`observability/mac/`):

| Path | Responsibility |
|---|---|
| `docker-compose.yml` | gateway collector, Tempo, Loki, Grafana; named volumes; UI ports on 127.0.0.1 |
| `.env.example` | `MAC_GATEWAY_ADDR`, `K3S_HOST=10.0.0.250`, `K3S_SSH`, `PROM_NODEPORT=30090` |
| `otel-gateway/config.yaml` | receivers otlp; memory_limiter, tail_sampling, batch; connectors spanmetrics, servicegraph, forward; exporters otlp/tempo, otlphttp/loki, prometheus :8889 |
| `tempo/tempo.yaml` | Tempo 2.8 local storage, OTLP gRPC bound to 0.0.0.0 |
| `loki/loki.yaml` | Loki 3.5 single binary, tsdb v13, OTLP label config, structured metadata, 72h retention |
| `grafana/provisioning/datasources/datasources.yaml` | Prometheus (exemplars → Tempo), Tempo (tracesToLogsV2 → Loki by `trace_id`, service map, tracesToMetrics), Loki (derived field → Tempo) |
| `grafana/provisioning/dashboards/dashboards.yaml` | file provider for `/var/lib/grafana/dashboards` |
| `grafana/dashboards/{atropos-overview,boutique-services-red,experiment-hypothesis}.json` | extracted from `legacy/grafana-dashboards.yaml`, datasource refs normalised, exemplars enabled on the spanmetrics panels |

Bed + tooling:

| Path | Responsibility |
|---|---|
| `microservices-demo-go/src/*/go.mod`, `go.sum` (modify via `manage_replace.py add`) | `replace git.ucsc.edu/microfaults/atropos-go => ../../../../atropos-go` (depth varies per module) |
| `microservices-demo-go/src/frontend/middleware.go` (modify), `middleware_test.go` (new) | request log lines carry `trace_id`/`span_id` |
| `scripts/lab-images.sh` (new) | cross-build the 11 bed images + `atroposd`, `atropos-init`, `atropos-agent` as `:lab`, `docker save | ssh … k3s ctr images import -` |
| `observability/README.md` (new) | runbook: bring-up order and checks with exact commands |
| `Walkthrough.md` (modify, 3 lines) | pointer to the runbook |

---

### Task 1: Retire the in-cluster Tempo and Grafana into `legacy/`

**Files:**
- Move: `microservices-demo-go/kubernetes-manifests/tempo.yaml`, `grafana.yaml`, `grafana-dashboards.yaml` → `microservices-demo-go/kubernetes-manifests/legacy/`
- Create: `microservices-demo-go/kubernetes-manifests/legacy/kustomization.yaml`
- Modify: `microservices-demo-go/kubernetes-manifests/kustomization.yaml:30-34`

**Interfaces:**
- Produces: `legacy/grafana-dashboards.yaml` (the dashboard source Task 7 extracts from); base document count 44.

- [ ] **Step 1: Move the three files with history**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
mkdir -p legacy
git mv tempo.yaml grafana.yaml grafana-dashboards.yaml legacy/
```

- [ ] **Step 2: Create `legacy/kustomization.yaml`**

```yaml
# Frozen on 2026-10-30: the single-node in-cluster telemetry stack (collector
# gateway + Tempo + Grafana) that the base replaced with a collector *agent*
# forwarding to the Mac gateway (see observability/README.md).
#
# Apply on its own only when the Mac gateway is unavailable:
#   kubectl apply -k microservices-demo-go/kubernetes-manifests/legacy
# Its otel-collector.yaml (added in the next task) owns a Service named
# otel-collector, so it is mutually exclusive with the base's DaemonSet.
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - tempo.yaml
  - grafana.yaml
  - grafana-dashboards.yaml
```

- [ ] **Step 3: Drop the moved files from the base resource list**

In `kustomization.yaml`, replace lines 30-35 (`otel-collector.yaml` … `kafka.yaml`) so the tail of `resources:` reads:

```yaml
 - otel-collector.yaml
 - prometheus.yaml
 - kafka.yaml
```

- [ ] **Step 4: Verify both kustomizations build**

Run:
```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
kubectl kustomize microservices-demo-go/kubernetes-manifests | grep -c '^kind:'
kubectl kustomize microservices-demo-go/kubernetes-manifests/legacy | grep -c '^kind:'
```
Expected: `44` then `8`.

- [ ] **Step 5: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/kubernetes-manifests
git commit -m "chore(k8s): retire the in-cluster Tempo and Grafana into legacy/" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 2: Collector agent DaemonSet (OTLP + filelog → Mac gateway)

**Files:**
- Move: `microservices-demo-go/kubernetes-manifests/otel-collector.yaml` → `legacy/otel-collector.yaml`; Modify `legacy/kustomization.yaml` (add it)
- Create: `microservices-demo-go/kubernetes-manifests/otel-collector.yaml` (new content)
- Create: `microservices-demo-go/kubernetes-manifests/lab.env.example`
- Modify: `microservices-demo-go/kubernetes-manifests/kustomization.yaml` (generator block)
- Modify: `microservices-demo-go/.gitignore` (append `kubernetes-manifests/lab.env`)

**Interfaces:**
- Consumes: nothing from other tasks.
- Produces: Service `otel-collector` (ClusterIP; ports `otlp-grpc` 4317, `otlp-http` 4318, `self-metrics` 8888); ConfigMap `lab-endpoints` key `MAC_GATEWAY_ADDR` (Task 3 reads it); resource attributes on every exported signal: `service.name` (from the SDK, or pod label `app` for logs), `k8s.namespace.name`, `k8s.pod.name`, `k8s.pod.uid`, `k8s.node.name`, `k8s.deployment.name`, `k8s.container.name`; log records with `trace_id`/`span_id` set whenever the JSON line carries them (Task 7's Loki queries and Task 9 rely on this).

- [ ] **Step 1: Verify the image tag exists**

Run: `docker manifest inspect otel/opentelemetry-collector-contrib:0.136.0 > /dev/null && echo OK`
Expected: `OK` (otherwise apply the Global Constraints substitution rule).

- [ ] **Step 2: Move the old collector into legacy and list it there**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
git mv otel-collector.yaml legacy/otel-collector.yaml
```
Then insert `  - otel-collector.yaml` as the first entry under `resources:` in `legacy/kustomization.yaml`.

- [ ] **Step 3: Write the new `otel-collector.yaml`**

```yaml
# OpenTelemetry Collector *agent* (one per node). Receives OTLP from the SDK
# and the atroposd sidecars, tails every container log under /var/log/pods,
# decorates with k8s metadata and forwards traces + logs to the gateway on
# the Mac (MAC_GATEWAY_ADDR from the lab-endpoints ConfigMap, generated from
# lab.env). Metrics stay pull-based: Prometheus scrapes the services and the
# gateway's spanmetrics endpoint directly.
apiVersion: v1
kind: ConfigMap
metadata:
  name: otel-collector-conf
data:
  config.yaml: |
    extensions:
      health_check:
        endpoint: 0.0.0.0:13133
      file_storage:
        directory: /var/lib/otelcol
        create_directory: true

    receivers:
      otlp:
        protocols:
          grpc:
            endpoint: 0.0.0.0:4317
          http:
            endpoint: 0.0.0.0:4318
      filelog:
        include:
          - /var/log/pods/*/*/*.log
        exclude:
          - /var/log/pods/default_otel-collector-*/*/*.log
        start_at: end
        include_file_path: true
        include_file_name: false
        storage: file_storage
        operators:
          # containerd/CRI-O/docker log formats + k8s metadata from the path
          # (k8s.pod.name, k8s.namespace.name, k8s.container.name, k8s.pod.uid).
          - type: container
            id: container-parser
            add_metadata_from_filepath: true
          # Bed services that log logrus JSON: {"timestamp","severity","message",
          # ..., "trace_id","span_id"}. Non-JSON lines (atroposd slog text,
          # std log) pass through untouched because of the guards.
          - type: json_parser
            id: json-body
            if: 'body matches "^\\{"'
            parse_from: body
            parse_to: attributes
          - type: time_parser
            id: json-time
            if: 'attributes.timestamp != nil'
            parse_from: attributes.timestamp
            layout_type: gotime
            layout: '2006-01-02T15:04:05.999999999Z07:00'
          - type: severity_parser
            id: json-severity
            if: 'attributes.severity != nil'
            parse_from: attributes.severity
          - type: trace_parser
            id: json-trace
            if: 'attributes.trace_id != nil && attributes.span_id != nil'
            trace_id:
              parse_from: attributes.trace_id
            span_id:
              parse_from: attributes.span_id
          - type: move
            id: json-message-to-body
            if: 'attributes.message != nil'
            from: attributes.message
            to: body

    processors:
      memory_limiter:
        check_interval: 1s
        limit_mib: 400
        spike_limit_mib: 100
      k8sattributes:
        auth_type: serviceAccount
        passthrough: false
        filter:
          node_from_env_var: K8S_NODE_NAME
        extract:
          metadata:
            - k8s.namespace.name
            - k8s.pod.name
            - k8s.pod.uid
            - k8s.node.name
            - k8s.deployment.name
          labels:
            # Bed pods are labelled app=<service>; gives filelog records a
            # service.name. Never overrides a service.name the SDK already set.
            - tag_name: service.name
              key: app
              from: pod
        pod_association:
          - sources:
              - from: resource_attribute
                name: k8s.pod.uid
          - sources:
              - from: resource_attribute
                name: k8s.pod.ip
          - sources:
              - from: connection
      resourcedetection:
        detectors: [env, k8snode]
        override: false
        timeout: 5s
        k8snode:
          auth_type: serviceAccount
          node_from_env_var: K8S_NODE_NAME
      batch:
        timeout: 1s
        send_batch_size: 1024

    exporters:
      otlp/gateway:
        endpoint: ${env:MAC_GATEWAY_ADDR}:4317
        tls:
          insecure: true
        sending_queue:
          enabled: true
          queue_size: 5000
        retry_on_failure:
          enabled: true
          initial_interval: 5s
          max_interval: 30s
          max_elapsed_time: 300s
      # Optional: add to a pipeline's exporters list to see what leaves the node.
      debug:
        verbosity: basic

    service:
      extensions: [health_check, file_storage]
      telemetry:
        metrics:
          level: normal
          readers:
            - pull:
                exporter:
                  prometheus:
                    host: 0.0.0.0
                    port: 8888
      pipelines:
        traces:
          receivers: [otlp]
          processors: [memory_limiter, k8sattributes, resourcedetection, batch]
          exporters: [otlp/gateway]
        logs:
          receivers: [otlp, filelog]
          processors: [memory_limiter, k8sattributes, resourcedetection, batch]
          exporters: [otlp/gateway]
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: otel-collector
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: otel-collector
rules:
  - apiGroups: [""]
    resources: [pods, namespaces, nodes]
    verbs: [get, watch, list]
  - apiGroups: [apps]
    resources: [replicasets]
    verbs: [get, watch, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: otel-collector
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: otel-collector
subjects:
  - kind: ServiceAccount
    name: otel-collector
    namespace: default
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: otel-collector
  labels:
    app: otel-collector
spec:
  selector:
    matchLabels:
      app: otel-collector
  template:
    metadata:
      labels:
        app: otel-collector
    spec:
      serviceAccountName: otel-collector
      # Root: /var/log/pods/*/*/*.log are root-readable only on k3s.
      securityContext:
        runAsUser: 0
        runAsGroup: 0
      containers:
        - name: otel-collector
          image: otel/opentelemetry-collector-contrib:0.136.0
          args:
            - "--config=/conf/config.yaml"
          env:
            - name: K8S_NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
            - name: MAC_GATEWAY_ADDR
              valueFrom:
                configMapKeyRef:
                  name: lab-endpoints
                  key: MAC_GATEWAY_ADDR
          ports:
            - containerPort: 4317
              name: otlp-grpc
            - containerPort: 4318
              name: otlp-http
            - containerPort: 8888
              name: self-metrics
            - containerPort: 13133
              name: health
          readinessProbe:
            httpGet:
              path: /
              port: 13133
            periodSeconds: 10
          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              memory: 512Mi
          volumeMounts:
            - name: otel-collector-config-vol
              mountPath: /conf
            - name: varlogpods
              mountPath: /var/log/pods
              readOnly: true
            - name: otelcol-storage
              mountPath: /var/lib/otelcol
      volumes:
        - name: otel-collector-config-vol
          configMap:
            name: otel-collector-conf
        - name: varlogpods
          hostPath:
            path: /var/log/pods
            type: Directory
        - name: otelcol-storage
          hostPath:
            path: /var/lib/otelcol-agent
            type: DirectoryOrCreate
---
# Keeps the name every service manifest already uses (COLLECTOR_SERVICE_ADDR).
apiVersion: v1
kind: Service
metadata:
  name: otel-collector
spec:
  internalTrafficPolicy: Local
  ports:
    - name: otlp-grpc
      port: 4317
      targetPort: 4317
    - name: otlp-http
      port: 4318
      targetPort: 4318
    - name: self-metrics
      port: 8888
      targetPort: 8888
  selector:
    app: otel-collector
```

- [ ] **Step 4: Add `lab.env.example`, ignore `lab.env`, generate the ConfigMap**

`microservices-demo-go/kubernetes-manifests/lab.env.example`:
```
# Copy to lab.env (git-ignored) and set the Mac's LAN address, the same value
# as MAC_GATEWAY_ADDR in observability/mac/.env. 192.0.2.1 is a documentation
# address: with it left in place the agent exports into a black hole.
MAC_GATEWAY_ADDR=192.0.2.1
```

Append to `microservices-demo-go/.gitignore`:
```
# Lab endpoints (Mac gateway address); copy from lab.env.example
kubernetes-manifests/lab.env
```

Append to `microservices-demo-go/kubernetes-manifests/kustomization.yaml` (after the `resources:` list, before the commented `components:`):
```yaml
# MAC_GATEWAY_ADDR for the collector agent and Prometheus (lab.env is
# git-ignored; copy lab.env.example first — kustomize refuses to build without it).
configMapGenerator:
  - name: lab-endpoints
    envs:
      - lab.env
generatorOptions:
  disableNameSuffixHash: true
```

- [ ] **Step 5: Validate the collector config with the real binary**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go
T=$(mktemp -d)
python3 - "$T" <<'PY'
import sys, yaml, pathlib
out = pathlib.Path(sys.argv[1])
for doc in yaml.safe_load_all(open("kubernetes-manifests/otel-collector.yaml")):
    if doc and doc.get("kind") == "ConfigMap":
        (out / "config.yaml").write_text(doc["data"]["config.yaml"])
PY
docker run --rm -e MAC_GATEWAY_ADDR=192.0.2.1 -e K8S_NODE_NAME=lab \
  -v "$T/config.yaml:/conf/config.yaml:ro" \
  otel/opentelemetry-collector-contrib:0.136.0 validate --config=/conf/config.yaml && echo VALID
```
Expected: `VALID` (no other output).

- [ ] **Step 6: Verify the base kustomization**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
cp -n lab.env.example lab.env
kubectl kustomize . | grep -c '^kind:'
kubectl kustomize . | grep -E '^kind: (DaemonSet|ClusterRole|ClusterRoleBinding)$' | sort | uniq -c
kubectl kustomize . | grep -B4 '^  name: lab-endpoints' | grep MAC_GATEWAY_ADDR
kubectl kustomize legacy | grep -c '^kind:'
git status --short | grep -c lab.env
```
Expected: `48`; three lines `1 kind: ClusterRole`, `1 kind: ClusterRoleBinding`, `1 kind: DaemonSet`; `  MAC_GATEWAY_ADDR: 192.0.2.1` (kustomize sorts top-level keys, so `data:` precedes `metadata:`, hence `-B4`); `11`; `1` (only `lab.env.example` is untracked; `lab.env` is ignored).

- [ ] **Step 7: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/.gitignore microservices-demo-go/kubernetes-manifests
git commit -m "feat(k8s): otel collector agent DaemonSet forwarding traces and container logs to the Mac gateway" -m "Replaces the in-cluster gateway (now legacy/otel-collector.yaml). filelog with the container operator, k8sattributes (RBAC), resourcedetection, memory_limiter, batch; otlp to \${MAC_GATEWAY_ADDR}:4317 from the lab-endpoints ConfigMap (lab.env)." -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 3: Prometheus in k3s: exemplars, NodePort 30090, sidecar and gateway targets

**Files:**
- Rewrite: `microservices-demo-go/kubernetes-manifests/prometheus.yaml`
- Create: `microservices-demo-go/kubernetes-manifests/prometheus-scrape-services.yaml`
- Modify: `microservices-demo-go/kubernetes-manifests/kustomization.yaml` (add the new resource)

**Interfaces:**
- Consumes: ConfigMap `lab-endpoints` key `MAC_GATEWAY_ADDR` (Task 2).
- Produces: Prometheus at `http://10.0.0.250:30090` (Task 7 datasource); jobs `otel-agent`, `otel-gateway`, and one job per service named exactly as the service; every series from a service job carries `service=<name>` (Task 7 dashboards); ConfigMap `prometheus-scrape-services` keys `<service>.yml` (Task 11 patches `recommendationservice.yml`); mount paths `/etc/prometheus/config`, `/etc/prometheus/scrape.d`, `/etc/prometheus/sd`.

- [ ] **Step 1: Verify the init-container image tag**

Run: `docker manifest inspect busybox:1.37.0 > /dev/null && echo OK`
Expected: `OK`.

- [ ] **Step 2: Rewrite `prometheus.yaml`**

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-conf
data:
  prometheus.yml: |
    global:
      scrape_interval: 10s
    # One file per bed service (ConfigMap prometheus-scrape-services); an overlay
    # replaces a single key when a service moves behind the atroposd sidecar.
    scrape_config_files:
      - /etc/prometheus/scrape.d/*.yml
    scrape_configs:
      - job_name: otel-agent
        static_configs:
          - targets: ['otel-collector:8888']
      # The gateway on the Mac: spanmetrics + servicegraph with exemplars.
      # Target rendered from MAC_GATEWAY_ADDR by the gateway-sd init container.
      - job_name: otel-gateway
        file_sd_configs:
          - files: ['/etc/prometheus/sd/gateway.json']
            refresh_interval: 30s
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: prometheus
spec:
  selector:
    matchLabels:
      app: prometheus
  template:
    metadata:
      labels:
        app: prometheus
    spec:
      initContainers:
        - name: gateway-sd
          image: busybox:1.37.0
          env:
            - name: MAC_GATEWAY_ADDR
              valueFrom:
                configMapKeyRef:
                  name: lab-endpoints
                  key: MAC_GATEWAY_ADDR
          command:
            - sh
            - -c
            - |
              printf '[{"targets":["%s:8889"]}]\n' "$MAC_GATEWAY_ADDR" > /etc/prometheus/sd/gateway.json
              cat /etc/prometheus/sd/gateway.json
          volumeMounts:
            - name: prometheus-sd
              mountPath: /etc/prometheus/sd
      containers:
        - name: prometheus
          image: prom/prometheus:v2.53.0
          args:
            - "--config.file=/etc/prometheus/config/prometheus.yml"
            - "--storage.tsdb.path=/prometheus"
            - "--enable-feature=exemplar-storage"
          volumeMounts:
            - name: prometheus-config-vol
              mountPath: /etc/prometheus/config
            - name: prometheus-scrape-services
              mountPath: /etc/prometheus/scrape.d
            - name: prometheus-sd
              mountPath: /etc/prometheus/sd
          ports:
            - containerPort: 9090
      volumes:
        - name: prometheus-config-vol
          configMap:
            name: prometheus-conf
        - name: prometheus-scrape-services
          configMap:
            name: prometheus-scrape-services
        - name: prometheus-sd
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: prometheus
spec:
  # NodePort 30090: Grafana on the Mac reads http://10.0.0.250:30090 (lab LAN only).
  type: NodePort
  ports:
    - port: 9090
      targetPort: 9090
      nodePort: 30090
  selector:
    app: prometheus
```

- [ ] **Step 3: Create `prometheus-scrape-services.yaml`**

Targets and ports are the ones from the old `prometheus.yaml:13-44`; `honor_labels: true` lets the SDK's own `service` label win on `http_*` series while the static label reaches the label-less `atropos_*`, `process_*` and `go_*` series.

```yaml
# One scrape job per bed service. honor_labels + a static service label: series
# that expose their own `service` (http_server_*, http_client_*) keep it; series
# that do not (atropos_cachebox_*_total, atropos_fault_injections_total,
# process_*, go_*) gain it, so dashboards can `sum by (service)`.
# shoppingassistantservice stays unscraped (mock mode), as before.
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-scrape-services
data:
  adservice.yml: |
    - job_name: adservice
      honor_labels: true
      static_configs:
        - targets: ['adservice:9555']
          labels: {service: adservice}
  cartservice.yml: |
    - job_name: cartservice
      honor_labels: true
      static_configs:
        - targets: ['cartservice:7070']
          labels: {service: cartservice}
  checkoutservice.yml: |
    - job_name: checkoutservice
      honor_labels: true
      static_configs:
        - targets: ['checkoutservice:5050']
          labels: {service: checkoutservice}
  currencyservice.yml: |
    - job_name: currencyservice
      honor_labels: true
      static_configs:
        - targets: ['currencyservice:7000']
          labels: {service: currencyservice}
  emailservice.yml: |
    # Service port is 5000 (targetPort 8080).
    - job_name: emailservice
      honor_labels: true
      static_configs:
        - targets: ['emailservice:5000']
          labels: {service: emailservice}
  frontend.yml: |
    - job_name: frontend
      honor_labels: true
      static_configs:
        - targets: ['frontend:80']
          labels: {service: frontend}
  paymentservice.yml: |
    - job_name: paymentservice
      honor_labels: true
      static_configs:
        - targets: ['paymentservice:50051']
          labels: {service: paymentservice}
  productcatalogservice.yml: |
    - job_name: productcatalogservice
      honor_labels: true
      static_configs:
        - targets: ['productcatalogservice:3550']
          labels: {service: productcatalogservice}
  recommendationservice.yml: |
    - job_name: recommendationservice
      honor_labels: true
      static_configs:
        - targets: ['recommendationservice:8080']
          labels: {service: recommendationservice}
  shippingservice.yml: |
    - job_name: shippingservice
      honor_labels: true
      static_configs:
        - targets: ['shippingservice:50051']
          labels: {service: shippingservice}
```

- [ ] **Step 4: Register the new ConfigMap in the base**

In `kustomization.yaml` add ` - prometheus-scrape-services.yaml` directly after ` - prometheus.yaml`.

- [ ] **Step 5: Validate with promtool from the Prometheus image**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go
T=$(mktemp -d); mkdir -p "$T/config" "$T/scrape.d" "$T/sd"
python3 - "$T" <<'PY'
import sys, yaml, pathlib
out = pathlib.Path(sys.argv[1])
for f, sub in (("prometheus.yaml", "config"), ("prometheus-scrape-services.yaml", "scrape.d")):
    for doc in yaml.safe_load_all(open("kubernetes-manifests/" + f)):
        if doc and doc.get("kind") == "ConfigMap":
            for k, v in doc["data"].items():
                (out / sub / k).write_text(v)
PY
printf '[{"targets":["192.0.2.1:8889"]}]\n' > "$T/sd/gateway.json"
docker run --rm --entrypoint promtool \
  -v "$T/config:/etc/prometheus/config:ro" -v "$T/scrape.d:/etc/prometheus/scrape.d:ro" -v "$T/sd:/etc/prometheus/sd:ro" \
  prom/prometheus:v2.53.0 check config /etc/prometheus/config/prometheus.yml
```
Expected: exit 0 with `Checking /etc/prometheus/config/prometheus.yml` / `  SUCCESS: /etc/prometheus/config/prometheus.yml is valid prometheus config file syntax` and, for the file_sd file, `  SUCCESS: 1 targets found`. Any error names the offending `scrape.d` file or job; exit code non-zero.

- [ ] **Step 6: Verify the kustomization**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
kubectl kustomize . | grep -c '^kind:'
kubectl kustomize . | grep -c 'nodePort: 30090'
kubectl kustomize . | grep -c 'enable-feature=exemplar-storage'
kubectl kustomize . | grep -c 'honor_labels: true'
```
Expected: `49`, `1`, `1`, `10`.

- [ ] **Step 7: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/kubernetes-manifests
git commit -m "feat(k8s): prometheus exemplar storage, NodePort 30090, per-service scrape files, gateway spanmetrics target" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 4: `OTEL_*` and `ATROPOS_POD_NAME` on every service container

**Files:**
- Create: `microservices-demo-go/kubernetes-manifests/otel-env-patch.yaml`
- Modify: `microservices-demo-go/kubernetes-manifests/kustomization.yaml` (`patches:` block)

**Interfaces:**
- Produces: env on container `server` of the 11 service Deployments: `OTEL_EXPORTER_OTLP_ENDPOINT=otel-collector:4317`, `OTEL_LOGS_EXPORTER=otlp`, `ATROPOS_POD_NAME=<metadata.name>` (downward API). `ATROPOS_POD_NAME` is not read by the SDK today (only `ATROPOS_POD_UID` is, by atroposd); it is the forward-looking identity hook the brief asks for.

- [ ] **Step 1: Write the JSON6902 patch**

`otel-env-patch.yaml`:
```yaml
# Applied by kustomization.yaml to every bed service Deployment (container 0 =
# server). The SDK reads OTEL_EXPORTER_OTLP_ENDPOINT before
# COLLECTOR_SERVICE_ADDR (internal/instrument/telemetry.go:51-58) and hands the
# value verbatim to the gRPC exporter, so it must be host:port, not a URL.
# OTEL_LOGS_EXPORTER is honoured once the SDK grows a log exporter (ADR-3 §4.1.8);
# today container logs reach Loki through the agent's filelog receiver.
- op: add
  path: /spec/template/spec/containers/0/env/-
  value:
    name: OTEL_EXPORTER_OTLP_ENDPOINT
    value: otel-collector:4317
- op: add
  path: /spec/template/spec/containers/0/env/-
  value:
    name: OTEL_LOGS_EXPORTER
    value: otlp
- op: add
  path: /spec/template/spec/containers/0/env/-
  value:
    name: ATROPOS_POD_NAME
    valueFrom:
      fieldRef:
        fieldPath: metadata.name
```

- [ ] **Step 2: Reference it from the base kustomization**

Append to `kustomization.yaml` (after `generatorOptions`):
```yaml
patches:
  - path: otel-env-patch.yaml
    target:
      kind: Deployment
      name: ^(adservice|cartservice|checkoutservice|currencyservice|emailservice|frontend|paymentservice|productcatalogservice|recommendationservice|shippingservice|shoppingassistantservice)$
```

- [ ] **Step 3: Verify**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
kubectl kustomize . | grep -c 'name: OTEL_LOGS_EXPORTER'
kubectl kustomize . | grep -c 'name: ATROPOS_POD_NAME'
kubectl kustomize . | grep -c 'otel-collector:4317'
kubectl kustomize . | grep -c '^kind:'
```
Expected: `11`, `11`, `22` (11 × `COLLECTOR_SERVICE_ADDR`, quoted in the sources, + 11 × `OTEL_EXPORTER_OTLP_ENDPOINT` from the patch; the grep deliberately ignores quoting), `49`.

- [ ] **Step 4: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/kubernetes-manifests
git commit -m "feat(k8s): OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_LOGS_EXPORTER and ATROPOS_POD_NAME on every service" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 5: Mac gateway: docker compose, `.env.example`, gateway collector config

**Files:**
- Create: `observability/mac/docker-compose.yml`
- Create: `observability/mac/.env.example`
- Create: `observability/mac/otel-gateway/config.yaml`

**Interfaces:**
- Consumes: nothing (Tempo/Loki/Grafana configs come in Tasks 6-7; compose is written complete here and only `config`-checked).
- Produces: host ports `4317`/`4318` (OTLP in, all interfaces), `8889` (Prometheus exporter, all interfaces), `13133` (health, localhost); compose service names `otel-gateway`, `tempo`, `loki`, `grafana`; metric names `calls_total`, `duration_milliseconds_{bucket,sum,count}` with labels `service_name`, `span_name`, `span_kind`, `status_code`, `http_request_method`, `http_response_status_code` and exemplar labels `trace_id`/`span_id`; `traces_service_graph_request_total` etc.; env names `MAC_GATEWAY_ADDR`, `K3S_HOST`, `K3S_SSH`, `PROM_NODEPORT` (Tasks 7, 10, 12).

- [ ] **Step 1: Write `.env.example`**

```
# Copy to .env (git-ignored by the repo root .gitignore) and fill in.

# LAN address of this Mac as seen from the k3s host. The same value goes into
# microservices-demo-go/kubernetes-manifests/lab.env (MAC_GATEWAY_ADDR).
MAC_GATEWAY_ADDR=

# k3s host: Prometheus NodePort, frontend-external LoadBalancer, ssh for image import.
K3S_HOST=10.0.0.250
K3S_SSH=user@10.0.0.250
PROM_NODEPORT=30090
```

- [ ] **Step 2: Write `docker-compose.yml`**

```yaml
name: atropos-observability

services:
  otel-gateway:
    image: otel/opentelemetry-collector-contrib:0.136.0
    command: ["--config=/etc/otelcol-contrib/config.yaml"]
    volumes:
      - ./otel-gateway/config.yaml:/etc/otelcol-contrib/config.yaml:ro
    ports:
      - "4317:4317"            # OTLP gRPC from the k3s agent (LAN)
      - "4318:4318"            # OTLP HTTP (LAN, unused by the agent)
      - "8889:8889"            # spanmetrics/servicegraph for Prometheus on k3s (LAN)
      - "127.0.0.1:8888:8888"  # collector self-metrics
      - "127.0.0.1:13133:13133"
    depends_on:
      - tempo
      - loki
    restart: unless-stopped

  tempo:
    image: grafana/tempo:2.8.1
    command: ["-config.file=/etc/tempo.yaml"]
    volumes:
      - ./tempo/tempo.yaml:/etc/tempo.yaml:ro
      - tempo-data:/var/tempo
    ports:
      - "127.0.0.1:3200:3200"
    restart: unless-stopped

  loki:
    image: grafana/loki:3.5.3
    command: ["-config.file=/etc/loki/loki.yaml"]
    volumes:
      - ./loki/loki.yaml:/etc/loki/loki.yaml:ro
      - loki-data:/loki
    ports:
      - "127.0.0.1:3100:3100"
    restart: unless-stopped

  grafana:
    image: grafana/grafana:12.1.0
    environment:
      K3S_HOST: ${K3S_HOST:?set K3S_HOST in observability/mac/.env}
      PROM_NODEPORT: ${PROM_NODEPORT:-30090}
      GF_AUTH_ANONYMOUS_ENABLED: "true"
      GF_AUTH_ANONYMOUS_ORG_ROLE: Admin
      GF_AUTH_DISABLE_LOGIN_FORM: "true"
      GF_DATAPROXY_TIMEOUT: "60"
    volumes:
      - ./grafana/provisioning:/etc/grafana/provisioning:ro
      - ./grafana/dashboards:/var/lib/grafana/dashboards:ro
      - grafana-data:/var/lib/grafana
    ports:
      - "127.0.0.1:3000:3000"
    depends_on:
      - tempo
      - loki
    restart: unless-stopped

volumes:
  tempo-data: {}
  loki-data: {}
  grafana-data: {}
```

- [ ] **Step 3: Write `otel-gateway/config.yaml`**

```yaml
# Gateway collector on the Mac. Every span feeds spanmetrics + servicegraph
# (RED metrics must see 100% of traffic); storage in Tempo is tail-sampled:
# traces with atropos.* spans or an ERROR status are always kept, the rest at
# 20%. Logs go to Loki's native OTLP endpoint.
extensions:
  health_check:
    endpoint: 0.0.0.0:13133

receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 0.0.0.0:4317
      http:
        endpoint: 0.0.0.0:4318

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 1024
    spike_limit_mib: 256
  batch:
    timeout: 1s
    send_batch_size: 2048
  tail_sampling:
    decision_wait: 30s
    num_traces: 50000
    expected_new_traces_per_sec: 200
    policies:
      - name: keep-atropos
        type: ottl_condition
        ottl_condition:
          error_mode: ignore
          span:
            - 'attributes["atropos.fault.type"] != nil'
            - 'attributes["atropos.fault.id"] != nil'
            - 'IsMatch(name, "^atropos\\.")'
      - name: keep-errors
        type: status_code
        status_code:
          status_codes: [ERROR]
      - name: baseline
        type: probabilistic
        probabilistic:
          sampling_percentage: 20

connectors:
  forward: {}
  spanmetrics:
    # namespace "" keeps the names the dashboards use: calls_total,
    # duration_milliseconds_bucket (unit ms). Labels: service_name, span_name,
    # span_kind, status_code + the two HTTP dimensions below.
    namespace: ""
    histogram:
      unit: ms
      explicit:
        buckets: [2ms, 5ms, 10ms, 25ms, 50ms, 100ms, 250ms, 500ms, 1s, 2s, 5s, 10s]
    dimensions:
      - name: http.request.method
      - name: http.response.status_code
    exemplars:
      enabled: true
      max_per_data_point: 5
    metrics_flush_interval: 15s
  servicegraph:
    latency_histogram_buckets: [10ms, 50ms, 100ms, 250ms, 500ms, 1s, 2s, 5s]
    dimensions: []
    store:
      ttl: 10s
      max_items: 5000

exporters:
  otlp/tempo:
    endpoint: tempo:4317
    tls:
      insecure: true
  otlphttp/loki:
    endpoint: http://loki:3100/otlp
    tls:
      insecure: true
  prometheus:
    endpoint: 0.0.0.0:8889
    enable_open_metrics: true   # exemplars need the OpenMetrics exposition
    metric_expiration: 5m
    resource_to_telemetry_conversion:
      enabled: false
  # Optional: add to a pipeline to print what arrives.
  debug:
    verbosity: basic

service:
  extensions: [health_check]
  telemetry:
    metrics:
      level: normal
      readers:
        - pull:
            exporter:
              prometheus:
                host: 0.0.0.0
                port: 8888
  pipelines:
    traces/ingest:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [spanmetrics, servicegraph, forward]
    traces/store:
      receivers: [forward]
      processors: [tail_sampling, batch]
      exporters: [otlp/tempo]
    metrics/derived:
      receivers: [spanmetrics, servicegraph]
      processors: [batch]
      exporters: [prometheus]
    logs:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [otlphttp/loki]
```

- [ ] **Step 4: Validate the gateway config and the compose file**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/observability/mac
docker run --rm -v "$PWD/otel-gateway/config.yaml:/etc/otelcol-contrib/config.yaml:ro" \
  otel/opentelemetry-collector-contrib:0.136.0 validate --config=/etc/otelcol-contrib/config.yaml && echo VALID
cp -n .env.example .env
docker compose config --quiet && echo COMPOSE_OK
git -C /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon check-ignore -q observability/mac/.env && echo IGNORED
```
Expected: `VALID`, `COMPOSE_OK`, `IGNORED`.

- [ ] **Step 5: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add observability/mac/docker-compose.yml observability/mac/.env.example observability/mac/otel-gateway/config.yaml
git commit -m "feat(observability): Mac gateway compose stack and collector gateway config (tail sampling, spanmetrics, servicegraph)" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 6: Tempo and Loki configs

**Files:**
- Create: `observability/mac/tempo/tempo.yaml`
- Create: `observability/mac/loki/loki.yaml`

**Interfaces:**
- Consumes: compose service names `tempo`, `loki` (Task 5).
- Produces: Tempo HTTP API `http://localhost:3200` (`/ready`, `/api/search`), OTLP gRPC on `tempo:4317` inside the compose network; Loki `http://localhost:3100` (`/ready`, `/loki/api/v1/query_range`), OTLP ingest at `/otlp/v1/logs`; Loki stream labels `service_name`, `service_namespace`, `deployment_environment_name`, `k8s_namespace_name`, `k8s_pod_name`, `k8s_container_name`, `k8s_deployment_name`, `k8s_node_name`; everything else (incl. `trace_id`, `span_id`) as structured metadata (Task 7 queries).

- [ ] **Step 1: Verify both image tags**

```bash
docker manifest inspect grafana/tempo:2.8.1 > /dev/null && echo TEMPO_OK
docker manifest inspect grafana/loki:3.5.3 > /dev/null && echo LOKI_OK
```
Expected: `TEMPO_OK`, `LOKI_OK`.

- [ ] **Step 2: Write `tempo/tempo.yaml`**

Tempo ≥ 2.7 binds its OTLP receivers to localhost by default; the explicit `0.0.0.0:4317` is required. The metrics-generator stays off: spanmetrics and servicegraph are produced by the gateway collector (Task 5).

```yaml
stream_over_http_enabled: true
server:
  http_listen_port: 3200
  log_level: info

distributor:
  receivers:
    otlp:
      protocols:
        grpc:
          endpoint: "0.0.0.0:4317"

ingester:
  max_block_duration: 5m

compactor:
  compaction:
    block_retention: 72h

storage:
  trace:
    backend: local
    wal:
      path: /var/tempo/wal
    local:
      path: /var/tempo/blocks

query_frontend:
  search:
    duration_slo: 5s
    throughput_bytes_slo: 1.073741824e+09
  trace_by_id:
    duration_slo: 5s
```

- [ ] **Step 3: Write `loki/loki.yaml`**

```yaml
auth_enabled: false

server:
  http_listen_port: 3100
  grpc_listen_port: 9096
  log_level: info

common:
  instance_addr: 127.0.0.1
  path_prefix: /loki
  storage:
    filesystem:
      chunks_directory: /loki/chunks
      rules_directory: /loki/rules
  replication_factor: 1
  ring:
    kvstore:
      store: inmemory

schema_config:
  configs:
    - from: "2024-04-01"
      store: tsdb
      object_store: filesystem
      schema: v13
      index:
        prefix: index_
        period: 24h

storage_config:
  tsdb_shipper:
    active_index_directory: /loki/tsdb-index
    cache_location: /loki/tsdb-cache

limits_config:
  allow_structured_metadata: true
  volume_enabled: true
  retention_period: 72h
  otlp_config:
    resource_attributes:
      attributes_config:
        # Stream labels; every other resource/log attribute (trace_id, span_id,
        # k8s.pod.uid, http.req.*, ...) becomes structured metadata.
        - action: index_label
          attributes:
            - service.name
            - service.namespace
            - deployment.environment.name
            - k8s.namespace.name
            - k8s.pod.name
            - k8s.container.name
            - k8s.deployment.name
            - k8s.node.name

compactor:
  working_directory: /loki/compactor
  retention_enabled: true
  delete_request_store: filesystem

pattern_ingester:
  enabled: true

ruler:
  alertmanager_url: http://localhost:9093
```

- [ ] **Step 4: Verify Loki's config offline, then boot both**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/observability/mac
docker run --rm -v "$PWD/loki/loki.yaml:/etc/loki/loki.yaml:ro" grafana/loki:3.5.3 -config.file=/etc/loki/loki.yaml -verify-config 2>&1 | tail -1
docker compose up -d tempo loki
sleep 20
curl -s localhost:3200/ready; echo
curl -s localhost:3100/ready; echo
```
Expected: a line containing `config is valid`; then `ready` twice (Loki answers `Ingester not ready: waiting for 15s after being ready` if polled too early: wait and retry).

- [ ] **Step 5: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add observability/mac/tempo/tempo.yaml observability/mac/loki/loki.yaml
git commit -m "feat(observability): Tempo 2.8 (local storage) and Loki 3.5 (OTLP ingestion, structured metadata) configs" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 7: Grafana 12 provisioning and the three dashboards

**Files:**
- Create: `observability/mac/grafana/provisioning/datasources/datasources.yaml`
- Create: `observability/mac/grafana/provisioning/dashboards/dashboards.yaml`
- Create: `observability/mac/grafana/dashboards/atropos-overview.json`, `boutique-services-red.json`, `experiment-hypothesis.json` (extracted from `microservices-demo-go/kubernetes-manifests/legacy/grafana-dashboards.yaml`)

**Interfaces:**
- Consumes: Prometheus `http://${K3S_HOST}:${PROM_NODEPORT}` (Task 3/5), Tempo `http://tempo:3200`, Loki `http://loki:3100` (Task 6), label `service_name` and structured metadata `trace_id` in Loki (Task 2/6), spanmetrics names (Task 5), Prometheus `service` label on atropos counters (Task 3).
- Produces: datasource UIDs `prometheus`, `tempo`, `loki`; dashboards `atropos-overview`, `boutique-services-red`, `experiment-hypothesis` at `http://localhost:3000`.

- [ ] **Step 1: Verify the Grafana image tag**

Run: `docker manifest inspect grafana/grafana:12.1.0 > /dev/null && echo OK`
Expected: `OK`.

- [ ] **Step 2: Write `provisioning/datasources/datasources.yaml`**

Grafana expands `${VAR}` from the container environment in provisioning files; a literal `$` for Grafana's own template variables is written `$$`.

```yaml
apiVersion: 1
datasources:
  - name: Prometheus
    uid: prometheus
    type: prometheus
    access: proxy
    url: http://${K3S_HOST}:${PROM_NODEPORT}
    isDefault: true
    editable: false
    jsonData:
      timeInterval: "10s"
      exemplarTraceIdDestinations:
        - name: trace_id
          datasourceUid: tempo
  - name: Tempo
    uid: tempo
    type: tempo
    access: proxy
    url: http://tempo:3200
    editable: false
    jsonData:
      tracesToLogsV2:
        datasourceUid: loki
        spanStartTimeShift: "-5m"
        spanEndTimeShift: "5m"
        tags:
          - key: service.name
            value: service_name
        filterByTraceID: false
        filterBySpanID: false
        customQuery: true
        query: '{$${__tags}} | trace_id = "$${__trace.traceId}"'
      tracesToMetrics:
        datasourceUid: prometheus
        spanStartTimeShift: "-5m"
        spanEndTimeShift: "5m"
        tags:
          - key: service.name
            value: service_name
        queries:
          - name: Request rate
            query: 'sum(rate(calls_total{$$__tags}[5m]))'
          - name: p95 latency (ms)
            query: 'histogram_quantile(0.95, sum by (le) (rate(duration_milliseconds_bucket{$$__tags}[5m])))'
      serviceMap:
        datasourceUid: prometheus
      nodeGraph:
        enabled: true
      search:
        hide: false
      lokiSearch:
        datasourceUid: loki
      traceQuery:
        timeShiftEnabled: true
        spanStartTimeShift: "-1h"
        spanEndTimeShift: "1h"
      spanBar:
        type: Tag
        tag: http.request.method
  - name: Loki
    uid: loki
    type: loki
    access: proxy
    url: http://loki:3100
    editable: false
    jsonData:
      derivedFields:
        - name: TraceID
          datasourceUid: tempo
          matcherType: label
          matcherRegex: trace_id
          url: "$${__value.raw}"
          urlDisplayLabel: View trace
```

- [ ] **Step 3: Write `provisioning/dashboards/dashboards.yaml`**

```yaml
apiVersion: 1
providers:
  - name: atropos
    folder: ""
    type: file
    disableDeletion: false
    updateIntervalSeconds: 30
    allowUiUpdates: true
    options:
      path: /var/lib/grafana/dashboards
      foldersFromFilesStructure: false
```

- [ ] **Step 4: Extract the three dashboards and apply the fixes**

Fixes: `atropos-overview` referenced its datasource by bare name (`grafana-dashboards.yaml:22`) — use the UID object like the other two; the two spanmetrics panels of the RED dashboard (ids 30, 31, lines 569/585) get `"exemplar": true` so Grafana draws the trace exemplars; `experiment-hypothesis` panels 4-5 keep `sum … by (service)` because Task 3 made the atropos counters carry `service`.

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
mkdir -p observability/mac/grafana/dashboards
python3 - <<'PY'
import yaml, pathlib
out = pathlib.Path("observability/mac/grafana/dashboards")
src = "microservices-demo-go/kubernetes-manifests/legacy/grafana-dashboards.yaml"
for doc in yaml.safe_load_all(open(src)):
    if doc and doc.get("kind") == "ConfigMap":
        for k, v in doc["data"].items():
            (out / k).write_text(v)
            print("wrote", k)
PY
cd observability/mac/grafana/dashboards
jq '.templating.list[0].datasource = {"type":"prometheus","uid":"prometheus"}' atropos-overview.json > t && mv t atropos-overview.json
jq '(.panels[] | select(.id == 30 or .id == 31) | .targets[]) += {"exemplar": true}' boutique-services-red.json > t && mv t boutique-services-red.json
jq . experiment-hypothesis.json > t && mv t experiment-hypothesis.json
for f in *.json; do jq -e '.uid' "$f"; done
jq '.templating.list[0].datasource' atropos-overview.json
jq '[.panels[] | select(.id == 30 or .id == 31) | .targets[].exemplar]' boutique-services-red.json
```
Expected: three `wrote …` lines; `"atropos-overview"`, `"boutique-services-red"`, `"experiment-hypothesis"`; `{"type": "prometheus", "uid": "prometheus"}`; `[true, true]`.

- [ ] **Step 5: Boot the whole Mac stack and verify provisioning**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/observability/mac
docker compose config --quiet && docker compose up -d
sleep 15
curl -s localhost:13133/ | jq -r .status
curl -s localhost:3000/api/health | jq -r .database
curl -s localhost:3000/api/datasources | jq -r '.[] | "\(.name) \(.type) \(.uid)"' | sort
curl -s localhost:3000/api/datasources/uid/tempo | jq -r '.jsonData.tracesToLogsV2.datasourceUid, .jsonData.serviceMap.datasourceUid'
curl -s 'localhost:3000/api/search?type=dash-db' | jq -r '.[].uid' | sort
docker compose logs grafana 2>&1 | grep -ci 'provisioning.*error'
```
Expected: `Server available`; `ok`; `Loki loki loki` / `Prometheus prometheus prometheus` / `Tempo tempo tempo`; `loki` then `prometheus`; the three dashboard uids; `0`.

- [ ] **Step 6: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add observability/mac/grafana
git commit -m "feat(observability): Grafana 12 datasources (exemplars, tracesToLogsV2 by trace_id, service map) and the three provisioned dashboards" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 8: Point the bed's modules at the atropos-go `feat/atroposd` branch and re-vendor

**Files:**
- Modify (via the helper): `microservices-demo-go/src/{adservice,checkoutservice,currencyservice,emailservice,frontend,paymentservice,productcatalogservice,recommendationservice,shippingservice,shoppingassistantservice}/go.mod` + `go.sum`, `microservices-demo-go/src/cartservice/src/go.mod` + `go.sum`
- Filesystem (outside the repo, not committed): symlink `/Users/pronei/work/faults-lab/worktrees/atropos-go`

**Interfaces:**
- Consumes: `manage_replace.py add` (`:40-47`) and `run_vendor.sh` as they exist.
- Produces: every module builds the branch SDK from `vendor/` (`-mod=vendor` Dockerfiles); the `replace` lines Task 10's image builds rely on.

- [ ] **Step 1: Re-point the symlink `manage_replace.py` resolves**

```bash
readlink /Users/pronei/work/faults-lab/worktrees/atropos-go
ln -sfn /Users/pronei/work/faults-lab/atropos-go/.claude/worktrees/elated-shannon-771fa0 /Users/pronei/work/faults-lab/worktrees/atropos-go
git -C /Users/pronei/work/faults-lab/worktrees/atropos-go branch --show-current
```
Expected: first `atropos-refactor` (the stale July target), last `feat/atroposd`. (The symlink is shared by every service-beds worktree that runs `manage_replace.py add`; the two other worktrees pin released versions and are unaffected unless someone runs `add` there.)

- [ ] **Step 2: Add the replace and vendor all 11 modules**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go
python3 manage_replace.py add 2>&1 | tail -3
```
Expected (last lines): `==> Vendoring src/adservice` … `==> All services vendored successfully`, no `Error running command` line anywhere in the full output (`python3 manage_replace.py add 2>&1 | grep -c 'Error running'` → `0`).

- [ ] **Step 3: Verify the replace lines and the vendored branch code**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go
grep -h '^replace' src/*/go.mod src/cartservice/src/go.mod | sort | uniq -c
test -d src/frontend/vendor/git.ucsc.edu/microfaults/atropos-go/internal/instrument && echo VENDORED
grep -c 'internal/instrument' src/frontend/vendor/modules.txt
git status --short | grep -c 'go.mod$'
```
Expected: `10 replace git.ucsc.edu/microfaults/atropos-go => ../../../../atropos-go` and `1 replace git.ucsc.edu/microfaults/atropos-go => ../../../../../atropos-go` (cartservice/src is one level deeper); `VENDORED`; a count ≥ 1; `11`.

- [ ] **Step 4: Build and vet one module natively, then one image for linux/amd64**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/src/frontend
go build ./... && go vet ./... && echo GO_OK
cd .. && docker buildx build --platform linux/amd64 --load -t frontend:lab frontend 2>&1 | tail -2
docker image inspect frontend:lab --format '{{.Architecture}}'
```
Expected: `GO_OK`; the build ends with `=> => naming to docker.io/library/frontend:lab` (exit 0); `amd64`. If the image build fails with `replacement directory ../../../../atropos-go does not exist`, stop: the fallback is to push `feat/atroposd` to `git.ucsc.edu` and replace with a pseudo-version (`go mod edit -replace git.ucsc.edu/microfaults/atropos-go=git.ucsc.edu/microfaults/atropos-go@<commit>`), which the brief did not authorise — report instead.

- [ ] **Step 5: Commit the module files only (vendor trees are git-ignored)**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/src/*/go.mod microservices-demo-go/src/*/go.sum microservices-demo-go/src/cartservice/src/go.mod microservices-demo-go/src/cartservice/src/go.sum
git status --short | grep -v '^[AM] ' | wc -l
git commit -m "chore(sdk): point every module at atropos-go feat/atroposd via a local replace (manage_replace.py add)" -m "Lab-branch convention: the replace resolves through worktrees/atropos-go on the dev Mac; images are built from the vendored tree. Revert with manage_replace.py remove. GitLab go-verify cannot resolve the replace until the SDK branch is pushed and pinned by pseudo-version." -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```
Expected: the `wc -l` line prints `0` (nothing else is modified or untracked).

---

### Task 9: Frontend request log lines carry `trace_id` / `span_id`

**Files:**
- Create: `microservices-demo-go/src/frontend/middleware_test.go`
- Modify: `microservices-demo-go/src/frontend/middleware.go:17-25` (imports), `:64-68` (log fields)

**Interfaces:**
- Consumes: the ingress middleware `atropos.Serve` wraps around this handler (`src/frontend/main.go:128-148`), so `r.Context()` carries the server span in production.
- Produces: JSON log fields `trace_id` (32 hex) and `span_id` (16 hex) on `request started` / `request complete` lines — the fields Task 2's `trace_parser` lifts and Task 12 check 7 queries.

- [ ] **Step 1: Write the failing tests**

`src/frontend/middleware_test.go`:
```go
package main

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/sirupsen/logrus"
	"github.com/sirupsen/logrus/hooks/test"
	"go.opentelemetry.io/otel/trace"
)

func newLogHandlerForTest() (*logHandler, *test.Hook) {
	logger, hook := test.NewNullLogger()
	logger.Level = logrus.DebugLevel
	return &logHandler{log: logger, next: http.HandlerFunc(func(http.ResponseWriter, *http.Request) {})}, hook
}

func TestLogHandlerAddsTraceAndSpanIDs(t *testing.T) {
	h, hook := newLogHandlerForTest()
	sc := trace.NewSpanContext(trace.SpanContextConfig{
		TraceID:    trace.TraceID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		SpanID:     trace.SpanID{1, 2, 3, 4, 5, 6, 7, 8},
		TraceFlags: trace.FlagsSampled,
	})
	req := httptest.NewRequest(http.MethodGet, "/product/OLJCESPC7Z", nil)
	req = req.WithContext(trace.ContextWithSpanContext(req.Context(), sc))

	h.ServeHTTP(httptest.NewRecorder(), req)

	entry := hook.LastEntry()
	if entry == nil {
		t.Fatal("no log entry recorded")
	}
	if got := entry.Data["trace_id"]; got != "0102030405060708090a0b0c0d0e0f10" {
		t.Errorf("trace_id = %v, want 0102030405060708090a0b0c0d0e0f10", got)
	}
	if got := entry.Data["span_id"]; got != "0102030405060708" {
		t.Errorf("span_id = %v, want 0102030405060708", got)
	}
}

func TestLogHandlerOmitsTraceFieldsWithoutSpan(t *testing.T) {
	h, hook := newLogHandlerForTest()

	h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))

	entry := hook.LastEntry()
	if entry == nil {
		t.Fatal("no log entry recorded")
	}
	if v, ok := entry.Data["trace_id"]; ok {
		t.Errorf("trace_id present without a span context: %v", v)
	}
}
```

- [ ] **Step 2: Vendor the test dependency and run the tests to verify they fail**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/src/frontend
go mod tidy && go mod vendor
go test ./... -run 'TestLogHandler' 2>&1 | tail -5
```
Expected: `--- FAIL: TestLogHandlerAddsTraceAndSpanIDs` with `trace_id = <nil>, want 0102…`; `TestLogHandlerOmitsTraceFieldsWithoutSpan` passes; `FAIL`.

- [ ] **Step 3: Implement in `middleware.go`**

Add `"go.opentelemetry.io/otel/trace"` to the imports (`:17-25`) and, directly after the `log := lh.log.WithFields(...)` block ending at line 68, before the `ctxKeySessionID` check:

```go
	if sc := trace.SpanContextFromContext(r.Context()); sc.IsValid() {
		log = log.WithFields(logrus.Fields{
			"trace_id": sc.TraceID().String(),
			"span_id":  sc.SpanID().String(),
		})
	}
```

- [ ] **Step 4: Run the tests, vet, fmt**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/src/frontend
go mod tidy && go mod vendor
gofmt -l . ; go vet ./... && go test ./... 2>&1 | tail -3
grep -n 'go.opentelemetry.io/otel/trace' go.mod
```
Expected: `gofmt -l` prints nothing; `ok  	github.com/GoogleCloudPlatform/microservices-demo-go/src/frontend`; the `otel/trace` requirement is now direct (no `// indirect`).

- [ ] **Step 5: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/src/frontend/middleware.go microservices-demo-go/src/frontend/middleware_test.go microservices-demo-go/src/frontend/go.mod microservices-demo-go/src/frontend/go.sum
git commit -m "feat(frontend): request log lines carry trace_id and span_id" -m "Lets Loki correlate the frontend's logrus JSON lines with Tempo traces until the SDK's otelslog bridge (ADR-3 §4.1.1) lands." -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 10: Build and import the lab images

**Files:**
- Create: `scripts/lab-images.sh` (executable)

**Interfaces:**
- Consumes: `K3S_SSH`, optional `PLATFORM` (default `linux/amd64`), `TAG` (default `lab`), `IMPORT` (default `1`); the symlink from Task 8 (`ATROPOS_GO` default `<repo>/../atropos-go`); the atropos-go Dockerfiles `deploy/sidecar/Dockerfile`, `deploy/sidecar/Dockerfile.init`, `deploy/agent/Dockerfile`.
- Produces: images `adservice:lab … shoppingassistantservice:lab` (11), `atroposd:lab`, `atropos-init:lab`, `atropos-agent:lab` in k3s's containerd (Task 11 references exactly these names/tags).

- [ ] **Step 1: Write `scripts/lab-images.sh`**

```bash
#!/usr/bin/env bash
# Cross-build the bed images and the atropos daemon images for the k3s host
# and import them into k3s's containerd (no registry in the lab).
#
#   K3S_SSH=user@10.0.0.250 scripts/lab-images.sh          # build + import
#   IMPORT=0 scripts/lab-images.sh                          # build only
#   PLATFORM=linux/arm64 ...                                # if `uname -m` on the host is aarch64
#
# Requires the vendor trees (python3 manage_replace.py add|sync) and the
# worktrees/atropos-go symlink (or ATROPOS_GO) pointing at the SDK checkout.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BED="$REPO/microservices-demo-go"
ATROPOS_GO="${ATROPOS_GO:-$REPO/../atropos-go}"
TAG="${TAG:-lab}"
PLATFORM="${PLATFORM:-linux/amd64}"
IMPORT="${IMPORT:-1}"

# Same list as microservices-demo-go/run_vendor.sh.
SERVICES=(adservice cartservice/src checkoutservice currencyservice emailservice frontend
          paymentservice productcatalogservice recommendationservice shippingservice shoppingassistantservice)

images=()
for svc in "${SERVICES[@]}"; do
  name="${svc%%/*}"
  echo "==> $name:$TAG ($PLATFORM)"
  docker buildx build --platform "$PLATFORM" --load -t "$name:$TAG" "$BED/src/$svc"
  images+=("$name:$TAG")
done

echo "==> atroposd / atropos-init / atropos-agent from $ATROPOS_GO"
docker buildx build --platform "$PLATFORM" --load -f "$ATROPOS_GO/deploy/sidecar/Dockerfile"      -t "atroposd:$TAG"      "$ATROPOS_GO"
docker buildx build --platform "$PLATFORM" --load -f "$ATROPOS_GO/deploy/sidecar/Dockerfile.init" -t "atropos-init:$TAG"  "$ATROPOS_GO/deploy/sidecar"
docker buildx build --platform "$PLATFORM" --load -f "$ATROPOS_GO/deploy/agent/Dockerfile"        -t "atropos-agent:$TAG" "$ATROPOS_GO"
images+=("atroposd:$TAG" "atropos-init:$TAG" "atropos-agent:$TAG")

echo "==> built: ${images[*]}"
if [ "$IMPORT" = "1" ]; then
  : "${K3S_SSH:?set K3S_SSH=user@10.0.0.250 (or IMPORT=0 to build only)}"
  echo "==> importing into k3s containerd on $K3S_SSH"
  docker save "${images[@]}" | ssh "$K3S_SSH" 'sudo k3s ctr images import -'
  ssh "$K3S_SSH" 'sudo k3s ctr images ls -q' | grep -E ":$TAG$" | sort
fi
```

- [ ] **Step 2: Syntax-check and build locally (no import)**

The atropos-go Dockerfiles have no `--platform=$BUILDPLATFORM` stage, so their builder runs under amd64 emulation on the Mac (several minutes each); the bed Dockerfiles cross-compile natively.

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
chmod +x scripts/lab-images.sh && bash -n scripts/lab-images.sh && echo SYNTAX_OK
IMPORT=0 scripts/lab-images.sh 2>&1 | grep '^==>' | tail -3
docker images --format '{{.Repository}}:{{.Tag}}' | grep -c ':lab$'
docker image inspect atroposd:lab atropos-agent:lab --format '{{.Architecture}}'
```
Expected: `SYNTAX_OK`; `==> built: adservice:lab … atropos-agent:lab`; `14`; `amd64` twice.

- [ ] **Step 3: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add scripts/lab-images.sh
git commit -m "build: lab-images.sh cross-builds the bed and atropos daemon images and imports them into k3s" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 11: Kustomize overlay `lab`: image tags, atropos-agent DaemonSet, recommendationservice behind the sidecar

**Files:**
- Create: `microservices-demo-go/kubernetes-manifests/overlays/lab/kustomization.yaml`
- Create: `microservices-demo-go/kubernetes-manifests/overlays/lab/atropos-agent-daemonset.yaml` (from atropos-go `deploy/agent/daemonset.yaml`, image tag changed)
- Create: `microservices-demo-go/kubernetes-manifests/overlays/lab/recommendationservice-sidecar.yaml` (from atropos-go `deploy/sidecar/kustomize/recommendationservice-sidecar.yaml:15-91`, adapted)
- Create: `microservices-demo-go/kubernetes-manifests/overlays/lab/recommendationservice-service.yaml`
- Create: `microservices-demo-go/kubernetes-manifests/overlays/lab/prometheus-scrape-recommendationservice.yaml`

**Interfaces:**
- Consumes: image names/tags from Task 10; ConfigMap key `recommendationservice.yml` from Task 3; the base (Tasks 1-4).
- Produces: `kubectl apply -k microservices-demo-go/kubernetes-manifests/overlays/lab` deploys everything the runbook (Task 12) checks: pod `recommendationservice-*` with containers `server` + `atroposd` (control port 16020 also on the Service), DaemonSets `otel-collector` and `atropos-agent`.

Adaptations versus the branch's patch, each required by the bed's manifests: the init container adds `runAsNonRoot: false` (the pod sets `runAsNonRoot: true`, `recommendationservice.yaml:35`, which rejects a `runAsUser: 0` container); the agent socket is reached through a second mount (`deploy/agent/README.md:32-36`) so the capture marker keeps its per-pod `emptyDir`; `ATROPOS_POD_UID`/`ATROPOS_POD_NAME` and `OTEL_LOGS_EXPORTER` are added; images are `:lab`.

- [ ] **Step 1: Write `overlays/lab/kustomization.yaml`**

```yaml
# Lab deployment on the k3s host: the base plus
#   - image tags :lab (imported by scripts/lab-images.sh; a tag other than
#     latest makes the pull policy IfNotPresent),
#   - the atropos-agent DaemonSet (resource faults in the app's cgroup),
#   - recommendationservice behind the atroposd sidecar (transparent capture).
#
#   cp ../../lab.env.example ../../lab.env   # once; set MAC_GATEWAY_ADDR
#   kubectl apply -k microservices-demo-go/kubernetes-manifests/overlays/lab
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../..
  - atropos-agent-daemonset.yaml
images:
  - name: adservice
    newTag: lab
  - name: cartservice
    newTag: lab
  - name: checkoutservice
    newTag: lab
  - name: currencyservice
    newTag: lab
  - name: emailservice
    newTag: lab
  - name: frontend
    newTag: lab
  - name: paymentservice
    newTag: lab
  - name: productcatalogservice
    newTag: lab
  - name: recommendationservice
    newTag: lab
  - name: shippingservice
    newTag: lab
  - name: shoppingassistantservice
    newTag: lab
patches:
  - path: recommendationservice-sidecar.yaml
  - path: recommendationservice-service.yaml
  - path: prometheus-scrape-recommendationservice.yaml
```

- [ ] **Step 2: Copy the agent DaemonSet**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests/overlays/lab
cp /Users/pronei/work/faults-lab/atropos-go/.claude/worktrees/elated-shannon-771fa0/deploy/agent/daemonset.yaml atropos-agent-daemonset.yaml
sed -i '' 's|image: atropos-agent:dev|image: atropos-agent:lab|' atropos-agent-daemonset.yaml
grep -n 'image:' atropos-agent-daemonset.yaml
```
Expected: `22:          image: atropos-agent:lab`; the file is otherwise identical to the source (`diff` shows only that line).

- [ ] **Step 3: Write `recommendationservice-sidecar.yaml`**

```yaml
# Strategic-merge patch: recommendationservice behind the atroposd sidecar with
# transparent capture (atropos-go deploy/sidecar/README.md). The init container
# installs the iptables REDIRECT and writes the capture marker; atroposd (uid
# 1337) registers with manteion as this pod's instrument; the app's embedded
# Serve goes passive through ATROPOS_HOST=sidecar. Resource faults are delegated
# to atropos-agent through the host socket mounted at /var/run/atropos-agent.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: recommendationservice
spec:
  template:
    spec:
      initContainers:
        - name: atropos-init
          image: atropos-init:lab
          securityContext:
            runAsUser: 0
            runAsNonRoot: false   # pod-level runAsNonRoot would reject uid 0
            capabilities:
              add: ["NET_ADMIN"]
          env:
            - name: ATROPOSD_INBOUND_PORTS
              value: "8080"
            - name: ATROPOSD_EXCLUDE_OUTBOUND_PORTS
              value: "4317,4318"
          volumeMounts:
            - name: atropos-run
              mountPath: /var/run/atropos
      containers:
        - name: server
          env:
            - name: ATROPOS_HOST
              value: sidecar
        - name: atroposd
          image: atroposd:lab
          securityContext:
            runAsUser: 1337
            runAsNonRoot: true
            allowPrivilegeEscalation: false
          env:
            - name: ATROPOS_SERVICE
              value: recommendationservice
            - name: MANTEION_URL
              value: http://manteion:8080
            - name: MANTEION_SERVICE_VERSION
              value: "1.0.0"
            - name: POD_IP
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
            - name: MANTEION_ADVERTISE_ADDR
              value: "$(POD_IP):16020"
            - name: ATROPOS_POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
            - name: ATROPOS_POD_UID
              valueFrom:
                fieldRef:
                  fieldPath: metadata.uid
            - name: OTEL_EXPORTER_OTLP_ENDPOINT
              value: otel-collector:4317
            - name: OTEL_LOGS_EXPORTER
              value: otlp
            - name: ATROPOSD_CAPTURE
              value: transparent
            - name: ATROPOSD_INBOUND_PORTS
              value: "8080"
            # Non-HTTP dependencies relayed at L4; none for recommendationservice.
            - name: ATROPOSD_RAW_TCP_PORTS
              value: ""
            - name: ATROPOSD_AGENT_SOCKET
              value: /var/run/atropos-agent/agent.sock
          ports:
            - containerPort: 16020
              name: atropos
          readinessProbe:
            httpGet:
              path: /atropos/health
              port: 16020
            periodSeconds: 5
          resources:
            requests:
              cpu: 100m
              memory: 64Mi
            limits:
              cpu: 250m
              memory: 128Mi
          volumeMounts:
            - name: atropos-run
              mountPath: /var/run/atropos
            - name: atropos-agent
              mountPath: /var/run/atropos-agent
      volumes:
        - name: atropos-run
          emptyDir: {}
        - name: atropos-agent
          hostPath:
            path: /var/run/atropos
            type: DirectoryOrCreate
```

- [ ] **Step 4: Write `recommendationservice-service.yaml` and `prometheus-scrape-recommendationservice.yaml`**

```yaml
# Expose the sidecar control port on the Service so Prometheus can scrape it
# by DNS name (recommendationservice:16020). Not in ATROPOSD_INBOUND_PORTS,
# so it is never redirected.
apiVersion: v1
kind: Service
metadata:
  name: recommendationservice
spec:
  ports:
    - name: http
      port: 8080
      targetPort: 8080
    - name: atropos
      port: 16020
      targetPort: 16020
```

```yaml
# Sidecar mode: the app's embedded host is passive and serves no /metrics on
# :8080; atroposd's control port serves the http_* and atropos_* series.
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-scrape-services
data:
  recommendationservice.yml: |
    - job_name: recommendationservice
      honor_labels: true
      static_configs:
        - targets: ['recommendationservice:16020']
          labels: {service: recommendationservice}
```

- [ ] **Step 5: Verify the overlay renders**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon/microservices-demo-go/kubernetes-manifests
kubectl kustomize overlays/lab > /tmp/lab-render.yaml
grep -c '^kind:' /tmp/lab-render.yaml
grep -c 'image: .*:lab$' /tmp/lab-render.yaml
grep -c '^kind: DaemonSet' /tmp/lab-render.yaml
grep -c 'recommendationservice:16020' /tmp/lab-render.yaml
grep -c 'value: sidecar' /tmp/lab-render.yaml
grep -A1 'name: ATROPOSD_AGENT_SOCKET' /tmp/lab-render.yaml | tail -1
grep -B1 -A1 'runAsNonRoot: false' /tmp/lab-render.yaml | head -3
```
Expected: `50`; `14`; `2`; `1`; `1`; `              value: /var/run/atropos-agent/agent.sock`; the `runAsNonRoot: false` block sits under `runAsUser: 0` (init container).

- [ ] **Step 6: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add microservices-demo-go/kubernetes-manifests/overlays
git commit -m "feat(k8s): lab overlay with :lab image tags, atropos-agent DaemonSet and recommendationservice behind the atroposd sidecar" -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

### Task 12: Runbook: bring-up order and end-to-end checks

**Files:**
- Create: `observability/README.md`
- Modify: `Walkthrough.md:1-2` (pointer)

**Interfaces:**
- Consumes: everything above. Also assumes manteion + Postgres already run in `default` on the host (`kubectl get deploy manteion` → available) and ssh access `K3S_SSH` with passwordless sudo (as on the old VM1).
- Produces: the README below, executed once end to end with the outputs recorded in the final commit body.

- [ ] **Step 1: Write `observability/README.md`**

````markdown
# Observability stack: k3s agent → Mac gateway

Topology (2026-10-30): the k3s host (`K3S_HOST`, 10.0.0.250) runs manteion,
the Go bed, Prometheus (NodePort 30090), a collector **agent** DaemonSet, the
atroposd sidecar on recommendationservice and the atropos-agent DaemonSet.
This Mac runs the load generator and the **gateway** stack
(`observability/mac/docker-compose.yml`): collector gateway, Tempo, Loki,
Grafana (http://localhost:3000). The agent forwards traces and container logs
to `MAC_GATEWAY_ADDR:4317`; Prometheus scrapes the gateway's spanmetrics at
`MAC_GATEWAY_ADDR:8889`.

All commands run from the repo root on the Mac unless marked `host:`.

## 0. Parameters (once)

```bash
cp -n observability/mac/.env.example observability/mac/.env
cp -n microservices-demo-go/kubernetes-manifests/lab.env.example microservices-demo-go/kubernetes-manifests/lab.env
ipconfig getifaddr en0          # this Mac's LAN address → MAC_GATEWAY_ADDR in BOTH files
$EDITOR observability/mac/.env microservices-demo-go/kubernetes-manifests/lab.env   # also K3S_SSH=user@10.0.0.250
set -a; source observability/mac/.env; set +a
ssh "$K3S_SSH" 'sudo cat /etc/rancher/k3s/k3s.yaml' | sed "s/127.0.0.1/$K3S_HOST/" > ~/.kube/k3s-lab.yaml
export KUBECONFIG=~/.kube/k3s-lab.yaml
kubectl get nodes -o wide                  # one node, STATUS Ready
ssh "$K3S_SSH" uname -m                    # x86_64 → PLATFORM=linux/amd64 (default); aarch64 → PLATFORM=linux/arm64
kubectl get deploy manteion                # READY 1/1 (manteion + Postgres are prerequisites)
```

## 1. Mac gateway up

```bash
cd observability/mac && docker compose up -d && cd -
curl -s localhost:13133/ | jq -r .status          # Server available
curl -s localhost:3200/ready                       # ready
curl -s localhost:3100/ready                       # ready   (after ~15 s)
curl -s localhost:3000/api/health | jq -r .database  # ok
```

## 2. The host can reach the gateway (do this before deploying)

```bash
ssh "$K3S_SSH" "nc -z -w 3 $MAC_GATEWAY_ADDR 4317 && nc -z -w 3 $MAC_GATEWAY_ADDR 8889 && echo reachable"
```
Expected `reachable`. If not: macOS System Settings → Network → Firewall must
allow Docker Desktop (or be off on the lab LAN), and `MAC_GATEWAY_ADDR` must
be the `en0` address, not a VPN address.

## 3. Images and deploy

```bash
scripts/lab-images.sh                                     # builds 14 images, imports into k3s (10+ min first time)
kubectl apply -k microservices-demo-go/kubernetes-manifests/overlays/lab
kubectl rollout status ds/otel-collector --timeout=180s
kubectl rollout status ds/atropos-agent --timeout=180s
kubectl rollout status deploy/prometheus --timeout=180s
kubectl rollout status deploy/recommendationservice --timeout=180s
kubectl get pods
```
Expected: every pod `Running`; `otel-collector-*` 1/1, `atropos-agent-*` 1/1,
`recommendationservice-*` **2/2**, `prometheus-*` 1/1 (its `gateway-sd` init
printed `[{"targets":["<MAC_GATEWAY_ADDR>:8889"]}]`: `kubectl logs deploy/prometheus -c gateway-sd`).
The agent socket is visible from the sidecar (so `resource` was advertised at
sidecar start): `kubectl exec deploy/recommendationservice -c atroposd -- ls -l /var/run/atropos-agent/`
lists `agent.sock` (mode `srw-rw-rw-`).

Rolling the sidecar after an agent restart: `kubectl rollout restart deploy/recommendationservice`.

## 4. Prometheus targets and labels

```bash
curl -s "http://$K3S_HOST:$PROM_NODEPORT/api/v1/targets" | jq -r '.data.activeTargets[] | "\(.labels.job)\t\(.health)"' | sort
```
Expected: `otel-agent up`, `otel-gateway up`, and `up` for adservice, cartservice,
checkoutservice, currencyservice, emailservice, frontend, paymentservice,
productcatalogservice, recommendationservice (now scraped on :16020), shippingservice.

4b. No label was renamed by the static `service` label (`honor_labels`):
```bash
curl -s "http://$K3S_HOST:$PROM_NODEPORT/api/v1/label/exported_service/values" | jq -c .data   # []
curl -s "http://$K3S_HOST:$PROM_NODEPORT/api/v1/query" --data-urlencode 'query=count by (service) (up)' | jq -r '.data.result[].metric.service' | sort | tr '\n' ' '
```
Expected: `[]`, then the ten service names.

## 5. Traffic

```bash
kubectl get svc frontend-external            # EXTERNAL-IP = $K3S_HOST (k3s ServiceLB), PORT 80
for i in $(seq 1 30); do curl -s -o /dev/null -w '%{http_code}\n' "http://$K3S_HOST/product/OLJCESPC7Z"; done | sort | uniq -c
```
Expected: `30 200` (the product page calls recommendationservice). Or run zeus against `http://$K3S_HOST/`.

## 6. A fault span in Tempo

Arm an inline latency on the sidecar, send traffic **within 30 s** (admin slots
are reaped after max(3×poll, 30 s) while connected to manteion), then search.
```bash
kubectl port-forward deploy/recommendationservice 16020:16020 >/dev/null 2>&1 &
sleep 2
curl -s localhost:16020/atropos/health | jq -c '{status, host, capture}'
# {"status":"connected","host":"sidecar","capture":"transparent"}
curl -s -X POST localhost:16020/admin/fault -H 'Content-Type: application/json' \
  -d '{"category":"inline","fault_type":"latency","duration_ms":120000,"params":{"delay":"300ms","jitter":"0ms"}}' | jq -c .active
# true
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{time_total}\n' "http://$K3S_HOST/product/OLJCESPC7Z"; done   # ≥ 0.3 s each
sleep 35   # tail_sampling decision_wait (30 s) + flush
curl -s -G localhost:3200/api/search --data-urlencode 'q={ name = "atropos.fault.inject" }' --data-urlencode 'limit=5' | jq '.traces | length'
TRACE_ID=$(curl -s -G localhost:3200/api/search --data-urlencode 'q={ name = "atropos.fault.inject" }' --data-urlencode 'limit=1' | jq -r '.traces[0].traceID'); echo "$TRACE_ID"
curl -s -X DELETE localhost:16020/admin/fault | jq -c .
```
Expected: a count ≥ 1; a 32-hex trace id; `{"active":false}`. In Grafana →
Explore → Tempo → TraceQL `{ name = "atropos.fault.inject" }`: the span carries
`atropos.fault.type`, `atropos.fault.injection_point`, `atropos.fault.reason`,
and the service map (Explore → Tempo → Service Graph) shows frontend → recommendationservice.

## 7. A log line with the same trace_id in Loki

```bash
curl -s -G localhost:3100/loki/api/v1/query_range --data-urlencode "query={service_name=\"frontend\"} | trace_id = \"$TRACE_ID\"" --data-urlencode 'limit=5' | jq -r '.data.result[0].stream.trace_id, (.data.result | length)'
curl -s -G localhost:3100/loki/api/v1/query_range --data-urlencode 'query={service_name="frontend"} | trace_id != ""' --data-urlencode 'limit=1' | jq -r '.data.result[0].values[0][1]'
```
Expected: the same `$TRACE_ID` and a count ≥ 1; a `request complete` line.
In Grafana: open the trace from step 6 → the frontend span → "Logs for this
span" → Loki opens with `{service_name="frontend"} | trace_id = "<id>"`.

7b. Non-JSON lines are ingested too:
```bash
curl -s -G localhost:3100/loki/api/v1/query_range --data-urlencode 'query={k8s_container_name="atroposd"}' --data-urlencode 'limit=1' | jq '.data.result | length'   # 1
```
7c. No parser errors for JSON lines that lack trace fields (checkoutservice):
```bash
kubectl logs ds/otel-collector --since=10m | grep -c -i 'parse'    # 0
```

## 8. An exemplar in Grafana

```bash
curl -s -G "http://$K3S_HOST:$PROM_NODEPORT/api/v1/query_exemplars" \
  --data-urlencode 'query=duration_milliseconds_bucket{service_name="frontend"}' \
  --data-urlencode "start=$(($(date +%s)-900))" --data-urlencode "end=$(date +%s)" | jq -c '.data[0].exemplars[0].labels'
```
Expected: `{"span_id":"…","trace_id":"…"}`. In Grafana → Dashboards →
"Boutique Services — RED" → "Span p95 latency (OTel spanmetrics, ms)": exemplar
diamonds; clicking one opens the trace in Tempo. Dashboards → "Experiment
Hypothesis" → "Fault injections (rate)" shows a `recommendationservice` series
during step 6.

## 9. Gateway outage is survivable (Review Focus 1)

```bash
cd observability/mac && docker compose stop otel-gateway && cd -
sleep 60; kubectl get pods -l app=otel-collector            # still Running, RESTARTS unchanged
kubectl logs ds/otel-collector --since=1m | grep -c 'Exporting failed'   # ≥ 1
cd observability/mac && docker compose start otel-gateway && cd -
sleep 30; curl -s localhost:8888/metrics | grep '^otelcol_receiver_accepted_spans' | head -1   # a non-zero count
```

## Tear-down / legacy

- Mac: `cd observability/mac && docker compose down` (`-v` to drop data).
- Host: `kubectl delete -k microservices-demo-go/kubernetes-manifests/overlays/lab`.
- In-cluster stack of before (no Mac needed): `kubectl apply -k microservices-demo-go/kubernetes-manifests/legacy` — never together with the base's `otel-collector` DaemonSet.

## Follow-ups (out of scope here)

- Prometheus `kubernetes_sd_configs` instead of static targets (and a v3.x bump with native OTLP ingest).
- SDK: strip the scheme from `OTEL_EXPORTER_OTLP_ENDPOINT` on the gRPC path; otelslog bridge + OTLP log exporter (ADR-3 §4.1.1/§4.1.8) so `OTEL_LOGS_EXPORTER=otlp` does something.
- `BUILDPLATFORM`/`TARGETARCH` in atropos-go's `deploy/*/Dockerfile`s (no emulation on Apple Silicon).
- Push `feat/atroposd` and pin a pseudo-version so GitLab `go-verify` can resolve the replace.
````

- [ ] **Step 2: Point `Walkthrough.md` at the runbook**

Insert after line 1 of `Walkthrough.md`:
```markdown

> **2026-10-30:** the in-cluster collector/Tempo/Grafana described below moved to `kubernetes-manifests/legacy/`; the lab now runs a collector agent in k3s and the gateway stack on the Mac. Bring-up order and checks: [`observability/README.md`](observability/README.md).
```

- [ ] **Step 3: Execute sections 0-9 in order and record the outputs**

Run every command block of `observability/README.md` from the Mac in order. Expected: each block's stated output. Stop at the first mismatch and fix the owning task (no commit until the full pass is green). Keep the terminal transcript of sections 4, 6, 7 and 8 (targets list, the fault-span search count and trace id, the Loki match, the exemplar labels) for the commit body.

- [ ] **Step 4: Commit**

```bash
cd /Users/pronei/work/faults-lab/worktrees/service-beds-atropos-daemon
git add observability/README.md Walkthrough.md
git commit -m "docs(observability): bring-up runbook for the k3s agent + Mac gateway stack" -m "Verified end to end on <date>: Prometheus targets up (list), fault span trace <id> in Tempo, matching frontend log line in Loki, exemplar labels <...>." -m "Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>"
```

---

## Self-review

1. **Spec coverage.** Brief §1 (k3s): agent DaemonSet with otlp+filelog, memory_limiter/k8sattributes/resourcedetection/batch, otlp exporter to `${MAC_GATEWAY_ADDR}:4317`, debug optional, RBAC, Service name kept → Task 2; Prometheus exemplar storage, sidecar :16020 and gateway :8889 targets, static targets, kubernetes_sd as follow-up → Task 3 (+ Task 11 patch, README follow-ups); Tempo/Grafana out of the default kustomization into `legacy/` → Tasks 1-2. §2 (Mac): compose + gateway (tail_sampling atropos/error + probabilistic, spanmetrics, servicegraph, otlp→Tempo, otlphttp→Loki `/otlp`, prometheus :8889) → Task 5; Tempo 2.8+ local storage, Loki 3.x OTLP + structured metadata → Task 6; Grafana 12 datasources (Prometheus at NodePort, Tempo tracesToLogsV2 by `trace_id`, service map, exemplars, Loki) and fixed dashboards → Task 7; `.env.example` with `MAC_GATEWAY_ADDR`, `K3S_HOST` → Task 5. §3 (bed): go.mod replace/vendor via the existing helpers → Task 8; images (`docker build` + `k3s ctr images import`) → Task 10; sidecar overlay for one service + atropos-agent DaemonSet + `ATROPOS_HOST=sidecar` → Task 11; `OTEL_*` env on services and sidecars, `ATROPOS_POD_NAME` via the downward API → Tasks 4 and 11. §4 (runbook with exact commands) → Task 12. ADR-3 §4.1.10 (filelog + k8sattributes) → Task 2; §4.1.5 (tail sampling) → Task 5; §4.1.6 (collector hygiene, agent) → Task 2; §4.1.7/§5 (`by (service)` dashboards, Loki datasource) → Tasks 3 and 7. Gap, deliberate: ADR-3 items 1-4, 8, 9 are SDK changes and stay out (README follow-ups).
2. **Step scan.** Every YAML/config step carries the complete file; every verification step has a command and the output that means pass; the one code task (9) has test names and assertions with exact values. Deviations from the brief are stated where they bind (`OTEL_EXPORTER_OTLP_ENDPOINT` without scheme; `OTEL_LOGS_EXPORTER` a no-op today).
3. **Type/name consistency.** `otel-collector` Service ports 4317/4318/8888 (Task 2) ↔ `otel-collector:8888` scrape (Task 3) ↔ `otel-collector:4317` env (Tasks 4, 11); ConfigMap `lab-endpoints`/`MAC_GATEWAY_ADDR` (Task 2) ↔ Prometheus init container (Task 3); ConfigMap `prometheus-scrape-services` key `recommendationservice.yml` (Task 3) ↔ overlay patch (Task 11); mount `/etc/prometheus/sd/gateway.json` (Task 3 config ↔ init container); image names/tags `*:lab` (Task 10 ↔ Task 11); compose service names `tempo`/`loki` (Task 5) ↔ exporters `tempo:4317`, `loki:3100` (Task 5) ↔ datasource URLs (Task 7); metric names `calls_total`/`duration_milliseconds_bucket` + `service_name`/`span_kind` (Task 5 ↔ Task 7 dashboards ↔ README 8); Loki label `service_name` and structured metadata `trace_id` (Tasks 2, 6, 7, 9 ↔ README 7); `ATROPOSD_AGENT_SOCKET=/var/run/atropos-agent/agent.sock` ↔ hostPath `/var/run/atropos` shared with the agent DaemonSet (`atropos-run` volume, `daemonset.yaml:41-42,65-68`).
4. **Review Focus.** Each of the five lines names its pinning check: 1 → Task 2 config + README 9; 2 → Task 2 guards + README 7b; 3 → Task 2 guards + README 7c; 4 → README 2; 5 → Task 3 `honor_labels` + README 4b.
5. **Proportion.** The document is mostly the configuration it ships (there is no other way to state a collector pipeline or a Grafana datasource unambiguously); prose is limited to decisions and verifications.
