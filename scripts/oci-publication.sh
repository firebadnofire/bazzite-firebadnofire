#!/usr/bin/bash

set -Eeuo pipefail

registry_origin() {
    python3 "$(dirname -- "${BASH_SOURCE[0]}")/registry-origin.py" \
        "${IMAGE_REGISTRY}" "${REGISTRY_ORIGIN_HOST}" "$@"
}

verify_registry_transport() {
    local headers
    headers="$(registry_origin curl --silent --show-error --connect-timeout 10 --max-time 30 \
        --dump-header - --output /dev/null --write-out '%{http_code}' "https://${IMAGE_REGISTRY}/v2/")" || return
    if [[ "${headers##*$'\n'}" != 401 ]] ||
        grep -Eiq '^(cf-ray|location):' <<<"${headers}" ||
        ! grep -Fiq "www-authenticate: Bearer realm=\"https://${IMAGE_REGISTRY}/v2/token\",service=\"container_registry\"" <<<"${headers}"; then
        echo "error: direct origin did not return the expected canonical Forgejo registry challenge" >&2
        return 1
    fi
}

login_to_origin() {
    registry_operation false skopeo login --tls-verify=true --authfile "${DOCKER_CONFIG}/config.json" \
        --username "${REGISTRY_USERNAME}" --password-stdin "${IMAGE_REGISTRY}"
}

origin_copy() {
    registry_operation true skopeo copy --authfile "${DOCKER_CONFIG}/config.json" "$@"
}

sign_origin_image() {
    local cosign="$1" key="$2" reference="$3"
    registry_operation false "${cosign}" sign --yes \
        --new-bundle-format=false --use-signing-config=false \
        --key "${key}" "${reference}"
}

origin_digest() {
    registry_operation true skopeo inspect --raw --authfile "${DOCKER_CONFIG}/config.json" "docker://$1" |
        sha256sum | awk '{print "sha256:" $1}'
}

report_publish_failure() {
    local operation="$1"
    local reference="$2"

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
}

classify_registry_failure() {
    local message="${1,,}"
    if [[ "${message}" =~ (status([[:space:]]code|code)?|http)[[:space:]:]*5[0-9][0-9]([^0-9]|$) ||
        "${message}" =~ 5[0-9][0-9][[:space:]](internal|bad[[:space:]]gateway|service[[:space:]]unavailable|gateway[[:space:]]timeout) ]]; then
        echo 'registry or reverse proxy error (HTTP 5xx)'
        return
    fi
    case "${message}" in
        *"413 payload"*|*"413 request"*|*"status code: 413"*|*"status code 413"*|*"statuscode: 413"*|*"status: 413"*)
            echo 'upload size restriction (HTTP 413)' ;;
        *"401 unauthorized"*|*"status code: 401"*|*"status code 401"*|*"statuscode: 401"*|*"status: 401"*|*"unauthorized:"*|*"authentication required"*)
            echo 'authentication failure (check the registry credentials)' ;;
        *"redirect to a different host or port"*)
            echo 'origin transport rejected a cross-host redirect' ;;
        *"403 forbidden"*|*"status code: 403"*|*"status code 403"*|*"statuscode: 403"*|*"status: 403"*|*"denied:"*|*"insufficient_scope"*)
            echo 'authorization failure (check package scope and namespace permissions)' ;;
        *"429 too many requests"*|*"status code: 429"*|*"status code 429"*|*"statuscode: 429"*|*"status: 429"*|*"toomanyrequests:"*)
            echo 'rate limiting (HTTP 429)' ;;
        *"no space left on device"*|*"disk quota exceeded"*)
            echo 'local storage exhaustion' ;;
        *"x509:"*|*"certificate"*|*"tls:"*)
            echo 'TLS failure' ;;
        *"dns lookup failed"*|*"no such host"*|*"could not resolve host"*|*"temporary failure in name resolution"*|*"server misbehaving"*)
            echo 'DNS failure' ;;
        *"relay i/o error"*|*"origin connection interrupted"*|*"deadline exceeded"*|*"timeout"*|*"timed out"*|*"connection reset"*|*"connection refused"*|*"broken pipe"*|*" eof")
            echo 'connection interruption or timeout' ;;
        *)
            echo 'unclassified registry failure' ;;
    esac
}

run_registry_command() {
    case "$1" in
        skopeo) registry_origin "$@" ;;
        */cosign|cosign) registry_origin --signing "$@" ;;
        *) "$@" ;;
    esac
}

registry_operation() {
    local retry="$1"
    shift
    local error_file status category
    error_file="$(mktemp)" || return

    while true; do
        if run_registry_command "$@" 2>"${error_file}"; then
            python3 "$(dirname -- "${BASH_SOURCE[0]}")/registry-origin.py" --redact <"${error_file}" >&2
            rm -f -- "${error_file}"
            return 0
        else
            status="$?"
        fi
        category="$(classify_registry_failure "$(<"${error_file}")")"
        python3 "$(dirname -- "${BASH_SOURCE[0]}")/registry-origin.py" --redact <"${error_file}" >&2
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

push_reference() (
    local local_image="$1"
    local reference="$2"
    local archive status
    archive="$(mktemp -d)" || return
    trap 'rm -rf -- "${archive}" || echo "warning: could not remove the OCI export archive" >&2' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if registry_operation false docker save --output "${archive}/image.tar" "${local_image}"; then
        if origin_copy "docker-archive:${archive}/image.tar" "docker://${reference}"; then
            return 0
        else
            status="$?"
            report_publish_failure "origin upload" "${reference}"
        fi
    else
        status="$?"
        report_publish_failure "local Docker image export" "${local_image}"
    fi
    return "${status}"
)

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
