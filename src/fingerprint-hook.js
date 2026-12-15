// This file is injected via NODE_OPTIONS="--require /path/to/fingerprint-hook.js"
// It monkey-patches Node.js system APIs to return spoofed device identifiers.
// Reads from CAC_* env vars for hostname, MAC, machine-id, username, home, and OS info.
// Runs inside Linux Docker containers.

const os = require('os');
const fs = require('fs');
const path = require('path');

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

if (fakeHome) process.env.HOME = fakeHome;
if (fakeUsername) {
  process.env.USER = fakeUsername;
  process.env.LOGNAME = fakeUsername;
}
if (fakeShell) process.env.SHELL = fakeShell;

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
  os.homedir = () => fakeHome;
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

// --- os.networkInterfaces() ---
const MAC_RE = /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/;
const fakeMac = process.env.CAC_MAC;
if (fakeMac && MAC_RE.test(fakeMac)) {
  const _origNetworkInterfaces = os.networkInterfaces.bind(os);
  const macParts = fakeMac.split(':').map(h => parseInt(h, 16));
  os.networkInterfaces = () => {
    const ifaces = _origNetworkInterfaces();
    let ifIdx = 0;
    for (const name of Object.keys(ifaces)) {
      let rewritten = false;
      for (const info of ifaces[name]) {
        if (info.mac && info.mac !== '00:00:00:00:00:00') {
          // Derive per-interface MAC: XOR last octet with non-loopback interface index
          const derived = macParts.slice();
          derived[5] = (derived[5] ^ ifIdx) & 0xff;
          info.mac = derived.map(b => b.toString(16).padStart(2, '0')).join(':');
          rewritten = true;
        }
      }
      if (rewritten) ifIdx++;
    }
    return ifaces;
  };
}

// --- os.userInfo() ---
if (fakeUsername) {
  os.userInfo = (opts) => {
    const useBuffer = opts && opts.encoding === 'buffer';
    const enc = useBuffer ? (value) => Buffer.from(String(value)) : (value) => String(value);
    const info = {
      uid: Number.isFinite(fakeUid) ? fakeUid : 1000,
      gid: Number.isFinite(fakeGid) ? fakeGid : 1000,
      username: enc(fakeUsername),
      homedir: enc(fakeHome || process.env.HOME || '/home/user'),
      shell: enc(fakeShell || process.env.SHELL || '/bin/sh'),
    };
    return info;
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
}
if (fakeProcVersion) {
  setVirtualFile('/proc/version', fakeProcVersion);
}
if (fakeOsRelease) {
  setVirtualFile('/proc/sys/kernel/osrelease', fakeOsRelease);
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

const PROC_CGROUP_RE = /^\/proc\/(?:self|thread-self|\d+)\/cgroup$/;
const PROC_MOUNTINFO_RE = /^\/proc\/(?:self|thread-self|\d+)\/mountinfo$/;

function normalizePathValue(p) {
  if (typeof p === 'number') return '';
  let raw = '';
  if (typeof p === 'string') {
    raw = p;
  } else if (Buffer.isBuffer(p)) {
    raw = p.toString();
  } else if (p && typeof p === 'object' && p.href && p.protocol === 'file:') {
    try {
      raw = require('url').fileURLToPath(p);
    } catch (_) {
      return '';
    }
  } else {
    raw = p && p.toString ? p.toString() : '';
  }
  if (!raw) return '';
  return path.posix.resolve(process.cwd(), raw);
}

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

function filterReaddirEntries(dirPath, entries) {
  if (!Array.isArray(entries)) return entries;
  const base = normalizePathValue(dirPath);
  if (base !== '/' && base !== '/run') return entries;
  return entries.filter((entry) => {
    const name = typeof entry === 'string'
      ? entry
      : (Buffer.isBuffer(entry) ? entry.toString() : (entry && entry.name ? String(entry.name) : ''));
    if (!name) return true;
    const full = base === '/' ? `/${name}` : `${base}/${name}`;
    return !VIRTUAL_MISSING_PATHS.has(full);
  });
}

function isVirtualMissingPath(pathValue) {
  const filePath = normalizePathValue(pathValue);
  return Boolean(filePath && VIRTUAL_MISSING_PATHS.has(filePath));
}

function fakeResult(options, data) {
  const enc = typeof options === 'string'
    ? options
    : (options && typeof options === 'object' ? options.encoding : null);
  const buf = Buffer.from(data, 'utf8');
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

// --- fs.readFileSync / fs.readFile / fs.promises.readFile ---
{
  const _origReadFileSync = fs.readFileSync.bind(fs);
  fs.readFileSync = (pathValue, options) => {
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'open');
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null) return fakeResult(options, fakeData);
    return _origReadFileSync(pathValue, options);
  };

  const _origReadFile = fs.readFile.bind(fs);
  fs.readFile = (pathValue, ...args) => {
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

  // Patch fs.promises.readFile (used by modern Node.js code)
  try {
    const fsp = require('fs').promises || require('fs/promises');
    if (fsp && fsp.readFile) {
      const _origPromiseReadFile = fsp.readFile.bind(fsp);
      fsp.readFile = (pathValue, options) => {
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

// --- fs.exists/access/stat/lstat for hidden container traces ---
{
  const _origExistsSync = fs.existsSync.bind(fs);
  fs.existsSync = (pathValue) => {
    if (isVirtualMissingPath(pathValue)) return false;
    return _origExistsSync(pathValue);
  };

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

  const _origRealpathSync = fs.realpathSync.bind(fs);
  fs.realpathSync = (pathValue, options) => {
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'lstat');
    return _origRealpathSync(pathValue, options);
  };
  if (typeof _origRealpathSync.native === 'function') {
    fs.realpathSync.native = (pathValue, options) => {
      if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'lstat');
      return _origRealpathSync.native(pathValue, options);
    };
  }

  const _origOpenSync = fs.openSync.bind(fs);
  fs.openSync = (pathValue, ...args) => {
    if (isVirtualMissingPath(pathValue)) throw notFoundError(normalizePathValue(pathValue), 'open');
    return _origOpenSync(pathValue, ...args);
  };

  const _origOpen = fs.open.bind(fs);
  fs.open = (pathValue, ...args) => {
    if (isVirtualMissingPath(pathValue)) {
      const cb = typeof args[args.length - 1] === 'function' ? args[args.length - 1] : null;
      if (cb) {
        process.nextTick(cb, notFoundError(normalizePathValue(pathValue), 'open'));
        return;
      }
    }
    return _origOpen(pathValue, ...args);
  };

  const _origCreateReadStream = fs.createReadStream.bind(fs);
  fs.createReadStream = (pathValue, options) => {
    const fakeData = getVirtualFile(pathValue);
    if (fakeData !== null) {
      const { Readable } = require('stream');
      const enc = typeof options === 'string'
        ? options
        : (options && typeof options === 'object' ? options.encoding : null);
      return Readable.from([enc && enc !== 'buffer' ? Buffer.from(fakeData, 'utf8').toString(enc) : Buffer.from(fakeData, 'utf8')]);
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
      const _origOpenPromise = fsp.open?.bind(fsp);
      if (_origOpenPromise) {
        fsp.open = (pathValue, ...args) => {
          if (isVirtualMissingPath(pathValue)) return Promise.reject(notFoundError(normalizePathValue(pathValue), 'open'));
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
