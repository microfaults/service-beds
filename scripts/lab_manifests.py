#!/usr/bin/env python3
"""Retag images in, and check, rendered manifests for the faults-lab namespace.

Reads a multi-document YAML stream (for example several concatenated
`kubectl kustomize` outputs) on stdin. `kind: List` and other `*List`
wrappers are flattened into their items first.

  lab_manifests.py retag NAME=TAG [NAME=TAG ...]
      Sets every container, initContainer and ephemeralContainer whose image
      repository is NAME to NAME:TAG with imagePullPolicy IfNotPresent;
      writes YAML to stdout. Fails if a NAME matched no container.

  lab_manifests.py check --namespace faults-lab [--budget-cpu 3900m --budget-memory 7680Mi]
      Prints one WORKLOAD line per workload, a TOTAL line and OK. On
      violations prints each as "VIOLATION <text>" to stderr and exits 1.
      Malformed input (unparsable quantities, wrongly typed fields, broken
      YAML) is printed as "ERROR <text>" and also exits 1.

Both commands refuse a stream with no documents ("ERROR empty manifest
stream", exit 1), so a failed upstream render cannot pass the gate.

The checker fails closed: a kind it does not recognise is a violation, and
any object carrying a pod spec or pod template is checked as a workload
whatever its kind.

Runs under Python 3.9 with PyYAML.
"""

import argparse
import math
import re
import sys
from decimal import Decimal
from typing import Dict, Iterator, List, Optional, Tuple

import yaml

CLUSTER_SCOPED = {
    "Namespace",
    "ClusterRole",
    "ClusterRoleBinding",
    "PersistentVolume",
    "StorageClass",
    "CustomResourceDefinition",
    "PriorityClass",
    "MutatingWebhookConfiguration",
    "ValidatingWebhookConfiguration",
    "APIService",
    "Node",
}

# Namespaced kinds the lab renders. Anything else is a violation.
KNOWN_NAMESPACED = {
    "Deployment",
    "StatefulSet",
    "DaemonSet",
    "Job",
    "CronJob",
    "Pod",
    "ReplicaSet",
    "Service",
    "ConfigMap",
    "Secret",
    "ServiceAccount",
    "Role",
    "RoleBinding",
    "PersistentVolumeClaim",
    "ResourceQuota",
    "LimitRange",
    "NetworkPolicy",
    "PodDisruptionBudget",
}

WORKLOAD_KINDS = {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob", "Pod"}

CONTAINER_FIELDS = (
    ("initContainers", "initContainer"),
    ("containers", "container"),
    ("ephemeralContainers", "ephemeralContainer"),
)

MEM_SUFFIXES = {
    "Ki": 1024,
    "Mi": 1024 ** 2,
    "Gi": 1024 ** 3,
    "Ti": 1024 ** 4,
    "K": 1000,
    "k": 1000,
    "M": 1000 ** 2,
    "G": 1000 ** 3,
    "T": 1000 ** 4,
    "": 1,
}

NUMBER = r"(\d+(?:\.\d*)?|\.\d+)"
CPU_RE = re.compile(r"^%s(m?)$" % NUMBER)
MEM_RE = re.compile(r"^%s(Ki|Mi|Gi|Ti|K|k|M|G|T|)$" % NUMBER)

MI = 1024 ** 2

MALFORMED = "malformed input: "

EMPTY_STREAM = "empty manifest stream"

Row = Tuple[str, int, int, int, int]


def _quantity_text(q) -> str:
    if isinstance(q, bool) or not isinstance(q, (str, int, float)):
        raise ValueError("quantity %r is not a string or number" % (q,))
    return str(q).strip()


def parse_cpu(q: str) -> int:
    """CPU quantity to millicores, rounded up: "1" -> 1000, "0.5" -> 500, "500m" -> 500, "0.5m" -> 1."""
    m = CPU_RE.match(_quantity_text(q))
    if not m:
        raise ValueError("unparsable cpu quantity %r" % (q,))
    value = Decimal(m.group(1))
    return math.ceil(value if m.group(2) else value * 1000)


def parse_mem(q: str) -> int:
    """Memory quantity to bytes, rounded up: Ki/Mi/Gi/Ti, K/M/G/T, or a plain integer."""
    m = MEM_RE.match(_quantity_text(q))
    if not m:
        raise ValueError("unparsable memory quantity %r" % (q,))
    return math.ceil(Decimal(m.group(1)) * MEM_SUFFIXES[m.group(2)])


def split_image(image: str) -> Tuple[str, Optional[str], Optional[str]]:
    """Split an image reference into (repository, tag, digest); tag is "" for "name:"."""
    digest = None
    if "@" in image:
        image, digest = image.split("@", 1)
    tag = None
    colon = image.rfind(":")
    if colon > image.rfind("/"):
        image, tag = image[:colon], image[colon + 1 :]
    return image, tag, digest


def _non_empty(docs: List) -> List:
    """Flatten, then refuse a stream with no documents: an empty render must not pass."""
    docs = flatten(docs)
    if all(doc is None or doc == {} for doc in docs):
        raise ValueError(EMPTY_STREAM)
    return docs


def flatten(docs: List) -> List:
    """Expand `kind: List` / `*List` wrappers into their items, recursively."""
    out = []
    for doc in docs:
        if (
            isinstance(doc, dict)
            and str(doc.get("kind") or "").endswith("List")
            and isinstance(doc.get("items"), list)
        ):
            out.extend(flatten(doc["items"]))
        else:
            out.append(doc)
    return out


def ref(doc: dict) -> str:
    meta = doc.get("metadata")
    name = meta.get("name") if isinstance(meta, dict) else None
    return "%s/%s" % (doc.get("kind"), name)


def _mapping(obj, what: str) -> dict:
    if obj is None:
        return {}
    if not isinstance(obj, dict):
        raise ValueError("%s is not a mapping" % what)
    return obj


def pod_spec(doc: dict) -> Optional[dict]:
    """The pod spec an object carries (Pod spec, pod template, or CronJob job template), if any."""
    spec = doc.get("spec")
    if not isinstance(spec, dict):
        if doc.get("kind") in WORKLOAD_KINDS:
            raise ValueError("spec is missing or not a mapping")
        return None
    if doc.get("kind") == "Pod" or "containers" in spec:
        return spec
    if "template" in spec:
        template = _mapping(spec["template"], "spec.template")
        return _mapping(template.get("spec"), "spec.template.spec")
    if "jobTemplate" in spec:
        job = _mapping(_mapping(spec["jobTemplate"], "spec.jobTemplate").get("spec"), "spec.jobTemplate.spec")
        template = _mapping(job.get("template"), "spec.jobTemplate.spec.template")
        return _mapping(template.get("spec"), "spec.jobTemplate.spec.template.spec")
    if doc.get("kind") in WORKLOAD_KINDS:
        raise ValueError("no pod template")
    return None


def containers(ps: dict) -> Iterator[Tuple[str, dict]]:
    """(label, container) for init, regular and ephemeral containers."""
    for field, label in CONTAINER_FIELDS:
        items = ps.get(field)
        if items is None:
            continue
        if not isinstance(items, list):
            raise ValueError("%s is not a list" % field)
        for c in items:
            if not isinstance(c, dict):
                raise ValueError("%s entry is not a mapping" % field)
            yield label, c


def _count(value, what: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ValueError("%s %r is not a non-negative integer" % (what, value))
    return value


def replicas(doc: dict) -> int:
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind in ("DaemonSet", "Pod"):
        return 1
    if kind == "Job":
        return _count(spec.get("parallelism", 1), "spec.parallelism")
    if kind == "CronJob":
        job = (spec.get("jobTemplate") or {}).get("spec") or {}
        return _count(job.get("parallelism", 1), "spec.jobTemplate.spec.parallelism")
    return _count(spec.get("replicas", 1), "spec.replicas")


def has_key(obj, key: str) -> bool:
    if isinstance(obj, dict):
        return key in obj or any(has_key(v, key) for v in obj.values())
    if isinstance(obj, list):
        return any(has_key(v, key) for v in obj)
    return False


def retag(docs: List[dict], tags: Dict[str, str]) -> List[dict]:
    docs = _non_empty(docs)
    matched = set()
    for doc in docs:
        if not isinstance(doc, dict):
            continue
        ps = pod_spec(doc)
        if not ps:
            continue
        for _, c in containers(ps):
            repo, _, _ = split_image(str(c.get("image", "")))
            if repo in tags:
                c["image"] = "%s:%s" % (repo, tags[repo])
                c["imagePullPolicy"] = "IfNotPresent"
                matched.add(repo)
    unmatched = sorted(set(tags) - matched)
    if unmatched:
        raise ValueError("unmatched image names: %s" % ", ".join(unmatched))
    return docs


def _check_doc(doc: dict, namespace: str, violations: List[str]) -> Optional[Row]:
    """Append the violations of one object; return its workload row if it carries a pod spec."""
    kind = doc.get("kind")
    meta = _mapping(doc.get("metadata"), "metadata")
    name = ref(doc)

    # 1, 2: scope and namespace; unknown kinds fail closed
    if kind in CLUSTER_SCOPED:
        if not (kind == "Namespace" and meta.get("name") == namespace):
            violations.append("%s: cluster-scoped object" % name)
    else:
        if kind not in KNOWN_NAMESPACED:
            violations.append("unrecognised kind %s" % name)
        if meta.get("namespace") != namespace:
            violations.append("%s: namespace %r, want %r" % (name, meta.get("namespace"), namespace))

    # 3: exposure outside the cluster
    if kind == "Service":
        sspec = _mapping(doc.get("spec"), "spec")
        stype = sspec.get("type")
        if stype in ("NodePort", "LoadBalancer"):
            violations.append("%s: Service type %s" % (name, stype))
        if sspec.get("externalIPs"):
            violations.append("%s: Service externalIPs %s" % (name, sspec.get("externalIPs")))
        if "loadBalancerIP" in sspec:
            violations.append("%s: Service loadBalancerIP %s" % (name, sspec.get("loadBalancerIP")))
    if has_key(doc, "nodePort"):
        violations.append("%s: nodePort field" % name)

    # 7: inline secret material
    if kind == "Secret" and (doc.get("data") or doc.get("stringData")):
        violations.append("%s: Secret carries data/stringData" % name)

    # 8: rollout strategy
    if kind == "Deployment":
        spec = _mapping(doc.get("spec"), "spec")
        stype = _mapping(spec.get("strategy"), "spec.strategy").get("type")
        if stype != "Recreate":
            violations.append("%s: strategy %s, want Recreate" % (name, stype or "RollingUpdate (default)"))

    ps = pod_spec(doc)
    if ps is None:
        return None

    # 4: host access
    for field in ("hostNetwork", "hostPID", "hostIPC"):
        if ps.get(field):
            violations.append("%s: %s true" % (name, field))
    for vol in ps.get("volumes") or []:
        vol = _mapping(vol, "volume")
        if "hostPath" in vol:
            violations.append("%s: hostPath volume %s" % (name, vol.get("name")))
    if _mapping(ps.get("securityContext"), "securityContext").get("privileged") is True:
        violations.append("%s: privileged pod securityContext" % name)

    init = {"requests": [0, 0], "limits": [0, 0]}
    main = {"requests": [0, 0], "limits": [0, 0]}
    for label, c in containers(ps):
        cname = "%s %s %s" % (name, label, c.get("name"))
        for port in c.get("ports") or []:
            if "hostPort" in _mapping(port, "port"):
                violations.append("%s: hostPort %s" % (cname, port["hostPort"]))
        if _mapping(c.get("securityContext"), "securityContext").get("privileged") is True:
            violations.append("%s: privileged true" % cname)

        # 5: resources present and non-zero
        res = _mapping(c.get("resources"), "resources")
        amounts = {}
        for section in ("requests", "limits"):
            sec = _mapping(res.get(section), "resources.%s" % section)
            values = []
            for key, parser in (("cpu", parse_cpu), ("memory", parse_mem)):
                raw = sec.get(key)
                if raw is None:
                    violations.append("%s: missing %s.%s" % (cname, section, key))
                    values.append(0)
                    continue
                n = parser(raw)
                if n == 0:
                    violations.append("%s: %s.%s is zero" % (cname, section, key))
                values.append(n)
            amounts[section] = values

        # 6: image tag
        image = c.get("image")
        if not isinstance(image, str) or not image:
            violations.append("%s: image missing" % cname)
        else:
            _, tag, digest = split_image(image)
            if not tag and digest is None:
                violations.append("%s: image %r has no explicit tag" % (cname, image))
            elif tag == "latest":
                violations.append("%s: image %r is tagged latest" % (cname, image))

        # Ephemeral containers are inspected but do not count toward the budget.
        if label == "initContainer":
            for section in init:
                init[section] = [max(a, b) for a, b in zip(init[section], amounts[section])]
        elif label == "container":
            for section in main:
                main[section] = [a + b for a, b in zip(main[section], amounts[section])]

    n = replicas(doc)
    return (
        name,
        n * max(main["requests"][0], init["requests"][0]),
        n * max(main["limits"][0], init["limits"][0]),
        n * max(main["requests"][1], init["requests"][1]),
        n * max(main["limits"][1], init["limits"][1]),
    )


def check(
    docs: List[dict], namespace: str, budget_cpu_m: Optional[int], budget_mem: Optional[int]
) -> Tuple[List[str], List[Row]]:
    violations = []  # type: List[str]
    rows = []  # type: List[Row]
    for i, doc in enumerate(_non_empty(docs), 1):
        if doc is None or doc == {}:
            continue
        if not isinstance(doc, dict):
            violations.append("document %d is a %s, not a mapping" % (i, type(doc).__name__))
            continue
        try:
            row = _check_doc(doc, namespace, violations)
        except (ValueError, TypeError, AttributeError, KeyError, ArithmeticError) as e:
            violations.append("%s%s: %s" % (MALFORMED, ref(doc), e))
            continue
        if row is not None:
            rows.append(row)

    # 9: budget
    totals = [sum(r[i] for r in rows) for i in range(1, 5)]
    if budget_cpu_m is not None:
        for label, value in (("requests", totals[0]), ("limits", totals[1])):
            if value > budget_cpu_m:
                violations.append("cpu %s %dm exceed budget %dm" % (label, value, budget_cpu_m))
    if budget_mem is not None:
        for label, value in (("requests", totals[2]), ("limits", totals[3])):
            if value > budget_mem:
                violations.append("memory %s %s exceed budget %s" % (label, _mi(value), _mi(budget_mem)))
    return violations, rows


def _mi(b: int) -> str:
    """Bytes as Mi, rounded up so a total is never understated."""
    return "%dMi" % (-(-b // MI))


def load_stream(text: str) -> List:
    return [d for d in yaml.safe_load_all(text) if d is not None]


def _run(args, parser) -> int:
    if args.cmd == "retag":
        tags = {}
        for pair in args.pairs:
            name, sep, tag = pair.partition("=")
            if not sep or not name or not tag:
                raise ValueError("bad NAME=TAG: %r" % pair)
            tags[name] = tag
        docs = retag(load_stream(sys.stdin.read()), tags)
        yaml.safe_dump_all(docs, sys.stdout, sort_keys=False)
        return 0

    budget_cpu = parse_cpu(args.budget_cpu) if args.budget_cpu else None
    budget_mem = parse_mem(args.budget_memory) if args.budget_memory else None
    violations, rows = check(load_stream(sys.stdin.read()), args.namespace, budget_cpu, budget_mem)
    for name, cr, cl, mr, ml in rows:
        print("WORKLOAD %s cpu_req=%dm cpu_lim=%dm mem_req=%s mem_lim=%s" % (name, cr, cl, _mi(mr), _mi(ml)))
    t = [sum(r[i] for r in rows) for i in range(1, 5)]
    print("TOTAL cpu_req=%dm cpu_lim=%dm mem_req=%s mem_lim=%s" % (t[0], t[1], _mi(t[2]), _mi(t[3])))
    if violations:
        for v in violations:
            print(("ERROR %s" if v.startswith(MALFORMED) else "VIOLATION %s") % v, file=sys.stderr)
        return 1
    print("OK")
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    pr = sub.add_parser("retag", help="set image tags (stdin -> stdout)")
    pr.add_argument("pairs", nargs="+", metavar="NAME=TAG")
    pc = sub.add_parser("check", help="check namespace safety and resource budget (stdin)")
    pc.add_argument("--namespace", required=True)
    pc.add_argument("--budget-cpu")
    pc.add_argument("--budget-memory")
    args = p.parse_args(argv)
    try:
        return _run(args, p)
    except (yaml.YAMLError, ValueError, TypeError, AttributeError, KeyError, ArithmeticError) as e:
        print("ERROR %s" % str(e).replace("\n", " "), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
