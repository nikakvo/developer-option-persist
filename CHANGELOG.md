# Changelog

All notable changes to Developer Options Persist are documented here.

## Unreleased

**Module**
- Import first lists what a backup would change (the value now and the new one) and applies nothing before you confirm that list, also for a backup another app placed or edited in `/sdcard/dop`. `service.sh --import <file> --dry-run` gives the list and writes nothing.
- Import applies only what its list showed: a backup changed while the list is open is not imported. The dry run answers `sum=<sha256>` of the lines it read, and `service.sh --import <file> <sum>` refuses with `error=changed` when they differ.
- The import list is right for a custom list near its limit of 32, for a file that names one custom setting more than once, and for a custom value `-` or `skip`.
- A setting value over several lines is shown on one line in the status and written to the log as one entry, so its lines can no longer pass for other status fields or log entries.
- The status reads each setting directly instead of from the list of all settings, so a value over several lines can no longer show a missing setting as present, or a value as matching while the daemon cannot read it.
- Two exports within the same second, or started at the same moment, are both saved under their own name (`dop-config-<date>-2.txt`). Before, the second replaced the first or failed.
- Export no longer reports a short export file as saved, and names the folder it could not create.
- Wireless debugging: a Wi-Fi network whose name holds the address of an allowed network, or a short part of one, is no longer taken for an allowed network. Android's network details are read the same in any field order, and a name that holds an address does not change the address shown.
- `--wifi-pair-done` answers busy and keeps the pairing window while another apply is running, instead of answering done with Developer Options still shown. Pair without the Wireless debugging screen keeps the window in the same case.
- A second Pair after a pairing window that ran out unclosed puts back the Developer Options state from before the first Pair, or the one set by hand since.
- A pairing window that ran out is closed also when no setting is managed, and only by the check that hides Developer Options again, so they are not left shown.
- The timed-check engine no longer reloads the config on every check while a pairing window is open.
- After an unclean reboot whose daemon PID file names the boot script's own process, the boot still starts the daemon.
- A short write of `module.prop` or of the mock location app scan (full storage) no longer replaces the old file.
- Mock location app picker: an app whose package details did not answer during a scan is scanned again on the next look instead of being left out until it is updated.
- A new custom setting no longer takes over the snapshot of a removed one with the same id when that snapshot cannot be cleared; the add fails instead.
- The service log is kept near its 128 KB limit also while nothing needs correcting: the periodic full check trims it.

**WebUI**
- The import list names each setting like its card and says on, off, hidden, visible or not managed instead of 1, 0 or skip.
- The log view takes a line's level (colour and filter) from the tag the line starts with, not from the same text inside a value.
- Help: the file layout lists the export lock and the "no answer yet" mark of the mock app scan.

---

## v13

**Module**
- USB debugging "only while a computer is connected" goes off only after the cable has been out for 10 seconds, and plugging back in within that time cancels it. Switching it off right after an unplug could make the USB connection hang until a reboot, with File transfer missing on the computer.
- Plugged into a computer while the phone is locked, USB debugging comes on after you unlock. Before, File transfer could show the phone without its storage.
- The log says when a check keeps waiting because another apply holds the lock.

**WebUI**
- The USB Debugging card shows when USB debugging goes off in a few seconds or waits for the unlock.
- Help: the 10-second delay, the locked phone, and that this mode also ends adb over the network when wireless debugging is off.

---

## v12

**Module**
- Wireless debugging: turn it on or off and see the address to connect to without showing Developer Options. Optionally the module turns it on at boot and every time the phone joins a Wi-Fi network you allowed it on; it never turns it on on a network you have not allowed, and an off on the same network is left alone. Not managed by default.
- USB debugging "only while a computer is connected" no longer drops and reconnects the USB connection every two seconds on laptop USB-C ports with a power contract. Once a computer is seen, USB debugging stays on until the cable is pulled out.
- A custom setting removed in the WebUI is no longer taken over again by the daemon with its old value.
- Apply Now, Restore Original and adding or removing a custom setting answer busy while another apply is running, instead of a false "Applied" or a dropped lock. Two processes that find the same abandoned lock can no longer both take it.
- The config, custom list, snapshot and managed list are replaced only when written in full; a setting whose original value cannot be saved is not changed, and a value over several lines is never saved as an original.
- A hand-edited config whose last line has no line break keeps that line when a missing setting is added at boot. A config line with a list of key names is not taken as one key.
- Restore Original and uninstall put back custom values that are not numbers.
- A custom value containing "Exception" is refused (it reads like Android's error text and could never be read back).
- A mock location app with "rror" in its package name (for example a "mirror" app) is read correctly and put back on uninstall.
- Importing a config with custom settings also works when the module runs under the system shell.

**WebUI**
- Wireless Debugging card on the Settings tab: Turn on / Turn off, the network state, the adb connect address with a COPY button while it is on, and Pair, which opens Android's pairing screen for a new computer and hides Developer Options again when you come back.
- Messages say busy, failed or could not save where that is what happened, instead of a green success.
- Help: wireless debugging, the USB-C laptop case, and a file layout that lists the uninstall log and which runtime files a reboot clears.

---

## v11

**WebUI**
- Help: the contents and the links to other sections no longer add steps to the phone's Back. One Back leaves the help page, however many sections you opened.

---

## v10

**WebUI**
- Always opens on the Settings tab instead of the tab you used last.
- The GitHub link on the Help page opens in your browser instead of inside the WebUI, where a website could reach the root manager.
- Help: every command sits in its own box with a COPY button, the profile table reads well on a phone, and the back-to-top arrow shows once you scroll down.

---

## v9

**Module**
- USB debugging can be kept on only while a computer is connected: unplugged or on a wall charger, it is off, so banking and game apps that check for it do not see it.
- New tweaks, all not managed until you turn them on: animation scales, Stay Awake, Verify Apps over USB and the Phantom Process Killer.
- Custom settings: keep any global, secure or system setting or persist property at your value (up to 32).
- Export and import of the config (folder /sdcard/dop).
- Restore Original and uninstall only put back settings the module changed, with the value from right before it changed them. Settings you set to not managed are left alone.
- Developer Options are made visible on uninstall only if the module hid them.
- Uninstall waits longer for a slow first boot and keeps the saved values if the settings service never answers.
- An uninstalled mock location app is noticed right away.
- Less work for settings that are not managed.

**WebUI**
- Tabs: Settings, Tweaks, Custom, Runtime and Log.
- Opens and refreshes much faster; the status updates on its own every 10 seconds.
- "Original" column and a New Snapshot button on the Runtime tab.
- New "not managed" link under every managed setting, and a short explanation under every card.
- The log shows the newest lines first and fills the screen.
- Help shows the commands in su -c form, reads better on a phone and has a back-to-top arrow.

---

## v8.1

**WebUI**
- Opens fast again on a quick reopen: no more waiting about 3 seconds and then a slow mode that froze the page on every refresh. Status shows in about a second.
- The log updates on its own every few seconds while the WebUI is open, and keeps your place when you scroll up to read older lines.
- Changing the log level shows in the log right away; choosing verbose also turns on the DBG filter.

---

## v8

**Module**
- New card banner in the root manager (SukiSU-Ultra and other managers that support module banners).

No functional changes - hiding Developer Options, the per-setting toggles, mock location management and the WebUI work exactly as in v7. Updating is optional.

---

## v7

### Added - mock location app

The mock location app ("Select mock location app" in Developer Options) can
now be chosen from the WebUI and is kept in place like the other settings.

- It is an AppOp, not a setting: the module does what Settings does - the
  chosen app gets `allow`, every other holder `deny`. Mocking works with
  Developer Options hidden.
- New config key `mock_location_app` (a package name or `skip`); **not managed
  by default**, so updating changes nothing until an app is picked.
- The picker lists every installed app that requests
  `ACCESS_MOCK_LOCATION`, whether or not it was ever selected, so a newly
  installed app shows up on its own. HyperOS 3 lists requested permissions
  only in single-package dumps (~60 ms each), so the scan is incremental and
  runs in the background: one `pm list packages -3 --show-versioncode` call,
  then only new or updated apps are dumped. The WebUI gets the cached list at
  once and fills in the rest when the scan is done.
- Detection: AppOps are saved to `/data/system/appops_accesses.xml` about ten
  seconds after a change, and `packages.xml` moves on every install, update or
  removal. The event engine watches both (the directory is otherwise quiet);
  the poll engine checks them too.
- Uninstalling the chosen app releases the choice: Android drops the app's
  permission, and the module switches the setting back to `skip` and logs it.
  This only happens when the package manager answers and confirms the package
  is gone, never during boot or shutdown.
- A package that is not installed cannot be set (`--config` refuses it) and
  never takes the permission away from the current app.
- Restore and uninstall put the previous mock location app back (or none).
  For values a newer version starts managing, the original is captured right
  before the module first changes them.

### Fixed

- **Errors in the log during a reboot.** Only a reboot through the framework
  (`sys.shutdown.requested`) was recognised. A root manager reboots with the
  `reboot` command, which only sets `sys.powerctl`; the stopping property
  service then made the Xiaomi properties read as unset, the correction failed
  and was logged as an ERROR. Shutdown is now also recognised by
  `sys.powerctl` and by `sys.boot_completed` no longer reading `1`; while it
  lasts nothing is corrected and nothing is logged.
- A value that cannot be read back right after a write is reported as "not
  answering" (one warning), not as a failed write.

### Changed

- README and help page state what the module was tested on (Poco F6 Pro,
  Xiaomi.eu ROM, HyperOS 3 / Android 16, SukiSU-Ultra) and what may differ
  on other devices and ROMs.
- Stopping the daemon polls in 0.2 s steps: about 0.2 s instead of just over
  a second.
- The WebUI shows the status first and fills the picker afterwards, and only
  rebuilds it when its contents change.
- Package names are shortened in the runtime table (full name on tap).

---

## v6

### Changed - event-driven enforcement

The daemon no longer polls. Android saves settings by writing
`settings_*.xml.new` and renaming it into place, and init does the same with
`/data/property/persistent_properties`. One busybox `inotifyd` watches those
directories plus the module's data directory, and the daemon reads its events
from a FIFO with the shell's built-in `read`. An idle daemon starts no
processes at all.

- Each event is checked only against the keys stored in the file that changed.
- `settings_secure.xml` is rewritten by HyperOS every few seconds, so its checks
  are rate-limited per profile (fast 2 s, balanced 10 s, battery 30 s). Global
  settings and properties are checked within 1–2 s. A cooldown delays a check,
  it never drops one.
- A full verification still runs on a timer (5 / 15 / 30 min).
- The watcher is restarted if it dies; if it keeps dying, the daemon switches
  to the poll engine by itself.
- New `engine` setting: `auto` (events) or `poll` (timed checks that `stat` the
  same files and check only what changed). Used automatically when `inotifyd`
  is not available.
- Profile and engine changes take effect immediately: `--config` signals the
  daemon instead of waiting for its next pass.

### Fixed

- **Status missing after an update.** The last status was cached in the state
  file, which survives updates, so a fresh `module.prop` never got
  "Working" back. The status is now compared with `module.prop` itself.
- **Stale PID file.** A PID was trusted if its command line contained
  `service.sh` - true for every module. Early-boot PIDs repeat from boot to
  boot, so a stale file could point at another module's daemon: this one then
  refused to start, and Daemon Stop, update and uninstall could kill the wrong
  process. PIDs are now matched against this module's own path, zombies do not
  count, and runtime files are cleared on boot.
- **Error text taken as a value.** When the settings service fails, `cmd`
  prints its error on stdout. It is now recognised as "unreadable" instead of
  being compared with, and logged as, the setting's value.
- **Slow and unclean stop.** A TERM arriving during `sleep` was held until the
  sleep ended (up to 5 minutes), so every stop ended in `kill -9` and left an
  orphaned `sleep`. Stopping is now immediate and takes the watcher with it.
- **Restore Original was undone at once.** The running daemon reapplied the
  config on its next pass. Restore now pauses enforcement until Apply Now,
  Restart Daemon or the next reboot, and the WebUI shows "paused".
- **Uninstall could leave settings unrestored.** The settings part was only
  retried after boot if Developer Options were still hidden. It is now always
  repeated once the settings service answers. Settings that did not exist
  before installation are deleted again and unset properties are cleared,
  instead of being left at the module's values.
- **Updating stopped enforcement until the reboot.** The installer killed the
  running daemon; it is now left alone and replaced by the reboot.
- **Hand-edited config.** CRLF line endings, surrounding spaces and trailing
  `# comments` are handled. Invalid values are ignored with one warning and the
  key falls back to `skip`. Writes from the WebUI keep the file's order and
  comments.
- **Log noise.** A failure is logged once per streak instead of on every pass,
  and the settings service disappearing during a reboot is not logged at all.
- **Stale lock.** A lock whose holder died before recording its PID blocked
  config writes forever; it is now taken over.

### WebUI

- Header shows the version from `module.prop` and the engine actually running.
- Status line shows the watcher's PID and a **paused** state.
- The badge on each card shows the live value (VISIBLE / HIDDEN, ON / OFF /
  UNSET) and turns amber when it does not match the switch.
- "reaction" chip and profile hint describe the current profile; new Engine
  card; `n/a` in the runtime table when the settings service does not answer.
- Hints no longer break in the middle of a word.
- Help page rewritten for the event engine, profiles, restore and uninstall.

### Other

- All versions come from `module.prop`; the installer and WebUI no longer carry
  their own.
- Default configuration defined in one place; the installer uses `common.sh`.
- `update-binary` reduced to the standard installer.
- Runtime files moved to `/data/adb/dev-options-persist/run/`; old ones are
  cleaned up on boot.
- LICENSE file added.

---

## v5

### Added - built-in help page

`webroot/help.html`, reachable from a **HELP** button in the top right of the
interface. The other modules in this family ship documentation; this one had
five toggles with names like `persist.security.adbinput` and nowhere explaining
what they mean.

It covers what the module does, all five managed settings (including which are
Xiaomi-specific and why the Developer Options toggle is inverted), how the mtime
gate and backoff keep the daemon cheap, the poll profiles, the config file
format and the `skip` value, the full `service.sh` command reference, what
happens on restore and uninstall, troubleshooting, and the file layout.

The back button uses `history.back()` with a fallback to `index.html`, so it
works whether the manager navigated there from the main page or opened the file
directly.

---

## v4.1

### Fixed - the daemon could die after a change from the WebUI

`--config profile` restarted the daemon so it would pick up the new intervals.
That restart was spawned from the manager app's root shell, so the new daemon
inherited the app's cgroup: when Android froze or killed the manager, it took
the daemon with it. A healthy boot-started daemon was being replaced by a
fragile one.

- A profile change no longer restarts anything. The config file is part of the
  daemon's mtime fingerprint, so it reloads the new intervals on its own next
  pass.
- Any daemon that *is* started from the WebUI now calls `daemon_detach()` first:
  it moves itself into the root cgroup (`cpuctl`, `cpuset`, `stune`, `blkio`,
  `memcg`, unified `cgroup.procs`) and sets `oom_score_adj` to -1000, so it
  behaves like a boot-started service instead of an app child.
- **Apply Now** restarts the daemon if it is not running, and says so.
- The status line tells you what to press when the daemon is stopped.

The "daemon stopped" indicator itself was correct - that is v4's honest PID
check working. v3 would have shown green because a config file existed.

---

## v4

### Fixed - battery

The v3 daemon ran a fixed 3-second loop. Each pass re-read all five config keys
with `grep | cut | tr` (15 processes), queried three settings and two
properties, then called `update_module_status`, which read every value a
**second** time and rewrote `module.prop` with `sed -i`.

Measured in a sandbox with counting wrappers on `PATH`, steady state, nothing
changing:

| | v3 | v4 (balanced, after backoff) |
|---|---|---|
| Process spawns | **430 in 35 s** (~737/min) | **4 per cycle**, 1 cycle/min |
| Per day | ~1,060,000 | ~5,800 |
| `module.prop` writes | ~1 every 3 s (~28,800/day) | only when the status string changes |

That is roughly **180× fewer process spawns**, and the CPU is no longer woken
every three seconds around the clock.

How:

- Config is parsed once into shell variables with a single `while read` loop and
  reloaded only when its mtime changes - no `grep`/`cut`/`tr` per key.
- The expensive checks are gated behind **one** `stat` of
  `settings_global.xml`, `settings_secure.xml` and the config file. If none of
  them changed, no `settings` query happens at all.
- Managed properties are still checked every pass, because `getprop` is cheap
  and properties are not covered by the settings databases.
- The interval **backs off** while the device is quiet (balanced: 15 s → 60 s)
  and snaps back the moment something changes.
- A full verification still runs at least every 5 minutes as a safety net, in
  case a ROM writes settings somewhere the mtime gate cannot see.
- `update_module_status` no longer re-reads everything; the status is derived
  from the values the apply pass already has.
- `module.prop` is rewritten only when the status string actually changes, and
  with a read loop instead of `sed -i`, so nothing in the text can be
  interpreted as a replacement pattern.
- A **poll profile** (fast / balanced / battery) is exposed in the WebUI.

### Fixed - data loss

- **Configuration is no longer stored inside the module directory.** Magisk and
  KernelSU replace `/data/adb/modules/<id>` wholesale on update, so every module
  update silently reset the user's toggles to defaults. It now lives in
  `/data/adb/dev-options-persist/config`, and the old file is migrated on
  install and on boot.

### Fixed - uninstall

- **`uninstall.sh` did nothing** and claimed "all values will be reset on next
  reboot". That was false: `settings put` writes to the settings database and
  `persist.*` properties live in `/data/property`, so both survive removal.
  Uninstalling used to leave Developer Options hidden **permanently**, with the
  module that hid them gone.
  The installer now snapshots every managed value before touching anything, and
  uninstall restores that snapshot. Developer Options are always restored as
  *visible*, since that is the one state a user cannot undo on their own. The
  restore also runs again after `sys.boot_completed`, because `uninstall.sh` can
  execute long before `system_server` exists.
- A **Restore Original** action was added to the WebUI for the same purpose.

### Fixed - WebUI

- **Most managers would have shown a dead interface.** The UI only used the
  legacy one-argument `ksu.exec(cmd)`; where a manager exposes only the callback
  form `ksu.exec(cmd, options, callbackName)`, every call failed silently. Both
  shapes are probed at startup, and a visible error box replaces the silent
  failure.
- **The daemon indicator was a lie.** It ran `test -f config && echo ok` and went
  green because a file existed. It now reads the daemon PID from `/proc`.
- **Cards could hang in the loading state forever.** `handleToggle` only cleared
  the spinner from inside `refreshAll`'s success path, and `refreshAll` swallows
  its own errors. Cleared in a `finally` block now.
- **No more immersive mode.** `ksu.fullScreen(true)` hid the status bar and the
  navigation buttons until the user swiped, which is unusable with 3-button
  navigation. The layout is edge-to-edge with `viewport-fit=cover` and
  `safe-area-inset` padding, so the system bars stay visible.
- **Config writes are atomic.** They were three separate `ksu.exec` calls sharing
  one `config.tmp` filename, so two quick toggles could interleave and lose a
  key. Writes go through `service.sh --config`, which validates the value and
  holds a lock.
- The external Google Fonts `<link>` was removed - it fails on a device with no
  network and the font stack falls back anyway.
- Duplicate `focus` + `visibilitychange` handlers collapsed into one.
- Added: a **runtime table** (config vs live vs state per key), a filterable
  service log with size and clear, poll profile and log level selectors, and
  Apply Now / Restart Daemon / Restore Original actions.

### Added

- **Logging** with timestamps and rotation at 128 KB. v3 had none at all, so a
  misbehaving module gave you nothing to look at.
- **Single-instance guard** with a PID file; the daemon can be stopped and
  started from the UI.
- **`skip` value** for any key, meaning "leave this setting alone" - useful for
  `extended_power_menu`, which is Xiaomi-specific and meaningless elsewhere.
- **`META-INF/com/google/android/update-binary`**, so the zip is flashable on
  Magisk. Without it only KernelSU and APatch could install the module.
- **Command interface** shared with the UI: `--status`, `--apply`, `--restore`,
  `--config KEY VALUE`, `--daemon-start`, `--daemon-stop`, `--log`,
  `--clear-log`.
- **Tool resolution with busybox fallback** for `stat`, `setsid`, `nohup`,
  `pgrep` and `base64`. Without `stat` the daemon falls back to a slow full poll
  rather than hammering the settings provider.
- Duplicated per-key logic replaced with one key table (`key_kind`,
  `key_target`, `key_label`, `get_live`, `set_live`).

### Notes

- `shellcheck -s sh -S warning` and `dash -n` are clean on every script; both run
  in CI on each push.

---

v3

- Add: USB Debugging (Security settings) toggle
  persist.security.adbinput (0/1) via setprop
- Add: adbinput=1 default in config

---

## v2

Re-Build

---

## v1

### Added
- Initial release
- Poll daemon (`service.sh`) that enforces 4 developer settings every 3 seconds
- Configurable via `/data/adb/modules/dev-options-persist/config`
- Auto-generated default config on first boot if missing
- Live `module.prop` description updates showing Working / Not Working status
- WebUI (`index.html`) with real-time toggle controls via KSU WebUI
- WebUI reads live system values alongside configured values for each setting
- Support for KernelSU, KernelSU-Next, SukiSU Ultra

### Controlled settings
- `global/adb_enabled` - USB Debugging
- `global/development_settings_enabled` - Developer Options visibility
- `secure/extended_power_menu` - Extended Power Menu
- `persist.security.adbinstall` - Install via USB
