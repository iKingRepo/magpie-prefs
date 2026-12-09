// Magpie iOS 兼容层
// 1) 补 Bun 全局
// 2) 用纯 https/http 实现 fetch，绕开 Node undici 的 WebAssembly（iOS 上 Wasm 起不来）

import { spawn as nodeSpawn, spawnSync as nodeSpawnSync } from 'node:child_process'
import { request as httpRequest } from 'node:http'
import { request as httpsRequest } from 'node:https'
import { Buffer } from 'node:buffer'
import { Readable } from 'node:stream'
import zlib from 'node:zlib'
import { URL } from 'node:url'

const G = globalThis

/* ───────── Bun 兼容 ───────── */
if (!G.Bun) {
  G.Bun = {
    gc() {},
    inspect(v) { try { return JSON.stringify(v) } catch { return String(v) } },
    spawn: nodeSpawn,
    spawnSync: nodeSpawnSync,
    $: (...a) => nodeSpawnSync(a[0], { shell: true }),
    version: '1.4.2',
    which(p) { try { return p } catch { return null } },
  }
}

/* ───────── 纯 JS fetch ───────── */
function headersToObject(h) {
  const out = {}
  if (!h) return out
  if (typeof h.forEach === 'function' && !Array.isArray(h)) {
    h.forEach((v, k) => { out[k] = v })
    return out
  }
  if (Array.isArray(h)) { for (const [k, v] of h) out[k] = v; return out }
  for (const k of Object.keys(h)) out[k] = h[k]
  return out
}

class SimpleHeaders {
  constructor(init) { this._m = new Map(); const o = headersToObject(init); for (const k of Object.keys(o)) this._m.set(String(k).toLowerCase(), String(o[k])) }
  get(k) { const v = this._m.get(String(k).toLowerCase()); return v === undefined ? null : v }
  set(k, v) { this._m.set(String(k).toLowerCase(), String(v)) }
  has(k) { return this._m.has(String(k).toLowerCase()) }
  forEach(cb) { this._m.forEach((v, k) => cb(v, k, this)) }
  entries() { return this._m.entries() }
  keys() { return this._m.keys() }
  values() { return this._m.values() }
  [Symbol.iterator]() { return this._m.entries() }
}

class SimpleResponse {
  constructor(res) {
    this.status = res.status
    this.statusText = res.statusText || ''
    this.ok = res.status >= 200 && res.status < 300
    this.headers = new SimpleHeaders(res.headers)
    this.url = res.url || ''
    this.redirected = !!res.redirected
    this._buf = res.buffer || null
    this._stream = res.stream || null
  }
  async arrayBuffer() {
    if (this._buf) return this._buf.buffer.slice(this._buf.byteOffset, this._buf.byteOffset + this._buf.byteLength)
    const chunks = []
    for await (const c of this._stream) chunks.push(c)
    const b = Buffer.concat(chunks)
    this._buf = b
    return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength)
  }
  async text() {
    if (!this._buf) await this.arrayBuffer()
    return this._buf.toString('utf8')
  }
  async json() { return JSON.parse(await this.text()) }
  get body() {
    if (this._stream) return streamToReader(this._stream)
    const b = this._buf || Buffer.alloc(0)
    return streamToReader(Readable.from([b]))
  }
  clone() { return new SimpleResponse({ status: this.status, statusText: this.statusText, headers: this.headers, buffer: this._buf, stream: null, url: this.url }) }
}

function streamToReader(stream) {
  const it = stream[Symbol.asyncIterator]()
  let done = false
  const reader = {
    async read() {
      if (done) return { done: true, value: undefined }
      const r = await it.next()
      if (r.done) { done = true; return { done: true, value: undefined } }
      const v = r.value
      return { done: false, value: v instanceof Uint8Array ? v : Buffer.from(v) }
    },
    releaseLock() {},
    cancel() { return it.return && it.return() },
  }
  const obj = { getReader: () => reader }
  obj[Symbol.asyncIterator] = async function* () {
    for (;;) {
      const r = await reader.read()
      if (r.done) return
      yield r.value
    }
  }
  obj.pipeThrough = () => obj
  return obj
}

function decodeStream(res, encoding) {
  const enc = String(encoding || '').toLowerCase()
  if (enc === 'gzip') return res.pipe(zlib.createGunzip())
  if (enc === 'deflate') return res.pipe(zlib.createInflate())
  if (enc === 'br') return res.pipe(zlib.createBrotliDecompress())
  return res
}

function doFetch(input, init = {}, redirects = 0) {
  return new Promise((resolve, reject) => {
    let u
    try { u = new URL(typeof input === 'string' ? input : input.url || String(input)) } catch (e) { return reject(e) }
    const method = String(init.method || (input && input.method) || 'GET').toUpperCase()
    const headers = headersToObject(init.headers || (input && input.headers))
    if (!Object.keys(headers).some(k => k.toLowerCase() === 'user-agent')) headers['user-agent'] = 'Magpie/1.4.2'
    headers['accept-encoding'] = 'identity'

    let body = init.body
    if (body && typeof body !== 'string' && !Buffer.isBuffer(body)) {
      if (body instanceof URLSearchParams) body = body.toString()
      else if (body instanceof Uint8Array) body = Buffer.from(body)
      else if (typeof body === 'object') { body = JSON.stringify(body); if (!Object.keys(headers).some(k => k.toLowerCase() === 'content-type')) headers['content-type'] = 'application/json' }
    }
    if (body) headers['content-length'] = String(Buffer.byteLength(body))

    const opts = { method, headers, timeout: init.timeout || 0 }
    const fn = u.protocol === 'https:' ? httpsRequest : httpRequest
    const req = fn(u, opts, (res) => {
      const loc = res.headers.location
      if (init.redirect !== 'manual' && loc && res.statusCode >= 300 && res.statusCode < 400 && redirects < 6) {
        res.resume()
        const next = new URL(loc, u).toString()
        return resolve(doFetch(next, { ...init, method: res.statusCode === 303 ? 'GET' : method, body: res.statusCode === 303 ? undefined : body }, redirects + 1))
      }
      const stream = decodeStream(res, res.headers['content-encoding'])
      const isSSE = String(res.headers['content-type'] || '').includes('text/event-stream')
      if (isSSE) {
        resolve(new SimpleResponse({ status: res.statusCode, statusText: res.statusMessage || '', headers: res.headers, stream, url: u.toString() }))
        return
      }
      const chunks = []
      stream.on('data', (c) => chunks.push(c))
      stream.on('end', () => resolve(new SimpleResponse({ status: res.statusCode, statusText: res.statusMessage || '', headers: res.headers, buffer: Buffer.concat(chunks), url: u.toString() })))
      stream.on('error', reject)
    })
    req.on('error', reject)
    if (init.signal) {
      const onAbort = () => { req.destroy(Object.assign(new Error('aborted'), { name: 'AbortError' })) }
      if (init.signal.aborted) onAbort()
      else init.signal.addEventListener('abort', onAbort, { once: true })
    }
    if (body) req.write(body)
    req.end()
  })
}

G.fetch = (input, init) => doFetch(input, init)
if (!G.Headers) G.Headers = SimpleHeaders
if (!G.Response) G.Response = SimpleResponse
if (!G.FormData) { G.FormData = class FormData { constructor() { this._e = [] } append(k, v) { this._e.push([k, v]) } entries() { return this._e[Symbol.iterator]() } } }
