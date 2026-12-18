// Gerador de carga GERENCIADO (modo `load` do executor-ci 0.21.0, Lote 5 item C, docs/developers/load-managed.md).
// A imagem é "burra": gera o tráfego que a plataforma decidiu (cenários já presos a uma origem com posse verificada ou
// a uma aplicação do Compute da própria organização) e devolve só as medidas, num retorno assinado. Quem dá o veredito
// é a plataforma (lib/resilience-ops/managed/ingest.ts).
//
// Barreiras daqui (a plataforma já conferiu; esta é a segunda):
//   - só GET e HEAD; nenhum corpo; nenhum cabeçalho além do user-agent (sem cookie, sem authorization);
//   - toda URL HTTPS, sem usuário/senha; redirecionamento NUNCA é seguido (o 3xx conta como resposta);
//   - endereço interno recusado depois da resolução DNS (mesma lista do dast.mjs, todas as respostas conferidas);
//   - teto de RPS somado (≤ 50), de duração por cenário (≤ 300 s), de cenários (≤ 5), de requisições em voo e prazo total;
//   - sem cookie jar nem credencial: cada requisição é uma conexão nova (agent: false); o corpo da resposta é descartado.
//
// Entrada: EXECUTOR_JOB_ID, EXECUTOR_LOAD_PLAN (base64url), EXECUTOR_DEADLINE_SECONDS, EXECUTOR_CALLBACK_URL; segredo HMAC
// e token pela entrada padrão (duas linhas), nunca pelo ambiente. EXECUTOR_LAB=1 (só laboratório e testes) aceita HTTP e
// rede privada; metadados (169.254/16) nunca.
import http from 'node:http'
import https from 'node:https'
import net from 'node:net'
import { readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { isForbiddenAddress, safeLookup, sign } from './dast.mjs'

export const LOAD_HARD = { maxRps: 50, maxSeconds: 300, maxScenarios: 5, maxInflight: 200, maxPlanChars: 16 * 1024 }
const USER_AGENT = 'AIUBY-Load-Test/1 (+https://aiuby.com/docs)'
const NAME = /^[a-z0-9][a-z0-9-]{0,39}$/
const PHASES = new Set(['warmup', 'plateau', 'peak', 'rampdown'])
const CALLBACK = /^https:\/\/[A-Za-z0-9.-]+(:[0-9]{2,5})?\/api\/platform\/resilience\/load-runs\/([0-9a-f-]{36})\/result$/
const MAX_SERIES = 300

export class PlanError extends Error {}
const isInt = (v, min, max) => Number.isInteger(v) && v >= min && v <= max

/** Confere o plano inteiro antes da primeira requisição. Qualquer coisa fora da regra = recusa. */
export function parseLoadPlan(encoded, { lab = false } = {}) {
  if (typeof encoded !== 'string' || encoded.length === 0 || encoded.length > LOAD_HARD.maxPlanChars) throw new PlanError('plano ausente ou grande demais')
  let plan
  try {
    plan = JSON.parse(Buffer.from(encoded, 'base64url').toString('utf8'))
  } catch {
    throw new PlanError('plano não é JSON em base64url')
  }
  if (!plan || plan.v !== 1 || !Array.isArray(plan.s)) throw new PlanError('plano fora do formato')
  if (plan.s.length < 1 || plan.s.length > LOAD_HARD.maxScenarios) throw new PlanError('quantidade de cenários fora do teto')
  if (!isInt(plan.timeout_ms, 1000, 15_000)) throw new PlanError('tempo por requisição fora do formato')
  const maxRps = Math.min(isInt(plan.max_rps, 1, LOAD_HARD.maxRps) ? plan.max_rps : LOAD_HARD.maxRps, LOAD_HARD.maxRps)
  const maxSeconds = Math.min(isInt(plan.max_seconds, 1, LOAD_HARD.maxSeconds) ? plan.max_seconds : LOAD_HARD.maxSeconds, LOAD_HARD.maxSeconds)
  const names = new Set()
  let total = 0
  const scenarios = plan.s.map((s) => {
    if (!s || typeof s !== 'object' || !NAME.test(String(s.name)) || names.has(s.name)) throw new PlanError('nome de cenário inválido ou repetido')
    names.add(s.name)
    if (s.method !== 'GET' && s.method !== 'HEAD') throw new PlanError('método não permitido')
    let url
    try {
      url = new URL(s.url)
    } catch {
      throw new PlanError('URL inválida')
    }
    if (url.protocol !== 'https:' && !(lab && url.protocol === 'http:')) throw new PlanError('só HTTPS')
    if (url.username || url.password) throw new PlanError('URL com credencial')
    if (!isInt(s.rps, 1, maxRps) || !isInt(s.durationSeconds, 1, maxSeconds)) throw new PlanError('RPS ou duração fora do teto')
    let phases = null
    if (s.phases !== undefined && s.phases !== null) {
      if (!Array.isArray(s.phases) || s.phases.length < 1 || s.phases.length > 5) throw new PlanError('fases fora do formato')
      let secs = 0
      phases = s.phases.map((ph) => {
        if (!ph || !PHASES.has(ph.name) || !isInt(ph.durationSeconds, 1, maxSeconds) || !isInt(ph.rpsPercent, 1, 100)) throw new PlanError('fase fora do formato')
        secs += ph.durationSeconds
        return { name: ph.name, durationSeconds: ph.durationSeconds, rpsPercent: ph.rpsPercent }
      })
      if (secs !== s.durationSeconds) throw new PlanError('fases não somam a duração')
    }
    total += s.rps
    return { name: s.name, method: s.method, url: url.href, rps: s.rps, durationSeconds: s.durationSeconds, phases }
  })
  if (total > maxRps) throw new PlanError('RPS somado acima do teto')
  return { timeoutMs: plan.timeout_ms, scenarios }
}

/** UMA requisição: sem seguir redirecionamento, corpo descartado, resolve sempre com { ms, status, ok }. */
export function hitOnce(req, { timeoutMs, lab = false, now = () => performance.now() }) {
  return new Promise((resolve) => {
    const url = new URL(req.url)
    const t0 = now()
    let done = false
    let timer = null
    const settle = (status) => {
      if (done) return
      done = true
      if (timer) clearTimeout(timer)
      resolve({ ms: Math.round((now() - t0) * 100) / 100, status, ok: status !== null && status < 400 })
    }
    const host = url.hostname.replace(/^\[|\]$/g, '')
    if (net.isIP(host) && isForbiddenAddress(host, lab)) return settle(null)
    const mod = url.protocol === 'https:' ? https : http
    const request = mod.request(url, {
      method: req.method, headers: { 'user-agent': USER_AGENT, connection: 'close' }, agent: false, lookup: safeLookup(lab), rejectUnauthorized: true,
    }, (res) => {
      const status = res.statusCode ?? null
      res.on('data', () => undefined)
      res.on('end', () => settle(status))
      res.on('close', () => settle(status))
      res.on('error', () => settle(status))
    })
    timer = setTimeout(() => {
      request.destroy()
      settle(null)
    }, timeoutMs)
    request.on('error', () => settle(null))
    request.end()
  })
}

const pct = (sorted, p) => (sorted.length ? sorted[Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1)] : null)

/** Resumo no formato LoadSummary do agente (infra/delivery-agent/load.mjs): a plataforma usa o mesmo veredito. */
export function summarize(name, samples, seconds) {
  const ms = samples.map((s) => s.ms).sort((a, b) => a - b)
  const statuses = {}
  for (const s of samples) {
    const k = String(s.status ?? 'erro')
    if (statuses[k] !== undefined || Object.keys(statuses).length < 40) statuses[k] = (statuses[k] ?? 0) + 1
  }
  const errors = samples.filter((s) => !s.ok).length
  return {
    name, requests: samples.length, errors, errorRate: samples.length ? errors / samples.length : 0,
    p50: pct(ms, 50), p95: pct(ms, 95), p99: pct(ms, 99), maxMs: ms.length ? ms[ms.length - 1] : null,
    achievedRps: seconds > 0 ? Math.round((samples.length / seconds) * 100) / 100 : 0, statuses,
  }
}

/** Plano de envio: [instante relativo em ms, fase]. */
export function schedule(s) {
  const phases = s.phases?.length ? s.phases : [{ name: null, durationSeconds: s.durationSeconds, rpsPercent: 100 }]
  const out = []
  let offset = 0
  for (const ph of phases) {
    const rps = Math.max(1, Math.round((s.rps * ph.rpsPercent) / 100))
    for (let i = 0; i < rps * ph.durationSeconds; i += 1) out.push([offset + (i * 1000) / rps, ph.name])
    offset += ph.durationSeconds * 1000
  }
  return out
}

function seriesOf(samples) {
  const buckets = new Map()
  for (const x of samples) buckets.set(x.second, [...(buckets.get(x.second) ?? []), x])
  return [...buckets.keys()].sort((a, b) => a - b).slice(0, MAX_SERIES).map((t) => {
    const b = buckets.get(t)
    return { t, requests: b.length, errors: b.filter((x) => !x.ok).length, p95: pct(b.map((x) => x.ms).sort((a, c) => a - c), 95) }
  })
}

/** Um cenário: cada requisição no instante do plano; até `maxInflight` em voo; para no prazo (as que faltam não saem). */
export async function runScenario(s, { timeoutMs, deadlineAt, lab = false, send = hitOnce, now = () => performance.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)) }) {
  const start = now()
  const pending = []
  const samples = []
  let inflight = 0
  for (const [at, phase] of schedule(s)) {
    const wait = start + at - now()
    if (wait > 0) await sleep(wait)
    if (Date.now() >= deadlineAt) break
    const second = Math.floor(at / 1000)
    if (inflight >= LOAD_HARD.maxInflight) {
      samples.push({ ms: 0, status: null, ok: false, phase, second })
      continue
    }
    inflight += 1
    pending.push(send({ method: s.method, url: s.url }, { timeoutMs, lab }).then((r) => {
      inflight -= 1
      samples.push({ ...r, phase, second })
    }))
  }
  await Promise.all(pending)
  const summary = { ...summarize(s.name, samples, Math.max((now() - start) / 1000, s.durationSeconds)), series: seriesOf(samples) }
  if (!s.phases?.length) return summary
  const phases = s.phases.map((ph) => {
    const { name: _n, statuses: _s, ...rest } = summarize(ph.name, samples.filter((x) => x.phase === ph.name), ph.durationSeconds)
    return { phase: ph.name, ...rest }
  })
  return { ...summary, phases }
}

export function buildResult(jobId, status, error, startedAt, seconds, scenarios) {
  return JSON.stringify({ version: 1, kind: 'load_managed', job_id: jobId, status, error, started_at: startedAt, finished_at: new Date().toISOString(), seconds: Math.round(seconds * 10) / 10, scenarios })
}

async function deliver(callbackUrl, secret, token, jobId, body) {
  const timestamp = String(Math.floor(Date.now() / 1000))
  const signature = `v1=${sign(secret, timestamp, body)}`
  if (!callbackUrl) {
    process.stdout.write(`${JSON.stringify({ timestamp, signature, body: JSON.parse(body) })}\n`)
    return true
  }
  for (let attempt = 0; attempt < 4; attempt += 1) {
    try {
      const res = await fetch(callbackUrl, {
        method: 'POST', redirect: 'error', signal: AbortSignal.timeout(30_000),
        headers: {
          'content-type': 'application/json', 'user-agent': 'AIUBY-Executor-CI/1', 'x-aiuby-delivery': jobId, 'x-aiuby-event': 'executor.load.result',
          'x-aiuby-timestamp': timestamp, 'x-aiuby-signature': signature, 'x-aiuby-executor-token': token,
        },
        body,
      })
      console.error(`[executor-load] retorno: HTTP ${res.status}`)
      if (res.ok) return true
      if (res.status >= 400 && res.status < 500) return false
    } catch (e) {
      console.error(`[executor-load] retorno falhou (${e?.name ?? 'erro'})`)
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
    console.error('[executor-load] EXECUTOR_JOB_ID ou segredo ausente')
    process.exit(2)
  }
  if (callbackUrl) {
    const m = CALLBACK.exec(callbackUrl)
    if (!m || m[2] !== jobId || !token) {
      console.error('[executor-load] EXECUTOR_CALLBACK_URL inválida')
      process.exit(2)
    }
  }
  const deadlineSeconds = Math.min(Math.max(Number(env.EXECUTOR_DEADLINE_SECONDS) || 360, 30), 840)
  const startedAt = new Date().toISOString()
  const t0 = Date.now()
  let plan
  try {
    plan = parseLoadPlan(env.EXECUTOR_LOAD_PLAN ?? '', { lab })
  } catch (e) {
    console.error(`[executor-load] plano recusado: ${e instanceof PlanError ? e.message : 'erro'}`)
    const ok = await deliver(callbackUrl, secret, token, jobId, buildResult(jobId, 'failed', 'invalid_plan', startedAt, 0, []))
    process.exit(ok ? 0 : 1)
  }
  // Cenários ao mesmo tempo (o teto de RPS vale somado); para 20 s antes do prazo para entregar o retorno.
  const deadlineAt = t0 + (deadlineSeconds - 20) * 1000
  const scenarios = await Promise.all(plan.scenarios.map((s) => runScenario(s, { timeoutMs: plan.timeoutMs, deadlineAt, lab })))
  console.error(`[executor-load] ${scenarios.map((s) => `${s.name}: ${s.requests} req, p95 ${s.p95 ?? '-'} ms`).join('; ')}`)
  const ok = await deliver(callbackUrl, secret, token, jobId, buildResult(jobId, 'ok', null, startedAt, (Date.now() - t0) / 1000, scenarios))
  process.exit(ok ? 0 : 1)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((e) => {
    console.error(`[executor-load] erro: ${e?.name ?? 'erro'}`)
    process.exit(1)
  })
}
