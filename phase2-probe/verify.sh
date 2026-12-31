#!/usr/bin/env bash
set -euo pipefail
scripts="$PWD/phase2-probe"
evidence="$PWD/phase2-evidence"
mkdir -p "$evidence"
exec > >(tee "$evidence/measurements.txt") 2>&1
export RUNNER_TEMP
RUNNER_TEMP="$(mktemp -d "${RUNNER_TEMP:-/tmp}/phase2-storage.XXXXXXXX")"
trap 'rm -rf -- "$RUNNER_TEMP"' EXIT
mkdir -p "$RUNNER_TEMP/test" "$RUNNER_TEMP/neighbor"
printf retained > "$RUNNER_TEMP/neighbor/cache"
cd "$RUNNER_TEMP/test"
printf 'BEFORE '; df -PB1 "$RUNNER_TEMP" | tail -n1
export CI_FREEBSD_BINARY_PATH=bin/probe CI_FREEBSD_STAGE_ROOT="$RUNNER_TEMP/stage"
export CI_BUILD_COMMAND='mkdir -p bin; dd if=/dev/zero of=bin/probe bs=1M count=64 status=none; printf "DURING "; df -PB1 "$RUNNER_TEMP" | tail -n1; du -sB1 bin'
sh "$scripts/template-build.sh" freebsd-package
test -s dist/test-0.0.0-freebsd-amd64.pkg
tar -tf dist/test-0.0.0-freebsd-amd64.pkg > "$evidence/package-contents.txt"
grep -q '^./+MANIFEST$' "$evidence/package-contents.txt"
test -z "$(ls -A "$RUNNER_TEMP/stage")"
mkdir -p app/build/outputs/apk/release
cat > gradlew <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$(cat "$RELEASE_KEYSTORE_PATH")" == fixture-key ]]
[[ "$(stat -c %a "$RELEASE_KEYSTORE_PATH")" == 600 ]]
[[ -z "${KEYSTORE_BASE64:-}" ]]
case "${PROBE_OUTCOME:-success}" in
 failure) exit 37 ;;
 term) kill -TERM "$PPID" ;;
 *) printf fixture-apk > app/build/outputs/apk/release/probe.apk ;;
esac
EOF
chmod +x gradlew
export KEYSTORE_BASE64
KEYSTORE_BASE64="$(printf fixture-key | base64)"
for spec in success:0 failure:37 term:143; do
    outcome="${spec%:*}" expected="${spec#*:}" status=0
    PROBE_OUTCOME="$outcome" bash "$scripts/android-build.sh" || status="$?"
    [[ "$status" == "$expected" ]]
    [[ -z "$(find "$RUNNER_TEMP" -maxdepth 1 -name 'android-signing.*' -print -quit)" ]]
    printf 'ANDROID %s ended with %s and left no keystore\n' "$outcome" "$status"
done
test "$(cat app/build/outputs/apk/release/probe.apk)" = fixture-apk
test "$(cat "$RUNNER_TEMP/neighbor/cache")" = retained
printf 'WORKSPACE_BYTES_BEFORE_CLEANUP '; du -sB1 "$RUNNER_TEMP"
cp dist/test-0.0.0-freebsd-amd64.pkg "$evidence/probe.pkg"
cd "$evidence"
find . -maxdepth 1 -name 'probe.pkg' -exec sha256sum {} \; > checksum.txt
rm -rf -- "$RUNNER_TEMP"
printf 'AFTER '; df -PB1 "$evidence" | tail -n1
test -s "$evidence/probe.pkg"
trap - EXIT
