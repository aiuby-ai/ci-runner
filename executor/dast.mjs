// Executor do teste seguro de API (DAST), modo `dast` do executor-ci 0.3.0 (ADR-E06, docs/developers/api-security.md).
// A imagem é "burra": executa a lista de requisições que a plataforma decidiu e devolve as respostas
// brutas, truncadas, num retorno assinado. Quem avalia (achados) é a plataforma (lib/api-security/dast.ts).
//
// Barreiras daqui (a plataforma já conferiu; esta é a segunda):
//   - só GET, HEAD e OPTIONS; nenhum corpo; cabeçalhos de uma lista fechada (sem cookie, sem authorization);
//   - toda URL na MESMA origem HTTPS do plano (esquema, host e porta), sem usuário/senha;
//   - redirecionamento NUNCA é seguido (o 3xx volta como resposta, com o Location truncado);
//   - endereço interno recusado (mesmas faixas de lib/net/ssrf.ts, cópia em dast-blocklist.json), inclusive
//     depois da resolução DNS (todas as respostas do DNS conferidas);
//   - tempo por requisição, intervalo entre elas, teto de requisições (≤ 100) e prazo total;
//   - sem cookie jar nem credencial: cada requisição é uma conexão nova (agent: false).
//
// Entrada: EXECUTOR_JOB_ID, EXECUTOR_DAST_PLAN (base64url), EXECUTOR_DEADLINE_SECONDS, EXECUTOR_CALLBACK_URL;
// segredo HMAC e token pela entrada padrão (duas linhas), nunca pelo ambiente. EXECUTOR_LAB=1 (só
// laboratório e testes, a plataforma nunca manda) aceita HTTP e rede privada; metadados (169.254/16) nunca.
import { createHmac } from 'node:crypto'
import { lookup as dnsLookup } from 'node:dns'
import { readFileSync } from 'node:fs'
import http from 'node:http'
import https from 'node:https'
import net from 'node:net'
import { pathToFileURL } from 'node:url'

export const SAFE_METHODS = new Set(['GET', 'HEAD', 'OPTIONS'])
export const ALLOWED_HEADERS = new Set(['accept', 'origin', 'access-control-request-method'])
export const HARD_MAX_REQUESTS = 100
export const MAX_PLAN_CHARS = 24 * 1024
export const MAX_BODY = 16 * 1024
export const MAX_RESULT_BYTES = 900 * 1024
const MAX_HEADERS = 60
const MAX_HEADER_VALUE = 1024
const USER_AGENT = 'AIUBY-API-Security-Safe-Test/1 (+https://aiuby.com/docs)'
const CALLBACK = /^https:\/\/[A-Za-z0-9.-]+(:[0-9]{2,5})?\/api\/platform\/api-security\/test-runs\/([0-9a-f-]{36})\/result$/

const RANGES = JSON.parse(readFileSync(new URL('./dast-blocklist.json', import.meta.url), 'utf8'))
const BLOCKED = new net.BlockList()
for (const [n, p] of RANGES.v4) BLOCKED.addSubnet(n, p, 'ipv4')
for (const [n, p] of RANGES.v6) BLOCKED.addSubnet(n, p, 'ipv6')
const METADATA = new net.BlockList()
METADATA.addSubnet('169.254.0.0', 16, 'ipv4')

export class PlanError extends Error {}

export function isForbiddenAddress(address, lab = false) {
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/i.exec(address)
  const ip = mapped ? mapped[1] : address
  const family = net.isIP(ip) === 6 ? 'ipv6' : 'ipv4'
  if (lab) return family === 'ipv4' && METADATA.check(ip, 'ipv4')
  return BLOCKED.check(ip, family)
}

/** Confere o plano inteiro antes da primeira requisição. Qualquer coisa fora da regra = recusa. */
export function parsePlan(encoded, { lab = false } = {}) {
  if (typeof encoded !== 'string' || encoded.length === 0 || encoded.length > MAX_PLAN_CHARS) throw new PlanError('plano ausente ou grande demais')
  let plan
  try {
    plan = JSON.parse(Buffer.from(encoded, 'base64url').toString('utf8'))
  } catch {
    throw new PlanError('plano não é JSON em base64url')
  }
  if (!plan || plan.v !== 1 || typeof plan.origin !== 'string' || !Array.isArray(plan.r)) throw new PlanError('plano fora do formato')
  const origin = new URL(plan.origin)
  if (origin.origin !== plan.origin) throw new PlanError('origem não canônica')
  if (origin.protocol !== 'https:' && !(lab && origin.protocol === 'http:')) throw new PlanError('origem precisa ser HTTPS')
  if (plan.r.length < 1 || plan.r.length > HARD_MAX_REQUESTS) throw new PlanError('quantidade de requisições fora do teto')
  const int = (v, min, max) => Number.isInteger(v) && v >= min && v <= max
  if (!int(plan.interval_ms, 0, 10_000) || !int(plan.timeout_ms, 1000, 15_000) || !int(plan.max_body, 0, MAX_BODY)) throw new PlanError('limites fora do formato')
  const requests = plan.r.map((r) => checkRequest(plan.origin, r))
  return { origin: plan.origin, intervalMs: plan.interval_ms, timeoutMs: plan.timeout_ms, maxBody: plan.max_body, requests }
}

/** Uma requisição: método seguro, mesma origem, sem credencial, só cabeçalhos da lista. */
export function checkRequest(origin, r) {
  if (!r || typeof r !== 'object' || !SAFE_METHODS.has(r.m)) throw new PlanError('método não permitido')
  let url
  try {
    url = new URL(r.u)
  } catch {
    throw new PlanError('URL inválida')
  }
  if (url.origin !== origin) throw new PlanError('URL fora da origem autorizada')
  if (url.username || url.password) throw new PlanError('URL com credencial')
  const headers = {}
  for (const [k, v] of Object.entries(r.h ?? {})) {
    const name = String(k).toLowerCase()
    if (!ALLOWED_HEADERS.has(name) || typeof v !== 'string' || v.length > 200 || /[\r\n\0]/.test(v)) throw new PlanError(`cabeçalho não permitido: ${name.slice(0, 40)}`)
    headers[name] = v
  }
  return { method: r.m, url: url.href, headers }
}

/** `lookup` do http(s): resolve e recusa se QUALQUER endereço for interno (sem rebinding entre checagem e conexão). */
export function safeLookup(lab) {
  return (hostname, options, callback) => {
    dnsLookup(hostname, { ...options, all: true }, (error, addresses) => {
      if (error) return callback(error)
      if (!addresses.length || addresses.some((a) => isForbiddenAddress(a.address, lab))) {
        const e = new Error('blocked_address')
        e.code = 'EAIUBYBLOCKED'
        return callback(e)
      }
      if (options && options.all) return callback(null, addresses)
      return callback(null, addresses[0].address, addresses[0].family)
    })
  }
}

const errorCode = (e) => {
  if (e?.code === 'EAIUBYBLOCKED') return 'blocked_address'
  if (e?.code === 'ETIMEDOUT' || e?.message === 'timeout') return 'timeout'
  if (/CERT|SSL|TLS|ERR_TLS/i.test(String(e?.code ?? ''))) return 'tls_error'
  if (e?.code === 'ENOTFOUND' || e?.code === 'EAI_AGAIN') return 'dns_error'
  return 'network_error'
}

const cleanHeaders = (raw) => {
  const out = {}
  for (const [k, v] of Object.entries(raw)) {
    if (Object.keys(out).length >= MAX_HEADERS) break
    // Cookie do alvo nunca sai daqui (não guardamos sessão nem dado pessoal da resposta).
    if (k === 'set-cookie') continue
    out[k.slice(0, 64)] = (Array.isArray(v) ? v.join(', ') : String(v ?? '')).slice(0, MAX_HEADER_VALUE)
  }
  return out
}

/** Executa UMA requisição. Nunca segue redirecionamento; corta o corpo; resolve sempre (nunca rejeita). */
export function sendOnce(req, { timeoutMs, maxBody, lab = false }) {
  return new Promise((resolve) => {
    const url = new URL(req.url)
    let done = false
    let timer = null
    const settle = (value) => {
      if (done) return
      done = true
      if (timer) clearTimeout(timer)
      resolve(value)
    }
    const fail = (e) => settle({ status: null, headers: {}, body: '', tls: null, error: errorCode(e) })
    if (net.isIP(url.hostname.replace(/^\[|\]$/g, '')) && isForbiddenAddress(url.hostname.replace(/^\[|\]$/g, ''), lab)) return fail({ code: 'EAIUBYBLOCKED' })
    const mod = url.protocol === 'https:' ? https : http
    const request = mod.request(url, {
      method: req.method,
      headers: { ...req.headers, 'user-agent': USER_AGENT, connection: 'close' },
      agent: false,
      lookup: safeLookup(lab),
      rejectUnauthorized: true,
    }, (res) => {
      const tls = typeof res.socket?.getProtocol === 'function' ? res.socket.getProtocol() : null
      const chunks = []
      let size = 0
      const finish = () => settle({
        status: res.statusCode ?? null, headers: cleanHeaders(res.headers), body: Buffer.concat(chunks).toString('utf8').slice(0, maxBody), tls: tls ?? null, error: null,
      })
      res.on('data', (chunk) => {
        if (size >= maxBody) return
        chunks.push(chunk.subarray(0, maxBody - size))
        size += chunk.length
        // Já temos o bastante: corta a conexão e devolve o que leu.
        if (size >= maxBody) {
          finish()
          res.destroy()
        }
      })
      res.on('end', finish)
      res.on('close', finish)
      res.on('error', finish)
    })
    timer = setTimeout(() => {
      request.destroy()
      fail({ message: 'timeout' })
    }, timeoutMs)
    request.on('error', fail)
    request.end()
  })
}

/**
 * Executa o plano em ordem, com intervalo e prazo. Passado o prazo, as que faltam saem como
 * `deadline` (não feitas). `send` e `sleep` são injetáveis (testes).
 */
export async function runPlan(plan, { deadlineMs, lab = false, send = sendOnce, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), now = () => Date.now() } = {}) {
  const start = now()
  const responses = []
  for (const [i, req] of plan.requests.entries()) {
    if (i > 0 && plan.intervalMs > 0) await sleep(plan.intervalMs)
    if (now() - start + plan.timeoutMs > deadlineMs) {
      responses.push({ i, status: null, headers: {}, body: '', tls: null, error: 'deadline' })
      continue
    }
    const res = await send(req, { timeoutMs: plan.timeoutMs, maxBody: plan.maxBody, lab })
    responses.push({ i, ...res })
  }
  return responses
}

/** Corpo do retorno; encolhe os corpos das respostas até caber no teto. */
export function buildResult(jobId, status, error, startedAt, responses) {
  let cap = MAX_BODY
  for (;;) {
    const body = JSON.stringify({
      version: 1, kind: 'api_dast', job_id: jobId, status, error, started_at: startedAt, finished_at: new Date().toISOString(),
      responses: responses.map((r) => ({ ...r, body: r.body.slice(0, cap) })),
    })
    if (Buffer.byteLength(body) <= MAX_RESULT_BYTES || cap === 0) return body
    cap = cap > 512 ? Math.floor(cap / 2) : 0
  }
}

export const sign = (secret, timestamp, body) => createHmac('sha256', secret).update(`${timestamp}.${body}`).digest('hex')

async function deliver(callbackUrl, secret, token, jobId, body) {
  const timestamp = String(Math.floor(Date.now() / 1000))
  const signature = `v1=${sign(secret, timestamp, body)}`
  if (!callbackUrl) {
    // Modo de prova: o JSON assinado vai para o log da execução.
    process.stdout.write(`${JSON.stringify({ timestamp, signature, body: JSON.parse(body) })}\n`)
    return true
  }
  for (let attempt = 0; attempt < 4; attempt += 1) {
    try {
      const res = await fetch(callbackUrl, {
        method: 'POST', redirect: 'error', signal: AbortSignal.timeout(30_000),
        headers: {
          'content-type': 'application/json', 'user-agent': 'AIUBY-Executor-CI/1', 'x-aiuby-delivery': jobId, 'x-aiuby-event': 'executor.dast.result',
          'x-aiuby-timestamp': timestamp, 'x-aiuby-signature': signature, 'x-aiuby-executor-token': token,
        },
        body,
      })
      console.error(`[executor-dast] retorno: HTTP ${res.status}`)
      if (res.ok) return true
      if (res.status >= 400 && res.status < 500) return false
    } catch (e) {
      console.error(`[executor-dast] retorno falhou (${e?.name ?? 'erro'})`)
    }
    await new Promise((r) => setTimeout(r, 5000))
  }
  return false
}

async function main() {
  const env = process.env
  const lab = env.EXECUTOR_LAB === '1'
  const [secret = '', token = ''] = readFileSync(0, 'utf8').split('\n')
  const jobId = env.EXECUTOR_JOB_ID ?? ''
  const callbackUrl = env.EXECUTOR_CALLBACK_URL ?? ''
  if (!/^[0-9a-f-]{36}$/.test(jobId) || !secret) {
    console.error('[executor-dast] EXECUTOR_JOB_ID ou segredo ausente')
    process.exit(2)
  }
  if (callbackUrl) {
    const m = CALLBACK.exec(callbackUrl)
    if (!m || m[2] !== jobId || !token) {
      console.error('[executor-dast] EXECUTOR_CALLBACK_URL inválida')
      process.exit(2)
    }
  }
  const deadlineSeconds = Math.min(Math.max(Number(env.EXECUTOR_DEADLINE_SECONDS) || 240, 30), 840)
  const startedAt = new Date().toISOString()
  let plan
  try {
    plan = parsePlan(env.EXECUTOR_DAST_PLAN ?? '', { lab })
  } catch (e) {
    console.error(`[executor-dast] plano recusado: ${e instanceof PlanError ? e.message : 'erro'}`)
    const ok = await deliver(callbackUrl, secret, token, jobId, buildResult(jobId, 'failed', 'invalid_plan', startedAt, []))
    process.exit(ok ? 0 : 1)
  }
  const responses = await runPlan(plan, { deadlineMs: (deadlineSeconds - 20) * 1000, lab })
  const made = responses.filter((r) => r.error !== 'deadline').length
  console.error(`[executor-dast] ${made}/${plan.requests.length} requisições a ${new URL(plan.origin).host}`)
  const ok = await deliver(callbackUrl, secret, token, jobId, buildResult(jobId, 'ok', null, startedAt, responses))
  process.exit(ok ? 0 : 1)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((e) => {
    console.error(`[executor-dast] erro: ${e?.name ?? 'erro'}`)
    process.exit(1)
  })
}
