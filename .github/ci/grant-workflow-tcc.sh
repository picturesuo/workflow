#!/bin/bash
# Temporary-branch only: grants the just-built WorkFlow Microphone and
# Accessibility on a GitHub-hosted runner (SIP off, TCC databases writable),
# so the app shows its main window instead of its permission screen.
set -euo pipefail
app=$(find build-ui/Build/Products/Debug -maxdepth 1 -name 'WorkFlow.app' | head -1)
test -n "$app"
codesign -d -r- "$app" 2>&1 | sed -n 's/^\(# \)\{0,1\}designated => //p' > /tmp/wf-req.txt
cat /tmp/wf-req.txt
csreq -r /tmp/wf-req.txt -b /tmp/wf-req.bin
hex=$(xxd -p /tmp/wf-req.bin | tr -d '\n')
now=$(date +%s)
user_db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
system_db="/Library/Application Support/com.apple.TCC/TCC.db"
row() {
  echo "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags, last_modified) VALUES ('$1', 'com.picturesuo.WorkFlow', 0, 2, 4, 1, X'$hex', 0, $now);"
}
sqlite3 "$user_db" "$(row kTCCServiceMicrophone)"
sudo sqlite3 "$system_db" "$(row kTCCServiceAccessibility) $(row kTCCServiceMicrophone)"
sqlite3 "$user_db" "SELECT service, client, auth_value FROM access WHERE client = 'com.picturesuo.WorkFlow';"
sudo sqlite3 "$system_db" "SELECT service, client, auth_value FROM access WHERE client = 'com.picturesuo.WorkFlow';"
