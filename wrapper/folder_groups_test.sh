#!/usr/bin/env bash
# Tests folder_groups.sh on its own: what the golden cases, which run it in fix mode through
# //:gazelle, don't cover.

# --- begin runfiles.bash initialization v3 ---
set -uo pipefail; set +e; f=bazel_tools/tools/bash/runfiles/runfiles.bash
# shellcheck disable=SC1090
source "${RUNFILES_DIR:-/dev/null}/$f" 2>/dev/null || \
  source "$(grep -sm1 "^$f " "${RUNFILES_MANIFEST_FILE:-/dev/null}" | cut -f2- -d' ')" 2>/dev/null || \
  source "$0.runfiles/$f" 2>/dev/null || \
  source "$(grep -sm1 "^$f " "$0.runfiles_manifest" | cut -f2- -d' ')" 2>/dev/null || \
  { echo>&2 "ERROR: cannot find $f"; exit 1; }; f=; set -e
# --- end runfiles.bash initialization v3 ---
runfiles_export_envvars
set +e  # check mode exits 1 on purpose

groups="$(rlocation "$GROUPS_STEP")"
buildozer="$(rlocation "$BUILDOZER")"
failed=0

fail() { echo "FAIL: $*"; failed=1; }

# new_ws <dir>: an empty workspace; write BUILD files into it afterwards.
new_ws() { rm -rf "$1"; mkdir -p "$1"; : >"$1/MODULE.bazel"; }

build() {  # <BUILD file> <text>
    mkdir -p "$(dirname "$1")"
    printf '%s' "$2" >"$1"
}

run() {  # <workspace> <mode> [dir...]: sets out and code
    local ws="$1"
    shift
    out="$(cd "$ws" && BUILD_WORKING_DIRECTORY="$ws" "$groups" "$buildozer" "$@" 2>&1)"
    code=$?
}

on=$'# gazelle:bash_folder_groups true\n'
count() { grep -c 'name = "all_files"' "$1"; }

# A package gets its group, and so does one below it; one outside gets none.
ws="$TEST_TMPDIR/new"
new_ws "$ws"
build "$ws/lib/BUILD.bazel" "$on"
build "$ws/lib/board/BUILD.bazel" $'filegroup(\n    name = "x",\n    srcs = ["x"],\n)\n'
build "$ws/other/BUILD.bazel" $'filegroup(\n    name = "x",\n    srcs = ["x"],\n)\n'
run "$ws" check
[[ $code -eq 1 ]] || fail "new: check: exit $code, want 1: $out"
[[ "$out" == *"lib/BUILD.bazel has no folder group //lib:all_files"* ]] || fail "new: check: output lacks the file: $out"
[[ "$(count "$ws/lib/BUILD.bazel")" == 0 ]] || fail "new: check changed the BUILD file"
run "$ws" fix
[[ $code -eq 0 ]] || fail "new: fix: exit $code: $out"
[[ "$(count "$ws/lib/BUILD.bazel")" == 1 ]] || fail "new: //lib has no group"
[[ "$(count "$ws/lib/board/BUILD.bazel")" == 1 ]] || fail "new: //lib/board has no group"
[[ "$(count "$ws/other/BUILD.bazel")" == 0 ]] || fail "new: //other has a group"
run "$ws" check
[[ $code -eq 0 ]] || fail "new: check after fix: exit $code: $out"
after="$(cat "$ws/lib/BUILD.bazel" "$ws/lib/board/BUILD.bazel")"
run "$ws" fix
[[ "$(cat "$ws/lib/BUILD.bazel" "$ws/lib/board/BUILD.bazel")" == "$after" && -z "$out" ]] ||
    fail "new: a second fix changed something: $out"

# A group written by hand or by an older version is written again; `# keep` leaves it alone.
ws="$TEST_TMPDIR/differs"
new_ws "$ws"
hand=$'filegroup(\n    name = "all_files",\n    srcs = ["a.sh"],\n)\n\nfilegroup(\n    name = "z",\n    srcs = ["z"],\n)\n'
build "$ws/lib/BUILD.bazel" "$on"$'\n'"$hand"
build "$ws/kept/BUILD.bazel" "$on"$'\n# keep\n'"$hand"
run "$ws" check
[[ "$out" == *"the folder group //lib:all_files is out of date"* && "$out" != *"//kept"* ]] || fail "differs: check: $out"
run "$ws" fix
[[ "$(count "$ws/lib/BUILD.bazel")" == 1 ]] || fail "differs: //lib has $(count "$ws/lib/BUILD.bazel") groups"
grep -q '"a.sh"' "$ws/lib/BUILD.bazel" && fail "differs: //lib kept the hand-written list"
grep -q 'name = "z"' "$ws/lib/BUILD.bazel" || fail "differs: //lib lost the rule after the group"
grep -q '"a.sh"' "$ws/kept/BUILD.bazel" || fail "differs: the group with # keep was changed"

# The visibility is the nearest default_visibility's, sorted.
ws="$TEST_TMPDIR/visibility"
new_ws "$ws"
build "$ws/BUILD.bazel" $'# gazelle:default_visibility //tests:__pkg__,//ci:__subpackages__\n'
build "$ws/lib/BUILD.bazel" "$on"
run "$ws" fix
grep -A3 'visibility = \[$' "$ws/lib/BUILD.bazel" | paste -sd' ' - | tr -s ' ' |
    grep -qF '"//ci:__subpackages__", "//tests:__pkg__", ],' || fail "visibility: $(cat "$ws/lib/BUILD.bazel")"

# With the directive gone, both rules of the group go, and a filegroup of that name that this step
# didn't write stays.
ws="$TEST_TMPDIR/off"
new_ws "$ws"
build "$ws/lib/BUILD.bazel" "$on"$'\nfilegroup(\n    name = "all_files_deps",\n    srcs = ["//conf"],\n)\n'
build "$ws/mine/BUILD.bazel" "$hand"
run "$ws" fix
grep -q '":all_files_deps"' "$ws/lib/BUILD.bazel" || fail "off: the group doesn't hold all_files_deps"
sed '/bash_folder_groups/d' "$ws/lib/BUILD.bazel" >"$ws/lib/new"
mv "$ws/lib/new" "$ws/lib/BUILD.bazel"
run "$ws" check
[[ $code -eq 1 && "$out" == *"the folder group //lib:all_files is left"* ]] || fail "off: check: exit $code: $out"
run "$ws" fix
grep -q all_files "$ws/lib/BUILD.bazel" && fail "off: //lib still has a group: $(cat "$ws/lib/BUILD.bazel")"
grep -q '"a.sh"' "$ws/mine/BUILD.bazel" || fail "off: a hand-written all_files was removed"

# Another kind of rule with the group's name stops the step.
ws="$TEST_TMPDIR/taken"
new_ws "$ws"
build "$ws/lib/BUILD.bazel" "$on"$'\nsh_binary(\n    name = "all_files",\n    srcs = ["a.sh"],\n)\n'
run "$ws" fix
[[ $code -eq 1 && "$out" == *"//lib:all_files is a sh_binary"* ]] || fail "taken: exit $code: $out"

((failed == 0)) && echo PASS
exit $failed
