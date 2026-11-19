"""Unit tests for lab_manifests.py.

Run: cd scripts && /usr/bin/python3 -m unittest test_lab_manifests -v
"""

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
                             "Deployment/web")

    def test_missing_limits_fails(self):
        text = CLEAN_DEPLOYMENT + """      initContainers:
      - name: init
        image: init:abc1234
        resources:
          requests: {cpu: 10m, memory: 8Mi}
"""
        self.assertViolation(text, "init")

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


if __name__ == "__main__":
    unittest.main()
