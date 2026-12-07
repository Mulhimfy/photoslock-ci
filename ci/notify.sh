#!/usr/bin/env bash
# device-test checks=notify (Android 13+ emulator): notifications only.
#   A. A fresh install asks for no permission at first launch or through setup
#      (Photos-lock OPEN.md B9).
#   B. An upgrade from the old build (1.2.1, vc 32: its 8 pm reminder is
#      expo-notifications' DAILY trigger) to the new one: the expo reminder is
#      cancelled on the first unlock and the kit's own alarm is armed (OPEN.md B3).
#   C. The kit's reminder fires: the clock moved to 19:59:30 tomorrow, the
#      notification is posted by the kit (tag photoslock.reminder), nothing by
#      expo's old reminder (tag daily-reminder), and the next day is armed.
# Never exits non-zero itself: summary.txt has the PASS / FAIL lines.
set -u
APK=$1; OLD=$2; OUT=$3
PKG=com.photoslocked.app
FLOWS="$(pwd)/ci/flows"
mkdir -p "$OUT/shots" "$OUT/ui"
: > "$OUT/summary.txt"
log() { echo "$(date +%T) $*" | tee -a "$OUT/steps.txt"; }
res() { echo "$1 $2${3:+  ($3)}" | tee -a "$OUT/summary.txt"; }
shot() { adb exec-out screencap -p > "$OUT/shots/$1.png" 2>/dev/null; }
dump() { adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1; adb shell cat /sdcard/ui.xml > "$OUT/ui/$1.xml" 2>/dev/null; }
flow() {
  local rc try
  for try in 1 2; do
    (cd "$OUT/shots" && timeout -k 15 900 maestro test --debug-output "$OUT/maestro-$1" "$FLOWS/$2") > "$OUT/maestro-$1.txt" 2>&1
    rc=$?
    log "maestro $1 exit $rc"
    [ $rc -eq 124 ] || [ $rc -eq 137 ] || break
  done
  return $rc
}
alive() { adb shell pidof $PKG >/dev/null 2>&1; }
STORE=/data/data/$PKG/shared_prefs/expo.modules.notifications.SharedPreferencesNotificationsStore.xml
KITPREFS=/data/data/$PKG/shared_prefs/photoslockkit.reminder.xml
expo_reminder() { adb shell cat $STORE 2>/dev/null | grep -c 'notification_request-daily-reminder'; }
kit_on() { adb shell cat $KITPREFS 2>/dev/null | grep -c '<boolean name="on" value="true"'; }
alarms() { adb shell dumpsys alarm > "$OUT/alarms-$1.txt" 2>/dev/null; }
kit_alarm() { grep -c 'walarm\*:expo.modules.photoslockkit.REMINDER_FIRE' "$OUT/alarms-$1.txt"; }
expo_alarm() { grep -c 'walarm\*:expo.modules.notifications.NOTIFICATION_EVENT' "$OUT/alarms-$1.txt"; }

adb wait-for-device
SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
log "sdk $SDK"
adb root >/dev/null 2>&1; sleep 4; adb wait-for-device
adb logcat -c
adb logcat -b main,system,crash,events -v threadtime > "$OUT/logcat.txt" 2>&1 &
LOGPID=$!

# A. Fresh install, first run, no answer to anything.
log "install new: $(adb install -r "$APK" 2>&1 | tail -1)"
MARK=$(wc -l < "$OUT/logcat.txt")
if flow firstrun firstrun.yaml; then res PASS "first run on Android $SDK: onboarding, passcode, welcome, Albums (no permission answered)"; else res FAIL "first run on Android $SDK" "see maestro-firstrun.txt"; fi
sleep 10
dump firstrun_end; shot n06_albums_after_10s
asks=$(tail -n +"$MARK" "$OUT/logcat.txt" | grep -cE 'act=android.content.pm.action.REQUEST_PERMISSIONS|GrantPermissionsActivity')
onscreen=$(grep -c 'permissioncontroller' "$OUT/ui/firstrun_end.xml" 2>/dev/null)
adb shell dumpsys package $PKG > "$OUT/package.txt" 2>/dev/null
perm=$(grep -m1 'android.permission.POST_NOTIFICATIONS: granted=' "$OUT/package.txt" | tr -s ' ')
log "POST_NOTIFICATIONS: $perm"
if [ "${asks:-0}" = 0 ] && [ "${onscreen:-0}" = 0 ] && ! echo "$perm" | grep -qE 'granted=true|USER_SET'; then
  res PASS "no permission prompt at first launch or through setup (Android $SDK)" "$perm"
else
  res FAIL "a permission prompt at first run" "requests ${asks:-?}, on screen ${onscreen:-?}, $perm"
fi
alive || res FAIL "app not running after the first run"

# B. Upgrade from the old build.
adb uninstall $PKG >/dev/null 2>&1
log "install old: $(adb install "$OLD" 2>&1 | tail -1)"
if flow old_setup setup.yaml; then
  adb shell pm grant $PKG android.permission.POST_NOTIFICATIONS 2>&1 | tee -a "$OUT/steps.txt"
  # The relaunch remounts Main: syncDailyReminder schedules, now that it is allowed.
  flow old_relock relock.yaml || log "old relock failed"
  sleep 5
  alarms old
  e=$(expo_reminder); a=$(expo_alarm old)
  if [ "${e:-0}" -ge 1 ] && [ "${a:-0}" -ge 1 ]; then
    res PASS "the old build (1.2.1) scheduled its expo reminder" "store entries $e, expo alarms $a"
    log "install new over old: $(adb install -r "$APK" 2>&1 | tail -1)"
    sleep 6
    alarms replaced
    log "after the update, before an unlock: kit alarms $(kit_alarm replaced), expo alarms $(expo_alarm replaced)"
    flow new_relock relock.yaml || log "new relock failed"
    sleep 6
    alarms new
    e=$(expo_reminder); k=$(kit_on); ka=$(kit_alarm new)
    adb shell cat $KITPREFS > "$OUT/kit-prefs-after-upgrade.xml" 2>/dev/null
    if [ "${e:-1}" = 0 ] && [ "${k:-0}" -ge 1 ] && [ "${ka:-0}" -ge 1 ]; then
      res PASS "upgrade 1.2.1 → new: the expo reminder is gone after the first unlock, the kit's alarm is armed" "kit alarms $ka"
    else
      res FAIL "upgrade 1.2.1 → new" "expo store entries ${e:-?}, kit on ${k:-?}, kit alarms ${ka:-?}"
    fi
  else
    res FAIL "the old build did not schedule its reminder (nothing to upgrade from)" "store entries ${e:-?}, expo alarms ${a:-?}"
  fi
else
  res FAIL "first run of the old build" "see maestro-old_setup.txt"
fi

# C. It fires: 19:59:30 tomorrow. The window is 10 min (setWindow), so up to 12 min.
if [ "$(kit_on)" -ge 1 ]; then
  adb shell settings put global auto_time 0 >/dev/null 2>&1
  log "clock: $(adb shell date "$(date -d tomorrow +%m%d)1959.30" 2>&1 | tr -d '\r')"
  mine=0
  for i in $(seq 1 72); do
    sleep 10
    adb shell dumpsys notification --noredact > "$OUT/notifications.txt" 2>/dev/null
    mine=$(grep -cE "NotificationRecord.*pkg=$PKG.*tag=photoslock\.reminder" "$OUT/notifications.txt")
    [ "${mine:-0}" -ge 1 ] && break
  done
  log "posted after ~$((i * 10)) s on the moved clock $(adb shell date +%H:%M:%S | tr -d '\r')"
  shot n20_after_8pm
  old=$(grep -cE "NotificationRecord.*pkg=$PKG.*tag=daily-reminder" "$OUT/notifications.txt")
  chan=$(grep -E "NotificationRecord.*pkg=$PKG.*tag=photoslock\.reminder" -A3 "$OUT/notifications.txt" | grep -c 'channel=daily-reminder')
  if [ "${mine:-0}" -ge 1 ] && [ "${old:-0}" = 0 ]; then
    res PASS "the kit's reminder is posted at 8 pm on Android $SDK, none from expo's old one" "channel lines $chan"
  else
    res FAIL "8 pm on Android $SDK" "kit ${mine:-0}, expo ${old:-0}"
  fi
  sleep 3; alarms after
  adb shell cat $KITPREFS > "$OUT/kit-prefs-after-fire.xml" 2>/dev/null
  [ "$(kit_alarm after)" -ge 1 ] && res PASS "the next day's reminder is armed after it fired" || res FAIL "no alarm armed after the reminder fired"
else
  res FAIL "the kit's reminder is not on: not fired"
fi

sleep 2
kill $LOGPID 2>/dev/null
crashes=$(grep -c "FATAL EXCEPTION" "$OUT/logcat.txt")
anrs=$(grep -c "ANR in $PKG" "$OUT/logcat.txt")
failed=$(grep -c "expo-notifications: Action .* failed" "$OUT/logcat.txt")
[ "${crashes:-0}" = 0 ] && [ "${anrs:-0}" = 0 ] && [ "${failed:-0}" = 0 ] && res PASS "no crash, no ANR, no expo action failure in logcat" || res FAIL "crashes $crashes, ANRs $anrs, expo failures $failed"
find "$OUT" -path "*takeScreenshot*" -name '*.png' -exec cp {} "$OUT/shots/" \; 2>/dev/null
exit 0
