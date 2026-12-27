#!/bin/zsh
# Runs every app test except the ones named below. Build Check runs it on every
# pull request and every push to master. To run only some, name each Class or
# Class/testCase, such as ./Scripts/test.sh AutoTrialTests RecordControlTests.
# --left-out runs only the ones named below: Build Check does, on a Mac nobody
# is using, where it first lets WF_TEST_HOST paste into other apps.
set -euo pipefail

cd "${0:A:h:h}"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# These take over the Mac they run on, so each runs only when named exactly as
# here or with --left-out.
left_out=(
    # Opens TextEdit and pastes into it. Runs only in Build Check.
    ClipboardUtilPasteIntegrationTests
    # Opens TextEdit and types into it. Runs only in Build Check.
    RetypeWatchTextEditTests
    # Switches the keyboard layout.
    ClipboardUtilKeyboardLayoutTests
    # Shows the capsule on screen.
    IndicatorWindowGeometryTests/testWindowKeepsPanelSizeAfterPresent
    # Overwrites the system clipboard.
    ClipboardRestoreTests/testMissingTargetDoesNotRedirectPasteAndKeepsTranscriptOnClipboard
)

if [[ "$*" == --left-out ]]; then
    set -- $left_out
fi

selection=(-only-testing:OpenSuperWhisperTests)
if (( $# )); then
    selection=(-only-testing:OpenSuperWhisperTests/${^@})
fi
selection+=(-skip-testing:OpenSuperWhisperTests/${^${left_out:|argv}})

# The test host runs under an identifier of its own for each run, so it never
# reads or changes WorkFlow's preferences or a concurrent run's. WF_TEST_HOST
# sets that identifier ahead of the run.
copy="${WF_TEST_HOST:-com.picturesuo.WorkFlow.fmtest.run$$}"
trap './Scripts/remove-test-copy.sh "$copy"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

xcodebuild test \
    -scheme OpenSuperWhisper \
    -derivedDataPath build \
    -destination 'platform=macOS,arch=arm64' \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    -clonedSourcePackagesDirPath SourcePackages \
    CODE_SIGNING_ALLOWED=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$copy" \
    "${selection[@]}"
