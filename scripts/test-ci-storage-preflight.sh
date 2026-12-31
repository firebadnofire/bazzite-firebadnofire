#!/usr/bin/env bash
set -Eeuo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

cat > "$scratch/docker" <<'EOF'
#!/usr/bin/env bash
set -eu
case "$1" in
    info) printf '%s\n' /var/lib/docker ;;
    run)
        [[ " $* " == *" --mount type=bind,src=/var/lib/docker,dst=/daemon-data,readonly,bind-recursive=disabled "* ]]
        [[ " $* " == *" --rm --network none --read-only "* ]]
        printf '%s\n' "$FAKE_DATA_KIB" "$FAKE_IMAGE_KIB"
        ;;
    *) exit 4 ;;
esac
EOF
chmod +x "$scratch/docker"
export PATH="$scratch:$PATH" CI_GC_LOCK_IMAGE=probe-image
minimum=64424509440
FAKE_DATA_KIB=62914560 FAKE_IMAGE_KIB=62914560 bash "$root/ci-storage-preflight.sh" "$minimum"
for pair in '24117248 62914560' '62914560 24117248' '62914560 unknown'; do
    read -r data image <<< "$pair"
    if FAKE_DATA_KIB="$data" FAKE_IMAGE_KIB="$image" bash "$root/ci-storage-preflight.sh" "$minimum"; then
        echo "error: storage gate accepted $pair" >&2
        exit 1
    fi
done
echo "Docker storage gate accepted 60 GiB and rejected either low or unreadable filesystem"
