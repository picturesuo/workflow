#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
repo_root=${script_dir:h}
source_app="$repo_root/build/Build/Products/Release/WorkFlow.app"
destination_app="/Applications/WorkFlow.app"
previous_app="/Applications/Chat.app"
legacy_app="/Applications/GlowScribe.app"
entitlements_file="$repo_root/OpenSuperWhisper/OpenSuperWhisper.entitlements"
macos_major=${$(sw_vers -productVersion)%%.*}

if [[ "$(uname -m)" != "arm64" ]]; then
    echo "WorkFlow currently supports Apple Silicon Macs only." >&2
    exit 1
fi

if (( macos_major < 14 )); then
    echo "WorkFlow requires macOS 14 or newer." >&2
    exit 1
fi

app_executables=(
    "$destination_app/Contents/MacOS/WorkFlow"
    "$previous_app/Contents/MacOS/Chat"
    "$legacy_app/Contents/MacOS/GlowScribe"
)

# Replacing the app ends it, and a recording with it. An app that records has
# a WAV open for writing in its temp_recordings folder.
refuse_while_recording() {
    local executable pid
    for executable in "${app_executables[@]}"; do
        for pid in $(pgrep -f -x "$executable" || true); do
            if /usr/sbin/lsof -a -p "$pid" -d 0-9999 2>/dev/null \
                | awk '$4 ~ /^[0-9]+[uw]/ && /\/temp_recordings\/.*\.wav$/ { found = 1 } END { exit !found }'; then
                echo "${executable:t} is recording. Stop the recording, then run this again." >&2
                exit 1
            fi
        done
    done
}
refuse_while_recording

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "xcodebuild is missing. Install Xcode, then run this again." >&2
    exit 1
fi

signing_identity=${WORKFLOW_SIGNING_IDENTITY:-${CHAT_SIGNING_IDENTITY:-}}
identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
if [[ -z "$signing_identity" ]]; then
    signing_identity=$(print -r -- "$identities" \
        | sed -nE '/"(Apple Development|Developer ID Application|Apple Distribution|Mac Developer):/ {
            s/^[[:space:]]*[0-9]+\) ([A-F0-9]+) .*/\1/p
            q
        }')
fi

# A previously working install may use a locally trusted certificate whose
# name does not mimic an Apple certificate. Reusing that exact signer and the
# existing signing identity keeps the replacement trusted by macOS.
reuses_previous_identity=false
signing_sources=("$destination_app" "$previous_app")
if [[ -z "$signing_identity" ]]; then
    for signing_source in "${signing_sources[@]}"; do
        [[ -d "$signing_source" ]] || continue
        previous_authority=$(codesign -dv --verbose=4 "$signing_source" 2>&1 \
            | sed -n 's/^Authority=//p' | head -n 1)
        [[ -n "$previous_authority" ]] || continue
        previous_identity_line=$(print -r -- "$identities" | grep -F -- "\"$previous_authority\"" || true)
        signing_identity=$(print -r -- "$previous_identity_line" \
            | sed -nE 's/^[[:space:]]*[0-9]+\) ([A-F0-9]+) .*/\1/p')
        if [[ -n "$signing_identity" ]]; then
            reuses_previous_identity=true
            break
        fi
    done
fi

# Tahoe silently refuses microphone prompts for ad-hoc or locally self-signed
# apps. Stop before replacing a working install with an app that cannot record.
if (( macos_major >= 26 )); then
    identity_line=$(print -r -- "$identities" | grep -F "$signing_identity" || true)
    if [[ -z "$signing_identity" \
        || ( ! "$identity_line" =~ '"(Apple Development|Developer ID Application|Apple Distribution|Mac Developer):' \
            && "$reuses_previous_identity" != true ) ]]; then
        echo "WorkFlow needs an Apple-issued code-signing identity on macOS 26 or later." >&2
        echo "Open Xcode > Settings > Accounts, add your Apple Account, and create an Apple Development certificate." >&2
        echo "Then rerun this installer (or set WORKFLOW_SIGNING_IDENTITY explicitly)." >&2
        exit 1
    fi
fi

cd "$repo_root"
WORKFLOW_BUILD_CONFIGURATION=Release ./run.sh build

if [[ ! -d "$source_app" ]]; then
    echo "Build succeeded but WorkFlow.app was not found." >&2
    exit 1
fi

# A shipped build must not carry LLVM code-coverage instrumentation
# (counters on every code region and a .profraw write at exit).
for tool in otool od; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Cannot check the build for coverage instrumentation: $tool is missing." >&2
        exit 1
    fi
done
for candidate in "$source_app"/**/*(ND.); do
    header=$(od -An -tx1 -N8 -- "$candidate" | tr -d ' \n')
    case "${header[1,8]}" in
        feedface|feedfacf|cefaedfe|cffaedfe) ;;
        cafebabe|cafebabf)
            # A fat Mach-O lists a handful of architectures here; a Java
            # class file has its version (45 or more) in the same bytes.
            if (( ${#header} < 16 || 16#${header[9,16]} > 30 )); then continue; fi
            ;;
        *) continue ;;
    esac
    if ! load_commands=$(otool -l "$candidate" 2>&1); then
        echo "Cannot inspect $candidate for coverage instrumentation." >&2
        exit 1
    fi
    if [[ "$load_commands" == *"sectname __llvm_prf_cnts"* ]]; then
        echo "Release build is instrumented for code coverage: $candidate" >&2
        exit 1
    fi
done

install_stage=$(mktemp -d /tmp/workflow-install.XXXXXX)
cleanup() {
    if [[ "$install_stage" == /tmp/workflow-install.* && -d "$install_stage" ]]; then
        rm -rf -- "$install_stage"
    fi
}
trap cleanup EXIT

staged_app="$install_stage/WorkFlow.app"
ditto "$source_app" "$staged_app"
xattr -cr "$staged_app"

if [[ -z "$signing_identity" ]]; then
    signing_identity="-"
fi

# Sign nested code first, then the app itself with the permissions macOS uses
# to identify microphone, Accessibility, and Input Monitoring grants.
codesign --force --deep --sign "$signing_identity" --timestamp=none --options runtime \
    "$staged_app"
codesign --force --sign "$signing_identity" --timestamp=none --options runtime \
    --entitlements "$entitlements_file" "$staged_app"
codesign --verify --deep --strict "$staged_app"

# A recording may have started during the build.
refuse_while_recording
for executable in "${app_executables[@]}"; do
    pkill -f -x "$executable" 2>/dev/null || true
done

old_apps=("$destination_app" "$previous_app" "$legacy_app")
for old_app in "${old_apps[@]}"; do
    if [[ -d "$old_app" ]]; then
        old_name=${old_app:t:r}
        legacy_archive="$HOME/.Trash/$old_name-$(date +%Y%m%d-%H%M%S).app"
        mv "$old_app" "$legacy_archive"
        echo "Moved the previous app to $legacy_archive"
    fi
done

ditto "$staged_app" "$destination_app"
codesign --verify --deep --strict "$destination_app"

echo "Installed $destination_app (signing identity: $signing_identity)"
