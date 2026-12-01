#!/usr/bin/bash
# Requires a Docker daemon, Skopeo, and the existing Forgejo package credentials.
set -Eeuo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/oci-publication.sh"
export IMAGE_REGISTRY=pubcode.archuser.org REGISTRY_ORIGIN_HOST=mainsrv.archuser.org
: "${REGISTRY_TOKEN:?provide the Forgejo package write token in the environment}"
REGISTRY_USERNAME="${REGISTRY_USERNAME:-firebadnofire}"
payload_mib="${REGISTRY_SMOKE_MIB:-112}"
[[ "${payload_mib}" =~ ^[1-9][0-9]*$ ]]

verify_registry_transport
scratch="$(mktemp -d)"
suffix="$(tr -d '-' </proc/sys/kernel/random/uuid)"
reference="${IMAGE_REGISTRY}/universalblue/bazzite-firebadnofire-transport-test-standalone:run-${suffix}"
export DOCKER_CONFIG="${scratch}/docker"
mkdir -m 0700 "${DOCKER_CONFIG}"
cleanup() {
    docker image rm "${reference}" >/dev/null 2>&1 || :
    rm -rf -- "${scratch}"
}
trap cleanup EXIT

printf '%s' "${REGISTRY_TOKEN}" | login_to_origin
unset REGISTRY_TOKEN

dd if=/dev/urandom of="${scratch}/payload" bs=1M count="${payload_mib}" status=none
tar -C "${scratch}" -cf - payload | docker import - "${reference}"
push_reference "${reference}" "${reference}"
direct_digest="$(origin_digest "${reference}")"

printf '{"auths":{}}\n' > "${scratch}/anonymous.json"
registry_operation true env skopeo copy --preserve-digests --src-authfile "${scratch}/anonymous.json" \
    "docker://${reference}" "dir:${scratch}/retrieved"
public_digest="$(skopeo manifest-digest "${scratch}/retrieved/manifest.json")"
[[ "${public_digest}" == "${direct_digest}" ]]
python3 - "${scratch}/retrieved" "${payload_mib}" <<'PY'
import json
from pathlib import Path
import sys
directory = Path(sys.argv[1])
layer, = json.loads((directory / "manifest.json").read_text())["layers"]
size = (directory / layer["digest"].split(":")[1]).stat().st_size
if size != layer["size"] or size < int(sys.argv[2]) * 1024**2:
    sys.exit(f"Unexpected compressed layer size: {size}")
print(f"Verified retrieved layer of {size} bytes")
PY
echo "Verified isolated image ${reference}@${public_digest} via both routes"

if [[ -n "${REGISTRY_SMOKE_COSIGN:-}" ]]; then
    cosign="$(command -v "${REGISTRY_SMOKE_COSIGN}")"
    export COSIGN_PASSWORD
    COSIGN_PASSWORD="$(tr -d '-' </proc/sys/kernel/random/uuid)"
    "${cosign}" generate-key-pair --output-key-prefix "${scratch}/smoke"
    sign_origin_image "${cosign}" "${scratch}/smoke.key" "${reference}@${public_digest}"
    "${cosign}" verify --key "${scratch}/smoke.pub" "${reference}@${public_digest}"
fi
