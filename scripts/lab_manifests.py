#!/usr/bin/env python3
"""Retag images in, and check, rendered manifests for the faults-lab namespace.

Reads a multi-document YAML stream (for example several concatenated
`kubectl kustomize` outputs) on stdin.

  lab_manifests.py retag NAME=TAG [NAME=TAG ...]
      Sets every container and initContainer whose image repository is NAME
      to NAME:TAG with imagePullPolicy IfNotPresent; writes YAML to stdout.
      Fails if a NAME matched no container.

  lab_manifests.py check --namespace faults-lab [--budget-cpu 3900m --budget-memory 7680Mi]
      Prints one WORKLOAD line per workload, a TOTAL line and OK. On
      violations prints each as "VIOLATION <text>" to stderr and exits 1.

Runs under Python 3.9 with PyYAML.
"""

import argparse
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

WORKLOAD_KINDS = {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob", "Pod"}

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
}

MI = 1024 ** 2

Row = Tuple[str, int, int, int, int]


def parse_cpu(q: str) -> int:
    """CPU quantity to millicores: "1" -> 1000, "0.5" -> 500, "500m" -> 500."""
    s = str(q).strip()
    if s.endswith("m"):
        return int(Decimal(s[:-1]))
    return int(Decimal(s) * 1000)


def parse_mem(q: str) -> int:
    """Memory quantity to bytes: Ki/Mi/Gi/Ti, K/M/G/T, or a plain integer."""
    s = str(q).strip()
    for suffix in sorted(MEM_SUFFIXES, key=len, reverse=True):
        if s.endswith(suffix):
            return int(Decimal(s[: -len(suffix)]) * MEM_SUFFIXES[suffix])
    return int(Decimal(s))


def split_image(image: str) -> Tuple[str, Optional[str], Optional[str]]:
    """Split an image reference into (repository, tag, digest)."""
    digest = None
    if "@" in image:
        image, digest = image.split("@", 1)
    tag = None
    colon = image.rfind(":")
    if colon > image.rfind("/"):
        image, tag = image[:colon], image[colon + 1 :]
    return image, tag, digest


def ref(doc: dict) -> str:
    return "%s/%s" % (doc.get("kind"), (doc.get("metadata") or {}).get("name"))


def pod_spec(doc: dict) -> Optional[dict]:
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind == "Pod":
        return spec
    if kind == "CronJob":
        return (((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec")
    if kind in WORKLOAD_KINDS:
        return (spec.get("template") or {}).get("spec")
    return None


def containers(ps: dict) -> Iterator[Tuple[str, dict]]:
    for field in ("initContainers", "containers"):
        for c in ps.get(field) or []:
            yield field, c


def replicas(doc: dict) -> int:
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind == "DaemonSet" or kind == "Pod":
        return 1
    if kind == "Job":
        return int(spec.get("parallelism", 1))
    if kind == "CronJob":
        return int(((spec.get("jobTemplate") or {}).get("spec") or {}).get("parallelism", 1))
    return int(spec.get("replicas", 1))


def has_key(obj, key: str) -> bool:
    if isinstance(obj, dict):
        return key in obj or any(has_key(v, key) for v in obj.values())
    if isinstance(obj, list):
        return any(has_key(v, key) for v in obj)
    return False


def retag(docs: List[dict], tags: Dict[str, str]) -> List[dict]:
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


def _resources(c: dict, section: str) -> Tuple[int, int]:
    r = (c.get("resources") or {}).get(section) or {}
    cpu = parse_cpu(r["cpu"]) if "cpu" in r else 0
    mem = parse_mem(r["memory"]) if "memory" in r else 0
    return cpu, mem


def check(
    docs: List[dict], namespace: str, budget_cpu_m: Optional[int], budget_mem: Optional[int]
) -> Tuple[List[str], List[Row]]:
    violations = []  # type: List[str]
    rows = []  # type: List[Row]
    for doc in docs:
        if not isinstance(doc, dict) or not doc:
            continue
        kind = doc.get("kind")
        meta = doc.get("metadata") or {}
        name = ref(doc)

        # 1, 2: scope and namespace
        if kind in CLUSTER_SCOPED:
            if not (kind == "Namespace" and meta.get("name") == namespace):
                violations.append("%s: cluster-scoped object" % name)
        elif meta.get("namespace") != namespace:
            violations.append("%s: namespace %r, want %r" % (name, meta.get("namespace"), namespace))

        # 3: exposure outside the cluster
        if kind == "Service":
            stype = (doc.get("spec") or {}).get("type")
            if stype in ("NodePort", "LoadBalancer"):
                violations.append("%s: Service type %s" % (name, stype))
        if has_key(doc, "nodePort"):
            violations.append("%s: nodePort field" % name)

        # 7: inline secret material
        if kind == "Secret" and (doc.get("data") or doc.get("stringData")):
            violations.append("%s: Secret carries data/stringData" % name)

        # 8: rollout strategy
        if kind == "Deployment":
            stype = ((doc.get("spec") or {}).get("strategy") or {}).get("type")
            if stype != "Recreate":
                violations.append("%s: strategy %s, want Recreate" % (name, stype or "RollingUpdate (default)"))

        ps = pod_spec(doc)
        if ps is None:
            continue

        # 4: host access
        for field in ("hostNetwork", "hostPID", "hostIPC"):
            if ps.get(field):
                violations.append("%s: %s true" % (name, field))
        for vol in ps.get("volumes") or []:
            if "hostPath" in vol:
                violations.append("%s: hostPath volume %s" % (name, vol.get("name")))
        if ((ps.get("securityContext") or {}).get("privileged")) is True:
            violations.append("%s: privileged pod securityContext" % name)

        init_req = [0, 0]
        init_lim = [0, 0]
        main_req = [0, 0]
        main_lim = [0, 0]
        for field, c in containers(ps):
            cname = "%s container %s" % (name, c.get("name"))
            if field == "initContainers":
                cname = "%s initContainer %s" % (name, c.get("name"))
            for port in c.get("ports") or []:
                if "hostPort" in port:
                    violations.append("%s: hostPort %s" % (cname, port["hostPort"]))
            if ((c.get("securityContext") or {}).get("privileged")) is True:
                violations.append("%s: privileged true" % cname)

            # 5: resources
            res = c.get("resources") or {}
            for section in ("requests", "limits"):
                sec = res.get(section) or {}
                for key in ("cpu", "memory"):
                    if key not in sec:
                        violations.append("%s: missing %s.%s" % (cname, section, key))

            # 6: image tag
            image = str(c.get("image", ""))
            _, tag, digest = split_image(image)
            if tag is None and digest is None:
                violations.append("%s: image %r has no explicit tag" % (cname, image))
            elif tag == "latest":
                violations.append("%s: image %r is tagged latest" % (cname, image))

            rc, rm = _resources(c, "requests")
            lc, lm = _resources(c, "limits")
            if field == "initContainers":
                init_req = [max(init_req[0], rc), max(init_req[1], rm)]
                init_lim = [max(init_lim[0], lc), max(init_lim[1], lm)]
            else:
                main_req = [main_req[0] + rc, main_req[1] + rm]
                main_lim = [main_lim[0] + lc, main_lim[1] + lm]

        n = replicas(doc)
        rows.append(
            (
                name,
                n * max(main_req[0], init_req[0]),
                n * max(main_lim[0], init_lim[0]),
                n * max(main_req[1], init_req[1]),
                n * max(main_lim[1], init_lim[1]),
            )
        )

    # 9: budget
    totals = [sum(r[i] for r in rows) for i in range(1, 5)]
    if budget_cpu_m is not None:
        for label, value in (("requests", totals[0]), ("limits", totals[1])):
            if value > budget_cpu_m:
                violations.append("cpu %s %dm exceed budget %dm" % (label, value, budget_cpu_m))
    if budget_mem is not None:
        for label, value in (("requests", totals[2]), ("limits", totals[3])):
            if value > budget_mem:
                violations.append(
                    "memory %s %s exceed budget %s" % (label, _mi(value), _mi(budget_mem))
                )
    return violations, rows


def _mi(b: int) -> str:
    """Bytes as Mi, rounded up so a total is never understated."""
    return "%dMi" % (-(-b // MI))


def load_stream(text: str) -> List[dict]:
    return [d for d in yaml.safe_load_all(text) if d is not None]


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

    docs = load_stream(sys.stdin.read())

    if args.cmd == "retag":
        tags = {}
        for pair in args.pairs:
            name, sep, tag = pair.partition("=")
            if not sep or not name or not tag:
                p.error("bad NAME=TAG: %r" % pair)
            tags[name] = tag
        try:
            retag(docs, tags)
        except ValueError as e:
            print("ERROR %s" % e, file=sys.stderr)
            return 1
        yaml.safe_dump_all(docs, sys.stdout, sort_keys=False)
        return 0

    budget_cpu = parse_cpu(args.budget_cpu) if args.budget_cpu else None
    budget_mem = parse_mem(args.budget_memory) if args.budget_memory else None
    violations, rows = check(docs, args.namespace, budget_cpu, budget_mem)
    for name, cr, cl, mr, ml in rows:
        print("WORKLOAD %s cpu_req=%dm cpu_lim=%dm mem_req=%s mem_lim=%s" % (name, cr, cl, _mi(mr), _mi(ml)))
    t = [sum(r[i] for r in rows) for i in range(1, 5)]
    print("TOTAL cpu_req=%dm cpu_lim=%dm mem_req=%s mem_lim=%s" % (t[0], t[1], _mi(t[2]), _mi(t[3])))
    if violations:
        for v in violations:
            print("VIOLATION %s" % v, file=sys.stderr)
        return 1
    print("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
