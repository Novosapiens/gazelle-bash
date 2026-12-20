#!/usr/bin/env bash
# Writes, and in check mode only checks, the `all_files` filegroup of each package in a folder
# group (`# gazelle:bash_folder_groups true`).
#
#   folder_groups.sh <buildozer> fix|check [dir...]
#
# Run from the workspace root, after Gazelle and before sort_rules.sh, which puts the new rule at
# its place. Orion writes plain values only, and this rule is a glob() and a comprehension over
# subpackages(), so it names no file and no directory: a new file or package changes no rule here.
# shell.axl points a rule that depends on the whole directory at it, and generates
# `all_files_deps`, which it lists: what the package's scripts depend on in other directories.
#
# The rule is this script's: one that differs is written again, unless it has `# keep`. An
# `all_files` that isn't a filegroup is an error. Where the directive no longer applies, both
# rules are removed, if this script wrote them.
#
# Packages Gazelle skips are skipped, as in prune_stale.sh.
#
# Bash 3.2 compatible: macOS runs this with /bin/bash.
set -euo pipefail

buildozer="$1"
mode="$2"
shift 2

# shellcheck source=wrapper/packages.sh
source "$(dirname "${BASH_SOURCE[0]}")/packages.sh"

plan_out="$(list_build_files | sort | plan "$@")"
pkgs="$(printf '%s\n' "$plan_out" | sed -n 's/^PKG \(.*\) [^ ]*$/\1/p')"
[[ -n "$pkgs" ]] || exit 0

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# "<visibility> <dir>" per package in a folder group.
printf '%s\n' "$plan_out" | sed -n 's/^GROUP //p' >"$tmp/groups"

while IFS= read -r p; do
    printf 'print label kind startline endline|%s\n' "$(label_for "$p" '*')"
done <<<"$pkgs" >"$tmp/rules.cmd"
# One "<dir>\t<name>\t<kind>\t<start>\t<end>" line per rule with a group's name. A package or a
# name can hold a space; the last three words can't. buildozer prints `//lib` for `//lib:lib`,
# and exits 3 when a command changes nothing.
{ "$buildozer" -f "$tmp/rules.cmd" 2>/dev/null || true; } | awk '
    NF >= 4 {
        end = $NF; start = $(NF - 1); kind = $(NF - 2)
        label = $0
        sub(/ [^ ]+ [^ ]+ [^ ]+$/, "", label)
        sub(/^\/\//, "", label)
        at = index(label, ":")
        if (at) { dir = substr(label, 1, at - 1); name = substr(label, at + 1) }
        else { dir = label; name = label; sub(/.*\//, "", name) }
        if (name == "all_files" || name == "all_files_deps")
            print (dir == "" ? "." : dir) "\t" name "\t" kind "\t" start "\t" end
    }' >"$tmp/rules"

# rule_at <dir> <name>: sets kind, start and end to the rule's, or to "".
rule_at() {
    kind="" start="" end=""
    IFS=$'\t' read -r kind start end < <(awk -F '\t' -v d="$1" -v n="$2" \
        '$1 == d && $2 == n { print $3 "\t" $4 "\t" $5; exit }' "$tmp/rules") || true
}

# group_rule <dir> <visibility labels, split on commas> <1 if it has all_files_deps>: the rule's
# text, as Gazelle formats it.
group_rule() {
    local prefix='"//" + package_name() + "/" + p' labels label
    [[ "$1" == "." ]] && prefix='"//" + p'
    cat <<EOF
filegroup(
    name = "all_files",
    srcs = glob(
        ["**"],
        allow_empty = True,
        exclude = [
            "BUILD",
            "BUILD.bazel",
        ],
    ) + [
        $prefix + ":all_files"
        for p in subpackages(
            allow_empty = True,
            include = ["**"],
        )
EOF
    if (($3)); then printf '    ] + [":all_files_deps"],\n'; else printf '    ],\n'; fi
    labels="$(tr ',' '\n' <<<"$2" | LC_ALL=C sort -u)"
    if [[ "$labels" == *$'\n'* ]]; then
        printf '    visibility = [\n'
        while IFS= read -r label; do printf '        "%s",\n' "$label"; done <<<"$labels"
        printf '    ],\n'
    else
        printf '    visibility = ["%s"],\n' "$labels"
    fi
    printf ')\n'
}

# replace <file> <start> <end> [text file]: puts the text in place of the lines. With no text, the
# blank line after them goes too.
replace() {
    awk -v s="$2" -v e="$3" -v text="${4:-}" '
        NR == s && text != "" { while ((getline line < text) > 0) print line }
        NR >= s && NR <= e { next }
        NR == e + 1 && text == "" && /^[ \t]*$/ { next }
        { print }
    ' "$1" >"$tmp/new"
    cat "$tmp/new" >"$1"
}

wrong=0
# report <message for check mode> <message for fix mode>: prints the one for this mode.
report() {
    if [[ "$mode" == "check" ]]; then
        echo "gazelle-bash: $1" >&2
        wrong=$((wrong + 1))
    else
        echo "gazelle-bash: $2"
    fi
}

while IFS= read -r line; do
    vis="${line%% *}"
    dir="${line#* }"
    [[ -n "$dir" ]] || continue
    file="$(build_file_of "$dir")"
    label="$(label_for "$dir" all_files)"
    rule_at "$dir" all_files_deps
    deps=0
    [[ -n "$start" ]] && deps=1
    group_rule "$dir" "$vis" "$deps" >"$tmp/want"
    rule_at "$dir" all_files
    if [[ -z "$start" ]]; then
        report "$file has no folder group $label" "added the folder group $label"
        if [[ "$mode" == "fix" ]]; then
            [[ -s "$file" ]] && echo >>"$file"
            cat "$tmp/want" >>"$file"
        fi
        continue
    fi
    if [[ "$kind" != "filegroup" ]]; then
        echo "gazelle-bash: $label is a $kind, but bash_folder_groups needs the name for the folder group; rename it" >&2
        exit 1
    fi
    has_keep "$file" "$start" "$end" && continue
    sed -n "${start},${end}p" "$file" >"$tmp/have"
    cmp -s "$tmp/want" "$tmp/have" && continue
    report "the folder group $label is out of date" "updated the folder group $label"
    [[ "$mode" == "check" ]] || replace "$file" "$start" "$end" "$tmp/want"
done <"$tmp/groups"

# The groups left where the directive no longer applies.
while IFS=$'\t' read -r dir name kind start end; do
    [[ "$name" == "all_files" && "$kind" == "filegroup" ]] || continue
    awk -v d="$dir" '{ sub(/^[^ ]* /, "") } $0 == d { found = 1 } END { exit !found }' "$tmp/groups" && continue
    file="$(build_file_of "$dir")"
    has_keep "$file" "$start" "$end" && continue
    sed -n "${start},${end}p" "$file" >"$tmp/have"
    grep -qF ' + ":all_files"' "$tmp/have" && grep -qF 'in subpackages(' "$tmp/have" || continue
    label="$(label_for "$dir" all_files)"
    report "the folder group $label is left, but no bash_folder_groups applies to it" "removed the folder group $label"
    [[ "$mode" == "check" ]] && continue
    group_start="$start" group_end="$end"
    rule_at "$dir" all_files_deps
    # The lower rule first, so the other's line numbers still hold.
    if [[ -n "$start" && "$start" -gt "$group_start" ]]; then
        replace "$file" "$start" "$end"
        start=""
    fi
    replace "$file" "$group_start" "$group_end"
    if [[ -n "$start" ]]; then replace "$file" "$start" "$end"; fi
done <"$tmp/rules"

if ((wrong)); then
    echo "gazelle-bash: $wrong folder group(s) to fix. Run: bazel run //:gazelle" >&2
    exit 1
fi
