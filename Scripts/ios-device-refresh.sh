#!/bin/bash
# Keeps Kanban Code Mobile installed on a paired iPhone: reinstalls it when
# the app is missing, when its provisioning profile ends within RENEW_DAYS
# (FREE_RENEW_DAYS for a free team's 7-day profile), or when the iOS sources
# changed since the last install.
# Run by the LaunchAgent from `make ios-autoinstall`, or by hand with --force
# (which also launches the app) or --build-only (builds and signs, installs
# nothing).
#
# Team: KC_IOS_TEAM, else a paid team Xcode is signed in to, else a free
# personal team. A free team signs io.kanbancode.mobile.dev, since the App ID
# io.kanbancode.mobile belongs to the paid team; KC_IOS_BUNDLE_ID_SUFFIX
# overrides the suffix. Both can be set in ~/.kanban-code/ios-device/config,
# which is sourced, so the LaunchAgent reads them too.
#
# Signed out of Xcode: KC_IOS_ASC_KV=<vault prefix> (laze/prod) signs with the
# paid team through the App Store Connect API key kept in kv under that prefix
# (ASC_KEY_P8, ASC_KEY_ID, ASC_ISSUER_ID). It registers the iPhone and makes
# the profile. The app then is io.kanbancode.mobile, which does not share data
# with a personal team's io.kanbancode.mobile.dev: pair it again.
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
RENEW_DAYS=${RENEW_DAYS:-7}
FREE_RENEW_DAYS=${FREE_RENEW_DAYS:-2}
STATE_DIR="$HOME/.kanban-code/ios-device"
LOG="$HOME/.kanban-code/logs/ios-device-refresh.log"
DERIVED="$REPO/.build/ios-device"
APP="$DERIVED/Build/Products/Debug-iphoneos/KanbanCodeMobile.app"
FORCE=0
BUILD_ONLY=0
[ "${1:-}" = "--force" ] && FORCE=1
[ "${1:-}" = "--build-only" ] && { FORCE=1; BUILD_ONLY=1; }

mkdir -p "$STATE_DIR" "$(dirname "$LOG")"
# shellcheck source=/dev/null
[ -f "$STATE_DIR/config" ] && . "$STATE_DIR/config"
log() { echo "[$(date -u +%FT%TZ)] $*" >>"$LOG"; [ -t 1 ] && echo "$*"; }
notify() { osascript -e "display notification \"$1\" with title \"Kanban Code Mobile\"" >/dev/null 2>&1; }
# The same problem notifies once a day, not on every run.
PROBLEM="$STATE_DIR/last-problem"
notify_problem() {
  if [ "$(cat "$PROBLEM" 2>/dev/null)" = "$1" ] && [ -n "$(find "$PROBLEM" -mmin -1440 2>/dev/null)" ]; then return; fi
  printf '%s' "$1" >"$PROBLEM"
  notify "$1"
}

LOCK="$STATE_DIR/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  # A lock older than an hour is left over from a killed run.
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then rmdir "$LOCK"; mkdir "$LOCK" || exit 0; else exit 0; fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

TMP=$(mktemp -d "$STATE_DIR/run.XXXX")
trap 'rmdir "$LOCK" 2>/dev/null; /bin/rm -r "$TMP"' EXIT

# Paired physical iPhones on USB or on the same Wi-Fi, never simulators or
# the Mac. A Wi-Fi one may be asleep or away; the first call to it below
# tells.
xcrun devicectl list devices --json-output "$TMP/devices.json" >/dev/null 2>&1 || exit 0
DEVICES=$(python3 - "$TMP/devices.json" <<'EOF'
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    c, h = d.get("connectionProperties", {}), d.get("hardwareProperties", {})
    if h.get("platform") == "iOS" and h.get("reality") == "physical" and h.get("deviceType") == "iPhone" \
        and c.get("pairingState") == "paired" and (
        c.get("tunnelState") == "connected" or c.get("transportType") in ("localNetwork", "wired")):
        print(h["udid"])
EOF
)
[ -z "$DEVICES" ] && exit 0

# The development team: KC_IOS_TEAM, else the teams of the accounts Xcode is
# signed in to, a paid one first.
TEAM=${KC_IOS_TEAM:-}
FREE=0
API_KEY=0
defaults export com.apple.dt.Xcode "$TMP/xcode.plist" 2>/dev/null
if [ -n "${KC_IOS_ASC_KV:-}" ] && ! plutil -extract IDEProvisioningTeamByIdentifier json -o - "$TMP/xcode.plist" 2>/dev/null | grep -q teamID; then
  API_KEY=1
  TEAM=${TEAM:-XC2B8QXW6P}
fi
if [ -z "$TEAM" ]; then
  read -r TEAM FREE < <(python3 - "$TMP/xcode.plist" <<'EOF'
import plistlib, sys
try:
    accounts = plistlib.load(open(sys.argv[1], "rb")).get("IDEProvisioningTeamByIdentifier", {})
    teams = [t for ts in accounts.values() for t in ts]
except Exception:
    teams = []
teams.sort(key=lambda t: bool(t.get("isFreeProvisioningTeam")))
if teams:
    print(teams[0]["teamID"], int(bool(teams[0].get("isFreeProvisioningTeam"))))
EOF
)
  TEAM=${TEAM:-}; FREE=${FREE:-0}
fi
if [ -n "${KC_IOS_BUNDLE_ID_SUFFIX+set}" ]; then SUFFIX=$KC_IOS_BUNDLE_ID_SUFFIX
elif [ "$FREE" = 1 ]; then SUFFIX=.dev
else SUFFIX=""; fi
BUNDLE_ID=io.kanbancode.mobile$SUFFIX
[ "$FREE" = 1 ] && RENEW_DAYS=$FREE_RENEW_DAYS

# Signed out of Xcode, a profile on disk that covers a connected iPhone names
# the team and the bundle id, and signs the build until it ends. The app ID
# without a suffix wins over the personal-team one.
SIGNED_IN=1
PROFILE_DEVICES=""
if [ -z "$TEAM" ]; then
  SIGNED_IN=0
  for profile in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.mobileprovision; do
    [ -f "$profile" ] || continue
    security cms -D -i "$profile" >"$TMP/$(basename "$profile").plist" 2>/dev/null
  done
  read -r TEAM BUNDLE_ID FREE PROFILE_DEVICES < <(python3 - "$TMP" "${KC_IOS_BUNDLE_ID_SUFFIX-.dev}" $DEVICES <<'EOF'
import datetime as dt, glob, plistlib, sys
tmp, suffix, devices = sys.argv[1], sys.argv[2], set(sys.argv[3:])
wanted = ["io.kanbancode.mobile"] + (["io.kanbancode.mobile" + suffix] if suffix else [])
found = []
for path in glob.glob(tmp + "/*.mobileprovision.plist"):
    try:
        p = plistlib.load(open(path, "rb"))
        team, bundle = p["Entitlements"]["application-identifier"].split(".", 1)
        covered = devices & set(p.get("ProvisionedDevices", []))
        if bundle in wanted and covered and p["ExpirationDate"] > dt.datetime.now(dt.timezone.utc).replace(tzinfo=None):
            found.append((wanted.index(bundle), -p["ExpirationDate"].timestamp(), team, bundle, int(bool(p.get("LocalProvision"))), covered))
    except Exception:
        pass
if found:
    _, _, team, bundle, free, covered = min(found, key=lambda f: f[:2])
    print(team, bundle, free, ",".join(sorted(covered)))
EOF
)
  if [ -z "$TEAM" ]; then
    log "Xcode is signed out and no profile on disk covers the iPhone; sign in under Xcode > Settings > Apple Accounts"
    notify_problem "Xcode is signed out: sign in under Xcode > Settings > Apple Accounts"
    exit 1
  fi
  SUFFIX=${BUNDLE_ID#io.kanbancode.mobile}
  [ "$FREE" = 1 ] && RENEW_DAYS=$FREE_RENEW_DAYS
fi

# The API key's files live in TMP, which is removed on exit. A vault that asks
# for approval is waited on for four minutes, so a build that a profile on disk
# already covers for longer than RENEW_DAYS does not ask.
AUTH=()
profile_on_disk() { # udid
  local profile
  for profile in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.mobileprovision; do
    security cms -D -i "$profile" 2>/dev/null | python3 -c '
import datetime as dt, plistlib, sys
p = plistlib.loads(sys.stdin.buffer.read())
left = p["ExpirationDate"] - dt.datetime.now(dt.timezone.utc).replace(tzinfo=None)
ok = p["Entitlements"]["application-identifier"] == sys.argv[1] and sys.argv[2] in p.get("ProvisionedDevices", []) \
    and left > dt.timedelta(days=int(sys.argv[3]))
sys.exit(0 if ok else 1)' "$TEAM.$BUNDLE_ID" "$1" "$RENEW_DAYS" 2>/dev/null && return 0
  done
  return 1
}
api_key_auth() {
  [ $API_KEY = 1 ] || return 0
  profile_on_disk "$UDID" && return 0
  local kv k=$KC_IOS_ASC_KV
  kv=$(PATH="$HOME/.local/bin:$PATH" command -v kv) || return 1
  perl -e 'alarm 240; exec @ARGV' "$kv" run "$k/ASC_KEY_P8" "$k/ASC_KEY_ID" "$k/ASC_ISSUER_ID" \
    --reason "Renew the Kanban Code app on the iPhone" -- python3 -c '
import os, sys
get = lambda n: os.environ.get(sys.argv[2] + "/" + n) or os.environ[n]
for name in ("ASC_KEY_P8", "ASC_KEY_ID", "ASC_ISSUER_ID"):
    fd = os.open(os.path.join(sys.argv[1], name), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, get(name).encode()); os.close(fd)
' "$TMP" "$k" >>"$LOG" 2>&1 || return 1
  AUTH=(-authenticationKeyPath "$TMP/ASC_KEY_P8" -authenticationKeyID "$(cat "$TMP/ASC_KEY_ID")"
    -authenticationKeyIssuerID "$(cat "$TMP/ASC_ISSUER_ID")")
}

SOURCES=$(git -C "$REPO" log -1 --format=%H -- Apps/iOS Sources/KanbanCodeRemoteKit LocalPackages/SwiftTerm Package.swift Package.resolved)

built=0
for UDID in $DEVICES; do
  STATE="$STATE_DIR/$UDID.json"
  if [ $SIGNED_IN = 0 ] && [[ ",$PROFILE_DEVICES," != *",$UDID,"* ]]; then continue; fi
  reason=""
  if [ $FORCE = 1 ]; then reason="forced"; fi
  /bin/rm -f "$TMP/apps.json"
  xcrun devicectl device info apps --device "$UDID" --bundle-id "$BUNDLE_ID" --timeout 25 \
    --json-output "$TMP/apps.json" >/dev/null 2>&1 || continue
  if [ -z "$reason" ]; then
    installed=$(python3 -c "import json;print(len(json.load(open('$TMP/apps.json'))['result']['apps']))" 2>/dev/null || echo 0)
    [ "$installed" = "0" ] && reason="not installed"
  fi
  if [ -z "$reason" ] && [ -f "$STATE" ]; then
    reason=$(python3 - "$STATE" "$RENEW_DAYS" "$SOURCES" "$BUNDLE_ID" <<'EOF'
import json, sys, datetime as dt
s = json.load(open(sys.argv[1]))
left = dt.datetime.fromisoformat(s["expires"].replace("Z", "+00:00")) - dt.datetime.now(dt.timezone.utc)
if s.get("bundleId", "io.kanbancode.mobile") != sys.argv[4]:
    print("first install of " + sys.argv[4])
elif left < dt.timedelta(days=int(sys.argv[2])):
    print(f"profile ends {s['expires']}")
elif s.get("sources") != sys.argv[3]:
    print("iOS sources changed")
EOF
)
  elif [ -z "$reason" ]; then
    reason="first install by this job"
  fi
  [ -z "$reason" ] && continue

  # A rebuild cannot renew the profile without an account.
  if [ $SIGNED_IN = 0 ] && [[ "$reason" == "profile ends"* ]]; then
    notify_problem "The iPhone app stops opening soon ($reason): sign in under Xcode > Settings > Apple Accounts"
    continue
  fi
  # A build that failed with the same inputs is tried again after six hours.
  ATTEMPT="$TEAM $BUNDLE_ID $SOURCES $SIGNED_IN $API_KEY"
  if [ $FORCE = 0 ] && [ "$(cat "$STATE_DIR/last-failure" 2>/dev/null)" = "$ATTEMPT" ] \
    && [ -n "$(find "$STATE_DIR/last-failure" -mmin -360 2>/dev/null)" ]; then continue; fi

  log "$UDID: reinstalling $BUNDLE_ID with team $TEAM ($reason)"
  if [ $built = 0 ]; then
    if ! api_key_auth; then
      log "$UDID: no App Store Connect API key from kv ($KC_IOS_ASC_KV); the installed app is left as is"
      printf '%s' "$ATTEMPT" >"$STATE_DIR/last-failure"
      notify_problem "Could not rebuild the app: no App Store Connect API key from kv"
      exit 1
    fi
    (cd "$REPO/Apps/iOS" && xcodegen generate --quiet) >>"$LOG" 2>&1
    if ! COMPILATION_CACHE_ENABLE_CACHING=NO xcodebuild -project "$REPO/Apps/iOS/KanbanCodeMobile.xcodeproj" \
        -scheme KanbanCodeMobile -destination "platform=iOS,id=$UDID" -derivedDataPath "$DERIVED" \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration ${AUTH[@]+"${AUTH[@]}"} \
        DEVELOPMENT_TEAM="$TEAM" KC_BUNDLE_ID_SUFFIX="$SUFFIX" COMPILATION_CACHE_ENABLE_CACHING=NO \
        build >"$TMP/build.log" 2>&1; then
      grep -E 'error' "$TMP/build.log" | grep -v DVTDevice | head -5 >>"$LOG"
      log "$UDID: build failed; the installed app is left as is"
      printf '%s' "$ATTEMPT" >"$STATE_DIR/last-failure"
      notify_problem "Could not rebuild the app: see ~/.kanban-code/logs/ios-device-refresh.log"
      exit 1
    fi
    built=1
    /bin/rm -f "$STATE_DIR/last-failure"
  fi
  if [ $BUILD_ONLY = 1 ]; then
    log "$UDID: built $BUNDLE_ID, profile ends $(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw -); not installed (--build-only)"
    continue
  fi
  if ! xcrun devicectl device install app --device "$UDID" --timeout 240 "$APP" >>"$LOG" 2>&1; then
    log "$UDID: install failed"
    notify_problem "Could not install the app on the iPhone"
    continue
  fi
  expires=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw -)
  printf '{"expires":"%s","sources":"%s","bundleId":"%s","team":"%s","installedAt":"%s"}\n' \
    "$expires" "$SOURCES" "$BUNDLE_ID" "$TEAM" "$(date -u +%FT%TZ)" >"$STATE"
  log "$UDID: installed $BUNDLE_ID, profile ends $expires"
  /bin/rm -f "$PROBLEM"
  notify "Reinstalled on the iPhone ($reason)"
  if [ $FORCE = 1 ] && ! xcrun devicectl device process launch --device "$UDID" --terminate-existing "$BUNDLE_ID" >>"$LOG" 2>&1; then
    log "$UDID: launch failed; if iOS says the developer is not trusted, trust it under Settings > General > VPN & Device Management"
  fi
done
