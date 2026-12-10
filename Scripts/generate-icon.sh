#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
repo_root=${script_dir:h}
artwork_png="$repo_root/Resources/WorkFlowRibbonW.png"
destination_icns="$repo_root/OpenSuperWhisper/AppIcon.icns"
preview_png="$repo_root/docs/chat-icon.png"
tray_pdf="$repo_root/OpenSuperWhisper/tray_icon.pdf"

for command_name in swift iconutil; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "Missing required macOS tool: $command_name" >&2
        exit 1
    fi
done

temporary_dir=$(mktemp -d)
trap 'rm -rf "$temporary_dir"' EXIT

iconset="$temporary_dir/AppIcon.iconset"
swift "$script_dir/WorkFlowIcon.swift" "$artwork_png" "$iconset" "$preview_png" "$tray_pdf"
iconutil -c icns "$iconset" -o "$destination_icns"

echo "Generated $destination_icns"
echo "Generated $preview_png"
echo "Generated $tray_pdf"
