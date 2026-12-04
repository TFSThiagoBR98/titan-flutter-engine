#!/usr/bin/env bash
# Builds the Flutter Engine from the pinned Flutter checkout, applies this
# repository's patches, and publishes a complete embedder bundle.
set -euo pipefail

source "$(dirname "$0")/lib/paths.sh"
source "$(dirname "$0")/lib/cpu-budget.sh"
source "$(dirname "$0")/lib/sysroot.sh"

usage() {
  cat <<'EOF'
Usage: scripts/build-engine.sh [options]

Build the Flutter Engine from the revision in flutter.lock.

Options:
  --mode debug|profile|release       Runtime mode (default: debug)
  --cpu x64|arm64|arm|riscv32|riscv64 Linux target CPU (default: x64)
  --arm-float-abi hard|softfp|soft  ARM float ABI (only with --cpu arm)
  --libc glibc|musl                 Target libc (default: glibc)
  --runtime dart|none               Build the Dart runtime (default: dart)
  --extra-series <dir>              Apply an additional patch series (repeatable)
  --target-sysroot <dir>             Target sysroot for cross-compilation
  --gn-only                          Configure GN without running Ninja
  --unittests                        Enable engine unit tests and benchmarks
  --jobs N                           Ninja parallel jobs (default: TITAN_JOBS, half the cores)
  --load N                           Ninja load limit (default: host CPU count)
  --out <dir>                        Bundle output directory
  --out-name <name>                  Engine output directory name
  --gtk-shell                        Build the GTK shell
  --enable-fontconfig                Enable fontconfig in GN
  --ninja-target <target>             Build only the selected Ninja target (repeatable)
  --print-out-name                    Print the Engine output directory name and exit
  --zip                              Also publish the bundle under dist/
  --work-dir <dir>                   Flutter/depot_tools workspace
  -h, --help                         Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

# The ELF header float-ABI flag is what the glibc loader checks. The
# .ARM.attributes section is not reliable: lld keeps the first input's, which
# comes from the sysroot's crti.o.
verify_bundle() {
  local engine_path=$1
  local target_cpu=$2
  local target_libc=$3
  local expected_arm_abi=$4
  local verify_core=$5
  local bundle_directory core_library core_archive toolchain_bin
  local clang llvm_ar llvm_nm
  local temporary_directory archive_member
  local header elf_class machine header_flags expected_class expected_machine
  local max_glibc_symbol
  local -a needed_libraries archive_members

  command -v readelf >/dev/null || die "readelf is required for bundle verification"
  command -v objdump >/dev/null || die "objdump is required for bundle verification"
  verify_elf_header() {
    local artifact=$1
    local artifact_header artifact_class artifact_machine artifact_flags

    artifact_header=$(LC_ALL=C readelf -h "$artifact")
    artifact_class=$(sed -n 's/^ *Class: *//p' <<<"$artifact_header")
    artifact_machine=$(sed -n 's/^ *Machine: *//p' <<<"$artifact_header")
    artifact_flags=$(sed -n 's/^ *Flags: *//p' <<<"$artifact_header")
    [[ "$artifact_class" == "$expected_class" ]] || \
      die "ELF class verification failed for $artifact: expected $expected_class, got $artifact_class"
    [[ "$artifact_machine" == "$expected_machine" ]] || \
      die "ELF machine verification failed for $artifact: expected $expected_machine, got $artifact_machine"
    if [[ "$target_cpu" == arm ]]; then
      if [[ "$expected_arm_abi" == hard ]]; then
        grep -Fq 'hard-float ABI' <<<"$artifact_flags" || \
          die "ARM hard-float ABI verification failed for $artifact"
      else
        grep -Fq 'soft-float ABI' <<<"$artifact_flags" || \
          die "ARM soft-float ABI verification failed for $artifact"
      fi
    fi
    printf 'ELF: artifact=%s cpu=%s class=%s machine=%s\n' \
      "$artifact" "$target_cpu" "$artifact_class" "$artifact_machine"
  }

  bundle_directory=$(dirname "$engine_path")
  core_library="$bundle_directory/libflutter_engine_core.so"
  core_archive="$bundle_directory/libflutter_engine_core.a"
  toolchain_bin="$engine_src/flutter/buildtools/linux-x64/clang/bin"
  clang=${TITAN_CLANG:-$toolchain_bin/clang}
  llvm_ar=${TITAN_LLVM_AR:-$toolchain_bin/llvm-ar}
  llvm_nm=${TITAN_LLVM_NM:-$toolchain_bin/llvm-nm}

  header=$(LC_ALL=C readelf -h "$engine_path")
  elf_class=$(sed -n 's/^ *Class: *//p' <<<"$header")
  machine=$(sed -n 's/^ *Machine: *//p' <<<"$header")
  header_flags=$(sed -n 's/^ *Flags: *//p' <<<"$header")

  case "$target_cpu" in
    x64) expected_class=ELF64; expected_machine='Advanced Micro Devices X86-64' ;;
    arm64) expected_class=ELF64; expected_machine=AArch64 ;;
    arm) expected_class=ELF32; expected_machine=ARM ;;
    riscv32) expected_class=ELF32; expected_machine='RISC-V' ;;
    riscv64) expected_class=ELF64; expected_machine='RISC-V' ;;
    *) die "cannot verify unsupported CPU: $target_cpu" ;;
  esac
  [[ "$elf_class" == "$expected_class" ]] || \
    die "ELF class verification failed for $engine_path: expected $expected_class, got $elf_class"
  [[ "$machine" == "$expected_machine" ]] || \
    die "ELF machine verification failed for $engine_path: expected $expected_machine, got $machine"
  printf 'ELF: cpu=%s class=%s machine=%s\n' "$target_cpu" "$elf_class" "$machine"

  if [[ "$target_cpu" == arm ]]; then
    printf 'ELF flags: %s\n' "$header_flags"
    if [[ "$expected_arm_abi" == hard ]]; then
      grep -Fq 'hard-float ABI' <<<"$header_flags" || \
        die "ARM hard-float ABI verification failed for $engine_path"
    else
      grep -Fq 'soft-float ABI' <<<"$header_flags" || \
        die "ARM soft-float ABI verification failed for $engine_path"
    fi
  fi

  if [[ "$target_libc" == musl ]]; then
    if LC_ALL=C objdump -T "$engine_path" | grep -q 'GLIBC_'; then
      die "musl verification failed: the engine references glibc symbol versions"
    fi
    mapfile -t needed_libraries < <(
      LC_ALL=C readelf -d "$engine_path" |
        sed -n 's/.*Shared library: \[\([^]]*\)\].*/\1/p'
    )
    # riscv32 also needs libatomic (no 64-bit atomic instructions on RV32).
    local expected_needed="libc.so"
    [[ "$target_cpu" == riscv32 ]] && expected_needed="libatomic.so.1 libc.so"
    [[ "$(printf '%s\n' "${needed_libraries[@]}" | sort | xargs)" == "$expected_needed" ]] || \
      die "musl NEEDED verification failed: ${needed_libraries[*]:-none}"
    printf 'musl NEEDED: %s\n' "${needed_libraries[*]}"
  else
    max_glibc_symbol=$(
      LC_ALL=C objdump -T "$engine_path" |
        sed -n 's/.*\(GLIBC_[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' |
        sort -V |
        tail -n 1
    )
    printf 'glibc max symbol: %s\n' "${max_glibc_symbol:-none}"
  fi

  if ((verify_core)); then
    [[ -f "$core_library" ]] || die "core library is missing from bundle: $core_library"
    [[ -f "$core_archive" ]] || die "static core library is missing from bundle: $core_archive"
    [[ -x "$clang" ]] || die "toolchain clang is missing: $clang"
    [[ -x "$llvm_ar" ]] || die "toolchain llvm-ar is missing: $llvm_ar"
    [[ -x "$llvm_nm" ]] || die "toolchain llvm-nm is missing: $llvm_nm"
    verify_elf_header "$core_library"

    temporary_directory=$(mktemp -d)
    mapfile -t archive_members < <("$llvm_ar" t "$core_archive")
    ((${#archive_members[@]} == 1)) || \
      die "static core archive must contain one object: $core_archive"
    archive_member=${archive_members[0]}
    (
      cd "$temporary_directory"
      "$llvm_ar" x "$core_archive" "$archive_member"
    ) || die "could not extract static core archive: $core_archive"
    verify_elf_header "$temporary_directory/$archive_member"

    local static_symbols="$temporary_directory/static-symbols.txt"
    local dynamic_symbols="$temporary_directory/dynamic-symbols.txt"
    if ! "$llvm_nm" --extern-only --defined-only "$core_archive" |
      awk '$NF !~ /:$/ && $NF != "" { print $NF }' | sort -u >"$static_symbols"; then
      die "llvm-nm failed for $core_archive"
    fi
    if ! "$llvm_nm" -D --defined-only "$core_library" |
      awk '$NF ~ /^FlutterCore/ { print $NF }' | sort -u >"$dynamic_symbols"; then
      die "llvm-nm failed for $core_library"
    fi
    if ! diff -u "$dynamic_symbols" "$static_symbols"; then
      die "static core symbols differ from the dynamic core exports"
    fi

    local header_smoke="$temporary_directory/core_header_smoke.c"
    cat >"$header_smoke" <<'EOF'
#include "flutter_core_host.h"

int main(void) {
  return 0;
}
EOF
    "$clang" -fsyntax-only -I"$bundle_directory/include" "$header_smoke" || \
      die "core public headers do not compile from the bundle"
    rm -rf "$temporary_directory"
  fi
}

mode=debug
cpu=x64
arm_float_abi=
libc=glibc
runtime=dart
target_sysroot=
out_dir_arg=
zip_output=0
work_dir_arg=
gn_only=0
enable_unittests=0
jobs_arg=
load_arg=
gtk_shell=0
enable_fontconfig=0
ninja_targets=()
out_name_arg=
print_out_name=0
extra_series_dirs=()
while (($# > 0)); do
  case "$1" in
    --mode)
      (($# >= 2)) || die "--mode requires a value"
      mode=$2
      shift 2
      ;;
    --mode=*)
      mode=${1#*=}
      shift
      ;;
    --cpu)
      (($# >= 2)) || die "--cpu requires a value"
      cpu=$2
      shift 2
      ;;
    --cpu=*)
      cpu=${1#*=}
      shift
      ;;
    --arm-float-abi)
      (($# >= 2)) || die "--arm-float-abi requires a value"
      arm_float_abi=$2
      shift 2
      ;;
    --arm-float-abi=*)
      arm_float_abi=${1#*=}
      shift
      ;;
    --libc)
      (($# >= 2)) || die "--libc requires a value"
      libc=$2
      shift 2
      ;;
    --libc=*)
      libc=${1#*=}
      shift
      ;;
    --runtime)
      (($# >= 2)) || die "--runtime requires a value"
      runtime=$2
      shift 2
      ;;
    --runtime=*)
      runtime=${1#*=}
      shift
      ;;
    --extra-series)
      (($# >= 2)) || die "--extra-series requires a value"
      [[ -d "$2" ]] || die "extra series directory does not exist: $2"
      extra_series_dirs+=("$(cd "$2" && pwd -P)")
      shift 2
      ;;
    --extra-series=*)
      extra_series_directory=${1#*=}
      [[ -n "$extra_series_directory" ]] || die "--extra-series requires a value"
      [[ -d "$extra_series_directory" ]] || \
        die "extra series directory does not exist: $extra_series_directory"
      extra_series_dirs+=("$(cd "$extra_series_directory" && pwd -P)")
      shift
      ;;
    --target-sysroot)
      (($# >= 2)) || die "--target-sysroot requires a value"
      target_sysroot=$2
      shift 2
      ;;
    --target-sysroot=*)
      target_sysroot=${1#*=}
      shift
      ;;
    --gn-only)
      gn_only=1
      shift
      ;;
    --unittests)
      enable_unittests=1
      shift
      ;;
    --jobs)
      (($# >= 2)) || die "--jobs requires a value"
      jobs_arg=$2
      shift 2
      ;;
    --jobs=*)
      jobs_arg=${1#*=}
      shift
      ;;
    --load)
      (($# >= 2)) || die "--load requires a value"
      load_arg=$2
      shift 2
      ;;
    --load=*)
      load_arg=${1#*=}
      shift
      ;;
    --gtk-shell)
      gtk_shell=1
      shift
      ;;
    --enable-fontconfig)
      enable_fontconfig=1
      shift
      ;;
    --ninja-target)
      (($# >= 2)) || die "--ninja-target requires a value"
      ninja_targets+=("$2")
      shift 2
      ;;
    --out-name)
      (($# >= 2)) || die "--out-name requires a value"
      out_name_arg=$2
      shift 2
      ;;
    --print-out-name)
      print_out_name=1
      shift
      ;;
    --out)
      (($# >= 2)) || die "--out requires a value"
      out_dir_arg=$2
      shift 2
      ;;
    --out=*)
      out_dir_arg=${1#*=}
      shift
      ;;
    --zip)
      zip_output=1
      shift
      ;;
    --work-dir)
      (($# >= 2)) || die "--work-dir requires a value"
      work_dir_arg=$2
      shift 2
      ;;
    --work-dir=*)
      work_dir_arg=${1#*=}
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1"
      ;;
  esac
done

case "$mode" in
  debug|profile|release) ;;
  *) die "invalid mode: $mode (expected debug, profile or release)" ;;
esac
case "$cpu" in
  x64|arm64|arm|riscv32|riscv64) ;;
  *) die "invalid CPU: $cpu (expected x64, arm64, arm, riscv32 or riscv64)" ;;
esac
case "$arm_float_abi" in
  ''|hard|softfp|soft) ;;
  *) die "invalid ARM float ABI: $arm_float_abi (expected hard, softfp or soft)" ;;
esac
case "$libc" in
  glibc|musl) ;;
  *) die "invalid libc: $libc (expected glibc or musl)" ;;
esac
case "$runtime" in
  dart|none) ;;
  *) die "invalid runtime: $runtime (expected dart or none)" ;;
esac
if [[ -n "$arm_float_abi" && "$cpu" != arm ]]; then
  die "--arm-float-abi is only valid with --cpu arm"
fi
[[ -z "$jobs_arg" || "$jobs_arg" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer"
[[ -z "$load_arg" || "$load_arg" =~ ^[1-9][0-9]*$ ]] || die "--load must be a positive integer"
jobs=${jobs_arg:-$TITAN_JOBS}
load=${load_arg:-$jobs}

if [[ "$cpu" == x64 && "$libc" == glibc ]]; then
  out_name="host_$mode"
else
  out_name="linux_${mode}_${cpu}"
  if [[ "$cpu" == arm && -n "$arm_float_abi" ]]; then
    out_name+="_$arm_float_abi"
  fi
  out_name+="_$libc"
fi
if [[ -n "$out_name_arg" ]]; then
  out_name=$out_name_arg
fi
if ((print_out_name)); then
  printf '%s\n' "$out_name"
  exit 0
fi

repository_root=$(cd "$(dirname "$0")/.." && pwd -P)
if [[ -n "$work_dir_arg" ]]; then
  mkdir -p "$work_dir_arg"
  TITAN_WORK_DIR=$(cd "$work_dir_arg" && pwd -P)
fi
if [[ -n "$out_dir_arg" ]]; then
  mkdir -p "$out_dir_arg"
  TITAN_BUNDLE_DIR=$(cd "$out_dir_arg" && pwd -P)
fi
work_root="$TITAN_WORK_DIR"
artifact_root="$TITAN_BUNDLE_DIR"

depot_tools="$work_root/depot_tools"
flutter_dir="$work_root/flutter"
engine_src="$flutter_dir/engine/src"
ccache_dir="$work_root/ccache"
patch_dir="$repository_root/patches"
series_file="$patch_dir/series"
lock="$repository_root/flutter.lock"

value() { sed -n "s/^$1=//p" "$lock"; }

flutter_commit=$(value flutter_commit)
[[ -n "$flutter_commit" ]] || die "flutter.lock is missing flutter_commit"

[[ -f "$series_file" ]] || die "patch series is missing: $series_file"
for extra_series_dir in "${extra_series_dirs[@]}"; do
  [[ -f "$extra_series_dir/series" ]] || \
    die "extra series directory does not contain series: $extra_series_dir"
done

patch_folders=()
series_directories=("$patch_dir" "${extra_series_dirs[@]}")
series_directory_arguments=()
for series_directory in "${series_directories[@]}"; do
  series_directory_arguments+=(--series-dir "$series_directory")
done
patch_folders_output=$(python3 "$repository_root/scripts/patch_series.py" \
  "${series_directory_arguments[@]}") || die "could not parse patch series"
while IFS= read -r folder; do
  [[ -n "$folder" ]] || continue
  patch_folders+=("$folder")
done <<< "$patch_folders_output"

patches=()
for folder in "${patch_folders[@]}"; do
  [[ -d "$folder" ]] || die "patch folder does not exist: $folder"
  while IFS= read -r patch; do
    patches+=("$patch")
  done < <(find "$folder" -maxdepth 1 -type f -name '*.patch' -print | LC_ALL=C sort)
done

all_patch_paths=()
all_patch_repositories=()
while IFS=$'\t' read -r repo path; do
  [[ -n "$repo" && -n "$path" ]] || continue
  all_patch_repositories+=("$repo")
  all_patch_paths+=("$path")
done < <(python3 "$repository_root/scripts/patch_series.py" --paths \
  "${series_directory_arguments[@]}")

patches_sha256() {
  if ((${#patches[@]} == 0)); then
    {
      for series_directory in "${series_directories[@]}"; do
        cat "$series_directory/series"
      done
    } | sha256sum | cut -d' ' -f1
  else
    {
      for series_directory in "${series_directories[@]}"; do
        cat "$series_directory/series"
      done
      cat "${patches[@]}"
    } | sha256sum | cut -d' ' -f1
  fi
}

patches_sha256_actual=$(patches_sha256)

mkdir -p "$work_root" "$ccache_dir" "$artifact_root"
export CCACHE_DIR="$ccache_dir"
export VPYTHON_VIRTUALENV_ROOT="$work_root/vpython-root"
export CIPD_CACHE_DIR="$work_root/cipd-cache"
export DEPOT_TOOLS_UPDATE=0
export DEPOT_TOOLS_METRICS=0
export PATH="$depot_tools:$PATH"

bootstrap=0
flutter_checkout_new=0
if [[ ! -d "$depot_tools" ]]; then
  printf 'bootstrapping depot_tools in %s\n' "$depot_tools"
  git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git "$depot_tools"
  bootstrap=1
fi
# A fresh clone is not usable yet: its python3 and ninja wrappers need the
# bootstrap that creates python3_bin_reldir.txt (gclient alone may skip it).
if [[ ! -f "$depot_tools/python3_bin_reldir.txt" ]]; then
  "$depot_tools/ensure_bootstrap"
fi

if [[ ! -d "$flutter_dir/.git" && ! -f "$flutter_dir/.git" ]]; then
  printf 'bootstrapping Flutter in %s\n' "$flutter_dir"
  git init "$flutter_dir"
  git -C "$flutter_dir" remote add origin https://github.com/flutter/flutter.git
  bootstrap=1
  flutter_checkout_new=1
fi

if ((bootstrap)); then
  # The Flutter monorepo is its own gclient solution ("name": "."), with the
  # .gclient file at the root of the checkout, as in Flutter's
  # engine/scripts/standard.gclient. Options go in custom_vars.
  if [[ ! -f "$flutter_dir/.gclient" ]]; then
    cat > "$flutter_dir/.gclient" <<'EOF'
solutions = [
  {
    "custom_deps": {},
    "deps_file": "DEPS",
    "managed": False,
    "name": ".",
    "safesync_url": "",
    "url": "https://github.com/flutter/flutter.git",
    "custom_vars": {
      "download_android_deps": False,
      "download_fuchsia_deps": False,
      "download_esbuild": False,
      "setup_githooks": False,
    },
  },
]
EOF
  fi
  if ((flutter_checkout_new)); then
    git -C "$flutter_dir" fetch --depth 1 origin "$flutter_commit"
    git -C "$flutter_dir" checkout --detach FETCH_HEAD
  else
    git -C "$flutter_dir" fetch origin "$flutter_commit"
    git -C "$flutter_dir" checkout --detach "$flutter_commit"
  fi
  (cd "$flutter_dir" && gclient sync -D --no-history)
fi

actual_commit=$(git -C "$flutter_dir" rev-parse HEAD)
if [[ "$actual_commit" != "$flutter_commit" ]]; then
  [[ -z "$(git -C "$flutter_dir" status --porcelain)" ]] || \
    die "Flutter checkout has local changes and is at $actual_commit, expected $flutter_commit"
  git -C "$flutter_dir" fetch origin "$flutter_commit"
  git -C "$flutter_dir" checkout --detach "$flutter_commit"
  # A new flutter_commit brings a new DEPS (Skia, Dart SDK, ...); without this the
  # checkout would build the new sources against the old dependencies. --reset drops
  # the local edits that earlier builds applied to patched dependencies (for example
  # third_party/swiftshader); the patch series is applied again below.
  (cd "$flutter_dir" && gclient sync -D --reset --no-history)
fi
[[ -d "$engine_src/flutter" ]] || die "Flutter engine source is missing: $engine_src"

ensure_host_sysroot_for_target() {
  if [[ "$cpu" != riscv32 ]]; then
    return
  fi

  local sysroot="$engine_src/build/linux/debian_bullseye_i386-sysroot"
  if [[ -d "$sysroot" ]]; then
    return
  fi

  # Dart requires a 32-bit x86 host for riscv32; only ARM has a simulator on a
  # 64-bit host.
  printf 'installing host sysroot for riscv32: %s\n' "$sysroot"
  python3 "$engine_src/build/linux/sysroot_scripts/install-sysroot.py" --arch=i386
}

restore_patch_paths() {
  local repo repo_root revision path target index restored_count=0
  local -a tracked_paths=()
  local -a created_paths=()
  local -a repositories=()
  declare -A seen_repositories=()

  for repo in "${all_patch_repositories[@]}"; do
    if [[ -z "${seen_repositories[$repo]+present}" ]]; then
      seen_repositories["$repo"]=1
      repositories+=("$repo")
    fi
  done

  for repo in "${repositories[@]}"; do
    if [[ "$repo" == . ]]; then
      repo_root=$flutter_dir
      revision=$flutter_commit
    else
      repo_root="$flutter_dir/$repo"
      revision=HEAD
    fi
    [[ -d "$repo_root" ]] || die "patch repository does not exist: $repo"

    tracked_paths=()
    created_paths=()
    for index in "${!all_patch_paths[@]}"; do
      [[ "${all_patch_repositories[index]}" == "$repo" ]] || continue
      path=${all_patch_paths[index]}
      if git -C "$repo_root" cat-file -e "$revision:$path" 2>/dev/null; then
        tracked_paths+=("$path")
      else
        created_paths+=("$path")
      fi
    done

    for path in "${created_paths[@]}"; do
      target="$repo_root/$path"
      if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" || -L "$target" ]] || die "patch-created path is not a file: $repo/$path"
        rm -f -- "$target"
      fi
    done

    if ((${#tracked_paths[@]} > 0)); then
      git -C "$repo_root" checkout "$revision" -- "${tracked_paths[@]}"
    fi
    restored_count=$((restored_count + ${#tracked_paths[@]} + ${#created_paths[@]}))
  done
  printf 'restored %d patch paths across %d repositories\n' "$restored_count" "${#repositories[@]}"
}

patch_repository() {
  local patch=$1 first_line repo=.
  IFS= read -r first_line < "$patch" || true
  if [[ "$first_line" == '# Repo: '* ]]; then
    repo=${first_line#'# Repo: '}
  fi
  printf '%s\n' "$repo"
}

patch_checkout() {
  local repo=$1
  if [[ "$repo" == . ]]; then
    printf '%s\n' "$flutter_dir"
  else
    [[ -d "$flutter_dir/$repo" ]] || die "patch repository does not exist: $repo"
    printf '%s\n' "$flutter_dir/$repo"
  fi
}

patch_lock="$work_root/.titan-patches.lock"
patch_state="$flutter_dir/.titan-patches.sha256"

(
  flock 9
  if [[ -f "$patch_state" && "$(<"$patch_state")" == "$patches_sha256_actual" ]]; then
    printf 'patch series already applied: %s\n' "$patches_sha256_actual"
  else
    if [[ -f "$patch_state" ]]; then
      # A changed series can remove files created by an older series. Reset all
      # gclient-managed repositories before restoring the current patch paths.
      if command -v gclient >/dev/null 2>&1; then
        (cd "$flutter_dir" && gclient sync -D --reset --no-history)
      fi
      git -C "$flutter_dir" reset --hard "$flutter_commit"
      rm -rf "$flutter_dir/engine/src/flutter/runtime_spi"
    fi
    restore_patch_paths

    for patch in "${patches[@]}"; do
      patch_repo=$(patch_repository "$patch")
      patch_root=$(patch_checkout "$patch_repo")
      printf 'applying %s\n' "$patch"
      git -C "$patch_root" apply "$patch"
    done
    printf '%s\n' "$patches_sha256_actual" > "$patch_state"
    printf 'applied patch series: %s\n' "$patches_sha256_actual"
  fi
) 9>"$patch_lock"

runtime_spi_available=0
if [[ -d "$engine_src/flutter/runtime_spi/include" ]]; then
  runtime_spi_available=1
fi

fvm_root=${FVM_ROOT:-${HOME}/fvm}
fvm_sdk="$fvm_root/versions/custom_titan"
mkdir -p "$fvm_root/versions"
if [[ ! -e "$fvm_sdk" && ! -L "$fvm_sdk" ]]; then
  ln -s "$flutter_dir" "$fvm_sdk"
elif [[ "$(readlink -f "$fvm_sdk")" != "$(readlink -f "$flutter_dir")" ]]; then
  die "FVM custom_titan does not point to $flutter_dir: $fvm_sdk"
fi

ensure_host_sysroot_for_target

gn_args=(
  --runtime-mode "$mode"
  --enable-vulkan
  --ccache
  --no-rbe
  --no-goma
  --no-build-glfw-shell
  --no-build-embedder-examples
  --gn-args
  "build_linux_gtk_shell=$([[ "$gtk_shell" == 1 ]] && printf true || printf false) titan_target_libc=\"$libc\""
)
if ((!enable_unittests)); then
  gn_args+=(--no-enable-unittests)
fi
if ((enable_fontconfig)); then
  gn_args+=(--enable-fontconfig)
fi
if ((!gtk_shell)); then
  # The GTK shell needs its pkg-config deps, which minimal Linux drops.
  gn_args+=(--enable-minimal-linux)
fi
if [[ "$libc" == musl ]]; then
  # fml's backtrace needs glibc's execinfo.h; musl uses fml's stub.
  gn_args+=(--no-backtrace)
fi
if [[ "$cpu" != x64 ]]; then
  gn_args+=(--linux --linux-cpu "$cpu")
fi
if [[ -n "$arm_float_abi" ]]; then
  gn_args+=(--arm-float-abi "$arm_float_abi")
fi
if [[ -n "$target_sysroot" ]]; then
  [[ -d "$target_sysroot" ]] || die "target sysroot does not exist: $target_sysroot"
  target_sysroot=$(cd "$target_sysroot" && pwd -P)
  gn_args+=(--target-sysroot "$target_sysroot")
fi
if [[ "$libc" == musl || ("$cpu" == arm && "$arm_float_abi" != hard) || "$cpu" == riscv32 ]]; then
  # These targets link the GCC runtime from their sysroot; the bundled
  # compiler-rt/libunwind does not cover their ABI or libc.
  gcc_triple=
  sysroot_name=
  if [[ "$libc" == musl ]]; then
    case "$cpu" in
      x64) gcc_triple=x86_64-linux-musl; sysroot_name=titan_x64_musl ;;
      arm64) gcc_triple=aarch64-linux-musl; sysroot_name=titan_arm64_musl ;;
      arm)
        if [[ "$arm_float_abi" == hard ]]; then
          gcc_triple=arm-linux-musleabihf
          sysroot_name=titan_armv7a_hf_musl
        else
          gcc_triple=arm-linux-musleabi
          sysroot_name=titan_armv7a_softfp_musl
        fi
        ;;
      riscv32) gcc_triple=riscv32-linux-musl; sysroot_name=titan_riscv32_musl ;;
      riscv64) gcc_triple=riscv64-linux-musl; sysroot_name=titan_riscv64_musl ;;
    esac
  elif [[ "$cpu" == arm ]]; then
    gcc_triple=arm-linux-gnueabi
    sysroot_name=titan_armv7a_softfp
  else
    gcc_triple=riscv32-linux-gnu
    sysroot_name=titan_riscv32_glibc
  fi
  runtime_sysroot=${target_sysroot:-$engine_src/build/linux/$sysroot_name-sysroot}
  sysroot_has_stamp "$runtime_sysroot" || \
    die "target $cpu/$libc needs a sysroot that is incomplete or outdated: $runtime_sysroot (scripts/make-buildroot-sysroot.sh)"
fi

if [[ "$mode" != release ]]; then
  gn_args+=(--no-lto)
fi
if [[ "$runtime" == none ]]; then
  gn_args+=(--gn-args 'titan_flutter_runtime_dart=false')
fi

out_dir="$engine_src/out/$out_name"
if [[ "${TITAN_BUILD_LOCK_HELD:-}" != 1 ]]; then
  mkdir -p "$out_dir"
  exec {build_lock_fd}>"$out_dir/.titan-build.lock"
  if ! flock -n "$build_lock_fd"; then
    die "another build is running in $out_dir"
  fi
fi

printf 'configuring Flutter Engine: mode=%s cpu=%s\n' "$mode" "$cpu"
"${TITAN_GN:-$engine_src/flutter/tools/gn}" --target-dir "$out_name" "${gn_args[@]}"

if ((gn_only)); then
  printf 'GN configuration complete: %s\n' "$engine_src/out/$out_name"
  exit 0
fi

printf 'building Flutter Engine in %s\n' "$out_dir"
if [[ "$runtime" == none && "$runtime_spi_available" == 1 ]]; then
  run_within_cpu_budget ninja -C "$out_dir" -j "$jobs" -l "$load" \
    flutter/shell/platform/embedder:flutter_engine_core_library \
    flutter/shell/platform/embedder:flutter_engine_core_static \
    flutter/shell/platform/embedder:copy_core_headers
  for artifact in libflutter_engine_core.so libflutter_engine_core.a; do
    [[ -f "$out_dir/$artifact" ]] || die "engine build did not produce $out_dir/$artifact"
  done
  exit 0
fi
if ((${#ninja_targets[@]} > 0)); then
  run_within_cpu_budget ninja -C "$out_dir" -j "$jobs" -l "$load" "${ninja_targets[@]}"
  printf 'selected Ninja targets complete: %s\n' "$out_dir"
  exit 0
fi
build_targets=(
  flutter/shell/platform/embedder:flutter_engine_library
  flutter/shell/platform/embedder:copy_headers
)
if ((runtime_spi_available)); then
  build_targets+=(
    flutter/shell/platform/embedder:flutter_engine_core_library
    flutter/shell/platform/embedder:flutter_engine_core_static
    flutter/shell/platform/embedder:copy_core_headers
  )
fi
run_within_cpu_budget ninja -C "$out_dir" -j "$jobs" -l "$load" "${build_targets[@]}"
if ((runtime_spi_available)); then
  for artifact in libflutter_engine_core.so libflutter_engine_core.a; do
    [[ -f "$out_dir/$artifact" ]] || die "engine build did not produce $out_dir/$artifact"
  done
fi
if [[ "$mode" != debug ]]; then
  # gen_snapshot runs on the build host and emits code for the target: a native build links it in the output
  # root, a cross build in the host toolchain directory.
  gen_snapshot_output=gen_snapshot
  if [[ "$cpu" != x64 || "$libc" == musl ]]; then
    gen_snapshot_output=clang_x64/gen_snapshot
  fi
  run_within_cpu_budget ninja -C "$out_dir" -j "$jobs" -l "$load" "$gen_snapshot_output" \
    flutter/build/archives:flutter_patched_sdk
fi

# The bare commit name is the Titan bundle (x64 glibc debug); every other
# target gets the full <commit>-<mode>-<cpu>[-<abi>][-musl] name.
variant="$flutter_commit"
if [[ "$mode" != debug || "$cpu" != x64 || "$libc" == musl ]]; then
  variant="$flutter_commit-$mode-$cpu"
  if [[ -n "$arm_float_abi" ]]; then
    variant+="-$arm_float_abi"
  fi
fi
if [[ "$libc" == musl ]]; then
  variant+="-musl"
fi
dest="$artifact_root/$variant"
stage=$(mktemp -d "$artifact_root/.stage.XXXXXX")
chmod 755 "$stage"  # mktemp creates 0700; the bundle is read by other tools
trap 'rm -rf "$stage"' EXIT

bundle_artifacts=(libflutter_engine.so flutter_embedder.h icudtl.dat)
if ((runtime_spi_available)); then
  bundle_artifacts=(
    libflutter_engine.so
    libflutter_engine_core.so
    libflutter_engine_core.a
    flutter_embedder.h
    icudtl.dat
  )
fi
for artifact in "${bundle_artifacts[@]}"; do
  [[ -f "$out_dir/$artifact" ]] || die "engine build did not produce $out_dir/$artifact"
  cp -a "$out_dir/$artifact" "$stage/$artifact"
done
include_stage="$stage/include"
embedder_include="$flutter_dir/engine/src/flutter/shell/platform/embedder"
mkdir -p "$include_stage/flutter/shell/platform/embedder"
cp -a "$embedder_include/embedder.h" \
  "$include_stage/flutter/shell/platform/embedder/embedder.h"
if ((runtime_spi_available)); then
  runtime_spi_include="$flutter_dir/engine/src/flutter/runtime_spi/include"
  mkdir -p "$include_stage/flutter/runtime_spi/include"
  cp -a "$embedder_include/flutter_core_host.h" "$include_stage/flutter_core_host.h"
  for header in "$runtime_spi_include"/*.h; do
    cp -a "$header" "$include_stage/flutter/runtime_spi/include/"
  done
fi
if [[ "$mode" != debug ]]; then
  [[ -f "$out_dir/$gen_snapshot_output" ]] || die "engine build did not produce $out_dir/$gen_snapshot_output"
  cp -a "$out_dir/$gen_snapshot_output" "$stage/gen_snapshot"
  # An app compiled against the dart:ui of another engine crashes: the bundle carries its own.
  platform="$out_dir/flutter_patched_sdk/platform_strong.dill"
  [[ -f "$platform" ]] || die "engine build did not produce $platform"
  mkdir -p "$stage/flutter_patched_sdk"
  cp -a "$platform" "$stage/flutter_patched_sdk/"
fi

stamp="local:$flutter_commit:$patches_sha256_actual"
printf '%s\n' "$stamp" > "$stage/.complete"
rm -rf "$dest"
mv "$stage" "$dest"

verify_bundle "$dest/libflutter_engine.so" "$cpu" "$libc" "${arm_float_abi:-softfp}" "$runtime_spi_available"

if ((zip_output)); then
  dist="$artifact_root/dist"
  mkdir -p "$dist"
  zip_path="$dist/flutter-engine-$variant.zip"
  rm -f "$zip_path"
  (cd "$dest" && zip -q -r "$zip_path" .)
  printf 'Flutter Engine archive: %s\n' "$zip_path"
fi
printf 'Flutter Engine bundle: %s\n' "$dest"
