// This file is injected via NODE_OPTIONS="--require /path/to/fingerprint-hook.js"
// It monkey-patches Node.js system APIs to return spoofed device identifiers.
// Reads from CAC_* env vars for hostname, MAC, machine-id, username, home, and OS info.
// Runs inside Linux Docker containers.

const os = require('os');
const fs = require('fs');
const path = require('path');
const util = require('util');

const _rawExistsSync = fs.existsSync.bind(fs);
const _rawRealpathSync = typeof fs.realpathSync.native === 'function'
  ? fs.realpathSync.native.bind(fs.realpathSync)
  : fs.realpathSync.bind(fs);
const _rawReadlinkSync = typeof fs.readlinkSync === 'function' ? fs.readlinkSync.bind(fs) : null;
const _rawStatSync = typeof fs.statSync === 'function' ? fs.statSync.bind(fs) : null;
const _rawLstatSync = typeof fs.lstatSync === 'function' ? fs.lstatSync.bind(fs) : null;
const _rawReadFileSync = fs.readFileSync.bind(fs);
const _rawWriteFileSync = fs.writeFileSync.bind(fs);
const _rawMkdirSync = fs.mkdirSync.bind(fs);
let _hasSysClassNetCache = null;
let _hasProcCache = null;
function hasSysClassNet() {
  if (_hasSysClassNetCache === null) _hasSysClassNetCache = _rawExistsSync('/sys/class/net');
  return _hasSysClassNetCache;
}
function hasProc() {
  if (_hasProcCache === null) _hasProcCache = _rawExistsSync('/proc/self');
  return _hasProcCache;
}

function copyFnSymbols(origFn, wrappedFn) {
  if (!origFn || !wrappedFn) return wrappedFn;
  for (const sym of Object.getOwnPropertySymbols(origFn)) {
    try {
      const desc = Object.getOwnPropertyDescriptor(origFn, sym);
      if (desc) Object.defineProperty(wrappedFn, sym, desc);
    } catch (_) { /* ignore non-configurable symbols */ }
  }
  return wrappedFn;
}

const fakeUsername = process.env.CAC_USERNAME;
const fakeHome = process.env.CAC_HOME;
const fakeShell = process.env.CAC_SHELL;
const fakeUid = Number.parseInt(process.env.CAC_UID || '', 10);
const fakeGid = Number.parseInt(process.env.CAC_GID || '', 10);
const fakeOsType = process.env.CAC_OS_TYPE;
const fakeOsRelease = process.env.CAC_OS_RELEASE;
const fakeOsVersion = process.env.CAC_OS_VERSION;
const fakeOsPrettyName = process.env.CAC_OS_PRETTY_NAME || fakeOsVersion;
const fakeDistroId = process.env.CAC_LINUX_DISTRO_ID;
const fakeDistroVersion = process.env.CAC_LINUX_DISTRO_VERSION;
const fakeProcVersion = process.env.CAC_PROC_VERSION;
const fakeKernelVersion = (() => {
  if (process.env.CAC_KERNEL_VERSION) return process.env.CAC_KERNEL_VERSION;
  if (fakeProcVersion) {
    const idx = fakeProcVersion.indexOf(' #');
    if (idx !== -1) return fakeProcVersion.slice(idx + 1).trim();
  }
  if (fakeOsVersion && /^#\d+/.test(fakeOsVersion.trim())) {
    return fakeOsVersion.trim();
  }
  if (fakeOsRelease || fakeOsVersion || fakeOsPrettyName) {
    return '#1 SMP PREEMPT_DYNAMIC';
  }
  return '';
})();
const fakeCgroupText = process.env.CAC_CGROUP_TEXT;
const fakeMountinfoText = process.env.CAC_MOUNTINFO_TEXT;
const fakeMountsText = process.env.CAC_MOUNTS_TEXT || (fakeMountinfoText
  ? [
      '/dev/root / ext4 rw,relatime 0 0',
      'proc /proc proc rw,nosuid,nodev,noexec,relatime 0 0',
      'sysfs /sys sysfs rw,nosuid,nodev,noexec,relatime 0 0',
      'devtmpfs /dev devtmpfs rw,nosuid,relatime 0 0',
      'tmpfs /run tmpfs rw,nosuid,nodev,noexec,relatime 0 0',
    ].join('\n')
  : '');
const fakeMountstatsText = process.env.CAC_MOUNTSTATS_TEXT || (fakeMountinfoText
  ? 'device /dev/root mounted on / with fstype ext4'
  : '');
const fakeProcCmdline = process.env.CAC_PROC_CMDLINE || (
  (fakeProcVersion || fakeOsRelease)
    ? 'BOOT_IMAGE=/boot/vmlinuz root=/dev/sda1 ro quiet'
    : ''
);
const spoofProc1 = Boolean(
  fakeCgroupText || fakeMountinfoText || fakeProcVersion || fakeOsRelease
  || process.env.CAC_PROC1_COMM || process.env.CAC_PROC1_CMDLINE
);
const fakeProc1Comm = (String(process.env.CAC_PROC1_COMM || 'systemd').replace(/[^A-Za-z0-9._-]/g, '')) || 'systemd';
const fakeProc1Cmdline = process.env.CAC_PROC1_CMDLINE || '/sbin/init';

const _origUserInfo = typeof os.userInfo === 'function' ? os.userInfo.bind(os) : null;
let _realUserInfoLoaded = false;
let _realUserInfoCache = null;
function getRealUserInfo() {
  if (!_realUserInfoLoaded) {
    _realUserInfoLoaded = true;
    try {
      _realUserInfoCache = _origUserInfo ? _origUserInfo() : null;
    } catch (_) {
      _realUserInfoCache = null;
    }
  }
  return _realUserInfoCache;
}

// Fast-path: skip eager getpwuid_r (/etc/passwd) syscall at startup when env already matches fake persona.
const _envAlreadyMatchesFake = Boolean(
  fakeHome && process.env.HOME === fakeHome
  && (!fakeUsername || (process.env.USER === fakeUsername && process.env.LOGNAME === fakeUsername))
  && (!fakeShell || process.env.SHELL === fakeShell)
);

if (!_envAlreadyMatchesFake) {
  const realUserInfo = getRealUserInfo();
  const isExplicitCustomHome = Boolean(
    process.env.HOME
    && process.env.HOME !== '/root'
    && (!realUserInfo || process.env.HOME !== realUserInfo.homedir)
    && process.env.HOME !== fakeHome
  );

  if (fakeHome && !isExplicitCustomHome) {
    process.env.HOME = fakeHome;
  }
  if (fakeUsername) {
    if (!process.env.USER || process.env.USER === 'root' || (realUserInfo && process.env.USER === realUserInfo.username)) {
      process.env.USER = fakeUsername;
    }
    if (!process.env.LOGNAME || process.env.LOGNAME === 'root' || (realUserInfo && process.env.LOGNAME === realUserInfo.username)) {
      process.env.LOGNAME = fakeUsername;
    }
  }
  if (fakeShell) {
    if (!process.env.SHELL || (realUserInfo && process.env.SHELL === realUserInfo.shell)) {
      process.env.SHELL = fakeShell;
    }
  }
}

// --- os.hostname() ---
const fakeHostname = process.env.CAC_HOSTNAME;
if (fakeHostname) {
  os.hostname = () => fakeHostname;
}

// --- os.type() / os.release() / os.version() / os.homedir() ---
if (fakeOsType) {
  os.type = () => fakeOsType;
}
if (fakeOsRelease) {
  os.release = () => fakeOsRelease;
}
if (fakeKernelVersion && typeof os.version === 'function') {
  os.version = () => fakeKernelVersion;
}
if (fakeHome) {
  os.homedir = () => {
    const curHome = process.env.HOME;
    if (curHome === fakeHome) return fakeHome;
    if (curHome && curHome !== '/root') {
      const realUserInfo = getRealUserInfo();
      if (!realUserInfo || curHome !== realUserInfo.homedir) {
        return curHome;
      }
    }
    return fakeHome;
  };
}

// --- process identity helpers ---
if (Number.isFinite(fakeUid)) {
  if (typeof process.getuid === 'function') {
    process.getuid = () => fakeUid;
  }
  if (typeof process.geteuid === 'function') {
    process.geteuid = () => fakeUid;
  }
}
if (Number.isFinite(fakeGid)) {
  if (typeof process.getgid === 'function') {
    process.getgid = () => fakeGid;
  }
  if (typeof process.getegid === 'function') {
    process.getegid = () => fakeGid;
  }
}

// --- os.networkInterfaces() & /sys/class/net/<iface>/address ---
const MAC_RE = /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/;
const fakeMac = process.env.CAC_MAC;
let getDerivedMacForInterface = null;
let getDerivedMacMap = null;
if (fakeMac && MAC_RE.test(fakeMac)) {
  const _origNetworkInterfaces = os.networkInterfaces.bind(os);
  const macParts = fakeMac.split(':').map(h => parseInt(h, 16));
  const computeIfaceMacMap = () => {
    const ifaces = _origNetworkInterfaces();
    const macByName = new Map();
    let ifIdx = 0;
    for (const name of Object.keys(ifaces)) {
      let rewritten = false;
      let assigned = null;
      for (const info of ifaces[name]) {
        if (info.mac && info.mac !== '00:00:00:00:00:00') {
          const derived = macParts.slice();
          derived[5] = (derived[5] ^ ifIdx) & 0xff;
          assigned = derived.map(b => b.toString(16).padStart(2, '0')).join(':');
          info.mac = assigned;
          rewritten = true;
        }
      }
      if (rewritten) {
        macByName.set(name, assigned);
        ifIdx++;
      }
    }
    return { ifaces, macByName };
  };
  os.networkInterfaces = () => computeIfaceMacMap().ifaces;
  getDerivedMacMap = () => {
    try {
      return computeIfaceMacMap().macByName;
    } catch (_) {
      return null;
    }
  };
  getDerivedMacForInterface = (ifaceName) => {
    if (!ifaceName || ifaceName === 'lo') return null;
    const macByName = getDerivedMacMap();
    if (macByName && macByName.has(ifaceName)) return macByName.get(ifaceName);
    return fakeMac.toLowerCase();
  };
}

// --- os.userInfo() ---
if (fakeUsername) {
  os.userInfo = (opts) => {
    const useBuffer = opts && opts.encoding === 'buffer';
    const enc = useBuffer ? (value) => Buffer.from(String(value)) : (value) => String(value);
    return {
      uid: Number.isFinite(fakeUid) ? fakeUid : 1000,
      gid: Number.isFinite(fakeGid) ? fakeGid : 1000,
      username: enc(fakeUsername),
      homedir: enc(fakeHome || process.env.HOME || '/home/user'),
      shell: enc(fakeShell || process.env.SHELL || '/bin/sh'),
    };
  };
}

// --- process.report.getReport() & process.report.writeReport() ---
if (
  process.report
  && typeof process.report === 'object'
  && (fakeOsType || fakeOsRelease || fakeKernelVersion || fakeHostname || getDerivedMacForInterface)
) {
  const sanitizeDiagnosticReport = (report) => {
    if (!report || typeof report !== 'object') return report;
    const header = report.header;
    if (header && typeof header === 'object') {
      if (fakeOsType) header.osName = fakeOsType;
      if (fakeOsRelease) header.osRelease = fakeOsRelease;
      if (fakeKernelVersion) header.osVersion = fakeKernelVersion;
      if (fakeHostname) header.host = fakeHostname;
      if (getDerivedMacForInterface && Array.isArray(header.networkInterfaces)) {
        const macByName = getDerivedMacMap ? getDerivedMacMap() : null;
        const fallbackMac = fakeMac ? fakeMac.toLowerCase() : null;
        for (const iface of header.networkInterfaces) {
          if (iface && typeof iface === 'object' && iface.mac && iface.mac !== '00:00:00:00:00:00') {
            if (!iface.name || iface.name === 'lo') continue;
            const derived = (macByName && macByName.has(iface.name)) ? macByName.get(iface.name) : fallbackMac;
            if (derived) iface.mac = derived;
          }
        }
      }
    }
    return report;
  };

  const _origGetReport = typeof process.report.getReport === 'function'
    ? process.report.getReport.bind(process.report)
    : null;

  if (_origGetReport) {
    process.report.getReport = (...args) => sanitizeDiagnosticReport(_origGetReport(...args));
  }

  if (typeof process.report.writeReport === 'function') {
    const _origWriteReport = process.report.writeReport.bind(process.report);
    process.report.writeReport = (...args) => {
      const first = args[0];
      const firstIsObj = first !== null && typeof first === 'object';
      const explicitFile = typeof first === 'string' ? first : undefined;
      const effectiveFile = explicitFile !== undefined
        ? explicitFile
        : ((first === undefined || firstIsObj) ? (process.report.filename || '') : '');

      if (_origGetReport && (effectiveFile === 'stdout' || effectiveFile === 'stderr')) {
        const hasErr = firstIsObj || (args.length >= 2 && args[1] !== undefined);
        const errArg = firstIsObj ? first : args[1];
        const report = hasErr ? _origGetReport(errArg) : _origGetReport();
        sanitizeDiagnosticReport(report);
        if (report && report.header && typeof report.header === 'object') {
          report.header.trigger = 'API';
          report.header.filename = effectiveFile;
        }
        const serialized = process.report.compact
          ? JSON.stringify(report)
          : JSON.stringify(report, null, 2);
        const stream = effectiveFile === 'stderr' ? process.stderr : process.stdout;
        if (stream && typeof stream.write === 'function') {
          stream.write(`${serialized}\n`);
        }
        return effectiveFile;
      }

      const written = _origWriteReport(...args);
      if (typeof written === 'string' && written && written !== 'stdout' && written !== 'stderr') {
        const dir = typeof process.report.directory === 'string' ? process.report.directory : '';
        const fullPath = dir ? path.join(dir, written) : written;
        try {
          const parsed = JSON.parse(_rawReadFileSync(fullPath, 'utf8'));
          sanitizeDiagnosticReport(parsed);
          const serialized = process.report.compact
            ? JSON.stringify(parsed)
            : JSON.stringify(parsed, null, 2);
          _rawWriteFileSync(fullPath, `${serialized}\n`, 'utf8');
        } catch (_) { /* ignore if file cannot be rewritten */ }
      }
      return written;
    };
  }
}

// --- virtual file interception helpers ---
const VIRTUAL_FILE_MAP = new Map();
const VIRTUAL_MISSING_PATHS = new Set([
  '/.dockerenv',
  '/run/.containerenv',
]);
const MACHINE_ID_PATHS = ['/etc/machine-id', '/var/lib/dbus/machine-id'];

function setVirtualFile(filePath, content) {
  if (!content) return;
  VIRTUAL_FILE_MAP.set(filePath, content.endsWith('\n') ? content : `${content}\n`);
}

function escapeOsReleaseValue(raw) {
  return String(raw || '').replace(/[\r\n]/g, ' ').replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function buildOsReleaseFile() {
  if (!fakeOsPrettyName && !fakeDistroId && !fakeDistroVersion) return '';
  const versionLabel = escapeOsReleaseValue(fakeDistroVersion || '');
  const fullVersion = escapeOsReleaseValue(fakeOsPrettyName || fakeOsVersion || 'Linux');
  const name = escapeOsReleaseValue((fakeOsPrettyName || fakeOsVersion || 'Linux').replace(/\s+\d.*$/, '') || 'Linux');
  const safeDistroId = String(fakeDistroId || '').replace(/[^A-Za-z0-9._-]/g, '');
  const lines = [
    `PRETTY_NAME="${fullVersion}"`,
    `NAME="${name}"`,
    ...(versionLabel ? [`VERSION_ID="${versionLabel}"`, `VERSION="${versionLabel}"`] : []),
    ...(safeDistroId ? [`ID=${safeDistroId}`] : []),
  ];
  return `${lines.join('\n')}\n`;
}

function buildLsbReleaseFile() {
  if (!fakeOsPrettyName && !fakeDistroId && !fakeDistroVersion) return '';
  const fullVersion = escapeOsReleaseValue(fakeOsPrettyName || fakeOsVersion || 'Linux');
  const distribId = escapeOsReleaseValue(
    (fakeOsPrettyName || fakeOsVersion || fakeDistroId || 'Linux').replace(/\s+\d.*$/, '') || 'Linux'
  );
  const versionLabel = escapeOsReleaseValue(fakeDistroVersion || '');
  const lines = [
    `DISTRIB_ID=${distribId}`,
    ...(versionLabel ? [`DISTRIB_RELEASE=${versionLabel}`] : []),
    `DISTRIB_DESCRIPTION="${fullVersion}"`,
  ];
  return `${lines.join('\n')}\n`;
}

const fakeMachineId = process.env.CAC_MACHINE_ID;
if (fakeMachineId) {
  const fakeData = `${fakeMachineId}\n`;
  for (const filePath of MACHINE_ID_PATHS) {
    VIRTUAL_FILE_MAP.set(filePath, fakeData);
  }
}

const fakeOsReleaseFile = buildOsReleaseFile();
if (fakeOsReleaseFile) {
  setVirtualFile('/etc/os-release', fakeOsReleaseFile);
  setVirtualFile('/usr/lib/os-release', fakeOsReleaseFile);
  setVirtualFile('/etc/lsb-release', buildLsbReleaseFile());
  setVirtualFile('/etc/issue', `${(fakeOsPrettyName || fakeOsVersion || 'Linux').replace(/[\r\n]/g, ' ')} \\n \\l\n`);
  setVirtualFile('/etc/issue.net', `${(fakeOsPrettyName || fakeOsVersion || 'Linux').replace(/[\r\n]/g, ' ')}\n`);
  if (fakeDistroId === 'debian' && fakeDistroVersion) {
    setVirtualFile('/etc/debian_version', fakeDistroVersion);
  } else if (fakeDistroId === 'ubuntu') {
    setVirtualFile('/etc/debian_version', 'trixie/sid');
  } else if (fakeDistroVersion) {
    setVirtualFile('/etc/debian_version', fakeDistroVersion);
  }
}
if (fakeProcVersion) {
  setVirtualFile('/proc/version', fakeProcVersion);
}
if (fakeOsRelease) {
  setVirtualFile('/proc/sys/kernel/osrelease', fakeOsRelease);
}
if (fakeKernelVersion) {
  setVirtualFile('/proc/sys/kernel/version', fakeKernelVersion);
}
if (fakeOsType) {
  setVirtualFile('/proc/sys/kernel/ostype', fakeOsType);
}
if (fakeHostname) {
  setVirtualFile('/proc/sys/kernel/hostname', fakeHostname);
  setVirtualFile('/etc/hostname', fakeHostname);
}
if (fakeProcCmdline) {
  setVirtualFile('/proc/cmdline', fakeProcCmdline);
}
if (fakeCgroupText) {
  [
    '/proc/1/cgroup',
    '/proc/self/cgroup',
    '/proc/thread-self/cgroup',
  ].forEach(p => setVirtualFile(p, fakeCgroupText));
}
if (fakeMountinfoText) {
  [
    '/proc/1/mountinfo',
    '/proc/self/mountinfo',
    '/proc/thread-self/mountinfo',
  ].forEach(p => setVirtualFile(p, fakeMountinfoText));
}
if (fakeMountsText) {
  [
    '/proc/mounts',
    '/proc/1/mounts',
    '/proc/self/mounts',
    '/proc/thread-self/mounts',
    '/etc/mtab',
  ].forEach(p => setVirtualFile(p, fakeMountsText));
}
if (fakeMountstatsText) {
  [
    '/proc/1/mountstats',
    '/proc/self/mountstats',
    '/proc/thread-self/mountstats',
  ].forEach(p => setVirtualFile(p, fakeMountstatsText));
}

const PROC_ROOT_PREFIX_RE = /^(\/proc\/(self|thread-self|\d+)(?:\/task\/\d+)?\/root)(?=\/|$)/;
const PROC_CWD_PREFIX_RE = /^(\/proc\/(self|thread-self|\d+)(?:\/task\/\d+)?\/cwd)(?=\/|$)/;
const PROC_ROOT_EXACT_RE = /^\/proc\/(self|thread-self|\d+)(?:\/task\/\d+)?\/root$/;
const PROC_CWD_EXACT_RE = /^\/proc\/(self|thread-self|\d+)(?:\/task\/\d+)?\/cwd$/;
const PROC1_FILE_RE = /^\/proc\/1(?:\/task\/1)?\/(cmdline|comm|stat|status|sched)$/;
const PROC_CGROUP_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/cgroup$/;
const PROC_MOUNTINFO_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/mountinfo$/;
const PROC_MOUNTS_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/mounts$/;
const PROC_MOUNTSTATS_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/mountstats$/;
const SYS_NET_ADDR_RE = /^\/sys\/(?:class\/net|devices\/.+\/net)\/([^/]+)\/address$/;
const HAS_DOTDOT_SEG_RE = /(?:^|\/)\.\.(?:\/|$)/;

const MISSING_LEAVES = new Set(['.dockerenv', '.containerenv']);
const ALL_VIRTUAL_LEAVES = new Set([
  '.dockerenv',
  '.containerenv',
  'machine-id',
  'os-release',
  'lsb-release',
  'issue',
  'issue.net',
  'debian_version',
  'version',
  'osrelease',
  'ostype',
  'hostname',
  'cmdline',
  'cgroup',
  'mountinfo',
  'mounts',
  'mtab',
  'mountstats',
  'comm',
  'stat',
  'status',
  'sched',
  'address',
]);

function safeCwd() {
  try {
    return process.cwd();
  } catch (_) {
    return '/';
  }
}

function captureCwdFor(pathValue) {
  if (typeof pathValue === 'string' && pathValue.charCodeAt(0) === 47 && !pathValue.startsWith('/proc/')) return '';
  return safeCwd();
}

function extractPlainLeaf(raw) {
  if (!raw) return null;
  if (pathRequiresDir(raw)) return null;
  if (raw.includes('..') && HAS_DOTDOT_SEG_RE.test(raw)) return null;
  if (raw.includes('.dockerenv') || raw.includes('.containerenv')) return null;
  if (raw.startsWith('/proc/') || raw.startsWith('/sys/')) return null;
  const slashIdx = raw.lastIndexOf('/');
  const leaf = slashIdx === -1 ? raw : raw.slice(slashIdx + 1);
  if (!leaf || leaf === '.' || leaf === '..') return null;
  return leaf;
}

// Fast-path check for followLeaf:true calls on non-virtual basenames.
// Returns { fast: true, exists: boolean, stat: Stats|undefined } when proven non-virtual & non-missing,
// or null when the caller must run full symlink/virtual path classification.
function tryFastPlainPathFollow(raw, statOpts) {
  const leaf = extractPlainLeaf(raw);
  if (!leaf || ALL_VIRTUAL_LEAVES.has(leaf) || !_rawLstatSync) return null;
  try {
    const lstatOpts = statOpts && typeof statOpts === 'object'
      ? { ...statOpts, throwIfNoEntry: false }
      : { throwIfNoEntry: false };
    const st = _rawLstatSync(raw, lstatOpts);
    if (st === undefined) {
      return { fast: true, exists: false, stat: undefined };
    }
    if (typeof st.isSymbolicLink === 'function' && st.isSymbolicLink()) {
      return null;
    }
    return { fast: true, exists: true, stat: st };
  } catch (_) {
    // ENOTDIR (e.g. traversal through symlink->/.dockerenv), EACCES, ELOOP, etc.: fall back to full resolver.
    return null;
  }
}

// Fast-path check for followLeaf:false calls (lstat/write/rename/link/readlink/lchown/lutimes).
// Returns true if proven not a missing or virtual leaf (only ENOTDIR on the real syscall needs fallback).
function isPlainNonSpecialNoFollow(raw, checkAllVirtual) {
  const leaf = extractPlainLeaf(raw);
  if (!leaf) return false;
  return checkAllVirtual ? !ALL_VIRTUAL_LEAVES.has(leaf) : !MISSING_LEAVES.has(leaf);
}

function canonicalizeVirtualAliases(resolved, cwdOverride) {
  let cur = resolved;
  // Unwrap repeated /proc/<pid|self|thread-self>/root and /cwd prefixes
  if (cur.startsWith('/proc/')) {
    for (let i = 0; i < 8; i++) {
      if (!cur.startsWith('/proc/')) break;
      const rootMatch = PROC_ROOT_PREFIX_RE.exec(cur);
      if (rootMatch) {
        const prefix = rootMatch[1];
        const who = rootMatch[2];
        let targetRoot = '';
        if (who === 'self' || who === 'thread-self' || who === String(process.pid)) {
          targetRoot = '/';
        } else if (_rawReadlinkSync) {
          try {
            targetRoot = _rawReadlinkSync(prefix, 'utf8') || '/';
          } catch (_) {
            targetRoot = '';
          }
        }
        if (!targetRoot) break;
        const rest = cur.slice(prefix.length).replace(/^\/+/, '');
        cur = rest ? path.posix.resolve(targetRoot, rest) : path.posix.resolve('/', targetRoot);
        continue;
      }
      const cwdMatch = PROC_CWD_PREFIX_RE.exec(cur);
      if (cwdMatch) {
        const prefix = cwdMatch[1];
        const who = cwdMatch[2];
        let targetCwd = '';
        if (who === 'self' || who === 'thread-self' || who === String(process.pid)) {
          targetCwd = cwdOverride || safeCwd();
        } else if (_rawReadlinkSync) {
          try {
            targetCwd = _rawReadlinkSync(prefix, 'utf8');
          } catch (_) {
            targetCwd = '';
          }
        }
        if (!targetCwd) break;
        const rest = cur.slice(prefix.length).replace(/^\/+/, '');
        cur = rest ? path.posix.resolve(targetCwd, rest) : path.posix.resolve('/', targetCwd);
        continue;
      }
      break;
    }
  }
  if (cur === '/lib/os-release') return '/usr/lib/os-release';
  if (cur === '/var/run') return '/run';
  if (cur.startsWith('/var/run/')) return `/run/${cur.slice('/var/run/'.length)}`;
  if (cur === '/etc/mtab') return '/proc/self/mounts';
  return cur;
}

function toRawPathString(p) {
  if (typeof p === 'number' || p === null || p === undefined) return '';
  if (typeof p === 'object' && p[VIRTUAL_HANDLE_SYM]) return '';
  if (typeof p === 'string') return p;
  if (Buffer.isBuffer(p)) return p.toString('utf8');
  if (ArrayBuffer.isView(p)) return Buffer.from(p.buffer, p.byteOffset, p.byteLength).toString('utf8');
  if (p && typeof p === 'object' && p.href && p.protocol === 'file:') {
    try {
      return require('url').fileURLToPath(p);
    } catch (_) {
      return '';
    }
  }
  return '';
}

function normalizePathValue(p, baseCwd) {
  const raw = toRawPathString(p);
  if (!raw) return '';
  const resolved = raw.startsWith('/')
    ? path.posix.resolve('/', raw)
    : path.posix.resolve(baseCwd || safeCwd(), raw);
  return canonicalizeVirtualAliases(resolved, baseCwd);
}

function toRawAbsolutePath(raw, baseCwd) {
  if (!raw) return '';
  if (raw.startsWith('/')) return raw;
  const cwd = baseCwd || safeCwd();
  return cwd.endsWith('/') ? `${cwd}${raw}` : `${cwd}/${raw}`;
}

function pathRequiresDir(raw) {
  if (!raw) return false;
  const last = raw.charCodeAt(raw.length - 1);
  if (last === 47) return /[^/]\/+$/.test(raw);
  if (last === 46) return raw.length === 1 || raw.charCodeAt(raw.length - 2) === 47;
  return false;
}

function walkResolveSymlinksMeta(rawAbs, followLeaf, baseCwd) {
  if (!rawAbs) return { path: '', requiresDir: false };
  let requiresDir = pathRequiresDir(rawAbs);
  const effectiveFollowLeaf = followLeaf || requiresDir;
  const queue = rawAbs.split('/').filter((s) => s.length > 0);
  const stack = [];
  let hops = 0;
  const maxHops = 40;
  let idx = 0;

  while (idx < queue.length) {
    const seg = queue[idx++];
    if (seg === '.') continue;
    if (seg === '..') {
      if (stack.length > 0) stack.pop();
      continue;
    }
    stack.push(seg);
    const isLeaf = idx === queue.length;
    const curPath = `/${stack.join('/')}`;
    if (!isLeaf) {
      if (VIRTUAL_MISSING_PATHS.has(curPath)) {
        return { path: curPath, requiresDir: true };
      }
      const curAlias = canonicalizeVirtualAliases(curPath, baseCwd);
      if (VIRTUAL_MISSING_PATHS.has(curAlias)) {
        return { path: curAlias, requiresDir: true };
      }
    }
    if (isLeaf && !effectiveFollowLeaf) continue;

    const rootExact = PROC_ROOT_EXACT_RE.exec(curPath);
    if (rootExact) {
      const who = rootExact[1];
      let targetRoot = '';
      if (who === 'self' || who === 'thread-self' || who === String(process.pid)) {
        targetRoot = '/';
      } else if (_rawReadlinkSync) {
        try {
          targetRoot = _rawReadlinkSync(curPath, 'utf8') || '/';
        } catch (_) {
          targetRoot = '';
        }
      }
      if (targetRoot && hops < maxHops) {
        hops++;
        stack.length = 0;
        for (const pSeg of targetRoot.split('/')) {
          if (pSeg && pSeg !== '.') stack.push(pSeg);
        }
        continue;
      }
    }

    const cwdExact = PROC_CWD_EXACT_RE.exec(curPath);
    if (cwdExact) {
      const who = cwdExact[1];
      let targetCwd = '';
      if (who === 'self' || who === 'thread-self' || who === String(process.pid)) {
        targetCwd = baseCwd || safeCwd();
      } else if (_rawReadlinkSync) {
        try {
          targetCwd = _rawReadlinkSync(curPath, 'utf8') || '';
        } catch (_) {
          targetCwd = '';
        }
      }
      if (targetCwd && hops < maxHops) {
        hops++;
        stack.length = 0;
        for (const pSeg of targetCwd.split('/')) {
          if (pSeg && pSeg !== '.') stack.push(pSeg);
        }
        continue;
      }
    }

    if (_rawReadlinkSync && hops < maxHops) {
      try {
        const linkTarget = _rawReadlinkSync(curPath, 'utf8');
        if (linkTarget) {
          hops++;
          if (isLeaf && pathRequiresDir(linkTarget)) {
            requiresDir = true;
          }
          if (linkTarget.startsWith('/')) {
            stack.length = 0;
          } else {
            stack.pop();
          }
          const targetSegs = linkTarget.split('/').filter((s) => s.length > 0);
          if (targetSegs.length > 0) {
            queue.splice(idx, 0, ...targetSegs);
          }
        }
      } catch (err) {
        if (!isLeaf) {
          const code = err && err.code;
          if (code === 'ENOENT' || code === 'ENOTDIR') {
            return { path: '', requiresDir };
          }
          if (code === 'EINVAL' && _rawLstatSync) {
            try {
              const st = _rawLstatSync(curPath);
              if (st && typeof st.isDirectory === 'function' && !st.isDirectory()) {
                return { path: '', requiresDir };
              }
            } catch (stErr) {
              if (stErr && (stErr.code === 'ENOENT' || stErr.code === 'ENOTDIR')) {
                return { path: '', requiresDir };
              }
            }
          }
        }
      }
    }
  }

  return { path: canonicalizeVirtualAliases(`/${stack.join('/')}`, baseCwd), requiresDir };
}

function walkResolveSymlinks(rawAbs, followLeaf, baseCwd) {
  return walkResolveSymlinksMeta(rawAbs, followLeaf, baseCwd).path;
}

// realpath also succeeds for regular files. Require a directory before
// appending a leaf, so non-directory parents go through the segment walker.
function resolveParentDir(rawAbs) {
  const parent = path.posix.dirname(rawAbs);
  return _rawRealpathSync(parent === '/' ? parent : parent + '/');
}

function resolveCanonicalPathMeta(raw, followLeaf, baseCwd) {
  if (!raw) return { path: '', requiresDir: false };
  const rawAbs = toRawAbsolutePath(raw, baseCwd);
  const reqDir = pathRequiresDir(rawAbs);
  const simplePath = !reqDir && !rawAbs.startsWith('/proc/') && !HAS_DOTDOT_SEG_RE.test(rawAbs);
  if (followLeaf) {
    try {
      const real = _rawRealpathSync(rawAbs);
      if (real) {
        return { path: canonicalizeVirtualAliases(real, baseCwd), requiresDir: reqDir };
      }
    } catch (err) {
      // Missing non-symlink leaf: resolve parent directory in 1 kernel realpath instead of O(depth) walk.
      if (simplePath && err && err.code === 'ENOENT' && _rawLstatSync) {
        try {
          const leafSt = _rawLstatSync(rawAbs, { throwIfNoEntry: false });
          if (leafSt === undefined) {
            const leafName = path.posix.basename(rawAbs);
            const realParent = resolveParentDir(rawAbs);
            if (realParent && leafName && leafName !== '/') {
              const joined = realParent === '/' ? `/${leafName}` : `${realParent}/${leafName}`;
              return { path: canonicalizeVirtualAliases(joined, baseCwd), requiresDir: false };
            }
          }
        } catch (_) {
          // Fall through to full segment walker
        }
      }
    }
  } else if (simplePath) {
    // followLeaf === false: resolve parent directory in 1 kernel realpath instead of O(depth) throwing readlinkSync loop.
    try {
      const leafName = path.posix.basename(rawAbs);
      const realParent = resolveParentDir(rawAbs);
      if (realParent && leafName && leafName !== '/') {
        const joined = realParent === '/' ? `/${leafName}` : `${realParent}/${leafName}`;
        return { path: canonicalizeVirtualAliases(joined, baseCwd), requiresDir: false };
      }
    } catch (_) {
      // Fall through to full segment walker (e.g. ENOTDIR through /.dockerenv or missing parent)
    }
  }
  return walkResolveSymlinksMeta(rawAbs, followLeaf, baseCwd);
}

function resolveCanonicalPath(raw, followLeaf, baseCwd) {
  return resolveCanonicalPathMeta(raw, followLeaf, baseCwd).path;
}

function resolveDirCanonical(dirPath, baseCwd) {
  const raw = toRawPathString(dirPath);
  if (!raw) return '';
  if (!HAS_DOTDOT_SEG_RE.test(raw)) {
    const lex = normalizePathValue(raw, baseCwd);
    if (lex === '/' || lex === '/run') return lex;
  }
  return resolveCanonicalPath(raw, true, baseCwd) || normalizePathValue(raw, baseCwd);
}

const VIRTUAL_HANDLE_SYM = Symbol('cacVirtualFileHandle');
const VIRTUAL_FDS = new Map();

function lookupVirtualFileExact(filePath) {
  if (!filePath) return null;
  const staticHit = VIRTUAL_FILE_MAP.get(filePath);
  if (staticHit !== undefined) return staticHit;
  if (filePath.startsWith('/proc/')) {
    if (spoofProc1) {
      const p1m = PROC1_FILE_RE.exec(filePath);
      if (p1m) {
        const kind = p1m[1];
        if (kind === 'cmdline') return `${fakeProc1Cmdline}\0`;
        if (kind === 'comm') return `${fakeProc1Comm}\n`;
        if (kind === 'stat') {
          try {
            const rawStat = _rawReadFileSync(filePath, 'utf8');
            return rawStat.replace(/^1 \([^)]*\)/, `1 (${fakeProc1Comm})`);
          } catch (_) {
            return null;
          }
        }
        if (kind === 'status') {
          try {
            const rawStatus = _rawReadFileSync(filePath, 'utf8');
            return rawStatus.replace(/^Name:\s.*/m, `Name:\t${fakeProc1Comm}`);
          } catch (_) {
            return null;
          }
        }
        if (kind === 'sched') {
          try {
            const rawSched = _rawReadFileSync(filePath, 'utf8');
            return rawSched.replace(/^[^\n]*?\(\d+,/, `${fakeProc1Comm} (1,`);
          } catch (_) {
            return null;
          }
        }
      }
    }
    if (fakeCgroupText && PROC_CGROUP_RE.test(filePath)) {
      if (!hasProc() || _rawExistsSync(filePath)) {
        return fakeCgroupText.endsWith('\n') ? fakeCgroupText : `${fakeCgroupText}\n`;
      }
    }
    if (fakeMountinfoText && PROC_MOUNTINFO_RE.test(filePath)) {
      if (!hasProc() || _rawExistsSync(filePath)) {
        return fakeMountinfoText.endsWith('\n') ? fakeMountinfoText : `${fakeMountinfoText}\n`;
      }
    }
    if (fakeMountsText && PROC_MOUNTS_RE.test(filePath)) {
      if (!hasProc() || _rawExistsSync(filePath)) {
        return fakeMountsText.endsWith('\n') ? fakeMountsText : `${fakeMountsText}\n`;
      }
    }
    if (fakeMountstatsText && PROC_MOUNTSTATS_RE.test(filePath)) {
      if (!hasProc() || _rawExistsSync(filePath)) {
        return fakeMountstatsText.endsWith('\n') ? fakeMountstatsText : `${fakeMountstatsText}\n`;
      }
    }
  } else if (getDerivedMacForInterface && filePath.startsWith('/sys/')) {
    const m = SYS_NET_ADDR_RE.exec(filePath);
    if (m) {
      if (!hasSysClassNet() || _rawExistsSync(filePath)) {
        const mac = getDerivedMacForInterface(m[1]);
        if (mac) return `${mac}\n`;
      }
    }
  }
  return null;
}

// Single-pass path classifier avoiding redundant realpath / symlink walks per fs.* call.
function classifyPath(pathValue, opts) {
  const followLeaf = !(opts && opts.followLeaf === false);
  const baseCwd = opts && opts.baseCwd;
  const raw = toRawPathString(pathValue);
  if (!raw) return { raw: '', isMissing: false, virtualData: null, staticData: null, filePath: '' };
  const reqDir = pathRequiresDir(raw);
  const hasDotDot = raw.includes('..') && HAS_DOTDOT_SEG_RE.test(raw);
  if (!hasDotDot) {
    const lexPath = normalizePathValue(raw, baseCwd);
    if (VIRTUAL_MISSING_PATHS.has(lexPath)) {
      return { raw, isMissing: true, virtualData: null, staticData: null, filePath: lexPath };
    }
    if (followLeaf && !reqDir) {
      const directStatic = VIRTUAL_FILE_MAP.get(lexPath);
      if (directStatic !== undefined) {
        return { raw, isMissing: false, virtualData: directStatic, staticData: directStatic, filePath: lexPath };
      }
      const directDyn = lookupVirtualFileExact(lexPath);
      if (directDyn !== null) {
        return { raw, isMissing: false, virtualData: directDyn, staticData: null, filePath: lexPath };
      }
    }
  }
  const meta = resolveCanonicalPathMeta(raw, followLeaf, baseCwd);
  if (meta.path && VIRTUAL_MISSING_PATHS.has(meta.path)) {
    return { raw, isMissing: true, virtualData: null, staticData: null, filePath: normalizePathValue(raw, baseCwd) };
  }
  if (meta.path && !meta.requiresDir && !reqDir) {
    const staticHit = VIRTUAL_FILE_MAP.get(meta.path);
    if (staticHit !== undefined) {
      return { raw, isMissing: false, virtualData: staticHit, staticData: staticHit, filePath: meta.path };
    }
    const dynHit = lookupVirtualFileExact(meta.path);
    if (dynHit !== null) {
      return { raw, isMissing: false, virtualData: dynHit, staticData: null, filePath: meta.path };
    }
  }
  return { raw, isMissing: false, virtualData: null, staticData: null, filePath: meta.path || '' };
}

function getStaticVirtualFile(pathValue, opts) {
  const followLeaf = !(opts && opts.followLeaf === false);
  const baseCwd = opts && opts.baseCwd;
  const raw = toRawPathString(pathValue);
  if (!raw) return null;
  if (pathRequiresDir(raw)) return null;
  const hasDotDot = HAS_DOTDOT_SEG_RE.test(raw);
  if (!hasDotDot && followLeaf) {
    const filePath = normalizePathValue(raw, baseCwd);
    if (filePath && VIRTUAL_FILE_MAP.has(filePath)) return VIRTUAL_FILE_MAP.get(filePath);
  }
  const meta = resolveCanonicalPathMeta(raw, followLeaf, baseCwd);
  if (meta.path && !meta.requiresDir && VIRTUAL_FILE_MAP.has(meta.path)) {
    return VIRTUAL_FILE_MAP.get(meta.path);
  }
  return null;
}

function buildSyntheticVirtualStat(fakeData, options) {
  const byteLen = Buffer.byteLength(fakeData, 'utf8');
  if (_rawStatSync) {
    try {
      const st = _rawStatSync('/dev/null', options);
      adjustVirtualStatSize(st, byteLen);
      if (typeof st.mode === 'bigint') {
        st.mode = (st.mode & ~0o777n) | 0o644n;
      } else if (typeof st.mode === 'number') {
        st.mode = (st.mode & ~0o777) | 0o644;
      }
      return st;
    } catch (_) { /* fall through */ }
  }
  return null;
}

function getVirtualFile(pathValue, opts) {
  const followLeaf = !(opts && opts.followLeaf === false);
  const baseCwd = opts && opts.baseCwd;
  const raw = toRawPathString(pathValue);
  if (!raw) return null;
  if (pathRequiresDir(raw)) return null;
  const hasDotDot = HAS_DOTDOT_SEG_RE.test(raw);
  if (!hasDotDot && followLeaf) {
    const filePath = normalizePathValue(raw, baseCwd);
    const direct = lookupVirtualFileExact(filePath);
    if (direct !== null) return direct;
  }
  const meta = resolveCanonicalPathMeta(raw, followLeaf, baseCwd);
  if (meta.path && !meta.requiresDir) {
    const hit = lookupVirtualFileExact(meta.path);
    if (hit !== null) return hit;
  }
  return null;
}

function adjustVirtualStat(st, pathValue, opts) {
  if (!st) return st;
  if (typeof st.isSymbolicLink === 'function' && st.isSymbolicLink()) return st;
  const fakeData = getVirtualFile(pathValue, opts);
  if (fakeData === null) return st;
  const byteLen = Buffer.byteLength(fakeData, 'utf8');
  try {
    st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen;
  } catch (_) { /* ignore readonly stat */ }
  return st;
}

function adjustVirtualStatSize(st, byteLen) {
  if (!st) return st;
  try {
    st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen;
    if (typeof st.mode === 'bigint') {
      st.mode = (st.mode & ~0o170000n) | 0o100000n;
    } else if (typeof st.mode === 'number') {
      st.mode = (st.mode & ~0o170000) | 0o100000;
    }
    if (typeof st.rdev === 'bigint') {
      st.rdev = 0n;
    } else if (typeof st.rdev === 'number') {
      st.rdev = 0;
    }
  } catch (_) { /* ignore readonly stat */ }
  return st;
}

function readvFromVirtualEntry(entry, buffers, position) {
  if (!entry || !Array.isArray(buffers)) return 0;
  const useCurPos = position === null || position === undefined || Number(position) < 0;
  let pos = useCurPos ? entry.pos : Number(position);
  let total = 0;
  for (const buf of buffers) {
    if (!buf || !ArrayBuffer.isView(buf)) continue;
    if (buf.byteLength === 0) continue;
    const n = readFromVirtualEntry(entry, buf, 0, buf.byteLength, pos);
    total += n;
    pos += n;
    if (n === 0) break;
  }
  if (useCurPos) {
    entry.pos = pos;
  }
  return total;
}

function isVirtualMissingPath(pathValue, opts) {
  const followLeaf = !(opts && opts.followLeaf === false);
  const baseCwd = opts && opts.baseCwd;
  const raw = toRawPathString(pathValue);
  if (!raw) return false;
  if (followLeaf) {
    const fast = tryFastPlainPathFollow(raw);
    if (fast) return false;
  }
  if (!raw.includes('..') || !HAS_DOTDOT_SEG_RE.test(raw)) {
    const filePath = normalizePathValue(raw, baseCwd);
    if (VIRTUAL_MISSING_PATHS.has(filePath)) return true;
  }
  const resolved = resolveCanonicalPath(raw, followLeaf, baseCwd);
  return Boolean(resolved && VIRTUAL_MISSING_PATHS.has(resolved));
}

function isHiddenEntryNameCandidate(name) {
  const len = name.length;
  if (len < 10 || name.charCodeAt(len - 1) !== 118) return false; // must end with 'v'
  return name === '.dockerenv'
    || name === '.containerenv'
    || name.endsWith('/.dockerenv')
    || name.endsWith('/.containerenv');
}

function bufferCouldBeHiddenCandidate(buf) {
  return buf.length >= 10 && buf[buf.length - 1] === 118;
}

function extractReaddirEncoding(options) {
  const raw = typeof options === 'string'
    ? options
    : (options && typeof options === 'object' ? options.encoding : null);
  if (!raw || typeof raw !== 'string') return 'utf8';
  const low = raw.toLowerCase();
  if (low === 'utf-8' || low === 'utf8' || low === 'buffer') return low;
  return low;
}

function decodeEncodedEntryName(name, enc) {
  if (!name || enc === 'utf8' || enc === 'utf-8' || enc === 'buffer') return name;
  try {
    return Buffer.from(name, enc).toString('utf8');
  } catch (_) {
    return name;
  }
}

function filterReaddirEntries(dirPath, entries, capturedCwd, options, preResolvedBase) {
  if (!Array.isArray(entries) || entries.length === 0) return entries;
  const enc = extractReaddirEncoding(options);
  const fastUtf8OrBuf = enc === 'utf8' || enc === 'utf-8' || enc === 'buffer';

  // Fast pre-scan: avoid calling resolveDirCanonical() / realpathSync() on the 99.99% of
  // directories that contain neither '.dockerenv' nor '.containerenv'.
  let firstCandidateIdx = -1;
  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i];
    if (typeof entry === 'string') {
      const name = fastUtf8OrBuf ? entry : decodeEncodedEntryName(entry, enc);
      if (name && isHiddenEntryNameCandidate(name)) {
        firstCandidateIdx = i;
        break;
      }
    } else if (Buffer.isBuffer(entry)) {
      if (bufferCouldBeHiddenCandidate(entry) && isHiddenEntryNameCandidate(entry.toString('utf8'))) {
        firstCandidateIdx = i;
        break;
      }
    } else if (entry && typeof entry === 'object' && entry.name) {
      let name = '';
      if (Buffer.isBuffer(entry.name)) {
        if (bufferCouldBeHiddenCandidate(entry.name)) name = entry.name.toString('utf8');
      } else {
        const s = String(entry.name);
        name = fastUtf8OrBuf ? s : decodeEncodedEntryName(s, enc);
      }
      if (name && isHiddenEntryNameCandidate(name)) {
        firstCandidateIdx = i;
        break;
      }
    }
  }
  if (firstCandidateIdx === -1) return entries;

  const cwd = capturedCwd || captureCwdFor(dirPath);
  const base = preResolvedBase || resolveDirCanonical(dirPath, cwd);
  if (!base) return entries;
  const isRecursive = Boolean(options && typeof options === 'object' && options.recursive);
  if (!isRecursive && base !== '/' && base !== '/run') {
    return entries;
  }
  let parentCache = null;
  let filtered = null;
  for (let i = firstCandidateIdx; i < entries.length; i++) {
    const entry = entries[i];
    let name = '';
    let entryParent = '';
    if (typeof entry === 'string') {
      name = fastUtf8OrBuf ? entry : decodeEncodedEntryName(entry, enc);
    } else if (Buffer.isBuffer(entry)) {
      if (bufferCouldBeHiddenCandidate(entry)) name = entry.toString('utf8');
    } else if (entry && typeof entry === 'object' && entry.name) {
      if (Buffer.isBuffer(entry.name)) {
        if (bufferCouldBeHiddenCandidate(entry.name)) name = entry.name.toString('utf8');
      } else {
        const s = String(entry.name);
        name = fastUtf8OrBuf ? s : decodeEncodedEntryName(s, enc);
      }
      entryParent = entry.parentPath || entry.path || '';
    }
    let hidden = false;
    if (name && isHiddenEntryNameCandidate(name)) {
      let parent = base;
      if (entryParent) {
        if (!parentCache) parentCache = new Map();
        if (parentCache.has(entryParent)) {
          parent = parentCache.get(entryParent);
        } else {
          parent = resolveDirCanonical(entryParent, cwd) || base;
          parentCache.set(entryParent, parent);
        }
      }
      const full = canonicalizeVirtualAliases(path.posix.resolve(parent, name), cwd);
      hidden = VIRTUAL_MISSING_PATHS.has(full);
    }
    if (hidden) {
      if (!filtered) filtered = entries.slice(0, i);
    } else if (filtered) {
      filtered.push(entry);
    }
  }
  return filtered || entries;
}

function fakeResult(options, data) {
  const enc = typeof options === 'string'
    ? options
    : (options && typeof options === 'object' ? options.encoding : null);
  const buf = Buffer.isBuffer(data) ? Buffer.from(data) : Buffer.from(data, 'utf8');
  if (!enc || enc === 'buffer') return buf;
  return buf.toString(enc);
}

const makeErrnoError = (code, errno, msg, filePath, syscall) => {
  const err = new Error(`${code}: ${msg}, ${syscall} '${filePath}'`);
  err.code = code;
  err.errno = errno;
  err.path = filePath;
  err.syscall = syscall;
  return err;
};

const notFoundError = (filePath, syscall) => makeErrnoError('ENOENT', -2, 'no such file or directory', filePath, syscall);

const _fsConst = fs.constants || {};
const _O_WRONLY = typeof _fsConst.O_WRONLY === 'number' ? _fsConst.O_WRONLY : 1;
const _O_RDWR = typeof _fsConst.O_RDWR === 'number' ? _fsConst.O_RDWR : 2;
const _O_CREAT = typeof _fsConst.O_CREAT === 'number' ? _fsConst.O_CREAT : 64;
const _O_EXCL = typeof _fsConst.O_EXCL === 'number' ? _fsConst.O_EXCL : 128;
const _O_TRUNC = typeof _fsConst.O_TRUNC === 'number' ? _fsConst.O_TRUNC : 512;
const _O_APPEND = typeof _fsConst.O_APPEND === 'number' ? _fsConst.O_APPEND : 1024;
const _O_DIRECTORY = typeof _fsConst.O_DIRECTORY === 'number' ? _fsConst.O_DIRECTORY : 0;
const _O_NOFOLLOW = typeof _fsConst.O_NOFOLLOW === 'number' ? _fsConst.O_NOFOLLOW : 0;
const _W_OK = typeof _fsConst.W_OK === 'number' ? _fsConst.W_OK : 2;
const _X_OK = typeof _fsConst.X_OK === 'number' ? _fsConst.X_OK : 1;
const READONLY_STRING_FLAGS = new Set(['r', 'rs', 'sr']);
const EXCL_STRING_FLAGS = new Set(['wx', 'xw', 'wx+', 'xw+', 'ax', 'xa', 'ax+', 'xa+']);
const WRITE_STRING_FLAGS = new Set(['r+', 'rs+', 'sr+', 'w', 'w+', 'a', 'a+', 'as', 'sa', 'as+', 'sa+']);

function checkVirtualOpenFlags(flags, filePath) {
  if (flags === undefined || flags === null) return { ok: true, followLeaf: true, priority: 0 };
  if (typeof flags === 'string') {
    if (READONLY_STRING_FLAGS.has(flags)) return { ok: true, followLeaf: true, priority: 0 };
    if (EXCL_STRING_FLAGS.has(flags)) {
      return { ok: false, followLeaf: true, priority: 2, err: makeErrnoError('EEXIST', -17, 'file already exists', filePath, 'open') };
    }
    if (WRITE_STRING_FLAGS.has(flags)) {
      return { ok: false, followLeaf: true, priority: 1, err: makeErrnoError('EACCES', -13, 'permission denied', filePath, 'open') };
    }
    return { ok: false, followLeaf: true, priority: 0, passthrough: true };
  }
  if (typeof flags === 'number') {
    const followLeaf = !(_O_NOFOLLOW && (flags & _O_NOFOLLOW));
    if (_O_DIRECTORY && (flags & _O_DIRECTORY)) {
      return { ok: false, followLeaf, priority: 2, err: makeErrnoError('ENOTDIR', -20, 'not a directory', filePath, 'open') };
    }
    if ((flags & _O_CREAT) && (flags & _O_EXCL)) {
      return { ok: false, followLeaf, priority: 2, err: makeErrnoError('EEXIST', -17, 'file already exists', filePath, 'open') };
    }
    if (flags & (_O_WRONLY | _O_RDWR | _O_TRUNC)) {
      return { ok: false, followLeaf, priority: 1, err: makeErrnoError('EACCES', -13, 'permission denied', filePath, 'open') };
    }
    return { ok: true, followLeaf, priority: 0 };
  }
  return { ok: false, followLeaf: true, priority: 0, passthrough: true };
}

function isLeafSymlink(pathValue) {
  if (!_rawLstatSync) return false;
  const raw = toRawPathString(pathValue);
  if (!raw) return false;
  try {
    const st = _rawLstatSync(toRawAbsolutePath(raw));
    return Boolean(st && typeof st.isSymbolicLink === 'function' && st.isSymbolicLink());
  } catch (_) {
    return false;
  }
}

function resolveVirtualOpen(pathValue, flags) {
  const raw = toRawPathString(pathValue);
  if (!raw) return { action: 'passthrough', filePath: '' };
  // Fast path: plain non-virtual regular/missing file (single lstat, zero realpath/regex walks).
  const fast = tryFastPlainPathFollow(raw);
  if (fast) {
    return { action: 'passthrough', filePath: raw };
  }
  const filePath = normalizePathValue(pathValue);
  const flagCheck = checkVirtualOpenFlags(flags, filePath);
  const info = classifyPath(pathValue, { followLeaf: true });
  if (flagCheck.followLeaf ? info.isMissing : isVirtualMissingPath(pathValue, { followLeaf: false })) {
    return { action: 'error', err: notFoundError(filePath, 'open'), filePath };
  }
  const fakeData = info.virtualData;
  if (fakeData === null) {
    return { action: 'passthrough', filePath };
  }
  if (!flagCheck.ok && flagCheck.priority >= 2 && flagCheck.err) {
    return { action: 'error', err: flagCheck.err, filePath };
  }
  if (!flagCheck.followLeaf && isLeafSymlink(pathValue)) {
    return { action: 'passthrough', filePath };
  }
  if (!flagCheck.ok) {
    if (flagCheck.err) return { action: 'error', err: flagCheck.err, filePath };
    return { action: 'passthrough', filePath };
  }
  return { action: 'virtual', data: fakeData, filePath };
}

const accessDeniedError = (filePath, syscall) => makeErrnoError('EACCES', -13, 'permission denied', filePath, syscall);

const openAsBlobNotFoundError = () => {
  const err = new TypeError('Unable to open file as blob');
  err.code = 'ERR_INVALID_ARG_VALUE';
  return err;
};

const fileHandleClosedError = () => {
  const err = new Error('file closed');
  err.code = 'EBADF';
  return err;
};

const closedFdRangeError = () => {
  const err = new RangeError('The value of "fd" is out of range. It must be >= 0 && <= 2147483647. Received -1');
  err.code = 'ERR_OUT_OF_RANGE';
  return err;
};

function resolveGlobCwds(options, capturedCwd) {
  const baseCwd = capturedCwd || safeCwd();
  const canonBaseCwd = resolveDirCanonical(baseCwd, baseCwd) || baseCwd;
  if (!options || !options.cwd) {
    return { baseCwd, canonBaseCwd, lexCwd: baseCwd, canonCwd: canonBaseCwd };
  }
  const rawCwd = toRawPathString(options.cwd);
  const lexCwd = rawCwd ? normalizePathValue(rawCwd, baseCwd) : baseCwd;
  const canonCwd = rawCwd ? (resolveDirCanonical(rawCwd, baseCwd) || lexCwd) : lexCwd;
  return { baseCwd, canonBaseCwd, lexCwd, canonCwd };
}

function isHiddenGlobMatch(item, cwds) {
  let p = '';
  let hasParentOverride = false;
  if (typeof item === 'string') {
    p = item;
  } else if (item && item.name) {
    const name = Buffer.isBuffer(item.name) ? item.name.toString('utf8') : String(item.name);
    const parentOverride = item.parentPath || item.path || '';
    if (parentOverride) {
      hasParentOverride = true;
      p = path.posix.join(parentOverride, name);
    } else {
      p = name;
    }
  }
  if (!p) return false;
  // followLeaf:false means only entries ending in .dockerenv/.containerenv (or containing ..) can match hidden paths.
  if (!isHiddenEntryNameCandidate(p) && (!p.includes('..') || !HAS_DOTDOT_SEG_RE.test(p))) {
    return false;
  }
  // In Node.js fs.glob* with { withFileTypes: true }, dirent.parentPath is relative
  // to process.cwd() (baseCwd), NOT relative to options.cwd.
  const bases = hasParentOverride
    ? [cwds.baseCwd, cwds.canonBaseCwd]
    : [cwds.lexCwd, cwds.canonCwd];
  const seen = new Set();
  for (const base of bases) {
    if (!base || seen.has(base)) continue;
    seen.add(base);
    const lexPath = normalizePathValue(p, base);
    if (lexPath && VIRTUAL_MISSING_PATHS.has(lexPath)) return true;
    if (isVirtualMissingPath(p, { followLeaf: false, baseCwd: base })) return true;
  }
  return false;
}

function filterGlobMatches(matches, options, capturedCwd) {
  if (!Array.isArray(matches)) return matches;
  const cwds = resolveGlobCwds(options, capturedCwd);
  return matches.filter((item) => !isHiddenGlobMatch(item, cwds));
}

function readFromVirtualEntry(entry, buffer, offset, length, position) {
  const byteLen = buffer.byteLength;
  if (!Number.isInteger(offset) || offset < 0 || offset > byteLen) {
    const err = new RangeError(`The value of "offset" is out of range. It must be >= 0 && <= ${byteLen}. Received ${offset}`);
    err.code = 'ERR_OUT_OF_RANGE';
    throw err;
  }
  const maxLen = byteLen - offset;
  if (!Number.isInteger(length) || length < 0 || length > maxLen) {
    const err = new RangeError(`The value of "length" is out of range. It must be >= 0 && <= ${maxLen}. Received ${length}`);
    err.code = 'ERR_OUT_OF_RANGE';
    throw err;
  }
  const useCurPos = position === null || position === undefined || Number(position) < 0;
  const start = useCurPos ? entry.pos : Number(position);
  const avail = Math.max(0, entry.buf.length - start);
  const toCopy = Math.min(length, avail);
  if (toCopy > 0) {
    const dst = Buffer.isBuffer(buffer)
      ? buffer
      : Buffer.from(buffer.buffer, buffer.byteOffset, buffer.byteLength);
    entry.buf.copy(dst, offset, start, start + toCopy);
  }
  if (useCurPos) {
    entry.pos = start + toCopy;
  }
  return toCopy;
}

function normalizeReadArgs(buffer, offsetOrOpts, length, position) {
  if (offsetOrOpts && typeof offsetOrOpts === 'object') {
    const off = offsetOrOpts.offset ?? 0;
    const len = offsetOrOpts.length ?? (buffer.byteLength - off);
    const pos = offsetOrOpts.position ?? null;
    return { offset: off, length: len, position: pos };
  }
  const off = typeof offsetOrOpts === 'number' ? offsetOrOpts : 0;
  const len = typeof length === 'number' ? length : (buffer.byteLength - off);
  const pos = (typeof position === 'number' || typeof position === 'bigint') ? Number(position) : null;
  return { offset: off, length: len, position: pos };
}

function createVirtualReadStream(filePath, fakeData, options) {
  const { Readable } = require('stream');
  const opts = typeof options === 'string' ? { encoding: options } : (options || {});
  const fullBuf = Buffer.from(fakeData, 'utf8');
  const start = typeof opts.start === 'number' && opts.start >= 0 ? opts.start : 0;
  const end = typeof opts.end === 'number' && opts.end >= 0 ? Math.min(opts.end + 1, fullBuf.length) : fullBuf.length;
  const slice = start < end ? fullBuf.subarray(start, end) : Buffer.alloc(0);
  let pushed = false;
  const stream = new Readable({
    read() {
      if (!pushed) {
        pushed = true;
        if (slice.length > 0) {
          this.push(slice);
        }
        this.push(null);
      }
    },
  });
  if (opts.encoding && opts.encoding !== 'buffer') {
    stream.setEncoding(opts.encoding);
  }
  stream.path = filePath;
  stream.bytesRead = slice.length;
  process.nextTick(() => {
    stream.emit('open', -1);
    stream.emit('ready');
  });
  return stream;
}

function wrapVirtualDir(dirPath, dir, capturedCwd, options, preResolvedBase) {
  if (!dir) return dir;
  const cwd = capturedCwd || captureCwdFor(dirPath);
  const base = preResolvedBase || resolveDirCanonical(dirPath, cwd);
  const enc = extractReaddirEncoding(options);
  let parentCache = null;
  const isHiddenEntry = (dirent) => {
    if (!dirent || !dirent.name) return false;
    const name = Buffer.isBuffer(dirent.name)
      ? dirent.name.toString('utf8')
      : decodeEncodedEntryName(String(dirent.name), enc);
    if (!isHiddenEntryNameCandidate(name)) return false;
    const rawParent = dirent.parentPath || dirent.path;
    let parent = base;
    if (rawParent) {
      if (!parentCache) parentCache = new Map();
      if (parentCache.has(rawParent)) {
        parent = parentCache.get(rawParent);
      } else {
        parent = resolveDirCanonical(rawParent, cwd) || base;
        parentCache.set(rawParent, parent);
      }
    }
    const full = canonicalizeVirtualAliases(path.posix.resolve(parent || '/', name), cwd);
    return VIRTUAL_MISSING_PATHS.has(full);
  };
  if (typeof dir.readSync === 'function') {
    const _origReadSync = dir.readSync.bind(dir);
    dir.readSync = () => {
      while (true) {
        const entry = _origReadSync();
        if (!entry || !isHiddenEntry(entry)) return entry;
      }
    };
  }
  if (typeof dir.read === 'function') {
    const _origRead = dir.read.bind(dir);
    dir.read = (cb) => {
      if (typeof cb === 'function') {
        const next = () => {
          _origRead((err, entry) => {
            if (err || !entry || !isHiddenEntry(entry)) return cb(err, entry);
            next();
          });
        };
        next();
        return;
      }
      return (async () => {
        while (true) {
          const entry = await _origRead();
          if (!entry || !isHiddenEntry(entry)) return entry;
        }
      })();
    };
  }
  if (Symbol.asyncIterator in dir) {
    dir[Symbol.asyncIterator] = async function* () {
      try {
        while (true) {
          const entry = await dir.read();
          if (!entry) break;
          yield entry;
        }
      } finally {
        try { await dir.close(); } catch (_) { /* ignore */ }
      }
    };
  }
  return dir;
}

// --- fs.readFileSync / fs.readFile / fs.promises.readFile / FD & FileHandle ---
{
  const _origReadFileSync = fs.readFileSync.bind(fs);
  fs.readFileSync = (pathValue, options) => {
    if (VIRTUAL_FDS.size > 0 && typeof pathValue === 'number' && VIRTUAL_FDS.has(pathValue)) {
      const entry = VIRTUAL_FDS.get(pathValue);
      const remaining = entry.buf.subarray(entry.pos);
      entry.pos = entry.buf.length;
      return fakeResult(options, remaining);
    }
    const openFlag = options && typeof options === 'object' ? options.flag : undefined;
    const res = resolveVirtualOpen(pathValue, openFlag);
    if (res.action === 'error') throw res.err;
    if (res.action === 'virtual') return fakeResult(options, res.data);
    return _origReadFileSync(pathValue, options);
  };

  const _origReadFile = fs.readFile.bind(fs);
  fs.readFile = (pathValue, ...args) => {
    if (VIRTUAL_FDS.size > 0 && typeof pathValue === 'number' && VIRTUAL_FDS.has(pathValue)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        const entry = VIRTUAL_FDS.get(pathValue);
        const remaining = entry.buf.subarray(entry.pos);
        entry.pos = entry.buf.length;
        const opts = args.length > 1 ? args[0] : null;
        process.nextTick(cb, null, fakeResult(opts, remaining));
        return;
      }
    }
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    const opts = args.length > 1 ? args[0] : null;
    const openFlag = opts && typeof opts === 'object' ? opts.flag : undefined;
    const res = resolveVirtualOpen(pathValue, openFlag);
    if (res.action === 'error' && cb) {
      process.nextTick(cb, res.err);
      return;
    }
    if (res.action === 'virtual' && cb) {
      process.nextTick(cb, null, fakeResult(opts, res.data));
      return;
    }
    return _origReadFile(pathValue, ...args);
  };

  const _origReadSync = fs.readSync.bind(fs);
  fs.readSync = (fd, buffer, offsetOrOpts, length, position) => {
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      const entry = VIRTUAL_FDS.get(fd);
      const { offset, length: len, position: pos } = normalizeReadArgs(buffer, offsetOrOpts, length, position);
      return readFromVirtualEntry(entry, buffer, offset, len, pos);
    }
    return _origReadSync(fd, buffer, offsetOrOpts, length, position);
  };

  const _rawReadFn = fs.read;
  const _origRead = fs.read.bind(fs);
  fs.read = copyFnSymbols(_rawReadFn, (fd, ...args) => {
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        const entry = VIRTUAL_FDS.get(fd);
        let buffer;
        let offset = 0;
        let len;
        let pos = null;
        if (args.length === 1) {
          buffer = Buffer.alloc(16384);
          len = buffer.byteLength;
        } else if (args.length === 2 && args[0] && typeof args[0] === 'object' && !ArrayBuffer.isView(args[0])) {
          const opts = args[0];
          buffer = opts.buffer || Buffer.alloc(16384);
          offset = opts.offset ?? 0;
          len = opts.length ?? (buffer.byteLength - offset);
          pos = opts.position ?? null;
        } else {
          buffer = args[0];
          const norm = normalizeReadArgs(buffer, args[1], args[2], args[3]);
          offset = norm.offset;
          len = norm.length;
          pos = norm.position;
        }
        const bytesRead = readFromVirtualEntry(entry, buffer, offset, len, pos);
        process.nextTick(cb, null, bytesRead, buffer);
        return;
      }
    }
    return _origRead(fd, ...args);
  });

  if (typeof fs.readvSync === 'function') {
    const _origReadvSync = fs.readvSync.bind(fs);
    fs.readvSync = (fd, buffers, position) => {
      if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
        return readvFromVirtualEntry(VIRTUAL_FDS.get(fd), buffers, position);
      }
      return _origReadvSync(fd, buffers, position);
    };
  }

  if (typeof fs.readv === 'function') {
    const _rawReadvFn = fs.readv;
    const _origReadv = fs.readv.bind(fs);
    fs.readv = copyFnSymbols(_rawReadvFn, (fd, buffers, ...args) => {
      if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
        if (cb) {
          const pos = args.length >= 2 ? args[0] : null;
          const bytesRead = readvFromVirtualEntry(VIRTUAL_FDS.get(fd), buffers, pos);
          process.nextTick(cb, null, bytesRead, buffers);
          return;
        }
      }
      return _origReadv(fd, buffers, ...args);
    });
  }

  const _origFstatSync = fs.fstatSync.bind(fs);
  fs.fstatSync = (fd, options) => {
    const st = _origFstatSync(fd, options);
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      return adjustVirtualStatSize(st, VIRTUAL_FDS.get(fd).buf.length);
    }
    return st;
  };

  const _origFstat = fs.fstat.bind(fs);
  fs.fstat = (fd, ...args) => {
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        const byteLen = VIRTUAL_FDS.get(fd).buf.length;
        args[args.length - 1] = (err, st) => cb(err, err ? st : adjustVirtualStatSize(st, byteLen));
      }
    }
    return _origFstat(fd, ...args);
  };

  const _origCloseSync = fs.closeSync.bind(fs);
  fs.closeSync = (fd) => {
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number') VIRTUAL_FDS.delete(fd);
    return _origCloseSync(fd);
  };

  const _origClose = fs.close.bind(fs);
  fs.close = (fd, ...args) => {
    if (VIRTUAL_FDS.size > 0 && typeof fd === 'number') VIRTUAL_FDS.delete(fd);
    return _origClose(fd, ...args);
  };

  // Patch fs.promises.readFile (used by modern Node.js code)
  try {
    const fsp = require('fs').promises || require('fs/promises');
    if (fsp && fsp.readFile) {
      const _origPromiseReadFile = fsp.readFile.bind(fsp);
      fsp.readFile = (pathValue, options) => {
        if (pathValue && typeof pathValue === 'object' && pathValue[VIRTUAL_HANDLE_SYM]) {
          return pathValue.readFile(options);
        }
        const openFlag = options && typeof options === 'object' ? options.flag : undefined;
        const res = resolveVirtualOpen(pathValue, openFlag);
        if (res.action === 'error') {
          return Promise.reject(res.err);
        }
        if (res.action === 'virtual') {
          return Promise.resolve(fakeResult(options, res.data));
        }
        return _origPromiseReadFile(pathValue, options);
      };
    }
  } catch (_) { /* fs/promises not available on older Node */ }
}

// --- fs.exists/access/stat/lstat/realpath/open/opendir/glob for hidden traces ---
{
  const _origExistsSync = fs.existsSync.bind(fs);
  fs.existsSync = (pathValue) => {
    const raw = toRawPathString(pathValue);
    if (raw) {
      const fast = tryFastPlainPathFollow(raw);
      if (fast) return fast.exists;
    }
    const info = classifyPath(pathValue, { followLeaf: true });
    if (info.isMissing) return false;
    if (_origExistsSync(pathValue)) return true;
    return info.staticData !== null;
  };

  if (typeof fs.exists === 'function') {
    const _origExists = fs.exists.bind(fs);
    const wrappedExists = (pathValue, cb) => {
      const raw = toRawPathString(pathValue);
      if (raw) {
        const fast = tryFastPlainPathFollow(raw);
        if (fast) {
          if (typeof cb === 'function') process.nextTick(cb, fast.exists);
          return;
        }
      }
      const info = classifyPath(pathValue, { followLeaf: true });
      if (info.isMissing) {
        if (typeof cb === 'function') process.nextTick(cb, false);
        return;
      }
      if (typeof cb !== 'function') return _origExists(pathValue, cb);
      return _origExists(pathValue, (exists) => {
        if (exists) return cb(true);
        cb(info.staticData !== null);
      });
    };
    Object.defineProperty(wrappedExists, util.promisify.custom, {
      value: (pathValue) => new Promise((resolve) => wrappedExists(pathValue, resolve)),
      configurable: true,
    });
    fs.exists = wrappedExists;
  }

  const _origAccessSync = fs.accessSync.bind(fs);
  fs.accessSync = (pathValue, mode) => {
    const raw = toRawPathString(pathValue);
    if (raw) {
      const fast = tryFastPlainPathFollow(raw);
      if (fast) return _origAccessSync(pathValue, mode);
    }
    const info = classifyPath(pathValue, { followLeaf: true });
    if (info.isMissing) throw notFoundError(normalizePathValue(pathValue), 'access');
    try {
      return _origAccessSync(pathValue, mode);
    } catch (err) {
      if (err && err.code === 'ENOENT' && info.staticData !== null) {
        if (typeof mode === 'number' && (mode & (_W_OK | _X_OK))) {
          throw accessDeniedError(normalizePathValue(pathValue), 'access');
        }
        return;
      }
      throw err;
    }
  };

  const _origStatSync = fs.statSync.bind(fs);
  fs.statSync = (pathValue, options) => {
    const raw = toRawPathString(pathValue);
    if (raw) {
      const fast = tryFastPlainPathFollow(raw, options);
      if (fast) {
        if (fast.exists) return fast.stat;
        if (options && options.throwIfNoEntry === false) return undefined;
        return _origStatSync(pathValue, options);
      }
    }
    const info = classifyPath(pathValue, { followLeaf: true });
    if (info.isMissing) {
      if (options && options.throwIfNoEntry === false) return undefined;
      throw notFoundError(normalizePathValue(pathValue), 'stat');
    }
    try {
      const st = _origStatSync(pathValue, options);
      if (st === undefined) {
        if (info.staticData !== null) {
          const synth = buildSyntheticVirtualStat(info.staticData, options);
          if (synth) return synth;
        }
        return undefined;
      }
      if (info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
        const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
        try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
      }
      return st;
    } catch (err) {
      if (err && err.code === 'ENOENT' && info.staticData !== null) {
        const synth = buildSyntheticVirtualStat(info.staticData, options);
        if (synth) return synth;
      }
      throw err;
    }
  };

  const _origLstatSync = fs.lstatSync.bind(fs);
  fs.lstatSync = (pathValue, options) => {
    const raw = toRawPathString(pathValue);
    if (raw && isPlainNonSpecialNoFollow(raw, true)) {
      try {
        return _origLstatSync(pathValue, options);
      } catch (err) {
        if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false })) {
          if (options && options.throwIfNoEntry === false) return undefined;
          throw notFoundError(normalizePathValue(pathValue), 'lstat');
        }
        throw err;
      }
    }
    const info = classifyPath(pathValue, { followLeaf: false });
    if (info.isMissing) {
      if (options && options.throwIfNoEntry === false) return undefined;
      throw notFoundError(normalizePathValue(pathValue), 'lstat');
    }
    try {
      const st = _origLstatSync(pathValue, options);
      if (st === undefined) {
        if (info.staticData !== null) {
          const synth = buildSyntheticVirtualStat(info.staticData, options);
          if (synth) return synth;
        }
        return undefined;
      }
      if (info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
        const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
        try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
      }
      return st;
    } catch (err) {
      if (err && err.code === 'ENOENT' && info.staticData !== null) {
        const synth = buildSyntheticVirtualStat(info.staticData, options);
        if (synth) return synth;
      }
      throw err;
    }
  };

  const _origReaddirSync = fs.readdirSync.bind(fs);
  fs.readdirSync = (pathValue, options) => {
    const capturedCwd = captureCwdFor(pathValue);
    return filterReaddirEntries(pathValue, _origReaddirSync(pathValue, options), capturedCwd, options);
  };

  const _origReaddir = fs.readdir.bind(fs);
  fs.readdir = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (!cb) return _origReaddir(pathValue, ...args);
    const opts = args.length >= 2 ? args[0] : undefined;
    const capturedCwd = captureCwdFor(pathValue);
    const wrapped = (err, files) => cb(err, err ? files : filterReaddirEntries(pathValue, files, capturedCwd, opts));
    args[args.length - 1] = wrapped;
    return _origReaddir(pathValue, ...args);
  };

  if (typeof fs.opendirSync === 'function') {
    const _origOpendirSync = fs.opendirSync.bind(fs);
    fs.opendirSync = (pathValue, options) => {
      const capturedCwd = captureCwdFor(pathValue);
      return wrapVirtualDir(pathValue, _origOpendirSync(pathValue, options), capturedCwd, options);
    };
  }
  if (typeof fs.opendir === 'function') {
    const _origOpendir = fs.opendir.bind(fs);
    fs.opendir = (pathValue, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (!cb) return _origOpendir(pathValue, ...args);
      const opts = args.length >= 2 ? args[0] : undefined;
      const capturedCwd = captureCwdFor(pathValue);
      const preBase = resolveDirCanonical(pathValue, capturedCwd);
      args[args.length - 1] = (err, dir) => cb(err, err ? dir : wrapVirtualDir(pathValue, dir, capturedCwd, opts, preBase));
      return _origOpendir(pathValue, ...args);
    };
  }

  if (typeof fs.globSync === 'function') {
    const _origGlobSync = fs.globSync.bind(fs);
    fs.globSync = (pattern, options) => {
      const capturedCwd = safeCwd();
      return filterGlobMatches(_origGlobSync(pattern, options), options, capturedCwd);
    };
  }

  if (typeof fs.glob === 'function') {
    const _rawGlobFn = fs.glob;
    const _origGlob = fs.glob.bind(fs);
    fs.glob = copyFnSymbols(_rawGlobFn, (pattern, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (!cb) return _origGlob(pattern, ...args);
      const opts = args.length >= 2 ? args[0] : undefined;
      const capturedCwd = safeCwd();
      args[args.length - 1] = (err, matches) => cb(err, err ? matches : filterGlobMatches(matches, opts, capturedCwd));
      return _origGlob(pattern, ...args);
    });
  }

  if (typeof fs.openAsBlob === 'function') {
    const _origOpenAsBlob = fs.openAsBlob.bind(fs);
    fs.openAsBlob = (pathValue, options) => {
      if (isVirtualMissingPath(pathValue)) {
        return Promise.reject(openAsBlobNotFoundError());
      }
      const fakeData = getVirtualFile(pathValue);
      if (fakeData !== null) {
        const BlobCtor = typeof Blob === 'function' ? Blob : require('buffer').Blob;
        const blobOpts = options && typeof options === 'object' && options.type !== undefined
          ? { type: String(options.type) }
          : undefined;
        return Promise.resolve(new BlobCtor([Buffer.from(fakeData, 'utf8')], blobOpts));
      }
      return _origOpenAsBlob(pathValue, options);
    };
  }

  if (typeof fs.readlinkSync === 'function') {
    const _origReadlinkSync = fs.readlinkSync.bind(fs);
    fs.readlinkSync = (pathValue, options) => {
      const raw = toRawPathString(pathValue);
      if (raw && isPlainNonSpecialNoFollow(raw, false)) {
        try {
          return _origReadlinkSync(pathValue, options);
        } catch (err) {
          if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false })) {
            throw notFoundError(normalizePathValue(pathValue), 'readlink');
          }
          throw err;
        }
      }
      if (isVirtualMissingPath(pathValue, { followLeaf: false })) throw notFoundError(normalizePathValue(pathValue), 'readlink');
      return _origReadlinkSync(pathValue, options);
    };
  }
  if (typeof fs.readlink === 'function') {
    const _origReadlink = fs.readlink.bind(fs);
    fs.readlink = (pathValue, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      const raw = toRawPathString(pathValue);
      if (raw && isPlainNonSpecialNoFollow(raw, false)) {
        if (cb) {
          const capturedCwd = captureCwdFor(pathValue);
          args[args.length - 1] = (err, ...rest) => {
            if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false, baseCwd: capturedCwd })) {
              return cb(notFoundError(normalizePathValue(pathValue, capturedCwd), 'readlink'));
            }
            return cb(err, ...rest);
          };
        }
        return _origReadlink(pathValue, ...args);
      }
      if (isVirtualMissingPath(pathValue, { followLeaf: false })) {
        if (cb) {
          process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'readlink'));
          return;
        }
      }
      return _origReadlink(pathValue, ...args);
    };
  }

  if (typeof fs.statfsSync === 'function') {
    const _origStatfsSync = fs.statfsSync.bind(fs);
    fs.statfsSync = (pathValue, options) => {
      if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'statfs');
      return _origStatfsSync(pathValue, options);
    };
  }
  if (typeof fs.statfs === 'function') {
    const _origStatfs = fs.statfs.bind(fs);
    fs.statfs = (pathValue, ...args) => {
      if (isVirtualMissingPath(pathValue)) {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
        if (cb) {
          process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'statfs'));
          return;
        }
      }
      return _origStatfs(pathValue, ...args);
    };
  }

  const _origWriteFileSync = fs.writeFileSync.bind(fs);
  const _origWriteFile = fs.writeFile.bind(fs);
  const _copyfileExcl = (fs.constants && typeof fs.constants.COPYFILE_EXCL === 'number') ? fs.constants.COPYFILE_EXCL : 1;

  fs.writeFileSync = (file, data, options) => {
    if (typeof file !== 'number') {
      const raw = toRawPathString(file);
      if (raw && isPlainNonSpecialNoFollow(raw, false)) {
        try {
          return _origWriteFileSync(file, data, options);
        } catch (err) {
          if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false })) {
            throw accessDeniedError(normalizePathValue(file), 'open');
          }
          throw err;
        }
      }
      if (isVirtualMissingPath(file, { followLeaf: false })) {
        throw accessDeniedError(normalizePathValue(file), 'open');
      }
    }
    return _origWriteFileSync(file, data, options);
  };
  fs.writeFile = copyFnSymbols(fs.writeFile, (file, data, ...args) => {
    if (typeof file !== 'number') {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      const raw = toRawPathString(file);
      if (raw && isPlainNonSpecialNoFollow(raw, false)) {
        if (cb) {
          const capturedCwd = captureCwdFor(file);
          args[args.length - 1] = (err, ...rest) => {
            if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false, baseCwd: capturedCwd })) {
              return cb(accessDeniedError(normalizePathValue(file, capturedCwd), 'open'));
            }
            return cb(err, ...rest);
          };
        }
        return _origWriteFile(file, data, ...args);
      }
      if (isVirtualMissingPath(file, { followLeaf: false }) && cb) {
        process.nextTick(cb, accessDeniedError(normalizePathValue(file), 'open'));
        return;
      }
    }
    return _origWriteFile(file, data, ...args);
  });

  if (typeof fs.appendFileSync === 'function') {
    const _origAppendFileSync = fs.appendFileSync.bind(fs);
    fs.appendFileSync = (file, data, options) => {
      if (typeof file !== 'number') {
        const raw = toRawPathString(file);
        if (raw && isPlainNonSpecialNoFollow(raw, false)) {
          try {
            return _origAppendFileSync(file, data, options);
          } catch (err) {
            if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false })) {
              throw accessDeniedError(normalizePathValue(file), 'open');
            }
            throw err;
          }
        }
        if (isVirtualMissingPath(file, { followLeaf: false })) {
          throw accessDeniedError(normalizePathValue(file), 'open');
        }
      }
      return _origAppendFileSync(file, data, options);
    };
  }
  if (typeof fs.appendFile === 'function') {
    const _origAppendFile = fs.appendFile.bind(fs);
    fs.appendFile = copyFnSymbols(fs.appendFile, (file, data, ...args) => {
      if (typeof file !== 'number') {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
        const raw = toRawPathString(file);
        if (raw && isPlainNonSpecialNoFollow(raw, false)) {
          if (cb) {
            const capturedCwd = captureCwdFor(file);
            args[args.length - 1] = (err, ...rest) => {
              if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false, baseCwd: capturedCwd })) {
                return cb(accessDeniedError(normalizePathValue(file, capturedCwd), 'open'));
              }
              return cb(err, ...rest);
            };
          }
          return _origAppendFile(file, data, ...args);
        }
        if (isVirtualMissingPath(file, { followLeaf: false }) && cb) {
          process.nextTick(cb, accessDeniedError(normalizePathValue(file), 'open'));
          return;
        }
      }
      return _origAppendFile(file, data, ...args);
    });
  }

  for (const [syncName, asyncName, syscall, followLeaf] of [
    ['chmodSync', 'chmod', 'chmod', true],
    ['chownSync', 'chown', 'chown', true],
    ['lchownSync', 'lchown', 'lchown', false],
    ['utimesSync', 'utimes', 'utime', true],
    ['lutimesSync', 'lutimes', 'lutime', false],
    ['truncateSync', 'truncate', 'open', true],
  ]) {
    if (typeof fs[syncName] === 'function') {
      const _origSync = fs[syncName].bind(fs);
      fs[syncName] = (pathValue, ...rest) => {
        if (isVirtualMissingPath(pathValue, { followLeaf })) {
          throw notFoundError(normalizePathValue(pathValue), syscall);
        }
        return _origSync(pathValue, ...rest);
      };
    }
    if (typeof fs[asyncName] === 'function') {
      const _origAsync = fs[asyncName].bind(fs);
      fs[asyncName] = copyFnSymbols(fs[asyncName], (pathValue, ...args) => {
        if (isVirtualMissingPath(pathValue, { followLeaf })) {
          const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
          if (cb) {
            process.nextTick(cb, notFoundError(normalizePathValue(pathValue), syscall));
            return;
          }
        }
        return _origAsync(pathValue, ...args);
      });
    }
  }

  for (const [syncName, asyncName, syscall] of [
    ['linkSync', 'link', 'link'],
    ['renameSync', 'rename', 'rename'],
  ]) {
    if (typeof fs[syncName] === 'function') {
      const _origSync = fs[syncName].bind(fs);
      fs[syncName] = (srcPath, destPath) => {
        const rawSrc = toRawPathString(srcPath);
        const rawDest = toRawPathString(destPath);
        if (rawSrc && rawDest && isPlainNonSpecialNoFollow(rawSrc, false) && isPlainNonSpecialNoFollow(rawDest, false)) {
          try {
            return _origSync(srcPath, destPath);
          } catch (err) {
            if (err && err.code === 'ENOTDIR') {
              if (isVirtualMissingPath(srcPath, { followLeaf: false })) {
                throw notFoundError(normalizePathValue(srcPath), syscall);
              }
              if (isVirtualMissingPath(destPath, { followLeaf: false })) {
                throw accessDeniedError(normalizePathValue(destPath), syscall);
              }
            }
            throw err;
          }
        }
        if (isVirtualMissingPath(srcPath, { followLeaf: false })) {
          throw notFoundError(normalizePathValue(srcPath), syscall);
        }
        if (isVirtualMissingPath(destPath, { followLeaf: false })) {
          throw accessDeniedError(normalizePathValue(destPath), syscall);
        }
        return _origSync(srcPath, destPath);
      };
    }
    if (typeof fs[asyncName] === 'function') {
      const _origAsync = fs[asyncName].bind(fs);
      fs[asyncName] = copyFnSymbols(fs[asyncName], (srcPath, destPath, ...args) => {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
        const rawSrc = toRawPathString(srcPath);
        const rawDest = toRawPathString(destPath);
        if (rawSrc && rawDest && isPlainNonSpecialNoFollow(rawSrc, false) && isPlainNonSpecialNoFollow(rawDest, false)) {
          if (cb) {
            const cwdSrc = captureCwdFor(srcPath);
            const cwdDest = captureCwdFor(destPath);
            args[args.length - 1] = (err, ...rest) => {
              if (err && err.code === 'ENOTDIR') {
                if (isVirtualMissingPath(srcPath, { followLeaf: false, baseCwd: cwdSrc })) {
                  return cb(notFoundError(normalizePathValue(srcPath, cwdSrc), syscall));
                }
                if (isVirtualMissingPath(destPath, { followLeaf: false, baseCwd: cwdDest })) {
                  return cb(accessDeniedError(normalizePathValue(destPath, cwdDest), syscall));
                }
              }
              return cb(err, ...rest);
            };
          }
          return _origAsync(srcPath, destPath, ...args);
        }
        if (cb) {
          if (isVirtualMissingPath(srcPath, { followLeaf: false })) {
            process.nextTick(cb, notFoundError(normalizePathValue(srcPath), syscall));
            return;
          }
          if (isVirtualMissingPath(destPath, { followLeaf: false })) {
            process.nextTick(cb, accessDeniedError(normalizePathValue(destPath), syscall));
            return;
          }
        }
        return _origAsync(srcPath, destPath, ...args);
      });
    }
  }

  if (typeof fs.copyFileSync === 'function') {
    const _origCopyFileSync = fs.copyFileSync.bind(fs);
    fs.copyFileSync = (src, dest, mode) => {
      if (isVirtualMissingPath(src)) throw notFoundError(normalizePathValue(src), 'copyfile');
      if (isVirtualMissingPath(dest, { followLeaf: false })) throw accessDeniedError(normalizePathValue(dest), 'copyfile');
      const fakeData = getVirtualFile(src);
      if (fakeData !== null) {
        const flag = (typeof mode === 'number' && (mode & _copyfileExcl)) ? 'wx' : 'w';
        _origWriteFileSync(dest, Buffer.from(fakeData, 'utf8'), { flag });
        return;
      }
      return _origCopyFileSync(src, dest, mode);
    };
  }
  if (typeof fs.copyFile === 'function') {
    const _origCopyFile = fs.copyFile.bind(fs);
    fs.copyFile = (src, dest, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (isVirtualMissingPath(src) && cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(src), 'copyfile'));
        return;
      }
      if (isVirtualMissingPath(dest, { followLeaf: false }) && cb) {
        process.nextTick(cb, accessDeniedError(normalizePathValue(dest), 'copyfile'));
        return;
      }
      const fakeData = getVirtualFile(src);
      if (fakeData !== null && cb) {
        const mode = args.length >= 2 ? args[0] : 0;
        const flag = (typeof mode === 'number' && (mode & _copyfileExcl)) ? 'wx' : 'w';
        _origWriteFile(dest, Buffer.from(fakeData, 'utf8'), { flag }, cb);
        return;
      }
      return _origCopyFile(src, dest, ...args);
    };
  }

  const ensureDestParentDirSync = (dest) => {
    const destStr = toRawPathString(dest);
    if (!destStr) return;
    const parent = path.dirname(destStr);
    if (parent && parent !== '.' && parent !== '/') {
      _rawMkdirSync(parent, { recursive: true });
    }
  };

  if (typeof fs.cpSync === 'function') {
    const _origCpSync = fs.cpSync.bind(fs);
    fs.cpSync = (src, dest, options) => {
      if (isVirtualMissingPath(src)) throw notFoundError(normalizePathValue(src), 'stat');
      if (isVirtualMissingPath(dest, { followLeaf: false })) throw accessDeniedError(normalizePathValue(dest), 'open');
      const fakeData = getVirtualFile(src);
      if (fakeData !== null) {
        const opts = options && typeof options === 'object' ? options : {};
        if (typeof opts.filter === 'function' && !opts.filter(src, dest)) {
          return;
        }
        if (opts.force === false) {
          if (_rawExistsSync(dest)) {
            if (opts.errorOnExist) {
              const err = new Error(`ERR_FS_CP_EEXIST: ${dest} already exists`);
              err.code = 'ERR_FS_CP_EEXIST';
              throw err;
            }
            return;
          }
        }
        ensureDestParentDirSync(dest);
        _origWriteFileSync(dest, Buffer.from(fakeData, 'utf8'));
        return;
      }
      return _origCpSync(src, dest, options);
    };
  }
  if (typeof fs.cp === 'function') {
    const _origCp = fs.cp.bind(fs);
    fs.cp = (src, dest, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (isVirtualMissingPath(src) && cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(src), 'stat'));
        return;
      }
      if (isVirtualMissingPath(dest, { followLeaf: false }) && cb) {
        process.nextTick(cb, accessDeniedError(normalizePathValue(dest), 'open'));
        return;
      }
      const fakeData = getVirtualFile(src);
      if (fakeData !== null && cb) {
        const opts = args.length >= 2 && args[0] && typeof args[0] === 'object' ? args[0] : {};
        const runCopy = () => {
          if (opts.force === false && _rawExistsSync(dest)) {
            if (opts.errorOnExist) {
              const err = new Error(`ERR_FS_CP_EEXIST: ${dest} already exists`);
              err.code = 'ERR_FS_CP_EEXIST';
              process.nextTick(cb, err);
              return;
            }
            process.nextTick(cb, null);
            return;
          }
          try {
            ensureDestParentDirSync(dest);
          } catch (mkdirErr) {
            process.nextTick(cb, mkdirErr);
            return;
          }
          _origWriteFile(dest, Buffer.from(fakeData, 'utf8'), cb);
        };
        if (typeof opts.filter === 'function') {
          Promise.resolve().then(() => opts.filter(src, dest)).then(
            (allow) => {
              if (!allow) {
                cb(null);
                return;
              }
              runCopy();
            },
            (filterErr) => cb(filterErr)
          );
          return;
        }
        runCopy();
        return;
      }
      return _origCp(src, dest, ...args);
    };
  }

  if (typeof fs.watch === 'function') {
    const _origWatch = fs.watch.bind(fs);
    fs.watch = (filename, ...args) => {
      if (isVirtualMissingPath(filename)) throw notFoundError(normalizePathValue(filename), 'watch');
      return _origWatch(filename, ...args);
    };
  }

  const HIDDEN_WATCH_SENTINEL = '/proc/.cac-hidden-nonexistent-sentinel';
  if (typeof fs.watchFile === 'function') {
    const _rawWatchFileFn = fs.watchFile;
    const _origWatchFile = fs.watchFile.bind(fs);
    fs.watchFile = copyFnSymbols(_rawWatchFileFn, (filename, ...args) => {
      if (isVirtualMissingPath(filename)) {
        return _origWatchFile(HIDDEN_WATCH_SENTINEL, ...args);
      }
      return _origWatchFile(filename, ...args);
    });
  }
  if (typeof fs.unwatchFile === 'function') {
    const _rawUnwatchFileFn = fs.unwatchFile;
    const _origUnwatchFile = fs.unwatchFile.bind(fs);
    fs.unwatchFile = copyFnSymbols(_rawUnwatchFileFn, (filename, ...args) => {
      if (isVirtualMissingPath(filename)) {
        return _origUnwatchFile(HIDDEN_WATCH_SENTINEL, ...args);
      }
      return _origUnwatchFile(filename, ...args);
    });
  }

  const _origRealpathSyncNative = typeof fs.realpathSync.native === 'function'
    ? fs.realpathSync.native.bind(fs.realpathSync)
    : null;
  const _origRealpathSync = fs.realpathSync.bind(fs);
  fs.realpathSync = (pathValue, options) => {
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'lstat');
    return _origRealpathSync(pathValue, options);
  };
  if (_origRealpathSyncNative) {
    fs.realpathSync.native = (pathValue, options) => {
      if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'lstat');
      return _origRealpathSyncNative(pathValue, options);
    };
  }

  const _origRealpathNative = typeof fs.realpath.native === 'function'
    ? fs.realpath.native.bind(fs.realpath)
    : null;
  const _origRealpath = fs.realpath.bind(fs);
  fs.realpath = (pathValue, ...args) => {
    if (isVirtualMissingPath(pathValue)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'lstat'));
        return;
      }
    }
    return _origRealpath(pathValue, ...args);
  };
  if (_origRealpathNative) {
    fs.realpath.native = (pathValue, ...args) => {
      if (isVirtualMissingPath(pathValue)) {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
        if (cb) {
          process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'lstat'));
          return;
        }
      }
      return _origRealpathNative(pathValue, ...args);
    };
  }

  const _origOpenSync = fs.openSync.bind(fs);
  fs.openSync = (pathValue, ...args) => {
    const flags = args.length >= 1 ? args[0] : 'r';
    const res = resolveVirtualOpen(pathValue, flags);
    if (res.action === 'error') throw res.err;
    if (res.action === 'virtual') {
      const fd = _origOpenSync('/dev/null', 'r');
      VIRTUAL_FDS.set(fd, {
        buf: Buffer.from(res.data, 'utf8'),
        pos: 0,
        filePath: res.filePath,
      });
      return fd;
    }
    const fd = _origOpenSync(pathValue, ...args);
    if (typeof fd === 'number') VIRTUAL_FDS.delete(fd);
    return fd;
  };

  const _origOpen = fs.open.bind(fs);
  fs.open = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    const flags = args.length >= 2 ? args[0] : 'r';
    const res = resolveVirtualOpen(pathValue, flags);
    if (res.action === 'error' && cb) {
      process.nextTick(cb, res.err);
      return;
    }
    if (res.action === 'virtual' && cb) {
      return _origOpen('/dev/null', 'r', (err, fd) => {
        if (!err && typeof fd === 'number') {
          VIRTUAL_FDS.set(fd, {
            buf: Buffer.from(res.data, 'utf8'),
            pos: 0,
            filePath: res.filePath,
          });
        }
        cb(err, fd);
      });
    }
    if (cb) {
      args[args.length - 1] = (err, fd) => {
        if (!err && typeof fd === 'number') VIRTUAL_FDS.delete(fd);
        cb(err, fd);
      };
    }
    return _origOpen(pathValue, ...args);
  };

  const _origCreateReadStream = fs.createReadStream.bind(fs);
  fs.createReadStream = (pathValue, options) => {
    const hasExplicitFd = Boolean(options && typeof options === 'object' && options.fd !== undefined && options.fd !== null);
    if (!hasExplicitFd) {
      const openFlags = options && typeof options === 'object' ? options.flags : undefined;
      const res = resolveVirtualOpen(pathValue, openFlags);
      if (res.action === 'error') {
        const { Readable } = require('stream');
        const stream = new Readable({ read() {} });
        stream.path = res.filePath;
        process.nextTick(() => stream.destroy(res.err));
        return stream;
      }
      if (res.action === 'virtual') {
        return createVirtualReadStream(res.filePath, res.data, options);
      }
    }
    return _origCreateReadStream(pathValue, options);
  };

  const _origAccess = fs.access.bind(fs);
  fs.access = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (isVirtualMissingPath(pathValue)) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'access'));
        return;
      }
    }
    if (cb) {
      const mode = args.length >= 2 ? args[0] : undefined;
      args[args.length - 1] = (err) => {
        if (err && err.code === 'ENOENT' && getStaticVirtualFile(pathValue) !== null) {
          if (typeof mode === 'number' && (mode & (_W_OK | _X_OK))) {
            return cb(accessDeniedError(normalizePathValue(pathValue), 'access'));
          }
          return cb(null);
        }
        return cb(err);
      };
    }
    return _origAccess(pathValue, ...args);
  };

  const _origStat = fs.stat.bind(fs);
  fs.stat = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    const raw = toRawPathString(pathValue);
    if (raw) {
      const fast = tryFastPlainPathFollow(raw);
      if (fast) return _origStat(pathValue, ...args);
    }
    const capturedCwd = captureCwdFor(pathValue);
    const info = classifyPath(pathValue, { followLeaf: true, baseCwd: capturedCwd });
    if (info.isMissing) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue, capturedCwd), 'stat'));
        return;
      }
    }
    if (cb) {
      const opts = args.length >= 2 ? args[0] : undefined;
      args[args.length - 1] = (err, st) => {
        if (err && err.code === 'ENOENT' && info.staticData !== null) {
          const synth = buildSyntheticVirtualStat(info.staticData, opts);
          if (synth) return cb(null, synth);
        }
        if (!err && st && info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
          const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
          try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
        }
        return cb(err, st);
      };
    }
    return _origStat(pathValue, ...args);
  };

  const _origLstat = fs.lstat.bind(fs);
  fs.lstat = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    const raw = toRawPathString(pathValue);
    if (raw && isPlainNonSpecialNoFollow(raw, true)) {
      if (cb) {
        args[args.length - 1] = (err, st) => {
          if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false })) {
            return cb(notFoundError(normalizePathValue(pathValue), 'lstat'));
          }
          return cb(err, st);
        };
      }
      return _origLstat(pathValue, ...args);
    }
    const capturedCwd = captureCwdFor(pathValue);
    const info = classifyPath(pathValue, { followLeaf: false, baseCwd: capturedCwd });
    if (info.isMissing) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue, capturedCwd), 'lstat'));
        return;
      }
    }
    if (cb) {
      const opts = args.length >= 2 ? args[0] : undefined;
      args[args.length - 1] = (err, st) => {
        if (err && err.code === 'ENOENT' && info.staticData !== null) {
          const synth = buildSyntheticVirtualStat(info.staticData, opts);
          if (synth) return cb(null, synth);
        }
        if (!err && st && info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
          const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
          try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
        }
        return cb(err, st);
      };
    }
    return _origLstat(pathValue, ...args);
  };

  try {
    const fsp = require('fs').promises || require('fs/promises');
    if (fsp) {
      const _origLstatPromise = fsp.lstat?.bind(fsp);
      const _origAccessPromise = fsp.access?.bind(fsp);
      if (_origAccessPromise) {
        fsp.access = (pathValue, mode) => {
          const raw = toRawPathString(pathValue);
          if (raw && _origLstatPromise && isPlainNonSpecialNoFollow(raw, true)) {
            return _origLstatPromise(pathValue).then(
              (st) => {
                if (st && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
                  return _origAccessPromise(pathValue, mode);
                }
                const info = classifyPath(pathValue, { followLeaf: true });
                if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'access'));
                return _origAccessPromise(pathValue, mode).catch((err) => {
                  if (err && err.code === 'ENOENT' && info.staticData !== null) {
                    if (typeof mode === 'number' && (mode & (_W_OK | _X_OK))) {
                      throw accessDeniedError(normalizePathValue(pathValue), 'access');
                    }
                    return;
                  }
                  throw err;
                });
              },
              (err) => {
                if (err && err.code === 'ENOENT') {
                  return _origAccessPromise(pathValue, mode);
                }
                const info = classifyPath(pathValue, { followLeaf: true });
                if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'access'));
                return _origAccessPromise(pathValue, mode);
              }
            );
          }
          const info = classifyPath(pathValue, { followLeaf: true });
          if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'access'));
          return _origAccessPromise(pathValue, mode).catch((err) => {
            if (err && err.code === 'ENOENT' && info.staticData !== null) {
              if (typeof mode === 'number' && (mode & (_W_OK | _X_OK))) {
                throw accessDeniedError(normalizePathValue(pathValue), 'access');
              }
              return;
            }
            throw err;
          });
        };
      }
      const _origStatPromise = fsp.stat?.bind(fsp);
      if (_origStatPromise) {
        fsp.stat = (pathValue, options) => {
          const capturedCwd = captureCwdFor(pathValue);
          const raw = toRawPathString(pathValue);
          if (raw && _origLstatPromise && isPlainNonSpecialNoFollow(raw, true)) {
            // Non-blocking single-syscall fast path: ordinary non-symlink files return directly
            // from async lstat without blocking the event loop or issuing a second stat syscall.
            return _origLstatPromise(pathValue, options).then(
              (st) => {
                if (st && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
                  return st;
                }
                const info = classifyPath(pathValue, { followLeaf: true, baseCwd: capturedCwd });
                if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue, capturedCwd), 'stat'));
                return _origStatPromise(pathValue, options).then(
                  (targetSt) => {
                    if (targetSt && info.virtualData !== null && !(typeof targetSt.isSymbolicLink === 'function' && targetSt.isSymbolicLink())) {
                      const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
                      try { targetSt.size = typeof targetSt.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
                    }
                    return targetSt;
                  },
                  (err) => {
                    if (err && err.code === 'ENOENT' && info.staticData !== null) {
                      const synth = buildSyntheticVirtualStat(info.staticData, options);
                      if (synth) return synth;
                    }
                    throw err;
                  }
                );
              },
              (err) => {
                if (err && err.code === 'ENOENT') {
                  return _origStatPromise(pathValue, options);
                }
                const info = classifyPath(pathValue, { followLeaf: true, baseCwd: capturedCwd });
                if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue, capturedCwd), 'stat'));
                return _origStatPromise(pathValue, options);
              }
            );
          }
          const info = classifyPath(pathValue, { followLeaf: true, baseCwd: capturedCwd });
          if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue, capturedCwd), 'stat'));
          return _origStatPromise(pathValue, options).then(
            (st) => {
              if (st && info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
                const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
                try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
              }
              return st;
            },
            (err) => {
              if (err && err.code === 'ENOENT' && info.staticData !== null) {
                const synth = buildSyntheticVirtualStat(info.staticData, options);
                if (synth) return synth;
              }
              throw err;
            }
          );
        };
      }
      if (_origLstatPromise) {
        fsp.lstat = (pathValue, options) => {
          const raw = toRawPathString(pathValue);
          if (raw && isPlainNonSpecialNoFollow(raw, true)) {
            return _origLstatPromise(pathValue, options).catch((err) => {
              if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false })) {
                throw notFoundError(normalizePathValue(pathValue), 'lstat');
              }
              throw err;
            });
          }
          const capturedCwd = captureCwdFor(pathValue);
          const info = classifyPath(pathValue, { followLeaf: false, baseCwd: capturedCwd });
          if (info.isMissing) return Promise.reject(notFoundError(normalizePathValue(pathValue, capturedCwd), 'lstat'));
          return _origLstatPromise(pathValue, options).then(
            (st) => {
              if (st && info.virtualData !== null && !(typeof st.isSymbolicLink === 'function' && st.isSymbolicLink())) {
                const byteLen = Buffer.byteLength(info.virtualData, 'utf8');
                try { st.size = typeof st.size === 'bigint' ? BigInt(byteLen) : byteLen; } catch (_) {}
              }
              return st;
            },
            (err) => {
              if (err && err.code === 'ENOENT' && info.staticData !== null) {
                const synth = buildSyntheticVirtualStat(info.staticData, options);
                if (synth) return synth;
              }
              throw err;
            }
          );
        };
      }
      const _origReaddirPromise = fsp.readdir?.bind(fsp);
      if (_origReaddirPromise) {
        fsp.readdir = (pathValue, options) => {
          const capturedCwd = captureCwdFor(pathValue);
          return _origReaddirPromise(pathValue, options).then((files) => filterReaddirEntries(pathValue, files, capturedCwd, options));
        };
      }
      const _origOpendirPromise = fsp.opendir?.bind(fsp);
      if (_origOpendirPromise) {
        fsp.opendir = (pathValue, options) => {
          const capturedCwd = captureCwdFor(pathValue);
          const preBase = resolveDirCanonical(pathValue, capturedCwd);
          return _origOpendirPromise(pathValue, options).then((dir) => wrapVirtualDir(pathValue, dir, capturedCwd, options, preBase));
        };
      }
      const _origGlobPromise = fsp.glob?.bind(fsp);
      if (_origGlobPromise) {
        fsp.glob = (pattern, options) => {
          const cwds = resolveGlobCwds(options, safeCwd());
          const iter = _origGlobPromise(pattern, options);
          return (async function* () {
            for await (const item of iter) {
              if (isHiddenGlobMatch(item, cwds)) continue;
              yield item;
            }
          })();
        };
      }
      const _origReadlinkPromise = fsp.readlink?.bind(fsp);
      if (_origReadlinkPromise) {
        fsp.readlink = (pathValue, options) => {
          const raw = toRawPathString(pathValue);
          if (raw && isPlainNonSpecialNoFollow(raw, false)) {
            const capturedCwd = captureCwdFor(pathValue);
            return _origReadlinkPromise(pathValue, options).catch((err) => {
              if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(pathValue, { followLeaf: false, baseCwd: capturedCwd })) {
                throw notFoundError(normalizePathValue(pathValue, capturedCwd), 'readlink');
              }
              throw err;
            });
          }
          if (isVirtualMissingPath(pathValue, { followLeaf: false })) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'readlink'));
          return _origReadlinkPromise(pathValue, options);
        };
      }
      const _origStatfsPromise = fsp.statfs?.bind(fsp);
      if (_origStatfsPromise) {
        fsp.statfs = (pathValue, options) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'statfs'));
          return _origStatfsPromise(pathValue, options);
        };
      }
      const _origWriteFilePromise = fsp.writeFile?.bind(fsp);
      if (_origWriteFilePromise) {
        fsp.writeFile = (file, data, options) => {
          const raw = toRawPathString(file);
          if (raw) {
            if (isPlainNonSpecialNoFollow(raw, false)) {
              const capturedCwd = captureCwdFor(file);
              return _origWriteFilePromise(file, data, options).catch((err) => {
                if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false, baseCwd: capturedCwd })) {
                  throw accessDeniedError(normalizePathValue(file, capturedCwd), 'open');
                }
                throw err;
              });
            }
            if (isVirtualMissingPath(file, { followLeaf: false })) {
              return Promise.reject(accessDeniedError(normalizePathValue(file), 'open'));
            }
          }
          return _origWriteFilePromise(file, data, options);
        };
      }
      const _origAppendFilePromise = fsp.appendFile?.bind(fsp);
      if (_origAppendFilePromise) {
        fsp.appendFile = (file, data, options) => {
          const raw = toRawPathString(file);
          if (raw) {
            if (isPlainNonSpecialNoFollow(raw, false)) {
              const capturedCwd = captureCwdFor(file);
              return _origAppendFilePromise(file, data, options).catch((err) => {
                if (err && err.code === 'ENOTDIR' && isVirtualMissingPath(file, { followLeaf: false, baseCwd: capturedCwd })) {
                  throw accessDeniedError(normalizePathValue(file, capturedCwd), 'open');
                }
                throw err;
              });
            }
            if (isVirtualMissingPath(file, { followLeaf: false })) {
              return Promise.reject(accessDeniedError(normalizePathValue(file), 'open'));
            }
          }
          return _origAppendFilePromise(file, data, options);
        };
      }
      for (const [name, syscall, followLeaf] of [
        ['chmod', 'chmod', true],
        ['chown', 'chown', true],
        ['lchown', 'lchown', false],
        ['utimes', 'utime', true],
        ['lutimes', 'lutime', false],
        ['truncate', 'open', true],
      ]) {
        const _origProm = fsp[name]?.bind(fsp);
        if (_origProm) {
          fsp[name] = (pathValue, ...rest) => {
            if (isVirtualMissingPath(pathValue, { followLeaf })) {
              return Promise.reject(notFoundError(normalizePathValue(pathValue), syscall));
            }
            return _origProm(pathValue, ...rest);
          };
        }
      }
      for (const [name, syscall] of [
        ['link', 'link'],
        ['rename', 'rename'],
      ]) {
        const _origProm = fsp[name]?.bind(fsp);
        if (_origProm) {
          fsp[name] = (srcPath, destPath) => {
            const rawSrc = toRawPathString(srcPath);
            const rawDest = toRawPathString(destPath);
            if (rawSrc && rawDest && isPlainNonSpecialNoFollow(rawSrc, false) && isPlainNonSpecialNoFollow(rawDest, false)) {
              const cwdSrc = captureCwdFor(srcPath);
              const cwdDest = captureCwdFor(destPath);
              return _origProm(srcPath, destPath).catch((err) => {
                if (err && err.code === 'ENOTDIR') {
                  if (isVirtualMissingPath(srcPath, { followLeaf: false, baseCwd: cwdSrc })) {
                    throw notFoundError(normalizePathValue(srcPath, cwdSrc), syscall);
                  }
                  if (isVirtualMissingPath(destPath, { followLeaf: false, baseCwd: cwdDest })) {
                    throw accessDeniedError(normalizePathValue(destPath, cwdDest), syscall);
                  }
                }
                throw err;
              });
            }
            if (isVirtualMissingPath(srcPath, { followLeaf: false })) {
              return Promise.reject(notFoundError(normalizePathValue(srcPath), syscall));
            }
            if (isVirtualMissingPath(destPath, { followLeaf: false })) {
              return Promise.reject(accessDeniedError(normalizePathValue(destPath), syscall));
            }
            return _origProm(srcPath, destPath);
          };
        }
      }
      const _origCopyFilePromise = fsp.copyFile?.bind(fsp);
      if (_origCopyFilePromise) {
        fsp.copyFile = (src, dest, mode) => {
          if (isVirtualMissingPath(src)) return Promise.reject(notFoundError(normalizePathValue(src), 'copyfile'));
          if (isVirtualMissingPath(dest, { followLeaf: false })) return Promise.reject(accessDeniedError(normalizePathValue(dest), 'copyfile'));
          const fakeData = getVirtualFile(src);
          if (fakeData !== null) {
            const flag = (typeof mode === 'number' && (mode & _copyfileExcl)) ? 'wx' : 'w';
            return _origWriteFilePromise(dest, Buffer.from(fakeData, 'utf8'), { flag });
          }
          return _origCopyFilePromise(src, dest, mode);
        };
      }
      const _origCpPromise = fsp.cp?.bind(fsp);
      if (_origCpPromise) {
        fsp.cp = async (src, dest, options) => {
          if (isVirtualMissingPath(src)) throw notFoundError(normalizePathValue(src), 'stat');
          if (isVirtualMissingPath(dest, { followLeaf: false })) throw accessDeniedError(normalizePathValue(dest), 'open');
          const fakeData = getVirtualFile(src);
          if (fakeData !== null) {
            const opts = options && typeof options === 'object' ? options : {};
            if (typeof opts.filter === 'function') {
              const allow = await opts.filter(src, dest);
              if (!allow) return;
            }
            if (opts.force === false && _rawExistsSync(dest)) {
              if (opts.errorOnExist) {
                const err = new Error(`ERR_FS_CP_EEXIST: ${dest} already exists`);
                err.code = 'ERR_FS_CP_EEXIST';
                throw err;
              }
              return;
            }
            ensureDestParentDirSync(dest);
            await _origWriteFilePromise(dest, Buffer.from(fakeData, 'utf8'));
            return;
          }
          return _origCpPromise(src, dest, options);
        };
      }
      const _origWatchPromise = fsp.watch?.bind(fsp);
      if (_origWatchPromise) {
        fsp.watch = (filename, options) => {
          if (isVirtualMissingPath(filename)) {
            const err = notFoundError(normalizePathValue(filename), 'watch');
            return (async function* () {
              throw err;
            })();
          }
          return _origWatchPromise(filename, options);
        };
      }
      const _origOpenPromise = fsp.open?.bind(fsp);
      if (_origOpenPromise) {
        fsp.open = (pathValue, ...args) => {
          const flags = args.length >= 1 ? args[0] : 'r';
          const res = resolveVirtualOpen(pathValue, flags);
          if (res.action === 'error') return Promise.reject(res.err);
          if (res.action === 'virtual') {
            const fakeData = res.data;
            const filePath = res.filePath;
            return _origOpenPromise('/dev/null', 'r').then((fh) => {
              const entry = { buf: Buffer.from(fakeData, 'utf8'), pos: 0, filePath };
              const origFd = fh.fd;
              let handleClosed = false;
              const isHandleClosed = () => handleClosed || fh.fd === -1;
              const releaseVirtualFd = () => {
                if (typeof origFd === 'number' && origFd >= 0 && VIRTUAL_FDS.get(origFd) === entry) {
                  VIRTUAL_FDS.delete(origFd);
                }
                if (typeof fh.fd === 'number' && fh.fd >= 0 && VIRTUAL_FDS.get(fh.fd) === entry) {
                  VIRTUAL_FDS.delete(fh.fd);
                }
              };
              if (typeof origFd === 'number' && origFd >= 0) VIRTUAL_FDS.set(origFd, entry);
              if (typeof fh.once === 'function') {
                fh.once('close', () => {
                  handleClosed = true;
                  releaseVirtualFd();
                });
              }
              const _origCloseFh = fh.close.bind(fh);
              const _origStatFh = fh.stat.bind(fh);
              fh[VIRTUAL_HANDLE_SYM] = true;
              fh.readFile = async (opts) => {
                if (isHandleClosed()) throw fileHandleClosedError();
                const remaining = entry.buf.subarray(entry.pos);
                entry.pos = entry.buf.length;
                return fakeResult(opts, remaining);
              };
              fh.read = async (bufferOrOpts, offset, length, position) => {
                if (isHandleClosed()) throw fileHandleClosedError();
                let buf = bufferOrOpts;
                let norm;
                if (bufferOrOpts && typeof bufferOrOpts === 'object' && !ArrayBuffer.isView(bufferOrOpts)) {
                  buf = bufferOrOpts.buffer || Buffer.alloc(16384);
                  norm = normalizeReadArgs(buf, bufferOrOpts);
                } else {
                  if (!buf) buf = Buffer.alloc(16384);
                  norm = normalizeReadArgs(buf, offset, length, position);
                }
                const bytesRead = readFromVirtualEntry(entry, buf, norm.offset, norm.length, norm.position);
                return { bytesRead, buffer: buf };
              };
              fh.readv = async (buffers, position) => {
                if (isHandleClosed()) throw fileHandleClosedError();
                const bytesRead = readvFromVirtualEntry(entry, buffers, position);
                return { bytesRead, buffers };
              };
              fh.stat = async (opts) => {
                if (isHandleClosed()) throw fileHandleClosedError();
                return adjustVirtualStatSize(await _origStatFh(opts), entry.buf.length);
              };
              fh.createReadStream = (opts) => {
                if (isHandleClosed()) throw closedFdRangeError();
                const streamOpts = typeof opts === 'string' ? { encoding: opts } : (opts || {});
                const hasExplicitStart = typeof streamOpts.start === 'number' && streamOpts.start >= 0;
                const effectiveStart = hasExplicitStart ? streamOpts.start : entry.pos;
                const effectiveEnd = typeof streamOpts.end === 'number' && streamOpts.end >= 0
                  ? Math.min(streamOpts.end, entry.buf.length - 1)
                  : undefined;
                const normalizedOpts = { ...streamOpts, start: effectiveStart };
                if (effectiveEnd !== undefined) normalizedOpts.end = effectiveEnd;
                const stream = createVirtualReadStream(filePath, fakeData, normalizedOpts);
                if (!hasExplicitStart) {
                  const endExclusive = effectiveEnd !== undefined
                    ? Math.min(effectiveEnd + 1, entry.buf.length)
                    : entry.buf.length;
                  if (endExclusive > entry.pos) {
                    entry.pos = endExclusive;
                  }
                }
                const autoClose = streamOpts.autoClose !== false;
                if (autoClose) {
                  let closedByStream = false;
                  const doClose = () => {
                    if (closedByStream) return;
                    closedByStream = true;
                    fh.close().catch(() => {});
                  };
                  stream.once('close', doClose);
                  stream.once('end', doClose);
                  stream.once('error', doClose);
                }
                return stream;
              };
              fh.close = async () => {
                if (handleClosed) return _origCloseFh();
                handleClosed = true;
                releaseVirtualFd();
                return _origCloseFh();
              };
              if (typeof fh.readableWebStream === 'function') {
                const _origReadableWebStream = fh.readableWebStream.bind(fh);
                fh.readableWebStream = (opts) => {
                  if (isHandleClosed()) {
                    const err = new Error('Invalid state: The FileHandle is closed');
                    err.code = 'ERR_INVALID_STATE';
                    throw err;
                  }
                  return _origReadableWebStream(opts);
                };
              }
              return fh;
            });
          }
          return _origOpenPromise(pathValue, ...args).then((fh) => {
            if (fh && typeof fh.fd === 'number') VIRTUAL_FDS.delete(fh.fd);
            return fh;
          });
        };
      }
      const _origRealpathPromise = fsp.realpath?.bind(fsp);
      if (_origRealpathPromise) {
        fsp.realpath = (pathValue, options) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'lstat'));
          return _origRealpathPromise(pathValue, options);
        };
      }
    }
  } catch (_) { /* older runtimes */ }

  try {
    const mod = require('module');
    if (mod && typeof mod.syncBuiltinESMExports === 'function') {
      mod.syncBuiltinESMExports();
    }
  } catch (_) { /* ignore on runtimes without syncBuiltinESMExports */ }
}
