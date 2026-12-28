#!/usr/bin/env bash
# Contract and unit tests for the Linux x86_64/arm64 artifact build and older-distro verification.
# Run: bash Tools/linux/tests/linux-artifacts.test.sh
set -u

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../../.." && pwd)"
workflow="$repo_root/.github/workflows/linux.yml"
build_zmx="$repo_root/Tools/linux/build-zmx.sh"
package_script="$repo_root/Tools/linux/package-artifacts.sh"
verify_script="$repo_root/Tools/linux/verify-artifacts.sh"

passed=0
failed=0

check() {
  local name="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    echo "  want: $want"
    echo "  got:  $got"
  fi
}

check_contains() {
  local name="$1" needle="$2" file="$3"
  if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    echo "  missing: $needle in $file"
  fi
}

check_absent() {
  local name="$1" pattern="$2" file="$3"
  if [[ ! -f "$file" ]] || ! grep -Eq -- "$pattern" "$file"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    echo "  unexpected match for /$pattern/ in $file"
  fi
}

# 1. Required helper scripts exist and have LF line endings.
for script in "$build_zmx" "$package_script" "$verify_script" \
  "$repo_root/Tools/linux/package-nod.sh" "$repo_root/Tools/linux/verify-nod.sh"; do
  check "$(basename "$script") exists" "yes" "$([[ -f "$script" ]] && echo yes || echo no)"
  if [[ -f "$script" ]]; then
    check "$(basename "$script") has LF line endings" "no CR" \
      "$(grep -q $'\r' "$script" && echo 'CR found' || echo 'no CR')"
  fi
done
check "linux.yml has LF line endings" "no CR" \
  "$(grep -q $'\r' "$workflow" && echo 'CR found' || echo 'no CR')"

# 2. Workflow builds x86_64 and arm64 artifacts without publishing any release.
check_contains "workflow keeps read-only contents permission" "contents: read" "$workflow"
check_absent "workflow has no write permissions" "contents:[[:space:]]*write" "$workflow"
check_absent "workflow publishes no GitHub release" "gh[[:space:]]+release|action-gh-release|upload-release-asset" "$workflow"
check_contains "workflow builds x86_64 on ubuntu-24.04" "ubuntu-24.04" "$workflow"
check_contains "workflow builds arm64 on ubuntu-24.04-arm" "ubuntu-24.04-arm" "$workflow"
check_contains "workflow builds Swift artifacts in older jammy container" "swift:6.2-jammy" "$workflow"
check_contains "workflow links Swift stdlib statically" "--static-swift-stdlib" "$workflow"
check_contains "workflow builds graphcoded product" "--product graphcoded" "$workflow"
check_contains "workflow builds graphcode product" "--product graphcode" "$workflow"
check_contains "workflow marks container checkout safe for git" 'git config --global --add safe.directory "$PWD"' "$workflow"
check_contains "workflow builds zmx via Tools/linux/build-zmx.sh" "Tools/linux/build-zmx.sh" "$workflow"
check_contains "workflow packages artifacts via Tools/linux/package-artifacts.sh" "Tools/linux/package-artifacts.sh" "$workflow"
check_contains "workflow uploads workflow artifacts" "actions/upload-artifact@" "$workflow"
check_contains "workflow downloads workflow artifacts for verification" "actions/download-artifact@" "$workflow"
check_contains "workflow verifies artifacts in clean ubuntu:22.04 container" "ubuntu:22.04" "$workflow"
check_contains "workflow verifies with the read-only downloaded artifact" '$PWD/downloaded-artifact:/verify/artifact:ro' "$workflow"
check_contains "workflow runs Tools/linux/verify-artifacts.sh" "Tools/linux/verify-artifacts.sh" "$workflow"
check_contains "workflow packages Nod" "Tools/linux/package-nod.sh" "$workflow"
check_contains "workflow verifies Nod" "Tools/linux/verify-nod.sh" "$workflow"
check_contains "workflow runs linux-artifacts.test.sh in changes job" "Tools/linux/tests/linux-artifacts.test.sh" "$workflow"

# 3. Zig version pin in build-zmx.sh matches mise.toml and pins both Linux checksums.
mise_zig="$(sed -n 's/^zig[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$repo_root/mise.toml")"
check "mise.toml pins zig" "yes" "$([[ -n "$mise_zig" ]] && echo yes || echo no)"
if [[ -f "$build_zmx" ]]; then
  check_contains "build-zmx.sh pins same zig version as mise.toml" "ZIG_VERSION=\"$mise_zig\"" "$build_zmx"
  check_contains "build-zmx.sh targets x86_64-linux-musl" "x86_64-linux-musl" "$build_zmx"
  check_contains "build-zmx.sh targets aarch64-linux-musl" "aarch64-linux-musl" "$build_zmx"
  check "build-zmx.sh pins two 64-hex SHA-256 checksums" "2" \
    "$(grep -Ec '^[[:space:]]*ZIG_SHA256_[A-Z0-9_]+="[0-9a-f]{64}"' "$build_zmx")"
fi

# 4. Unit tests of version parsing / comparison helpers in package-artifacts.sh.
if [[ -f "$package_script" ]]; then
  max_got="$(
    bash -c '
      source "$1" --lib
      printf "0x0010: Name: GLIBC_2.2.5  Flags: none\n0x0020: Name: GLIBC_2.34  Flags: none\n0x0030: Name: GLIBC_2.17  Flags: none\n0x0040: Name: GLIBC_2.35  Flags: none\n" | max_glibc_from_stream
    ' _ "$package_script"
  )"
  check "max_glibc_from_stream picks highest version" "2.35" "$max_got"

  none_got="$(
    bash -c '
      source "$1" --lib
      printf "There is no version information in this file.\n" | max_glibc_from_stream
    ' _ "$package_script"
  )"
  check "max_glibc_from_stream returns none for static binary" "none" "$none_got"

  le_pass="$(
    bash -c '
      source "$1" --lib
      version_le 2.34 2.35 && echo ok || echo fail
    ' _ "$package_script"
  )"
  check "version_le accepts 2.34 <= 2.35" "ok" "$le_pass"

  le_eq="$(
    bash -c '
      source "$1" --lib
      version_le 2.35 2.35 && echo ok || echo fail
    ' _ "$package_script"
  )"
  check "version_le accepts 2.35 <= 2.35" "ok" "$le_eq"

  le_fail="$(
    bash -c '
      source "$1" --lib
      version_le 2.39 2.35 && echo ok || echo fail
    ' _ "$package_script"
  )"
  check "version_le rejects 2.39 > 2.35" "fail" "$le_fail"
fi

# 5. Unit tests of ldd / glibc parsing helpers in verify-artifacts.sh.
if [[ -f "$verify_script" ]]; then
  glibc_got="$(
    bash -c '
      source "$1" --lib
      parse_ldd_glibc_version "ldd (Ubuntu GLIBC 2.35-0ubuntu3.8) 2.35"
    ' _ "$verify_script"
  )"
  check "parse_ldd_glibc_version parses Ubuntu ldd header" "2.35" "$glibc_got"

  missing_got="$(
    bash -c '
      source "$1" --lib
      printf "\tlibswiftCore.so => not found\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6\n" | has_missing_shared_libs && echo missing || echo clean
    ' _ "$verify_script"
  )"
  check "has_missing_shared_libs detects missing library" "missing" "$missing_got"

  clean_got="$(
    bash -c '
      source "$1" --lib
      printf "\tlinux-vdso.so.1 (0x00007fff)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6\n" | has_missing_shared_libs && echo missing || echo clean
    ' _ "$verify_script"
  )"
  check "has_missing_shared_libs accepts resolved libraries" "clean" "$clean_got"

  static_got="$(
    bash -c '
      source "$1" --lib
      printf "\tnot a dynamic executable\n" | is_static_ldd_output && echo static || echo dynamic
    ' _ "$verify_script"
  )"
  check "is_static_ldd_output recognises static binary" "static" "$static_got"

  dyn_got="$(
    bash -c '
      source "$1" --lib
      printf "\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6\n" | is_static_ldd_output && echo static || echo dynamic
    ' _ "$verify_script"
  )"
  check "is_static_ldd_output rejects dynamic binary" "dynamic" "$dyn_got"
fi

# The files a release carries: two archives with SHA256SUMS, and two with SHA256SUMS-nod.
collect="$repo_root/Tools/linux/collect-release-files.sh"
files="$(mktemp -d /tmp/gc-release-files.XXXXXX)"
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
make_input() { # BUNDLE SUMS
  mkdir -p "$files/in/$1"
  (cd "$files/in/$1" && echo "$1" >"$1.tar.gz" && "${sum[@]}" "$1.tar.gz" >"$2")
}
for arch in x86_64 arm64; do
  make_input "graphcode-linux-$arch" SHA256SUMS
  make_input "graphcode-nod-linux-$arch" SHA256SUMS-nod
done
bash "$collect" --from "$files/in" --out-dir "$files/out" >/dev/null 2>&1
check "collect-release-files makes six files" \
  "SHA256SUMS SHA256SUMS-nod graphcode-linux-arm64.tar.gz graphcode-linux-x86_64.tar.gz graphcode-nod-linux-arm64.tar.gz graphcode-nod-linux-x86_64.tar.gz" \
  "$(LC_ALL=C ls "$files/out" 2>/dev/null | xargs)"
check "its SHA256SUMS covers both archives" "2" \
  "$(cd "$files/out" 2>/dev/null && "${sum[@]}" -c SHA256SUMS 2>/dev/null | grep -c ': OK$')"
check "which older versions read as before, without Nod" "0" "$(grep -c nod "$files/out/SHA256SUMS")"
check "and Nod's archives have their own" "2" \
  "$(cd "$files/out" 2>/dev/null && "${sum[@]}" -c SHA256SUMS-nod 2>/dev/null | grep -c ': OK$')"
mv "$files/in/graphcode-nod-linux-arm64" "$files/aside"
bash "$collect" --from "$files/in" --out-dir "$files/partial" >/dev/null 2>&1
check "collect-release-files refuses to leave Nod out" "1" "$?"
mv "$files/aside" "$files/in/graphcode-nod-linux-arm64"
echo damaged >>"$files/in/graphcode-linux-arm64/graphcode-linux-arm64.tar.gz"
bash "$collect" --from "$files/in" --out-dir "$files/damaged" >/dev/null 2>&1
check "collect-release-files refuses a damaged archive" "1" "$?"
check "and copies nothing" "no" "$([[ -e "$files/damaged" ]] && echo yes || echo no)"

echo "linux-artifacts: $passed passed, $failed failed"
[[ $failed -eq 0 && $passed -gt 0 ]]
