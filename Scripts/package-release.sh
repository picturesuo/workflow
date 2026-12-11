#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
repo_root=${script_dir:h}
version=${1:-}
release_mode=${WORKFLOW_RELEASE_MODE:-notarized}
signing_identity=${WORKFLOW_SIGNING_IDENTITY:-${CHAT_SIGNING_IDENTITY:-}}
notary_profile=${WORKFLOW_NOTARY_PROFILE:-${CHAT_NOTARY_PROFILE:-}}

# Self-signed releases are signed only with WorkFlow's own certificate.
# macOS ties Microphone, Accessibility and Input Monitoring grants to the
# signing certificate, so signing with any other one, or a recreated one with
# the same name, makes every user grant them again. This is that
# certificate's SHA-1 fingerprint.
workflow_release_certificate_sha1=055ECD7C866DA12C6561B5A90B95BE683B24FF84
default_self_signed_identity="WorkFlow Local Development Code Signing"

usage() {
    echo "Usage: WORKFLOW_SIGNING_IDENTITY='Developer ID Application: …' WORKFLOW_NOTARY_PROFILE=… $0 VERSION" >&2
    echo "   or: WORKFLOW_RELEASE_MODE=self-signed $0 VERSION" >&2
}

if [[ -z "$version" ]]; then
    usage
    exit 1
fi

case "$release_mode" in
    notarized)
        if [[ -z "$signing_identity" || -z "$notary_profile" ]]; then
            echo "WORKFLOW_SIGNING_IDENTITY and WORKFLOW_NOTARY_PROFILE are required." >&2
            exit 1
        fi
        identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
        identity_line=$(print -r -- "$identities" | grep -F -- "$signing_identity" || true)
        if [[ "$identity_line" != *"Developer ID Application:"* ]]; then
            echo "Public releases require a Developer ID Application certificate." >&2
            exit 1
        fi
        codesign_identity=$signing_identity
        ;;
    self-signed)
        signing_identity=${signing_identity:-$default_self_signed_identity}
        # Only a throwaway check build, such as CI's, pins a different certificate.
        pinned_sha1=${(U)${WORKFLOW_SELF_SIGNED_CERTIFICATE_SHA1:-$workflow_release_certificate_sha1}}
        # Without -v: the certificate is self-made, so a Mac that never chose
        # to trust it still lists it here and can sign with it.
        identities=$(security find-identity -p codesigning 2>/dev/null || true)
        identity_line=$(print -r -- "$identities" \
            | grep -F -- " $pinned_sha1 " | grep -F -- "\"$signing_identity\"" | head -n 1 || true)
        if [[ -z "$identity_line" ]]; then
            echo "\"$signing_identity\" with fingerprint $pinned_sha1 is not in this Mac's keychains." >&2
            echo "Self-signed releases must be signed with WorkFlow's own release certificate; see docs/RELEASING.md." >&2
            exit 1
        fi
        # Signing by fingerprint keeps another certificate with the same name
        # from being picked.
        codesign_identity=$pinned_sha1
        ;;
    *)
        echo "WORKFLOW_RELEASE_MODE must be notarized or self-signed, not $release_mode." >&2
        exit 1
        ;;
esac

cd "$repo_root"
WORKFLOW_BUILD_CONFIGURATION=Release ./run.sh build

source_app="$repo_root/build/Build/Products/Release/WorkFlow.app"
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

# The MIT and Apache-2.0 licenses of WorkFlow and the code it bundles require
# their notices to travel with every copy of the app.
for notice_file in LICENSE NOTICE; do
    if ! cmp -s -- "$repo_root/$notice_file" "$source_app/Contents/Resources/$notice_file"; then
        echo "WorkFlow.app must contain this repository's $notice_file in Contents/Resources." >&2
        exit 1
    fi
done

app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_app/Contents/Info.plist")
if [[ "$app_version" != "$version" ]]; then
    echo "Requested release $version does not match app version $app_version." >&2
    exit 1
fi

release_stage=$(mktemp -d /tmp/workflow-release.XXXXXX)
cleanup() {
    if [[ "$release_stage" == /tmp/workflow-release.* && -d "$release_stage" ]]; then
        rm -rf -- "$release_stage"
    fi
}
trap cleanup EXIT

staged_app="$release_stage/WorkFlow.app"
submission_zip="$release_stage/WorkFlow-$version-submission.zip"
output_dir="$repo_root/dist"
output_zip="$output_dir/WorkFlow-$version-macOS-arm64.zip"

ditto "$source_app" "$staged_app"
xattr -cr "$staged_app"
codesign --force --deep --options runtime --timestamp \
    --entitlements "$repo_root/OpenSuperWhisper/OpenSuperWhisper.entitlements" \
    --sign "$codesign_identity" "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"

if [[ "$release_mode" == notarized ]]; then
    ditto -c -k --keepParent "$staged_app" "$submission_zip"
    xcrun notarytool submit "$submission_zip" --keychain-profile "$notary_profile" --wait
    xcrun stapler staple "$staged_app"
    xcrun stapler validate "$staged_app"
    spctl --assess --type execute --verbose=4 "$staged_app"
else
    requirement=$(codesign -d -r- "$staged_app" 2>&1)
    if [[ "${(L)requirement}" != *"h\"${(L)pinned_sha1}\""* ]]; then
        echo "The signed app's designated requirement does not name WorkFlow's release certificate:" >&2
        print -r -- "$requirement" >&2
        exit 1
    fi
fi

mkdir -p "$output_dir"
rm -f -- "$output_zip"
ditto -c -k --keepParent "$staged_app" "$output_zip"

archive_sha256=$(shasum -a 256 "$output_zip" | awk '{print $1}')
output_cask="$output_dir/workflow.rb"
sed -e "s/@VERSION@/$version/g" -e "s/@SHA256@/$archive_sha256/g" \
    "$script_dir/homebrew/workflow.rb.in" > "$output_cask"

if [[ "$release_mode" == notarized ]]; then
    echo "Created notarized release: $output_zip"
else
    echo "Created self-signed release (not notarized): $output_zip"
fi
echo "Homebrew cask for picturesuo/homebrew-tap: $output_cask"
