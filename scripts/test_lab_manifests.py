"""Unit tests for lab_manifests.py.

Run: cd scripts && /usr/bin/python3 -m unittest test_lab_manifests -v
"""

import os
import subprocess
import sys
import unittest

import yaml

import lab_manifests as lm

NS = "faults-lab"

CLEAN_DEPLOYMENT = """
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: faults-lab
spec:
  replicas: 1
  strategy:
    type: Recreate
  template:
    spec:
      containers:
      - name: web
        image: web:abc1234
        resources:
          requests: {cpu: 100m, memory: 64Mi}
          limits: {cpu: 200m, memory: 128Mi}
"""

RES = "resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {cpu: 10m, memory: 8Mi}}"


def load(text):
    return [d for d in yaml.safe_load_all(text) if d is not None]


def violations(text, budget_cpu=None, budget_mem=None):
    v, _ = lm.check(load(text), NS, budget_cpu, budget_mem)
    return v


class ParseTest(unittest.TestCase):
    def test_parse_cpu(self):
        self.assertEqual(lm.parse_cpu("500m"), 500)
        self.assertEqual(lm.parse_cpu("1"), 1000)
        self.assertEqual(lm.parse_cpu("0.5"), 500)

    def test_parse_mem(self):
        self.assertEqual(lm.parse_mem("128Mi"), 134217728)
        self.assertEqual(lm.parse_mem("1Gi"), 1073741824)


class CheckTest(unittest.TestCase):
    def assertViolation(self, text, needle):
        v = violations(text)
        self.assertTrue(any(needle in x for x in v), "no %r in %r" % (needle, v))

    def test_clean_deployment_passes(self):
        self.assertEqual(violations(CLEAN_DEPLOYMENT), [])

    def test_nodeport_service_fails(self):
        self.assertViolation("""
apiVersion: v1
kind: Service
metadata: {name: prometheus, namespace: faults-lab}
spec:
  type: NodePort
  ports: [{port: 9090, nodePort: 30090}]
""", "Service/prometheus")

    def test_loadbalancer_service_fails(self):
        self.assertViolation("""
apiVersion: v1
kind: Service
metadata: {name: frontend-external, namespace: faults-lab}
spec:
  type: LoadBalancer
  ports: [{port: 80}]
""", "Service/frontend-external")

    def test_external_ips_service_fails(self):
        self.assertViolation("""
apiVersion: v1
kind: Service
metadata: {name: manteion, namespace: faults-lab}
spec:
  type: ClusterIP
  externalIPs: [10.0.0.250]
  ports: [{port: 8080}]
""", "Service/manteion: Service externalIPs")

    def test_empty_external_ips_passes(self):
        self.assertEqual(violations("""
apiVersion: v1
kind: Service
metadata: {name: manteion, namespace: faults-lab}
spec:
  externalIPs: []
  ports: [{port: 8080}]
"""), [])

    def test_load_balancer_ip_fails(self):
        self.assertViolation("""
apiVersion: v1
kind: Service
metadata: {name: manteion, namespace: faults-lab}
spec:
  type: ClusterIP
  loadBalancerIP: 10.0.0.250
  ports: [{port: 8080}]
""", "Service/manteion: Service loadBalancerIP")

    def test_hostpath_volume_fails(self):
        self.assertViolation("""
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: faults-lab}
spec:
  template:
    spec:
      containers:
      - name: agent
        image: agent:abc1234
        %s
      volumes:
      - name: logs
        hostPath: {path: /var/log}
""" % RES, "hostPath")

    def test_cluster_role_fails(self):
        self.assertViolation("""
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: otel-collector}
rules: []
""", "ClusterRole/otel-collector")

    def test_namespace_faults_lab_allowed(self):
        self.assertEqual(violations("""
apiVersion: v1
kind: Namespace
metadata: {name: faults-lab}
"""), [])

    def test_wrong_namespace_fails(self):
        self.assertViolation(CLEAN_DEPLOYMENT.replace("namespace: faults-lab", "namespace: default"),
                             "Deployment/web: namespace 'default', want 'faults-lab'")

    def test_missing_limits_fails(self):
        text = CLEAN_DEPLOYMENT + """      initContainers:
      - name: init
        image: init:abc1234
        resources:
          requests: {cpu: 10m, memory: 8Mi}
"""
        v = violations(text)
        self.assertIn("Deployment/web initContainer init: missing limits.cpu", v)
        self.assertIn("Deployment/web initContainer init: missing limits.memory", v)
        self.assertFalse(any("requests" in x for x in v), v)

    def test_untagged_image_fails(self):
        self.assertViolation(CLEAN_DEPLOYMENT.replace("web:abc1234", "web"), "tag")
        self.assertViolation(CLEAN_DEPLOYMENT.replace("web:abc1234", "web:latest"), "latest")

    def test_secret_with_data_fails(self):
        self.assertViolation("""
apiVersion: v1
kind: Secret
metadata: {name: creds, namespace: faults-lab}
stringData: {password: x}
""", "Secret/creds")

    def test_rolling_update_deployment_fails(self):
        self.assertViolation(CLEAN_DEPLOYMENT.replace("type: Recreate", "type: RollingUpdate"),
                             "Recreate")

    def test_budget_uses_max_of_init_and_containers_times_replicas(self):
        text = """
apiVersion: apps/v1
kind: Deployment
metadata: {name: svc, namespace: faults-lab}
spec:
  replicas: 2
  strategy: {type: Recreate}
  template:
    spec:
      initContainers:
      - name: init
        image: init:abc1234
        resources: {requests: {cpu: 200m, memory: 8Mi}, limits: {cpu: 200m, memory: 8Mi}}
      containers:
      - name: a
        image: a:abc1234
        resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {cpu: 100m, memory: 8Mi}}
      - name: b
        image: b:abc1234
        resources: {requests: {cpu: 50m, memory: 8Mi}, limits: {cpu: 50m, memory: 8Mi}}
"""
        v, rows = lm.check(load(text), NS, None, None)
        self.assertEqual(v, [])
        self.assertEqual(len(rows), 1)
        name, cpu_req, cpu_lim, mem_req, mem_lim = rows[0]
        self.assertEqual(name, "Deployment/svc")
        self.assertEqual(cpu_lim, 400)
        self.assertEqual(cpu_req, 400)
        self.assertEqual(mem_lim, 2 * 16 * 1024 * 1024)

    def test_budget_exceeded_fails(self):
        # limits: 200m cpu, 128Mi memory
        v = violations(CLEAN_DEPLOYMENT, budget_cpu=150, budget_mem=lm.parse_mem("1Gi"))
        self.assertTrue(any("budget" in x and "cpu" in x for x in v), v)
        self.assertEqual(violations(CLEAN_DEPLOYMENT, budget_cpu=200, budget_mem=lm.parse_mem("128Mi")), [])
        v = violations(CLEAN_DEPLOYMENT, budget_cpu=1000, budget_mem=lm.parse_mem("100Mi"))
        self.assertIn("memory limits 128Mi exceed budget 100Mi", v)
        self.assertFalse(any("cpu" in x for x in v), v)


class RetagTest(unittest.TestCase):
    def test_retag_sets_tag_and_pull_policy(self):
        docs = load("""
apiVersion: apps/v1
kind: Deployment
metadata: {name: zeus, namespace: faults-lab}
spec:
  template:
    spec:
      initContainers:
      - name: wait
        image: zeus:old
      containers:
      - name: zeus
        image: zeus
      - name: other
        image: other:1.0
""")
        out = lm.retag(docs, {"zeus": "abc1234"})
        spec = out[0]["spec"]["template"]["spec"]
        for c in spec["initContainers"] + spec["containers"][:1]:
            self.assertEqual(c["image"], "zeus:abc1234")
            self.assertEqual(c["imagePullPolicy"], "IfNotPresent")
        self.assertEqual(spec["containers"][1]["image"], "other:1.0")
        self.assertNotIn("imagePullPolicy", spec["containers"][1])

    def test_retag_unmatched_name_raises(self):
        docs = load(CLEAN_DEPLOYMENT)
        with self.assertRaises(ValueError) as cm:
            lm.retag(docs, {"web": "x", "nosuch": "y"})
        self.assertIn("unmatched image names: nosuch", str(cm.exception))


POD_SPEC = """
      containers:
      - name: c
        image: c:1.0
        resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {cpu: 10m, memory: 8Mi}}
"""


class FailClosedTest(unittest.TestCase):
    def assertViolation(self, text, needle):
        v = violations(text)
        self.assertTrue(any(needle in x for x in v), "no %r in %r" % (needle, v))

    def test_unknown_pod_bearing_kind_is_checked(self):
        v = violations("""
apiVersion: v1
kind: ReplicationController
metadata: {name: rc, namespace: faults-lab}
spec:
  replicas: 1
  template:
    spec:
      hostNetwork: true
      containers:
      - name: c
        image: c
        resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {cpu: 10m, memory: 8Mi}}
""")
        self.assertIn("unrecognised kind ReplicationController/rc", v)
        self.assertTrue(any("hostNetwork" in x for x in v), v)
        self.assertTrue(any("no explicit tag" in x for x in v), v)

    def test_unrecognised_kind_fails(self):
        self.assertViolation("""
apiVersion: networking.k8s.io/v1
kind: IngressClass
metadata: {name: nginx, namespace: faults-lab}
""", "unrecognised kind IngressClass/nginx")

    def test_known_namespaced_kinds_pass(self):
        for kind in ("ConfigMap", "ServiceAccount", "Role", "RoleBinding", "PersistentVolumeClaim",
                     "ResourceQuota", "LimitRange", "NetworkPolicy", "PodDisruptionBudget"):
            self.assertEqual(violations("kind: %s\nmetadata: {name: x, namespace: faults-lab}\n" % kind), [], kind)

    def test_list_is_flattened(self):
        text = """
apiVersion: v1
kind: List
items:
- apiVersion: v1
  kind: Service
  metadata: {name: lb, namespace: faults-lab}
  spec: {type: LoadBalancer}
- apiVersion: v1
  kind: ServiceList
  items:
  - kind: ClusterRole
    metadata: {name: cr}
"""
        v = violations(text)
        self.assertIn("Service/lb: Service type LoadBalancer", v)
        self.assertIn("ClusterRole/cr: cluster-scoped object", v)
        out = lm.retag(load("kind: List\nitems:\n- " + CLEAN_DEPLOYMENT.strip().replace("\n", "\n  ")),
                       {"web": "new"})
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["spec"]["template"]["spec"]["containers"][0]["image"], "web:new")

    def test_non_mapping_document_fails(self):
        self.assertTrue(violations("just a string\n"))
        self.assertTrue(violations("- a\n- b\n"))
        self.assertEqual(violations("---\n---\n" + CLEAN_DEPLOYMENT + "---\n{}\n---\n"), [])

    def test_empty_stream_raises(self):
        for text in ("", "---\n---\n", "kind: List\nitems: []\n"):
            with self.assertRaises(ValueError) as cm:
                lm.check(load(text), NS, None, None)
            self.assertEqual(str(cm.exception), "empty manifest stream")
            with self.assertRaises(ValueError):
                lm.retag(load(text), {"web": "x"})

    def test_zero_or_null_quantities_fail(self):
        v = violations(CLEAN_DEPLOYMENT.replace("cpu: 200m", "cpu: 0").replace("memory: 64Mi", "memory: null"))
        self.assertIn("Deployment/web container web: limits.cpu is zero", v)
        self.assertIn("Deployment/web container web: missing requests.memory", v)

    def test_empty_tag_fails_and_digest_passes(self):
        self.assertViolation(CLEAN_DEPLOYMENT.replace("web:abc1234", '"web:"'), "no explicit tag")
        digest = "web@sha256:" + "a" * 64
        self.assertEqual(violations(CLEAN_DEPLOYMENT.replace("web:abc1234", digest)), [])

    def test_ephemeral_containers_inspected(self):
        text = CLEAN_DEPLOYMENT + """      ephemeralContainers:
      - name: debug
        image: busybox:latest
        securityContext: {privileged: true}
"""
        v = violations(text)
        self.assertTrue(any("ephemeralContainer debug" in x and "latest" in x for x in v), v)
        self.assertTrue(any("ephemeralContainer debug: privileged" in x for x in v), v)

    def test_malformed_input_is_a_violation(self):
        v = violations(CLEAN_DEPLOYMENT.replace("replicas: 1", "replicas: null"))
        self.assertTrue(any(x.startswith("malformed input: Deployment/web") for x in v), v)
        v = violations(CLEAN_DEPLOYMENT.replace("cpu: 200m", "cpu: 1500u"))
        self.assertTrue(any(x.startswith("malformed input:") for x in v), v)
        with self.assertRaises(ValueError):
            lm.parse_cpu("1500u")
        with self.assertRaises(ValueError):
            lm.parse_mem("1E")

    def test_quantities_round_up(self):
        self.assertEqual(lm.parse_cpu("0.5m"), 1)
        self.assertEqual(lm.parse_mem("0.1Gi"), 107374183)

    def test_cronjob_and_statefulset_templates(self):
        v = violations("""
apiVersion: batch/v1
kind: CronJob
metadata: {name: cj, namespace: faults-lab}
spec:
  schedule: "* * * * *"
  jobTemplate:
    spec:
      template:
        spec:
          hostPID: true
%s""" % POD_SPEC.replace("\n      ", "\n          "))
        self.assertIn("CronJob/cj: hostPID true", v)
        v = violations("""
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: ss, namespace: faults-lab}
spec:
  replicas: 3
  template:
    spec:
      hostIPC: true
%s""" % POD_SPEC)
        self.assertIn("StatefulSet/ss: hostIPC true", v)
        _, rows = lm.check(load("""
kind: StatefulSet
metadata: {name: ss, namespace: faults-lab}
spec:
  replicas: 3
  template:
    spec:
%s""" % POD_SPEC), NS, None, None)
        self.assertEqual(rows, [("StatefulSet/ss", 30, 30, 3 * 8 * 1024 * 1024, 3 * 8 * 1024 * 1024)])

    def test_host_network_port_and_privileged(self):
        text = CLEAN_DEPLOYMENT.replace("    spec:\n      containers:",
                                        "    spec:\n      hostNetwork: true\n      containers:")
        text = text.replace("        image: web:abc1234",
                            "        image: web:abc1234\n        ports: [{containerPort: 80, hostPort: 8080}]\n"
                            "        securityContext: {privileged: true}")
        v = violations(text)
        self.assertIn("Deployment/web: hostNetwork true", v)
        self.assertIn("Deployment/web container web: hostPort 8080", v)
        self.assertIn("Deployment/web container web: privileged true", v)

    def test_nodeport_field_on_clusterip_fails(self):
        self.assertViolation("""
kind: Service
metadata: {name: svc, namespace: faults-lab}
spec:
  type: ClusterIP
  ports: [{port: 80, nodePort: 30080}]
""", "Service/svc: nodePort field")

    def test_registry_port_images(self):
        self.assertViolation(CLEAN_DEPLOYMENT.replace("web:abc1234", "host:5000/web"), "no explicit tag")
        self.assertEqual(violations(CLEAN_DEPLOYMENT.replace("web:abc1234", "host:5000/web:1.0")), [])
        docs = load(CLEAN_DEPLOYMENT.replace("web:abc1234", "host:5000/web:1.0"))
        out = lm.retag(docs, {"host:5000/web": "abc"})
        self.assertEqual(out[0]["spec"]["template"]["spec"]["containers"][0]["image"], "host:5000/web:abc")


SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lab_manifests.py")


def run_cli(args, stdin):
    return subprocess.run([sys.executable, SCRIPT] + args, input=stdin, capture_output=True, text=True)


class CliTest(unittest.TestCase):
    def test_cli_check_ok(self):
        r = run_cli(["check", "--namespace", NS, "--budget-cpu", "1", "--budget-memory", "1Gi"],
                    CLEAN_DEPLOYMENT + "---\n---\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.splitlines(), [
            "WORKLOAD Deployment/web cpu_req=100m cpu_lim=200m mem_req=64Mi mem_lim=128Mi",
            "TOTAL cpu_req=100m cpu_lim=200m mem_req=64Mi mem_lim=128Mi",
            "OK",
        ])

    def test_cli_check_violation(self):
        r = run_cli(["check", "--namespace", NS], CLEAN_DEPLOYMENT.replace("type: Recreate", "type: RollingUpdate"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("VIOLATION Deployment/web: strategy RollingUpdate, want Recreate", r.stderr)
        self.assertNotIn("OK", r.stdout.splitlines())

    def test_cli_malformed_is_error_without_traceback(self):
        r = run_cli(["check", "--namespace", NS], CLEAN_DEPLOYMENT.replace("replicas: 1", "replicas: null"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("ERROR malformed input", r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        r = run_cli(["check", "--namespace", NS, "--budget-cpu", "1E"], CLEAN_DEPLOYMENT)
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stderr.startswith("ERROR "), r.stderr)
        self.assertNotIn("Traceback", r.stderr)
        r = run_cli(["check", "--namespace", NS], "a: [b\n")
        self.assertEqual(r.returncode, 1)
        self.assertTrue(r.stderr.startswith("ERROR "), r.stderr)

    def test_cli_check_empty_stream_fails(self):
        for stdin in ("", "\n", "---\n---\n"):
            r = run_cli(["check", "--namespace", NS], stdin)
            self.assertEqual(r.returncode, 1, repr(stdin))
            self.assertEqual(r.stderr, "ERROR empty manifest stream\n")
            self.assertNotIn("OK", r.stdout.splitlines())

    def test_cli_retag_empty_stream_fails(self):
        for stdin in ("", "---\n---\n"):
            r = run_cli(["retag", "web=new"], stdin)
            self.assertEqual(r.returncode, 1, repr(stdin))
            self.assertEqual(r.stderr, "ERROR empty manifest stream\n")
            self.assertEqual(r.stdout, "")

    def test_cli_stream_with_empty_documents_still_checks(self):
        r = run_cli(["check", "--namespace", NS], "---\n---\n" + CLEAN_DEPLOYMENT)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.splitlines()[-1], "OK")
        r = run_cli(["retag", "web=new"], "---\n" + CLEAN_DEPLOYMENT + "---\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("image: web:new", r.stdout)

    def test_cli_retag(self):
        r = run_cli(["retag", "web=new"], CLEAN_DEPLOYMENT)
        self.assertEqual(r.returncode, 0, r.stderr)
        c = load(r.stdout)[0]["spec"]["template"]["spec"]["containers"][0]
        self.assertEqual((c["image"], c["imagePullPolicy"]), ("web:new", "IfNotPresent"))
        r = run_cli(["retag", "nosuch=x"], CLEAN_DEPLOYMENT)
        self.assertEqual(r.returncode, 1)
        self.assertIn("ERROR unmatched image names: nosuch", r.stderr)


if __name__ == "__main__":
    unittest.main()
