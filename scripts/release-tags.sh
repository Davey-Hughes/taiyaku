#!/bin/sh
# Prints the image tags a release takes, one a line: its version, then `X.Y` and `latest` where it is
# the newest release of each. scripts/release-tags.test.mjs holds the cases.
#
#   git ls-remote --tags --refs origin 'v*' | sed 's|.*refs/tags/||' | scripts/release-tags.sh <tag>
#
# The repository's other tags decide, not the order in which builds finish, so building an old release
# again, or a patch of an older series, moves no tag that a newer release holds.
set -eu

number='(0|[1-9][0-9]*)'
release="v${number}[.]${number}[.]${number}"
tag=${1-}

# Matched whole: grep reads lines, and would pass a tag that holds a good one among others.
case "$tag" in
  *[!0-9A-Za-z.-]*) valid= ;;
  *) valid=$(printf '%s\n' "$tag" | grep -Ex "$release(-[0-9A-Za-z.-]*[0-9A-Za-z])?" || true) ;;
esac
if [ -z "$valid" ]; then
  echo "release-tags: '$tag' is not a release tag, such as v1.2.3 or v1.2.3-rc1" >&2
  exit 1
fi

version=${tag#v}
echo "$version"
case "$version" in *-*) exit 0 ;; esac

# awk compares the fields as numbers, so 1.10.0 is newer than 1.9.0.
grep -Ex "$release" | sed 's/^v//' | awk -F. -v version="$version" '
  BEGIN { split(version, own); series = newest = 1 }
  $1 == own[1] && $2 == own[2] && $3 > own[3] { series = newest = 0 }
  $1 > own[1] || ($1 == own[1] && $2 > own[2]) { newest = 0 }
  END {
    if (series) print own[1] "." own[2]
    if (newest) print "latest"
  }'
