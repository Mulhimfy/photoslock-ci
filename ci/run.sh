#!/usr/bin/env bash
# Runs inside the emulator job. Never exits non-zero itself: summary.txt has a
# PASS / FAIL line per check, the rest of OUT is detail (sealed before upload).
set -u
APK=$1; OUT=$2
PKG=com.photoslocked.app
FLOWS="$(pwd)/ci/flows"
mkdir -p "$OUT/shots" "$OUT/ui"
: > "$OUT/summary.txt"
log() { echo "$(date +%T) $*" | tee -a "$OUT/steps.txt"; }
res() { echo "$1 $2${3:+  ($3)}" | tee -a "$OUT/summary.txt"; }
shot() { adb exec-out screencap -p > "$OUT/shots/$1.png" 2>/dev/null; }
dump() { # name -> prints the UI hierarchy (also kept)
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
  adb shell cat /sdcard/ui.xml > "$OUT/ui/$1.xml" 2>/dev/null
  cat "$OUT/ui/$1.xml"
}
# bounds of the first node whose content-desc or text is exactly $2, from dump $1
bounds() {
  python3 - "$OUT/ui/$1.xml" "$2" <<'PY'
import re, sys
x = open(sys.argv[1], encoding='utf-8', errors='ignore').read()
for n in re.findall(r'<node [^>]*>', x):
    if f'content-desc="{sys.argv[2]}"' in n or f'text="{sys.argv[2]}"' in n:
        b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', n)
        print(*b.groups()); break
PY
}
count_text() { grep -o "text=\"$2\"" "$OUT/ui/$1.xml" 2>/dev/null | wc -l; }
# A Maestro run that hangs (once it sat 55 min on "Selected device", the app
# idle) gets 15 min, then one fresh try; exit 124 = timed out.
# A flow with Maestro env values: flowe name file KEY=VALUE...
flowe() {
  local name=$1 file=$2 kv rc
  shift 2
  local args=()
  for kv in "$@"; do args+=(-e "$kv"); done
  (cd "$OUT/shots" && timeout -k 15 900 maestro test "${args[@]}" --debug-output "$OUT/maestro-$name" "$FLOWS/$file") > "$OUT/maestro-$name.txt" 2>&1
  rc=$?
  log "maestro $name exit $rc"
  return $rc
}
# Gifts from friends: the friend's side, then (with this phone's code read off
# the screen) the inviter's side.
gifts_checks() {
  if flow gifts gifts.yaml; then
    res PASS "Gifts: a made-up code refused, a friend's code joins once, welcome gift, Living Sky on the lock screen"
    dump gifts_code > /dev/null
    local T1 T2
    read -r T1 T2 <<< "$(python3 ci/gift_thanks.py app/src/data/invites.js "$OUT/ui/gifts_code.xml" 2>/dev/null)"
    if [ -n "$T2" ] && flowe gifts_thanks gifts_thanks.yaml "T1=$T1" "T2=$T2"; then
      res PASS "Gifts: two friends' thank-you codes unlock Scramble Keypad and Invisible Keys, a code counts once, the lock screen still opens"
    else
      res FAIL "Gifts: thank-you codes" "see maestro-gifts_thanks.txt"; recover gifts_thanks
    fi
  else
    res FAIL "Gifts from friends" "see maestro-gifts.txt"; recover gifts
  fi
}

# 1.2.3: Send Feedback (Settings > Support). The test build's note carries the
# Worker's honeypot field (EXPO_PUBLIC_FEEDBACK_DRY), so it is answered and never delivered.
feedback_check() {
  if flow feedback feedback.yaml; then
    res PASS "Send Feedback: the Settings row, the sheet above the keyboard, Send waits for 2 letters, a note sent through the Worker (honeypot, not delivered): the sheet closes and the note is cleared; Back closes"
  else
    res FAIL "Send Feedback" "see maestro-feedback.txt"; recover feedback
  fi
}

flow() { # name file -> 0 on pass
  local rc try
  for try in 1 2; do
    (cd "$OUT/shots" && timeout -k 15 900 maestro test --debug-output "$OUT/maestro-$1" "$FLOWS/$2") > "$OUT/maestro-$1.txt" 2>&1
    rc=$?
    log "maestro $1 exit $rc"
    [ $rc -eq 124 ] || [ $rc -eq 137 ] || break
    log "maestro $1 hung, trying again"
  done
  return $rc
}
alive() { adb shell pidof $PKG >/dev/null 2>&1; }
# After a failed step: relaunch and unlock, so one failure can't break the next checks.
recover() { log "recover after $1"; flow "recover-$1" relock.yaml >/dev/null 2>&1 || true; }

# 9b. Fabric inserts under fire (Photos-lock OPEN.md B8, React Native's
#     "Unable to find viewState" in addViewAt): a Settings page pushed and
#     popped mid-transition, tabs hopped and the + menu opened and closed as
#     fast as adb types, no waiting for the screen to settle. Then logcat.
mid() { read -r x1 y1 x2 y2 <<< "$1"; echo "$(( (x1 + x2) / 2 )) $(( (y1 + y2) / 2 ))"; }
b8_stress() {
  local mark A L W S I P k before after
  mark=$(wc -l < "$OUT/logcat.txt")
  dump b8_tabs > /dev/null
  A=$(bounds b8_tabs "Albums"); L=$(bounds b8_tabs "Library"); W=$(bounds b8_tabs "Browser"); S=$(bounds b8_tabs "Settings"); P=$(bounds b8_tabs "Add")
  if [ -z "$A" ] || [ -z "$L" ] || [ -z "$W" ] || [ -z "$S" ] || [ -z "$P" ]; then res FAIL "B8 stress: tab bar not found" "see ui/b8_tabs.xml"; return; fi
  A=$(mid "$A"); L=$(mid "$L"); W=$(mid "$W"); S=$(mid "$S"); P=$(mid "$P")
  for k in $(seq 1 12); do adb shell "input tap $P; sleep 0.2; input keyevent 4"; done
  adb shell input tap $S; sleep 2
  dump b8_settings > /dev/null
  I=$(bounds b8_settings "Intruder Alert")
  if [ -n "$I" ]; then
    I=$(mid "$I")
    for k in $(seq 1 25); do adb shell "input tap $I; sleep 0.3; input keyevent 4"; done
    for k in $(seq 1 10); do adb shell "input tap $I; input keyevent 4"; done
  fi
  for k in $(seq 1 15); do adb shell "input tap $A; input tap $L; input tap $W; input tap $S"; done
  adb shell input tap $A; sleep 3
  shot s92_after_b8
  after=$(tail -n +"$mark" "$OUT/logcat.txt" | grep -cE "Unable to find viewState|RetryableMountingLayerException|addViewAt: failed to insert|dispatchMountItems: caught exception")
  if ! alive; then res FAIL "B8 stress: the app died" "see logcat.txt"; recover b8-dead
  elif [ "${after:-0}" = 0 ]; then res PASS "B8 stress: 35 page push/pops mid-transition, 60 fast tab hops, 12 + menus, no mounting error"
  else res FAIL "B8 stress: mounting errors $after"; fi
  recover b8
}


adb wait-for-device
log "sdk $(adb shell getprop ro.build.version.sdk | tr -d '\r')"
log "install: $(adb install -r "$APK" 2>&1 | tail -1)"
adb logcat -c
adb logcat -b main,system,crash -v threadtime > "$OUT/logcat.txt" 2>&1 &
LOGPID=$!

# 1. First run: onboarding (shot twice, 1.2 s apart), passcode, welcome.
if flow setup setup.yaml; then res PASS "first run: onboarding, passcode, welcome to Albums"; else res FAIL "first run" "see maestro-setup.txt"; fi

# A picture for the import test: a real screenshot, pushed and indexed
# (the scan broadcast alone is ignored on Android 11).
adb exec-out screencap -p > "$OUT/pl_test_1.png"
adb shell mkdir -p /sdcard/Pictures
adb push "$OUT/pl_test_1.png" /sdcard/Pictures/pl_test_1.png >/dev/null 2>&1
adb shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/Pictures/pl_test_1.png >/dev/null 2>&1
adb shell content call --uri content://media --method scan_volume --arg external_primary >/dev/null 2>&1
sleep 3
adb shell content query --uri content://media/external/images/media --projection _display_name 2>/dev/null | grep -q pl_test_1 \
  && log "test picture indexed" || log "test picture NOT indexed"

# CHECKS=new (the workflow's `checks` input) runs only the first run, Premium, calc, 10b, 10c
# and the logcat checks: a quicker round while a new check is made to work.
if [ "${CHECKS:-all}" = all ]; then

# 2. The + button's top half (it used to stand outside the tab bar's bounds,
#    where Android dropped the touch). Three taps on its top edge.
dump main0 > /dev/null
B=$(bounds main0 Add)
if [ -n "$B" ]; then
  read X1 Y1 X2 Y2 <<< "$B"; CX=$(( (X1 + X2) / 2 )); TY=$(( Y1 + (Y2 - Y1) / 6 ))
  ok=0
  for i in 1 2 3; do
    adb shell input tap $CX $TY; sleep 1.2
    dump "dial_top_$i" | grep -q 'Import Photos' && ok=$((ok + 1))
    [ $i = 1 ] && shot s06_dial_from_top_half
    adb shell input keyevent 4; sleep 1
  done
  [ $ok = 3 ] && res PASS "+ top half opens the menu 3/3" "tap at $CX,$TY of [$X1,$Y1][$X2,$Y2]" || res FAIL "+ top half opens the menu $ok/3" "tap at $CX,$TY"
  # Response time: one shot 300 ms after a tap on the centre.
  adb shell input tap $CX $(( (Y1 + Y2) / 2 )); sleep 0.3; shot s07_dial_300ms; sleep 1; adb shell input keyevent 4; sleep 1
else
  res FAIL "+ button not found on Albums" "see ui/main0.xml"
fi

# 3. More → New Album → Create tapped twice: one album.
if flow album album.yaml; then
  dump albums1 > /dev/null
  n=$(count_text albums1 Trip)
  [ "$n" = 1 ] && res PASS "More → New Album → Create x2 makes 1 album" || res FAIL "Create x2 made $n albums named Trip"
else
  res FAIL "More → New Album flow" "see maestro-album.txt"; recover album
fi

# 4. Import Photos x2 → picker once → back → + still works.
if flow import import.yaml; then res PASS "Import Photos x2 → picker, back, + works again"; else res FAIL "Import Photos flow" "see maestro-import.txt"; recover import; fi

# 5. Camera opens the camera app → back → + still works.
if flow camera camera.yaml; then res PASS "Camera opens the camera, back, + works again"; else res FAIL "Camera flow" "see maestro-camera.txt"; recover camera; fi

# 5b. A real import: pick the test picture through the + menu.
if flow import_photo import_photo.yaml; then
  sleep 2; dump after_import > /dev/null
  grep -qE 'text="1 item|1 item' "$OUT/ui/after_import.xml" && res PASS "imported 1 photo through + → Import Photos" || res INFO "photo picked; check s51-s53 shots for the vault count"
else
  res FAIL "import a real photo" "see maestro-import_photo.txt"; recover import_photo
fi
alive || { res FAIL "app died after import"; adb shell monkey -p $PKG 1 >/dev/null 2>&1; sleep 4; }

# 5c. Delete the album: menu option and dialog button each tapped twice.
if flow delete delete.yaml; then
  dump after_delete > /dev/null
  n=$(count_text after_delete Trip)
  [ "$n" = 0 ] && res PASS "Delete Album x2 → Delete x2: one dialog, album gone" || res FAIL "after delete, $n albums named Trip"
else
  res FAIL "delete album flow" "see maestro-delete.txt"; recover delete
fi

# 6. Spam the + six times, then it must still open and run an action.
dump main1 > /dev/null
B=$(bounds main1 Add)
if [ -n "$B" ]; then
  read X1 Y1 X2 Y2 <<< "$B"; CX=$(( (X1 + X2) / 2 )); CY=$(( (Y1 + Y2) / 2 ))
  for i in 1 2 3 4 5 6; do adb shell input tap $CX $CY; sleep 0.09; done
  sleep 1.5; shot s40_after_spam
fi
if flow after_spam after_spam.yaml; then res PASS "after 6 fast + taps, menu + Import still work"; else res FAIL "after + spam" "see maestro-after_spam.txt"; fi

# 6b. Relaunch through the lock screen.
if flow relock relock.yaml; then res PASS "relaunch: lock screen keypad unlocks, + works"; else res FAIL "relaunch / lock screen" "see maestro-relock.txt"; fi

# 7. A tour: every tab, the Library and Settings screens in and out.
if flow tour tour.yaml; then res PASS "tour: Library, Notes, Browser, Settings pages in and out"; else res FAIL "tour of the screens" "see maestro-tour.txt"; recover tour; fi
alive || { res FAIL "app died during the tour"; recover tour-dead; }

# 7b. 1.2.0: every new hub and feature screen in and out.
if flow features features.yaml; then res PASS "1.2.0 tour: every new hub and feature screen opens"; else res FAIL "1.2.0 feature screens" "see maestro-features.txt"; recover features; fi
alive || { res FAIL "app died during the 1.2.0 tour"; recover features-dead; }
if flow premium premium.yaml; then res PASS "Premium: paywall from the spark; a locked switch opens it on the feature; unlock, end (kept gifts)"; else res FAIL "Premium paywall and locks" "see maestro-premium.txt"; recover premium; fi
feedback_check

# 8. Share from the viewer: the system share sheet opens and the app survives it.
if flow share share.yaml; then
  dump all_media > /dev/null
  CELL=$(python3 "$(pwd)/ci/first_cell.py" "$OUT/ui/all_media.xml")
  if [ -n "$CELL" ]; then
    adb shell input tap $CELL; sleep 2
    if flow share_tap share_tap.yaml; then
      focus=$(adb shell dumpsys window 2>/dev/null | grep -m1 mCurrentFocus | tr -d '\r')
      log "focus after Share: $focus"
      echo "$focus" | grep -qiE "Chooser|Resolver|intentresolver" && res PASS "Share opens the system share sheet" || res INFO "Share tapped, system sheet not seen in focus"
      adb shell input keyevent 4; sleep 2; shot s98_after_share
      alive && res PASS "app alive after the share sheet" || res FAIL "app died after the share sheet"
    else
      res FAIL "viewer Share" "see maestro-share_tap.txt"
    fi
  else
    res INFO "no photo cell found in All Media (ui/all_media.xml)"
  fi
else
  res FAIL "Library → All Media" "see maestro-share.txt"
fi
recover share

# 9. Many screen changes in a row.
if flow stress stress.yaml; then res PASS "12 page pushes, 20 tab hops, 4 + menus in a row"; else res FAIL "screen-change stress" "see maestro-stress.txt"; recover stress; fi
alive || { res FAIL "app died during the stress"; recover stress-dead; }
b8_stress

# 10. The lock screen: a wrong passcode, then five relaunches with the four
#     digits tapped as fast as adb can (a spring still running under each digit).
if flow wrongpin wrongpin.yaml; then res PASS "wrong passcode shakes, right one unlocks"; else res FAIL "wrong passcode flow" "see maestro-wrongpin.txt"; fi
if flow calc calc.yaml; then res PASS "Intruder Location (gift) opens the paywall; calculator opens on the first 1234=" ; else res FAIL "Intruder gift lock / calculator first try" "see maestro-calc.txt"; recover calc; fi
gifts_checks
fast_ok=0
for i in 1 2 3 4 5; do
  if flow "lockwait$i" lockwait.yaml; then
    dump "lock$i" > /dev/null
    T=""
    for d in 1 2 3 4; do
      B=$(bounds "lock$i" $d); [ -n "$B" ] || continue
      read X1 Y1 X2 Y2 <<< "$B"; T="$T input tap $(( (X1 + X2) / 2 )) $(( (Y1 + Y2) / 2 ));"
    done
    adb shell "$T"; sleep 4
    dump "unlocked$i" | grep -q 'content-desc="Add"' && fast_ok=$((fast_ok + 1))
  fi
done
[ $fast_ok = 5 ] && res PASS "5 relaunches with fast passcode taps all unlock" || res FAIL "fast passcode taps unlocked $fast_ok/5"

fi # CHECKS=all, sections 2 to 10

# The quick round also runs the 1.2.0 checks (they are inside the full run above).
if [ "${CHECKS:-all}" = buy ]; then
  if flow buy buy.yaml; then res PASS "Buying (RevenueCat Test Store): store prices on the paywall; a failed or cancelled purchase buys nothing; a valid one turns Premium on and it is still on after a relaunch"; else res FAIL "Buying through RevenueCat" "see maestro-buy.txt"; recover buy; fi
  if flow gifts_review gifts_review.yaml; then res PASS "App Review code: GIFTS-REVIEW opens all three friend gifts on a phone with no friends"; else res FAIL "App Review gifts code" "see maestro-gifts_review.txt"; recover gifts_review; fi
elif [ "${CHECKS:-all}" != all ]; then
  b8_stress
  if flow premium premium.yaml; then res PASS "Premium: paywall from the spark; a locked switch opens it on the feature; unlock, end (kept gifts)"; else res FAIL "Premium paywall and locks" "see maestro-premium.txt"; recover premium; fi
  if flow calc calc.yaml; then res PASS "Intruder Location (gift) opens the paywall; calculator opens on the first 1234=" ; else res FAIL "Intruder gift lock / calculator first try" "see maestro-calc.txt"; recover calc; fi
  gifts_checks
  feedback_check
fi

# 10b. Fullscreen video (Photos-lock OPEN.md B6). Back from fullscreen after the
#      5 s grace keeps the vault open; Home from fullscreen closes the player,
#      and the way back into the app goes through the lock screen.
locked() { grep -qE 'text="(Enter Passcode|Enter your passcode|Unlock)"' "$OUT/ui/$1.xml"; }
fs_top() { adb shell dumpsys activity activities 2>/dev/null | grep -E "mResumedActivity|topResumedActivity" | grep -c FullscreenPlayerActivity; }
# Live records only ("Hist #"): a finished one can linger in fields like mLastPausedActivity.
fs_any() {
  adb shell dumpsys activity activities 2>/dev/null | grep FullscreenPlayerActivity > "$OUT/fs-records-$1.txt"
  grep -cE "Hist #[0-9]+: ActivityRecord" "$OUT/fs-records-$1.txt"
}
# bounds of the first node whose content-desc contains $2 (any case), from dump $1
bounds_like() {
  python3 - "$OUT/ui/$1.xml" "$2" <<'PY'
import re, sys
x = open(sys.argv[1], encoding='utf-8', errors='ignore').read()
for n in re.findall(r'<node [^>]*>', x):
    d = re.search(r'content-desc="([^"]*)"', n)
    if d and sys.argv[2].lower() in d.group(1).lower():
        b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', n)
        print(*b.groups()); break
PY
}
# Enters fullscreen by tapping where the player's fullscreen button is: 26 dp
# from its right edge and 30 dp from its bottom (media3's bar, seen in run
# 44903439552's s104a). No screen reader can see the button in time: a dump
# waits for a still screen, which a playing video's progress bar never gives,
# and the controls hide after 5 s. With the controls hidden, the first tap shows
# them and the second lands on the button; dumpsys (no waiting) says when it is up.
fs_enter() {
  local i k P D
  D=$(adb shell wm density 2>/dev/null | grep -o '[0-9]\+' | tail -1); D=${D:-440}
  for i in 1 2 3; do
    dump "$1-$i" > /dev/null
    P=$(bounds_like "$1-$i" "player controls")
    [ -n "$P" ] || { sleep 2; continue; }
    read X1 Y1 X2 Y2 <<< "$P"
    for k in 1 2; do
      adb shell input tap $(( X2 - 26 * D / 160 )) $(( Y2 - 30 * D / 160 )); sleep 2.5
      [ "$(fs_top)" -ge 1 ] && return 0
    done
    sleep 6
  done
  return 1
}
adb shell screenrecord --time-limit 4 /sdcard/Movies/pl_test_v.mp4 >/dev/null 2>&1
adb shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/Movies/pl_test_v.mp4 >/dev/null 2>&1
adb shell content call --uri content://media --method scan_volume --arg external_primary >/dev/null 2>&1
sleep 3
if ! adb shell content query --uri content://media/external/video/media --projection _display_name 2>/dev/null | grep -q pl_test_v; then
  res INFO "no test video (screenrecord or the media scan failed): fullscreen not checked"
elif ! flow import_video import_video.yaml; then
  res FAIL "import the test video" "see maestro-import_video.txt"; recover import_video
elif ! flow videos videos.yaml; then
  res FAIL "Library → Videos" "see maestro-videos.txt"; recover videos
else
  dump videos > /dev/null
  CELL=$(python3 "$(pwd)/ci/first_cell.py" "$OUT/ui/videos.xml")
  if [ -z "$CELL" ]; then
    res FAIL "no video in Library → Videos" "see ui/videos.xml"
  else
    adb shell input tap $CELL; sleep 3; shot s103_video_viewer
    if fs_enter fs1; then
      shot s104_fullscreen
      sleep 7; adb shell input keyevent 4; sleep 3
      dump fs_back > /dev/null; shot s105_back_from_fullscreen
      if locked fs_back; then res FAIL "back from fullscreen after 7 s locked the vault"; else res PASS "back from fullscreen after 7 s: the vault stays open"; fi
      if fs_enter fs2; then
        adb shell input keyevent 3; sleep 7
        n=$(fs_any home)
        [ "${n:-1}" = 0 ] && res PASS "Home from fullscreen closes the player" || res FAIL "Home from fullscreen: the player is still there" "live records ${n:-?}, see fs-records-home.txt"
        # Back through Recents, the way that brought the player back above the
        # lock (the launcher icon clears it anyway: MainActivity is singleTask).
        adb shell input keyevent 187; sleep 2.5; shot s106a_recents
        adb shell input tap 540 1170; sleep 4
        dump fs_return > /dev/null; shot s106_return_after_home
        adb shell dumpsys activity activities 2>/dev/null | grep -E "mResumedActivity|topResumedActivity" > "$OUT/fs-resumed.txt"
        if locked fs_return; then res PASS "back through Recents after Home from fullscreen: the lock screen"; else res FAIL "back through Recents after Home from fullscreen: no lock screen" "see ui/fs_return.xml, fs-resumed.txt"; fi
      else
        res FAIL "fullscreen did not open the second time" "see ui/fs2-*.xml"
      fi
    else
      res FAIL "the fullscreen button was not found or did not open" "see ui/fs1-*.xml"
    fi
  fi
  recover fullscreen
fi
alive || { res FAIL "app died in the fullscreen check"; recover fullscreen-dead; }

# 10c. The browser (Photos-lock OPEN.md B7): a download is offered for the
#      vault and never put in the public Download folder.
# The Main Album's item count on the Albums screen, from dump $1 (empty if not found).
main_count() {
  python3 - "$OUT/ui/$1.xml" <<'PY'
import re, sys
texts = re.findall(r' text="([^"]*)"', open(sys.argv[1], encoding='utf-8', errors='ignore').read())
for i, t in enumerate(texts):
    if t == 'Main Album':
        for u in texts[i + 1:i + 4]:
            m = re.match(r'^(\d+) items?$', u)
            if m:
                print(m.group(1)); sys.exit()
PY
}
dump pre_dl > /dev/null; before=$(main_count pre_dl)
saved=no
adb shell rm -f /sdcard/Download/pl_dl.png >/dev/null 2>&1
if flow browser_download browser_download.yaml; then
  res PASS "a download in the browser opens the vault's save sheet"
  sleep 2
  if adb shell ls /sdcard/Download/ 2>/dev/null | grep -q pl_dl; then res FAIL "the download also went to the public Download folder"; else res PASS "nothing in the public Download folder"; fi
  if flow browser_save browser_save.yaml; then saved=tapped; sleep 6; else res FAIL "Save to Main Album not tapped" "see maestro-browser_save.txt"; fi
else
  res FAIL "a download in the browser: no save sheet" "see maestro-browser_download.txt"
  dump browser_fail > /dev/null; shot s112_browser_fail
  grep -c "Download handed to the app" "$OUT/logcat.txt" > "$OUT/download-log-lines.txt" 2>/dev/null
  adb shell ls /sdcard/Download/ 2>/dev/null | grep -q pl_dl && res FAIL "the download went to the public Download folder"
fi
if flow browser_collect browser_collect.yaml; then res PASS "page messages reach the app (Save pictures on a page with none)"; else res FAIL "page messages: no answer to Save pictures" "see maestro-browser_collect.txt"; fi
recover browser
if [ "$saved" = tapped ]; then
  dump post_dl > /dev/null; after=$(main_count post_dl)
  if [ -n "$before" ] && [ "$after" = "$((before + 1))" ]; then res PASS "the downloaded picture is saved in the vault" "Main Album $before -> $after"; else res FAIL "the downloaded picture is not in the vault" "Main Album '$before' -> '$after'"; fi
fi
alive || { res FAIL "app died in the browser check"; recover browser-dead; }

if [ "${CHECKS:-all}" = all ]; then
# 11. The daily reminder (1.2.2: the kit's own alarm, Photos-lock OPEN.md B3),
#     armed by the import's offer above (Android 11 allows notifications).
adb root >/dev/null 2>&1; sleep 4; adb wait-for-device
adb shell dumpsys alarm > "$OUT/alarms.txt" 2>/dev/null
kit_alarms=$(grep -c 'walarm\*:expo.modules.photoslockkit.REMINDER_FIRE' "$OUT/alarms.txt")
adb shell cat /data/data/$PKG/shared_prefs/photoslockkit.reminder.xml > "$OUT/kit-prefs.xml" 2>/dev/null
expo_daily=$(adb shell cat /data/data/$PKG/shared_prefs/expo.modules.notifications.SharedPreferencesNotificationsStore.xml 2>/dev/null | grep -c 'notification_request-daily-reminder')

# 11b. And it fires: the clock is moved to 19:59:30 tomorrow. The kit's alarm
#      is inexact (a 10 min window), so up to 12 min.
adb shell settings put global auto_time 0 >/dev/null 2>&1
log "clock: $(adb shell date "$(date -d tomorrow +%m%d)1959.30" 2>&1 | tr -d '\r')"
fired=0
for i in $(seq 1 72); do
  sleep 10
  adb shell dumpsys notification --noredact > "$OUT/notifications.txt" 2>/dev/null
  fired=$(grep -cE "NotificationRecord.*pkg=$PKG.*tag=photoslock\.reminder" "$OUT/notifications.txt" 2>/dev/null)
  [ "${fired:-0}" -ge 1 ] && break
done
log "reminder check ended after ~$((i * 10)) s, clock $(adb shell date +%H:%M:%S | tr -d '\r')"
shot s99_after_8pm
expo_posted=$(grep -cE "NotificationRecord.*pkg=$PKG.*tag=daily-reminder" "$OUT/notifications.txt" 2>/dev/null)
[ "${fired:-0}" -ge 1 ] && [ "${expo_posted:-0}" = 0 ] && res PASS "the reminder fires at 8pm (posted by the kit's receiver)" || res FAIL "no kit reminder posted at 8pm" "kit ${fired:-0}, expo ${expo_posted:-0}"
alive || res INFO "app not running after the reminder (the receiver needs no app)"
sleep 3
adb shell dumpsys alarm > "$OUT/alarms-after.txt" 2>/dev/null
rearmed=$(grep -c 'walarm\*:expo.modules.photoslockkit.REMINDER_FIRE' "$OUT/alarms-after.txt")
sleep 2
alive && log "app alive at end" || log "app NOT running at end"
kill $LOGPID 2>/dev/null
notif=$(grep -c "expo-notifications: Action .* failed" "$OUT/logcat.txt" 2>/dev/null)
[ "${notif:-0}" = 0 ] && [ "${kit_alarms:-0}" -ge 1 ] && [ "${expo_daily:-1}" = 0 ] && [ "${rearmed:-0}" -ge 1 ] \
  && res PASS "reminder saved and scheduled by the kit, not expo; the next day armed after it fired" "kit alarms $kit_alarms, then $rearmed" \
  || res FAIL "reminder not scheduled by the kit" "kit alarms ${kit_alarms:-0} then ${rearmed:-0}, expo daily entries ${expo_daily:-?}, expo failures ${notif:-0}"

fi # CHECKS=all, section 11
[ "${CHECKS:-all}" = all ] || kill $LOGPID 2>/dev/null

# 12. React Native's animation engine: its own error lines, and JS errors.
anim=$(grep -cE "Native animation workaround|Mapped style node|Mapped property node|animation cycle or disconnected graph" "$OUT/logcat.txt" 2>/dev/null)
illegal=$(grep -c "JSApplicationIllegalArgumentException" "$OUT/logcat.txt" 2>/dev/null)
# RevenueCat's own note that Google's Block Store is missing (emulator image
# without it; real phones have it) is not an app error.
jserr=$(grep -E " E ReactNativeJS" "$OUT/logcat.txt" 2>/dev/null | grep -vc "\[RevenueCat\] Failed to retrieve Block store data")
soft=$(grep -c "ReactNoCrashSoftException" "$OUT/logcat.txt" 2>/dev/null)
[ "${anim:-0}" = 0 ] && [ "${illegal:-0}" = 0 ] && res PASS "no animation engine errors in logcat" || res FAIL "animation engine errors" "race lines ${anim:-0}, illegal argument ${illegal:-0}"
[ "${jserr:-0}" = 0 ] && res PASS "no JS errors in logcat" || res FAIL "JS errors in logcat: $jserr"
res INFO "soft exceptions ${soft:-0}"

# 12b. Fabric mounting (Photos-lock OPEN.md B8): React Native's "Unable to find
#      viewState" (a crash when it is in a mount batch) and its soft relatives.
mount=$(grep -cE "Unable to find viewState|RetryableMountingLayerException|addViewAt: failed to insert|dispatchMountItems: caught exception" "$OUT/logcat.txt" 2>/dev/null)
[ "${mount:-0}" = 0 ] && res PASS "no Fabric mounting errors in logcat" || res FAIL "Fabric mounting errors in logcat: $mount"

# 13. Crashes / ANRs during the whole run.
crashes=$(grep -c "FATAL EXCEPTION" "$OUT/logcat.txt" 2>/dev/null)
anrs=$(grep -c "ANR in $PKG" "$OUT/logcat.txt" 2>/dev/null)
[ "${crashes:-0}" = 0 ] && [ "${anrs:-0}" = 0 ] && res PASS "no crash, no ANR in logcat" || res FAIL "crashes $crashes, ANRs $anrs"
find "$OUT" -path "*takeScreenshot*" -name '*.png' -exec cp {} "$OUT/shots/" \; 2>/dev/null
exit 0
