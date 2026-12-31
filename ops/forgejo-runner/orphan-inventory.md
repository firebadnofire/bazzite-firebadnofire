# Forgejo runner orphan inventory

Run `python3 ops/forgejo-runner/orphan-inventory.py --evidence evidence.json`
against the dedicated DinD daemon. Use `--daemon host` for legacy task
containers on the outer daemon. The optional SSH target requires an existing
known-host key and uses noninteractive authentication.

Supply a JSON list of observations from Forgejo task records. Each contains
`daemon`, `repo`, `run_id`, and `task`. For a Bazzite local image tag, also
supply its `image` reference. An evidence list suggests identities to check.
The tool independently reads the current Forgejo job and run status.

Candidates must be at least 72 hours old. A stopped job container must have the
matching Forgejo task identifier and repository workspace mount. Its mounted
volumes are retained. An image must be in Bazzite's local run-tag namespace,
match the authoritative run, attempt and source revision, and have no aliases
or dependent containers. Protected labels and incomplete ownership are reasons
to hold an object. The output contains exact immutable IDs and a Docker
footprint estimate.

The tool checks for active jobs before and after gathering evidence and
discards the plan if the daemon changes. It does not acquire or create a
lease, and it has no apply mode. A separately approved executor must acquire
the existing exclusive Bazzite cleanup lease where applicable, revalidate the
plan and pending/running jobs, and use non-forced operations on the exact
approved IDs and tag. Do not infer ownership of unlabeled volumes or cache
entries from the absence of an attached container.

Run the isolated validation with
`python3 ops/forgejo-runner/tests/test-orphan-inventory.py`.
