set -euo pipefail
signing_dir="$(mktemp -d "${RUNNER_TEMP:-${RUNNER_TMP:-/tmp}}/android-signing.XXXXXXXX")"
trap 'rm -rf -- "$signing_dir" || echo "warning: could not remove the temporary Android keystore" >&2' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export RELEASE_KEYSTORE_PATH="$signing_dir/release.keystore"
(umask 077; printf '%s' "$KEYSTORE_BASE64" | base64 --decode > "$RELEASE_KEYSTORE_PATH")
unset KEYSTORE_BASE64
chmod +x ./gradlew
./gradlew --no-daemon assembleRelease
