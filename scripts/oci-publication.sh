#!/usr/bin/bash

set -Eeuo pipefail

verify_registry_transport() {
    local origin_addresses daemon_address job_addresses headers proxy

    origin_addresses="$(getent ahostsv4 "${REGISTRY_ORIGIN_HOST}" | awk '{print $1}' | sort -u)" || {
        echo "error: DNS lookup failed for origin ${REGISTRY_ORIGIN_HOST}" >&2
        return 1
    }

    # The bind source is resolved by the remote daemon, so this reads DinD's
    # own hosts file, even when the Actions job has a different mount namespace.
    daemon_address="$(docker run --rm --network none \
        --mount type=bind,source=/etc/hosts,target=/daemon-hosts,readonly \
        "${CI_GC_LOCK_IMAGE}" awk -v host="${IMAGE_REGISTRY}" '
            { sub(/#.*/, ""); for (i=2; i<=NF; i++) if ($i == host) print $1 }
        ' /daemon-hosts)" || return
    job_addresses="$(getent ahostsv4 "${IMAGE_REGISTRY}" | awk '{print $1}' | sort -u)" || job_addresses=
    echo "Expected origin IPv4 (${REGISTRY_ORIGIN_HOST}): ${origin_addresses//$'\n'/, }"
    local observed="${daemon_address//$'\n'/, }"
    echo "Observed DinD hosts mapping (${IMAGE_REGISTRY}): ${observed:-missing}"
    job_addresses="${job_addresses//$'\n'/, }"
    echo "Observed job DNS (${IMAGE_REGISTRY}): ${job_addresses:-unresolved}"
    if [[ ! "${daemon_address}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        ! grep -Fxq -- "${daemon_address}" <<<"${origin_addresses}"; then
        echo "error: configure DinD extra_hosts for ${IMAGE_REGISTRY} with one current IPv4 address of ${REGISTRY_ORIGIN_HOST}" >&2
        return 1
    fi

    proxy="$(docker info --format '{{.HTTPSProxy}}')" || return
    if [[ -n "${proxy}" ]]; then
        echo "error: remove the HTTPS proxy from the dedicated DinD daemon for direct registry publication" >&2
        return 1
    fi

    headers="$(curl --silent --show-error --noproxy '*' --connect-timeout 10 --max-time 30 \
        --resolve "${IMAGE_REGISTRY}:443:${daemon_address}" --dump-header - \
        --output /dev/null --write-out '%{http_code}' "https://${IMAGE_REGISTRY}/v2/")" || return
    if [[ "${headers##*$'\n'}" != 401 ]] ||
        grep -Eiq '^(cf-ray|location):' <<<"${headers}" ||
        ! grep -Fiq "www-authenticate: Bearer realm=\"https://${IMAGE_REGISTRY}/v2/token\",service=\"container_registry\"" <<<"${headers}"; then
        echo "error: direct origin did not return the expected canonical Forgejo registry challenge" >&2
        return 1
    fi
    echo "Registry origin passed TLS and Bearer challenge checks for ${IMAGE_REGISTRY} at ${daemon_address}"
}

report_publish_failure() {
    local operation="$1"
    local reference="$2"
    local endpoint_status

    : "${IMAGE_REGISTRY:?IMAGE_REGISTRY is required for publication diagnostics}"
    echo "error: ${operation} failed for ${reference}" >&2
    echo "Publication failure diagnostics at $(date --utc +%Y-%m-%dT%H:%M:%SZ):" >&2
    if ! docker info --format \
        'Docker daemon reachable: ID={{.ID}} driver={{.Driver}} root={{.DockerRootDir}} containers={{.Containers}} images={{.Images}}' >&2; then
        echo "error: Docker daemon is not reachable from the job" >&2
    fi
    df -hT / >&2
    df -ih / >&2
    free -h >&2
    if [[ -r /sys/fs/cgroup/memory.events ]]; then
        echo "Job cgroup memory events:" >&2
        cat /sys/fs/cgroup/memory.events >&2
    fi
    if ! getent ahosts "${IMAGE_REGISTRY}" >&2; then
        echo "error: registry DNS lookup failed for ${IMAGE_REGISTRY}" >&2
    fi
    if endpoint_status="$(curl --silent --show-error --output /dev/null \
        --write-out '%{http_code}' --connect-timeout 10 --max-time 30 \
        "https://${IMAGE_REGISTRY}/v2/")"; then
        echo "Registry /v2/ unauthenticated HTTP status: ${endpoint_status}" >&2
    else
        echo "error: registry /v2/ connectivity check failed" >&2
    fi
}

classify_registry_failure() {
    local message="${1,,}"
    case "${message}" in
        *"413 payload"*|*"413 request"*|*"status code: 413"*|*"status: 413"*)
            echo 'upload size restriction (HTTP 413)' ;;
        *"401 unauthorized"*|*"status code: 401"*|*"status: 401"*|*"unauthorized:"*|*"authentication required"*)
            echo 'authentication failure (check the registry credentials)' ;;
        *"403 forbidden"*|*"status code: 403"*|*"status: 403"*|*"denied:"*|*"insufficient_scope"*)
            echo 'authorization failure (check package scope and namespace permissions)' ;;
        *"429 too many requests"*|*"status code: 429"*|*"status: 429"*|*"toomanyrequests:"*)
            echo 'rate limiting (HTTP 429)' ;;
        *"no space left on device"*|*"disk quota exceeded"*)
            echo 'local storage exhaustion' ;;
        *"x509:"*|*"certificate"*|*"tls:"*)
            echo 'TLS failure' ;;
        *"no such host"*|*"could not resolve host"*|*"temporary failure in name resolution"*|*"server misbehaving"*)
            echo 'DNS failure' ;;
        *"deadline exceeded"*|*"timeout"*|*"timed out"*|*"connection reset"*|*"connection refused"*|*"broken pipe"*|*" eof")
            echo 'connection interruption or timeout' ;;
        *)
            if [[ "${message}" =~ (^|[^[:alnum:]])5[0-9][0-9]([[:space:]]|$) ]]; then
                echo 'registry or reverse proxy error (HTTP 5xx)'
            else
                echo 'unclassified registry failure'
            fi ;;
    esac
}

registry_operation() {
    local retry="$1"
    shift
    local error_file status category
    error_file="$(mktemp)" || return

    while true; do
        if "$@" 2>"${error_file}"; then
            rm -f -- "${error_file}"
            return 0
        else
            status="$?"
        fi
        category="$(classify_registry_failure "$(<"${error_file}")")"
        # Registry errors can include credential-bearing URLs or response bodies.
        echo "error: ${1} ${2} returned status ${status}: ${category}" >&2
        case "${retry}:${category}" in
            true:"rate limiting (HTTP 429)"|true:"registry or reverse proxy error (HTTP 5xx)"|true:"connection interruption or timeout")
                echo 'warning: retrying transient registry failure once in 10 seconds' >&2
                sleep 10
                retry=false ;;
            *)
                rm -f -- "${error_file}"
                return "${status}" ;;
        esac
    done
}

push_reference() {
    local reference="$1"
    local status

    echo "Pushing ${reference} at $(date --utc +%Y-%m-%dT%H:%M:%SZ)"
    if registry_operation true docker push "${reference}"; then
        return 0
    else
        status="$?"
    fi
    report_publish_failure "docker push" "${reference}"
    return "${status}"
}

resolve_digest() {
    local reference="$1"
    local manifest_json status

    if manifest_json="$(registry_operation true docker buildx imagetools inspect \
        "${reference}" --format '{{json .Manifest}}')"; then
        python3 -c \
            'import json, sys; print(json.load(sys.stdin)["digest"])' \
            <<<"${manifest_json}"
        return
    else
        status="$?"
    fi
    echo "error: registry digest resolution returned status ${status}" >&2
    report_publish_failure "registry digest resolution" "${reference}"
    return "${status}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "error: source scripts/oci-publication.sh before calling its functions" >&2
    exit 2
fi
