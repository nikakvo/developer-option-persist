#!/bin/sh
# shellcheck disable=SC2016 # check arguments in single quotes are eval-ed on purpose
# tests/run.sh - checks for this repo without any test framework.
#
#   sh tests/run.sh
#
# POSIX sh (bash as sh, dash, busybox ash). The module scripts run for real
# against PATH stubs of the Android tools (settings, getprop, setprop, appops,
# pm, dumpsys) that keep their state in files, a module copy and a data
# directory (DOP_DATA_DIR) in a scratch directory under TMPDIR. One case starts
# the daemon (event engine, a stand-in inotifyd) and stops it with --restore.
# Checks whose tool is missing (node) are reported as skip.
# tests/webui-toasts.js checks the WebUI's toasts under node.

REPO=$(cd "$(dirname "$0")/.." && pwd) || exit 1
W=$(mktemp -d "${TMPDIR:-/tmp}/dop-tests.XXXXXX") || exit 1
_bg="" # pids of a daemon case, killed if the run ends early
trap '[ -z "$_bg" ] || kill $_bg 2>/dev/null; rm -rf "$W"' EXIT
trap 'exit 130' INT TERM

PASS=0 FAIL=0 SKIP=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
nok() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
skip() { SKIP=$((SKIP + 1)); echo "skip $1"; }
check() {
  _name=$1
  shift
  if "$@"; then ok "$_name"; else nok "$_name"; fi
}

if [ -n "${BB_ASH_VERSION:-}" ]; then SHELL_ID="busybox ash $BB_ASH_VERSION"
elif [ -n "${KSH_VERSION:-}" ]; then SHELL_ID="$KSH_VERSION"
elif [ -n "${BASH_VERSION:-}" ]; then SHELL_ID="bash $BASH_VERSION (as sh)"
else SHELL_ID="sh ($(readlink -f /bin/sh 2>/dev/null))"; fi
echo "# shell: $SHELL_ID"

# -- Stubs --
B="$W/bin"
mkdir -p "$B"
cat >"$B/settings" <<'EOF'
#!/bin/sh
S="$FAKE/settings"
# Like on Android: stdin goes to system_server, and SELinux does not let it
# read files of /data/adb, so the call fails.
case "$(readlink /proc/$$/fd/0 2>/dev/null)" in
  "$DOP_DATA_DIR"/*) echo "cmd: Failure calling service settings: Failed transaction (2147483646)"; exit 2 ;;
esac
# refuse: names whose writes fail
if [ "$1" != get ] && [ -f "$FAKE/refuse" ] && grep -qx -- "$3" "$FAKE/refuse"; then exit 2; fi
case "$1" in
  get) if [ -f "$S/$2/$3" ]; then cat "$S/$2/$3"; else echo null; fi ;;
  put) mkdir -p "$S/$2" && printf '%s\n' "$4" >"$S/$2/$3"
    # udc-reenum: like Android, a change of adb_enabled sets the USB functions
    # up again, so the USB controller is "not attached" for a moment.
    if [ "$3" = adb_enabled ] && [ -f "$FAKE/udc-reenum" ]; then
      echo "not attached" >"$FAKE/sys/udc/a600000.dwc3/state"
    fi ;;
  delete) rm -f "$S/$2/$3" ;;
  list)
    for f in "$S/$2"/*; do
      [ -f "$f" ] && printf '%s=%s\n' "${f##*/}" "$(cat "$f")"
    done
    exit 0 ;;
  *) exit 1 ;;
esac
EOF
cat >"$B/getprop" <<'EOF'
#!/bin/sh
P="$FAKE/props"
if [ "$#" -eq 0 ]; then
  for f in "$P"/*; do
    [ -f "$f" ] && printf '[%s]: [%s]\n' "${f##*/}" "$(cat "$f")"
  done
  exit 0
fi
if [ -f "$P/$1" ]; then cat "$P/$1"; else echo; fi
EOF
cat >"$B/setprop" <<'EOF'
#!/bin/sh
mkdir -p "$FAKE/props" && printf '%s\n' "$2" >"$FAKE/props/$1"
EOF
cat >"$B/appops" <<'EOF'
#!/bin/sh
A="$FAKE/appops"
# Like on Android: stdin goes to system_server, and SELinux does not let it
# read files of /data/adb, so the call fails.
case "$(readlink /proc/$$/fd/0 2>/dev/null)" in
  "$DOP_DATA_DIR"/*) echo "cmd: Failure calling service appops: Failed transaction (2147483646)"; exit 2 ;;
esac
mkdir -p "$A"
case "$1" in
  query-op)
    # appops-out: a canned answer (an error text) instead of the holders
    if [ -f "$FAKE/appops-out" ]; then cat "$FAKE/appops-out"; exit 0; fi
    for f in "$A"/*; do [ -f "$f" ] && echo "${f##*/}"; done; exit 0 ;;
  set) if [ "$4" = allow ]; then : >"$A/$2"; else rm -f "$A/$2"; fi ;;
  get) if [ -f "$FAKE/pkgs/$2" ]; then echo "MOCK_LOCATION: default"; else echo "Error: No UID for $2"; fi ;;
esac
EOF
cat >"$B/pm" <<'EOF'
#!/bin/sh
case "$1:$2" in
  path:android) echo "package:/system/framework/framework-res.apk" ;;
  path:*) [ -f "$FAKE/pkgs/$2" ] && echo "package:/data/app/$2/base.apk" ;;
esac
exit 0
EOF
# dumpsys trust: deviceLocked=1 while the file "locked" exists; calls logged.
cat >"$B/dumpsys" <<'EOF'
#!/bin/sh
[ -n "$FAKE" ] || exit 0
echo "$*" >>"$FAKE/dumpsys.log"
if [ "$1" = trust ]; then
  l=0
  [ -f "$FAKE/locked" ] && l=1
  echo ' User "Owner" (id=0, flags=0x4c13) (current): trustState=UNTRUSTED, trustManaged=0, deviceLocked='"$l"', isActiveUnlockRunning=0, strongAuthRequired=0x0'
  echo '     bound=1, connected=1, managingTrust=0, trusted=0'
fi
exit 0
EOF
# am start: logged; am-fail makes it answer like a missing activity.
cat >"$B/am" <<'EOF'
#!/bin/sh
echo "$*" >>"$FAKE/am.log"
[ -f "$FAKE/am-fail" ] && { echo "Error: Activity class does not exist."; exit 1; }
echo "Starting: Intent { cmp=com.android.settings/.SubSettings }"
exit 0
EOF
# cmd wifi status: the canned answer in wifi-status; every call is counted.
cat >"$B/cmd" <<'EOF'
#!/bin/sh
echo "$*" >>"$FAKE/cmd.log"
[ "$1 $2" = "wifi status" ] && [ -f "$FAKE/wifi-status" ] && cat "$FAKE/wifi-status"
exit 0
EOF
chmod 755 "$B"/*
PATH="$B:$PATH"
export PATH

# newcase <name> - a fresh module copy, data directory and fake device:
# adb_enabled=0, development_settings_enabled=1, screen_off_timeout=30000.
newcase() {
  C="$W/case/$1"
  M="$C/mod/dev-options-persist"
  FAKE="$C/fake"
  DOP_DATA_DIR="$C/data"
  DOP_EXPORT_DIR="$C/export"
  DOP_SYSFS="$FAKE/sys"
  DOP_ADB_KEYSTORE="$FAKE/adb_temp_keys.xml"
  export FAKE DOP_DATA_DIR DOP_EXPORT_DIR DOP_SYSFS DOP_ADB_KEYSTORE
  mkdir -p "$M/sh" "$FAKE/settings/global" "$FAKE/settings/system" "$FAKE/props" "$FAKE/pkgs"
  for f in service.sh uninstall.sh customize.sh module.prop sh/common.sh; do
    cp "$REPO/$f" "$M/$f"
  done
  echo 0 >"$FAKE/settings/global/adb_enabled"
  echo 1 >"$FAKE/settings/global/development_settings_enabled"
  echo 30000 >"$FAKE/settings/system/screen_off_timeout"
  echo 1 >"$FAKE/props/sys.boot_completed"
}

svc() { sh "$M/service.sh" "$@" 2>&1; }
sget() { sh "$B/settings" get "$1" "$2"; }
has() { grep -qx -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -qx -- "$2" "$1" 2>/dev/null; }
outhas() { printf '%s\n' "$OUT" | grep -qx -- "$1"; }

# -- Declared checks --
for f in customize.sh service.sh uninstall.sh sh/common.sh META-INF/com/google/android/update-binary; do
  check "sh -n $f" sh -n "$REPO/$f"
done
check "sh -n tests/run.sh" sh -n "$REPO/tests/run.sh"

# -- Module behaviour --
newcase enforce
OUT=$(svc --config adb_enabled 1)
check "--config adb_enabled 1: rc=0 applied=1" eval 'outhas rc=0 && outhas applied=1'
check "--config adb_enabled 1: setting written" test "$(sget global adb_enabled)" = 1
check "--config adb_enabled 1: original captured" has "$DOP_DATA_DIR/original" adb_enabled=0
check "--config adb_enabled 1: key marked managed" has "$DOP_DATA_DIR/managed" adb_enabled
check "--config adb_enabled 1: config line" has "$DOP_DATA_DIR/config" adb_enabled=1
OUT=$(svc --status)
check "--status: rc=0, live value matches" eval 'outhas rc=0 && outhas LIVE_adb_enabled=1 && outhas MATCH_adb_enabled=1'
OUT=$(svc --config adb_enabled skip)
check "--config adb_enabled skip: handed back" eval 'outhas rc=0 && hasnt "$DOP_DATA_DIR/managed" adb_enabled'
check "--config adb_enabled skip: value left as it is" test "$(sget global adb_enabled)" = 1

newcase invalid
OUT=$(svc --config adb_enabled 7)
check "--config adb_enabled 7: rejected" eval 'outhas rc=1 && test ! -f "$DOP_DATA_DIR/config"'
OUT=$(svc --config no_such_key 1)
check "--config no_such_key: rejected" outhas rc=1
OUT=$(svc --import ../config)
check "--import ../config: bad name" eval 'outhas error=bad-name && outhas rc=1'
svc --no-such-command >/dev/null
check "unknown command exits 1" test "$?" = 1

# Two adjacent key names are not one key.
newcase multikey
OUT=$(svc --config "adbinstall adbinput" skip)
check "--config with two key names: rejected" eval 'outhas rc=1 && test ! -f "$DOP_DATA_DIR/config"'
mkdir -p "$DOP_DATA_DIR"
printf 'adbinstall adbinput=skip\nadb_enabled=1\n' >"$DOP_DATA_DIR/config"
_err=$(sh "$M/service.sh" --status 2>&1 >/dev/null)
check "config line with two key names: no command run for it" test -z "$_err"
svc --custom-add system screen_off_timeout 600000 >/dev/null
svc --custom-add system other_timeout 5 >/dev/null
OUT=$(svc --custom-del "c1 c2")
check "--custom-del with two ids: not found" eval 'outhas error=not-found && outhas rc=1'

newcase restore
svc --config adb_enabled 1 >/dev/null
svc --config development_settings_enabled 0 >/dev/null
check "restore setup: values enforced" eval 'test "$(sget global adb_enabled)" = 1 && test "$(sget global development_settings_enabled)" = 0'
OUT=$(svc --restore)
check "--restore: rc=0 restored=2" eval 'outhas rc=0 && outhas restored=2'
check "--restore: adb_enabled back to 0" test "$(sget global adb_enabled)" = 0
check "--restore: Developer Options left visible" test "$(sget global development_settings_enabled)" = 1

# Another live process holds the apply lock: --restore must change nothing
# and leave that lock alone.
newcase restore-busy
svc --config adb_enabled 1 >/dev/null
sleep 30 &
_holder=$!
mkdir -p "$DOP_DATA_DIR/run/locks/apply"
echo "$_holder" >"$DOP_DATA_DIR/run/locks/apply/pid"
OUT=$(svc --restore)
check "--restore with the apply lock busy: rc=1 error=busy" eval 'outhas rc=1 && outhas error=busy'
check "--restore with the apply lock busy: lock left to its owner" has "$DOP_DATA_DIR/run/locks/apply/pid" "$_holder"
check "--restore with the apply lock busy: nothing restored" test "$(sget global adb_enabled)" = 1
OUT=$(svc --apply)
check "--apply with the apply lock busy: rc=1 error=busy" eval 'outhas rc=1 && outhas error=busy'
kill "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null

# Stale-lock takeover. Waiter B finds the lock of a dead process; before B
# acts, waiter A (a live process) takes the same stale lock over. B must
# not remove A's fresh lock: A keeps it and B gets nothing. The interleaving
# is fixed by B's pid_alive, which runs A to completion when it is asked
# about the dead pid.
newcase lock-takeover
L="$DOP_DATA_DIR/run/locks/example"
mkdir -p "$L"
_dead=$(sh -c 'echo $$')
echo "$_dead" >"$L/pid"
OUT=$(MODDIR="$M" DEAD="$_dead" L="$L" C="$C" sh -c '. "$MODDIR/sh/common.sh"
pid_alive() {
  if [ "$1" = "$DEAD" ]; then
    if [ ! -f "$C/hook" ]; then
      : >"$C/hook"
      sh -c ". \"$MODDIR/sh/common.sh\"; lock_acquire \"$L\" 0 && echo \$\$ >\"$C/a.ready\"; exec sleep 30" >/dev/null 2>&1 &
      _w=0
      while [ ! -s "$C/a.ready" ] && [ "$_w" -lt 300 ]; do sleep 0.1; _w=$((_w + 1)); done
    fi
    return 1
  fi
  [ -r "/proc/$1/stat" ]
}
lock_acquire "$L" 0
echo "b_rc=$?"' 2>&1)
_a=$(cat "$C/a.ready" 2>/dev/null)
check "stale lock, two waiters: the first one took it over" test -n "$_a"
check "stale lock, two waiters: the second one does not get it" outhas b_rc=1
check "stale lock, two waiters: the lock still names the first one" has "$L/pid" "$_a"
check "stale lock, two waiters: no takeover guard left" test ! -e "$L.takeover"
[ -n "$_a" ] && kill "$_a" 2>/dev/null
newcase lock-stale
L="$DOP_DATA_DIR/run/locks/example"
mkdir -p "$L"
_dead=$(sh -c 'echo $$')
echo "$_dead" >"$L/pid"
OUT=$(MODDIR="$M" L="$L" sh -c '. "$MODDIR/sh/common.sh"; lock_acquire "$L" 0; echo "rc=$?"; echo "me=$$"' 2>&1)
check "stale lock, one waiter: taken over at once" eval 'outhas rc=0 && has "$L/pid" "$(printf "%s\n" "$OUT" | sed -n "s/^me=//p")"'
rm -rf "$L"
mkdir -p "$L"
OUT=$(MODDIR="$M" L="$L" sh -c '. "$MODDIR/sh/common.sh"; lock_acquire "$L" 5; echo "rc=$?"; echo "me=$$"' 2>&1)
check "lock without an owner: taken over after three looks" eval 'outhas rc=0 && has "$L/pid" "$(printf "%s\n" "$OUT" | sed -n "s/^me=//p")"'
rm -rf "$L"
mkdir -p "$L" "$L.takeover"
echo "$_dead" >"$L/pid"
OUT=$(MODDIR="$M" L="$L" sh -c '. "$MODDIR/sh/common.sh"; lock_acquire "$L" 0; echo "rc=$?"' 2>&1)
check "stale lock while a takeover guard exists: left alone" eval 'outhas rc=1 && has "$L/pid" "$_dead"'

newcase custom
OUT=$(svc --custom-add system screen_off_timeout 600000)
check "--custom-add: rc=0 id=c1" eval 'outhas rc=0 && outhas id=c1'
check "--custom-add: value written" test "$(sget system screen_off_timeout)" = 600000
check "--custom-add: custom file line" has "$DOP_DATA_DIR/custom" "c1 system screen_off_timeout 600000"
check "--custom-add: original captured" has "$DOP_DATA_DIR/original" c1=30000
OUT=$(svc --custom-add system 'bad name' 1)
check "--custom-add bad target: rejected" eval 'outhas error=bad-target && outhas rc=1'
OUT=$(svc --custom-del c1)
check "--custom-del c1: removed, value left" eval 'outhas rc=0 && ! grep -q "^c1 " "$DOP_DATA_DIR/custom" && test "$(sget system screen_off_timeout)" = 600000'

# Custom add (new id) and delete need the apply lock to clear the id's
# managed mark and original; while another live process holds it they
# answer error=busy and change nothing.
newcase custom-busy
svc --custom-add system screen_off_timeout 600000 >/dev/null
for _f in custom original managed; do cp "$DOP_DATA_DIR/$_f" "$C/$_f.before"; done
sleep 30 &
_holder=$!
mkdir -p "$DOP_DATA_DIR/run/locks/apply"
echo "$_holder" >"$DOP_DATA_DIR/run/locks/apply/pid"
OUT=$(svc --custom-del c1)
check "--custom-del with the apply lock busy: rc=1 error=busy" eval 'outhas rc=1 && outhas error=busy'
check "--custom-del with the apply lock busy: custom list, managed mark and original kept" eval 'cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom" && cmp -s "$C/managed.before" "$DOP_DATA_DIR/managed" && cmp -s "$C/original.before" "$DOP_DATA_DIR/original"'
OUT=$(svc --custom-add system example_new 5)
check "--custom-add of a new key with the apply lock busy: rc=1 error=busy, nothing added" eval 'outhas rc=1 && outhas error=busy && cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom"'
check "busy custom add/del: lock left to its owner" has "$DOP_DATA_DIR/run/locks/apply/pid" "$_holder"
kill "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null
OUT=$(svc --custom-add system example_new 5)
check "--custom-add with the apply lock free: added and applied" eval 'outhas rc=0 && outhas id=c2 && outhas applied=1 && test "$(sget system example_new)" = 5'
OUT=$(svc --custom-del c1)
check "--custom-del with the apply lock free: removed with its mark and original" eval 'outhas rc=0 && ! grep -q "^c1 " "$DOP_DATA_DIR/custom" && hasnt "$DOP_DATA_DIR/managed" c1 && ! grep -q "^c1=" "$DOP_DATA_DIR/original"'
check "custom add/del: apply lock released" test ! -e "$DOP_DATA_DIR/run/locks/apply"

# Restore Original puts custom values back with the same rules as
# uninstall.sh: any custom-charset value; an empty one only for a property.
newcase restore-custom
echo abc >"$FAKE/settings/system/example_mode"
echo "a,b" >"$FAKE/props/persist.example.list"
echo >"$FAKE/settings/system/example_empty"
svc --custom-add system example_mode xyz >/dev/null
svc --custom-add prop persist.example.list c,d >/dev/null
svc --custom-add system example_empty 5 >/dev/null
OUT=$(svc --restore)
check "--restore custom: rc=0 restored=2" eval 'outhas rc=0 && outhas restored=2'
check "--restore custom: text value back" test "$(sget system example_mode)" = abc
check "--restore custom: property with , back" test "$(cat "$FAKE/props/persist.example.list")" = "a,b"
check "--restore custom: empty setting left as it is" test "$(sget system example_empty)" = 5

# A value over several lines must not reach the snapshot, where its second
# line would read as the original of another key.
newcase multiline
svc --config adb_enabled 1 >/dev/null
printf 'a\nadb_enabled=1\n' >"$FAKE/settings/system/screen_off_timeout"
svc --custom-add system screen_off_timeout 600000 >/dev/null
check "multi-line value: no foreign line in the snapshot" has "$DOP_DATA_DIR/original" adb_enabled=0
check "multi-line value: snapshot holds one adb_enabled line" test "$(grep -c '^adb_enabled=' "$DOP_DATA_DIR/original")" = 1
check "multi-line value: not kept as c1's original" eval '! grep -q "^c1=" "$DOP_DATA_DIR/original"'
check "multi-line value: key still written and managed" eval 'test "$(sget system screen_off_timeout)" = 600000 && has "$DOP_DATA_DIR/managed" c1'
newcase multiline-capture
mkdir -p "$DOP_DATA_DIR"
echo "c1 system screen_off_timeout 600000" >"$DOP_DATA_DIR/custom"
printf 'a\nadb_enabled=1\n' >"$FAKE/settings/system/screen_off_timeout"
MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; load_config; capture_originals' >/dev/null 2>&1
check "multi-line value at capture: snapshot taken without it" eval 'has "$DOP_DATA_DIR/original" adb_enabled=0 && ! grep -q -e "^c1=" -e "^adb_enabled=1" "$DOP_DATA_DIR/original"'

# A failed write (full /data, here a file size limit) must keep the old
# file. Only the module call runs under the limit; checks run outside it.
limited() { (trap '' XFSZ; ulimit -f "$1"; shift; "$@") >/dev/null 2>&1; }
common() { MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; load_config; '"$1"; }
newcase wfail
svc --config adb_enabled 1 >/dev/null
limited 0 sh "$M/service.sh" --snapshot
check "write failure: --snapshot keeps the snapshot" has "$DOP_DATA_DIR/original" adb_enabled=0
limited 0 common 'set_touched adbinput 1'
check "write failure: set_touched keeps the managed list" has "$DOP_DATA_DIR/managed" adb_enabled
limited 0 common 'drop_original c9'
check "write failure: drop_original keeps the snapshot" has "$DOP_DATA_DIR/original" adb_enabled=0
_i=0
while [ "$_i" -lt 60 ]; do
  echo "# padding line $_i so the config is well over two kilobytes long ......"
  _i=$((_i + 1))
done >>"$DOP_DATA_DIR/config"
echo "adbinput=skip" >>"$DOP_DATA_DIR/config"
cp "$DOP_DATA_DIR/config" "$C/config.before"
limited 1 sh "$M/service.sh" --config adbinput 1
check "write failure: --config keeps the whole config" cmp -s "$C/config.before" "$DOP_DATA_DIR/config"
: >"$DOP_DATA_DIR/custom"
_i=1
while [ "$_i" -le 30 ]; do
  echo "c$_i system example_setting_with_a_long_name_number_${_i}_for_the_custom_file_size 1" >>"$DOP_DATA_DIR/custom"
  _i=$((_i + 1))
done
cp "$DOP_DATA_DIR/custom" "$C/custom.before"
limited 1 sh "$M/service.sh" --custom-add system example_other 2
check "write failure: --custom-add keeps the whole custom list" cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom"
check "write failure: no temp files left" test -z "$(find "$DOP_DATA_DIR" -name '*.tmp.*')"
# The snapshot or the managed list cannot be written (here: a big file under
# a size limit): the key must not be changed or marked managed, the error is
# logged once per key, and two passes in one process log it once.
twopass() { sh -c 'set -- --status; . "$0" >/dev/null; check_keys adb_enabled; check_keys adb_enabled' "$M/service.sh"; }
pad() {
  _i=0
  while [ "$_i" -lt 60 ]; do
    echo "example_pad_$_i=a line that only makes this file larger than two kilobytes"
    _i=$((_i + 1))
  done >>"$1"
}
newcase nosnap
mkdir -p "$DOP_DATA_DIR/logs"
echo adb_enabled=1 >"$DOP_DATA_DIR/config"
: >"$DOP_DATA_DIR/managed"
pad "$DOP_DATA_DIR/original"
: >"$DOP_DATA_DIR/logs/service.log"
limited 1 twopass
check "original not saved: key not changed" test "$(sget global adb_enabled)" = 0
check "original not saved: key not marked managed" hasnt "$DOP_DATA_DIR/managed" adb_enabled
check "original not saved: logged once for two passes" test "$(grep -c 'adb_enabled: the original value could not be saved' "$DOP_DATA_DIR/logs/service.log")" = 1
check "original not saved: status Not Working" eval 'grep -q "^description=.* - Not Working$" "$M/module.prop"'
twopass >/dev/null 2>&1
check "original saved again: key written and managed" eval 'test "$(sget global adb_enabled)" = 1 && has "$DOP_DATA_DIR/managed" adb_enabled && has "$DOP_DATA_DIR/original" adb_enabled=0'
newcase nomanaged
mkdir -p "$DOP_DATA_DIR/logs"
echo adb_enabled=1 >"$DOP_DATA_DIR/config"
: >"$DOP_DATA_DIR/managed"
pad "$DOP_DATA_DIR/managed"
: >"$DOP_DATA_DIR/logs/service.log"
limited 1 twopass
check "managed list not saved: key not changed" test "$(sget global adb_enabled)" = 0
check "managed list not saved: logged once for two passes" test "$(grep -c 'adb_enabled: the original value could not be saved' "$DOP_DATA_DIR/logs/service.log")" = 1
newcase nosnapshot
svc --config adb_enabled 1 >/dev/null
pad "$DOP_DATA_DIR/original"
cp "$DOP_DATA_DIR/original" "$C/original.before"
OUT=$( (trap '' XFSZ; ulimit -f 1; sh "$M/service.sh" --snapshot) 2>/dev/null)
check "--snapshot write failure: rc=1, not counted as snapped" eval 'outhas rc=1 && outhas snapped=0 && outhas failed=1'
check "--snapshot write failure: snapshot unchanged" cmp -s "$C/original.before" "$DOP_DATA_DIR/original"

# A printf that loses the data and still exits 0 (an external printf on a
# full file system does that): every writer must notice the short file and
# keep the old one. Here printf is a function that drops its first line
# and writes the rest.
lossy() { MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; load_config; printf() { if [ -z "$_lp" ]; then _lp=1; return 0; fi; command printf "$@"; }; '"$1" >/dev/null 2>&1; }
newcase lossy
svc --config adb_enabled 1 >/dev/null
svc --custom-add system example_mode 5 >/dev/null
for _f in config original managed custom; do cp "$DOP_DATA_DIR/$_f" "$C/$_f.before"; done
lossy 'write_cfg adbinput 1'
check "silent short write: write_cfg keeps the config" cmp -s "$C/config.before" "$DOP_DATA_DIR/config"
lossy 'set_original adb_enabled 5'
check "silent short write: set_original keeps the snapshot" cmp -s "$C/original.before" "$DOP_DATA_DIR/original"
lossy 'drop_original adb_enabled'
check "silent short write: drop_original keeps the snapshot" cmp -s "$C/original.before" "$DOP_DATA_DIR/original"
lossy 'set_touched adbinput 1'
check "silent short write: set_touched keeps the managed list" cmp -s "$C/managed.before" "$DOP_DATA_DIR/managed"
sh -c 'set -- --status; . "$0" >/dev/null; printf() { if [ -z "$_lp" ]; then _lp=1; return 0; fi; command printf "$@"; }; write_custom "" c9 system example_other 1' "$M/service.sh" >/dev/null 2>&1
check "silent short write: write_custom keeps the custom list" cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom"
rm -f "$DOP_DATA_DIR/original" "$DOP_DATA_DIR/managed"
lossy 'capture_originals'
check "silent short write: capture_originals leaves no short snapshot" test ! -e "$DOP_DATA_DIR/original"
cp "$C/original.before" "$DOP_DATA_DIR/original"
lossy 'ensure_touched'
check "silent short write: ensure_touched leaves no short managed list" test ! -e "$DOP_DATA_DIR/managed"
check "silent short write: no temp files left" test -z "$(find "$DOP_DATA_DIR" -name '*.tmp.*')"

newcase wfail-capture
limited 0 common 'capture_originals'
check "write failure: capture_originals leaves no empty snapshot" test ! -e "$DOP_DATA_DIR/original"
newcase wfail-touched
mkdir -p "$DOP_DATA_DIR"
echo adb_enabled=1 >"$DOP_DATA_DIR/config"
echo adb_enabled=0 >"$DOP_DATA_DIR/original"
limited 0 common 'ensure_touched'
check "write failure: ensure_touched leaves no empty managed list" test ! -e "$DOP_DATA_DIR/managed"

# A hand-edited config may end without a newline: a setting that
# ensure_config adds must not join that last line.
newcase nonewline
mkdir -p "$DOP_DATA_DIR"
printf 'adb_enabled=1\nprofile=balanced\nlog_level=1\nmock_location_app=skip\nadbinput=0' >"$DOP_DATA_DIR/config"
OUT=$(common 'ensure_config; load_config; echo "adbinput=$CFG_adbinput engine=$CFG_engine bad=$CFG_BAD"' 2>&1)
check "config without a final newline: last value kept by ensure_config" outhas "adbinput=0 engine=auto bad="
check "config without a final newline: missing setting added on its own line" has "$DOP_DATA_DIR/config" engine=auto
printf 'adb_enabled=1\nprofile=balanced\nlog_level=1\nmock_location_app=skip\nengine=poll\n' >"$DOP_DATA_DIR/config"
cp "$DOP_DATA_DIR/config" "$C/config.before"
common 'ensure_config' >/dev/null 2>&1
check "complete config with a final newline: ensure_config leaves it byte for byte" cmp -s "$C/config.before" "$DOP_DATA_DIR/config"

# A package name holding "rror" (com.example.mirror) is a holder, not
# appops error text; real error answers still read as unreadable.
newcase mirror
: >"$FAKE/pkgs/com.example.mirror"
svc --config mock_location_app com.example.mirror >/dev/null
OUT=$(svc --status)
check "mock app com.example.mirror: read back and matching" eval 'outhas LIVE_mock_location_app=com.example.mirror && outhas MATCH_mock_location_app=1'
holders() { common 'if mock_holders; then echo "holders=$MOCK"; else echo holders=fail; fi' 2>&1; }
printf 'Error: Unknown operation string: android:mock_location\n' >"$FAKE/appops-out"
check "appops answer 'Error: ...': unreadable" test "$(holders)" = holders=fail
printf 'cmd: Failure calling service appops: Failed transaction (2147483646)\n' >"$FAKE/appops-out"
check "appops answer 'Failure calling service': unreadable" test "$(holders)" = holders=fail
printf 'Exception occurred while executing query-op:\njava.lang.IllegalStateException\n\tat com.android.server.appop.AppOpsService.onShellCommand(AppOpsService.java:1)\n' >"$FAKE/appops-out"
check "appops answer with an exception trace: unreadable" test "$(holders)" = holders=fail
printf 'java.lang.OutOfMemoryError\n' >"$FAKE/appops-out"
check "appops answer naming a java Error: unreadable" test "$(holders)" = holders=fail
printf 'No operations.\n' >"$FAKE/appops-out"
check "appops answer 'No operations.': no holder" test "$(holders)" = holders=none
rm -f "$FAKE/appops-out"
newcase mirror-uninstall
mkdir -p "$DOP_DATA_DIR" "$FAKE/appops"
: >"$FAKE/pkgs/com.example.mirror"
: >"$FAKE/pkgs/com.example.other"
: >"$FAKE/appops/com.example.mirror"
echo mock_location_app=com.example.other >"$DOP_DATA_DIR/original"
echo mock_location_app >"$DOP_DATA_DIR/managed"
sh "$M/uninstall.sh" >/dev/null 2>&1
check "uninstall.sh with com.example.mirror holding the app op: original app back" eval 'test -f "$FAKE/appops/com.example.other" && test ! -f "$FAKE/appops/com.example.mirror"'
_i=0
while [ -d "$DOP_DATA_DIR" ] && [ "$_i" -lt 50 ]; do
  sleep 0.2
  _i=$((_i + 1))
done

# A custom value holding "Exception" reads back as cmd's failure text, so it
# is refused; one already stored is ignored without breaking the rest.
newcase exception-value
OUT=$(svc --custom-add system example_mode Exception)
check "--custom-add value Exception: refused" eval 'outhas error=bad-value && outhas rc=1 && test ! -s "$DOP_DATA_DIR/custom"'
OUT=$(svc --custom-add system example_mode ExampleException1)
check "--custom-add value containing Exception: refused" eval 'outhas error=bad-value && outhas rc=1'
OUT=$(svc --custom-add system example_mode except.ion-1)
check "--custom-add ordinary value: accepted" eval 'outhas rc=0 && has "$DOP_DATA_DIR/custom" "c1 system example_mode except.ion-1"'
mkdir -p "$DOP_EXPORT_DIR"
printf 'custom=system example_other Exception\ncustom=system example_third 7\n' >"$DOP_EXPORT_DIR/example.txt"
OUT=$(svc --import example.txt)
check "--import custom value Exception: skipped, the valid line added" eval 'outhas skipped=1 && outhas changed=1 && ! grep -q Exception "$DOP_DATA_DIR/custom"'
newcase exception-stored
mkdir -p "$DOP_DATA_DIR"
printf 'c1 system example_mode Exception\nc2 system example_ok 5\n' >"$DOP_DATA_DIR/custom"
OUT=$(svc --status)
check "stored custom value Exception: --status rc=0, the line ignored, the next one kept" eval 'outhas rc=0 && outhas "CUSTOM_KEYS=c2"'
OUT=$(MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; ensure_config; load_config; ensure_touched; capture_originals; echo "keys=$CUSTOM_KEYS"' 2>&1)
check "stored custom value Exception: boot steps run, c2 still managed" outhas "keys=c2"
svc --custom-add system example_new 1 >/dev/null
check "stored custom value Exception: dropped from the file by the next custom write" eval '! grep -q "^c1 " "$DOP_DATA_DIR/custom" && has "$DOP_DATA_DIR/custom" "c2 system example_ok 5"'

# adb_enabled=usb. cable <online> <usb_type> <udc state> sets the fake sysfs.
cable() {
  mkdir -p "$FAKE/sys/power_supply/usb" "$FAKE/sys/udc/a600000.dwc3"
  echo "$1" >"$FAKE/sys/power_supply/usb/online"
  echo "$2" >"$FAKE/sys/power_supply/usb/usb_type"
  echo "$3" >"$FAKE/sys/udc/a600000.dwc3/state"
}
T_SDP='Unknown [SDP] DCP CDP ACA C PD PD_DRP PD_PPS BrickID'
T_PD='Unknown SDP DCP CDP ACA C [PD] PD_DRP PD_PPS BrickID'
T_PPS='Unknown SDP DCP CDP ACA C PD PD_DRP [PD_PPS] BrickID'
T_NONE='[Unknown] SDP DCP CDP ACA C PD PD_DRP PD_PPS BrickID'

# A laptop USB-C port with a PD contract reads [PD] like a charger; only the
# UDC shows the computer. Turning adb on makes the UDC drop for a moment:
# the module must not take that for an unplug (v11 looped every ~2 s).
newcase usb-pd-laptop
cable 1 "$T_PD" configured
OUT=$(svc --config adb_enabled usb)
check "usb, PD laptop: adb turned on" eval 'outhas rc=0 && test "$(sget global adb_enabled)" = 1'
: >"$FAKE/udc-reenum"
echo "not attached" >"$FAKE/sys/udc/a600000.dwc3/state"
OUT=$(svc --apply)
check "usb, PD laptop, UDC re-enumerating: adb stays on" eval 'outhas applied=0 && test "$(sget global adb_enabled)" = 1'
OUT=$(svc --status)
check "usb, PD laptop, UDC re-enumerating: status cable 1, match" eval 'outhas USB_CABLE=1 && outhas MATCH_adb_enabled=1'
echo default >"$FAKE/sys/udc/a600000.dwc3/state"
OUT=$(svc --apply)
check "usb, PD laptop, UDC default: adb stays on" eval 'outhas applied=0 && test "$(sget global adb_enabled)" = 1'
cable 0 "$T_NONE" "not attached"
OUT=$(svc --apply)
check "usb, unplugged from the PD laptop: adb off at once" eval 'outhas applied=1 && test "$(sget global adb_enabled)" = 0'
check "usb, unplugged: latch cleared" test ! -f "$DOP_DATA_DIR/run/usb-latch"
cable 1 "$T_PD" "not attached"
OUT=$(svc --apply)
check "usb, PD wall charger: adb stays off" eval 'outhas applied=0 && test "$(sget global adb_enabled)" = 0'
cable 1 "$T_PPS" "not attached"
OUT=$(svc --apply)
check "usb, PPS wall charger: adb stays off" test "$(sget global adb_enabled)" = 0
rm -f "$FAKE/udc-reenum"
cable 1 "$T_SDP" "not attached"
OUT=$(svc --apply)
check "usb, USB-A computer port (SDP): adb on before USB set-up" eval 'outhas applied=1 && test "$(sget global adb_enabled)" = 1'
cable 0 "$T_NONE" "not attached"
svc --apply >/dev/null
check "usb, unplugged from the USB-A port: adb off" test "$(sget global adb_enabled)" = 0
# Without an online file (UDC only) the latch ends after USB_LATCH_NA
# seconds of "not attached": a computer would have set the USB up again.
rm -rf "$FAKE/sys/power_supply"
echo configured >"$FAKE/sys/udc/a600000.dwc3/state"
svc --apply >/dev/null
check "usb, UDC only: computer seen" test "$(sget global adb_enabled)" = 1
echo "not attached" >"$FAKE/sys/udc/a600000.dwc3/state"
svc --apply >/dev/null
check "usb, UDC only, just not attached: adb stays on" eval 'test "$(sget global adb_enabled)" = 1 && grep -q "^na " "$DOP_DATA_DIR/run/usb-latch"'
read -r _up _ </proc/uptime
echo "na $((${_up%%.*} - 11))" >"$DOP_DATA_DIR/run/usb-latch"
svc --apply >/dev/null
check "usb, UDC only, not attached for 11 s: adb off" eval 'test "$(sget global adb_enabled)" = 0 && test ! -f "$DOP_DATA_DIR/run/usb-latch"'
echo addressed >"$FAKE/sys/udc/a600000.dwc3/state"
svc --apply >/dev/null
check "usb, UDC only, addressed without a latch: still off" test "$(sget global adb_enabled)" = 0

# Off delay: after the daemon saw the computer go away (run/usb-off holds the
# uptime), USB debugging stays as it is for USB_OFF_DELAY seconds, so the
# write never lands in the reconfigure Android does itself after an unplug.
newcase usb-off-delay
cable 1 "$T_SDP" configured
svc --config adb_enabled usb >/dev/null
check "usb off delay: on with a computer" test "$(sget global adb_enabled)" = 1
cable 0 "$T_NONE" "not attached"
read -r _up _ </proc/uptime
echo "${_up%%.*}" >"$DOP_DATA_DIR/run/usb-off"
OUT=$(svc --apply)
check "usb off delay: just unplugged, adb left on" eval 'outhas applied=0 && test "$(sget global adb_enabled)" = 1'
OUT=$(svc --status)
check "usb off delay: status USB_WAIT=off, WANT hold, match" eval 'outhas USB_WAIT=off && outhas WANT_adb_enabled=hold && outhas MATCH_adb_enabled=1'
echo "$((${_up%%.*} - 11))" >"$DOP_DATA_DIR/run/usb-off"
OUT=$(svc --apply)
check "usb off delay: out for 11 s, adb off" eval 'outhas applied=1 && test "$(sget global adb_enabled)" = 0'
OUT=$(svc --status)
check "usb off delay: then status USB_WAIT empty, match" eval 'outhas USB_WAIT= && outhas MATCH_adb_enabled=1'
echo junk >"$DOP_DATA_DIR/run/usb-off"
svc --config adb_enabled 1 >/dev/null
svc --config adb_enabled usb >/dev/null
check "usb off delay: unreadable usb-off file, off at once" test "$(sget global adb_enabled)" = 0

# usb_watch (daemon side), run on its own: the unplug writes run/usb-off, a
# replug inside the delay removes it, the end of the delay makes the global
# keys due.
newcase usb-watch
mkdir -p "$DOP_DATA_DIR/run"
sed -n '/^CABLE_LAST=""/,/^}/p' "$M/service.sh" >"$C/usbwatch.sh"
uw() {
  MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; . "$1"; CFG_adb_enabled=usb DG=0 DUE_G=5
    for step in $2; do
      case "$step" in
        in) echo 1 >"$FAKE/sys/power_supply/usb/online"; echo configured >"$FAKE/sys/udc/a600000.dwc3/state" ;;
        out) echo 0 >"$FAKE/sys/power_supply/usb/online"; echo "not attached" >"$FAKE/sys/udc/a600000.dwc3/state" ;;
        expire) USB_OFF_AT=1 ;;
        locked) now_up; echo "$NOW" >"$USB_UNLOCK" ;;
        unlocked) rm -f "$USB_UNLOCK" ;;
        w) DG=0; usb_watch; printf "%s " "$DG" ;;
      esac
    done
    [ -f "$USB_OFF" ] && printf off
    echo' sh "$C/usbwatch.sh" "$1" 2>&1
}
cable 1 "$T_SDP" configured
check "usb_watch: plug-in, no off file" test "$(uw 'in w')" = "1 "
check "usb_watch: unplug writes run/usb-off, keys due" test "$(uw 'in w out w')" = "1 1 off"
check "usb_watch: still out, nothing due until the delay ends" test "$(uw 'in w out w w')" = "1 1 0 off"
check "usb_watch: end of the delay makes the keys due" test "$(uw 'in w out w expire w')" = "1 1 1 off"
check "usb_watch: replug inside the delay removes run/usb-off" test "$(uw 'in w out w in w')" = "1 1 1 "
check "usb_watch: waiting for the unlock, a look now, then not before USB_POLL" test "$(uw 'in w locked w w')" = "1 1 0 "
check "usb_watch: unplug while waiting for the unlock removes the wait" eval 'uw "in w locked out w" >/dev/null; test ! -f "$DOP_DATA_DIR/run/usb-unlock"'
grep -q "off in 10s unless it comes back" "$DOP_DATA_DIR/logs/service.log" 2>/dev/null
check "usb_watch: unplug logged with the delay" test $? = 0

# lock_busy: a daemon check that keeps finding the apply lock busy is logged
# once after 10 s (the v12 log showed "connected" and then nothing).
newcase lock-busy
mkdir -p "$DOP_DATA_DIR/run/locks/apply"
echo 4242 >"$DOP_DATA_DIR/run/locks/apply/pid"
sed -n '/^lock_busy() {/,/^}/p' "$M/service.sh" >"$C/lockbusy.sh"
OUT=$(MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; . "$1"; BUSY_SINCE=0 BUSY_LOGGED=0
  lock_busy; echo "s=$BUSY_SINCE l=$BUSY_LOGGED"; now_up; BUSY_SINCE=$((NOW - 11))
  lock_busy; echo "l=$BUSY_LOGGED"; lock_busy' sh "$C/lockbusy.sh" 2>&1)
check "lock_busy: first miss only noted, logged after 10 s, once" eval 'outhas "l=1" && ! outhas "s=0 l=0" && test "$(grep -c "Apply lock busy for 11s (held by pid 4242)" "$DOP_DATA_DIR/logs/service.log")" = 1'

# Plug-in while the phone is locked: USB debugging waits for the unlock (an
# earlier switch starts MTP while locked and the computer sees no storage).
newcase usb-locked
cable 0 "$T_NONE" "not attached"
svc --config adb_enabled usb >/dev/null
: >"$FAKE/locked"
cable 1 "$T_SDP" "not attached"
OUT=$(svc --apply)
check "usb locked: plug-in while locked, adb stays off" eval 'outhas applied=0 && test "$(sget global adb_enabled)" = 0'
check "usb locked: waiting file written and logged" eval 'test -f "$DOP_DATA_DIR/run/usb-unlock" && grep -q "turns on after the unlock" "$DOP_DATA_DIR/logs/service.log"'
OUT=$(svc --status)
check "usb locked: status USB_WAIT=unlock, match" eval 'outhas USB_WAIT=unlock && outhas MATCH_adb_enabled=1'
svc --apply >/dev/null
check "usb locked: logged once" test "$(grep -c "turns on after the unlock" "$DOP_DATA_DIR/logs/service.log")" = 1
rm -f "$FAKE/locked"
OUT=$(svc --apply)
check "usb locked: unlocked, adb on, waiting file removed" eval 'outhas applied=1 && test "$(sget global adb_enabled)" = 1 && test ! -f "$DOP_DATA_DIR/run/usb-unlock"'
: >"$FAKE/dumpsys.log"
: >"$FAKE/locked"
svc --apply >/dev/null
check "usb locked: adb already on, locked again, no lock lookup and adb stays on" eval '! grep -q trust "$FAKE/dumpsys.log" && test "$(sget global adb_enabled)" = 1'
svc --config adb_enabled 1 >/dev/null
check "usb locked: plain on (not usb) is never held by the lock" test "$(sget global adb_enabled)" = 1

# Wireless debugging. wifi <up|down> [bssid] sets the interface and the
# answer of `cmd wifi status`; the key store trusts aa:bb:cc:00:11:22.
wifi() {
  mkdir -p "$FAKE/sys/net/wlan0"
  if [ "$1" = up ]; then
    echo up >"$FAKE/sys/net/wlan0/operstate"
    printf 'Wifi is enabled\nWifi is connected to "Home"\nWifiInfo: SSID: "Home", BSSID: %s, MAC: 12:34:56:78:9a:bc, IP: /192.168.1.23, Security type: 2\n' "$2" >"$FAKE/wifi-status"
  else
    echo dormant >"$FAKE/sys/net/wlan0/operstate"
    printf 'Wifi is enabled\nWifi is not connected\n' >"$FAKE/wifi-status"
  fi
  printf '<?xml version="1.0"?>\n<keyStore version="1"><adbKey key="QAAAA" lastConnection="1"/><wifiAP bssid="aa:bb:cc:00:11:22"/></keyStore>\n' >"$DOP_ADB_KEYSTORE"
}
cmds() { _n=$(grep -c "wifi status" "$FAKE/cmd.log" 2>/dev/null); echo "${_n:-0}"; }

newcase wifi
wifi up aa:bb:cc:00:11:22
OUT=$(svc --config adb_wifi_enabled 1)
check "wifi, trusted network: --config 1 turns it on" eval 'outhas rc=0 && outhas applied=1 && test "$(sget global adb_wifi_enabled)" = 1'
check "wifi: original captured" has "$DOP_DATA_DIR/original" adb_wifi_enabled=null
echo 37145 >"$FAKE/props/service.adb.tls.port"
OUT=$(svc --status)
check "wifi, on: status shows the address and the network" eval 'outhas WIFI_ADDR=192.168.1.23:37145 && outhas WIFI_NET=trusted && outhas MATCH_adb_wifi_enabled=1'
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
rm -f "$FAKE/props/service.adb.tls.port"
OUT=$(svc --status)
check "wifi, off on a trusted network: no drift, no address" eval 'outhas MATCH_adb_wifi_enabled=1 && outhas WIFI_ADDR= && outhas DRIFT=0'
OUT=$(svc --apply)
check "wifi: Apply Now turns it on again (trusted)" eval 'outhas applied=1 && test "$(sget global adb_wifi_enabled)" = 1'
wifi up 66:77:88:99:aa:bb
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
OUT=$(svc --apply)
check "wifi, untrusted network: left off" eval 'outhas applied=0 && test "$(sget global adb_wifi_enabled)" = 0'
check "wifi, untrusted network: logged" grep -q "not trusted yet - left off" "$DOP_DATA_DIR/logs/service.log"
OUT=$(svc --status)
check "wifi, untrusted network: status says so" outhas WIFI_NET=untrusted
OUT=$(svc --wifi-on)
check "wifi: --wifi-on on an untrusted network writes it (Android asks)" eval 'outhas rc=0 && outhas net=untrusted && test "$(sget global adb_wifi_enabled)" = 1'
OUT=$(svc --wifi-off)
check "wifi: --wifi-off" eval 'outhas rc=0 && test "$(sget global adb_wifi_enabled)" = 0'
wifi down
: >"$FAKE/cmd.log"
OUT=$(svc --apply)
check "wifi, interface down: left off, Wi-Fi service not asked" eval 'test "$(sget global adb_wifi_enabled)" = 0 && test "$(cmds)" = 0'
OUT=$(svc --wifi-on)
check "wifi, not connected: --wifi-on refused" eval 'outhas rc=1 && outhas error=no-wifi && test "$(sget global adb_wifi_enabled)" = 0'
OUT=$(svc --status)
check "wifi, not connected: status none" outhas WIFI_NET=none
wifi up aa:bb:cc:00:11:22
echo 1 >"$FAKE/settings/global/adb_wifi_enabled"
OUT=$(svc --config adb_wifi_enabled 0)
check "wifi: config 0 turns it off" eval 'outhas applied=1 && test "$(sget global adb_wifi_enabled)" = 0'
OUT=$(svc --wifi-on)
check "wifi, kept off: --wifi-on refused" eval 'outhas rc=1 && outhas error=kept-off && test "$(sget global adb_wifi_enabled)" = 0'
OUT=$(svc --config adb_wifi_enabled bogus)
check "wifi: invalid value refused" outhas rc=1

# Pairing: Developer Options shown while the screen is open, then hidden.
newcase wifi-pair
wifi up aa:bb:cc:00:11:22
svc --config development_settings_enabled 0 >/dev/null
OUT=$(svc --wifi-pair)
check "pair: rc=0, Developer Options shown" eval 'outhas rc=0 && test "$(sget global development_settings_enabled)" = 1'
check "pair: the Wireless debugging screen opened" grep -q 'show_fragment com.android.settings.development.WirelessDebuggingFragment' "$FAKE/am.log"
check "pair: window file holds the value from before" eval 'read -r _u _p <"$DOP_DATA_DIR/run/wifi-pair" && test "$_p" = 0'
OUT=$(svc --apply)
check "pair: Apply Now does not hide them during the window" test "$(sget global development_settings_enabled)" = 1
OUT=$(svc --status)
check "pair: status WIFI_PAIR=1" outhas WIFI_PAIR=1
OUT=$(svc --wifi-pair)
check "pair: a second tap keeps the value from before the first" eval 'read -r _u _p <"$DOP_DATA_DIR/run/wifi-pair" && test "$_p" = 0'
OUT=$(svc --wifi-pair-done)
check "pair done: hidden again, window closed" eval 'outhas rc=0 && test "$(sget global development_settings_enabled)" = 0 && test ! -f "$DOP_DATA_DIR/run/wifi-pair"'
OUT=$(svc --status)
check "pair done: status WIFI_PAIR=0" outhas WIFI_PAIR=0
OUT=$(svc --wifi-pair-done)
check "pair done without a window: rc=0, nothing changed" eval 'outhas rc=0 && test "$(sget global development_settings_enabled)" = 0'
svc --wifi-pair >/dev/null
echo "1 0" >"$DOP_DATA_DIR/run/wifi-pair"
svc --apply >/dev/null
check "pair: window over (timeout) - the next check hides them" eval 'test "$(sget global development_settings_enabled)" = 0 && test ! -f "$DOP_DATA_DIR/run/wifi-pair"'
: >"$FAKE/am-fail"
OUT=$(svc --wifi-pair)
check "pair: screen missing - error, hidden again" eval 'outhas error=no-screen && outhas rc=1 && test "$(sget global development_settings_enabled)" = 0 && test ! -f "$DOP_DATA_DIR/run/wifi-pair"'
rm -f "$FAKE/am-fail"
# Developer Options not managed: the value from before comes back.
svc --config development_settings_enabled skip >/dev/null
echo 0 >"$FAKE/settings/global/development_settings_enabled"
svc --wifi-pair >/dev/null
check "pair, not managed: shown" test "$(sget global development_settings_enabled)" = 1
svc --wifi-pair-done >/dev/null
check "pair done, not managed: the value from before (0) is back" test "$(sget global development_settings_enabled)" = 0
echo 1 >"$FAKE/settings/global/development_settings_enabled"
svc --wifi-pair >/dev/null
svc --wifi-pair-done >/dev/null
check "pair, not managed, visible before: stays visible" test "$(sget global development_settings_enabled)" = 1
# The daemon: the end of the window makes a check due.
svc --config development_settings_enabled 0 >/dev/null
svc --wifi-pair >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
T=1800 DG=0
pair_cap
echo "cap=$T"
echo "1 0" >"$PAIR_FILE"
pair_watch
echo "due=$DG"
check_keys "$KEYS"
echo "dev=$(settings get global development_settings_enabled)"' "$M/service.sh" 2>&1)
check "pair daemon: wait capped to the window" eval 'case "$OUT" in *cap=30[0-9]*|*cap=29[0-9]*) true ;; *) false ;; esac'
check "pair daemon: window over - global keys due" outhas due=1
check "pair daemon: then hidden" outhas dev=0

# Restore Original and uninstall never turn it on.
newcase wifi-restore
wifi up aa:bb:cc:00:11:22
echo 1 >"$FAKE/settings/global/adb_wifi_enabled"
svc --config adb_wifi_enabled 0 >/dev/null
check "wifi restore setup: original 1, now 0" eval 'has "$DOP_DATA_DIR/original" adb_wifi_enabled=1 && test "$(sget global adb_wifi_enabled)" = 0'
svc --restore >/dev/null
check "wifi: Restore Original does not turn it on" test "$(sget global adb_wifi_enabled)" = 0

# The daemon's rules: an off on the same network stays off; a new connect
# turns it on again; Android turning it off twice in a row is final.
newcase wifi-daemon
wifi up aa:bb:cc:00:11:22
svc --config adb_wifi_enabled 1 >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
WIFI_UP_LAST=1
WIFI_ARM=0
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
check_keys adb_wifi_enabled
echo "same=$(settings get global adb_wifi_enabled)"
echo dormant >"$FAKE/sys/net/wlan0/operstate"
wifi_watch
echo up >"$FAKE/sys/net/wlan0/operstate"
wifi_watch
echo "armed=$WIFI_ARM due=$((WIFI_DUE_AT - NOW))"
check_keys adb_wifi_enabled
echo "reconnect=$(settings get global adb_wifi_enabled)"
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
check_keys adb_wifi_enabled
echo "second=$(settings get global adb_wifi_enabled)"
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
check_keys adb_wifi_enabled
echo "third=$(settings get global adb_wifi_enabled) arm=$WIFI_ARM"' "$M/service.sh" 2>&1)
check "wifi daemon: turned off on the same network - left off" outhas same=0
check "wifi daemon: interface up again - armed, check due in 5 s" outhas "armed=1 due=5"
check "wifi daemon: after the reconnect - on" outhas reconnect=1
check "wifi daemon: Android turned it off once - on again" outhas second=1
check "wifi daemon: Android turned it off twice - left off" outhas "third=0 arm=0"

# --restore while the daemon runs the event engine: the daemon waits in
# `read -t` on the watcher's FIFO and must stop through its TERM trap
# (watcher killed, FIFO removed, status Stopped), then the original value
# is restored and enforcement stays paused. The watcher is a stand-in
# inotifyd that sends nothing; the daemon watches directories of the case.
gone() {
  for _p in "$@"; do
    [ -r "/proc/$_p/stat" ] || continue
    read -r _ _ _st _ <"/proc/$_p/stat" 2>/dev/null
    [ "$_st" = Z ] || return 1
  done
  return 0
}
if [ "$(id -u)" = 0 ]; then
  skip "--restore with the event engine (runs as root: daemon_detach would move this run into other cgroups)"
elif ! printf 'x\n' | sh -c 'read -t 1 _v 2>/dev/null && [ "$_v" = x ]' 2>/dev/null; then
  skip "--restore with the event engine (this sh has no read -t)"
else
  newcase events-restore
  svc --config adb_enabled 1 >/dev/null
  mkdir -p "$C/sys" "$C/prop"
  printf '#!/bin/sh\nwhile :; do sleep 1; done\n' >"$C/inotifyd"
  sh -c '_i=$1 _s=$2 _p=$3; set -- --status; . "$0" >/dev/null; CMD_INOTIFYD="sh $_i"; SETTINGS_DIR=$_s; PROP_DIR=$_p; daemon_main' \
    "$M/service.sh" "$C/inotifyd" "$C/sys" "$C/prop" >/dev/null 2>&1 &
  _dp=$!
  _bg=$_dp
  _i=0
  while ! grep -q '^MODE=events' "$DOP_DATA_DIR/run/state" 2>/dev/null && [ "$_i" -lt 50 ]; do
    sleep 0.2
    _i=$((_i + 1))
  done
  _wp=$(cat "$DOP_DATA_DIR/run/watcher.pid" 2>/dev/null)
  _bg="$_dp $_wp"
  check "event engine running before --restore" eval 'grep -q "^MODE=events" "$DOP_DATA_DIR/run/state" && test -n "$_wp"'
  OUT=$(svc --restore)
  check "--restore with the event engine: rc=0 restored=1 paused=1" eval 'outhas rc=0 && outhas restored=1 && outhas paused=1'
  check "--restore with the event engine: adb_enabled back to 0" test "$(sget global adb_enabled)" = 0
  check "--restore with the event engine: daemon stopped through its TERM trap" grep -q "Daemon stopping (pid $_dp)" "$DOP_DATA_DIR/logs/service.log"
  check "--restore with the event engine: no daemon or watcher left" gone $_dp $_wp
  check "--restore with the event engine: FIFO removed, status Stopped" eval 'test ! -e "$DOP_DATA_DIR/run/events" && grep -q "^description=.* - Stopped$" "$M/module.prop"'
  kill $_bg 2>/dev/null
  wait "$_dp" 2>/dev/null
  _bg=""
fi

newcase backup
svc --config adb_enabled 1 >/dev/null
OUT=$(svc --export)
_file=$(printf '%s\n' "$OUT" | sed -n 's/^file=//p')
check "--export: file written" eval 'outhas rc=0 && test -n "$_file" && has "$DOP_EXPORT_DIR/$_file" adb_enabled=1'
OUT=$(svc --backups)
check "--backups: lists it" eval 'printf "%s\n" "$OUT" | grep -q "^BACKUP=$_file|"'
svc --config adb_enabled skip >/dev/null
OUT=$(svc --import "$_file")
check "--import: value back in the config" eval 'outhas rc=0 && has "$DOP_DATA_DIR/config" adb_enabled=1'

newcase install
OUT=$(MODPATH="$M" sh -c 'ui_print() { :; }; set_perm() { :; }; set_perm_recursive() { :; }; . "$MODPATH/customize.sh"' 2>&1)
check "customize.sh: default config written" has "$DOP_DATA_DIR/config" adb_enabled=1
check "customize.sh: originals captured" has "$DOP_DATA_DIR/original" adb_enabled=0
check "customize.sh: empty managed list" eval 'test -f "$DOP_DATA_DIR/managed" && test ! -s "$DOP_DATA_DIR/managed"'

newcase uninstall
svc --config adb_enabled 1 >/dev/null
sh "$M/uninstall.sh" >/dev/null 2>&1
_i=0
while [ -d "$DOP_DATA_DIR" ] && [ "$_i" -lt 50 ]; do
  sleep 0.2
  _i=$((_i + 1))
done
check "uninstall.sh: adb_enabled restored" test "$(sget global adb_enabled)" = 0
check "uninstall.sh: data directory removed" test ! -d "$DOP_DATA_DIR"

# A refused write: the other settings go back, the snapshot stays (the wait
# between the tries is shortened).
newcase uninstall-refused
svc --config adb_enabled 1 >/dev/null
svc --config development_settings_enabled 0 >/dev/null
sed 's/sleep 5$/sleep 0.1/' "$M/uninstall.sh" >"$M/u.sh"
echo adb_enabled >"$FAKE/refuse"
sh "$M/u.sh" >/dev/null 2>&1
_i=0
while ! grep -q 'snapshot kept' "$DOP_DATA_DIR/logs/uninstall.log" 2>/dev/null && [ "$_i" -lt 50 ]; do
  sleep 0.2
  _i=$((_i + 1))
done
check "uninstall.sh, one write refused: snapshot kept, the setting named" eval 'has "$DOP_DATA_DIR/original" adb_enabled=0 && grep -q "not restored: global/adb_enabled - snapshot kept" "$DOP_DATA_DIR/logs/uninstall.log"'
check "uninstall.sh, one write refused: the others are put back" test "$(sget global development_settings_enabled)" = 1

newcase restore-refused
svc --config adb_enabled 1 >/dev/null
svc --config development_settings_enabled 0 >/dev/null
echo adb_enabled >"$FAKE/refuse"
OUT=$(svc --restore)
check "--restore, one write refused: counted as failed, not as restored" eval 'outhas rc=0 && outhas restored=1 && outhas failed=1'
check "--restore, one write refused: logged" grep -q "ERROR.*adb_enabled could not be put back" "$DOP_DATA_DIR/logs/service.log"

# The mock app from before was uninstalled in the meantime.
for _way in restore uninstall; do
  newcase "mock-gone-$_way"
  : >"$FAKE/pkgs/com.example.new"
  : >"$FAKE/pkgs/com.example.old"
  mkdir -p "$FAKE/appops"
  : >"$FAKE/appops/com.example.old"
  svc --config mock_location_app com.example.new >/dev/null
  rm -f "$FAKE/pkgs/com.example.old"
  if [ "$_way" = restore ]; then
    OUT=$(svc --restore)
    check "--restore, old mock app uninstalled: no mock app, no failure" eval 'outhas failed=0 && test ! -f "$FAKE/appops/com.example.new"'
  else
    # Android refuses the app op for a missing package
    sed 's/^  set) /  set) [ -f "$FAKE\/pkgs\/$2" ] || exit 255; /' "$B/appops" >"$C/appops"
    chmod 755 "$C/appops"
    PATH="$C:$PATH" sh "$M/uninstall.sh" >/dev/null 2>&1
    _i=0
    while [ -d "$DOP_DATA_DIR" ] && [ "$_i" -lt 50 ]; do
      sleep 0.2
      _i=$((_i + 1))
    done
    check "uninstall.sh, old mock app uninstalled: no mock app, data directory removed" eval 'test ! -f "$FAKE/appops/com.example.new" && test ! -d "$DOP_DATA_DIR"'
  fi
done

# Started with a file of the data directory as stdin.
newcase stdin
svc --config adb_enabled 1 >/dev/null
echo 0 >"$FAKE/settings/global/adb_enabled"
OUT=$(sh "$M/service.sh" --apply <"$DOP_DATA_DIR/config" 2>&1)
check "service.sh does not hand its stdin to settings" outhas applied=1

# ensure_config: hand-edited lines with blanks are not overruled by defaults.
newcase config-blanks
mkdir -p "$DOP_DATA_DIR"
printf 'profile = fast\n log_level =2\nengine\t= poll\nmock_location_app = com.example.mock\n' >"$DOP_DATA_DIR/config"
cp "$DOP_DATA_DIR/config" "$C/before"
OUT=$(MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; ensure_config; load_config; echo "$CFG_profile $CFG_log_level $CFG_engine $CFG_mock_location_app"' 2>&1)
check "hand-edited lines with blanks: kept at boot" eval 'outhas "fast 2 poll com.example.mock" && cmp -s "$C/before" "$DOP_DATA_DIR/config"'

# A config change that check_keys read before the daemon handled its event.
newcase config-seen-early
svc --config adb_enabled 1 >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
apply_profile
ACTIVE_ENGINE=$CFG_engine ACTIVE_WIFI=$CFG_adb_wifi_enabled RESELECT=0 WIFI_ARM=0
write_cfg engine poll
write_cfg adb_wifi_enabled 1
load_config
on_config_change
echo "reselect=$RESELECT arm=$WIFI_ARM"
RESELECT=0 WIFI_ARM=0 ACTIVE_ENGINE=$CFG_engine
on_config_change
echo "again=$RESELECT arm=$WIFI_ARM"' "$M/service.sh" 2>&1)
check "config read early by a check: engine switched, wireless debugging armed" outhas "reselect=1 arm=1"
check "config event without a change: neither" outhas "again=0 arm=0"

# A drop and reconnect between two looks: only the change counter shows it.
newcase wifi-quick-drop
wifi up aa:bb:cc:00:11:22
echo 2 >"$FAKE/sys/net/wlan0/carrier_changes"
svc --config adb_wifi_enabled 1 >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
WIFI_ARM=0
wifi_watch
echo "first=$WIFI_ARM"
wifi_watch
echo "same=$WIFI_ARM"
echo 4 >"$FAKE/sys/net/wlan0/carrier_changes"
wifi_watch
echo "drop=$WIFI_ARM due=$((WIFI_DUE_AT - NOW))"' "$M/service.sh" 2>&1)
check "wifi: daemon start and an unchanged link do not arm" eval 'outhas first=0 && outhas same=0'
check "wifi: quick drop and reconnect - armed, check due in 5 s" outhas "drop=1 due=5"

# Android turns it off while still connecting: first a warning, then an error.
newcase wifi-first-try
wifi up aa:bb:cc:00:11:22
echo adb_wifi_enabled >"$FAKE/refuse"
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
mkdir -p "$DOP_DATA_DIR"
echo adb_wifi_enabled=1 >"$DOP_DATA_DIR/config"
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
check_keys adb_wifi_enabled
echo "one=$RES_adb_wifi_enabled retry=$WIFI_RETRY errors=$(grep -c ERROR "$LOG_FILE")"
check_keys adb_wifi_enabled
echo "two=$RES_adb_wifi_enabled errors=$(grep -c ERROR "$LOG_FILE")"' "$M/service.sh" 2>&1)
check "wifi: first try did not hold - warning, looked at again" outhas "one=ok retry=1 errors=0"
check "wifi: second try did not hold - error" outhas "two=fail errors=1"

# -- More cases --
# A short write that printf does not report (lossy, above) must not replace
# module.prop, an export or the mock app cache.
newcase lossy-more
cp "$M/module.prop" "$C/module.prop.before"
lossy 'update_module_prop "Settings unavailable"'
check "silent short write: update_module_prop keeps module.prop" eval 'cmp -s "$C/module.prop.before" "$M/module.prop" && test -z "$(find "$M" -name "module.prop.tmp.*")"'
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null; printf() { if [ -z "$_lp" ]; then _lp=1; return 0; fi; command printf "$@"; }; cmd_export' "$M/service.sh" 2>/dev/null)
check "silent short write: --export answers error=write and leaves no file" eval 'outhas rc=1 && outhas error=write && test -z "$(ls -A "$DOP_EXPORT_DIR" 2>/dev/null)"'
mkdir -p "$DOP_DATA_DIR/run"
printf 'com.example.alpha 1 1\ncom.example.beta 1 0\n' >"$DOP_DATA_DIR/run/mock-scan"
cp "$DOP_DATA_DIR/run/mock-scan" "$C/mock-scan.before"
MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; pm() { echo "package:com.example.alpha versionCode:2"; echo "package:com.example.beta versionCode:2"; }; dumpsys() { echo android.permission.ACCESS_MOCK_LOCATION; }; printf() { [ "$2" = com.example.alpha ] && return 0; command printf "$@"; }; mock_scan' >/dev/null 2>&1
check "silent short write: mock_scan keeps the mock app cache" eval 'cmp -s "$C/mock-scan.before" "$DOP_DATA_DIR/run/mock-scan" && test ! -e "$DOP_DATA_DIR/run/mock-scan.stamp" && test -z "$(find "$DOP_DATA_DIR" -name "mock-scan.tmp.*")"'
MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; pm() { echo "package:com.example.alpha versionCode:2"; echo "package:com.example.beta versionCode:2"; }; dumpsys() { echo android.permission.ACCESS_MOCK_LOCATION; }; mock_scan' >/dev/null 2>&1
check "mock_scan: a full write replaces the mock app cache" eval 'grep -qx "com.example.alpha 2 1" "$DOP_DATA_DIR/run/mock-scan" && grep -qx "com.example.beta 2 1" "$DOP_DATA_DIR/run/mock-scan" && test -e "$DOP_DATA_DIR/run/mock-scan.stamp"'

# A package dump without an answer (package service down) is no "does not
# ask for mock location": the next scan looks the app up again, and the scan
# is not marked current. Fakes of pm list and dumpsys package in front of PATH;
# the file dumpsys-dead makes dumpsys package answer nothing.
newcase mock-scan-noanswer
mkdir -p "$C/bin"
cat >"$C/bin/pm" <<'EOF'
#!/bin/sh
if [ "$1 $2" = "list packages" ]; then
  echo "package:com.example.alpha versionCode:2"
  echo "package:com.example.beta versionCode:2"
  exit 0
fi
exec "$B/pm" "$@"
EOF
cat >"$C/bin/dumpsys" <<'EOF'
#!/bin/sh
[ "$1" = package ] || exec "$B/dumpsys" "$@"
[ -f "$FAKE/dumpsys-dead" ] && exit 0
echo "Package [$2] (0123abc):"
[ "$2" = com.example.alpha ] && echo "      android.permission.ACCESS_MOCK_LOCATION"
exit 0
EOF
chmod 755 "$C/bin/pm" "$C/bin/dumpsys"
: >"$FAKE/dumpsys-dead"
B="$B" PATH="$C/bin:$PATH" sh "$M/service.sh" --mock-scan >/dev/null 2>&1
rm -f "$FAKE/dumpsys-dead"
B="$B" PATH="$C/bin:$PATH" sh "$M/service.sh" --mock-scan >/dev/null 2>&1
check "mock_scan, no answer from dumpsys once: the next scan finds the mock app" eval 'grep -qx "com.example.alpha 2 1" "$DOP_DATA_DIR/run/mock-scan" && grep -qx "com.example.beta 2 0" "$DOP_DATA_DIR/run/mock-scan"'
echo 1 >"$C/packages.xml"
rm -f "$DOP_DATA_DIR/run/mock-scan"
: >"$FAKE/dumpsys-dead"
B="$B" PATH="$C/bin:$PATH" MODDIR="$M" sh -c '. "$MODDIR/sh/common.sh"; PACKAGES_XML=$0; mock_scan; mock_cache_fresh && echo fresh' "$C/packages.xml" >"$C/fresh.out" 2>&1
check "mock_scan, no answer from dumpsys: the cache is not marked current" eval 'test ! -s "$C/fresh.out" && test -s "$DOP_DATA_DIR/run/mock-scan"'

# A new custom id that held a deleted key must start clean; if its old
# snapshot cannot be dropped, nothing is added (it would be restored into
# the new setting).
newcase custom-reuse-stale
common 'set_original adb_enabled 1; set_original c1 7; set_touched c1 1; set_touched c9 1' >/dev/null 2>&1
cp "$DOP_DATA_DIR/original" "$C/original.before"
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null; printf() { [ "$2" = adb_enabled=1 ] && return 0; command printf "$@"; }; cmd_custom_add system example_other 1' "$M/service.sh" 2>/dev/null)
check "custom-add: a stale snapshot that cannot be dropped adds nothing" eval 'outhas rc=1 && outhas error=write && ! grep -q "^c1 " "$DOP_DATA_DIR/custom" 2>/dev/null && cmp -s "$C/original.before" "$DOP_DATA_DIR/original"'
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null; printf() { [ "$2" = c9 ] && return 0; command printf "$@"; }; cmd_custom_add system example_other 1' "$M/service.sh" 2>/dev/null)
check "custom-add: a stale managed mark that cannot be cleared adds nothing" eval 'outhas rc=1 && outhas error=write && ! grep -q "^c1 " "$DOP_DATA_DIR/custom" 2>/dev/null'
OUT=$(svc --custom-add system example_other 1)
check "custom-add: a reused id starts clean" eval 'outhas rc=0 && outhas id=c1 && ! grep -qx "c1=7" "$DOP_DATA_DIR/original"'

# The WebUI names the folder it could not create.
newcase export-no-dir
: >"$C/not-a-dir"
OUT=$(DOP_EXPORT_DIR="$C/not-a-dir/dop" svc --export)
check "--export without a usable folder: error=no-dir names the folder" eval 'outhas rc=1 && outhas error=no-dir && outhas "dir=$C/not-a-dir/dop"'

# wifi_net: the network name comes before the BSSID and the IP in
# `cmd wifi status`, so a name that holds a trusted BSSID (or a short
# hex string found anywhere in the key store) must not make an untrusted
# network trusted, and a name that holds an address must not change the
# one shown.
wifi_named() { # wifi_named <name> <bssid>
  printf 'Wifi is enabled\nWifi is connected to "%s"\nWifiInfo: SSID: "%s", BSSID: %s, MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23, Security type: 2\n' "$1" "$1" "$2" >"$FAKE/wifi-status"
}
newcase wifi-name
wifi up aa:bb:cc:00:11:22
svc --config adb_wifi_enabled 1 >/dev/null
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
wifi_named 'x", BSSID: aa:bb:cc:00:11:22, x' 66:77:88:99:aa:bb
OUT=$(svc --status)
check "wifi, untrusted network named after a trusted BSSID: untrusted" outhas WIFI_NET=untrusted
OUT=$(svc --apply)
check "wifi, untrusted network named after a trusted BSSID: left off" test "$(sget global adb_wifi_enabled)" = 0
wifi_named '", BSSID: 1, x' 66:77:88:99:aa:bb
OUT=$(svc --status)
check "wifi, untrusted network named with a short BSSID: untrusted" outhas WIFI_NET=untrusted
OUT=$(svc --apply)
check "wifi, untrusted network named with a short BSSID: left off" test "$(sget global adb_wifi_enabled)" = 0
wifi_named Lab 1
OUT=$(svc --status)
check "wifi, a BSSID field that is not a whole BSSID: untrusted" outhas WIFI_NET=untrusted
wifi_named 'x, IP: /198.51.100.7, x' aa:bb:cc:00:11:22
echo 1 >"$FAKE/settings/global/adb_wifi_enabled"
echo 37145 >"$FAKE/props/service.adb.tls.port"
OUT=$(svc --status)
check "wifi, network named with an address: that address not shown" eval 'outhas WIFI_NET=trusted && outhas WIFI_ADDR='
# The order of the WifiInfo fields is not fixed: wifi_info <name> <fields>
# writes a WifiInfo line with the fields as given. A label that occurs more
# than once (the name holds it) is not read, wherever the name sits.
wifi_info() {
  printf 'Wifi is enabled\nWifi is connected to "%s"\nWifiInfo: %s\n' "$1" "$2" >"$FAKE/wifi-status"
}
wifi_info Lab 'IP: /192.0.2.23, Security type: 2, BSSID: aa:bb:cc:00:11:22, MAC: 12:34:56:78:9a:bc, SSID: "Lab"'
OUT=$(svc --status)
check "wifi, fields in another order: trusted, address shown" eval 'outhas WIFI_NET=trusted && outhas WIFI_ADDR=192.0.2.23:37145'
wifi_info Lab 'SSID: "Lab", BSSID: aa:bb:cc:00:11:22, MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23, Security type: 2, Supplicant state: COMPLETED, RSSI: -50, Link speed: 433Mbps, Frequency: 5180MHz, Net ID: 0, Metered hint: false, score: 60, FQDN: <none>, Provider friendly name: <none>'
OUT=$(svc --status)
check "wifi, extra fields after the address: trusted, address shown" eval 'outhas WIFI_NET=trusted && outhas WIFI_ADDR=192.0.2.23:37145'
wifi_info 'x, BSSID: aa:bb:cc:00:11:22, IP: /198.51.100.7, x' 'BSSID: 66:77:88:99:aa:bb, MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23, SSID: "x, BSSID: aa:bb:cc:00:11:22, IP: /198.51.100.7, x"'
OUT=$(svc --status)
check "wifi, name after the fields holds a trusted BSSID: untrusted, no address" eval 'outhas WIFI_NET=untrusted && outhas WIFI_ADDR='
wifi_info 'x, BSSID: 1, x' 'SSID: "x, BSSID: 1, x", BSSID: aa:bb:cc:00:11:22, MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23'
OUT=$(svc --status)
check "wifi, allowed network whose name holds a BSSID label: untrusted" outhas WIFI_NET=untrusted
wifi_info 'x, BSSID: aa:bb:cc:00:11:22, x' 'SSID: "x, BSSID: aa:bb:cc:00:11:22, x", MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23'
OUT=$(svc --status)
check "wifi, no BSSID field, name holds a trusted BSSID: untrusted" outhas WIFI_NET=untrusted
wifi_info 'x, BSSID: aa:bb:cc:00:11:22, x' 'BSSID: 02:00:00:00:00:00, MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23, SSID: "x, BSSID: aa:bb:cc:00:11:22, x"'
OUT=$(svc --status)
check "wifi, BSSID hidden (02:00:00:00:00:00), name after it holds a trusted BSSID: untrusted" outhas WIFI_NET=untrusted
wifi_info 'x, BSSID: aa:bb:cc:00:11:22, IP: /198.51.100.7, x' 'MAC: 12:34:56:78:9a:bc, Security type: 2'
OUT=$(svc --status)
check "wifi, no SSID, BSSID or IP field, name holds both: untrusted, no address" eval 'outhas WIFI_NET=untrusted && outhas WIFI_ADDR='
wifi_info Lab 'SSID: "Lab", MAC: 12:34:56:78:9a:bc, IP: /192.0.2.23, Security type: 2'
OUT=$(svc --status)
check "wifi, no BSSID field: untrusted" outhas WIFI_NET=untrusted
wifi_info Lab 'SSID: "Lab", BSSID: 02:00:00:00:00:00, IP: /192.0.2.23'
OUT=$(svc --status)
check "wifi, BSSID hidden (02:00:00:00:00:00): untrusted" outhas WIFI_NET=untrusted
echo 0 >"$FAKE/settings/global/adb_wifi_enabled"
OUT=$(svc --apply)
check "wifi, BSSID hidden (02:00:00:00:00:00): left off" test "$(sget global adb_wifi_enabled)" = 0

# --wifi-pair-done answers busy when Developer Options could not be hidden
# again (the apply lock is held), and keeps the window for the next try.
newcase wifi-pair-busy
wifi up aa:bb:cc:00:11:22
svc --config development_settings_enabled 0 >/dev/null
svc --wifi-pair >/dev/null
sleep 30 &
_holder=$!
mkdir -p "$DOP_DATA_DIR/run/locks/apply"
echo "$_holder" >"$DOP_DATA_DIR/run/locks/apply/pid"
OUT=$(svc --wifi-pair-done)
check "pair done with the apply lock busy: rc=1 error=busy" eval 'outhas rc=1 && outhas error=busy'
kill "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null
rm -rf "$DOP_DATA_DIR/run/locks/apply"
OUT=$(svc --status)
check "pair done with the apply lock busy: window still open" outhas WIFI_PAIR=1
OUT=$(svc --wifi-pair-done)
check "pair done again once the lock is free: hidden, window closed" eval 'outhas rc=0 && test "$(sget global development_settings_enabled)" = 0 && test ! -f "$DOP_DATA_DIR/run/wifi-pair"'

# A second --wifi-pair after a window ran out without being closed (daemon
# stopped) keeps the value from before the first one.
newcase wifi-pair-expired
wifi up aa:bb:cc:00:11:22
svc --config development_settings_enabled skip >/dev/null
echo 0 >"$FAKE/settings/global/development_settings_enabled"
svc --wifi-pair >/dev/null
echo "1 0" >"$DOP_DATA_DIR/run/wifi-pair"
svc --wifi-pair >/dev/null
check "pair again after an unclosed window ran out: the value from before kept" eval 'read -r _u _p <"$DOP_DATA_DIR/run/wifi-pair" && test "$_p" = 0'
svc --wifi-pair-done >/dev/null
check "pair again after an unclosed window ran out: hidden again when done" test "$(sget global development_settings_enabled)" = 0
echo "1 1" >"$DOP_DATA_DIR/run/wifi-pair"
echo 0 >"$FAKE/settings/global/development_settings_enabled"
svc --wifi-pair >/dev/null
svc --wifi-pair-done >/dev/null
check "pair again after an unclosed window ran out and a hand change: the value of now (0) is back" test "$(sget global development_settings_enabled)" = 0

# The daemon closes a window that ran out also when no global key is
# managed (check_keys has nothing to check then).
newcase wifi-pair-allskip
wifi up aa:bb:cc:00:11:22
for _k in adb_enabled development_settings_enabled extended_power_menu adbinstall adbinput mock_location_app phantom_process_killer; do
  svc --config "$_k" skip >/dev/null
done
echo 0 >"$FAKE/settings/global/development_settings_enabled"
svc --wifi-pair >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
echo "1 0" >"$PAIR_FILE"
DG=0
pair_watch
echo "due=$DG"
check_keys "$KEYS_GLOBAL"
T=1800
pair_cap
echo "cap=$T"
echo "dev=$(settings get global development_settings_enabled)"' "$M/service.sh" 2>&1)
check "pair, nothing managed: window over - closed by the check" eval 'test ! -f "$DOP_DATA_DIR/run/wifi-pair"'
check "pair, nothing managed: the value from before (0) is back" outhas dev=0
check "pair, nothing managed: the wait is not held at 1 s" outhas cap=1800

# --wifi-pair with no pairing screen and the apply lock busy: the window
# stays, so its end hides Developer Options again.
newcase wifi-pair-noscreen-busy
wifi up aa:bb:cc:00:11:22
svc --config development_settings_enabled 0 >/dev/null
: >"$FAKE/am-fail"
sleep 30 &
_holder=$!
mkdir -p "$DOP_DATA_DIR/run/locks/apply"
echo "$_holder" >"$DOP_DATA_DIR/run/locks/apply/pid"
OUT=$(svc --wifi-pair)
check "pair, no screen, apply lock busy: error, window kept" eval 'outhas rc=1 && outhas error=no-screen && test -f "$DOP_DATA_DIR/run/wifi-pair"'
kill "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null
rm -rf "$DOP_DATA_DIR/run/locks/apply" "$FAKE/am-fail"
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
[ -f "$PAIR_FILE" ] && echo "1 0" >"$PAIR_FILE"
DG=0
pair_watch
echo "due=$DG"
check_keys "$KEYS"
echo "dev=$(settings get global development_settings_enabled)"' "$M/service.sh" 2>&1)
check "pair, no screen, apply lock busy: the daemon hides them when the window ends" eval 'outhas due=1 && outhas dev=0'

# A run-out window with Developer Options managed is closed only by a check
# that covers them: a check of other keys (none of them managed, or a
# one-shot --config of a secure key) must not drop the window, or nothing
# would hide Developer Options again.
newcase wifi-pair-secure-first
wifi up aa:bb:cc:00:11:22
svc --config development_settings_enabled 0 >/dev/null
svc --wifi-pair >/dev/null
echo "1 0" >"$DOP_DATA_DIR/run/wifi-pair"
pair_secure() {
  sh -c 'set -- --status; . "$0" >/dev/null
load_config
check_keys "$KEYS_SECURE"
DG=0
pair_watch
echo "due=$DG"
[ "$DG" = 1 ] && check_keys "$KEYS_GLOBAL"
echo "dev=$(settings get global development_settings_enabled)"' "$M/service.sh" 2>&1
}
OUT=$(pair_secure)
check "pair window over, first check of unmanaged secure keys: global keys due, then hidden" eval 'outhas due=1 && outhas dev=0'
svc --wifi-pair >/dev/null
echo "1 0" >"$DOP_DATA_DIR/run/wifi-pair"
svc --config extended_power_menu 0 >/dev/null
check "pair window over, one-shot --config of a secure key: window kept" test -f "$DOP_DATA_DIR/run/wifi-pair"
OUT=$(pair_secure)
check "pair window over, managed secure keys checked first: global keys due, then hidden" eval 'outhas due=1 && outhas dev=0 && test ! -f "$DOP_DATA_DIR/run/wifi-pair"'

# The poll engine with a pairing window open: pair_cap must not clear the
# loop's config fingerprint, or every tick reloads the config as changed.
newcase poll-pair
svc --config development_settings_enabled 0 >/dev/null
svc --wifi-pair >/dev/null
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
[ -n "$CMD_STAT" ] || echo "no-stat"
POLL=1 RESELECT=0 WAKE=0 _n=0
on_config_change() { echo reload; }
process_dirty() { _n=$((_n + 1)); [ "$_n" -lt 3 ] || RESELECT=1; }
write_state() { :; }
loop_poll
echo "ticks=$_n"' "$M/service.sh" 2>&1)
check "poll engine, pairing window open: the config is not reloaded on every tick" eval '! outhas reload && ! outhas no-stat && outhas ticks=3'

# The boot daemon runs in the boot script's own process, so after an unclean
# reboot the PID file can name the pid the new boot script gets: that is not
# a running daemon (daemon_main stubbed; the PID file names this process).
newcase boot-own-pid
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
daemon_main() { echo daemon-main; }
echo "$$" >"$PID_FILE"
boot_flow
echo boot-end' "$M/service.sh" 2>&1)
check "boot: a PID file naming the boot script's own pid still starts the daemon" eval 'outhas daemon-main && ! grep -q "started while the daemon is running" "$DOP_DATA_DIR/logs/service.log"'

# The daemon's log stays near its size limit while nothing needs correcting:
# one real poll tick with the full check due, the settings already in place.
newcase log-rotate
svc --config adb_enabled 1 >/dev/null
_i=1
while [ "$_i" -lt 3000 ]; do
  printf 'seed line %04d ..................................................\n' "$_i"
  _i=$((_i + 1))
done >>"$DOP_DATA_DIR/logs/service.log"
echo seed-last >>"$DOP_DATA_DIR/logs/service.log"
OUT=$(sh -c 'set -- --status; . "$0" >/dev/null
load_config
POLL=1 RESELECT=1 WAKE=0 NEXT_FULL=0
loop_poll
echo "applied=$APPLIED"' "$M/service.sh" 2>&1)
check "log over its limit, full check finds nothing to correct: log rotated" eval 'outhas applied=0 && test "$(wc -c <"$DOP_DATA_DIR/logs/service.log")" -lt 131072 && test "$(wc -l <"$DOP_DATA_DIR/logs/service.log")" -lt 3000 && grep -qx seed-last "$DOP_DATA_DIR/logs/service.log"'

# The command-line answers the WebUI and README rely on, for commands and
# errors no case above checks: --log, --clear-log, --b64cmd, --custom-peek,
# --custom-names, --import, --custom-add on a full list, --config refusals,
# --mock-apps and --daemon-start / --daemon-stop.
newcase cli-log
mkdir -p "$DOP_DATA_DIR/logs"
printf 'line one\nline two\nline three\n' >"$DOP_DATA_DIR/logs/service.log"
OUT=$(svc --log 2)
check "--log 2: the last two lines" test "$OUT" = "line two
line three"
OUT=$(svc --log many)
check "--log with a non-number: the whole short log" test "$(printf '%s\n' "$OUT" | grep -c '^line ')" = 3
OUT=$(svc --clear-log)
check "--clear-log: rc=0, only its own line left" eval 'outhas rc=0 && test "$(wc -l <"$DOP_DATA_DIR/logs/service.log")" -eq 1 && grep -q "Log cleared from the UI" "$DOP_DATA_DIR/logs/service.log"'
OUT=$(svc --b64cmd)
check "--b64cmd: names the base64 command" test "$OUT" = base64

newcase cli-custom-read
OUT=$(svc --custom-peek system screen_off_timeout)
check "--custom-peek: value and rc=0" eval 'outhas value=30000 && outhas rc=0'
OUT=$(svc --custom-peek system example_absent)
check "--custom-peek of an absent setting: value=null" eval 'outhas value=null && outhas rc=0'
OUT=$(svc --custom-peek prop ro.example.name)
check "--custom-peek of a prop outside persist.: error=bad-target" eval 'outhas error=bad-target && outhas rc=1'
OUT=$(svc --custom-peek system 'bad name')
check "--custom-peek of a bad name: error=bad-target" eval 'outhas error=bad-target && outhas rc=1'
echo 'cmd: Failure calling service settings: Exception' >"$FAKE/settings/system/example_dead"
OUT=$(svc --custom-peek system example_dead)
check "--custom-peek with cmd failure text: error=unreadable" eval 'outhas error=unreadable && outhas rc=1'
OUT=$(svc --custom-names system)
check "--custom-names system: name|value lines and rc=0" eval 'outhas "N=screen_off_timeout|30000" && outhas rc=0'
echo on >"$FAKE/props/persist.example.mode"
OUT=$(svc --custom-names prop)
check "--custom-names prop: persist.* only" eval 'outhas "N=persist.example.mode|on" && ! printf "%s\n" "$OUT" | grep -q "^N=sys\." && outhas rc=0'
OUT=$(svc --custom-names other)
check "--custom-names of an unknown kind: error=bad-kind" eval 'outhas error=bad-kind && outhas rc=1'

newcase cli-refusals
OUT=$(svc --import example-missing.txt)
check "--import of a missing file: error=not-found" eval 'outhas error=not-found && outhas rc=1'
mkdir -p "$DOP_EXPORT_DIR"
_i=0
while [ "$_i" -lt 300 ]; do
  echo "# padding line $_i of an export that is far too big to be a config file ......"
  _i=$((_i + 1))
done >"$DOP_EXPORT_DIR/example-big.txt"
OUT=$(svc --import example-big.txt)
check "--import of a file over 16 KB: error=too-big, config untouched" eval 'outhas error=too-big && outhas rc=1 && test ! -f "$DOP_DATA_DIR/config"'
mkdir -p "$DOP_DATA_DIR"
_i=1
while [ "$_i" -le 32 ]; do
  echo "c$_i system example_setting_$_i 1"
  _i=$((_i + 1))
done >"$DOP_DATA_DIR/custom"
cp "$DOP_DATA_DIR/custom" "$C/custom.before"
OUT=$(svc --custom-add system example_more 1)
check "--custom-add with 32 entries: error=full, list unchanged" eval 'outhas error=full && outhas rc=1 && cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom"'
OUT=$(svc --config adb_enabled usb)
check "--config adb_enabled usb without a cable state: error=no-usb-detect, not set" eval 'outhas error=no-usb-detect && outhas rc=1 && ! grep -q "^adb_enabled=usb" "$DOP_DATA_DIR/config" 2>/dev/null'
OUT=$(svc --config mock_location_app com.example.absent)
check "--config mock_location_app of a missing app: error=not-installed, not set" eval 'outhas error=not-installed && outhas rc=1 && ! grep -q "^mock_location_app=com.example.absent" "$DOP_DATA_DIR/config" 2>/dev/null'

# --import <name> --dry-run (the WebUI's preview before an import): the same
# checks as the import, nothing written or logged, and its CHANGE lines are
# exactly what the import then applies. One line is refused by --config's own
# check (an app that is not installed), one is not a setting at all.
newcase cli-import-dry
mkdir -p "$DOP_DATA_DIR/logs" "$DOP_EXPORT_DIR"
printf 'adb_enabled=0\nprofile=balanced\nlog_level=1\n' >"$DOP_DATA_DIR/config"
printf 'c1 system screen_off_timeout 30000\n' >"$DOP_DATA_DIR/custom"
echo "[INFO] example earlier line" >"$DOP_DATA_DIR/logs/service.log"
printf '%s\n' adb_enabled=1 profile=balanced log_level=2 mock_location_app=com.example.absent example_unknown=1 \
  'custom=system screen_off_timeout 60000' 'custom=global example_new 5' >"$DOP_EXPORT_DIR/example-dry.txt"
dry_state() { find "$DOP_DATA_DIR" "$FAKE" -type f -exec cksum {} + 2>/dev/null | sort; }
dry_state >"$C/state.before"
OUT=$(svc --import example-dry.txt --dry-run)
dry_state >"$C/state.after"
check "--import --dry-run: no file written, no line logged, no setting changed" cmp -s "$C/state.before" "$C/state.after"
printf '%s\n' "$OUT" | grep '^CHANGE=' >"$C/dry.list"
printf '%s\n' 'CHANGE=adb_enabled|0|1' 'CHANGE=log_level|1|2' 'CHANGE=system/screen_off_timeout|30000|60000' \
  'CHANGE=global/example_new|-|5' >"$C/dry.want"
check "--import --dry-run: the lines that would change, with the value now and the new one" cmp -s "$C/dry.want" "$C/dry.list"
check "--import --dry-run: counts and dry=1" eval 'outhas changed=4 && outhas same=1 && outhas skipped=2 && outhas dry=1 && outhas rc=0'
_sum=$(printf '%s\n' "$OUT" | sed -n 's/^sum=//p')
check "--import --dry-run: sum= of the lines read (sha256)" eval 'printf "%s\n" "$_sum" | grep -qx "[0-9a-f]\{64\}"'
# The file rewritten while the WebUI shows the list: the import with the list's sum applies nothing.
cp "$DOP_EXPORT_DIR/example-dry.txt" "$C/dry.file"
cp "$DOP_DATA_DIR/config" "$C/config.before"
cp "$DOP_DATA_DIR/custom" "$C/custom.before"
printf 'engine=poll\n' >>"$DOP_EXPORT_DIR/example-dry.txt"
OUT=$(svc --import example-dry.txt "$_sum")
check "--import with the sum of a file changed since: error=changed, nothing applied" eval 'outhas error=changed && outhas rc=1 && cmp -s "$C/config.before" "$DOP_DATA_DIR/config" && cmp -s "$C/custom.before" "$DOP_DATA_DIR/custom"'
cp "$C/dry.file" "$DOP_EXPORT_DIR/example-dry.txt"
OUT=$(svc --import example-dry.txt "$_sum")
dry_applied() {
  has "$DOP_DATA_DIR/config" adb_enabled=1 && has "$DOP_DATA_DIR/config" log_level=2 &&
    has "$DOP_DATA_DIR/config" profile=balanced && ! grep -q '^mock_location_app=com.example.absent' "$DOP_DATA_DIR/config" &&
    grep -qx 'c1 system screen_off_timeout 60000' "$DOP_DATA_DIR/custom" && grep -q '^c2 global example_new 5$' "$DOP_DATA_DIR/custom" &&
    test "$(grep -c '^c[0-9]' "$DOP_DATA_DIR/custom")" = 2
}
check "--import with the dry run's sum: applies exactly the listed changes (changed=4 skipped=2)" eval 'outhas changed=4 && outhas skipped=2 && ! outhas dry=1 && dry_applied'
# No sha256sum on the device: the dry run answers no sum (so the WebUI does not
# import), and an import with a sum applies nothing.
nosum_import() {
  sh -c 'f=$1 a=$2; set -- --status; . "$0" >/dev/null; resolve_cmd() { return 1; }; cmd_import "$f" "$a"' "$M/service.sh" "$@" 2>&1
}
OUT=$(nosum_import example-dry.txt --dry-run)
check "--import --dry-run without sha256sum: dry=1 rc=0 and no sum= line" eval 'outhas dry=1 && outhas rc=0 && ! printf "%s\n" "$OUT" | grep -q "^sum="'
cp "$DOP_DATA_DIR/config" "$C/config.before"
OUT=$(nosum_import example-dry.txt "$_sum")
check "--import with a sum but without sha256sum: error=changed, nothing applied" eval 'outhas error=changed && outhas rc=1 && cmp -s "$C/config.before" "$DOP_DATA_DIR/config"'

# A backup brought to a fresh install (the WebUI's "after a new ROM"): the export of
# custom and tuning lines comes back whole, and on the device that wrote it the
# export lists nothing to change.
newcase backup-roundtrip
for _p in 'adb_enabled 1' 'profile battery' 'log_level 2' 'engine poll'; do
  svc --config $_p >/dev/null
done
svc --custom-add system screen_off_timeout 600000 >/dev/null
svc --custom-add global example_mode 5 >/dev/null
OUT=$(svc --export)
_file=$(printf '%s\n' "$OUT" | sed -n 's/^file=//p')
_src_exp=$DOP_EXPORT_DIR _src_data=$DOP_DATA_DIR
check "round trip: the export holds the custom and tuning lines" eval 'test -n "$_file" && has "$_src_exp/$_file" "custom=system screen_off_timeout 600000" && has "$_src_exp/$_file" "custom=global example_mode 5" && has "$_src_exp/$_file" profile=battery && has "$_src_exp/$_file" log_level=2 && has "$_src_exp/$_file" engine=poll'
OUT=$(svc --import "$_file" --dry-run)
check "round trip: a dry run of the export on the device that wrote it lists nothing" eval 'outhas changed=0 && outhas skipped=0 && outhas dry=1 && ! printf "%s\n" "$OUT" | grep -q "^CHANGE="'
newcase backup-fresh
mkdir -p "$DOP_EXPORT_DIR"
cp "$_src_exp/$_file" "$DOP_EXPORT_DIR/"
OUT=$(svc --import "$_file")
check "round trip: import on a fresh install, nothing skipped" eval 'outhas rc=0 && outhas skipped=0'
check "round trip: the same custom list (kind, name, value)" test "$(cut -d' ' -f2- "$DOP_DATA_DIR/custom" | grep -v '^Custom')" = "$(cut -d' ' -f2- "$_src_data/custom" | grep -v '^Custom')"
OUT=$(svc --export)
_file2=$(printf '%s\n' "$OUT" | sed -n 's/^file=//p')
check "round trip: the fresh install exports the same settings" test "$(grep -v '^#' "$DOP_EXPORT_DIR/$_file2" 2>/dev/null)" = "$(grep -v '^#' "$_src_exp/$_file")"

# A live value over several lines (here a property; a settings value read
# directly is the same) is answered on one line: its lines are not read as
# other fields of --status or --custom-peek.
newcase status-oneline
mkdir -p "$DOP_DATA_DIR"
echo 'c1 prop persist.example.mode 5' >"$DOP_DATA_DIR/custom"
printf '5\nLABEL_adb_enabled=Example\nTYPE_adb_enabled=raw\n' >"$FAKE/props/persist.example.mode"
OUT=$(svc --status)
check "--status: a live value over several lines adds no field, shown on one line, not a match" eval '! outhas LABEL_adb_enabled=Example && ! outhas TYPE_adb_enabled=raw && outhas "LIVE_c1=5 LABEL_adb_enabled=Example TYPE_adb_enabled=raw" && outhas MATCH_c1=0'
OUT=$(svc --custom-peek prop persist.example.mode)
check "--custom-peek: a value over several lines on one line" eval 'test "$OUT" = "value=5 LABEL_adb_enabled=Example TYPE_adb_enabled=raw
rc=0"'

# Another setting's value over several lines can hold "<name>=<value>" of a
# managed one; --status shows the managed setting's real value.
newcase status-list-twice
mkdir -p "$DOP_DATA_DIR" "$FAKE/settings/global"
echo 'c1 global example_timeout 30000' >"$DOP_DATA_DIR/custom"
echo 30000 >"$FAKE/settings/global/example_timeout"
printf '1\nexample_timeout=99\n' >"$FAKE/settings/global/zz_example_note"
OUT=$(svc --status)
check "--status: a name listed twice in settings list is read directly (its real value)" eval 'outhas LIVE_c1=30000 && outhas MATCH_c1=1'

# System settings are read one by one in --status, not from settings list:
# a value over several lines there holds a line "<name>=<value>" for a
# setting that does not exist, or its own first line is the wanted value.
newcase status-system-direct
mkdir -p "$DOP_DATA_DIR"
printf '%s\n' 'c1 system example_absent 7' 'c2 system example_multi 5' >"$DOP_DATA_DIR/custom"
printf '1\nexample_absent=7\n' >"$FAKE/settings/system/zz_example_note"
printf '5\nexample\n' >"$FAKE/settings/system/example_multi"
OUT=$(svc --status)
check "--status: a system setting that does not exist is null, not a match, whatever another value holds" eval 'outhas LIVE_c1=null && outhas MATCH_c1=0'
check "--status: a system value over several lines is not a match of its first line" eval 'outhas "LIVE_c2=5 example" && outhas MATCH_c2=0'

# The same for built-in settings in global and secure: a value over several
# lines is not a match of its first line (the daemon cannot read it), and a
# planted line does not make an absent setting present.
newcase status-builtin-direct
mkdir -p "$DOP_DATA_DIR" "$FAKE/settings/secure"
svc --config adb_enabled 1 >/dev/null
svc --config extended_power_menu 1 >/dev/null
printf '1\nexample\n' >"$FAKE/settings/global/adb_enabled"
rm -f "$FAKE/settings/secure/extended_power_menu"
printf '1\nextended_power_menu=1\n' >"$FAKE/settings/secure/aa_example_note"
OUT=$(svc --status)
check "--status: a global value over several lines is not a match" eval 'outhas LIVE_adb_enabled=unreadable && outhas MATCH_adb_enabled=0'
check "--status: a secure setting that does not exist is null, not a match, whatever another value holds" eval 'outhas LIVE_extended_power_menu=null && outhas MATCH_extended_power_menu=0'

# --import --dry-run on a list one short of full: the lines before count, as
# in the import. A second new target is past the limit, a repeat of a target
# an earlier line added is that target (same or changed), and a stored one
# can still change.
newcase cli-import-dry-full
mkdir -p "$DOP_DATA_DIR" "$DOP_EXPORT_DIR"
_i=1
while [ "$_i" -le 31 ]; do
  echo "c$_i system example_setting_$_i 1"
  _i=$((_i + 1))
done >"$DOP_DATA_DIR/custom"
printf '%s\n' 'custom=system example_new_a 1' 'custom=system example_new_b 2' 'custom=system example_new_a 1' \
  'custom=system example_setting_1 9' 'custom=system example_setting_1 9' 'custom=system example_new_c 3' \
  'custom=system example_new_a 7' >"$DOP_EXPORT_DIR/example-full.txt"
OUT=$(svc --import example-full.txt --dry-run)
printf '%s\n' "$OUT" | grep '^CHANGE=' >"$C/dry.list"
printf '%s\n' 'CHANGE=system/example_new_a|-|1' 'CHANGE=system/example_setting_1|1|9' 'CHANGE=system/example_new_a|1|7' >"$C/dry.want"
check "--import --dry-run on a list one short of full: the changes the import makes" cmp -s "$C/dry.want" "$C/dry.list"
check "--import --dry-run on a list one short of full: changed=3 same=2 skipped=2" eval 'outhas changed=3 && outhas same=2 && outhas skipped=2 && outhas dry=1'
OUT=$(svc --import example-full.txt)
check "--import on a list one short of full: the counts of its dry run" eval 'outhas changed=3 && outhas same=2 && outhas skipped=2 && outhas rc=0 && grep -q "^c32 system example_new_a 7$" "$DOP_DATA_DIR/custom" && ! grep -q example_new_b "$DOP_DATA_DIR/custom"'

# A live value over several lines reaches the log on one line: its lines are
# not read as other entries of the log (here one that looks like an error).
newcase log-oneline
mkdir -p "$DOP_DATA_DIR"
echo 'c1 global example_note 5' >"$DOP_DATA_DIR/custom"
printf '1\n[ERROR] 2026-01-01 00:00:00 example entry\n' >"$FAKE/settings/global/example_note"
svc --apply >/dev/null
OUT=$(svc --log 50)
check "log: a live value over several lines is one entry, the value kept on its line" eval '! printf "%s\n" "$OUT" | grep -q "^\[ERROR\] 2026-01-01" && printf "%s\n" "$OUT" | grep -q "^\[INFO\] .* Captured original c1=1 \[ERROR\] 2026-01-01 00:00:00 example entry$" && printf "%s\n" "$OUT" | grep -q "^\[INFO\] .* c1: 1 \[ERROR\] 2026-01-01 00:00:00 example entry -> 5$"'

# --mock-apps answers from the cache and starts a scan, and --daemon-start
# starts a daemon: both leave the caller's cgroups (daemon_detach), so they
# are not run as root, like the event engine case above.
if [ "$(id -u)" = 0 ]; then
  skip "--mock-apps and --daemon-start / --daemon-stop (runs as root: daemon_detach would move this run into other cgroups)"
else
  newcase cli-mock-apps
  mkdir -p "$DOP_DATA_DIR/run" "$FAKE/appops"
  : >"$FAKE/appops/com.example.holder"
  printf 'com.example.cached 1 1\ncom.example.nomock 1 0\n' >"$DOP_DATA_DIR/run/mock-scan"
  OUT=$(svc --mock-apps)
  check "--mock-apps: holder, config and a scan started" eval 'outhas HOLDER=com.example.holder && outhas CONFIG=skip && outhas SCAN=running && outhas rc=0'
  check "--mock-apps: cached mock apps and the holder offered, others not" eval 'outhas APP=com.example.cached && outhas APP=com.example.holder && ! outhas APP=com.example.nomock'

  newcase cli-daemon
  OUT=$(svc --daemon-stop)
  check "--daemon-stop without a daemon: daemon=stopped rc=0" eval 'outhas daemon=stopped && outhas rc=0'
  OUT=$(svc --daemon-start)
  _dp=$(cat "$DOP_DATA_DIR/run/daemon.pid" 2>/dev/null)
  _bg=$_dp
  check "--daemon-start: daemon=started rc=0" eval 'outhas daemon=started && outhas rc=0 && test -n "$_dp"'
  OUT=$(svc --daemon-start)
  check "--daemon-start again: daemon=already-running" eval 'outhas daemon=already-running && outhas rc=0'
  OUT=$(svc --daemon-stop)
  check "--daemon-stop: daemon=stopped rc=0, the daemon gone" eval 'outhas daemon=stopped && outhas rc=0 && gone $_dp'
  [ -n "$_dp" ] && kill "$_dp" 2>/dev/null
  _bg=""
fi

# The daemon puts back a setting changed behind its back. Event engine: a
# watcher line for settings_global.xml makes the global keys due (without one
# the change stays until the full check); the stand-in inotifyd execs tail -f,
# so the watcher pid the daemon stops is the tail itself.
if [ "$(id -u)" = 0 ]; then
  skip "event engine correction (runs as root: daemon_detach would move this run into other cgroups)"
elif ! printf 'x\n' | sh -c 'read -t 1 _v 2>/dev/null && [ "$_v" = x ]' 2>/dev/null; then
  skip "event engine correction (this sh has no read -t)"
else
  newcase events-correct
  svc --config adb_enabled 1 >/dev/null
  mkdir -p "$C/sys" "$C/prop"
  : >"$C/ev"
  printf '#!/bin/sh\nexec tail -f "%s"\n' "$C/ev" >"$C/inotifyd"
  sh -c '_i=$1 _s=$2 _p=$3; set -- --status; . "$0" >/dev/null; CMD_INOTIFYD="sh $_i"; SETTINGS_DIR=$_s; PROP_DIR=$_p; daemon_main' \
    "$M/service.sh" "$C/inotifyd" "$C/sys" "$C/prop" >/dev/null 2>&1 &
  _dp=$!
  _bg=$_dp
  _i=0
  while ! grep -q '^MODE=events' "$DOP_DATA_DIR/run/state" 2>/dev/null && [ "$_i" -lt 50 ]; do
    sleep 0.2
    _i=$((_i + 1))
  done
  _wp=$(cat "$DOP_DATA_DIR/run/watcher.pid" 2>/dev/null)
  _bg="$_dp $_wp"
  check "event engine correction: daemon and watcher running" eval 'grep -q "^MODE=events" "$DOP_DATA_DIR/run/state" && test -n "$_wp"'
  echo 0 >"$FAKE/settings/global/adb_enabled"
  sleep 2
  check "event engine correction: no watcher line - the change stays until the full check" test "$(sget global adb_enabled)" = 0
  printf 'y\t%s\tsettings_global.xml\n' "$C/sys" >>"$C/ev"
  _i=0
  while [ "$(sget global adb_enabled)" != 1 ] && [ "$_i" -lt 50 ]; do
    sleep 0.2
    _i=$((_i + 1))
  done
  check "event engine correction: a settings_global.xml line - adb_enabled put back to 1" eval 'test "$(sget global adb_enabled)" = 1 && grep -q "adb_enabled: 0 -> 1" "$DOP_DATA_DIR/logs/service.log"'
  # A config line: the config file edited directly (--config would apply the
  # value itself), then a watcher line for it makes the daemon reload and apply.
  sed 's/^adb_enabled=1$/adb_enabled=0/' "$DOP_DATA_DIR/config" >"$C/config.new"
  mv -f "$C/config.new" "$DOP_DATA_DIR/config"
  printf 'w\t%s\tconfig\n' "$DOP_DATA_DIR" >>"$C/ev"
  _i=0
  while [ "$(sget global adb_enabled)" != 0 ] && [ "$_i" -lt 50 ]; do
    sleep 0.2
    _i=$((_i + 1))
  done
  check "event engine correction: a config line - the new adb_enabled=0 applied" eval 'has "$DOP_DATA_DIR/config" adb_enabled=0 && test "$(sget global adb_enabled)" = 0'
  svc --daemon-stop >/dev/null
  _i=0
  while ! gone $_dp $_wp && [ "$_i" -lt 25 ]; do
    sleep 0.2
    _i=$((_i + 1))
  done
  check "event engine correction: --daemon-stop leaves no daemon or watcher" gone $_dp $_wp
  kill $_bg 2>/dev/null
  wait "$_dp" 2>/dev/null
  _bg=""
fi

# Poll engine: one real tick of loop_poll (the full check not due) compares
# the files' mtimes; a new mtime of settings_global.xml makes the global keys
# due, the same mtime does not. The change comes during the tick's sleep.
newcase poll-correct
svc --config adb_enabled 1 >/dev/null
: >"$C/global.xml"
for _t in 1 0; do
  touch -t 200001010000 "$C/global.xml"
  OUT=$(sh -c '_tc_xml=$1 _tc_new=$2; set -- --status; . "$0" >/dev/null
load_config
[ -n "$CMD_STAT" ] || echo "no-stat"
SETTINGS_GLOBAL_XML=$_tc_xml
sleep() { echo 0 >"$FAKE/settings/global/adb_enabled"; [ "$_tc_new" = 0 ] || touch "$_tc_xml"; }
POLL=0 RESELECT=1 WAKE=0 DG=0 DS=0 DP=0 DA=0 DUE_G=0 DUE_S=0 DUE_P=0 DUE_A=0 NEXT_FULL=2000000000
loop_poll
echo "adb=$(settings get global adb_enabled)"' "$M/service.sh" "$C/global.xml" "$_t" 2>&1)
  if [ "$_t" = 1 ]; then
    check "poll engine correction: settings_global.xml with a new mtime - adb_enabled put back to 1" eval '! outhas no-stat && outhas adb=1'
  else
    check "poll engine correction: settings_global.xml with the same mtime - not checked before the full check" eval '! outhas no-stat && outhas adb=0'
  fi
done

# Restore Original and uninstall.sh carry two copies of the same restore
# rules (uninstall.sh runs without sh/common.sh). The same seed, once through
# --restore and once through uninstall.sh, ends in the same fake device:
# built-in keys (mock app, animation scale, stay-awake, a property) and custom
# keys (system text, a property with a comma, an empty value, an absent key).
par_seed() {
  mkdir -p "$FAKE/settings/secure" "$FAKE/appops"
  echo abc >"$FAKE/settings/system/example_mode"
  echo "a,b" >"$FAKE/props/persist.example.list"
  echo >"$FAKE/settings/system/example_empty"
  : >"$FAKE/pkgs/com.example.old"
  : >"$FAKE/pkgs/com.example.new"
  : >"$FAKE/appops/com.example.old"
  svc --config adb_enabled 1 >/dev/null
  svc --config development_settings_enabled 0 >/dev/null
  svc --config adbinstall 1 >/dev/null
  svc --config window_animation_scale 0.5 >/dev/null
  svc --config stay_on_while_plugged_in 1 >/dev/null
  svc --config phantom_process_killer 0 >/dev/null
  svc --config mock_location_app com.example.new >/dev/null
  svc --custom-add system example_mode xyz >/dev/null
  svc --custom-add prop persist.example.list c,d >/dev/null
  svc --custom-add system example_empty 5 >/dev/null
  svc --custom-add global example_absent 7 >/dev/null
}
par_state() {
  (cd "$FAKE" && find settings props appops -type f | sort | while IFS= read -r _f; do
    printf '%s=%s\n' "$_f" "$(cat "$_f")"
  done) | grep -v '^props/sys\.boot_completed='
}
newcase parity-restore
par_seed
svc --restore >/dev/null
par_state >"$W/parity-restore"
newcase parity-uninstall
par_seed
sh "$M/uninstall.sh" >/dev/null 2>&1
_i=0
while [ -d "$DOP_DATA_DIR" ] && [ "$_i" -lt 50 ]; do
  sleep 0.2
  _i=$((_i + 1))
done
par_state >"$W/parity-uninstall"
check "--restore and uninstall.sh: the same device state" cmp -s "$W/parity-restore" "$W/parity-uninstall"
check "--restore and uninstall.sh: values back, Developer Options visible, new keys removed, the old mock app" eval 'has "$W/parity-restore" settings/global/adb_enabled=0 && has "$W/parity-restore" settings/global/development_settings_enabled=1 && has "$W/parity-restore" settings/system/example_mode=abc && has "$W/parity-restore" props/persist.example.list=a,b && has "$W/parity-restore" props/persist.security.adbinstall= && has "$W/parity-restore" appops/com.example.old= && ! grep -q -e "^settings/global/example_absent=" -e "^settings/global/window_animation_scale=" -e "^settings/global/stay_on_while_plugged_in=" -e "^appops/com.example.new=" "$W/parity-restore"'

# --snapshot (New Snapshot) takes the live value of each key the module has
# written as its new original, so Restore Original puts today's values back.
# A key the module never wrote gets no original; an unreadable value keeps
# the old one.
newcase snapshot
svc --config adb_enabled 1 >/dev/null
svc --config development_settings_enabled 1 >/dev/null
svc --config window_animation_scale 0.5 >/dev/null
svc --config stay_on_while_plugged_in 1 >/dev/null
echo 0.75 >"$FAKE/settings/global/window_animation_scale"
echo abc >"$FAKE/settings/global/stay_on_while_plugged_in"
OUT=$(svc --snapshot)
check "--snapshot: rc=0 snapped=2 unreadable=1 failed=0" eval 'outhas rc=0 && outhas snapped=2 && outhas unreadable=1 && outhas failed=0'
check "--snapshot: the live values are the new originals" eval 'has "$DOP_DATA_DIR/original" adb_enabled=1 && has "$DOP_DATA_DIR/original" window_animation_scale=0.75'
check "--snapshot: an unreadable value keeps its old original" has "$DOP_DATA_DIR/original" stay_on_while_plugged_in=null
check "--snapshot: a key the module never wrote gets no original" eval '! grep -q "^development_settings_enabled=" "$DOP_DATA_DIR/original"'
OUT=$(svc --restore)
check "--restore after --snapshot: the snapshot values back, the unreadable key's old original" eval 'outhas rc=0 && test "$(sget global adb_enabled)" = 1 && test "$(sget global window_animation_scale)" = 0.75 && test ! -e "$FAKE/settings/global/stay_on_while_plugged_in"'

# Two --export runs within the same second (date stubbed to one second):
# two files with distinct names, the first not replaced, the second importable.
newcase export-same-second
mkdir -p "$C/bin"
printf '#!/bin/sh\n[ "$1" = "+%%Y%%m%%d-%%H%%M%%S" ] && { echo 20261110-183000; exit 0; }\nexec %s "$@"\n' "$(command -v date)" >"$C/bin/date"
chmod 755 "$C/bin/date"
svc --config adb_enabled 1 >/dev/null
_o1=$(PATH="$C/bin:$PATH" svc --export)
svc --config adb_enabled 0 >/dev/null
_o2=$(PATH="$C/bin:$PATH" svc --export)
_f1=$(printf '%s\n' "$_o1" | sed -n 's/^file=//p')
_f2=$(printf '%s\n' "$_o2" | sed -n 's/^file=//p')
check "--export twice in one second: both rc=0, two distinct file names" eval 'printf "%s\n" "$_o1" | grep -qx rc=0 && printf "%s\n" "$_o2" | grep -qx rc=0 && test -n "$_f1" && test -n "$_f2" && test "$_f1" != "$_f2"'
check "--export twice in one second: the first file kept, each with its own config" eval 'has "$DOP_EXPORT_DIR/$_f1" adb_enabled=1 && has "$DOP_EXPORT_DIR/$_f2" adb_enabled=0'
OUT=$(svc --import "$_f2" --dry-run)
check "--export twice in one second: the second file is listed and importable" eval 'svc --backups | grep -q "^BACKUP=$_f2|" && outhas rc=0 && outhas dry=1'

# Two --export runs at the same moment (date stubbed to one second; the
# first "created" time stamp waits a second, so both have chosen a name
# before either file is in place): both saved under their own name, whole.
newcase export-concurrent
mkdir -p "$C/bin"
printf '#!/bin/sh\ncase "$1" in\n"+%%Y%%m%%d-%%H%%M%%S") echo 20261110-183000; exit 0 ;;\n"+%%Y-%%m-%%d %%H:%%M:%%S") [ -e "%s/ts1" ] || { : >"%s/ts1"; sleep 1; } ;;\nesac\nexec %s "$@"\n' \
  "$C" "$C" "$(command -v date)" >"$C/bin/date"
chmod 755 "$C/bin/date"
svc --config adb_enabled 1 >/dev/null
PATH="$C/bin:$PATH" svc --export >"$C/o1" &
_p1=$!
PATH="$C/bin:$PATH" svc --export >"$C/o2" &
_p2=$!
wait "$_p1" "$_p2"
_f1=$(sed -n 's/^file=//p' "$C/o1")
_f2=$(sed -n 's/^file=//p' "$C/o2")
check "--export twice at once: both rc=0, two distinct file names" eval 'grep -qx rc=0 "$C/o1" && grep -qx rc=0 "$C/o2" && test -n "$_f1" && test -n "$_f2" && test "$_f1" != "$_f2"'
check "--export twice at once: both files whole" eval 'has "$DOP_EXPORT_DIR/$_f1" engine=auto && has "$DOP_EXPORT_DIR/$_f2" engine=auto && test "$(wc -l <"$DOP_EXPORT_DIR/$_f1")" = "$(wc -l <"$DOP_EXPORT_DIR/$_f2")"'
check "--export twice at once: no export lock or temp file left" eval 'test ! -e "$DOP_DATA_DIR/run/locks/export" && test -z "$(ls -A "$DOP_EXPORT_DIR" | grep "^\.")"'

# --apply starts a daemon when none runs (cmd_daemon_start), so cases above
# leave daemons behind: each is stopped by --daemon-stop of its own case, all
# at once, so none outlives the run.
_dl=""
for _c in "$W"/case/*; do
  [ -f "$_c/data/run/daemon.pid" ] || continue
  read -r _p <"$_c/data/run/daemon.pid" || continue
  case "$_p" in '' | *[!0-9]*) continue ;; esac
  _dl="$_dl $_p"
  FAKE=$_c/fake DOP_DATA_DIR=$_c/data DOP_EXPORT_DIR=$_c/export DOP_SYSFS=$_c/fake/sys \
    DOP_ADB_KEYSTORE=$_c/fake/adb_temp_keys.xml sh "$_c/mod/dev-options-persist/service.sh" --daemon-stop >/dev/null 2>&1 &
done
wait
# a daemon that needed kill -9 can take a moment to go
_i=0
while ! gone $_dl && [ "$_i" -lt 25 ]; do
  sleep 0.2
  _i=$((_i + 1))
done
check "no daemon of a case left running after the cases" gone $_dl

# -- WebUI toasts for service.sh answers (tests/webui-toasts.js) --
if command -v node >/dev/null 2>&1; then
  node "$REPO/tests/webui-toasts.js" >"$W/ui.out" 2>&1
  _urc=$?
  _un=0
  while IFS= read -r _l; do
    case "$_l" in
      "ok   "*) ok "webui ${_l#ok   }"; _un=$((_un + 1)) ;;
      "FAIL "*) nok "webui ${_l#FAIL }"; _un=$((_un + 1)) ;;
      "     "*) echo "$_l" ;;
    esac
  done <"$W/ui.out"
  if [ "$_urc" != 0 ] || [ "$_un" -eq 0 ]; then
    nok "webui toast checks exited $_urc after $_un checks"
    tail -n 5 "$W/ui.out"
  fi
else
  skip "WebUI toast checks (no node)"
fi

echo "# $PASS passed, $FAIL failed, $SKIP skipped ($SHELL_ID)"
[ "$FAIL" -eq 0 ]
