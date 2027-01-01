#!/usr/bin/env python3
"""Discover, verify, and log runner orphan candidates without modifying Docker."""

import concurrent.futures
import datetime as dt
import functools
import importlib.util
import json
import os
import pathlib
import subprocess
import urllib.parse
import urllib.request


base_script = pathlib.Path(__file__).with_name('orphan-inventory.py')
spec = importlib.util.spec_from_file_location('orphan_inventory', base_script)
auditor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(auditor)

STORE_MOUNT = '/mnt/1tb-disk'
HOST_DOCKER = '/var/lib/docker'
MINIMUM_FREE = 80 * 2**30
DAEMONS = {
    'dind': '73e62090-7fdb-401a-aa7a-f44135c201db',
    'host': '422d971e-4420-4d29-b8a9-821f6bc35c98',
}
MAX_OBJECTS = 12


def available(path):
    stat = os.statvfs(path)
    return stat.f_bavail * stat.f_frsize


def capacity_warning(free):
    if free < MINIMUM_FREE:
        return f'Dedicated DinD storage below the 80 GiB operating target ({free} available bytes)'
    return ''


@functools.lru_cache(maxsize=100)
def get(repo, suffix):
    if not auditor.REPO.fullmatch(repo):
        raise ValueError('unrecognized repository name')
    url = f'{auditor.API}/repos/{repo}/actions/runs{suffix}'
    request = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0', 'Accept': 'application/json'})
    with urllib.request.urlopen(request, timeout=6) as response:
        if response.geturl() != url:
            raise ValueError('unexpected Forgejo redirect')
        return json.load(response)


def jobs_for(repo, run):
    jobs = get(repo, f'/{run}/jobs')
    if isinstance(jobs, dict):
        return jobs.get('jobs', [jobs] if 'id' in jobs else [])
    return jobs


def discover_stopped(docker, now):
    fmt = '{{.ID}}\t{{.Names}}'
    records = []
    for row in docker('ps', '--all', '--no-trunc', '--format', fmt).splitlines():
        object_id, name = row.split('\t', 1)
        matched = auditor.TASK.fullmatch(name)
        if not matched:
            continue
        inspected = docker('container', 'inspect', '--format', '{{json .State}}\t{{json .Mounts}}', object_id)
        state, mounts = auditor.decode_fields(inspected)
        finish = state.get('FinishedAt')
        if state.get('Status') not in {'exited', 'dead'} or not auditor.old_enough(finish, now):
            continue
        workspaces = {mount['Destination'][len('/workspace/'):] for mount in mounts
                      if mount.get('Destination', '').startswith('/workspace/')}
        repo = next(iter(workspaces)) if len(workspaces) == 1 else ''
        records.append({'id': object_id, 'task': int(matched[1]), 'repo': repo, 'finish': finish})
    return records


def discover_images(docker, now):
    if docker.daemon != 'dind':
        return []
    records = []
    for tag in docker('image', 'ls', '--format', '{{.Repository}}:{{.Tag}}').splitlines():
        match = auditor.IMAGE.fullmatch(tag)
        if match:
            created = docker('image', 'inspect', '--format', '{{.Created}}', tag)
            if auditor.old_enough(created, now):
                records.append({'image': tag, 'run_id': int(match[1]), 'attempt': int(match[2]), 'repo': auditor.BAZZITE})
    return records


def find_task(record):
    repo = record['repo']
    if record.get('image'):
        run = record['run_id']
        jobs = [job for job in jobs_for(repo, run) if job.get('name') == 'x86_64 image'
                and job.get('attempt') == record['attempt'] and type(job.get('task_id')) is int]
        return (run, jobs[0]['task_id']) if len(jobs) == 1 else None

    finished = auditor.timestamp(record['finish'])
    for page in range(1, 5):
        query = urllib.parse.urlencode({'limit': 25, 'page': page})
        runs = get(repo, f'?{query}').get('workflow_runs', [])
        if not runs:
            break
        for run in runs:
            stop = run.get('stopped')
            if stop and abs(auditor.timestamp(stop) - finished) <= dt.timedelta(days=2):
                if any(job.get('task_id') == record['task'] for job in jobs_for(repo, run['id'])):
                    return run['id'], record['task']
        if all(run.get('created') and auditor.timestamp(run['created']) < finished - dt.timedelta(days=2) for run in runs):
            break
    return None


def build_proof(daemon, record):
    try:
        match = find_task(record)
    except (ValueError, OSError, KeyError, TypeError):
        match = None
    if not match:
        return None, {'task': record.get('task'), 'image': record.get('image'),
                      'id': record.get('id'), 'reason': 'authoritative task record unavailable'}
    proof = dict(daemon=daemon, repo=record['repo'], run_id=match[0], task=match[1])
    if record.get('image'):
        proof['image'] = record['image']
    return proof, None


def audit(daemon, identity, now):
    docker = auditor.Docker(daemon)
    if docker('info', '--format', '{{.ID}}') != identity:
        raise ValueError('unexpected Docker daemon identity')
    if auditor.has_conflicting_work(docker):
        return auditor.inventory(docker, [], now=now)

    discovered = discover_stopped(docker, now) + discover_images(docker, now)
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        checks = list(pool.map(lambda record: build_proof(daemon, record), discovered[:MAX_OBJECTS]))
    result = auditor.inventory(docker, [proof for proof, _ in checks if proof], now=now)
    if result['daemon_id'] != identity:
        raise ValueError('Docker daemon changed during discovery')
    result['discovered'] = len(discovered)
    result['held'].extend(held for _, held in checks if held)
    if len(discovered) > MAX_OBJECTS:
        result['held'].append({'reason': 'bounded discovery deferred additional objects', 'count': len(discovered) - MAX_OBJECTS})
    return result


def main():
    guard = subprocess.run(['/usr/local/libexec/forgejo-runner-storage-guard'], capture_output=True, text=True, timeout=6)
    if guard.returncode:
        print('<4>Dedicated runner storage guard could not verify the configured mount and sentinel', flush=True)
        return 1
    storage = {'dind_available_bytes': available(STORE_MOUNT), 'outer_available_bytes': available(HOST_DOCKER),
               'operating_target_bytes': MINIMUM_FREE}
    mount_format = '{{range .Mounts}}{{if eq .Destination "/var/lib/docker"}}{{.Type}}|{{.Source}}{{end}}{{end}}'
    live_mount = subprocess.check_output(['docker', 'inspect', 'forgejo-runner-dind', '--format', mount_format],
                                         text=True, timeout=8).strip()
    storage['live_dind_mount'] = live_mount
    correct_mount = live_mount == 'bind|/mnt/1tb-disk/forgejo-runner-dind-data'
    if not correct_mount:
        print('<4>Live Forgejo DinD is using a different data root than the guarded mount', flush=True)
    message = capacity_warning(storage['dind_available_bytes'])
    if message:
        print(f'<4>{message}', flush=True)
    now = dt.datetime.now(dt.timezone.utc)
    report = {'mode': 'inventory-only', 'checked_at': now.isoformat(), 'storage': storage, 'audits': []}
    for name, identity in DAEMONS.items():
        if name == 'dind' and not correct_mount:
            report['audits'].append({'daemon': name, 'error': 'unexpected live data root'})
            continue
        try:
            report['audits'].append(audit(name, identity, now))
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as issue:
            print(f'<4>{name} inventory unavailable ({type(issue).__name__})', flush=True)
            report['audits'].append({'daemon': name, 'error': type(issue).__name__})
    print(json.dumps(report, sort_keys=True), flush=True)
    return int(any('error' in record for record in report['audits']))


if __name__ == '__main__':
    raise SystemExit(main())
