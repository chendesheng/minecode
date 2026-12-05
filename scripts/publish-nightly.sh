#!/usr/bin/env bash
# Publish the verified release archives from a main build. The workflow's
# publish concurrency group serializes updates to this rolling release.
set -euo pipefail
: "${GITHUB_SHA:?}" "${GITHUB_REPOSITORY:?}"
tag=nightly
title="Main build $GITHUB_SHA"
notes="Development build from main commit $GITHUB_SHA. Contains platform archives and their SHA-256 checksums."
files=(dist/*)

# Compare commit ancestry, not build completion or commit timestamps.
# ls-remote failures must not be mistaken for a missing tag.
ref=$(git ls-remote origin "refs/tags/$tag")
previous=${ref%%$'\t'*}
if [[ -n "$previous" && "$previous" != "$GITHUB_SHA" ]]; then
    status=$(gh api "repos/$GITHUB_REPOSITORY/compare/$previous...$GITHUB_SHA" --jq .status)
    case "$status" in
        ahead) ;;
        behind) echo "Skipping older build $GITHUB_SHA (nightly is $previous)"; exit 0 ;;
        *) echo "Cannot advance nightly from $previous to $GITHUB_SHA: $status" >&2; exit 1 ;;
    esac
fi

# Keep the current title and its assets usable until all new assets are
# uploaded. On retry of an already-published build do not clobber its assets.
if release=$(gh release view "$tag" --json name,isPrerelease,isDraft,isImmutable,assets 2>&1); then
    jq -e '.isPrerelease and (.isImmutable | not)' <<<"$release" >/dev/null
    names=$(jq -r '.assets[] | select(.state == "uploaded") | .name' <<<"$release")
    complete=true
    for file in "${files[@]}"; do
        if ! grep -Fxq "${file##*/}" <<<"$names"; then complete=false; fi
    done
    if [[ $(jq -r .name <<<"$release") != "$title" || "$complete" != true ]]; then
        gh release upload "$tag" "${files[@]}" --clobber
    fi
else
    if [[ "$release" != "release not found" ]]; then
        printf '%s\n' "$release" >&2
        exit 1
    fi
    # Establish the tag before creating the draft: GitHub must not implicitly
    # create the tag at an unrelated commit or conflict with our leased push.
    if [[ "$previous" != "$GITHUB_SHA" ]]; then
        git push --force-with-lease="refs/tags/$tag:$previous" origin "$GITHUB_SHA:refs/tags/$tag"
        previous=$GITHUB_SHA
    fi
    gh release create "$tag" "${files[@]}" --draft --prerelease --latest=false \
        --title "$title" --notes "$notes" --verify-tag
fi

if [[ "$previous" != "$GITHUB_SHA" ]]; then
    git push --force-with-lease="refs/tags/$tag:$previous" origin "$GITHUB_SHA:refs/tags/$tag"
fi
gh release edit "$tag" --verify-tag --draft=false --prerelease --latest=false \
    --title "$title" --notes "$notes"

# Prune superseded assets only after the release advertises the new commit.
# A failed upload leaves the preceding published build intact.
names=$(gh release view "$tag" --json assets --jq '.assets[].name')
while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    keep=false
    for file in "${files[@]}"; do
        if [[ "${file##*/}" == "$name" ]]; then keep=true; break; fi
    done
    if [[ "$keep" == false ]]; then
        gh release delete-asset "$tag" "$name" --yes
    fi
done <<<"$names"
