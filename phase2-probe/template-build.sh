#!/bin/sh
set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail

mode="${1:-}"

if [ -z "$mode" ]; then
  echo "Usage: $0 <default-linux|multi-system|freebsd-package|android-release>" >&2
  exit 1
fi

require_env() {
  name="$1"
  eval "value=\${$name:-}"
  if [ -z "$value" ]; then
    echo "Missing required environment variable: $name" >&2
    exit 1
  fi
}

run_command() {
  command_text="$1"
  if [ -z "$command_text" ]; then
    echo "Refusing to run an empty command." >&2
    exit 1
  fi
  sh -eu -c "$command_text"
}

derive_tag() {
  tag="${CI_RELEASE_TAG:-${FORGEJO_REF_NAME:-${GITHUB_REF_NAME:-}}}"
  if [ -z "$tag" ]; then
    tag="${FORGEJO_REF:-${GITHUB_REF:-}}"
    tag="${tag#refs/tags/}"
  fi
  if [ -z "$tag" ]; then
    echo "Missing release tag context." >&2
    exit 1
  fi
  printf '%s\n' "$tag"
}

# Only packaging scratch is owned here. Build outputs and caches can be used
# by subsequent steps and stay under the caller's control.
scratch=""
stage_root=""
package_root=""
cleanup() {
  for path in "${stage_root:-}" "${package_root:-}" "$scratch"; do
    if [ -n "$path" ]; then
      rm -rf -- "$path" || echo "warning: could not remove $path" >&2
    fi
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$mode" in
  default-linux)
    require_env CI_BUILD_COMMAND
    run_command "$CI_BUILD_COMMAND"
    if [ -n "${CI_TEST_COMMAND:-}" ]; then
      run_command "$CI_TEST_COMMAND"
    fi
    ;;
  multi-system)
    require_env CI_BUILD_COMMAND
    run_command "$CI_BUILD_COMMAND"
    if [ -n "${CI_TEST_COMMAND:-}" ]; then
      run_command "$CI_TEST_COMMAND"
    fi
    ;;
  freebsd-package)
    require_env CI_BUILD_COMMAND
    require_env CI_FREEBSD_BINARY_PATH

    run_command "$CI_BUILD_COMMAND"

    if [ ! -f "$CI_FREEBSD_BINARY_PATH" ]; then
      echo "Expected FreeBSD build output at ${CI_FREEBSD_BINARY_PATH}." >&2
      exit 1
    fi

    package_name="${CI_FREEBSD_PACKAGE_NAME:-$(basename "$(pwd)")}"
    package_version="${CI_FREEBSD_PACKAGE_VERSION:-0.0.0}"
    package_origin="${CI_FREEBSD_PACKAGE_ORIGIN:-misc/${package_name}}"
    package_comment="${CI_FREEBSD_PACKAGE_COMMENT:-${package_name} FreeBSD package}"
    package_desc="${CI_FREEBSD_PACKAGE_DESC:-Cross-compiled FreeBSD package for ${package_name}.}"
    package_www="${CI_FREEBSD_PACKAGE_WWW:-https://example.invalid/${package_name}}"
    package_maintainer="${CI_FREEBSD_PACKAGE_MAINTAINER:-maintainer@example.invalid}"
    package_arch="${CI_FREEBSD_PACKAGE_ARCH:-amd64}"
    stage_prefix="${CI_FREEBSD_STAGE_PREFIX:-/usr/local}"
    install_subdir="${CI_FREEBSD_INSTALL_SUBDIR:-bin}"
    install_name="${CI_FREEBSD_INSTALL_NAME:-${package_name}}"
    scratch="$(mktemp -d "${RUNNER_TEMP:-${RUNNER_TMP:-/tmp}}/freebsd-package.XXXXXXXX")"
    # A caller can place staging on a different filesystem. Treat configured
    # directories as parents and create private children inside them.
    stage_root="$scratch/stage"
    package_root="$scratch/package"
    if [ -n "${CI_FREEBSD_STAGE_ROOT:-}" ]; then
      mkdir -p "$CI_FREEBSD_STAGE_ROOT"
      stage_root="$(mktemp -d "$CI_FREEBSD_STAGE_ROOT/ci-stage.XXXXXXXX")"
    fi
    if [ -n "${CI_FREEBSD_PACKAGE_ROOT:-}" ]; then
      mkdir -p "$CI_FREEBSD_PACKAGE_ROOT"
      package_root="$(mktemp -d "$CI_FREEBSD_PACKAGE_ROOT/ci-package.XXXXXXXX")"
    fi
    package_path="${CI_FREEBSD_PACKAGE_PATH:-dist/${package_name}-${package_version}-freebsd-${package_arch}.pkg}"
    asset_list_file="${CI_ASSET_LIST_FILE:-dist/release-assets.txt}"

    install_path="${stage_prefix%/}/${install_subdir}/${install_name}"
    install_dir="$(dirname "$install_path")"

    mkdir -p "${stage_root}${install_dir}" "$package_root" dist
    cp "$CI_FREEBSD_BINARY_PATH" "${stage_root}${install_path}"
    chmod 0755 "${stage_root}${install_path}"

    file_sha256="$(sha256sum "${stage_root}${install_path}" | awk '{print $1}')"
    flatsize="$(wc -c < "${stage_root}${install_path}" | tr -d ' ')"

    cat > "${package_root}/+MANIFEST" <<EOF
name: ${package_name}
version: ${package_version}
origin: ${package_origin}
comment: ${package_comment}
maintainer: ${package_maintainer}
www: ${package_www}
arch: ${package_arch}
prefix: ${stage_prefix}
flatsize: ${flatsize}
desc: <<EOD
${package_desc}
EOD
files: {
  "${install_path}": "${file_sha256}"
}
dirs: {
  "${install_dir}": "y"
}
EOF

    cp -R "${stage_root}/." "$package_root/"
    package_output="$(pwd)/$package_path"
    (
      cd "$package_root"
      tar -cJf "$package_output" .
    )

    : > "$asset_list_file"
    printf '%s/%s\n' "$(pwd)" "$package_path" >> "$asset_list_file"
    ;;
  android-release)
    require_env GH_KEY
    require_env KEYSTORE_BASE64
    require_env KEYSTORE_PASSWORD
    require_env KEY_ALIAS
    require_env KEY_PASSWORD

    for tool_name in base64 cp mkdir chmod; do
      if ! command -v "$tool_name" >/dev/null 2>&1; then
        echo "Missing required tool: $tool_name" >&2
        exit 1
      fi
    done

    tag="$(derive_tag)"
    scratch="$(mktemp -d "${RUNNER_TEMP:-${RUNNER_TMP:-/tmp}}/android-signing.XXXXXXXX")"
    keystore_path="$scratch/release.keystore"
    gradlew_path="${CI_ANDROID_GRADLEW:-./gradlew}"
    build_command="${CI_ANDROID_BUILD_COMMAND:-$gradlew_path --no-daemon assembleRelease}"
    apk_glob="${CI_ANDROID_APK_GLOB:-app/build/outputs/apk/release/*.apk}"
    asset_prefix="${CI_ANDROID_ASSET_PREFIX:-launchpad}"
    asset_list_file="${CI_ASSET_LIST_FILE:-dist/release-assets.txt}"

    (umask 077; printf '%s' "$KEYSTORE_BASE64" | base64 --decode > "$keystore_path")
    unset KEYSTORE_BASE64

    export RELEASE_KEYSTORE_PATH="$keystore_path"
    if [ -f "$gradlew_path" ]; then
      chmod +x "$gradlew_path"
    fi

    run_command "$build_command"

    apk_count=0
    apk_path=""
    for candidate_apk in $apk_glob; do
      if [ ! -f "$candidate_apk" ]; then
        continue
      fi
      apk_count=$((apk_count + 1))
      apk_path="$candidate_apk"
    done

    if [ "$apk_count" -ne 1 ]; then
      echo "Expected exactly one release APK, found $apk_count." >&2
      exit 1
    fi

    mkdir -p dist
    deterministic_asset="dist/${asset_prefix}-${tag}.apk"
    cp "$apk_path" "$deterministic_asset"

    : > "$asset_list_file"
    printf '%s/%s\n' "$(pwd)" "$deterministic_asset" >> "$asset_list_file"
    ;;
  *)
    echo "Unsupported build mode: $mode" >&2
    exit 1
    ;;
esac
