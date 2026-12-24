#!/system/bin/sh
# shellcheck shell=ash disable=SC1091,SC3043,SC2034,SC2154,SC3045
#
# service.sh - boot flow, the enforcement daemon, and every command the WebUI
# calls.
#
# How the daemon stays cheap (v6):
#
#   The settings provider saves settings_global.xml / settings_secure.xml by
#   writing a .new file and renaming it into place, and init does the same
#   with /data/property/persistent_properties. The daemon runs one busybox
#   inotifyd on those directories (plus its own data directory, for the config
#   file) and reads its output from a FIFO with the `read` builtin. Waiting,
#   filtering and timekeeping are all builtins: an idle daemon spawns nothing.
#
#   Each source is only checked for the keys it holds, and each has a
#   cooldown. HyperOS rewrites settings_secure.xml every few seconds for
#   unrelated reasons, so secure checks are rate-limited per profile, while
#   the quiet sources (global settings, properties) are checked within a
#   second. A full verification of every key still runs on a long timer as a
#   safety net.
#
#   Without inotifyd (or with engine=poll) the daemon falls back to a timed
#   poll that stats the same files and checks only what changed.

# The WebUI and the command line start this under the system shell (mksh).
# There every $(...) costs about 20 ms on HyperOS, against under 2 ms in
# busybox ash, and --status took 2.5 s instead of 0.4 s. So it re-runs
# itself under the root manager's busybox, as the boot scripts already do.
if [ -z "$BB_ASH_VERSION" ] && [ -z "$DOP_REEXEC" ]; then
  for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$_bb" ] && [ -f "$0" ]; then
      DOP_REEXEC=1
      export DOP_REEXEC
      exec "$_bb" sh "$0" "$@"
    fi
  done
  unset _bb
fi

# No command here reads stdin, but `settings`, `appops` and `pm` hand it to
# system_server: a file there that SELinux keeps from it makes them fail.
exec </dev/null

MODDIR="${0%/*}"
case "$MODDIR" in
  '' | "$0" | .) MODDIR="/data/adb/modules/dev-options-persist" ;;
esac

. "$MODDIR/sh/common.sh"

ensure_dirs

# ── Checking and applying ─────────────────────────────────────────────────────
# RES_<key> holds the last result for each key: ok | fail | unread | skip.
for _k in $KEYS; do
  eval "RES_$_k=''"
done
unset _k

APPLIED=0
WIFI_RETRY=0
# Since when the apply lock has been busy for the daemon (0 = free), and
# whether that was logged.
BUSY_SINCE=0
BUSY_LOGGED=0
# Keys whose original could not be saved; each is logged once per process.
SO_FAILED=" "

# lock_busy - the apply lock was busy: a warning once it has stayed busy
# for 10 seconds, so a check that never runs shows up in the log.
lock_busy() {
  now_up
  if [ "$BUSY_SINCE" -eq 0 ]; then
    BUSY_SINCE=$NOW
  elif [ "$BUSY_LOGGED" -eq 0 ] && [ $((NOW - BUSY_SINCE)) -ge 10 ]; then
    BUSY_LOGGED=1
    _lb=""
    [ -f "$APPLY_LOCK/pid" ] && read -r _lb <"$APPLY_LOCK/pid" 2>/dev/null
    log_warn "Apply lock busy for $((NOW - BUSY_SINCE))s (held by pid ${_lb:-?}) - checks wait"
    unset _lb
  fi
  return 0
}

# check_keys <keys> - verify and correct. Returns 1 if the apply lock was
# busy (another process is applying right now); the caller retries later.
check_keys() {
  APPLIED=0
  # Nothing to do for keys that are not managed and were never written:
  # no lock, no process at all (HyperOS rewrites settings_secure.xml every
  # few seconds, also when extended_power_menu is skip).
  _ck_need=0
  for _ck_k in $1; do
    eval "_ck_want=\$CFG_$_ck_k"
    if [ "$_ck_want" != skip ] || is_touched "$_ck_k"; then
      _ck_need=1
      break
    fi
  done
  if [ "$_ck_need" -eq 0 ]; then
    for _ck_k in $1; do
      eval "RES_$_ck_k=skip"
    done
    # A pairing window that ran out is closed here too.
    pair_due "$1" && pair_end
    refresh_status
    unset _ck_k _ck_want _ck_need
    return 0
  fi

  if ! lock_acquire "$APPLY_LOCK" 3; then
    lock_busy
    return 1
  fi
  if [ "$BUSY_LOGGED" -eq 1 ]; then
    now_up
    log_info "Apply lock free again after $((NOW - BUSY_SINCE))s"
  fi
  BUSY_SINCE=0 BUSY_LOGGED=0
  pair_due "$1" && pair_end
  _ck_fresh=0
  for _ck_k in $1; do
    eval "_ck_want=\$CFG_$_ck_k"
    _ck_cfg=$_ck_want
    _ck_net=0
    # Pairing window open: Developer Options stay shown.
    if [ "$_ck_k" = development_settings_enabled ] && [ -f "$PAIR_FILE" ]; then
      eval "RES_$_ck_k=ok"
      continue
    fi
    eval "_ck_prev=\$RES_$_ck_k"
    if [ "$_ck_want" = skip ] && is_touched "$_ck_k"; then
      # The key is about to be handed back. The config this pass started
      # with may be stale (the WebUI can have managed the key again a moment
      # ago), so the file is read once more first.
      load_config
      eval "_ck_want=\$CFG_$_ck_k"
      if [ "$_ck_want" = skip ]; then
        # Handed back to the user: from now on Restore Original and
        # uninstall leave this key alone. An invalid value in a hand-edited
        # file only counts as skip for now; it does not hand the key back.
        case "$CFG_BAD " in
          *" $_ck_k="*) ;;
          *)
            set_touched "$_ck_k" 0
            log_info "$_ck_k: no longer managed - left as it is" ;;
        esac
      fi
    fi
    if [ "$_ck_want" = skip ]; then
      eval "RES_$_ck_k=skip"
      continue
    fi
    # adb_enabled=usb: the wanted value follows the cable.
    key_want "$_ck_k"
    _ck_want=$WANT
    if [ "$_ck_want" = nodetect ]; then
      [ "$_ck_prev" = fail ] ||
        log_error "$_ck_k=usb: this device does not show the USB cable state - USB debugging left as it is"
      eval "RES_$_ck_k=fail"
      continue
    fi
    # adb_enabled=usb, less than USB_OFF_DELAY after the unplug: left as it is.
    if [ "$_ck_want" = hold ]; then
      eval "RES_$_ck_k=ok"
      continue
    fi

    if ! read_live "$_ck_k"; then
      # During a reboot the services go away before the daemon is killed;
      # that is expected, and the rest of the pass is skipped.
      if system_down; then
        log_debug "$_ck_k: system shutting down - checks skipped"
        eval "RES_$_ck_k=unread"
        break
      fi
      [ "$_ck_prev" = unread ] ||
        log_warn "$_ck_k: settings service not answering - will retry"
      eval "RES_$_ck_k=unread"
      continue
    fi
    # adb_wifi_enabled=1: turned on after a connect to a network Android
    # trusts. Anything else leaves it as it is (no prompt on the phone, no
    # fight with an off), so the check counts as ok.
    if [ "$_ck_want" = net ]; then
      eval "RES_$_ck_k=ok"
      if [ "$LIVE" = 1 ]; then
        WIFI_ARM=0
        continue
      fi
      [ "$WIFI_ARM" -eq 1 ] && wifi_up || continue
      if [ "$WIFI_LEFT" -le 0 ]; then
        WIFI_ARM=0
        continue
      fi
      WIFI_LEFT=$((WIFI_LEFT - 1))
      wifi_net
      case "$WIFI_NET" in
        trusted) ;;
        untrusted)
          WIFI_ARM=0
          log_info "Wireless debugging: this Wi-Fi network is not trusted yet - left off"
          continue ;;
        *)
          # Connected, but Android does not show the network yet.
          WIFI_RETRY=1
          continue ;;
      esac
      if [ "$WIFI_TRIES" -ge 2 ]; then
        WIFI_ARM=0
        log_warn "Wireless debugging: Android turned it off again - left off until the next Wi-Fi connect"
        continue
      fi
      WIFI_TRIES=$((WIFI_TRIES + 1))
      _ck_want=1
      _ck_net=1
    fi
    if [ "$LIVE" = "$_ck_want" ]; then
      eval "RES_$_ck_k=ok"
      [ "$_ck_k" = adb_enabled ] && [ -f "$USB_UNLOCK" ] && rm -f "$USB_UNLOCK"
      continue
    fi
    # adb_enabled=usb, plugged in while the phone is locked: turned on after
    # the unlock (the daemon looks again, usb_watch).
    if [ "$_ck_k" = adb_enabled ] && [ "$_ck_cfg" = usb ] && [ "$_ck_want" = 1 ] && device_locked; then
      eval "RES_$_ck_k=ok"
      if [ ! -f "$USB_UNLOCK" ]; then
        now_up
        printf '%s\n' "$NOW" >"$USB_UNLOCK" 2>/dev/null
        log_info "USB: phone locked - USB debugging turns on after the unlock"
      fi
      continue
    fi
    # A value that looks wrong while the system is going down is not trusted:
    # an unset-looking property then usually just means the property service
    # has stopped.
    if system_down; then
      log_debug "$_ck_k: system shutting down - not correcting"
      break
    fi

    # The first write since the module took this key over: the snapshot
    # gets the value from right before it, and the key is marked as one to
    # put back on Restore Original and uninstall.
    # Without its original (or its managed mark) the key could never be put
    # back, so it is left alone until both can be written.
    if ! is_touched "$_ck_k"; then
      # A take-over is checked against the files once more: the WebUI may
      # have removed or changed the key a moment ago (the daemon then took
      # a removed custom key over again with its old value). A changed
      # value is checked on the next pass, which the config change starts.
      if [ "$_ck_fresh" -eq 0 ]; then
        load_config
        _ck_fresh=1
      fi
      eval "_ck_now=\${CFG_$_ck_k-}"
      case " $KEYS " in
        *" $_ck_k "*) ;;
        *) _ck_now="" ;;
      esac
      if [ "$_ck_now" != "$_ck_cfg" ]; then
        eval "RES_$_ck_k=skip"
        continue
      fi
      if ! set_original "$_ck_k" "$LIVE_RAW" || ! set_touched "$_ck_k" 1; then
        case "$SO_FAILED" in
          *" $_ck_k "*) ;;
          *)
            SO_FAILED="$SO_FAILED$_ck_k "
            log_error "$_ck_k: the original value could not be saved - not changed until it can" ;;
        esac
        eval "RES_$_ck_k=fail"
        continue
      fi
      log_info "Captured original $_ck_k=${LIVE_RAW:-<unset>}"
    fi

    _ck_old=${LIVE:-<unset>}
    set_live "$_ck_k" "$_ck_want"
    if read_live "$_ck_k" && [ "$LIVE" = "$_ck_want" ]; then
      log_info "$_ck_k: $_ck_old -> $_ck_want"
      [ "$_ck_k" = adb_enabled ] && [ -f "$USB_UNLOCK" ] && rm -f "$USB_UNLOCK"
      APPLIED=$((APPLIED + 1))
      eval "RES_$_ck_k=ok"
    else
      # The chosen mock location app was uninstalled: Android has already
      # dropped its permission, so the choice is released instead of being
      # reported as a failure forever.
      if [ "$_ck_k" = mock_location_app ] && [ "$(pkg_state "$_ck_want")" = missing ]; then
        if write_cfg mock_location_app skip; then
          CFG_mock_location_app=skip
          set_touched mock_location_app 0
          eval "RES_$_ck_k=skip"
          log_info "mock_location_app: $_ck_want was uninstalled - no longer managed"
        fi
        continue
      fi
      # Unreadable after the write: the service went away in between. That
      # is "not answering", not a failed write.
      if ! read_live "$_ck_k"; then
        if system_down; then
          log_debug "$_ck_k: system shutting down - checks skipped"
        elif [ "$_ck_prev" != unread ]; then
          log_warn "$_ck_k: settings service not answering - will retry"
        fi
        eval "RES_$_ck_k=unread"
        continue
      fi
      # Android may turn wireless debugging off again while it is still
      # connecting (right after boot). The first time is no error; the
      # daemon looks again WIFI_POLL seconds later.
      if [ "$_ck_net" -eq 1 ] && [ "$WIFI_TRIES" -lt 2 ]; then
        log_warn "Wireless debugging did not stay on (first try after this connect)"
        WIFI_RETRY=1
        eval "RES_$_ck_k=ok"
        continue
      fi
      # Logged once per failure streak, not on every retry.
      [ "$_ck_prev" = fail ] ||
        log_error "$_ck_k could not be set to $_ck_want (still ${LIVE:-<unset>})"
      eval "RES_$_ck_k=fail"
    fi
  done
  lock_release "$APPLY_LOCK"

  if [ "$APPLIED" -gt 0 ]; then
    write_state "APPLIES=$(($(read_state_num APPLIES) + APPLIED))" \
      "LAST_APPLY=$(date +%s)"
    log_rotate
  fi
  refresh_status
  unset _ck_k _ck_want _ck_prev _ck_old _ck_need _ck_fresh _ck_cfg _ck_now _ck_net
  return 0
}

# pair_due <keys> - a pairing window ran out and this check covers Developer
# Options, so closing it here also hides them again. A check of other keys
# leaves the file: pair_watch keeps the global keys due until one closes it.
pair_due() {
  case " $1 " in *" development_settings_enabled "*) ;; *) return 1 ;; esac
  [ -f "$PAIR_FILE" ] && ! pair_active
}

# refresh_status - Not Working if any key failed; Working once every managed
# key has been verified. While the settings service is down the previous
# status is kept rather than flapping.
refresh_status() {
  _rs_fail=0
  _rs_unread=0
  _rs_unknown=0
  for _rs_k in $KEYS; do
    eval "_rs_v=\$RES_$_rs_k"
    case "$_rs_v" in
      fail) _rs_fail=1 ;;
      unread) _rs_unread=1 ;;
      '') _rs_unknown=1 ;;
    esac
  done
  if [ "$_rs_fail" -eq 1 ]; then
    update_module_prop "Not Working"
  elif [ "$_rs_unread" -eq 0 ] && [ "$_rs_unknown" -eq 0 ]; then
    update_module_prop "Working"
  fi
  unset _rs_fail _rs_unread _rs_unknown _rs_k _rs_v
}

# ── Daemon lifecycle ──────────────────────────────────────────────────────────
WPID=""
SLEEP_PID=""

daemon_shutdown() {
  trap - TERM INT HUP USR1
  [ -n "$WPID" ] && kill "$WPID" 2>/dev/null
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
  rm -f "$PID_FILE" "$WATCHER_PID_FILE" "$FIFO" 2>/dev/null
  write_state "DAEMON=stopped" "DAEMON_PID=0" "WATCHER_PID=0"
  update_module_prop "Stopped"
  log_info "Daemon stopping (pid $$)"
  exit 0
}

# USR1 from `--config`: in the poll engine, wake up now instead of at the end
# of the tick. (The event engine sees the config file change on its own.)
WAKE=0
daemon_wake() {
  WAKE=1
  [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
}

apply_profile() {
  set_profile_vars "$CFG_profile"
  ACTIVE_PROFILE=$CFG_profile
}

# on_config_change - reload, then re-check everything against the new values.
# What changed is told from what the daemon runs with (ACTIVE_*), not from
# CFG_*: check_keys may have read the new file already.
on_config_change() {
  load_config warn
  # Choosing wireless debugging counts as a connect: on now if trusted.
  [ "$CFG_adb_wifi_enabled" = 1 ] && [ "$ACTIVE_WIFI" != 1 ] && wifi_arm
  ACTIVE_WIFI=$CFG_adb_wifi_enabled
  log_debug "Config reloaded"
  if [ "$CFG_profile" != "$ACTIVE_PROFILE" ]; then
    apply_profile
    now_up
    NEXT_FULL=$((NOW + FULL))
    write_state "PROFILE=$CFG_profile"
    log_info "Profile is now $CFG_profile"
  fi
  if [ "$CFG_engine" != "$ACTIVE_ENGINE" ]; then
    log_info "Engine setting changed to $CFG_engine - switching"
    RESELECT=1
  fi
  DG=1 DS=1 DP=1 DA=1
  DUE_G=0 DUE_S=0 DUE_P=0 DUE_A=0
}

# usb_watch - with adb_enabled=usb, a cable change makes the global keys due
# at once; so do the end of the off delay after an unplug (USB_OFF) and, while
# USB debugging waits for the unlock (USB_UNLOCK), a look at the lock every
# USB_POLL / USB_LOCK_SLOW seconds. Builtins only (files written only on a
# change); called on every pass of the daemon loop.
CABLE_LAST=""
USB_OFF_AT=0
USB_LOCK_AT=0
usb_watch() {
  if [ "$CFG_adb_enabled" != usb ]; then
    CABLE_LAST="" USB_OFF_AT=0 USB_LOCK_AT=0
    [ -f "$USB_OFF" ] && rm -f "$USB_OFF"
    [ -f "$USB_UNLOCK" ] && rm -f "$USB_UNLOCK"
    return 0
  fi
  usb_cable
  now_up
  if [ "$CABLE" != "$CABLE_LAST" ]; then
    if [ "$CABLE" = 0 ] && [ "$CABLE_LAST" = 1 ]; then
      printf '%s\n' "$NOW" >"$USB_OFF" 2>/dev/null
      USB_OFF_AT=$((NOW + USB_OFF_DELAY))
      log_info "USB: no computer connected - USB debugging off in ${USB_OFF_DELAY}s unless it comes back"
    else
      [ -f "$USB_OFF" ] && rm -f "$USB_OFF"
      USB_OFF_AT=0
      if [ -n "$CABLE_LAST" ]; then
        case "$CABLE" in
          1) log_info "USB: connected to a computer" ;;
          0) log_info "USB: no computer connected" ;;
        esac
      fi
    fi
    [ "$CABLE" = 1 ] || { [ -f "$USB_UNLOCK" ] && rm -f "$USB_UNLOCK"; }
    CABLE_LAST=$CABLE
    DG=1
    DUE_G=0
  fi
  if [ "$USB_OFF_AT" -gt 0 ] && [ "$NOW" -ge "$USB_OFF_AT" ]; then
    USB_OFF_AT=0
    DG=1
    DUE_G=0
  fi
  if [ -f "$USB_UNLOCK" ]; then
    if [ "$NOW" -ge "$USB_LOCK_AT" ]; then
      _uw_s=""
      read -r _uw_s <"$USB_UNLOCK" 2>/dev/null
      case "$_uw_s" in '' | *[!0-9]*) _uw_s=$NOW ;; esac
      if [ $((NOW - _uw_s)) -lt "$USB_LOCK_FAST" ]; then
        USB_LOCK_AT=$((NOW + USB_POLL))
      else
        USB_LOCK_AT=$((NOW + USB_LOCK_SLOW))
      fi
      unset _uw_s
      DG=1
      DUE_G=0
    fi
  else
    USB_LOCK_AT=0
  fi
}

# usb_cap - how long the daemon may wait before the next usb_watch, into T.
usb_cap() {
  [ "$CFG_adb_enabled" = usb ] && [ "$T" -gt "$USB_POLL" ] && T=$USB_POLL
  return 0
}

# wifi_arm - a connect: wireless debugging may be turned on again.
wifi_arm() {
  WIFI_ARM=1 WIFI_LEFT=3 WIFI_TRIES=0
}

# wifi_watch - with adb_wifi_enabled=1, the Wi-Fi interface coming up makes
# the global keys due a few seconds later (Android first finishes the
# connect). A drop and reconnect between two looks shows in the link's change
# counter. Builtins only; called on every pass of the daemon loop.
WIFI_UP_LAST=""
WIFI_CHG_LAST=""
WIFI_DUE_AT=0
wifi_watch() {
  if [ "$CFG_adb_wifi_enabled" != 1 ]; then
    WIFI_UP_LAST="" WIFI_CHG_LAST="" WIFI_DUE_AT=0 WIFI_RETRY=0
    return 0
  fi
  if wifi_up; then _ww=1; else _ww=0; fi
  now_up
  wifi_changes
  if [ "$_ww" != "$WIFI_UP_LAST" ] || [ "$WIFI_CHG" != "$WIFI_CHG_LAST" ]; then
    if [ "$_ww" = 1 ] && [ -n "$WIFI_UP_LAST" ]; then
      log_debug "Wi-Fi connected"
      wifi_arm
      WIFI_DUE_AT=$((NOW + 5))
    fi
    WIFI_UP_LAST=$_ww
    WIFI_CHG_LAST=$WIFI_CHG
  fi
  if [ "$WIFI_RETRY" -eq 1 ]; then
    WIFI_RETRY=0
    WIFI_DUE_AT=$((NOW + WIFI_POLL))
  fi
  if [ "$WIFI_DUE_AT" -gt 0 ] && [ "$NOW" -ge "$WIFI_DUE_AT" ]; then
    WIFI_DUE_AT=0
    DG=1
    DUE_G=0
  fi
  unset _ww
}

# wifi_cap - how long the daemon may wait before the next wifi_watch, into T.
wifi_cap() {
  [ "$CFG_adb_wifi_enabled" = 1 ] || return 0
  [ "$T" -gt "$WIFI_POLL" ] && T=$WIFI_POLL
  if [ "$WIFI_DUE_AT" -gt 0 ]; then
    _wc=$((WIFI_DUE_AT - NOW))
    [ "$_wc" -lt 1 ] && _wc=1
    [ "$T" -gt "$_wc" ] && T=$_wc
    unset _wc
  fi
  return 0
}

# pair_watch / pair_cap - the end of a pairing window makes the global keys
# due, so Developer Options are hidden again on time.
pair_watch() {
  [ -f "$PAIR_FILE" ] || return 0
  pair_active && return 0
  DG=1
  DUE_G=0
}
pair_cap() {
  [ -f "$PAIR_FILE" ] || return 0
  pair_active
  # Not _pc: loop_poll keeps the config fingerprint there.
  _pcc=$((PAIR_UNTIL - NOW))
  [ "$_pcc" -lt 1 ] && _pcc=1
  [ "$T" -gt "$_pcc" ] && T=$_pcc
  unset _pcc
  return 0
}

# process_dirty - run the checks that are due. Cooldowns only delay a check;
# a dirty flag is never dropped without the check having run.
process_dirty() {
  now_up
  if [ "$NOW" -ge "$NEXT_FULL" ]; then
    check_keys "$KEYS" && {
      DG=0 DS=0 DP=0 DA=0
      DUE_G=$((NOW + CD_FAST)) DUE_S=$((NOW + CD_SECURE)) DUE_P=$((NOW + CD_FAST))
      DUE_A=$((NOW + CD_FAST))
      NEXT_FULL=$((NOW + FULL))
      log_debug "Full verification"
      log_rotate
    }
    return 0
  fi
  if [ "$DG" -eq 1 ] && [ "$NOW" -ge "$DUE_G" ]; then
    check_keys "$KEYS_GLOBAL" && { DG=0; DUE_G=$((NOW + CD_FAST)); }
  fi
  if [ "$DS" -eq 1 ] && [ "$NOW" -ge "$DUE_S" ]; then
    check_keys "$KEYS_SECURE" && { DS=0; DUE_S=$((NOW + CD_SECURE)); }
  fi
  if [ "$DP" -eq 1 ] && [ "$NOW" -ge "$DUE_P" ]; then
    check_keys "$KEYS_PROP" && { DP=0; DUE_P=$((NOW + CD_FAST)); }
  fi
  if [ "$DA" -eq 1 ] && [ "$NOW" -ge "$DUE_A" ]; then
    check_keys "$KEYS_APPOP" && { DA=0; DUE_A=$((NOW + CD_FAST)); }
  fi
  return 0
}

# next_timeout <cap> - seconds until the next due check, into T.
next_timeout() {
  T=$((NEXT_FULL - NOW))
  [ "$DG" -eq 1 ] && [ $((DUE_G - NOW)) -lt "$T" ] && T=$((DUE_G - NOW))
  [ "$DS" -eq 1 ] && [ $((DUE_S - NOW)) -lt "$T" ] && T=$((DUE_S - NOW))
  [ "$DP" -eq 1 ] && [ $((DUE_P - NOW)) -lt "$T" ] && T=$((DUE_P - NOW))
  [ "$DA" -eq 1 ] && [ $((DUE_A - NOW)) -lt "$T" ] && T=$((DUE_A - NOW))
  [ "$T" -gt "$1" ] && T=$1
  [ "$T" -lt 1 ] && T=1
}

# ── Event engine ──────────────────────────────────────────────────────────────
WATCH_CAP=60 # the watcher's health is checked at least this often
W_RESTARTS=0
W_WINDOW=0

start_watcher() {
  rm -f "$FIFO" 2>/dev/null
  [ -n "$CMD_MKFIFO" ] || return 1
  $CMD_MKFIFO "$FIFO" 2>/dev/null || return 1
  # Opened read-write so the open never blocks and a dead writer cannot turn
  # every read into an instant EOF. Death is detected by pid_alive instead.
  exec 3<>"$FIFO"
  # shellcheck disable=SC2086
  # packages.xml is written in place (Android 14+ ResilientAtomicFile), so
  # /data/system also needs close-write events, not only renames.
  $CMD_INOTIFYD - "$SETTINGS_DIR:y" "$PROP_DIR:y" "$SYSTEM_DIR:wy" "$DATA_DIR:wy" \
    >&3 2>/dev/null </dev/null &
  WPID=$!
  echo "$WPID" >"$WATCHER_PID_FILE" 2>/dev/null
  write_state "WATCHER_PID=$WPID"
  return 0
}

stop_watcher() {
  [ -n "$WPID" ] && kill "$WPID" 2>/dev/null
  [ -n "$WPID" ] && wait "$WPID" 2>/dev/null
  WPID=""
  exec 3<&- 2>/dev/null
  rm -f "$FIFO" "$WATCHER_PID_FILE" 2>/dev/null
}

# restart_watcher - returns 1 after five restarts in ten minutes, which means
# inotify does not work here and the poll engine should take over.
restart_watcher() {
  now_up
  if [ $((NOW - W_WINDOW)) -gt 600 ]; then
    W_WINDOW=$NOW
    W_RESTARTS=0
  fi
  W_RESTARTS=$((W_RESTARTS + 1))
  [ "$W_RESTARTS" -gt 5 ] && return 1
  log_warn "Event watcher exited - restarting it"
  stop_watcher
  start_watcher || return 1
  # Anything could have changed while it was down.
  DG=1 DS=1 DP=1 DA=1
  return 0
}

loop_events() {
  if ! start_watcher; then
    log_warn "Could not start the event watcher - using the poll engine"
    return 2
  fi
  write_state "MODE=events" "INTERVAL=0"
  log_info "Event engine running (inotifyd pid $WPID; cooldowns ${CD_FAST}s/${CD_SECURE}s, full check every ${FULL}s)"

  while :; do
    now_up
    next_timeout "$WATCH_CAP"
    usb_cap
    wifi_cap
    pair_cap
    _ev="" _dir="" _name=""
    WAKE=0
    if read -t "$T" -r _ev _dir _name <&3; then
      case "$_ev" in
        *o* | *x*) DG=1 DS=1 DP=1 DA=1 ;; # queue overflow / watch lost
      esac
      case "$_dir" in
        "$SETTINGS_DIR")
          case "$_name" in
            settings_global.xml) DG=1 ;;
            settings_secure.xml | settings_system.xml) DS=1 ;;
          esac ;;
        "$PROP_DIR")
          [ "$_name" = persistent_properties ] && DP=1 ;;
        "$SYSTEM_DIR")
          # AppOps are saved about 10 s after a change; packages.xml moves
          # when an app is installed, updated or removed.
          case "$_name" in
            appops_accesses.xml | appops.xml | packages.xml) DA=1 ;;
          esac ;;
        "$DATA_DIR")
          case "$_name" in
            config | custom) on_config_change ;;
          esac ;;
      esac
    elif ! pid_alive "$WPID"; then
      restart_watcher || {
        log_error "Event watcher keeps exiting - switching to the poll engine"
        stop_watcher
        return 2
      }
    fi
    usb_watch
    wifi_watch
    pair_watch
    process_dirty
    if [ "$RESELECT" -eq 1 ]; then
      stop_watcher
      return 0
    fi
  done
}

# ── Poll engine ───────────────────────────────────────────────────────────────
# poll_fingerprint - "<file> <mtime>" per existing file. Parsed by name, so
# a missing file cannot shift the others.
poll_fingerprint() {
  [ -n "$CMD_STAT" ] || return 0
  # shellcheck disable=SC2086
  $CMD_STAT -c '%n %Y' "$SETTINGS_GLOBAL_XML" "$SETTINGS_SECURE_XML" \
    "$SETTINGS_SYSTEM_XML" "$PROP_FILE" "$CONFIG_FILE" "$CUSTOM_FILE" \
    "$SYSTEM_DIR/appops_accesses.xml" \
    "$SYSTEM_DIR/appops.xml" "$PACKAGES_XML" 2>/dev/null
}

# read_fingerprint - sets F_G F_S F_P F_C F_A from poll_fingerprint.
read_fingerprint() {
  F_G="" F_S="" F_P="" F_C="" F_A=""
  while read -r _rf_n _rf_t; do
    case "$_rf_n" in
      "$SETTINGS_GLOBAL_XML") F_G=$_rf_t ;;
      "$SETTINGS_SECURE_XML" | "$SETTINGS_SYSTEM_XML") F_S="$F_S$_rf_t." ;;
      "$PROP_FILE") F_P=$_rf_t ;;
      "$CONFIG_FILE" | "$CUSTOM_FILE") F_C="$F_C$_rf_t." ;;
      *) F_A="$F_A$_rf_t." ;;
    esac
  done <<FP
$(poll_fingerprint)
FP
  unset _rf_n _rf_t
}

loop_poll() {
  write_state "MODE=poll" "INTERVAL=$POLL" "WATCHER_PID=0"
  log_info "Poll engine running (every ${POLL}s, full check every ${FULL}s)"
  read_fingerprint
  _pg=$F_G _ps=$F_S _pp=$F_P _pc=$F_C _pa=$F_A
  now_up
  _pnext=$((NOW + POLL))

  while :; do
    # With adb_enabled=usb the tick is shortened to USB_POLL for the cable
    # check; the files are still compared only once per POLL.
    T=$POLL
    usb_cap
    wifi_cap
    pair_cap
    sleep "$T" &
    SLEEP_PID=$!
    wait "$SLEEP_PID"
    SLEEP_PID=""
    now_up
    usb_watch
    wifi_watch
    pair_watch
    if [ "$NOW" -lt "$_pnext" ] && [ "$WAKE" -eq 0 ]; then
      DUE_G=0
      process_dirty
      [ "$RESELECT" -eq 1 ] && return 0
      continue
    fi
    _pnext=$((NOW + POLL))

    if [ -n "$CMD_STAT" ]; then
      read_fingerprint
      [ "$F_G" != "$_pg" ] && DG=1
      [ "$F_S" != "$_ps" ] && DS=1
      [ "$F_P" != "$_pp" ] && DP=1
      [ "$F_A" != "$_pa" ] && DA=1
      if [ "$F_C" != "$_pc" ] || [ "$WAKE" -eq 1 ]; then
        WAKE=0
        on_config_change
        write_state "INTERVAL=$POLL"
      fi
      _pg=$F_G _ps=$F_S _pp=$F_P _pc=$F_C _pa=$F_A
    else
      [ "$WAKE" -eq 1 ] && {
        WAKE=0
        on_config_change
      }
      load_config
      DG=1 DS=1 DP=1 DA=1
    fi
    # No cooldowns here: the tick already is one.
    DUE_G=0 DUE_S=0 DUE_P=0 DUE_A=0
    process_dirty
    [ "$RESELECT" -eq 1 ] && return 0
  done
}

# ── Daemon entry ──────────────────────────────────────────────────────────────
daemon_main() {
  if daemon_is_running && [ "$(daemon_pid)" != "$$" ]; then
    log_warn "Daemon already running (pid $(daemon_pid)) - not starting a second one"
    return 0
  fi

  daemon_detach
  # Traps first: `--config` signals whatever the PID file names.
  trap 'daemon_shutdown' TERM INT HUP
  trap 'daemon_wake' USR1
  echo "$$" >"$PID_FILE"

  load_config warn
  apply_profile
  ACTIVE_WIFI=$CFG_adb_wifi_enabled
  write_state "DAEMON=running" "DAEMON_PID=$$" "STARTED=$(date +%s)" \
    "PROFILE=$CFG_profile" "WATCHER_PID=0" "PAUSED=0"
  log_sep "Daemon started (pid $$, profile $CFG_profile, engine $CFG_engine)"

  # Everything is checked once at start.
  now_up
  DG=0 DS=0 DP=0 DA=0
  DUE_G=0 DUE_S=0 DUE_P=0 DUE_A=0
  NEXT_FULL=0
  process_dirty
  if [ "$APPLIED" -gt 0 ]; then
    log_info "Start-up check: $APPLIED correction(s)"
  fi

  while :; do
    RESELECT=0
    ACTIVE_ENGINE=$CFG_engine
    _dm_rc=2
    if [ "$CFG_engine" = auto ] && [ -n "$CMD_INOTIFYD" ] &&
      [ -d "$SETTINGS_DIR" ] && [ -d "$PROP_DIR" ]; then
      loop_events
      _dm_rc=$?
    fi
    if [ "$_dm_rc" -eq 2 ]; then
      [ "$CFG_engine" = auto ] && [ -z "$CMD_INOTIFYD" ] &&
        log_warn "busybox inotifyd not found - using the poll engine"
      loop_poll
    fi
  done
}

# ── Commands ──────────────────────────────────────────────────────────────────
cmd_apply() {
  load_config
  check_keys "$KEYS" || {
    echo "applied=0"
    echo "error=busy"
    echo "rc=1"
    return 1
  }
  log_info "Manual apply: $APPLIED correction(s)"
  echo "applied=$APPLIED"
  if daemon_is_running; then
    echo "daemon=running"
  else
    if [ "$(read_state_num PAUSED)" -eq 1 ]; then
      log_info "Resuming enforcement"
    else
      log_warn "Daemon was not running - starting it"
    fi
    cmd_daemon_start >/dev/null
    daemon_is_running && echo "daemon=restarted" || echo "daemon=failed"
  fi
  echo "rc=0"
}

cmd_restore() {
  if [ ! -f "$ORIGINAL_FILE" ]; then
    log_error "No original snapshot to restore from"
    echo "rc=1"
    return 1
  fi
  load_config
  log_sep "Restoring original values"
  # The apply lock comes first, so a busy lock leaves everything as it is.
  if ! lock_acquire "$APPLY_LOCK" 5; then
    log_error "Restore: another apply is running - nothing restored"
    echo "error=busy"
    echo "rc=1"
    return 1
  fi
  # A running daemon would put the managed values straight back, so
  # enforcement is paused until Apply Now or the next reboot.
  if daemon_is_running; then
    cmd_daemon_stop >/dev/null
    _cr_paused=1
  else
    _cr_paused=0
  fi
  restore_originals
  lock_release "$APPLY_LOCK"
  if [ "$_cr_paused" -eq 1 ]; then
    write_state "PAUSED=1"
    log_info "Enforcement paused - press Apply Now or reboot to resume"
  fi
  [ "$RESTORE_FAILED" -eq 0 ] || log_error "Restore: $RESTORE_FAILED setting(s) could not be put back"
  echo "restored=$RESTORED"
  echo "failed=$RESTORE_FAILED"
  echo "paused=$_cr_paused"
  echo "rc=0"
  unset _cr_paused
  return 0
}

# --snapshot - takes the current value of every setting the module has
# changed as its new original, so Restore Original and uninstall put back
# today's values instead of the ones from before the module. Keys the module
# has not written yet keep their normal behaviour (snapshot right before the
# first write).
cmd_snapshot() {
  load_config
  ensure_touched
  if ! lock_acquire "$APPLY_LOCK" 5; then
    echo "error=busy"
    echo "rc=1"
    return 1
  fi
  _cs_n=0
  _cs_bad=0
  _cs_fail=0
  for _cs_k in $KEYS; do
    is_touched "$_cs_k" || continue
    if read_live "$_cs_k"; then
      if set_original "$_cs_k" "$LIVE_RAW"; then
        log_info "snapshot: $_cs_k=$LIVE_RAW"
        _cs_n=$((_cs_n + 1))
      else
        log_error "snapshot: $_cs_k could not be saved - old original kept"
        _cs_fail=$((_cs_fail + 1))
      fi
    else
      log_warn "snapshot: $_cs_k unreadable - old original kept"
      _cs_bad=$((_cs_bad + 1))
    fi
  done
  lock_release "$APPLY_LOCK"
  log_info "New snapshot taken: $_cs_n value(s), $_cs_bad unreadable, $_cs_fail not saved"
  echo "snapped=$_cs_n"
  echo "unreadable=$_cs_bad"
  echo "failed=$_cs_fail"
  _cs_rc=0
  [ "$_cs_fail" -eq 0 ] || _cs_rc=1
  echo "rc=$_cs_rc"
  unset _cs_n _cs_bad _cs_fail _cs_k
  return "$_cs_rc"
}

# --export - writes the current config (managed keys + tuning, already
# validated by load_config) to EXPORT_DIR/dop-config-<date>.txt (-2, -3 ... within
# the same second; the export lock keeps two exports at once off one name).
cmd_export() {
  load_config
  if ! mkdir -p "$EXPORT_DIR" 2>/dev/null || [ ! -d "$EXPORT_DIR" ]; then
    log_error "Export: cannot create $EXPORT_DIR"
    echo "error=no-dir"
    echo "dir=$EXPORT_DIR"
    echo "rc=1"
    return 1
  fi
  if ! lock_acquire "$LOCK_DIR/export" 5; then
    log_error "Export: another export is still running - not saved"
    echo "error=write"
    echo "rc=1"
    return 1
  fi
  _ce_base="dop-config-$(date '+%Y%m%d-%H%M%S' 2>/dev/null)"
  _ce_name="$_ce_base.txt"
  _ce_i=1
  while [ -e "$EXPORT_DIR/$_ce_name" ]; do
    _ce_i=$((_ce_i + 1))
    _ce_name="$_ce_base-$_ce_i.txt"
  done
  _ce_tmp="$EXPORT_DIR/.$_ce_name.tmp"
  # Lines are counted like the other writers do: a short file is no export.
  _ce_ok=1
  _ce_n=0
  {
    printf '# Dev Options Persist config export\n' && _ce_n=$((_ce_n + 1)) || _ce_ok=0
    printf '# version '; module_version; printf '\n' && _ce_n=$((_ce_n + 1)) || _ce_ok=0
    printf '# created %s\n' "$(_ts)" && _ce_n=$((_ce_n + 1)) || _ce_ok=0
    for _ce_k in $BASE_KEYS; do
      eval "_ce_v=\$CFG_$_ce_k"
      printf '%s=%s\n' "$_ce_k" "$_ce_v" && _ce_n=$((_ce_n + 1)) || _ce_ok=0
    done
    for _ce_k in $CUSTOM_KEYS; do
      key_info "$_ce_k"
      eval "_ce_v=\$CFG_$_ce_k"
      printf 'custom=%s %s %s\n' "$KIND" "$TARGET" "$_ce_v" && _ce_n=$((_ce_n + 1)) || _ce_ok=0
    done
    printf 'profile=%s\nlog_level=%s\nengine=%s\n' "$CFG_profile" "$CFG_log_level" "$CFG_engine" && _ce_n=$((_ce_n + 3)) || _ce_ok=0
  } >"$_ce_tmp" 2>/dev/null
  if [ "$_ce_ok" -eq 1 ] && [ -s "$_ce_tmp" ] && _lines_ok "$_ce_tmp" "$_ce_n" &&
    mv -f "$_ce_tmp" "$EXPORT_DIR/$_ce_name" 2>/dev/null; then
    log_info "Export: config saved to $EXPORT_DIR/$_ce_name"
    echo "file=$_ce_name"
    echo "dir=$EXPORT_DIR"
    echo "rc=0"
    _ce_rc=0
  else
    rm -f "$_ce_tmp" 2>/dev/null
    log_error "Export: could not write $EXPORT_DIR/$_ce_name"
    echo "error=write"
    echo "rc=1"
    _ce_rc=1
  fi
  lock_release "$LOCK_DIR/export"
  unset _ce_name _ce_base _ce_i _ce_tmp _ce_k _ce_v _ce_ok _ce_n
  return "$_ce_rc"
}

# --backups - lists the config files in EXPORT_DIR, newest first:
# BACKUP=<name>|<size in bytes>
cmd_backups() {
  echo "dir=$EXPORT_DIR"
  if [ -d "$EXPORT_DIR" ]; then
    # ls -t sorts by time; names are checked below, so odd files are skipped.
    for _cb_f in $(ls -t "$EXPORT_DIR" 2>/dev/null); do
      case "$_cb_f" in
        *[!A-Za-z0-9._-]* | .*) continue ;;
        *.txt | *.conf) ;;
        *) continue ;;
      esac
      [ -f "$EXPORT_DIR/$_cb_f" ] || continue
      echo "BACKUP=$_cb_f|$(file_size "$EXPORT_DIR/$_cb_f")"
    done
  fi
  echo "rc=0"
  unset _cb_f
}

# --import <file name> - reads a config file from EXPORT_DIR and applies
# every valid line through --config, so each value gets the same checks as a
# tap in the WebUI. Invalid or unknown lines are skipped and logged.
# --import <file name> --dry-run - the same checks, but nothing is written or
# logged: each line that would change is listed as CHANGE=<key>|<now>|<new>,
# and sum=<sha256 of the lines read>. --import <file name> <sum> imports only
# when the file still gives those lines (else error=changed).
cmd_import() {
  case "$1" in
    '' | *[!A-Za-z0-9._-]* | .*)
      echo "error=bad-name"
      echo "rc=1"
      return 1 ;;
  esac
  _ci_dry=0 _ci_sum="" _ci_name=$1
  if [ "$2" = --dry-run ]; then _ci_dry=1; _log() { :; }; log_sep() { :; }; else _ci_sum=$2; fi
  _ci_f="$EXPORT_DIR/$1"
  if [ ! -f "$_ci_f" ]; then
    echo "error=not-found"
    echo "rc=1"
    return 1
  fi
  # A config file is a few hundred bytes; anything big is not one.
  if [ "$(file_size "$_ci_f")" -gt 16384 ]; then
    log_warn "Import: $1 is too big to be a config file - ignored"
    echo "error=too-big"
    echo "rc=1"
    return 1
  fi
  log_sep "Importing config from $1"
  load_config
  _ci_set=0
  _ci_same=0
  _ci_bad=0
  _ci_pairs=""
  _ci_cust=""
  while IFS= read -r _ci_l || [ -n "$_ci_l" ]; do
    case "$_ci_l" in
      *=*) ;;
      *) continue ;;
    esac
    _t=${_ci_l%%=*}
    _trim
    _ci_k=$_t
    _t=${_ci_l#*=}
    _trim
    _ci_v=$_t
    case "$_ci_k" in
      '' | '#'*) continue ;;
    esac
    # custom=<kind> <target> <value>
    if [ "$_ci_k" = custom ]; then
      set -f
      # shellcheck disable=SC2086
      set -- $_ci_v
      set +f
      if [ "$#" -eq 3 ] && valid_custom_target "$1" "$2" && valid_custom_value "$3"; then
        _ci_cust="$_ci_cust $1|$2|$3"
      else
        log_warn "Import: skipped invalid line: custom=$_ci_v"
        _ci_bad=$((_ci_bad + 1))
      fi
      continue
    fi
    _ci_ok=0
    case " $BASE_KEYS " in
      *" $_ci_k "*) valid_value "$_ci_k" "$_ci_v" && _ci_ok=1 ;;
      *)
        case "$_ci_k:$_ci_v" in
          profile:fast | profile:balanced | profile:battery) _ci_ok=1 ;;
          log_level:0 | log_level:1 | log_level:2) _ci_ok=1 ;;
          engine:auto | engine:poll) _ci_ok=1 ;;
        esac ;;
    esac
    if [ "$_ci_ok" -ne 1 ]; then
      log_warn "Import: skipped invalid line: $_ci_k=$_ci_v"
      _ci_bad=$((_ci_bad + 1))
      continue
    fi
    _ci_pairs="$_ci_pairs $_ci_k=$_ci_v"
  done <"$_ci_f"
  # The sum covers what is applied below, so a file changed after the dry run is refused.
  if [ "$_ci_dry" = 1 ] || [ -n "$_ci_sum" ]; then
    _ci_h=$(resolve_cmd sha256sum) && _ci_h=$(printf '%s\n%s\n' "$_ci_pairs" "$_ci_cust" | $_ci_h 2>/dev/null)
    _ci_h=${_ci_h%% *}
    case "$_ci_h" in *[!0-9a-f]*) _ci_h="" ;; esac
    [ "${#_ci_h}" -eq 64 ] || _ci_h=""
    if [ "$_ci_dry" = 0 ] && [ "$_ci_h" != "$_ci_sum" ]; then
      log_warn "Import: $_ci_name changed since its list was shown - nothing imported"
      echo "error=changed"
      echo "rc=1"
      unset _ci_f _ci_set _ci_same _ci_bad _ci_pairs _ci_l _ci_k _ci_v _ci_ok _t _ci_cust _ci_dry _ci_sum _ci_name _ci_h
      return 1
    fi
  fi

  # Applied after reading, so the file is closed before any write.
  for _ci_p in $_ci_pairs; do
    _ci_k=${_ci_p%%=*}
    _ci_v=${_ci_p#*=}
    [ "$_ci_dry" = 1 ] || load_config
    eval "_ci_cur=\$CFG_$_ci_k"
    if [ "$_ci_cur" = "$_ci_v" ]; then
      _ci_same=$((_ci_same + 1))
      continue
    fi
    case "$(cmd_config "$_ci_k" "$_ci_v" "$_ci_dry")" in
      *rc=0*)
        _ci_set=$((_ci_set + 1))
        [ "$_ci_dry" = 1 ] && echo "CHANGE=$_ci_k|$_ci_cur|$_ci_v" && eval "CFG_$_ci_k=\$_ci_v" ;;
      *)
        log_warn "Import: $_ci_k=$_ci_v not applied on this device"
        _ci_bad=$((_ci_bad + 1)) ;;
    esac
  done
  # A dry run writes nothing, so it keeps what the lines before would have
  # added (_ci_dadd: " kind|target|value", the last one counts) and how many
  # new targets that is (_ci_dn, counted against the list's limit).
  _ci_dadd="" _ci_dn=0
  for _ci_p in $_ci_cust; do
    # "|" quoted: unquoted, mksh reads it as a pattern alternative.
    _ci_kind=${_ci_p%%"|"*}
    _ci_v=${_ci_p##*"|"}
    _ci_t=${_ci_p#*"|"}
    _ci_t=${_ci_t%"|"*}
    load_config
    _ci_have=0
    _ci_now=-
    _ci_st=0
    for _ci_k in $CUSTOM_KEYS; do
      key_info "$_ci_k"
      eval "_ci_cur=\$CFG_$_ci_k"
      [ "$KIND" = "$_ci_kind" ] && [ "$TARGET" = "$_ci_t" ] && _ci_now=$_ci_cur _ci_st=1
      [ "$KIND" = "$_ci_kind" ] && [ "$TARGET" = "$_ci_t" ] && [ "$_ci_cur" = "$_ci_v" ] && _ci_have=1
    done
    case "$_ci_dadd" in
      *" $_ci_kind|$_ci_t|"*)
        _ci_now=${_ci_dadd##*" $_ci_kind|$_ci_t|"}
        _ci_now=${_ci_now%% *}
        _ci_st=1 _ci_have=0
        [ "$_ci_now" = "$_ci_v" ] && _ci_have=1 ;;
    esac
    if [ "$_ci_have" -eq 1 ]; then
      _ci_same=$((_ci_same + 1))
      continue
    fi
    # A target an earlier line added is there: changing it passes the checks.
    case "$_ci_dadd" in
      *" $_ci_kind|$_ci_t|"*) _ci_r=rc=0 ;;
      *) _ci_r=$(cmd_custom_add "$_ci_kind" "$_ci_t" "$_ci_v" "$_ci_dry" "$_ci_dn") ;;
    esac
    case "$_ci_r" in
      *rc=0*)
        _ci_set=$((_ci_set + 1))
        if [ "$_ci_dry" = 1 ]; then
          echo "CHANGE=$_ci_kind/$_ci_t|$_ci_now|$_ci_v"
          [ "$_ci_st" = 0 ] && _ci_dn=$((_ci_dn + 1))
          _ci_dadd="$_ci_dadd $_ci_kind|$_ci_t|$_ci_v"
        fi ;;
      *)
        log_warn "Import: custom $_ci_kind/$_ci_t=$_ci_v not added"
        _ci_bad=$((_ci_bad + 1)) ;;
    esac
  done
  log_info "Import done: $_ci_set changed, $_ci_same already set, $_ci_bad skipped"
  echo "changed=$_ci_set"
  echo "same=$_ci_same"
  echo "skipped=$_ci_bad"
  [ "$_ci_dry" = 1 ] && echo "dry=1" && [ -n "$_ci_h" ] && echo "sum=$_ci_h"
  echo "rc=0"
  unset _ci_f _ci_set _ci_same _ci_bad _ci_pairs _ci_l _ci_k _ci_v _ci_ok _ci_p _ci_cur _t \
    _ci_cust _ci_kind _ci_t _ci_have _ci_dry _ci_now _ci_sum _ci_name _ci_h _ci_dadd _ci_dn _ci_st _ci_r
  return 0
}

# write_custom <skip id> <set id> <kind> <target> <value> - rewrites
# CUSTOM_FILE from the loaded custom keys: drops <skip id>, and sets (or
# appends) <set id>. Needs load_config first.
write_custom() {
  lock_acquire "$CONFIG_LOCK" 5 || {
    log_warn "config lock busy, custom keys not written"
    return 1
  }
  _wcu_tmp="$CUSTOM_FILE.tmp.$$"
  _wcu_done=0
  _wcu_ok=1
  _wcu_n=0
  {
    printf '# Custom keys: <id> <kind> <target> <value>. Managed by the WebUI.\n' && _wcu_n=$((_wcu_n + 1)) || _wcu_ok=0
    for _wcu_k in $CUSTOM_KEYS; do
      [ "$_wcu_k" = "$1" ] && continue
      if [ "$_wcu_k" = "$2" ]; then
        printf '%s %s %s %s\n' "$2" "$3" "$4" "$5" && _wcu_n=$((_wcu_n + 1)) || _wcu_ok=0
        _wcu_done=1
        continue
      fi
      key_info "$_wcu_k"
      eval "_wcu_v=\$CFG_$_wcu_k"
      printf '%s %s %s %s\n' "$_wcu_k" "$KIND" "$TARGET" "$_wcu_v" && _wcu_n=$((_wcu_n + 1)) || _wcu_ok=0
    done
    if [ -n "$2" ] && [ "$_wcu_done" -eq 0 ]; then printf '%s %s %s %s\n' "$2" "$3" "$4" "$5" && _wcu_n=$((_wcu_n + 1)) || _wcu_ok=0; fi
  } >"$_wcu_tmp" 2>/dev/null
  _wcu_rc=1
  if [ "$_wcu_ok" -eq 1 ] && [ -s "$_wcu_tmp" ] && _lines_ok "$_wcu_tmp" "$_wcu_n"; then
    chmod 600 "$_wcu_tmp" 2>/dev/null
    mv -f "$_wcu_tmp" "$CUSTOM_FILE" 2>/dev/null && _wcu_rc=0
  fi
  rm -f "$_wcu_tmp" 2>/dev/null
  lock_release "$CONFIG_LOCK"
  unset _wcu_n _wcu_tmp _wcu_done _wcu_ok _wcu_k _wcu_v
  return "$_wcu_rc"
}

# --custom-add <kind> <target> <value> - manage any setting: kind is global,
# secure, system or prop (persist.* only). The same kind + target again
# changes the value.
cmd_custom_add() {
  if ! valid_custom_target "$1" "$2"; then
    echo "error=bad-target"
    echo "rc=1"
    return 1
  fi
  if ! valid_custom_value "$3"; then
    echo "error=bad-value"
    echo "rc=1"
    return 1
  fi
  load_config
  _cca_id=""
  _cca_max=0
  _cca_n=0
  for _cca_k in $CUSTOM_KEYS; do
    _cca_n=$((_cca_n + 1))
    _cca_num=${_cca_k#c}
    [ "$_cca_num" -gt "$_cca_max" ] && _cca_max=$_cca_num
    key_info "$_cca_k"
    [ "$KIND" = "$1" ] && [ "$TARGET" = "$2" ] && _cca_id=$_cca_k
  done
  _cca_new=0
  if [ -z "$_cca_id" ]; then
    # a dry run: <5> new keys added by the lines before count as stored
    [ "$4" = 1 ] && _cca_n=$((_cca_n + ${5:-0})) _cca_max=$((_cca_max + ${5:-0}))
    if [ "$_cca_n" -ge "$CUSTOM_MAX" ] || [ "$_cca_max" -ge 999 ]; then
      echo "error=full"
      echo "rc=1"
      unset _cca_id _cca_max _cca_n _cca_k _cca_num _cca_new
      return 1
    fi
    _cca_id="c$((_cca_max + 1))"
    _cca_new=1
  fi
  # a dry run (--import --dry-run) ends after the checks
  [ "$4" = 1 ] && echo "rc=0" && return 0
  # A new id may have been used by a deleted key: start it clean, so its
  # snapshot is taken fresh right before the first write. Without the apply
  # lock that cannot be done, so nothing is added.
  if [ "$_cca_new" -eq 1 ]; then
    if ! lock_acquire "$APPLY_LOCK" 5; then
      echo "error=busy"
      echo "rc=1"
      unset _cca_id _cca_max _cca_n _cca_k _cca_num _cca_new
      return 1
    fi
    # Its old managed mark or snapshot would stay with the new setting.
    if ! set_touched "$_cca_id" 0 || ! drop_original "$_cca_id"; then
      lock_release "$APPLY_LOCK"
      log_error "Custom: $_cca_id could not be cleared - nothing added"
      echo "error=write"
      echo "rc=1"
      unset _cca_id _cca_max _cca_n _cca_k _cca_num _cca_new
      return 1
    fi
  fi
  if ! write_custom "" "$_cca_id" "$1" "$2" "$3"; then
    [ "$_cca_new" -eq 1 ] && lock_release "$APPLY_LOCK"
    echo "rc=1"
    unset _cca_id _cca_max _cca_n _cca_k _cca_num _cca_new
    return 1
  fi
  [ "$_cca_new" -eq 1 ] && lock_release "$APPLY_LOCK"
  load_config
  if [ "$_cca_new" -eq 1 ]; then
    log_info "Custom: added $1/$2=$3"
  else
    log_info "Custom: $1/$2 is now $3"
  fi
  daemon_is_running && kill -USR1 "$(daemon_pid)" 2>/dev/null
  APPLIED=0
  check_keys "$_cca_id"
  echo "id=$_cca_id"
  echo "applied=$APPLIED"
  echo "rc=0"
  unset _cca_id _cca_max _cca_n _cca_k _cca_num _cca_new
  return 0
}

# --custom-peek <kind> <target> - prints the current value, so the WebUI can
# show it before the key is added. Read only.
cmd_custom_peek() {
  case "$2" in
    '' | .* | *[!A-Za-z0-9_.-]*)
      echo "error=bad-target"
      echo "rc=1"
      return 1 ;;
  esac
  case "$1:$2" in
    global:* | secure:* | system:*) _cp_v=$(settings get "$1" "$2" 2>/dev/null) ;;
    prop:persist.?*) _cp_v=$(getprop "$2" 2>/dev/null) ;;
    *)
      echo "error=bad-target"
      echo "rc=1"
      return 1 ;;
  esac
  case "$_cp_v" in
    *'Failure calling'* | *'Exception'* | *'cmd: '*)
      echo "error=unreadable"
      echo "rc=1"
      unset _cp_v
      return 1 ;;
  esac
  one_line "$_cp_v"
  printf 'value=%s\n' "$ONE_LINE"
  echo "rc=0"
  unset _cp_v
}

# --custom-names <kind> - every name of that kind with its current value, for
# the suggestions in the WebUI: N=<name>|<value>. Read only. Names that the
# module could not manage are left out.
cmd_custom_names() {
  case "$1" in
    global | secure | system)
      settings list "$1" 2>/dev/null | while IFS= read -r _cn_l; do
        _cn_k=${_cn_l%%=*}
        case "$_cn_k" in '' | .* | *[!A-Za-z0-9_.-]*) continue ;; esac
        [ "$_cn_k" = "$_cn_l" ] && continue
        printf 'N=%s|%.40s\n' "$_cn_k" "${_cn_l#*=}"
      done ;;
    prop)
      getprop 2>/dev/null | while IFS= read -r _cn_l; do
        case "$_cn_l" in '[persist.'*']: ['*) ;; *) continue ;; esac
        _cn_k=${_cn_l#\[}
        _cn_k=${_cn_k%%]*}
        case "$_cn_k" in *[!A-Za-z0-9_.-]*) continue ;; esac
        _cn_v=${_cn_l#*]: \[}
        printf 'N=%s|%.40s\n' "$_cn_k" "${_cn_v%]}"
      done ;;
    *)
      echo "error=bad-kind"
      echo "rc=1"
      return 1 ;;
  esac
  echo "rc=0"
}

# --custom-del <id> - stop managing a custom key. Like "not managed" for the
# built-in keys, the setting is left as it is now.
cmd_custom_del() {
  load_config
  case "$1" in
    c[1-9] | c[1-9][0-9] | c[1-9][0-9][0-9]) ;;
    *)
      echo "error=not-found"
      echo "rc=1"
      return 1 ;;
  esac
  case " $CUSTOM_KEYS " in
    *" $1 "*) ;;
    *)
      echo "error=not-found"
      echo "rc=1"
      return 1 ;;
  esac
  key_info "$1"
  _ccd_kind=$KIND
  _ccd_t=$TARGET
  # Its managed mark and original go with it; without the apply lock they
  # cannot, so the key is kept.
  if ! lock_acquire "$APPLY_LOCK" 5; then
    echo "error=busy"
    echo "rc=1"
    unset _ccd_kind _ccd_t
    return 1
  fi
  if ! write_custom "$1" ""; then
    lock_release "$APPLY_LOCK"
    echo "rc=1"
    unset _ccd_kind _ccd_t
    return 1
  fi
  set_touched "$1" 0
  drop_original "$1"
  lock_release "$APPLY_LOCK"
  load_config
  log_info "Custom: removed $_ccd_kind/$_ccd_t - left as it is"
  daemon_is_running && kill -USR1 "$(daemon_pid)" 2>/dev/null
  echo "rc=0"
  unset _ccd_kind _ccd_t
  return 0
}

cmd_config() {
  _cc_ok=0
  # Custom keys are changed with --custom-add, not here.
  case " $BASE_KEYS " in
    *" $1 "*)
      valid_value "$1" "$2" && _cc_ok=1 ;;
    *)
      case "$1:$2" in
        profile:fast | profile:balanced | profile:battery) _cc_ok=1 ;;
        log_level:0 | log_level:1 | log_level:2) _cc_ok=1 ;;
        engine:auto | engine:poll) _cc_ok=1 ;;
      esac ;;
  esac
  if [ "$_cc_ok" -ne 1 ]; then
    echo "rc=1"
    return 1
  fi
  if [ "$1" = adb_enabled ] && [ "$2" = usb ]; then
    usb_cable
    if [ "$CABLE" = none ]; then
      log_warn "adb_enabled=usb: this device does not show the USB cable state - not set"
      echo "error=no-usb-detect"
      echo "rc=1"
      return 1
    fi
  fi
  if [ "$1" = mock_location_app ] && [ "$2" != skip ] &&
    [ "$(pkg_state "$2")" = missing ]; then
    log_warn "mock_location_app: $2 is not installed - not set"
    echo "error=not-installed"
    echo "rc=1"
    return 1
  fi
  # a dry run (--import --dry-run) ends after the checks
  [ "$3" = 1 ] && echo "rc=0" && return 0

  write_cfg "$1" "$2" || {
    echo "rc=1"
    return 1
  }
  load_config
  # A log level change is always written, also when the new level is 0, so
  # the WebUI log shows it at once.
  if [ "$1" = log_level ]; then _log INFO "Config: $1=$2"; else log_info "Config: $1=$2"; fi
  daemon_is_running && kill -USR1 "$(daemon_pid)" 2>/dev/null

  # Applied right here so the UI sees the result immediately. The daemon
  # also notices the config change and re-checks; by then it matches.
  APPLIED=0
  case " $KEYS " in
    *" $1 "*) check_keys "$1" ;;
  esac
  # check_keys hands a key set to skip back at once (needs the apply lock);
  # if the lock was busy, do it here so the next takeover is captured fresh.
  if [ "$2" = skip ] && is_touched "$1" && lock_acquire "$APPLY_LOCK" 5; then
    if is_touched "$1"; then
      set_touched "$1" 0
      log_info "$1: no longer managed - left as it is"
    fi
    lock_release "$APPLY_LOCK"
  fi

  echo "applied=$APPLIED"
  echo "rc=0"
  unset _cc_ok
  return 0
}

cmd_daemon_start() {
  if daemon_is_running; then
    echo "daemon=already-running"
    echo "rc=0"
    return 0
  fi
  # shellcheck disable=SC2086
  spawn_detached $DAEMON_SH "$MODDIR/service.sh" --daemon
  _i=0
  while [ "$_i" -lt 10 ]; do
    sleep 1
    if daemon_is_running; then
      echo "daemon=started"
      echo "rc=0"
      unset _i
      return 0
    fi
    _i=$((_i + 1))
  done
  log_error "Daemon failed to start"
  echo "daemon=failed"
  echo "rc=1"
  unset _i
  return 1
}

cmd_daemon_stop() {
  _p=$(daemon_pid)
  if kill_verified "$_p" "$DAEMON_NEEDLE" 3; then
    log_info "Daemon stopped (was pid $_p)"
  fi
  # A daemon killed with -9 cannot stop its watcher itself.
  kill_verified "$(read_pidfile "$WATCHER_PID_FILE")" "inotifyd" 1
  rm -f "$PID_FILE" "$WATCHER_PID_FILE" "$FIFO" 2>/dev/null
  write_state "DAEMON=stopped" "DAEMON_PID=0" "WATCHER_PID=0"
  echo "daemon=stopped"
  echo "rc=0"
  unset _p
  return 0
}

# --wifi-on / --wifi-off - turns wireless debugging on or off once, like its
# switch in Developer Options. On a network Android does not trust yet, the
# phone asks first ("Always allow on this network" makes it trusted). Not
# while the config keeps it off. The setting is not taken over by this.
cmd_wifi() {
  load_config
  if [ "$1" = 1 ] && [ "$CFG_adb_wifi_enabled" = 0 ]; then
    echo "error=kept-off"
    echo "rc=1"
    return 1
  fi
  if [ "$1" = 1 ]; then
    wifi_net
    case "$WIFI_NET" in
      trusted | untrusted) ;;
      *)
        echo "error=no-wifi"
        echo "rc=1"
        return 1 ;;
    esac
    echo "net=$WIFI_NET"
  fi
  if ! settings put global adb_wifi_enabled "$1" >/dev/null 2>&1; then
    log_error "Wireless debugging could not be turned $([ "$1" = 1 ] && echo on || echo off)"
    echo "rc=1"
    return 1
  fi
  if [ "$1" = 1 ]; then
    log_info "Wireless debugging turned on from the WebUI ($WIFI_NET network)"
  else
    log_info "Wireless debugging turned off from the WebUI"
  fi
  echo "rc=0"
  return 0
}

# --wifi-pair - opens Android's Wireless debugging screen ("Pair device with
# pairing code") while Developer Options are hidden: shows them for the
# pairing window. --wifi-pair-done (the WebUI, back in front) hides them.
cmd_wifi_pair() {
  load_config
  read_live development_settings_enabled || LIVE=""
  _wp_prev=$LIVE
  # A window already open keeps the value from before the first one; so
  # does one that ran out unclosed while Developer Options are still shown
  # (changed by hand since then, the value of now counts).
  if pair_active || [ "$LIVE" = 1 ]; then
    [ -n "$PAIR_PREV" ] && _wp_prev=$PAIR_PREV
  fi
  now_up
  [ -d "$RUN_DIR" ] || mkdir -p "$RUN_DIR" 2>/dev/null
  if ! printf '%s %s\n' "$((NOW + PAIR_WINDOW))" "$_wp_prev" >"$PAIR_FILE" 2>/dev/null; then
    echo "error=write"
    echo "rc=1"
    return 1
  fi
  [ "$LIVE" = 1 ] || settings put global development_settings_enabled 1 >/dev/null 2>&1
  _wp_out=$(am start -n com.android.settings/.SubSettings \
    --es :settings:show_fragment com.android.settings.development.WirelessDebuggingFragment 2>&1)
  case "$_wp_out" in
    *Error* | *rror:* | *Exception*)
      pair_close || true
      log_warn "Pairing: the Wireless debugging screen could not be opened"
      echo "error=no-screen"
      echo "rc=1"
      unset _wp_prev _wp_out
      return 1 ;;
  esac
  log_info "Pairing: Developer Options shown for up to $((PAIR_WINDOW / 60)) min, Wireless debugging screen opened"
  echo "rc=0"
  unset _wp_prev _wp_out
  return 0
}

# pair_close - closes the pairing window and hides Developer Options again.
# When that check cannot run (apply busy), the window stays, so a later
# --wifi-pair-done or the window's end hides them.
pair_close() {
  _pcl_w=$(cat "$PAIR_FILE" 2>/dev/null)
  pair_end
  if check_keys development_settings_enabled; then
    unset _pcl_w
    return 0
  fi
  printf '%s\n' "$_pcl_w" >"$PAIR_FILE" 2>/dev/null
  unset _pcl_w
  return 1
}

cmd_wifi_pair_done() {
  load_config
  if [ -f "$PAIR_FILE" ] && ! pair_close; then
    echo "error=busy"
    echo "rc=1"
    return 1
  fi
  echo "rc=0"
  return 0
}

cmd_status() {
  load_config
  set_profile_vars "$CFG_profile"

  # Printed straight from the helpers instead of through $(...): every
  # subshell is a fork, and this runs on every WebUI refresh.
  _drift=0
  usb_cable
  _st_cable=$CABLE
  # adb_enabled=usb: "off" = goes off when the delay after the unplug ends,
  # "unlock" = goes on after the unlock. Both count as matching.
  _st_wait=""
  if [ "$CFG_adb_enabled" = usb ]; then
    if [ "$_st_cable" = 0 ] && usb_off_wait; then
      _st_wait=off
    elif [ "$_st_cable" = 1 ] && [ -f "$USB_UNLOCK" ]; then
      _st_wait=unlock
    fi
  fi
  # Each value is read directly, not from `settings list`: a value over
  # several lines there passes for another setting's line, or for its own
  # value cut to the first line, and --status would show a match the daemon
  # never sees.
  for _st_k in $KEYS; do
    eval "_st_want=\$CFG_$_st_k"
    key_want "$_st_k"
    _st_now=$WANT
    if read_live "$_st_k"; then
      _st_live=$LIVE
      _st_ok=1
    else
      _st_live="unreadable"
      _st_ok=0
    fi
    # On one line (one_line); MATCH is unchanged: no wanted value has a space.
    one_line "$_st_live"
    _st_live=$ONE_LINE
    printf 'CFG_%s=%s\n' "$_st_k" "$_st_want"
    printf 'WANT_%s=%s\n' "$_st_k" "$_st_now"
    printf 'LIVE_%s=%s\n' "$_st_k" "$_st_live"
    orig_lookup "$_st_k"
    printf 'ORIG_%s=%s\n' "$_st_k" "$ORIG"
    printf 'ORIGHAS_%s=%s\n' "$_st_k" "$ORIG_HAS"
    printf 'KIND_%s=' "$_st_k"; key_kind "$_st_k"; echo
    printf 'TARGET_%s=' "$_st_k"; key_target "$_st_k"; echo
    printf 'LABEL_%s=' "$_st_k"; key_label "$_st_k"; echo
    printf 'TYPE_%s=' "$_st_k"; key_type "$_st_k"; echo
    if is_touched "$_st_k"; then
      printf 'TOUCHED_%s=1\n' "$_st_k"
    else
      printf 'TOUCHED_%s=0\n' "$_st_k"
    fi
    [ "$_st_k" = adb_wifi_enabled ] && _st_wlive=$_st_live
    if [ "$_st_want" = skip ]; then
      printf 'MATCH_%s=skip\n' "$_st_k"
    elif [ "$_st_ok" -eq 1 ] && { [ "$_st_live" = "$_st_now" ] || [ "$_st_now" = net ] || { [ "$_st_k" = adb_enabled ] && [ -n "$_st_wait" ]; }; }; then
      printf 'MATCH_%s=1\n' "$_st_k"
    else
      printf 'MATCH_%s=0\n' "$_st_k"
      _drift=$((_drift + 1))
    fi
  done

  _st_pid=$(daemon_pid)
  if pid_is "$_st_pid" "$DAEMON_NEEDLE"; then
    _dstate="running"
    _mode=""
    _wpid=0
    if [ -f "$STATE_FILE" ]; then
      while IFS= read -r _st_l; do
        case "$_st_l" in
          MODE=*) _mode=${_st_l#MODE=} ;;
          WATCHER_PID=*) _wpid=${_st_l#WATCHER_PID=} ;;
        esac
      done <"$STATE_FILE"
    fi
  else
    _dstate="stopped"
    _mode="none"
    _wpid=0
  fi

  printf 'KEYS=%s\n' "$KEYS"
  printf 'CUSTOM_KEYS=%s\n' "$CUSTOM_KEYS"
  printf 'CUSTOM_MAX=%s\n' "$CUSTOM_MAX"
  printf 'USB_CABLE=%s\n' "$_st_cable"
  printf 'USB_WAIT=%s\n' "$_st_wait"
  # Wireless debugging: the network, and the address while it is on.
  wifi_net
  printf 'WIFI_NET=%s\n' "$WIFI_NET"
  _st_addr=""
  if [ "$_st_wlive" = 1 ]; then
    wifi_port
    [ -n "$WIFI_IP" ] && [ -n "$WIFI_PORT" ] && _st_addr="$WIFI_IP:$WIFI_PORT"
  fi
  printf 'WIFI_ADDR=%s\n' "$_st_addr"
  if pair_active; then echo "WIFI_PAIR=1"; else echo "WIFI_PAIR=0"; fi
  printf 'VERSION='; module_version; echo
  printf 'DAEMON=%s\n' "$_dstate"
  printf 'DAEMON_PID=%s\n' "$_st_pid"
  printf 'STARTED='; read_state STARTED; echo
  printf 'MODE=%s\n' "${_mode:-none}"
  printf 'WATCHER_PID=%s\n' "${_wpid:-0}"
  printf 'ENGINE=%s\n' "$CFG_engine"
  printf 'PAUSED='; read_state_num PAUSED; echo
  if [ -n "$CMD_INOTIFYD" ]; then echo 'INOTIFYD=1'; else echo 'INOTIFYD=0'; fi
  printf 'PROFILE=%s\n' "$CFG_profile"
  printf 'CD_FAST=%s\n' "$CD_FAST"
  printf 'CD_SECURE=%s\n' "$CD_SECURE"
  printf 'FULL=%s\n' "$FULL"
  printf 'POLL=%s\n' "$POLL"
  # Kept for the v5 WebUI until it is updated.
  if [ "$_mode" = poll ]; then
    printf 'POLL_BASE=%s\nPOLL_MAX=%s\n' "$POLL" "$FULL"
  else
    printf 'POLL_BASE=%s\nPOLL_MAX=%s\n' "$CD_SECURE" "$FULL"
  fi
  printf 'MTIME_GATE=1\n'
  printf 'APPLIES='; read_state_num APPLIES; echo
  printf 'LAST_APPLY='; read_state LAST_APPLY; echo
  printf 'DRIFT=%s\n' "$_drift"
  if [ -f "$ORIGINAL_FILE" ]; then echo 'HAS_ORIGINAL=1'; else echo 'HAS_ORIGINAL=0'; fi
  printf 'LOG_LEVEL=%s\n' "$CFG_log_level"
  printf 'LOG_SIZE='; file_size "$LOG_FILE"; echo
  printf 'BUSYBOX=%s\n' "${BUSYBOX:-none}"
  printf 'NOW='; date +%s
  printf 'rc=0\n'
  unset _st_wlive _st_addr _st_k _st_want _st_now _st_cable _st_live _st_ok _st_pid _st_l _drift _dstate _mode _wpid
}

# cmd_mock_apps - the WebUI picker. Answers at once from the cache; when the
# installed apps have changed, a scan is started in the background and
# SCAN=running tells the WebUI to ask again shortly. The configured package
# is reported separately (CONFIG=), never as an APP= line.
cmd_mock_apps() {
  load_config
  if mock_holders; then
    printf 'HOLDER=%s\n' "$MOCK"
  else
    printf 'HOLDER=unreadable\n'
    MOCK=""
  fi
  printf 'CONFIG=%s\n' "$CFG_mock_location_app"

  if mock_cache_fresh; then
    printf 'SCAN=fresh\n'
  else
    mock_scan_running ||
      spawn_detached $DAEMON_SH "$MODDIR/service.sh" --mock-scan
    printf 'SCAN=running\n'
  fi
  {
    mock_cached_apps
    _ma_ifs=$IFS
    IFS=,
    for _ma_p in $MOCK; do
      [ "$_ma_p" = none ] || printf '%s\n' "$_ma_p"
    done
    IFS=$_ma_ifs
  } | sort -u | while IFS= read -r _ma_p; do
    valid_pkg "$_ma_p" && printf 'APP=%s\n' "$_ma_p"
  done
  printf 'rc=0\n'
  unset _ma_p _ma_ifs
}

cmd_log() {
  _l="${1:-300}"
  case "$_l" in
    '' | *[!0-9]*) _l=300 ;;
  esac
  tail -n "$_l" "$LOG_FILE" 2>/dev/null
  unset _l
}

cmd_clear_log() {
  : >"$LOG_FILE" 2>/dev/null
  log_info "Log cleared from the UI"
  echo "rc=0"
}

cmd_b64cmd() {
  if [ -n "$CMD_BASE64" ]; then
    printf '%s\n' "$CMD_BASE64"
  else
    printf 'base64\n'
  fi
}

# ── Boot flow ─────────────────────────────────────────────────────────────────
boot_flow() {
  # The daemon runs in this process: a PID file left by an unclean reboot
  # can name the pid this boot script got.
  if daemon_is_running && [ "$(daemon_pid)" != "$$" ]; then
    log_warn "service.sh started while the daemon is running (pid $(daemon_pid)) - ignored"
    return 0
  fi
  # Anything in run/ is from the previous boot.
  rm -f "$PID_FILE" "$WATCHER_PID_FILE" "$FIFO" "$USB_LATCH" "$USB_OFF" "$USB_UNLOCK" "$STATE_FILE".tmp.* 2>/dev/null
  rm -rf "$LOCK_DIR" 2>/dev/null
  mkdir -p "$LOCK_DIR" 2>/dev/null
  cleanup_legacy_runtime
  # A pairing window from before the reboot ends with the first check
  # (uptime starts again at 0, so its end time is cleared).
  if [ -f "$PAIR_FILE" ]; then
    read -r _bf_u _bf_p <"$PAIR_FILE" 2>/dev/null
    printf '0 %s\n' "$_bf_p" >"$PAIR_FILE" 2>/dev/null
    unset _bf_u _bf_p
  fi

  wait_for_prop sys.boot_completed 1 180
  migrate_legacy_config
  ensure_config
  load_config
  ensure_touched
  log_rotate

  if ! command -v settings >/dev/null 2>&1; then
    log_error "The 'settings' command is unavailable - nothing can be enforced"
  elif ! wait_for_settings 90; then
    log_warn "Settings service still not answering after boot - continuing"
  fi

  log_sep "Boot $(module_version) (profile $CFG_profile, engine $CFG_engine)"
  capture_originals
  daemon_main
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "$1" in
  --status) cmd_status ;;
  --log) cmd_log "$2" ;;
  --clear-log) cmd_clear_log ;;
  --b64cmd) cmd_b64cmd ;;
  --mock-apps) cmd_mock_apps ;;
  --mock-scan)
    # Out of the manager app's cgroup, so a frozen app cannot stall it.
    daemon_detach
    mock_scan
    ;;
  --apply) cmd_apply ;;
  --wifi-on) cmd_wifi 1 ;;
  --wifi-off) cmd_wifi 0 ;;
  --wifi-pair) cmd_wifi_pair ;;
  --wifi-pair-done) cmd_wifi_pair_done ;;
  --restore) cmd_restore ;;
  --snapshot) cmd_snapshot ;;
  --export) cmd_export ;;
  --backups) cmd_backups ;;
  --import) cmd_import "$2" "$3" ;;
  --custom-add) cmd_custom_add "$2" "$3" "$4" ;;
  --custom-del) cmd_custom_del "$2" ;;
  --custom-peek) cmd_custom_peek "$2" "$3" ;;
  --custom-names) cmd_custom_names "$2" ;;
  --config) cmd_config "$2" "$3" ;;
  --daemon) daemon_main ;;
  --daemon-start) cmd_daemon_start ;;
  --daemon-stop) cmd_daemon_stop ;;
  '') boot_flow ;;
  *)
    echo "unknown command: $1"
    echo "rc=1"
    exit 1
    ;;
esac
