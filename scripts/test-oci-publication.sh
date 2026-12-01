#!/usr/bin/bash

set -Eeuo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly root
fake_bin="$(mktemp -d)"
readonly fake_bin
trap 'rm -rf -- "${fake_bin}"' EXIT

cat >"${fake_bin}/docker" <<'SH'
#!/usr/bin/bash
set -Eeuo pipefail
case "${1:-}" in
    save)
        touch "$3"
        ;;
    info)
        echo "Docker daemon reachable: ID=fake"
        ;;
    buildx)
        if [[ "${FAKE_RESOLVE_STATUS:-0}" -ne 0 ]]; then
            exit "${FAKE_RESOLVE_STATUS}"
        fi
        printf '{"digest":"sha256:%064d"}\n' 0
        ;;
    *)
        echo "unexpected fake docker invocation: $*" >&2
        exit 99
        ;;
esac
SH
cat >"${fake_bin}/skopeo" <<'SH'
#!/usr/bin/bash
echo attempt >> "${FAKE_ATTEMPTS}"
printf '%s\n' "${FAKE_PUSH_ERROR:-}" >&2
exit "${FAKE_PUSH_STATUS:-0}"
SH
cat >"${fake_bin}/curl" <<'SH'
#!/usr/bin/bash
printf '401'
SH
cat >"${fake_bin}/getent" <<'SH'
#!/usr/bin/bash
printf '127.0.0.1 STREAM registry.invalid\n'
SH
printf '#!/usr/bin/bash\nexit 0\n' >"${fake_bin}/sleep"
chmod 0755 "${fake_bin}/skopeo" "${fake_bin}/sleep" "${fake_bin}/docker" "${fake_bin}/curl" "${fake_bin}/getent"

export PATH="${fake_bin}:${PATH}"
export IMAGE_REGISTRY=registry.invalid
source "${root}/scripts/oci-publication.sh"
export DOCKER_CONFIG="${fake_bin}"
registry_origin() { "$@"; }

log_file="${fake_bin}/log"
export FAKE_ATTEMPTS="${fake_bin}/attempts"
readonly log_file

export FAKE_PUSH_STATUS=42
status=0
push_reference localhost/source:test registry.invalid/example:test >"${log_file}" 2>&1 || status="$?"
[[ "${status}" -eq 42 ]] || {
    echo "error: push_reference did not preserve skopeo copy status 42" >&2
    exit 1
}
for expected in \
    "skopeo copy returned status 42" \
    "Docker daemon reachable" \
    "Registry /v2/ unauthenticated HTTP status: 401"; do
    grep -Fq "${expected}" "${log_file}" || {
        echo "error: publication diagnostics omitted: ${expected}" >&2
        exit 1
    }
done
if [[ -r /sys/fs/cgroup/memory.events ]]; then
    grep -Fq "Job cgroup memory events" "${log_file}" || {
        echo "error: publication diagnostics omitted available cgroup memory events" >&2
        exit 1
    }
fi

for scenario in '413 Payload Too Large' '503 Service Unavailable'; do
    : >"${FAKE_ATTEMPTS}"
    export FAKE_PUSH_ERROR="unexpected status from PUT request to https://registry.invalid/upload?secret=private: ${scenario}"
    status=0
    push_reference localhost/source:test registry.invalid/example:test >"${log_file}" 2>&1 || status="$?"
    [[ "${status}" -eq 42 ]]
    if [[ "${scenario}" == 413* ]]; then
        [[ "$(wc -l <"${FAKE_ATTEMPTS}")" -eq 1 ]]
        grep -Fq 'upload size restriction (HTTP 413)' "${log_file}"
    else
        [[ "$(wc -l <"${FAKE_ATTEMPTS}")" -eq 2 ]]
        grep -Fq 'registry or reverse proxy error (HTTP 5xx)' "${log_file}"
    fi
    if grep -Fq 'secret=private' "${log_file}"; then
        echo 'error: publication diagnostics exposed raw registry output' >&2
        exit 1
    fi
done

export FAKE_RESOLVE_STATUS=0
digest="$(resolve_digest registry.invalid/example:test)"
[[ "${digest}" == "sha256:$(printf '%064d' 0)" ]] || {
    echo "error: resolve_digest did not return the registry descriptor digest" >&2
    exit 1
}

export FAKE_RESOLVE_STATUS=17
status=0
resolve_digest registry.invalid/example:test >"${log_file}" 2>&1 || status="$?"
[[ "${status}" -eq 17 ]] || {
    echo "error: resolve_digest did not preserve imagetools status 17" >&2
    exit 1
}
grep -Fq "registry digest resolution returned status 17" "${log_file}" || {
    echo "error: digest-resolution failure status was not diagnosed" >&2
    exit 1
}

rm -f -- "${log_file}"
echo "OCI publication helper tests passed"
