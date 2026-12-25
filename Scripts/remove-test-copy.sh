#!/bin/zsh
# Stops one test copy of WorkFlow if it still runs, then deletes what macOS keeps
# for it: its settings, folders, caches and saved windows. Scripts/test.sh runs it
# after every run. Run it yourself after using a copy you built under another
# identifier:
#   ./Scripts/remove-test-copy.sh com.picturesuo.WorkFlow.fmtest.run123
set -euo pipefail

id=${1:-}
if [[ ! $id =~ '^com\.picturesuo\.WorkFlow\.fmtest\.[A-Za-z0-9.]*[A-Za-z0-9]$' ]]; then
    print -u2 -r -- "remove-test-copy: \"$id\" is not a test copy (com.picturesuo.WorkFlow.fmtest.<name>)"
    exit 2
fi

# A stopped xcodebuild can leave the copy running, and that would write it all again.
for copy in $(lsappinfo find bundleid=$id | grep -o 'ASN:0x[0-9a-f]*-0x[0-9a-f]*'); do
    pid=$(lsappinfo info -only pid $copy)
    kill -KILL ${pid#*=} 2>/dev/null || true
done

# The second pattern is the tests' own settings, named by testSuiteName(_:).
for settings in ~/Library/Preferences/$id(|.*).plist(N); do
    # macOS holds a changed settings file back for up to 12 seconds, so one that
    # is only deleted returns. `defaults delete` makes it write the file first.
    defaults delete "${settings:t:r}" 2>/dev/null || true
    rm -f -- "$settings"
done

rm -rf -- ~/Library/{'Application Support',Caches,HTTPStorages}/$id ~/Library/HTTPStorages/$id.binarycookies \
    "$(getconf DARWIN_USER_TEMP_DIR)$id.savedState" "$(getconf DARWIN_USER_CACHE_DIR)$id"
