#!/usr/bin/env python3
"""Read-only Docker orphan inventory backed by Forgejo task records."""

import argparse
import datetime as dt
import json
import re
import shlex
import subprocess
import urllib.request


TASK = re.compile(r"FORGEJO-ACTIONS-TASK-([0-9]+)_WORKFLOW-[a-f0-9]+_JOB-.+")
REPO = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_-][A-Za-z0-9_.-]*")
IMAGE = re.compile(r"localhost/bazzite-firebadnofire:ci-([0-9]+)-([0-9]+)")
BAZZITE = "universalblue/bazzite-firebadnofire"
API = "https://pubcode.archuser.org/api/v1"
TERMINAL = {"success", "failure", "cancelled", "canceled", "skipped"}
MINIMUM_AGE = dt.timedelta(hours=72)
LEASE_VOLUME = "bazzite-firebadnofire-ci-gc-lock-v1"
LEASE_LABEL_FORMAT = (
    '{{index .Labels "io.firebadnofire.ci.role"}}|'
    '{{index .Labels "io.firebadnofire.ci.protected"}}'
)


def timestamp(value):
    if not isinstance(value, str):
        raise ValueError("missing timestamp")
    value = re.sub(r"\.(\d+)(?=Z|[+-]\d\d:\d\d$)",
                   lambda match: "." + match[1][:6].ljust(6, "0"), value)
    result = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if result.tzinfo is None:
        raise ValueError("timestamp has no timezone")
    return result


def old_enough(value, now):
    try:
        finished = timestamp(value)
        return finished.year > 1970 and now - finished >= MINIMUM_AGE
    except (ValueError, TypeError, OverflowError):
        return False


def decode_fields(value):
    return [json.loads(field) for field in value.split("\t")]


class Docker:
    def __init__(self, daemon, ssh_host=None):
        self.daemon = daemon
        self.ssh_host = ssh_host

    def __call__(self, *command):
        args = ["docker"]
        if self.daemon == "dind":
            args.extend(["exec", "forgejo-runner-dind", "docker"])
        args.extend(command)
        if self.ssh_host:
            args = [
                "ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ConnectTimeout=8", self.ssh_host, shlex.join(args),
            ]
        return subprocess.check_output(args, text=True, timeout=35).strip()


def verify_record(proof):
    repo, run = proof["repo"], proof["run_id"]
    if not REPO.fullmatch(repo) or type(run) is not int or run <= 0:
        raise ValueError("invalid repository or run ID")
    root = f"{API}/repos/{repo}/actions/runs/{run}"

    def get(url):
        request = urllib.request.Request(url, headers={
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) PowerShell/7.5.4",
            "Accept": "application/json",
        })
        with urllib.request.urlopen(request, timeout=10) as response:
            if response.geturl() != url:
                raise ValueError("Forgejo returned a redirect instead of a task record")
            return json.load(response)

    record = get(root)
    if record.get("id") != run or record.get("repository", {}).get("full_name") != repo:
        raise ValueError("Forgejo run identity did not match")
    jobs = get(root + "/jobs")
    if isinstance(jobs, dict):
        jobs = jobs.get("jobs", [jobs] if "id" in jobs else [])
    matches = [j for j in jobs if j.get("task_id") == proof["task"]]
    if len(matches) != 1 or matches[0].get("run_id") != run:
        raise ValueError("Forgejo task did not uniquely match the run")
    return record, matches[0]


def record_confirmed(record, job, now):
    return (record.get("status") in TERMINAL and job.get("status") in TERMINAL
            and old_enough(record.get("stopped"), now))


def has_conflicting_work(docker):
    names = docker("ps", "--format", "{{.Names}}").splitlines()
    if docker.daemon == "dind":
        return bool(names)
    return any(TASK.fullmatch(name) for name in names)


def inventory_container(docker, proof, record, job, now):
    task = proof["task"]
    rows = docker("ps", "-a", "--no-trunc", "--format", "{{.ID}}\t{{.Names}}").splitlines()
    matches = []
    for row in rows:
        cid, name = row.split("\t", 1)
        match = TASK.fullmatch(name)
        if match and int(match[1]) == task:
            matches.append((cid, name))
    if len(matches) != 1:
        return None, "task container missing or ambiguous"
    cid, name = matches[0]
    fmt = "\t".join((
        "{{json .Id}}", "{{json .State.Status}}", "{{json .State.FinishedAt}}",
        "{{json .SizeRw}}", "{{json .Mounts}}",
        '{{json (index .Config.Labels "io.firebadnofire.ci.protected")}}',
    ))
    inspected, state, finished, size, mounts, protected = decode_fields(
        docker("container", "inspect", "--size", "--format", fmt, cid))
    if inspected != cid or state not in {"exited", "dead"} or not old_enough(finished, now):
        return None, "container identity, terminal state, or age did not pass"
    workspace = "/workspace/" + proof["repo"]
    if protected == "true" or not any(m.get("Destination") == workspace for m in mounts):
        return None, "protected container or workspace ownership mismatch"
    if not record_confirmed(record, job, now):
        return None, "Forgejo task or run is active, unconfirmed, or too recent"
    return {
        "kind": "container", "id": cid, "name": name, "bytes": size,
        "finish": finished, "job_url": job.get("html_url"),
        "retained_volumes": [m["Name"] for m in mounts if m.get("Type") == "volume"],
    }, None


def inventory_image(docker, proof, record, job, now):
    ref = proof.get("image", "")
    match = IMAGE.fullmatch(ref)
    if (docker.daemon != "dind" or proof["repo"] != BAZZITE or not match
            or int(match[1]) != proof["run_id"] or int(match[2]) != job.get("attempt")):
        return None, "tag, repository, run, or attempt did not match"
    fmt = "\t".join((
        "{{json .Id}}", "{{json .Created}}", "{{json .Size}}", "{{json .RepoTags}}",
        "{{json .RepoDigests}}",
        '{{json (index .Config.Labels "org.opencontainers.image.source")}}',
        '{{json (index .Config.Labels "org.opencontainers.image.revision")}}',
        '{{json (index .Config.Labels "io.firebadnofire.ci.protected")}}',
    ))
    iid, created, size, tags, digests, source, revision, protected = decode_fields(
        docker("image", "inspect", "--format", fmt, ref))
    if (protected == "true" or tags != [ref] or source != "https://pubcode.archuser.org/" + BAZZITE
            or any(not d.startswith("localhost/bazzite-firebadnofire@sha256:") for d in digests or [])
            or not revision or revision != record.get("commit_sha") or not old_enough(created, now)):
        return None, "protected, aliased, young, or unverified image"
    if docker("ps", "-a", "--filter", f"ancestor={iid}", "--format", "{{.ID}}"):
        return None, "container dependency present"
    if not record_confirmed(record, job, now):
        return None, "Forgejo task or run is active, unconfirmed, or too recent"
    return {"kind": "image-tag", "id": iid, "name": ref, "bytes": size,
            "created": created, "job_url": job.get("html_url")}, None


def inventory(docker, proofs, verify=verify_record, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    identity = docker("info", "--format", "{{.ID}}")
    if not identity:
        raise ValueError("Docker did not report a daemon ID")
    report = {"mode": "inventory-only", "daemon": docker.daemon, "daemon_id": identity,
              "checked_at": now.isoformat(), "candidates": [], "held": []}
    if has_conflicting_work(docker):
        report["held"].append({"reason": "active jobs or cleanup lease on daemon"})
        return report
    if docker.daemon == "dind":
        try:
            lease = docker("volume", "inspect", "--format", LEASE_LABEL_FORMAT, LEASE_VOLUME)
        except (OSError, subprocess.SubprocessError):
            lease = ""
        report["lease_volume"] = LEASE_VOLUME
        report["lease"] = "verified but not acquired" if lease == "gc-lock|true" else "unverified"
        if lease != "gc-lock|true":
            report["held"].append({"reason": "existing protected cleanup lease is unverified"})
            return report
    for proof in proofs:
        if proof.get("daemon") != docker.daemon:
            continue
        try:
            record, job = verify(proof)
            checker = inventory_image if proof.get("image") else inventory_container
            candidate, reason = checker(docker, proof, record, job, now)
            if candidate:
                report["candidates"].append(candidate)
            else:
                report["held"].append({"task": proof["task"], "reason": reason})
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
            report["held"].append({"task": proof.get("task"),
                                   "reason": f"verification unavailable ({type(exc).__name__})"})
    if docker("info", "--format", "{{.ID}}") != identity or has_conflicting_work(docker):
        report["candidates"].clear()
        report["held"].append({"reason": "daemon identity or active jobs changed during inventory"})
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daemon", choices=("host", "dind"), default="dind")
    parser.add_argument("--evidence", type=argparse.FileType("r"), required=True)
    parser.add_argument("--ssh-host", help="optional SSH host with a pinned known-host key")
    args = parser.parse_args()
    if args.ssh_host and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", args.ssh_host):
        parser.error("invalid SSH host")
    proofs = json.load(args.evidence)
    if not isinstance(proofs, list):
        parser.error("evidence must be a list of task records")
    result = inventory(Docker(args.daemon, args.ssh_host), proofs)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
