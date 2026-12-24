// tests/webui-toasts.js - the toasts webroot/index.html shows for the answers of service.sh.
//   node tests/webui-toasts.js      (tests/run.sh calls it when node is there; prints ok/FAIL lines)
// The page script runs in a vm context with a stub DOM; svc(), refreshStatus() and the log and
// backup loaders are replaced, so no root bridge or shell is involved.
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const html = fs.readFileSync(path.join(__dirname, '..', 'webroot', 'index.html'), 'utf8');
const m = /<script>([\s\S]*?)<\/script>/.exec(html);
if (!m) { console.log('FAIL index.html has no inline script'); process.exit(1); }

function element() {
  return {
    classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
    style: {}, dataset: {}, value: '', disabled: false, textContent: '', innerHTML: '',
    addEventListener() {}, focus() {}, querySelector() { return null; }, querySelectorAll() { return []; },
    getBoundingClientRect() { return { top: 0, height: 0 }; }
  };
}
const els = {};
const document = {
  hidden: false, body: element(), activeElement: null,
  getElementById(id) { return els[id] || (els[id] = element()); },
  addEventListener() {}, querySelector() { return null; }, querySelectorAll() { return []; }
};
const ctx = {
  document, console, Promise, TextDecoder, Uint8Array, Set, Math, Date, JSON, String, Error,
  parseInt, parseFloat, atob: (s) => Buffer.from(s, 'base64').toString('binary'),
  setTimeout: () => 0, clearTimeout() {}, setInterval: () => 0, scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {}, removeItem() {} },
  confirm: () => true, addEventListener() {}, innerHeight: 800, scrollY: 0
};
ctx.window = ctx;
vm.createContext(ctx);
vm.runInContext(m[1], ctx);

let toasts = [];
let answers = {};
ctx.showToast = (msg, type) => { toasts.push([msg, type || '']); };
ctx.svc = async (args) => {
  for (const k of Object.keys(answers)) if (args.indexOf(k) === 0) return answers[k];
  throw new Error('no canned answer for ' + args);
};
for (const f of ['refreshStatus', 'loadLogs', 'loadBackups', 'loadMockApps']) ctx[f] = async () => {};

let failed = 0;
async function expectToast(name, canned, run, msg, type) {
  toasts = [];
  answers = canned;
  try { await run(); } catch (e) { toasts.push(['threw: ' + e.message, '']); }
  const last = toasts[toasts.length - 1] || ['(no toast)', ''];
  if (last[0] === msg && last[1] === type) {
    console.log('ok   ' + name);
  } else {
    failed++;
    console.log('FAIL ' + name);
    console.log('     got "' + last[0] + '" (' + last[1] + '), want "' + msg + '" (' + type + ')');
  }
}

function customForm(kind, target, value) {
  ctx.document.getElementById('cKind').value = kind;
  ctx.document.getElementById('cTarget').value = target;
  ctx.document.getElementById('cValue').value = value;
  ctx.document.getElementById('cUnit').style.display = 'none';
}

(async () => {
  const apply = () => ctx.doAction('apply');
  await expectToast('Apply Now: corrections counted', { '--apply': 'applied=2\ndaemon=running\nrc=0\n' },
    apply, 'Applied · 2 correction(s)', 'ok');
  await expectToast('Apply Now: daemon restarted', { '--apply': 'applied=0\ndaemon=restarted\nrc=0\n' },
    apply, 'Applied · daemon restarted', 'ok');
  await expectToast('Apply Now: apply lock busy is not a success', { '--apply': 'applied=0\nerror=busy\nrc=1\n' },
    apply, 'Apply busy, try again', 'err');
  await expectToast('Apply Now: a daemon that did not start is not a success', { '--apply': 'applied=1\ndaemon=failed\nrc=0\n' },
    apply, 'Applied · daemon failed to start', 'err');

  const snap = () => ctx.doAction('snapshot');
  await expectToast('New Snapshot: busy', { '--snapshot': 'error=busy\nrc=1\n' }, snap, 'Snapshot failed (busy, try again)', 'err');
  await expectToast('New Snapshot: not saved', { '--snapshot': 'snapped=0\nunreadable=0\nfailed=1\nrc=1\n' },
    snap, 'Snapshot failed (could not save)', 'err');
  await expectToast('Restore Original: busy', { '--restore': 'error=busy\nrc=1\n' }, () => ctx.doAction('restore'),
    'Restore busy, try again', 'err');

  customForm('system', 'example_mode', '5');
  await expectToast('Custom add: busy', { '--custom-add': 'error=busy\nrc=1\n' }, () => ctx.addCustom(), 'Busy, try again', 'err');
  customForm('system', 'example_mode', '5');
  await expectToast('Custom add: refused value', { '--custom-add': 'error=bad-value\nrc=1\n' }, () => ctx.addCustom(),
    'Value: letters, digits and . _ , : + - only, no "Exception"', 'err');
  await expectToast('Wireless on: trusted network', { '--wifi-on': 'net=trusted\nrc=0\n' }, () => ctx.wifiOnce(1),
    'Wireless debugging on', 'ok');
  await expectToast('Wireless on: the phone asks first', { '--wifi-on': 'net=untrusted\nrc=0\n' }, () => ctx.wifiOnce(1),
    'Allow it on the phone', 'ok');
  await expectToast('Wireless on: no Wi-Fi is not a success', { '--wifi-on': 'error=no-wifi\nrc=1\n' }, () => ctx.wifiOnce(1),
    'Not connected to Wi-Fi', 'err');
  await expectToast('Wireless on: kept off by the switch', { '--wifi-on': 'error=kept-off\nrc=1\n' }, () => ctx.wifiOnce(1),
    'Kept off by the switch', 'err');
  await expectToast('Wireless off', { '--wifi-off': 'rc=0\n' }, () => ctx.wifiOnce(0), 'Wireless debugging off', 'ok');
  await expectToast('Pair: screen missing', { '--wifi-pair': 'error=no-screen\nrc=1\n' }, () => ctx.wifiPair(),
    'Could not open the pairing screen', 'err');
  await expectToast('Pair: back in the WebUI hides Developer Options',
    { '--wifi-pair': 'rc=0\n', '--wifi-pair-done': 'rc=0\n' },
    async () => { await ctx.wifiPair(); await ctx.pairDone(); }, 'Developer Options hidden again', 'ok');
  ctx.STATUS = { TARGET_c1: 'example_mode' };
  await expectToast('Custom remove: busy', { '--custom-del': 'error=busy\nrc=1\n' }, () => ctx.delCustom('c1'),
    'Busy, try again', 'err');
  await expectToast('Custom remove: done', { '--custom-del': 'rc=0\n' }, () => ctx.delCustom('c1'), 'Removed example_mode', 'ok');

  // Answers the rows above do not cover: --config refusals, a full list, Export, Restore, Restart.
  await expectToast('USB only with a computer: no cable state', { '--config': 'error=no-usb-detect\nrc=1\n' },
    () => ctx.setKey('adb_enabled', 'usb', 'On only while a computer is connected'), 'This device does not show the USB cable state', 'err');
  ctx.document.getElementById('sel-mock').value = 'com.example.absent';
  await expectToast('Mock app: not installed', { '--config': 'error=not-installed\nrc=1\n' }, () => ctx.setMock(),
    'That app is not installed', 'err');
  ctx.document.getElementById('tog-adb_enabled').checked = true;
  await expectToast('Switch: a refused write is not a success', { '--config': 'rc=1\n' }, () => ctx.handleToggle('adb_enabled'),
    'Write failed', 'err');
  customForm('system', 'example_mode', '5');
  await expectToast('Custom add: list full', { '--custom-add': 'error=full\nrc=1\n' }, () => ctx.addCustom(), 'The list is full', 'err');
  customForm('prop', 'example.mode', '5');
  await expectToast('Custom add: prop outside persist.', { '--custom-add': 'error=bad-target\nrc=1\n' }, () => ctx.addCustom(),
    'Props must start with persist.', 'err');
  customForm('system', 'adb_enabled', '1');
  await expectToast('Custom add: refused name', { '--custom-add': 'error=bad-target\nrc=1\n' }, () => ctx.addCustom(),
    'Not a valid name (or a built-in setting)', 'err');
  await expectToast('Export: saved', { '--export': 'file=dop-config-20261208-120000.txt\ndir=/sdcard/dop\nrc=0\n' }, () => ctx.doExport(),
    'Saved dop-config-20261208-120000.txt', 'ok');
  await expectToast('Export: folder not creatable', { '--export': 'error=no-dir\ndir=/sdcard/dop\nrc=1\n' }, () => ctx.doExport(),
    'Cannot create /sdcard/dop', 'err');
  const restore = () => ctx.doAction('restore');
  await expectToast('Restore Original: restored, enforcement paused', { '--restore': 'restored=2\npaused=1\nrc=0\n' }, restore,
    'Restored · enforcement paused', 'ok');
  await expectToast('Restore Original: restored without a daemon', { '--restore': 'restored=2\npaused=0\nrc=0\n' }, restore,
    'Original values restored', 'ok');
  await expectToast('Restore Original: one value refused', { '--restore': 'restored=1\nfailed=1\npaused=1\nrc=0\n' }, restore,
    '1 value(s) could not be restored, see the log', 'err');
  const restart = () => ctx.doAction('daemon');
  await expectToast('Restart Daemon: restarted', { '--daemon-stop': 'daemon=stopped\nrc=0\n', '--daemon-start': 'daemon=started\nrc=0\n' },
    restart, 'Daemon restarted', 'ok');
  await expectToast('Restart Daemon: did not start', { '--daemon-stop': 'daemon=stopped\nrc=0\n', '--daemon-start': 'daemon=failed\nrc=1\n' },
    restart, 'Daemon failed to start', 'err');

  // Import: a dry run first (--import <name> --dry-run); the confirm lists the changes it
  // answered, one line per setting, and the import itself runs only after OK.
  const expectThat = (name, cond, detail) => {
    if (cond) { console.log('ok   ' + name); return; }
    failed++;
    console.log('FAIL ' + name);
    console.log('     ' + detail);
  };
  const SUM = 'ab'.repeat(32);
  const dryAnswer = 'CHANGE=adb_enabled|0|1\nCHANGE=system/example_mode|-|5\nCHANGE=adb_enabled|1|usb\n' +
    'CHANGE=development_settings_enabled|1|0\nCHANGE=window_animation_scale|skip|0.5\nCHANGE=profile|balanced|battery\n' +
    'changed=6\nsame=0\nskipped=1\ndry=1\nsum=' + SUM + '\nrc=0\n';
  ctx.STATUS = { LABEL_adb_enabled: 'USB Debugging', TYPE_adb_enabled: 'bool',
    LABEL_development_settings_enabled: 'Developer Options', TYPE_development_settings_enabled: 'bool',
    LABEL_window_animation_scale: 'Window Animation Scale', TYPE_window_animation_scale: 'anim' };
  const importAnswers = { "--import 'b.txt' --dry-run": dryAnswer, "--import 'b.txt'": 'changed=3\nsame=0\nskipped=1\nrc=0\n' };
  let asked = null, calls = [];
  const cannedSvc = ctx.svc;
  ctx.svc = async (args) => { calls.push(args); return cannedSvc(args); };
  const realImports = () => calls.filter((c) => c.indexOf('--import ') === 0 && c.indexOf('--dry-run') < 0).length;
  ctx.confirm = (msg) => { asked = msg; return false; };
  answers = importAnswers; toasts = [];
  await ctx.doImport('b.txt');
  expectThat('Import: the confirm lists every change the dry run answered',
    typeof asked === 'string' && asked.indexOf('system/example_mode: new \u2192 5') >= 0 && asked.indexOf('more than once') >= 0 &&
      asked.indexOf('1 line(s) not valid here, skipped') >= 0,
    'confirm text: ' + JSON.stringify(asked));
  expectThat('Import: the confirm uses the card names and their words for the values',
    typeof asked === 'string' && asked.indexOf('USB Debugging: off \u2192 only while a computer is connected') >= 0 &&
      asked.indexOf('Developer Options: visible \u2192 hidden') >= 0 &&
      asked.indexOf('Window Animation Scale: not managed \u2192 0.5x') >= 0 &&
      asked.indexOf('profile: balanced \u2192 battery') >= 0 && asked.indexOf('adb_enabled:') < 0,
    'confirm text: ' + JSON.stringify(asked));
  expectThat('Import: cancelled in the confirm, only the dry run ran', calls.length === 1 &&
    calls[0] === "--import 'b.txt' --dry-run" && realImports() === 0, 'calls: ' + JSON.stringify(calls));
  // A custom value may be "-" or "skip": shown as it is; "-" as the value now is new only for
  // a setting not in the custom list.
  const savedStatus = ctx.STATUS;
  ctx.STATUS = { CUSTOM_KEYS: 'c1', KIND_c1: 'global', TARGET_c1: 'example_stored' };
  answers = { "--import 'c.txt' --dry-run": 'CHANGE=system/example_skip|-|skip\nCHANGE=system/example_dash|5|-\n' +
    'CHANGE=global/example_stored|-|3\nchanged=3\nsame=0\nskipped=0\ndry=1\nsum=' + SUM + '\nrc=0\n' };
  asked = null;
  await ctx.doImport('c.txt');
  expectThat('Import: custom values "-" and "skip" shown as they are, "-" now new only when not stored',
    typeof asked === 'string' && asked.indexOf('system/example_skip: new \u2192 skip') >= 0 &&
      asked.indexOf('system/example_dash: 5 \u2192 -') >= 0 && asked.indexOf('global/example_stored: - \u2192 3') >= 0,
    'confirm text: ' + JSON.stringify(asked));
  ctx.STATUS = savedStatus;
  ctx.confirm = (msg) => { asked = msg; return true; };
  calls = [];
  await expectToast('Import: confirmed, then imported', importAnswers, () => ctx.doImport('b.txt'),
    'Imported · 3 changed · 1 skipped (see log)', 'err');
  expectThat('Import: confirmed, dry run first, then one import with the dry run\'s sum', calls.length === 2 &&
    calls[0] === "--import 'b.txt' --dry-run" && calls[1] === "--import 'b.txt' '" + SUM + "'", 'calls: ' + JSON.stringify(calls));
  await expectToast('Import: the file changed after the list',
    { "--import 'b.txt' --dry-run": dryAnswer, "--import 'b.txt'": 'error=changed\nrc=1\n' }, () => ctx.doImport('b.txt'),
    'The file changed after the list - nothing imported', 'err');
  asked = null; calls = [];
  await expectToast('Import: a dry run without a sum is not imported',
    { "--import 'b.txt' --dry-run": dryAnswer.replace('sum=' + SUM + '\n', '') }, () => ctx.doImport('b.txt'),
    'Cannot check the file here - nothing imported', 'err');
  expectThat('Import: no sum, no confirm and no import call', asked === null && realImports() === 0, 'calls: ' + JSON.stringify(calls));
  asked = null; calls = [];
  await expectToast('Import: a dry run answer without dry=1 is not shown as a preview',
    { "--import 'b.txt'": 'changed=1\nsame=0\nskipped=0\nrc=0\n' }, () => ctx.doImport('b.txt'), 'Import failed', 'err');
  expectThat('Import: no confirm and no second call after an answer without dry=1', asked === null && calls.length === 1,
    'asked ' + JSON.stringify(asked) + ', calls ' + JSON.stringify(calls));
  calls = [];
  await expectToast('Import: nothing to change, no confirm',
    { "--import 'b.txt' --dry-run": 'changed=0\nsame=4\nskipped=0\ndry=1\nrc=0\n' }, () => ctx.doImport('b.txt'),
    'Nothing to change in b.txt', 'ok');
  expectThat('Import: nothing to change, no import call', asked === null && realImports() === 0, 'calls: ' + JSON.stringify(calls));
  await expectToast('Import: file too big in the dry run',
    { "--import 'b.txt' --dry-run": 'error=too-big\nrc=1\n' }, () => ctx.doImport('b.txt'), 'Not a config file (too big)', 'err');
  await expectToast('Import: missing file in the dry run',
    { "--import 'b.txt' --dry-run": 'error=not-found\nrc=1\n' }, () => ctx.doImport('b.txt'), 'File not found', 'err');

  // The log viewer: a line's level is the tag it starts with. Text in the
  // message such as "[ERROR]" or "[INFO]" (a value read from the system)
  // neither colours the line nor decides which filter shows it.
  ctx.rawLines = ['[INFO] 2026-01-01 00:00:00 Captured original c1=1 [ERROR] example',
    '[WARN] 2026-01-01 00:00:01 example note [INFO] example'];
  ctx.activeFilters = new Set(['INFO']);
  ctx.renderLogs();
  const logHtml = ctx.document.getElementById('logBody').innerHTML;
  expectThat('Log: the INFO filter shows the [INFO] line as INFO, and not the [WARN] line that holds "[INFO]"',
    logHtml === '<span class="log-line INFO">[INFO] 2026-01-01 00:00:00 Captured original c1=1 [ERROR] example</span>', logHtml);

  // The backup list: the date comes from the file name, also for a second
  // export in the same second ("-2").
  expectThat('Backups: date of a normal export', ctx.backupWhen('dop-config-20261213-000439.txt') === '2026-12-13 00:04:39', ctx.backupWhen('dop-config-20261213-000439.txt'));
  expectThat('Backups: date of a second export in the same second', ctx.backupWhen('dop-config-20261213-000439-2.txt') === '2026-12-13 00:04:39', ctx.backupWhen('dop-config-20261213-000439-2.txt'));
  expectThat('Backups: no date for another name', ctx.backupWhen('dop-config-x-2.txt') === '', ctx.backupWhen('dop-config-x-2.txt'));

  process.exit(failed ? 1 : 0);
})();
