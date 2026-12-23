#!/usr/bin/env fish
# bump-version.fish — one-shot release version bump for Aqueous.
#
# Sets the release version in the source tree and every packaging recipe:
#
#   * .version in every tracked build.zig.zon
#   * helper_version in settingsApplication/src/backend/schema.zig and the
#     test assertions in settingsApplication/tests/backend
#   * the default version argument in nix/core.nix
#   * pkgver in PKGBUILD, PKGBUILD-bin and packaging/{arch,devario}/*/PKGBUILD
#     (pkgrel is reset to 1; the -git pkgver() fallback baseline and the
#     PKGBUILD-bin release comment are updated too)
#   * pkgver, pkgrel, source tags and package pins in checked-in .SRCINFO files
#
# Prose documentation (README.md, packaging/devario/README.md) is not edited.
#
# Usage:
#   scripts/bump-version.fish <new-version> [options]
#
# Options:
#   -n, --dry-run       Show what would change without editing anything
#       --keep-pkgrel   Do not reset pkgrel to 1
#       --skip <glob>   Skip files whose path matches <glob> (repeatable)
#       --only <glob>   Only touch files whose path matches <glob> (repeatable)
#   -h, --help          Show this help
#
# Examples:
#   scripts/bump-version.fish 1.6.0
#   scripts/bump-version.fish 1.6.0 --dry-run
#   scripts/bump-version.fish 1.6.0 --keep-pkgrel

function usage
    printf '%s\n' \
        'Usage: scripts/bump-version.fish <new-version> [options]' \
        '' \
        'Bumps the Aqueous release version in the source tree and packaging:' \
        '  * .version in every tracked build.zig.zon' \
        '  * helper_version, nix/core.nix and helper-version test assertions' \
        '  * pkgver/pkgrel in PKGBUILD, PKGBUILD-bin and packaging/{arch,devario}/*/PKGBUILD' \
        '  * the -git pkgver() fallback baseline and the PKGBUILD-bin release comment' \
        '  * pkgver, pkgrel, source tags and package pins in checked-in .SRCINFO files' \
        '' \
        'Prose documentation (README.md, packaging/devario/README.md) is not edited.' \
        '' \
        'Options:' \
        '  -n, --dry-run       Show what would change without editing anything' \
        '      --keep-pkgrel   Do not reset pkgrel to 1' \
        '      --skip <glob>   Skip files whose path matches <glob> (repeatable)' \
        '      --only <glob>   Only touch files whose path matches <glob> (repeatable)' \
        '  -h, --help          Show this help' \
        '' \
        'Examples:' \
        '  scripts/bump-version.fish 1.6.0' \
        '  scripts/bump-version.fish 1.6.0 --dry-run' \
        '  scripts/bump-version.fish 1.6.0 --keep-pkgrel'
end

function fail --argument-names message
    printf 'error: %s\n' $message >&2
    exit 1
end

function selected --argument-names path
    if test (count $only_patterns) -gt 0
        set -l matched 0
        for pattern in $only_patterns
            if string match -q -- $pattern $path
                set matched 1
                break
            end
        end
        if test $matched -eq 0
            return 1
        end
    end
    for pattern in $skip_patterns
        if string match -q -- $pattern $path
            return 1
        end
    end
    return 0
end

function zon_version --argument-names file
    sed -nE 's/^[[:space:]]*\.version = "([^"]*)".*/\1/p' -- $file | head -n 1
end

function pkgbuild_field --argument-names file field
    sed -nE "s/^$field=//p" -- $file | head -n 1
end

function pkgbuild_baseline --argument-names file
    sed -nE 's/.*version="([^"]*)\.r\$\(git rev-list.*/\1/p' -- $file | head -n 1
end

function pkgbuild_template_version --argument-names file
    sed -nE 's/.*Release template: publish v([^ ]+) component.*/\1/p' -- $file | head -n 1
end

function srcinfo_field --argument-names file field
    sed -nE "s/^[[:space:]]*$field = //p" -- $file | head -n 1
end

function bump_literal_file --argument-names file old
    if test "$old" = "$new_version"
        printf '  ok    %s (already %s)\n' $file $new_version
        return 0
    end
    if test $dry_run -eq 0
        set -l old_re (string escape --style=regex -- $old)
        sed -i -E "s|\b$old_re\b|$new_version|g" -- $file
        or fail "failed to update $file"
    end
    printf '  bump  %-44s %s -> %s\n' $file $old $new_version
    set -g changed (math $changed + 1)
end

function bump_extracted_file --argument-names file extract_regex
    if not selected $file
        printf '  skip  %s\n' $file
        return 0
    end
    if not test -f $file
        printf '  warn  %s: file not found, skipping\n' $file >&2
        return 0
    end
    set -l old (sed -nE $extract_regex -- $file | head -n 1)
    if test -z "$old"
        printf '  warn  %s: no version found, skipping\n' $file >&2
        return 0
    end
    set -g -a old_versions $old
    bump_literal_file $file $old
end

function bump_test_file --argument-names file
    if not selected $file
        printf '  skip  %s\n' $file
        return 0
    end
    if not test -f $file
        printf '  warn  %s: file not found, skipping\n' $file >&2
        return 0
    end
    set -l versions (grep -oE '[0-9]+\.[0-9]+\.[0-9]+' -- $file | sort -u)
    if test (count $versions) -ne 1
        printf '  warn  %s: expected one semantic version literal, found %d, skipping\n' $file (count $versions) >&2
        return 0
    end
    set -g -a old_versions $versions[1]
    bump_literal_file $file $versions[1]
end

set -g dry_run 0
set -g keep_pkgrel 0
set -g new_version ""
set -g only_patterns
set -g skip_patterns
set -g changed 0
set -g old_versions

while test (count $argv) -gt 0
    switch $argv[1]
        case -n --dry-run
            set -g dry_run 1
            set -e argv[1]
        case --keep-pkgrel
            set -g keep_pkgrel 1
            set -e argv[1]
        case --skip
            if test (count $argv) -lt 2
                printf 'error: --skip needs an argument\n' >&2
                exit 2
            end
            set -g -a skip_patterns "$argv[2]"
            set -e argv[1]
            set -e argv[1]
        case --only
            if test (count $argv) -lt 2
                printf 'error: --only needs an argument\n' >&2
                exit 2
            end
            set -g -a only_patterns "$argv[2]"
            set -e argv[1]
            set -e argv[1]
        case -h --help
            usage
            exit 0
        case '-*'
            printf "error: unknown option '%s'\n" $argv[1] >&2
            usage >&2
            exit 2
        case '*'
            if test -n "$new_version"
                printf "error: unexpected extra argument '%s'\n" $argv[1] >&2
                exit 2
            end
            set -g new_version $argv[1]
            set -e argv[1]
    end
end

if test -z "$new_version"
    printf 'error: missing <new-version>\n' >&2
    printf 'usage: scripts/bump-version.fish <new-version> [--dry-run] [--keep-pkgrel]\n' >&2
    exit 2
end

if string match -q -r -- '^v[0-9]' "$new_version"
    printf "error: omit the leading 'v' from the version (use %s)\n" (string sub -s 2 -- "$new_version") >&2
    exit 2
end

# Pacman pkgver must not contain '-', so pre-release versions are rejected.
if not string match -q -r -- '^[0-9]+\.[0-9]+\.[0-9]+(\+[0-9A-Za-z.]+)?$' "$new_version"
    printf "error: '%s' is not a valid version (expected X.Y.Z or X.Y.Z+build)\n" "$new_version" >&2
    exit 2
end

set -l script_path (status --current-filename)
set -l script_dir (cd -- (dirname -- $script_path); and pwd)
if test -z "$script_dir"
    fail "cannot determine script directory"
end
set -l repo_root (cd -- "$script_dir/.."; and pwd)
cd -- $repo_root; or fail "cannot enter repository root"

if not test -f PKGBUILD; or not test -f compositor/build.zig.zon
    fail "not an Aqueous checkout: expected PKGBUILD and compositor/build.zig.zon"
end
if not test -d packaging/arch; or not test -d packaging/devario
    fail "not an Aqueous checkout: missing packaging/arch or packaging/devario"
end

set -l zon_files (find . -type f -name build.zig.zon -not -path './.git/*' -not -path './.zig-cache/*' -not -path '*/.deps/*' -not -path '*/zig-pkg/*' -not -path '*/zig-out/*' | sed 's|^\./||' | sort)

set -l pkgbuild_files PKGBUILD PKGBUILD-bin
for file in (find packaging/arch packaging/devario -type f -name PKGBUILD | sort)
    set -a pkgbuild_files $file
end

set -l srcinfo_files .SRCINFO
for file in (find packaging/arch packaging/devario -type f -name .SRCINFO | sort)
    set -a srcinfo_files $file
end

set -l schema_file settingsApplication/src/backend/schema.zig
set -l nix_file nix/core.nix
set -l test_files \
    settingsApplication/tests/backend/test-config.sh \
    settingsApplication/tests/backend/test-display-mutations.py \
    settingsApplication/tests/backend/test-dms.py \
    settingsApplication/tests/backend/test-protected-collections.py \
    settingsApplication/tests/backend/test-rotation.py

if test $dry_run -eq 1
    printf 'Bumping Aqueous to %s (dry run)\n\n' $new_version
else
    printf 'Bumping Aqueous to %s\n\n' $new_version
end

printf 'zig packages:\n'
for file in $zon_files
    set -l rel $file
    if not selected $rel
        printf '  skip  %s\n' $rel
        continue
    end
    set -l old (zon_version $rel)
    if test -z "$old"
        printf '  warn  %s: no .version field found, skipping\n' $rel >&2
        continue
    end
    set -g -a old_versions $old
    if test "$old" = "$new_version"
        printf '  ok    %s (already %s)\n' $rel $new_version
        continue
    end
    if test $dry_run -eq 0
        sed -i -E "s|^([[:space:]]*\.version = \")[^\"]*(\")|\1$new_version\2|" -- $rel
        or fail "failed to update $rel"
    end
    printf '  bump  %-44s %s -> %s\n' $rel $old $new_version
    set -g changed (math $changed + 1)
end
printf '\n'

printf 'source version files:\n'
bump_extracted_file $schema_file 's/^pub const helper_version = "([^"]*)";/\1/p'
bump_extracted_file $nix_file 's/^[[:space:]]*version \? "([^"]*)".*/\1/p'
for file in $test_files
    bump_test_file $file
end
printf '\n'

printf 'pkgbuilds:\n'
for file in $pkgbuild_files
    set -l rel $file
    if not selected $rel
        printf '  skip  %s\n' $rel
        continue
    end
    set -l old (pkgbuild_field $rel pkgver)
    if test -z "$old"
        printf '  warn  %s: no pkgver found, skipping\n' $rel >&2
        continue
    end
    set -g -a old_versions $old
    set -l old_rel (pkgbuild_field $rel pkgrel)
    set -l baseline (pkgbuild_baseline $rel)
    set -l template_version (pkgbuild_template_version $rel)
    set -l notes

    if test "$old" != "$new_version"
        set -a notes "pkgver $old -> $new_version"
    end
    if test $keep_pkgrel -eq 0; and test -n "$old_rel"; and test "$old_rel" != 1
        set -a notes "pkgrel $old_rel -> 1"
    end
    if test -n "$baseline"; and test "$baseline" != "$new_version"
        set -a notes "pkgver() baseline $baseline -> $new_version"
    end
    if test -n "$template_version"; and test "$template_version" != "$new_version"
        set -a notes "release template v$template_version -> v$new_version"
    end

    if test (count $notes) -eq 0
        printf '  ok    %s (already %s)\n' $rel $new_version
        continue
    end

    if test $dry_run -eq 0
        sed -i -E "s|^pkgver=.*|pkgver=$new_version|" -- $rel
        or fail "failed to update $rel"
        if test $keep_pkgrel -eq 0
            sed -i -E 's|^pkgrel=.*|pkgrel=1|' -- $rel
            or fail "failed to update $rel"
        end
        if test -n "$baseline"; and test "$baseline" != "$new_version"
            set -l baseline_re (string escape --style=regex -- $baseline)
            sed -i -E "s|version=\"$baseline_re\.r|version=\"$new_version.r|" -- $rel
            or fail "failed to update $rel"
        end
        if test -n "$template_version"; and test "$template_version" != "$new_version"
            sed -i -E "s|Release template: publish v[^ ]+ component|Release template: publish v$new_version component|" -- $rel
            or fail "failed to update $rel"
        end
    end
    printf '  bump  %-44s %s\n' $rel (string join ', ' -- $notes)
    set -g changed (math $changed + 1)
end
printf '\n'

printf '.SRCINFO:\n'
for file in $srcinfo_files
    set -l rel $file
    if not selected $rel
        printf '  skip  %s\n' $rel
        continue
    end
    set -l old (srcinfo_field $rel pkgver)
    if test -z "$old"
        printf '  warn  %s: no pkgver found, skipping\n' $rel >&2
        continue
    end
    set -g -a old_versions $old
    set -l old_rel (srcinfo_field $rel pkgrel)
    set -l desired_rel ""
    if test $keep_pkgrel -eq 1
        set -l associated_pkgbuild (dirname -- $rel)/PKGBUILD
        if test -f $associated_pkgbuild
            set -l build_rel (pkgbuild_field $associated_pkgbuild pkgrel)
            if test -n "$build_rel"
                set desired_rel $build_rel
            end
        end
        if test -z "$desired_rel"; and test -n "$old_rel"
            set desired_rel $old_rel
        end
    else
        set desired_rel 1
    end
    set -l notes
    if test "$old" != "$new_version"
        set -a notes "pkgver $old -> $new_version"
    end
    if test -n "$desired_rel"; and test -n "$old_rel"; and test "$old_rel" != "$desired_rel"
        set -a notes "pkgrel $old_rel -> $desired_rel"
    end
    if test (count $notes) -eq 0
        printf '  ok    %s (already %s)\n' $rel $new_version
        continue
    end
    if test $dry_run -eq 0
        set -l old_re (string escape --style=regex -- $old)
        set -l new_re (string escape --style=regex -- $new_version)
        sed -i -E "s|#tag=v$old_re|#tag=v$new_version|g" -- $rel
        or fail "failed to update $rel"
        sed -i -E "s|\\b$old_re\\b|$new_version|g" -- $rel
        or fail "failed to update $rel"
        if test -n "$desired_rel"
            sed -i -E "s|^([[:space:]]*)pkgrel = .*|\\1pkgrel = $desired_rel|" -- $rel
            or fail "failed to update $rel"
            sed -i -E "s|$new_re-[0-9]+|$new_version-$desired_rel|g" -- $rel
            or fail "failed to update $rel"
        end
    end
    printf '  bump  %-44s %s\n' $rel (string join ', ' -- $notes)
    set -g changed (math $changed + 1)
end

if test (count $old_versions) -gt 0
    set -l unique (printf '%s\n' $old_versions | sort -u)
    if test (count $unique) -gt 1
        printf '\nNote: files were at different versions before this bump:\n'
        printf '  %s\n' (string join ' ' -- $unique)
    end
end

if test $dry_run -eq 1
    printf '\nDry run complete: %d file(s) would change, nothing was modified.\n' $changed
else
    printf '\nBumped %d file(s) to %s.\n' $changed $new_version
end

if test $dry_run -eq 0; and test $changed -gt 0
    printf '\nReminders:\n'
    printf '  * Review and update prose release notes in README.md and packaging/devario/README.md.\n'
    printf '  * Publish the v%s tag before building the stable recipes.\n' $new_version
    printf '  * Validate metadata with: python3 packaging/tests/test-arch-pearl-desktop.py\n'
end
