#!/bin/bash
# Builds the launch site from site/ into the given folder for GitHub Pages.
# Usage: Scripts/build-site.sh OUTPUT_DIR HAS_RELEASE HAS_SPONSORS [DOWNLOAD_URL]
# Each flag is "true" or "false". The page ships with placeholders between
# <!-- name:start --> and <!-- name:end --> markers, and a true flag swaps in
# Scripts/site-blocks/name.html, so the page never offers a download, a
# Homebrew cask or a sponsor page that does not exist yet.
# DOWNLOAD_URL is the latest release's zip, so Download starts the download in
# one click; without it the buttons open the latest release's page instead.
set -euo pipefail

output_dir=${1:?output folder}
has_release=${2:?true or false}
has_sponsors=${3:?true or false}
download_url=${4:-https://github.com/picturesuo/workflow/releases/latest}
repo_root=$(cd "$(dirname "$0")/.." && pwd)

for flag in "$has_release" "$has_sponsors"; do
  if [[ "$flag" != "true" && "$flag" != "false" ]]; then
    echo "HAS_RELEASE and HAS_SPONSORS must be true or false" >&2
    exit 1
  fi
done

rm -rf "$output_dir"
mkdir -p "$output_dir"
cp -R "$repo_root/site/." "$output_dir/"

swap() {
  local name=$1
  BLOCK_FILE="$repo_root/Scripts/site-blocks/$name.html" BLOCK_NAME="$name" perl -0pi -e '
    open my $fh, "<", $ENV{BLOCK_FILE} or die "missing $ENV{BLOCK_FILE}";
    local $/; my $block = <$fh>; $block =~ s/\s+\z//;
    my $n = $ENV{BLOCK_NAME};
    s/(<!-- \Q$n\E:start -->).*?(\s*<!-- \Q$n\E:end -->)/$1\n        $block$2/s
      or die "no $n markers";
  ' "$output_dir/index.html"
}

if [[ "$has_release" == "true" ]]; then
  swap header
  swap download
  swap install
  DOWNLOAD_URL="$download_url" perl -pi -e 's/__DOWNLOAD_URL__/$ENV{DOWNLOAD_URL}/g' "$output_dir/index.html"
fi
if [[ "$has_sponsors" == "true" ]]; then
  swap sponsor
fi
