#!/bin/zsh
# Runs every app test except the ones named below. Build Check runs it on every
# pull request and every push to master. Run ./run.sh build first: the tests
# link libraries it makes. To run only some, name each Class or
# Class/testCase, such as ./Scripts/test.sh AutoTrialTests RecordControlTests.
set -euo pipefail

cd "${0:A:h:h}"

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# These take over the Mac they run on, so they run only by name, by hand.
left_out=(
    # Opens TextEdit and types into it.
    ClipboardUtilPasteIntegrationTests
    # Switch the keyboard layout.
    ClipboardUtilKeyboardLayoutTests
    KeyboardLayoutProviderTests
    # Shows the capsule on screen.
    IndicatorWindowGeometryTests/testWindowKeepsPanelSizeAfterPresent
    # Overwrites the system clipboard.
    ClipboardRestoreTests/testMissingTargetDoesNotRedirectPasteAndKeepsTranscriptOnClipboard
)

if (( $# )); then
    selection=(-only-testing:OpenSuperWhisperTests/${^@})
else
    selection=(-only-testing:OpenSuperWhisperTests -skip-testing:OpenSuperWhisperTests/${^left_out})
fi

# The test host runs under an identifier of its own for each run, so it never
# reads or changes WorkFlow's preferences or a concurrent run's.
xcodebuild test \
    -scheme OpenSuperWhisper \
    -derivedDataPath build \
    -destination 'platform=macOS,arch=arm64' \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    -clonedSourcePackagesDirPath SourcePackages \
    CODE_SIGNING_ALLOWED=NO \
    PRODUCT_BUNDLE_IDENTIFIER="com.picturesuo.WorkFlow.fmtest.run$$" \
    "${selection[@]}"
