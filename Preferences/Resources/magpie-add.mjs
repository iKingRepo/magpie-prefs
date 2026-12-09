// magpie-add —— 不依赖 npm 的最小安装器（iOS）
// npm 优先；npm 没有的社区插件走 dist 分支（fastly/gcore jsDelivr 优先，gh-proxy 兜底）
import https from 'node:https';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const HOME = process.env.MAGPIE_HOME || '/var/mobile/Library/Magpie';
const LOG = path.join(HOME, 'logs', 'magpie-add.log');
const DIST_BASES = [
  'https://fastly.jsdelivr.net/gh/magpie-community/plugins@dist/',
  'https://gcore.jsdelivr.net/gh/magpie-community/plugins@dist/',
  'https://gh-proxy.com/https://raw.githubusercontent.com/magpie-community/plugins/dist/',
  'https://ghfast.top/https://raw.githubusercontent.com/magpie-community/plugins/dist/',
];
const DIST_CACHE = path.join(HOME, '.cache', 'magpie', 'plugins-dist-index.json');
const UA = { 'User-Agent': 'magpie-ios-add' };

function log(line) {
  try {
    fs.mkdirSync(path.dirname(LOG), { recursive: true });
    fs.appendFileSync(LOG, new Date().toISOString() + ' ' + line + '\n');
  } catch {}
  console.log(line);
}

function get(url, headers = UA, depth = 0) {
  return new Promise((resolve, reject) => {
    if (depth > 6) return reject(new Error('too many redirects: ' + url));
    const req = https.get(url, { headers }, (res) => {
      const code = res.statusCode || 0;
      if (code >= 300 && code < 400 && res.headers.location) {
        res.resume();
        return resolve(get(new URL(res.headers.location, url).toString(), headers, depth + 1));
      }
      if (code !== 200) {
        let body = '';
        res.on('data', (d) => (body += d));
        res.on('end', () => reject(new Error('HTTP ' + code + ' ' + url + ' ' + body.slice(0, 160))));
        return;
      }
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve(Buffer.concat(chunks)));
    });
    req.on('error', reject);
    req.setTimeout(45000, () => req.destroy(new Error('timeout ' + url)));
  });
}

function withDeadline(promise, ms, label) {
  return Promise.race([
    promise,
    new Promise((_, reject) => setTimeout(() => reject(new Error('deadline ' + ms + 'ms ' + label)), ms)),
  ]);
}

async function fetchDist(rel) {
  let last = null;
  for (const base of DIST_BASES) {
    const url = base + String(rel).replace(/^\/+/, '');
    try {
      const t = Date.now();
      const b = await withDeadline(get(url), 45000, url);
      log('dist ok ' + url + ' ' + b.length + ' bytes ' + (Date.now() - t) + 'ms');
      return b;
    } catch (e) {
      last = e;
      log('dist host failed: ' + url + ' ' + (e && e.message ? e.message : e));
    }
  }
  throw last || new Error('no dist host answered');
}

function parseTar(buf) {
  const out = [];
  let off = 0;
  let longName = null;
  while (off + 512 <= buf.length) {
    const name = buf.toString('utf8', off, off + 100).replace(/\0.*$/, '');
    if (!name) break;
    const size = parseInt(buf.toString('utf8', off + 124, off + 136).replace(/\0.*$/, '').trim(), 8) || 0;
    const mode = parseInt(buf.toString('utf8', off + 100, off + 108).replace(/\0.*$/, '').trim(), 8) || 0o644;
    const type = buf.toString('utf8', off + 156, off + 157) || '0';
    const prefix = buf.toString('utf8', off + 345, off + 500).replace(/\0.*$/, '');
    const dataStart = off + 512;
    const data = buf.subarray(dataStart, dataStart + size);
    let full = prefix ? prefix + '/' + name : name;
    if (longName) { full = longName; longName = null; }
    if (type === 'L') longName = data.toString('utf8').replace(/\0.*$/, '');
    else if (type === '5') out.push({ path: full, dir: true });
    else if (type === '2') out.push({ path: full, link: buf.toString('utf8', off + 157, off + 257).replace(/\0.*$/, '') });
    else if (type === '0' || type === '7' || type === '\0') out.push({ path: full, data, mode });
    off = dataStart + Math.ceil(size / 512) * 512;
  }
  return out;
}

function extract(buf, dest) {
  fs.mkdirSync(dest, { recursive: true });
  for (const e of parseTar(buf)) {
    const rel = e.path.replace(/^package\/?/, '');
    if (!rel) continue;
    const out = path.join(dest, rel);
    if (e.dir) { fs.mkdirSync(out, { recursive: true }); continue; }
    if (e.link) {
      try { fs.mkdirSync(path.dirname(out), { recursive: true }); fs.symlinkSync(e.link, out); } catch {}
      continue;
    }
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, e.data, { mode: e.mode });
  }
}

function place(tar, name, version) {
  const tmp = path.join(HOME, '.cache', 'magpie', 'add-tmp', String(Date.now()) + '-' + Math.random().toString(36).slice(2));
  fs.rmSync(tmp, { recursive: true, force: true });
  extract(tar, tmp);
  const seen = new Set();
  for (const root of [process.cwd(), HOME]) {
    const key = path.resolve(root);
    if (seen.has(key)) continue;
    seen.add(key);
    const target = path.join(root, 'node_modules', name);
    fs.rmSync(target, { recursive: true, force: true });
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.cpSync(tmp, target, { recursive: true });
    log('installed ' + name + '@' + version + ' -> ' + target);
  }
  fs.rmSync(tmp, { recursive: true, force: true });
}

function splitSpec(spec) {
  spec = spec.replace(/^npm:/, '');
  let at = spec.lastIndexOf('@');
  if (spec.startsWith('@') && at === 0) at = -1;
  if (at <= 0) return { name: spec, tag: 'latest' };
  return { name: spec.slice(0, at), tag: spec.slice(at + 1) || 'latest' };
}

let distCache = null;
async function distIndex() {
  if (distCache) return distCache;
  try {
    const st = fs.statSync(DIST_CACHE);
    if (Date.now() - st.mtimeMs < 6 * 3600 * 1000) {
      distCache = JSON.parse(fs.readFileSync(DIST_CACHE, 'utf8'));
      log('dist index cache hit ' + DIST_CACHE);
      return distCache;
    }
  } catch {}
  const b = await fetchDist('index.json');
  try {
    fs.mkdirSync(path.dirname(DIST_CACHE), { recursive: true });
    const tmp = DIST_CACHE + '.tmp';
    fs.writeFileSync(tmp, b);
    fs.renameSync(tmp, DIST_CACHE);
    log('dist index cached ' + DIST_CACHE + ' ' + b.length);
  } catch (e) {
    log('dist index cache write failed: ' + (e && e.message ? e.message : e));
  }
  distCache = JSON.parse(b.toString('utf8'));
  return distCache;
}

function pickVersion(versions, tag) {
  const keys = Object.keys(versions || {});
  if (!keys.length) return null;
  if (tag && tag !== 'latest' && versions[tag]) return tag;
  keys.sort((a, b) => String(versions[b].time || '').localeCompare(String(versions[a].time || '')));
  return keys[0];
}

async function installFromDist(name, tag) {
  const d = await distIndex();
  const pkg = d.packages && d.packages[name];
  if (!pkg) throw new Error('not on npm and not in community dist: ' + name);
  const v = pickVersion(pkg.versions, tag);
  if (!v) throw new Error('no dist version for ' + name);
  const meta = pkg.versions[v] || {};
  if (!meta.file) throw new Error('no dist file for ' + name + '@' + v);
  log('dist download ' + name + '@' + v + ' ' + meta.file);
  const tgz = await fetchDist(meta.file);
  place(zlib.gunzipSync(tgz), name, v);
  return name + '@' + v;
}

async function install(spec) {
  const { name, tag } = splitSpec(spec);
  log('resolve ' + name + '@' + tag);
  try {
    const meta = JSON.parse((await get('https://registry.npmjs.org/' + encodeURIComponent(name))).toString('utf8'));
    let version = meta['dist-tags'] && meta['dist-tags'][tag];
    if (!version) version = meta.versions && meta.versions[tag] ? tag : (meta['dist-tags'] && meta['dist-tags'].latest);
    if (!version || !meta.versions || !meta.versions[version]) throw new Error('no version for ' + name + '@' + tag);
    const pkg = meta.versions[version];
    const tarball = pkg.dist && pkg.dist.tarball;
    if (!tarball) throw new Error('no tarball for ' + name + '@' + version);
    log('download ' + name + '@' + version + ' ' + tarball);
    place(zlib.gunzipSync(await get(tarball)), name, version);
    return name + '@' + version;
  } catch (e) {
    log('npm path failed: ' + (e && e.message ? e.message : e) + '; trying community dist');
    return await installFromDist(name, tag);
  }
}

const specs = process.argv.slice(2).filter((a) => !a.startsWith('-'));
if (!specs.length) {
  log('nothing to install (no specs); cwd=' + process.cwd());
  process.exit(0);
}
log('add start cwd=' + process.cwd() + ' specs=' + specs.join(','));
let failed = 0;
for (const s of specs) {
  try { await install(s); }
  catch (e) { failed++; log('ERROR ' + s + ': ' + (e && e.message ? e.message : e)); }
}
process.exit(failed ? 1 : 0);
