// This file is injected via NODE_OPTIONS="--require /path/to/fingerprint-hook.js"
// It monkey-patches Node.js system APIs to return spoofed device identifiers.
// Reads from CAC_* env vars for hostname, MAC, machine-id, username, home, and OS info.
// Runs inside Linux Docker containers.

const os = require('os');
const fs = require('fs');
const path = require('path');
const util = require('util');

const _rawExistsSync = fs.existsSync.bind(fs);
const _hasSysClassNet = _rawExistsSync('/sys/class/net');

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
      'tmpfs /run tmpfs rw,nosuid,nodev,relatime 0 0',
    ].join('\n')
  : '');
const fakeProcCmdline = process.env.CAC_PROC_CMDLINE || (
  (fakeProcVersion || fakeOsRelease)
    ? 'BOOT_IMAGE=/boot/vmlinuz root=/dev/sda1 ro quiet'
    : ''
);

let realUserInfo = null;
try {
  realUserInfo = os.userInfo();
} catch (_) {
  realUserInfo = null;
}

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
    if (curHome && curHome !== '/root' && (!realUserInfo || curHome !== realUserInfo.homedir)) {
      return curHome;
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
  getDerivedMacForInterface = (ifaceName) => {
    if (!ifaceName || ifaceName === 'lo') return null;
    try {
      const { macByName } = computeIfaceMacMap();
      if (macByName.has(ifaceName)) return macByName.get(ifaceName);
    } catch (_) { /* ignore */ }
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

const PROC_ROOT_PREFIX_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/root(?=\/|$)/;
const PROC_CGROUP_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/cgroup$/;
const PROC_MOUNTINFO_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/mountinfo$/;
const PROC_MOUNTS_RE = /^\/proc\/(?:self|thread-self|\d+)(?:\/task\/\d+)?\/mounts$/;
const SYS_NET_ADDR_RE = /^\/sys\/(?:class\/net|devices\/.+\/net)\/([^/]+)\/address$/;

function safeCwd() {
  try {
    return process.cwd();
  } catch (_) {
    return '/';
  }
}

function canonicalizeVirtualAliases(resolved) {
  let cur = resolved;
  // Unwrap repeated /proc/<pid|self|thread-self>/root prefixes
  for (let i = 0; i < 8 && PROC_ROOT_PREFIX_RE.test(cur); i++) {
    cur = cur.replace(PROC_ROOT_PREFIX_RE, '') || '/';
    cur = path.posix.resolve('/', cur);
  }
  if (cur === '/lib/os-release') return '/usr/lib/os-release';
  if (cur === '/var/run') return '/run';
  if (cur.startsWith('/var/run/')) return `/run/${cur.slice('/var/run/'.length)}`;
  if (cur === '/etc/mtab') return '/proc/self/mounts';
  return cur;
}

function normalizePathValue(p) {
  if (typeof p === 'number' || p === null || p === undefined) return '';
  if (typeof p === 'object' && p[VIRTUAL_HANDLE_SYM]) return '';
  let raw = '';
  if (typeof p === 'string') {
    raw = p;
  } else if (Buffer.isBuffer(p)) {
    raw = p.toString('utf8');
  } else if (ArrayBuffer.isView(p)) {
    raw = Buffer.from(p.buffer, p.byteOffset, p.byteLength).toString('utf8');
  } else if (p && typeof p === 'object' && p.href && p.protocol === 'file:') {
    try {
      raw = require('url').fileURLToPath(p);
    } catch (_) {
      return '';
    }
  } else if (p && typeof p === 'object' && typeof p.fd === 'number') {
    return '';
  } else {
    raw = p && p.toString ? p.toString() : '';
  }
  if (!raw) return '';
  const resolved = raw.startsWith('/')
    ? path.posix.resolve('/', raw)
    : path.posix.resolve(safeCwd(), raw);
  return canonicalizeVirtualAliases(resolved);
}

const VIRTUAL_HANDLE_SYM = Symbol('cacVirtualFileHandle');
const VIRTUAL_FDS = new Map();

function getVirtualFile(pathValue) {
  const filePath = normalizePathValue(pathValue);
  if (!filePath) return null;
  if (VIRTUAL_FILE_MAP.has(filePath)) return VIRTUAL_FILE_MAP.get(filePath);
  if (fakeCgroupText && PROC_CGROUP_RE.test(filePath)) {
    return fakeCgroupText.endsWith('\n') ? fakeCgroupText : `${fakeCgroupText}\n`;
  }
  if (fakeMountinfoText && PROC_MOUNTINFO_RE.test(filePath)) {
    return fakeMountinfoText.endsWith('\n') ? fakeMountinfoText : `${fakeMountinfoText}\n`;
  }
  if (fakeMountsText && PROC_MOUNTS_RE.test(filePath)) {
    return fakeMountsText.endsWith('\n') ? fakeMountsText : `${fakeMountsText}\n`;
  }
  if (getDerivedMacForInterface) {
    const m = SYS_NET_ADDR_RE.exec(filePath);
    if (m) {
      if (!_hasSysClassNet || _rawExistsSync(filePath)) {
        const mac = getDerivedMacForInterface(m[1]);
        if (mac) return `${mac}\n`;
      }
    }
  }
  return null;
}

function adjustVirtualStat(st, pathValue) {
  if (!st) return st;
  const fakeData = getVirtualFile(pathValue);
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
  let pos = (typeof position === 'number' || typeof position === 'bigint') ? Number(position) : entry.pos;
  let total = 0;
  for (const buf of buffers) {
    if (!buf || !ArrayBuffer.isView(buf)) continue;
    const n = readFromVirtualEntry(entry, buf, 0, buf.byteLength, pos);
    total += n;
    pos += n;
    if (n === 0) break;
  }
  if (position === null || position === undefined) {
    entry.pos = pos;
  }
  return total;
}

function isVirtualMissingPath(pathValue) {
  const filePath = normalizePathValue(pathValue);
  return Boolean(filePath && VIRTUAL_MISSING_PATHS.has(filePath));
}

function filterReaddirEntries(dirPath, entries) {
  if (!Array.isArray(entries)) return entries;
  const base = normalizePathValue(dirPath);
  if (!base) return entries;
  return entries.filter((entry) => {
    let parent = base;
    let name = '';
    if (typeof entry === 'string') {
      name = entry;
    } else if (Buffer.isBuffer(entry)) {
      name = entry.toString('utf8');
    } else if (entry && typeof entry === 'object' && entry.name) {
      name = Buffer.isBuffer(entry.name) ? entry.name.toString('utf8') : String(entry.name);
      const entryParent = entry.parentPath || entry.path;
      if (entryParent) {
        parent = normalizePathValue(entryParent) || base;
      }
    }
    if (!name) return true;
    const full = canonicalizeVirtualAliases(path.posix.resolve(parent, name));
    return !VIRTUAL_MISSING_PATHS.has(full);
  });
}

function fakeResult(options, data) {
  const enc = typeof options === 'string'
    ? options
    : (options && typeof options === 'object' ? options.encoding : null);
  const buf = Buffer.isBuffer(data) ? Buffer.from(data) : Buffer.from(data, 'utf8');
  if (!enc || enc === 'buffer') return buf;
  return buf.toString(enc);
}

const notFoundError = (filePath, syscall) => {
  const err = new Error(`ENOENT: no such file or directory, ${syscall} '${filePath}'`);
  err.code = 'ENOENT';
  err.errno = -2;
  err.path = filePath;
  err.syscall = syscall;
  return err;
};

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

function isHiddenGlobMatch(item, cwd) {
  const p = typeof item === 'string'
    ? item
    : (item && item.name ? path.posix.join(item.parentPath || item.path || cwd, String(item.name)) : '');
  if (!p) return false;
  const full = canonicalizeVirtualAliases(path.posix.resolve(cwd, p));
  return VIRTUAL_MISSING_PATHS.has(full);
}

function filterGlobMatches(matches, options) {
  if (!Array.isArray(matches)) return matches;
  const cwd = (options && options.cwd) ? normalizePathValue(options.cwd) : safeCwd();
  return matches.filter((item) => !isHiddenGlobMatch(item, cwd));
}

function readFromVirtualEntry(entry, buffer, offset, length, position) {
  const start = (position !== null && position !== undefined && position >= 0) ? Number(position) : entry.pos;
  const avail = Math.max(0, entry.buf.length - start);
  const toCopy = Math.min(length, avail);
  if (toCopy > 0) {
    entry.buf.copy(buffer, offset, start, start + toCopy);
  }
  if (position === null || position === undefined || position < 0) {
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

function wrapVirtualDir(dirPath, dir) {
  if (!dir) return dir;
  const base = normalizePathValue(dirPath);
  const isHiddenEntry = (dirent) => {
    if (!dirent || !dirent.name) return false;
    const name = Buffer.isBuffer(dirent.name) ? dirent.name.toString('utf8') : String(dirent.name);
    const parent = (dirent.parentPath || dirent.path) ? normalizePathValue(dirent.parentPath || dirent.path) : base;
    const full = canonicalizeVirtualAliases(path.posix.resolve(parent || '/', name));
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
    if (typeof pathValue === 'number' && VIRTUAL_FDS.has(pathValue)) {
      const entry = VIRTUAL_FDS.get(pathValue);
      const remaining = entry.buf.subarray(entry.pos);
      entry.pos = entry.buf.length;
      return fakeResult(options, remaining);
    }
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'open');
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null) return fakeResult(options, fakeData);
    return _origReadFileSync(pathValue, options);
  };

  const _origReadFile = fs.readFile.bind(fs);
  fs.readFile = (pathValue, ...args) => {
    if (typeof pathValue === 'number' && VIRTUAL_FDS.has(pathValue)) {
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
    if (isVirtualMissingPath(pathValue)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'open'));
        return;
      }
    }
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        const opts = args.length > 1 ? args[0] : null;
        process.nextTick(cb, null, fakeResult(opts, fakeData));
        return;
      }
    }
    return _origReadFile(pathValue, ...args);
  };

  const _origReadSync = fs.readSync.bind(fs);
  fs.readSync = (fd, buffer, offsetOrOpts, length, position) => {
    if (typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      const entry = VIRTUAL_FDS.get(fd);
      const { offset, length: len, position: pos } = normalizeReadArgs(buffer, offsetOrOpts, length, position);
      return readFromVirtualEntry(entry, buffer, offset, len, pos);
    }
    return _origReadSync(fd, buffer, offsetOrOpts, length, position);
  };

  const _rawReadFn = fs.read;
  const _origRead = fs.read.bind(fs);
  fs.read = copyFnSymbols(_rawReadFn, (fd, ...args) => {
    if (typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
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
      if (typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
        return readvFromVirtualEntry(VIRTUAL_FDS.get(fd), buffers, position);
      }
      return _origReadvSync(fd, buffers, position);
    };
  }

  if (typeof fs.readv === 'function') {
    const _rawReadvFn = fs.readv;
    const _origReadv = fs.readv.bind(fs);
    fs.readv = copyFnSymbols(_rawReadvFn, (fd, buffers, ...args) => {
      if (typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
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
    if (typeof fd === 'number' && VIRTUAL_FDS.has(fd)) {
      return adjustVirtualStatSize(st, VIRTUAL_FDS.get(fd).buf.length);
    }
    return st;
  };

  const _origFstat = fs.fstat.bind(fs);
  fs.fstat = (fd, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (typeof fd === 'number' && VIRTUAL_FDS.has(fd) && cb) {
      const byteLen = VIRTUAL_FDS.get(fd).buf.length;
      args[args.length - 1] = (err, st) => cb(err, err ? st : adjustVirtualStatSize(st, byteLen));
    }
    return _origFstat(fd, ...args);
  };

  const _origCloseSync = fs.closeSync.bind(fs);
  fs.closeSync = (fd) => {
    if (typeof fd === 'number') VIRTUAL_FDS.delete(fd);
    return _origCloseSync(fd);
  };

  const _origClose = fs.close.bind(fs);
  fs.close = (fd, ...args) => {
    if (typeof fd === 'number') VIRTUAL_FDS.delete(fd);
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
        if (isVirtualMissingPath(pathValue)) {
          return Promise.reject(notFoundError(normalizePathValue(pathValue), 'open'));
        }
        const fakeData = getVirtualFile(pathValue);
        if (fakeData !== null) {
          return Promise.resolve(fakeResult(options, fakeData));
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
    if (isVirtualMissingPath(pathValue)) return false;
    return _origExistsSync(pathValue);
  };

  if (typeof fs.exists === 'function') {
    const _origExists = fs.exists.bind(fs);
    const wrappedExists = (pathValue, cb) => {
      if (isVirtualMissingPath(pathValue)) {
        if (typeof cb === 'function') process.nextTick(cb, false);
        return;
      }
      return _origExists(pathValue, cb);
    };
    Object.defineProperty(wrappedExists, util.promisify.custom, {
      value: (pathValue) => new Promise((resolve) => wrappedExists(pathValue, resolve)),
      configurable: true,
    });
    fs.exists = wrappedExists;
  }

  const _origAccessSync = fs.accessSync.bind(fs);
  fs.accessSync = (pathValue, mode) => {
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'access');
    return _origAccessSync(pathValue, mode);
  };

  const _origStatSync = fs.statSync.bind(fs);
  fs.statSync = (pathValue, options) => {
    if (isVirtualMissingPath(pathValue)) {
      if (options && options.throwIfNoEntry === false) return undefined;
      throw notFoundError(normalizePathValue(pathValue), 'stat');
    }
    return adjustVirtualStat(_origStatSync(pathValue, options), pathValue);
  };

  const _origLstatSync = fs.lstatSync.bind(fs);
  fs.lstatSync = (pathValue, options) => {
    if (isVirtualMissingPath(pathValue)) {
      if (options && options.throwIfNoEntry === false) return undefined;
      throw notFoundError(normalizePathValue(pathValue), 'lstat');
    }
    return adjustVirtualStat(_origLstatSync(pathValue, options), pathValue);
  };

  const _origReaddirSync = fs.readdirSync.bind(fs);
  fs.readdirSync = (pathValue, options) => filterReaddirEntries(pathValue, _origReaddirSync(pathValue, options));

  const _origReaddir = fs.readdir.bind(fs);
  fs.readdir = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (!cb) return _origReaddir(pathValue, ...args);
    const wrapped = (err, files) => cb(err, err ? files : filterReaddirEntries(pathValue, files));
    args[args.length - 1] = wrapped;
    return _origReaddir(pathValue, ...args);
  };

  if (typeof fs.opendirSync === 'function') {
    const _origOpendirSync = fs.opendirSync.bind(fs);
    fs.opendirSync = (pathValue, options) => wrapVirtualDir(pathValue, _origOpendirSync(pathValue, options));
  }
  if (typeof fs.opendir === 'function') {
    const _origOpendir = fs.opendir.bind(fs);
    fs.opendir = (pathValue, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (!cb) return _origOpendir(pathValue, ...args);
      args[args.length - 1] = (err, dir) => cb(err, err ? dir : wrapVirtualDir(pathValue, dir));
      return _origOpendir(pathValue, ...args);
    };
  }

  if (typeof fs.globSync === 'function') {
    const _origGlobSync = fs.globSync.bind(fs);
    fs.globSync = (pattern, options) => filterGlobMatches(_origGlobSync(pattern, options), options);
  }

  if (typeof fs.glob === 'function') {
    const _rawGlobFn = fs.glob;
    const _origGlob = fs.glob.bind(fs);
    fs.glob = copyFnSymbols(_rawGlobFn, (pattern, ...args) => {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (!cb) return _origGlob(pattern, ...args);
      const opts = args.length >= 2 ? args[0] : undefined;
      args[args.length - 1] = (err, matches) => cb(err, err ? matches : filterGlobMatches(matches, opts));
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
      if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'readlink');
      return _origReadlinkSync(pathValue, options);
    };
  }
  if (typeof fs.readlink === 'function') {
    const _origReadlink = fs.readlink.bind(fs);
    fs.readlink = (pathValue, ...args) => {
      if (isVirtualMissingPath(pathValue)) {
        const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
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

  if (typeof fs.copyFileSync === 'function') {
    const _origCopyFileSync = fs.copyFileSync.bind(fs);
    fs.copyFileSync = (src, dest, mode) => {
      if (isVirtualMissingPath(src)) throw notFoundError(normalizePathValue(src), 'copyfile');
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

  if (typeof fs.cpSync === 'function') {
    const _origCpSync = fs.cpSync.bind(fs);
    fs.cpSync = (src, dest, options) => {
      if (isVirtualMissingPath(src)) throw notFoundError(normalizePathValue(src), 'stat');
      const fakeData = getVirtualFile(src);
      if (fakeData !== null) {
        const opts = options && typeof options === 'object' ? options : {};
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
      const fakeData = getVirtualFile(src);
      if (fakeData !== null && cb) {
        const opts = args.length >= 2 && args[0] && typeof args[0] === 'object' ? args[0] : {};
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
        _origWriteFile(dest, Buffer.from(fakeData, 'utf8'), cb);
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
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'open');
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null) {
      const fd = _origOpenSync('/dev/null', 'r');
      VIRTUAL_FDS.set(fd, {
        buf: Buffer.from(fakeData, 'utf8'),
        pos: 0,
        filePath: normalizePathValue(pathValue),
      });
      return fd;
    }
    return _origOpenSync(pathValue, ...args);
  };

  const _origOpen = fs.open.bind(fs);
  fs.open = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (isVirtualMissingPath(pathValue)) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'open'));
        return;
      }
    }
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null && cb) {
      const filePath = normalizePathValue(pathValue);
      return _origOpen('/dev/null', 'r', (err, fd) => {
        if (!err && typeof fd === 'number') {
          VIRTUAL_FDS.set(fd, {
            buf: Buffer.from(fakeData, 'utf8'),
            pos: 0,
            filePath,
          });
        }
        cb(err, fd);
      });
    }
    return _origOpen(pathValue, ...args);
  };

  const _origCreateReadStream = fs.createReadStream.bind(fs);
  fs.createReadStream = (pathValue, options) => {
    const hasExplicitFd = Boolean(options && typeof options === 'object' && options.fd !== undefined && options.fd !== null);
    if (!hasExplicitFd) {
      if (isVirtualMissingPath(pathValue)) {
        const { Readable } = require('stream');
        const missingPath = normalizePathValue(pathValue);
        const stream = new Readable({ read() {} });
        stream.path = missingPath;
        process.nextTick(() => stream.destroy(notFoundError(missingPath, 'open')));
        return stream;
      }
      const fakeData = getVirtualFile(pathValue);
      if (fakeData !== null) {
        return createVirtualReadStream(normalizePathValue(pathValue), fakeData, options);
      }
    }
    return _origCreateReadStream(pathValue, options);
  };

  const _origAccess = fs.access.bind(fs);
  fs.access = (pathValue, ...args) => {
    if (isVirtualMissingPath(pathValue)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'access'));
        return;
      }
    }
    return _origAccess(pathValue, ...args);
  };

  const _origStat = fs.stat.bind(fs);
  fs.stat = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (isVirtualMissingPath(pathValue)) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'stat'));
        return;
      }
    }
    if (cb) {
      args[args.length - 1] = (err, st) => cb(err, err ? st : adjustVirtualStat(st, pathValue));
    }
    return _origStat(pathValue, ...args);
  };

  const _origLstat = fs.lstat.bind(fs);
  fs.lstat = (pathValue, ...args) => {
    const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
    if (isVirtualMissingPath(pathValue)) {
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'lstat'));
        return;
      }
    }
    if (cb) {
      args[args.length - 1] = (err, st) => cb(err, err ? st : adjustVirtualStat(st, pathValue));
    }
    return _origLstat(pathValue, ...args);
  };

  try {
    const fsp = require('fs').promises || require('fs/promises');
    if (fsp) {
      const _origAccessPromise = fsp.access?.bind(fsp);
      if (_origAccessPromise) {
        fsp.access = (pathValue, mode) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'access'));
          return _origAccessPromise(pathValue, mode);
        };
      }
      const _origStatPromise = fsp.stat?.bind(fsp);
      if (_origStatPromise) {
        fsp.stat = (pathValue, options) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'stat'));
          return _origStatPromise(pathValue, options).then((st) => adjustVirtualStat(st, pathValue));
        };
      }
      const _origLstatPromise = fsp.lstat?.bind(fsp);
      if (_origLstatPromise) {
        fsp.lstat = (pathValue, options) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'lstat'));
          return _origLstatPromise(pathValue, options).then((st) => adjustVirtualStat(st, pathValue));
        };
      }
      const _origReaddirPromise = fsp.readdir?.bind(fsp);
      if (_origReaddirPromise) {
        fsp.readdir = (pathValue, options) => _origReaddirPromise(pathValue, options).then((files) => filterReaddirEntries(pathValue, files));
      }
      const _origOpendirPromise = fsp.opendir?.bind(fsp);
      if (_origOpendirPromise) {
        fsp.opendir = (pathValue, options) => _origOpendirPromise(pathValue, options).then((dir) => wrapVirtualDir(pathValue, dir));
      }
      const _origGlobPromise = fsp.glob?.bind(fsp);
      if (_origGlobPromise) {
        fsp.glob = (pattern, options) => {
          const cwd = (options && options.cwd) ? normalizePathValue(options.cwd) : safeCwd();
          const iter = _origGlobPromise(pattern, options);
          return (async function* () {
            for await (const item of iter) {
              if (isHiddenGlobMatch(item, cwd)) continue;
              yield item;
            }
          })();
        };
      }
      const _origReadlinkPromise = fsp.readlink?.bind(fsp);
      if (_origReadlinkPromise) {
        fsp.readlink = (pathValue, options) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'readlink'));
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
      const _origCopyFilePromise = fsp.copyFile?.bind(fsp);
      if (_origCopyFilePromise) {
        fsp.copyFile = (src, dest, mode) => {
          if (isVirtualMissingPath(src)) return Promise.reject(notFoundError(normalizePathValue(src), 'copyfile'));
          const fakeData = getVirtualFile(src);
          if (fakeData !== null) {
            const flag = (typeof mode === 'number' && (mode & _copyfileExcl)) ? 'wx' : 'w';
            return fsp.writeFile(dest, Buffer.from(fakeData, 'utf8'), { flag });
          }
          return _origCopyFilePromise(src, dest, mode);
        };
      }
      const _origCpPromise = fsp.cp?.bind(fsp);
      if (_origCpPromise) {
        fsp.cp = (src, dest, options) => {
          if (isVirtualMissingPath(src)) return Promise.reject(notFoundError(normalizePathValue(src), 'stat'));
          const fakeData = getVirtualFile(src);
          if (fakeData !== null) {
            const opts = options && typeof options === 'object' ? options : {};
            if (opts.force === false && _rawExistsSync(dest)) {
              if (opts.errorOnExist) {
                const err = new Error(`ERR_FS_CP_EEXIST: ${dest} already exists`);
                err.code = 'ERR_FS_CP_EEXIST';
                return Promise.reject(err);
              }
              return Promise.resolve();
            }
            return fsp.writeFile(dest, Buffer.from(fakeData, 'utf8'));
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
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'open'));
          const fakeData = getVirtualFile(pathValue);
          if (fakeData !== null) {
            const filePath = normalizePathValue(pathValue);
            return _origOpenPromise('/dev/null', 'r').then((fh) => {
              const entry = { buf: Buffer.from(fakeData, 'utf8'), pos: 0, filePath };
              let handleClosed = false;
              const isHandleClosed = () => handleClosed || fh.fd === -1;
              if (typeof fh.fd === 'number') VIRTUAL_FDS.set(fh.fd, entry);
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
                handleClosed = true;
                if (typeof fh.fd === 'number' && fh.fd >= 0) VIRTUAL_FDS.delete(fh.fd);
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
          return _origOpenPromise(pathValue, ...args);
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
