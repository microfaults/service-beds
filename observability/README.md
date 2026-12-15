# Observability stack: k3s agent → Mac gateway

> **History: the retired-VM setup.** This README describes the observability stack and deploy
> runbook from the retired UCSC VMs (namespace `default`, a NodePort, a ClusterRole, hostPath
> volumes and a privileged DaemonSet). Do not apply it to the lab box. The lab is deployed only
> with `scripts/lab-up.sh` into namespace `faults-lab`; see `AGENTS.md`.

Topology (2026-10-30): the k3s host (`$K3S_HOST`; the example value is 10.0.0.250) runs manteion,
the Go bed, Prometheus (NodePort 30090), a collector **agent** DaemonSet
(`otel-collector`, Service ports 4317/4318/8888), the atroposd sidecar on
recommendationservice (control port 16020) and the atropos-agent DaemonSet.
This Mac runs the load generator and the **gateway** stack
(`observability/mac/docker-compose.yml`): collector gateway `otel-gateway`,
Tempo, Loki, Grafana (http://localhost:3000). The agent forwards traces and
logs (the SDK's OTLP logs and container stdout) to `MAC_GATEWAY_ADDR:4317`;
Prometheus scrapes the gateway's spanmetrics at `MAC_GATEWAY_ADDR:8889`.

Ports on the Mac: 4317/4318/8889 listen on the LAN (the agent and Prometheus
reach them); the gateway's self-metrics 8888 and health 13133, Tempo 3200,
Loki 3100 and Grafana 3000 listen on `127.0.0.1` only.

Grafana is provisioned: datasource UIDs `prometheus` (the k3s NodePort),
`tempo`, `loki`; dashboards `atropos-overview` ("Atropos Service Overview"),
`boutique-services-red` ("Boutique Services — RED"), `experiment-hypothesis`
("Experiment Hypothesis"). The gateway's spanmetrics are `calls_total` and
`duration_milliseconds_*` (labels `service_name`, `span_name`, `span_kind`,
`status_code`). Loki's configured stream labels are `service_name`,
`service_namespace`, `deployment_environment_name` and the k8s names
(`k8s_namespace_name`, `k8s_pod_name`, `k8s_container_name`,
`k8s_deployment_name`, `k8s_node_name`); each is present only when the
producer sets the resource attribute, and nothing in this lab sets
`service.namespace` or `deployment.environment.name`. Loki's default index
labels stay on as well, so the SDK's `service.instance.id` shows up as
`service_instance_id`. `trace_id` and `span_id` are structured metadata.

All commands run from the repo root on the Mac unless marked otherwise.
Sections 0 (from the `ssh` line on), 2–9 and the host tear-down need the
cluster, `K3S_SSH` and a real `MAC_GATEWAY_ADDR`; section 1 and
"Validating offline on the Mac" do not.

## 0. Parameters (once)

```bash
cp -n observability/mac/.env.example observability/mac/.env
cp -n microservices-demo-go/kubernetes-manifests/lab.env.example microservices-demo-go/kubernetes-manifests/lab.env
ipconfig getifaddr en0          # this Mac's LAN address → MAC_GATEWAY_ADDR in BOTH files
$EDITOR observability/mac/.env microservices-demo-go/kubernetes-manifests/lab.env   # also K3S_SSH=user@$K3S_HOST in .env (example value 10.0.0.250)
set -a; source observability/mac/.env; set +a
ssh "$K3S_SSH" 'sudo cat /etc/rancher/k3s/k3s.yaml' | sed "s/127.0.0.1/$K3S_HOST/" > ~/.kube/k3s-lab.yaml
export KUBECONFIG=~/.kube/k3s-lab.yaml
kubectl get nodes -o wide                  # one node, STATUS Ready
ssh "$K3S_SSH" uname -m                    # x86_64 → PLATFORM=linux/amd64 (default); aarch64 → PLATFORM=linux/arm64
kubectl get deploy manteion                # READY 1/1 (manteion + Postgres are prerequisites)
```

`lab.env` is git-ignored and kustomize refuses to build the base without it;
left at `lab.env.example`'s `192.0.2.1` (a documentation address) the agent
exports into a black hole.

## 1. Mac gateway up

```bash
cd observability/mac && docker compose up -d && cd -
# Tempo and Loki answer "... waiting for 15s after being ready" for ~15-30 s
# after they start: poll every 5 s (at most 2 min) instead of one sleep + curl.
for i in $(seq 1 24); do
  t=$(curl -s localhost:3200/ready); l=$(curl -s localhost:3100/ready)
  [ "$t" = ready ] && [ "$l" = ready ] && break
  sleep 5
done; echo "tempo=[$t] loki=[$l]"                 # tempo=[ready] loki=[ready]
curl -s localhost:13133/ | jq -r .status            # Server available
curl -s localhost:3000/api/health | jq -r .database  # ok
curl -s localhost:3000/api/datasources | jq -r '.[] | "\(.name) \(.uid)"' | sort   # Loki loki / Prometheus prometheus / Tempo tempo
curl -s 'localhost:3000/api/search?type=dash-db' | jq -r '.[].uid' | sort          # atropos-overview / boutique-services-red / experiment-hypothesis
docker compose -f observability/mac/docker-compose.yml logs grafana 2>&1 | grep -ci 'provisioning.*error'   # 0
```

The last line stays `0` only because `grafana/provisioning/plugins/` and
`grafana/provisioning/alerting/` exist (each holds a `.gitkeep`); Grafana 12
logs a provisioning error for each one that is missing.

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
kubectl apply -k microservices-demo-go/overlays/lab
kubectl rollout status ds/otel-collector --timeout=180s
kubectl rollout status ds/atropos-agent --timeout=180s
kubectl rollout status deploy/prometheus --timeout=180s
kubectl rollout status deploy/recommendationservice --timeout=180s
kubectl get pods
```

`scripts/lab-images.sh` builds the eleven bed images `<service>:lab`
(adservice … shoppingassistantservice) plus `atroposd:lab`, `atropos-init:lab`
and `atropos-agent:lab` from the atropos-go checkout behind the
`worktrees/atropos-go` symlink (`ATROPOS_GO` overrides it), and imports them
into k3s's containerd over `K3S_SSH`; `IMPORT=0` only builds, and `ONLY_BED=1`
builds only the eleven bed images (skipping the three atropos ones). Every bed
build passes `--build-arg BUILDPLATFORM=linux/<native arch>` so its builder
stage runs natively (the Dockerfiles' `ARG BUILDPLATFORM=linux/amd64` default
would force an emulated builder); the images are still `$PLATFORM`. The overlay
(`microservices-demo-go/overlays/lab`, beside the base, not inside it) pins
those `:lab` tags, adds the atropos-agent DaemonSet and puts
recommendationservice behind the atroposd sidecar.

**Pending re-sync.** `scripts/lab-images.sh` builds the three atropos images
from the beds pin (`worktrees/atropos-beds-pin`, at atropos 7650eb6). Of the
eleven bed modules, cartservice and productcatalogservice vendor atropos
7650eb6. The SDK vendored into the other nine and the overlay's copy of the
atropos-agent DaemonSet (`microservices-demo-go/overlays/lab/atropos-agent-daemonset.yaml`)
are still from atropos df0886e. When the atropos netem plan lands, the pin
moves to its final commit, the bed modules are re-vendored and the DaemonSet
copy is re-synced with the pin: after that, rerun `scripts/lab-images.sh`
(and re-apply the overlay) before following this runbook again.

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
curl -s "http://$K3S_HOST:$PROM_NODEPORT/api/v1/query" --data-urlencode 'query=count by (service) (up{service!=""})' | jq -r '.data.result[].metric.service' | sort | tr '\n' ' '
```
Expected: `[]`, then the ten service names (`otel-agent` and `otel-gateway`
carry no `service` label, hence the `service!=""` matcher).

## 5. Traffic

```bash
kubectl get svc frontend-external            # EXTERNAL-IP = $K3S_HOST (k3s ServiceLB), PORT 80
FRONTEND="http://$K3S_HOST"
for i in $(seq 1 30); do curl -s -o /dev/null -w '%{http_code}\n' "$FRONTEND/product/OLJCESPC7Z"; done | sort | uniq -c
```
Expected: `30 200` (the product page calls recommendationservice). Or run zeus against `$FRONTEND/`.

If `EXTERNAL-IP` stays `<pending>`, Traefik (on by default in k3s) already
holds :80 and ServiceLB cannot bind it. Use the Service's NodePort instead,
`FRONTEND="http://$K3S_HOST:$(kubectl get svc frontend-external -o jsonpath='{.spec.ports[0].nodePort}')"`,
or `kubectl port-forward svc/frontend 8080:80 >/dev/null 2>&1 &` with
`FRONTEND=http://localhost:8080`. Sections 6 and 9 send their traffic to `$FRONTEND`.

## 6. A fault span in Tempo

Arm an inline latency on the sidecar under the slot id `runbook-latency` and
send traffic right away. While connected to manteion, `POST /admin/fault`
never confirms a slot. The first desired-state `200` that does not name the
slot drops it, but a `200` arrives only when manteion's document changes: a
`304` applies nothing and keeps the slot. Otherwise the fault watchdog drops
the unconfirmed slot after max(3·max(poll interval, long-poll hold), 30 s),
which is 90 s with the defaults. So the block ends by deleting the slot
explicitly (`DELETE /admin/fault/runbook-latency`): do not go on to section 7
before that answers `{"active":false}`, or sections 7–9 run with the 300 ms
fault still armed.
```bash
kubectl port-forward deploy/recommendationservice 16020:16020 >/dev/null 2>&1 &
for i in $(seq 1 10); do curl -sf localhost:16020/atropos/health >/dev/null && break; sleep 1; done
curl -s localhost:16020/atropos/health | jq -c '{status, host, capture}'
# {"status":"connected","host":"sidecar","capture":"transparent"}
curl -s -X POST localhost:16020/admin/fault -H 'Content-Type: application/json' \
  -d '{"id":"runbook-latency","category":"inline","fault_type":"latency","duration_ms":120000,"params":{"delay":"300ms","jitter":"0ms"}}' | jq -c .active
# true
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{time_total}\n' "$FRONTEND/product/OLJCESPC7Z"; done   # ≥ 0.3 s each
# tail_sampling holds a trace for decision_wait (30 s) before Tempo sees it:
# poll every 5 s, at most 2 min.
Q='{ name = "atropos.fault.inject" }'
for i in $(seq 1 24); do
  n=$(curl -s -G localhost:3200/api/search --data-urlencode "q=$Q" --data-urlencode 'limit=5' | jq '.traces | length')
  [ "${n:-0}" -ge 1 ] && break
  sleep 5
done; echo "$n"
TRACE_ID=$(curl -s -G localhost:3200/api/search --data-urlencode "q=$Q" --data-urlencode 'limit=1' | jq -r '.traces[0].traceID'); echo "$TRACE_ID"
curl -s -X DELETE localhost:16020/admin/fault/runbook-latency | jq -c .   # before section 7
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

SDK log records arrive twice by design: once over OTLP (with `trace_id`/`span_id`,
the stream to query for correlation) and once as the container's stdout copy
through the agent's filelog receiver. The frontend's own request lines exist
only on the stdout path, where the agent parses `trace_id`/`span_id` out of the
JSON line.

7b. Non-JSON lines are ingested too. The agent's filelog receiver starts at
the end of the files that exist at its first poll (`start_at: end`), so
atroposd's startup lines may already be behind it; restart the pod first so
they land in a new log file, which is read from its start:
```bash
kubectl rollout restart deploy/recommendationservice && kubectl rollout status deploy/recommendationservice --timeout=180s
for i in $(seq 1 12); do
  n=$(curl -s -G localhost:3100/loki/api/v1/query_range --data-urlencode 'query={k8s_container_name="atroposd"}' --data-urlencode 'limit=1' | jq '.data.result | length')
  [ "${n:-0}" -ge 1 ] && break
  sleep 5
done; echo "$n"   # 1
```
7c. No parser errors for JSON lines that lack trace fields (checkoutservice):
```bash
kubectl logs ds/otel-collector --since=10m | grep -c -i 'parse'    # 0
```

## 8. An exemplar in Grafana

Spanmetrics records exemplars from every span, before the gateway's tail
sampling decides what Tempo stores (`observability/mac/otel-gateway/config.yaml`,
`tail_sampling`): it keeps the traces carrying `atropos.fault.*` attributes or
an `atropos.*` span, the error traces and 20 % of the rest. Only the exemplars
of kept traces open a trace in Tempo; outside a fault window about four in
five answer "trace not found". Click a diamond inside the section-6 fault window.
```bash
EX=$(curl -s -G "http://$K3S_HOST:$PROM_NODEPORT/api/v1/query_exemplars" \
  --data-urlencode 'query=duration_milliseconds_bucket{service_name="frontend"}' \
  --data-urlencode "start=$(($(date +%s)-900))" --data-urlencode "end=$(date +%s)" \
  | jq -r '[.data[].exemplars[] | select((.value | tonumber) >= 300)][0].labels.trace_id'); echo "$EX"
curl -s -o /dev/null -w '%{http_code}\n' "http://localhost:3200/api/traces/$EX"
```
The `>= 300` filter keeps the exemplars of the section-6 fault window (the
300 ms latency puts their spans at 300 ms or more). Expected: a 32-hex trace
id, then `200` (Tempo has the trace). The id usually differs from `$TRACE_ID`:
the exporter keeps one exemplar per bucket per flush, so the stored one is
often another request of the window, and any fault-window exemplar is a kept
trace because tail sampling keeps `atropos.fault.*` traces. In Grafana → Dashboards →
"Boutique Services — RED" → "Span p95 latency (OTel spanmetrics, ms)": exemplar
diamonds; one inside the section-6 window opens its trace in Tempo. Dashboards → "Experiment
Hypothesis" → "Fault injections (rate) — must step only inside fault phases"
shows a `recommendationservice` series during step 6.

## 9. Gateway outage is survivable (Review Focus 1)

```bash
cd observability/mac && docker compose stop otel-gateway && cd -
# The outage: 60 s of traffic, so the agent has spans to queue and retry.
for i in $(seq 1 30); do curl -s -o /dev/null "$FRONTEND/product/OLJCESPC7Z"; sleep 2; done
kubectl get pods -l app=otel-collector            # still Running, RESTARTS unchanged
kubectl logs ds/otel-collector --since=1m | grep -c 'Exporting failed'   # ≥ 1
curl -s "http://$K3S_HOST:$PROM_NODEPORT/api/v1/query" --data-urlencode 'query=up{job="otel-gateway"}' | jq -r '.data.result[0].value[1]'   # 0
cd observability/mac && docker compose start otel-gateway && cd -
# The agent retries its queue once the gateway is back: poll every 5 s, at most 1 min.
for i in $(seq 1 12); do
  c=$(curl -s localhost:8888/metrics | grep '^otelcol_receiver_accepted_spans' | head -1)
  [ -n "$c" ] && [ "$(echo "$c" | awk '{print $NF}' | cut -d. -f1)" -gt 0 ] && break
  sleep 5
done; echo "$c"                                               # a line whose value is > 0
```
The traffic loop is the outage itself (60 s, long enough for the agent's
exporter to fail and for Prometheus to mark the `otel-gateway` target down),
not a wait for readiness.

## Validating offline on the Mac

Checks that need neither the cluster nor a real `MAC_GATEWAY_ADDR`. Docker
Desktop on this Mac shares the repo tree into containers, but bind mounts from
`/private/tmp` and `/var/folders` (`mktemp -d`, a scratch directory) come up
empty in the container: mount from a path under the repo, or copy files in
with `docker create` + `docker cp` (tar them with `COPYFILE_DISABLE=1`, or
macOS `._*` files land next to them). Homebrew `python3` has no PyYAML;
`/usr/bin/python3` does.

Manifests render (with `lab.env` present):
```bash
kubectl kustomize microservices-demo-go/kubernetes-manifests | grep -c '^kind:'   # 49
kubectl kustomize microservices-demo-go/overlays/lab | grep -c '^kind:'           # 50
kubectl kustomize microservices-demo-go/overlays/lab | grep -c 'image: .*:lab$'   # 14
```

Compose file and dashboards:
```bash
(cd observability/mac && docker compose config --quiet && echo COMPOSE_OK)   # COMPOSE_OK (needs .env with K3S_HOST)
jq -r .uid observability/mac/grafana/dashboards/*.json                       # atropos-overview / boutique-services-red / experiment-hypothesis
ls observability/mac/grafana/provisioning                                    # alerting dashboards datasources plugins
```

Gateway collector and Loki configs (bind mounts from the repo work):
```bash
docker run --rm -v "$PWD/observability/mac/otel-gateway/config.yaml:/etc/otelcol-contrib/config.yaml:ro" \
  otel/opentelemetry-collector-contrib:0.136.0 validate --config=/etc/otelcol-contrib/config.yaml && echo VALID   # VALID
docker run --rm -v "$PWD/observability/mac/loki/loki.yaml:/etc/loki/loki.yaml:ro" \
  grafana/loki:3.5.3 -config.file=/etc/loki/loki.yaml -verify-config 2>&1 | tail -1                         # ... config is valid
```

Agent collector config. Its `k8snode` resource detector builds an in-cluster
API client while the pipeline is built, so `validate` fails off-cluster with
`KUBERNETES_SERVICE_HOST and KUBERNETES_SERVICE_PORT must be defined` unless
it is given a fake in-cluster environment (nothing contacts an API server
during `validate`):
```bash
T=$(mktemp -d); SA=var/run/secrets/kubernetes.io/serviceaccount
mkdir -p "$T/conf" "$T/$SA"
kubectl kustomize microservices-demo-go/kubernetes-manifests | /usr/bin/python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "otel-collector-conf":
        sys.stdout.write(next(iter(d["data"].values())))' > "$T/conf/config.yaml"
echo dummy > "$T/$SA/token"; echo default > "$T/$SA/namespace"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=fake -days 1 -keyout /dev/null -out "$T/$SA/ca.crt" 2>/dev/null
C=$(docker create -e MAC_GATEWAY_ADDR=192.0.2.1 -e K8S_NODE_NAME=lab \
  -e KUBERNETES_SERVICE_HOST=127.0.0.1 -e KUBERNETES_SERVICE_PORT=443 \
  otel/opentelemetry-collector-contrib:0.136.0 validate --config=/conf/config.yaml)
(cd "$T" && COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -cf - conf var) | docker cp -q - "$C:/"
docker start -a "$C" && echo VALID; docker rm -f "$C" >/dev/null; rm -rf "$T"    # VALID
```

Prometheus config. Every file named by `scrape_config_files`
(`/etc/prometheus/scrape.d/*.yml`, the `prometheus-scrape-services` ConfigMap
keys and the overlay's `recommendationservice.yml`) must carry a top-level
`scrape_configs:` list; a bare `- job_name:` list fails with
`cannot unmarshal !!seq into config.ScrapeConfigs`:
```bash
T=$(mktemp -d); mkdir -p "$T/etc/prometheus/config" "$T/etc/prometheus/scrape.d" "$T/etc/prometheus/sd"
kubectl kustomize microservices-demo-go/overlays/lab | /usr/bin/python3 -c '
import sys, yaml, pathlib
out = pathlib.Path(sys.argv[1]) / "etc/prometheus"
dest = {"prometheus-conf": "config", "prometheus-scrape-services": "scrape.d"}
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] in dest:
        for k, v in d["data"].items():
            (out / dest[d["metadata"]["name"]] / k).write_text(v)' "$T"
printf '[{"targets":["192.0.2.1:8889"]}]\n' > "$T/etc/prometheus/sd/gateway.json"
C=$(docker create --entrypoint promtool prom/prometheus:v2.53.0 check config /etc/prometheus/config/prometheus.yml)
COPYFILE_DISABLE=1 tar -C "$T" --no-xattrs --no-mac-metadata -cf - etc | docker cp - "$C:/"
docker start -a "$C"; echo "promtool exit: $?"; docker rm -f "$C" >/dev/null; rm -rf "$T"   # SUCCESS ..., promtool exit: 0
```

Booting the Mac stack (section 1) is itself an offline check: it needs only
`K3S_HOST` in `.env` (Grafana's Prometheus datasource stays unreachable until
the cluster is up). Tear it down with `docker compose down -v`.

## Tear-down / legacy

- Mac: `cd observability/mac && docker compose down` (`-v` to drop data).
- Host: `kubectl delete -k microservices-demo-go/overlays/lab`.

### Falling back to the in-cluster stack of before (no Mac needed)

The base and `kubernetes-manifests/legacy` both own `Service/otel-collector`
and `ConfigMap/otel-collector-conf`: never apply them together, and remove the
agent before applying the legacy stack. The legacy collector exports its
spanmetrics on `otel-collector:8889`, which the base's Prometheus scrapes only
once `legacy/prometheus-scrape-legacy-gateway.json` adds the `legacy-gateway`
job to the `prometheus-scrape-services` ConfigMap. Prometheus runs without
`--web.enable-lifecycle` and without a config-reload sidecar
(`kubernetes-manifests/prometheus.yaml`), so it reads a changed scrape file
only when it restarts; its TSDB (`/prometheus`) is not on a volume, so the
restart drops the stored history.

Switch over:
```bash
kubectl delete -f microservices-demo-go/kubernetes-manifests/otel-collector.yaml   # the agent DaemonSet, its ServiceAccount, ClusterRole, ClusterRoleBinding, ConfigMap and Service
kubectl apply -k microservices-demo-go/kubernetes-manifests/legacy
kubectl patch configmap prometheus-scrape-services --type merge --patch-file microservices-demo-go/kubernetes-manifests/legacy/prometheus-scrape-legacy-gateway.json
kubectl rollout restart deploy/prometheus && kubectl rollout status deploy/prometheus --timeout=180s
```
Expected: section 4's target list shows `legacy-gateway up` (`otel-agent` and
`otel-gateway` are down while the legacy stack runs).

Switch back:
```bash
kubectl delete -k microservices-demo-go/kubernetes-manifests/legacy
kubectl patch configmap prometheus-scrape-services --type json -p '[{"op":"remove","path":"/data/legacy-gateway.yml"}]'
kubectl apply -k microservices-demo-go/overlays/lab        # or microservices-demo-go/kubernetes-manifests for the base alone
kubectl rollout restart deploy/prometheus && kubectl rollout status deploy/prometheus --timeout=180s
```
The explicit `remove` is needed: a key added by `kubectl patch` is not in the
ConfigMap's last-applied configuration, so `kubectl apply`'s three-way merge
leaves it in place.

## Follow-ups (out of scope here)

- Prometheus `kubernetes_sd_configs` instead of static targets (and a v3.x bump with native OTLP ingest).
- SDK: an option to silence the stdout half of the log tee when OTLP logs are on, so SDK records stop arriving in Loki twice.
- Push `feat/atroposd` and pin a pseudo-version so GitLab `go-verify` can resolve the replace.
