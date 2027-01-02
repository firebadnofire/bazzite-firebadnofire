#!/usr/bin/bash
set -Eeuo pipefail

# osbuild's metadata verifier resolves file:// keys in the builder root, not
# the source image root. Use Terra's HTTPS endpoint without changing trust:
# require its contents to match the key shipped in the pinned source image.
releasever="$(rpm --eval '%{fedora}')"
readonly releasever
readonly override=/etc/dnf/repos.override.d/90-bazzite-firebadnofire-terra-mesa.repo

# Fedora 45 moved distribution-owned repository definitions out of /etc.
# Require exactly one supported upstream location so a future layout change
# fails closed instead of leaving an ineffective override behind.
repo_candidates=(
    /etc/yum.repos.d/terra-mesa.repo
    /usr/share/dnf5/repos.d/terra-mesa.repo
)
repos=()
for candidate in "${repo_candidates[@]}"; do
    [[ -s "${candidate}" ]] && repos+=("${candidate}")
done
if (( ${#repos[@]} != 1 )); then
    printf 'error: expected one Terra Mesa repository definition, found %d\n' \
        "${#repos[@]}" >&2
    exit 1
fi
repo="${repos[0]}"
readonly repo
test "$(grep -c '^gpgcheck=1$' "${repo}")" = 2
test "$(grep -Ec '^repo_gpgcheck=[01]$' "${repo}")" = 2
test -s "${override}"
temporary_key="$(mktemp)"
trap 'rm -f "${temporary_key}"' EXIT

download_key() {
    local url="$1" attempt status result
    for attempt in 1 2 3 4; do
        result=0
        status="$(curl --disable --fail --silent --show-error --location \
            --proto '=https' --proto-redir '=https' --max-redirs 5 \
            --connect-timeout 10 --max-time 30 --write-out '%{http_code}' \
            --output "${temporary_key}" "${url}")" || result=$?
        if (( result == 0 )); then
            return 0
        fi
        printf 'Terra key GET %s failed (attempt %d/4, HTTP %s, curl exit %d)\n' \
            "${url}" "${attempt}" "${status:-000}" "${result}" >&2
        case "${result}:${status}" in
            22:408|22:429|22:5[0-9][0-9]|5:*|6:*|7:*|18:*|28:*|52:*|55:*|56:*) ;;
            *) return "${result}" ;;
        esac
        if (( attempt == 4 )); then
            return "${result}"
        fi
        sleep "$((2 ** (attempt - 1)))"
    done
}

for suffix in mesa mesa-source; do
    key="/etc/pki/rpm-gpg/RPM-GPG-KEY-terra${releasever}-${suffix}"
    url="https://repos.fyralabs.com/terra${releasever}-${suffix}/key.asc"
    # Pin the whole certificate, including subkeys, independently of the moving base.
    case "${releasever}:${suffix}" in
        45:mesa) expected_sha256=ed3cca237d4c284f9d510bea053a26467efbc7c461463e7eb6b10e8b7a6e48a7 ;;
        45:mesa-source) expected_sha256=0c080bb454d6a4423993e1c68ab13bca2690fb0d76c5c61d95c870c5cc8e309d ;;
        *)
            printf 'error: no approved Terra key for Fedora %s (%s); review Terra key rotation\n' \
                "${releasever}" "${suffix}" >&2
            exit 1
            ;;
    esac
    test -s "${key}" || { echo "error: missing packaged Terra key: ${key}" >&2; exit 1; }
    if ! sha256sum --check --strict --status <<< "${expected_sha256}  ${key}"; then
        printf 'error: packaged Terra key %s differs from approved SHA-256 %s; review Terra key rotation\n' \
            "${key}" "${expected_sha256}" >&2
        exit 1
    fi
    download_key "${url}"
    cmp "${key}" "${temporary_key}" || {
        echo "error: ${url} differs from packaged ${key}; review Terra key rotation" >&2
        exit 1
    }
    # Literal $releasever remains in the override so DNF expands it as usual.
    new="gpgkey=https://repos.fyralabs.com/terra\$releasever-${suffix}/key.asc"
    test "$(grep -Fxc "${new}" "${override}")" = 1 || {
        echo "error: unexpected Terra key override in ${override}" >&2; exit 1;
    }
    # Capture before matching: with pipefail, grep -q may close a larger DNF5
    # dump early and turn dnf5's harmless SIGPIPE into a false validation error.
    effective_config="$(dnf5 --dump-repo-config="terra-${suffix}")"
    grep -Fxq \
        "gpgkey = https://repos.fyralabs.com/terra${releasever}-${suffix}/key.asc" \
        <<< "${effective_config}" || {
        echo "error: DNF5 did not apply the Terra key override for terra-${suffix}" >&2
        grep -E '^(enabled|gpgcheck|gpgkey|repo_gpgcheck|sslverify) = ' \
            <<< "${effective_config}" >&2
        exit 1
    }
done
