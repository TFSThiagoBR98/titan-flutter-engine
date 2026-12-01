#!/usr/bin/env bash
set -euo pipefail

if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  if [[ -z "${TITAN_JOBS+x}" ]]; then
    TITAN_JOBS=$(nproc)
  fi
  export TITAN_CPU_SCOPE=0
fi

source "$(dirname "$0")/lib/paths.sh"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

repository_root=$(cd "$(dirname "$0")/.." && pwd -P)
scripts_root="$repository_root/scripts"

run_deps() {
  local -a root_prefix=()
  if [[ "$(id -u)" -ne 0 ]]; then
    [[ "${GITHUB_ACTIONS:-}" == true ]] || die "ci.sh deps must run as root in a container"
    command -v sudo >/dev/null 2>&1 || die "ci.sh deps requires sudo on a GitHub Actions runner"
    root_prefix=(sudo -n)
  fi
  "${root_prefix[@]}" apt-get update
  "${root_prefix[@]}" apt-get install -y --no-install-recommends \
    git python3 curl ca-certificates xz-utils unzip zip binutils ccache file rsync bc cpio patch perl wget make \
    gcc g++ bzip2 qemu-user-static pkg-config libglib2.0-dev
}

run_free_disk() {
  [[ "${GITHUB_ACTIONS:-}" == true ]] || die "ci.sh free-disk requires GITHUB_ACTIONS=true"

  df -h / /mnt
  local -a root_prefix=()
  if [[ "$(id -u)" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "ci.sh free-disk requires sudo on a GitHub Actions runner"
    root_prefix=(sudo -n)
  fi
  for path in \
    /usr/share/dotnet \
    /usr/local/lib/android \
    /opt/ghc \
    /usr/local/.ghcup \
    /opt/hostedtoolcache/CodeQL \
    /usr/share/swift; do
    "${root_prefix[@]}" rm -rf "$path"
  done
  if command -v docker >/dev/null 2>&1; then
    docker image prune -af
  fi
  df -h / /mnt
}

run_sysroots() {
  local config
  for config in \
    titan_x64_musl_defconfig \
    titan_arm64_glibc_defconfig \
    titan_arm64_musl_defconfig \
    titan_armv7a_hf_glibc_defconfig \
    titan_armv7a_hf_musl_defconfig \
    titan_armv7a_softfp_glibc_defconfig \
    titan_armv7a_softfp_musl_defconfig \
    titan_riscv64_glibc_defconfig \
    titan_riscv64_musl_defconfig; do
    "$scripts_root/make-buildroot-sysroot.sh" --config "$config" --publish
  done
}

run_sysroot() {
  (($# == 1)) || die "sysroot requires a defconfig"
  "$scripts_root/make-buildroot-sysroot.sh" --config "$1" --publish
}

# Prints "<variant>: <done>/<total> (<pct>%), <min> min, ~<min> min left" from
# the last Ninja status line in a variant log. The remaining time assumes the
# rate so far holds; links at the end make it a rough lower bound.
build_progress_line() {
  local variant=$1 log=$2 ninja_seconds=$3
  local status done total
  status=$(tail -c 65536 "$log" 2>/dev/null | tr '\r' '\n' | grep -oE '^\[[0-9]+/[0-9]+\]' | tail -n 1) || true
  if [[ -z "$status" ]]; then
    printf '%s: preparing (checkout, gclient, GN)\n' "$variant"
    return
  fi
  status=${status#[}
  status=${status%]}
  done=${status%/*}
  total=${status#*/}
  if ((done == 0 || ninja_seconds == 0)); then
    printf '%s: %s/%s\n' "$variant" "$done" "$total"
    return
  fi
  printf '%s: %s/%s (%s%%), %s min compiling, ~%s min left\n' "$variant" "$done" "$total" \
    "$((100 * done / total))" "$((ninja_seconds / 60))" \
    "$((ninja_seconds * (total - done) / done / 60))"
}

# Heartbeat for the job output: the build itself only writes to the variant
# logs, so print each variant's progress every TITAN_PROGRESS_SECONDS.
report_build_progress() {
  local interval=${TITAN_PROGRESS_SECONDS:-60} variant log
  local -A ninja_started=()
  while sleep "$interval"; do
    for variant in "$@"; do
      log="$TITAN_WORK_DIR/matrix/$variant.log"
      if [[ -z "${ninja_started[$variant]:-}" ]] && grep -qE '^\[[0-9]+/[0-9]+\]' "$log" 2>/dev/null; then
        ninja_started[$variant]=$SECONDS
      fi
      build_progress_line "$variant" "$log" "$((SECONDS - ${ninja_started[$variant]:-$SECONDS}))"
    done
  done
}

run_build() {
  local variants_text=${TITAN_VARIANTS:-x64-debug x64-musl-debug arm64-debug arm64-musl-debug arm-hard-debug arm-hard-musl-debug arm-softfp-debug arm-softfp-musl-debug riscv64-glibc-debug riscv64-musl-debug}
  local parallel=${TITAN_PARALLEL:-3}
  read -r -a variants <<<"$variants_text"
  local variant status=0
  report_build_progress "${variants[@]}" &
  local reporter=$!
  "$scripts_root/build-matrix.sh" --parallel "$parallel" --zip "${variants[@]}" || status=$?
  kill "$reporter" 2>/dev/null || true
  wait "$reporter" 2>/dev/null || true
  if ((status != 0)); then
    # The per-variant logs live on the runner's disk; show the end of each one so
    # the failure is visible in the job output.
    for variant in "${variants[@]}"; do
      printf '::group::%s (last 200 lines)\n' "$variant"
      tail -n 200 "$TITAN_WORK_DIR/matrix/$variant.log" 2>/dev/null || true
      printf '::endgroup::\n'
    done
  fi
  return "$status"
}

run_probe() {
  local assets="$TITAN_WORK_DIR/probe-app/flutter_assets"
  local variants_text=${TITAN_VARIANTS:-x64-debug x64-musl-debug arm64-debug arm64-musl-debug arm-hard-debug arm-hard-musl-debug arm-softfp-debug arm-softfp-musl-debug riscv64-glibc-debug riscv64-musl-debug}
  local expected_hash_file="$repository_root/tests/qemu/expected-frame-hash"
  [[ -f "$expected_hash_file" ]] || die "expected probe hash is missing: $expected_hash_file"
  local expected_hash
  read -r expected_hash < "$expected_hash_file"
  [[ -n "$expected_hash" ]] || die "expected probe hash is empty: $expected_hash_file"
  local output hash
  local -a variants

  "$scripts_root/build-probe-app.sh"
  read -r -a variants <<<"$variants_text"
  for variant in "${variants[@]}"; do
    output=$("$scripts_root/qemu-probe.sh" --target "$variant" --assets "$assets")
    printf '%s\n' "$output"
    hash=$(sed -n 's/.*hash=\([0-9a-f][0-9a-f]*\).*/\1/p' <<<"$output" | tail -n 1)
    [[ -n "$hash" ]] || die "probe did not report a frame hash: $variant"
    if [[ "$hash" != "$expected_hash" ]]; then
      die "probe hash mismatch for $variant: expected $expected_hash, got $hash"
    fi
  done
  printf 'probe hash: %s\n' "$expected_hash"
}

archive_name_for_variant() {
  (($# == 2)) || return 2
  local flutter_commit=$1 variant=$2
  local suffix
  case "$variant" in
    x64-debug) suffix= ;;
    x64-musl-debug) suffix=-debug-x64-musl ;;
    arm64-debug) suffix=-debug-arm64 ;;
    arm64-musl-debug) suffix=-debug-arm64-musl ;;
    arm-hard-debug) suffix=-debug-arm-hard ;;
    arm-hard-musl-debug) suffix=-debug-arm-hard-musl ;;
    arm-softfp-debug) suffix=-debug-arm-softfp ;;
    arm-softfp-musl-debug) suffix=-debug-arm-softfp-musl ;;
    riscv64-glibc-debug) suffix=-debug-riscv64 ;;
    riscv64-musl-debug) suffix=-debug-riscv64-musl ;;
    x64-profile) suffix=-profile-x64 ;;
    x64-release) suffix=-release-x64 ;;
    arm64-release) suffix=-release-arm64 ;;
    *) return 1 ;;
  esac
  printf 'flutter-engine-%s%s.zip\n' "$flutter_commit" "$suffix"
}

run_package() {
  local dist="$TITAN_BUNDLE_DIR/dist"
  local flutter_commit
  flutter_commit=$(sed -n 's/^flutter_commit=//p' "$repository_root/flutter.lock")
  [[ -n "$flutter_commit" ]] || die "flutter.lock is missing flutter_commit"
  local variants_text=${TITAN_VARIANTS:-x64-debug x64-musl-debug arm64-debug arm64-musl-debug arm-hard-debug arm-hard-musl-debug arm-softfp-debug arm-softfp-musl-debug riscv64-glibc-debug riscv64-musl-debug}
  local variant archive
  local -a variants archives archive_names
  mkdir -p "$dist"
  read -r -a variants <<<"$variants_text"
  for variant in "${variants[@]}"; do
    archive=$(archive_name_for_variant "$flutter_commit" "$variant") || \
      die "cannot package unknown variant: $variant"
    [[ -f "$dist/$archive" ]] || die "missing engine bundle for $variant: $dist/$archive"
    archives+=("$dist/$archive")
  done
  ((${#archives[@]} > 0)) || die "no engine bundles found in $dist"
  archive_names=("${archives[@]##*/}")
  (cd "$dist" && sha256sum "${archive_names[@]}" > SHA256SUMS)
  printf 'packages: %s\n' "$dist"
}

run_release() {
  [[ "${GITHUB_REF:-}" == refs/tags/v* ]] || {
    printf 'release skipped: not a v* tag\n'
    return 0
  }
  [[ -n "${GITHUB_REPOSITORY:-}" ]] || die "GITHUB_REPOSITORY is required for a tag release"

  local tag=${GITHUB_REF_NAME:-${GITHUB_REF#refs/tags/}}
  local dist="$TITAN_BUNDLE_DIR/dist"
  local -a assets
  mapfile -t assets < <(find "$dist" -maxdepth 1 -type f \( -name '*.zip' -o -name SHA256SUMS \) -print | LC_ALL=C sort)
  ((${#assets[@]} > 0)) || die "no release assets found in $dist"
  gh release create "$tag" --repo "$GITHUB_REPOSITORY" \
    --title "$tag" --notes "Titan Flutter Engine $tag" "${assets[@]}"
  printf 'release published: %s\n' "$tag"
}

run_all() {
  run_deps
  run_sysroots
  run_build
  run_probe
  run_package
  if [[ "${GITHUB_REF:-}" == refs/tags/v* ]]; then
    run_release
  fi
}

stage=${1:-}
case "$stage" in
  deps)
    (($# == 1)) || die "deps does not accept additional arguments"
    run_deps
    ;;
  sysroots)
    (($# == 1)) || die "sysroots does not accept additional arguments"
    run_sysroots
    ;;
  build)
    (($# == 1)) || die "build does not accept additional arguments"
    run_build
    ;;
  probe)
    (($# == 1)) || die "probe does not accept additional arguments"
    run_probe
    ;;
  package)
    (($# == 1)) || die "package does not accept additional arguments"
    run_package
    ;;
  release)
    (($# == 1)) || die "release does not accept additional arguments"
    run_release
    ;;
  all)
    (($# == 1)) || die "all does not accept additional arguments"
    run_all
    ;;
  free-disk)
    (($# == 1)) || die "free-disk does not accept additional arguments"
    run_free_disk
    ;;
  sysroot)
    (($# == 2)) || die "sysroot requires exactly one defconfig"
    run_sysroot "$2"
    ;;
  *)
    die "usage: scripts/ci.sh deps|free-disk|sysroot|sysroots|build|probe|package|release|all"
    ;;
esac
