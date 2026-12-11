#!/bin/bash
# Builds the launch site from site/ into the given folder for GitHub Pages.
# Usage: Scripts/build-site.sh OUTPUT_DIR HAS_RELEASE
# HAS_RELEASE is "true" once the repository has a published release; the
# Download button then links to releases/latest instead of reading Coming soon,
# and the Homebrew line appears, so the page never offers a download or a
# cask that does not exist yet.
set -euo pipefail

output_dir=${1:?output folder}
has_release=${2:?true or false}
repo_root=$(cd "$(dirname "$0")/.." && pwd)

rm -rf "$output_dir"
mkdir -p "$output_dir"
cp -R "$repo_root/site/." "$output_dir/"

if [[ "$has_release" == "true" ]]; then
  release_block='<a class="dl" href="https://github.com/picturesuo/workflow/releases/latest">Download for Mac</a>
      <p class="meta">Free · macOS 14 or later · Apple silicon</p>
      <div class="brew">
        <code id="brew-line">brew install --cask picturesuo/tap/workflow</code>
        <button type="button" id="copy" data-copy="brew-line">Copy</button>
      </div>'
  RELEASE_BLOCK="$release_block" perl -0pi -e \
    's/(<!-- download:start -->).*?(<!-- download:end -->)/$1\n      $ENV{RELEASE_BLOCK}\n      $2/s' \
    "$output_dir/index.html"
  grep -q 'releases/latest' "$output_dir/index.html"
elif [[ "$has_release" != "false" ]]; then
  echo "HAS_RELEASE must be true or false" >&2
  exit 1
fi
