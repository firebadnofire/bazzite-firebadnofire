#!/usr/bin/env bash
set -Eeuo pipefail

minimum="${1:?usage: ci-storage-preflight.sh MINIMUM_BYTES}"
[[ "$minimum" =~ ^[1-9][0-9]*$ ]]
root="$(docker info --format '{{.DockerRootDir}}')"
if [[ "$root" != /* || "$root" == / || "$root" == *','* ]]; then
    echo "error: Docker did not report a usable data-root path" >&2
    exit 1
fi

# Docker resolves the source path on the daemon, even if DOCKER_HOST is remote.
# The helper's root also measures the snapshot filesystem when it is separate
# from DockerRootDir (for example with a separate containerd image store).
if ! blocks="$(docker run --rm --network none --read-only \
    --label io.firebadnofire.ci.project=bazzite-firebadnofire \
    --label io.firebadnofire.ci.role=ephemeral \
    --label "io.firebadnofire.ci.created=$(date +%s)" \
    --mount "type=bind,src=$root,dst=/daemon-data,readonly,bind-recursive=disabled" \
    "${CI_GC_LOCK_IMAGE:?Missing pinned storage probe image}" sh -eu -c '
        for path in /daemon-data /; do
            df -Pk "$path" >&2
            df -Pk "$path" | awk "NR == 2 { print \$4 }"
        done
    ')"; then
    echo "error: could not measure the Docker daemon data-root and image storage" >&2
    exit 1
fi

mapfile -t available <<< "$blocks"
if [[ "${#available[@]}" != 2 || ! "${available[0]}" =~ ^[0-9]+$ || ! "${available[1]}" =~ ^[0-9]+$ ]]; then
    echo "error: Docker storage probe did not return two valid free-space measurements" >&2
    exit 1
fi
data_bytes=$((10#${available[0]} * 1024))
image_bytes=$((10#${available[1]} * 1024))
printf 'Docker data root %s: %s bytes free; image snapshot filesystem: %s bytes free\n' \
    "$root" "$data_bytes" "$image_bytes"
if (( data_bytes < minimum || image_bytes < minimum )); then
    echo "error: both Docker filesystems require at least $minimum available bytes" >&2
    exit 1
fi
