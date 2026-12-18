// Runner próprio da AIUBY (lote 31): agente pull que roda numa VM ou num Pod do cliente, chama a plataforma por
// HTTPS de saída com a chave do runner (`ci:runner`) e executa o job que pediu os rótulos dele.
//
//   AIUBY_URL                  https://aiuby.com (padrão)
//   AIUBY_RUNNER_TOKEN_FILE    arquivo com a chave do runner (emitida no cadastro, aparece uma vez)
//   AIUBY_RUNNER_WORKDIR       /var/lib/aiuby-runner (padrão): cache e arquivos temporários dos jobs
//   AIUBY_RUNNER_IMAGE_NODE22  (opcional desde a 0.6.0) troca a imagem pública do executor de CI por um espelho seu;
//   AIUBY_RUNNER_IMAGE_PYTHON312, AIUBY_RUNNER_IMAGE_GO126, AIUBY_RUNNER_IMAGE_JAVA21, AIUBY_RUNNER_IMAGE_DOTNET8,
//   AIUBY_RUNNER_IMAGE_RUBY33 (a flutter344 não tem imagem pública: só com a variável)
//   AIUBY_DB_<BANCO>           conexão do banco <banco> (slug em maiúsculas, - vira _) para `db_apply`; fica SÓ
//                              aqui e o runner escolhe pelo banco do rascunho aprovado, nunca pelo pedido
//   AIUBY_RUNNER_KINDS         tipos de job que este runner atende (ex.: `ansible`); um runner só de Ansible
//                              roda sem dind e sem AIUBY_DB_* (revisão M2). Ausente: todos
//   AIUBY_RUNNER_MEMORY/CPUS/PIDS  limites de cada contêiner de job e de serviço (padrão 4g, 2, 1024)
//
// Tipos de job: `pipeline` (o executor de CI num contêiner Docker, com serviços auxiliares na mesma rede e o
// cache montado em /aiuby-cache), `ansible` (ansible-playbook, por padrão --check --diff), `db_apply` (psql
// numa transação), `db_plan` (lê os changelogs Flyway/Liquibase da branch do banco e devolve o plano, só
// leitura) e `db_changeset` (aplica o plano aprovado no mesmo commit, conferindo o hash; na falha desfaz as
// já aplicadas do lote) e `code` (0.5.0: o agente do Code Automation num ambiente com runner próprio; o mesmo executor
// do `pipeline` no modo patch, sem cache e sem serviços). Precisa de docker (pipeline), git + ansible-playbook (ansible) e git + psql (banco).
import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmod, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { applyChangesets, changesetsOf, planHash } from './changesets.mjs'
import { cacheArchiveProblem, cachePlan, connectionProblem, containerHardening, dbConnectionEnv, decodeSpec, envFile, executorImage, executorSpec, isCommitSha, isDatabaseSlug, isRelativePath, migrationSqlProblem, parseDockerStats, runnerKinds, servicesOf, tail, VERSION } from './lib.mjs'

const BASE = (process.env.AIUBY_URL ?? 'https://aiuby.com').replace(/\/+$/, '')
if (!BASE.startsWith('https://')) throw new Error('AIUBY_URL precisa ser https:// (a chave do runner vai no cabeçalho)')
const WORK = process.env.AIUBY_RUNNER_WORKDIR ?? '/var/lib/aiuby-runner'
const HEARTBEAT_MS = 15_000
const PULL_TIMEOUT_MS = 15 * 60_000
const TOKEN = (await readFile(process.env.AIUBY_RUNNER_TOKEN_FILE ?? '/etc/aiuby-runner/key', 'utf8')).trim()
const API = `${BASE}/api/platform/delivery-ops/runner`
const KINDS = runnerKinds(process.env.AIUBY_RUNNER_KINDS)

async function call(path, init = {}) {
  const res = await fetch(`${API}${path}`, { ...init, redirect: 'error', signal: AbortSignal.timeout(60_000), headers: { authorization: `Bearer ${TOKEN}`, ...(init.headers ?? {}) } })
  return res
}
const postJson = async (path, body) => {
  const res = await call(path, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) })
  if (!res.ok) throw new Error(`plataforma respondeu ${res.status} em ${path}`)
  return res.json()
}

/** Ambiente dos comandos: sem a chave do runner nem AIUBY_DB_*. DOCKER_*: o endereço do dind (Kubernetes) ou de um Docker remoto. */
const BASE_ENV = Object.fromEntries(['PATH', 'HOME', 'DOCKER_HOST', 'DOCKER_TLS_VERIFY', 'DOCKER_CERT_PATH'].filter((k) => process.env[k]).map((k) => [k, process.env[k]]))

/** Roda um comando; devolve código e saída (stdout+stderr) limitada. `onSpawn` recebe o processo (cancelar). */
function run(cmd, args, { cwd, env, onSpawn, timeoutMs } = {}) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, { cwd, env: env ?? BASE_ENV, stdio: ['ignore', 'pipe', 'pipe'] })
    let out = ''
    const add = (b) => { out = (out + b.toString('utf8')).slice(-64 * 1024) }
    child.stdout.on('data', add)
    child.stderr.on('data', add)
    const timer = timeoutMs ? setTimeout(() => child.kill('SIGKILL'), timeoutMs) : null
    onSpawn?.(child)
    child.on('close', (code) => { if (timer) clearTimeout(timer); resolve({ code: code ?? 1, out }) })
    child.on('error', (e) => { if (timer) clearTimeout(timer); resolve({ code: 127, out: `${out}\n${e.message}` }) })
  })
}

/** Batimento com amostra de CPU/memória do contêiner; `cancel` da plataforma mata o job. */
function heartbeat(jobId, container, onCancel) {
  const timer = setInterval(async () => {
    let usage = {}
    if (container) {
      const s = await run('docker', ['stats', '--no-stream', '--format', '{{.CPUPerc}};{{.MemUsage}}', container])
      usage = parseDockerStats(s.out.trim()) ?? {}
    }
    try {
      const r = await postJson(`/jobs/${jobId}`, { type: 'heartbeat', ...usage })
      if (r.cancel) onCancel()
    } catch { /* sem rede: tenta no próximo */ }
  }, HEARTBEAT_MS)
  return () => clearInterval(timer)
}

async function restoreCache(job, plan, dir) {
  for (const kind of plan.kinds) {
    await mkdir(join(dir, kind), { recursive: true })
    const res = await call(`/jobs/${job.id}/cache?kind=${kind}&key=${encodeURIComponent(plan.key)}`)
    if (res.status !== 200) continue
    const file = join(dir, `${kind}.tgz`)
    const data = Buffer.from(await res.arrayBuffer())
    // Revisão M4: confere o sha256 devolvido e o conteúdo do tgz antes de extrair no host.
    if (createHash('sha256').update(data).digest('hex') !== res.headers.get('x-aiuby-sha256')) continue
    await writeFile(file, data)
    const names = await run('tar', ['-tzf', file])
    const verbose = await run('tar', ['-tvzf', file])
    const problem = names.code !== 0 || verbose.code !== 0 ? 'tgz ilegível' : cacheArchiveProblem(verbose.out, names.out, kind)
    if (problem) {
      console.error(`[aiuby-runner] cache ${kind} recusado: ${problem}`)
      await rm(file, { force: true })
      continue
    }
    await run('tar', ['-xzf', file, '-C', dir, '--no-same-owner', '--no-same-permissions'])
    await rm(file, { force: true })
  }
  await run('chmod', ['-R', 'a+rwX', dir])
}

async function saveCache(job, plan, dir) {
  for (const kind of plan.kinds) {
    const file = join(dir, `${kind}.tgz`)
    const packed = await run('tar', ['-czf', file, '-C', dir, kind])
    if (packed.code !== 0) continue
    const data = await readFile(file)
    await rm(file, { force: true })
    if (data.byteLength === 0 || data.byteLength > 50 * 1024 * 1024) continue
    await call(`/jobs/${job.id}/cache?kind=${kind}&key=${encodeURIComponent(plan.key)}`, { method: 'PUT', headers: { 'content-type': 'application/octet-stream' }, body: data })
  }
}

/** Baixa a imagem do executor fora do prazo do job. Nulo = pronta; senão, a saída do docker. */
async function pullIfMissing(image, onSpawn) {
  if ((await run('docker', ['image', 'inspect', image])).code === 0) return null
  const pulled = await run('docker', ['pull', '-q', image], { onSpawn, timeoutMs: PULL_TIMEOUT_MS })
  return pulled.code === 0 ? null : pulled.out || 'docker pull falhou'
}

/** O job grava o cache como outro usuário (10002): abre a permissão para o runner sem root empacotar e apagar. */
async function openCache(image, dir) {
  await run('docker', ['run', '--rm', ...containerHardening(process.env, 'executor'), '--network', 'none', '--entrypoint', '/bin/chmod', '-v', `${dir}:/aiuby-cache`, image, '-R', 'a+rwX', '/aiuby-cache'])
}

async function runPipeline(job, tmp) {
  const env = job.payload.env ?? {}
  const image = executorImage(job.payload.image, process.env)
  if (!image) return { state: 'failed', message: `AIUBY_RUNNER_IMAGE_${String(job.payload.image).toUpperCase()} ausente ou inválida neste runner` }
  const spec = decodeSpec(env.EXECUTOR_CI_SPEC)
  const name = `aiuby-job-${job.id.slice(0, 12)}`
  const network = `${name}-net`
  const plan = job.cache.enabled ? cachePlan(spec) : null
  const cacheDir = join(WORK, 'cache', job.id)
  const services = servicesOf(spec)
  const envPath = join(tmp, 'job.env')
  await writeFile(envPath, envFile(services.length ? { ...env, EXECUTOR_CI_SPEC: executorSpec(spec) } : env), { mode: 0o600 })
  let child = null
  let cancelled = false
  // 0.6.0: o batimento começa antes do download da imagem, que pode levar minutos na primeira vez.
  const stop = heartbeat(job.id, name, () => { cancelled = true; void run('docker', ['kill', name]); child?.kill('SIGKILL') })
  try {
    const missing = await pullIfMissing(image, (c) => { child = c })
    if (cancelled) return { state: 'failed', message: 'cancelado' }
    if (missing) return { state: 'failed', message: `imagem ${image} ausente; rode o instalador do runner com a linguagem do job`.slice(0, 300), log: tail(missing) }
    await run('docker', ['network', 'create', network])
    for (const s of services) {
      const sEnv = join(tmp, `svc-${s.name}.env`)
      await writeFile(sEnv, envFile(s.env), { mode: 0o600 })
      await run('docker', ['run', '-d', '--rm', ...containerHardening(process.env, 'service'), '--name', `${name}-${s.name}`, '--network', network, '--network-alias', s.name, '--env-file', sEnv, s.image])
    }
    if (plan) await restoreCache(job, plan, cacheDir)
    if (cancelled) return { state: 'failed', message: 'cancelado' }
    const r = await run('docker', ['run', '--rm', ...containerHardening(process.env, 'executor'), '--name', name, '--network', network, '--env-file', envPath, ...(plan ? ['-v', `${cacheDir}:/aiuby-cache`] : []), image],
      { onSpawn: (c) => { child = c }, timeoutMs: job.timeoutSeconds * 1000 })
    if (plan) await openCache(image, cacheDir)
    // O resultado do job (steps, testes, artefatos) já foi pelo retorno HMAC do executor; aqui é só o processo.
    if (r.code === 0 && plan && job.cache.write) await saveCache(job, plan, cacheDir)
    return { state: r.code === 0 ? 'succeeded' : 'failed', message: `executor saiu com ${r.code}`, log: tail(r.out, Object.values(env)) }
  } finally {
    stop()
    // Prazo estourado mata só o cliente do docker; o contêiner do job sai aqui.
    await run('docker', ['rm', '-f', name])
    for (const s of services) await run('docker', ['rm', '-f', `${name}-${s.name}`])
    await run('docker', ['network', 'rm', network])
    await rm(cacheDir, { recursive: true, force: true })
  }
}

async function runAnsible(job, tmp) {
  const p = job.payload
  if (!isRelativePath(p.playbook) || !isRelativePath(p.inventory) || !/^https:\/\/github\.com\/[A-Za-z0-9-]+\/[A-Za-z0-9._-]+$/.test(p.repoUrl ?? '')) return { state: 'failed', message: 'pedido inválido' }
  // Revisão M2: só o commit fixado no pedido (branch protegida/padrão conferida na plataforma).
  if (!isCommitSha(p.commitSha)) return { state: 'failed', message: 'pedido sem commit fixado' }
  const dir = join(tmp, 'repo')
  const gitEnv = { env: { PATH: process.env.PATH, HOME: process.env.HOME, GIT_TERMINAL_PROMPT: '0' } }
  await mkdir(dir)
  for (const args of [['init', '-q', dir], ['-C', dir, 'fetch', '-q', '--depth', '1', '--', p.repoUrl, p.commitSha], ['-C', dir, 'checkout', '-q', '--detach', 'FETCH_HEAD']]) {
    const step = await run('git', args, gitEnv)
    if (step.code !== 0) return { state: 'failed', message: 'git fetch do commit falhou', log: tail(step.out) }
  }
  let child = null
  const stop = heartbeat(job.id, null, () => child?.kill('SIGKILL'))
  const r = await run('ansible-playbook', ['-i', p.inventory, p.playbook, ...(p.check === false ? [] : ['--check', '--diff'])],
    // ansible.cfg do repositório ignorado e inventário só estático (sem script de inventário dinâmico).
    { cwd: dir, env: { PATH: process.env.PATH, HOME: process.env.HOME, ANSIBLE_NOCOLOR: '1', ANSIBLE_CONFIG: '/dev/null', ANSIBLE_INVENTORY_ENABLED: 'ini,yaml' }, onSpawn: (c) => { child = c }, timeoutMs: job.timeoutSeconds * 1000 })
  stop()
  return { state: r.code === 0 ? 'succeeded' : 'failed', message: `ansible-playbook saiu com ${r.code}`, log: tail(r.out) }
}

async function runDbApply(job) {
  const p = job.payload
  // M1: a conexão é a do banco do rascunho; o nome que vier no pedido precisa ser exatamente ela.
  if (!isDatabaseSlug(p.database) || p.connectionEnv !== dbConnectionEnv(p.database)) return { state: 'failed', message: 'banco e conexão não conferem' }
  const envName = dbConnectionEnv(p.database)
  if (!process.env[envName]) return { state: 'failed', message: `variável local ${envName.slice(0, 80)} ausente neste runner` }
  // A4: confere de novo e executa com -c (o psql não interpreta metacomando no texto de -c).
  const problem = migrationSqlProblem(p.sql)
  if (problem) return { state: 'failed', message: `migração recusada pelo runner: ${problem}` }
  const conn = process.env[envName]
  const r = await run('psql', ['-X', '-v', 'ON_ERROR_STOP=1', '--single-transaction', '-c', String(p.sql), conn], { env: { PATH: process.env.PATH, HOME: process.env.HOME }, timeoutMs: job.timeoutSeconds * 1000 })
  return { state: r.code === 0 ? 'succeeded' : 'failed', message: `psql saiu com ${r.code}`, log: tail(r.out, [conn]) }
}

const GIT_ENV = { PATH: process.env.PATH, HOME: process.env.HOME, GIT_TERMINAL_PROMPT: '0' }
const REPO_URL = /^https:\/\/github\.com\/[A-Za-z0-9-]+\/[A-Za-z0-9._-]+$/

/** Busca UM commit (ou a ponta da branch) sem histórico e lê os `.sql` da pasta do changelog. */
async function checkoutChangelog(p, tmp, ref) {
  if (!REPO_URL.test(p.repoUrl ?? '') || !isRelativePath(p.path) || !/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/.test(ref) || ref.includes('..')) throw new Error('pedido inválido')
  const dir = join(tmp, 'repo')
  for (const args of [['init', '-q', dir], ['-C', dir, 'fetch', '-q', '--depth', '1', '--', p.repoUrl, ref], ['-C', dir, 'checkout', '-q', 'FETCH_HEAD']]) {
    const r = await run('git', args, { env: GIT_ENV, timeoutMs: 120_000 })
    if (r.code !== 0) throw new Error(`git ${args.includes('fetch') ? 'fetch' : args[0] === 'init' ? 'init' : 'checkout'} falhou`)
  }
  const commit = (await run('git', ['-C', dir, 'rev-parse', 'HEAD'], { env: GIT_ENV })).out.trim()
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error('commit ilegível')
  // Link simbólico no repositório não leva a leitura para fora dele (um arquivo do host iria no plano).
  const root = await realpath(dir)
  const folder = await realpath(join(dir, p.path)).catch(() => null)
  if (!folder || (folder !== root && !folder.startsWith(`${root}/`))) throw new Error('pasta do changelog fora do repositório ou ausente')
  const names = (await readdir(folder)).filter((n) => n.endsWith('.sql'))
  const files = []
  for (const name of names.slice(0, 200)) {
    const info = await lstat(join(folder, name))
    if (info.isFile()) files.push({ name, content: await readFile(join(folder, name), 'utf8') })
  }
  return { commit, items: changesetsOf(p.tool, files) }
}

/** Plano (só leitura): commit da branch e os changesets com o hash do SQL. A plataforma decide o que falta aplicar. */
async function runDbPlan(job, tmp) {
  const p = job.payload
  try {
    const { commit, items } = await checkoutChangelog(p, tmp, p.branch)
    if (Buffer.byteLength(JSON.stringify(items)) > 1024 * 1024) throw new Error('changelog passa de 1 MB')
    return { state: 'succeeded', message: `${items.length} changesets em ${commit.slice(0, 12)}`, result: { commit, items } }
  } catch (error) {
    return { state: 'failed', message: `plano recusado: ${String(error?.message ?? error).slice(0, 200)}` }
  }
}

/**
 * Aplica o plano aprovado: busca o MESMO commit, confere o hash de cada changeset e o hash do plano (o que a
 * pessoa aprovou), confere o SQL e aplica um por vez (psql -c, uma transação cada). Falhou: com autoRollback,
 * desfaz as já aplicadas deste lote em ordem inversa. A conexão é a variável local do banco, nunca do pedido.
 */
async function runDbChangeset(job, tmp) {
  const p = job.payload
  if (!isDatabaseSlug(p.database) || p.connectionEnv !== dbConnectionEnv(p.database)) return { state: 'failed', message: 'banco e conexão não conferem' }
  const conn = process.env[p.connectionEnv]
  if (!conn) return { state: 'failed', message: `variável local ${p.connectionEnv.slice(0, 80)} ausente neste runner` }
  let found
  try {
    found = await checkoutChangelog(p, tmp, p.commit)
  } catch (error) {
    return { state: 'failed', message: `changelog ilegível: ${String(error?.message ?? error).slice(0, 200)}` }
  }
  if (found.commit !== p.commit) return { state: 'failed', message: 'o commit buscado não é o do plano aprovado' }
  const byVersion = new Map(found.items.map((i) => [i.version, i]))
  const items = []
  for (const want of p.items ?? []) {
    const have = byVersion.get(want.version)
    if (!have || have.upSha !== want.upSha || (have.downSha ?? null) !== (want.downSha ?? null)) return { state: 'failed', message: `changeset ${String(want.version).slice(0, 60)} difere do plano aprovado` }
    const problem = migrationSqlProblem(have.up) ?? (have.down ? migrationSqlProblem(have.down) : null)
    if (problem) return { state: 'failed', message: `changeset ${have.version} recusado pelo runner: ${problem}` }
    items.push(have)
  }
  if (items.length === 0 || planHash(p.database, p.commit, items) !== p.planHash) return { state: 'failed', message: 'o hash do plano não confere com o aprovado' }
  const exec = async (sql) => {
    const r = await run('psql', ['-X', '-v', 'ON_ERROR_STOP=1', '--single-transaction', '-c', sql, conn], { env: { PATH: process.env.PATH, HOME: process.env.HOME }, timeoutMs: job.timeoutSeconds * 1000 })
    return { ok: r.code === 0, message: tail(r.out, [conn]).slice(-300) }
  }
  const result = await applyChangesets(items, exec, { autoRollback: p.autoRollback !== false })
  const state = result.failed ? 'failed' : 'succeeded'
  return { state, message: result.failed ? `falhou em ${result.failed.version}; desfeitas: ${result.rolledBack.length}` : `${result.applied.length} aplicadas`, result }
}

const HANDLERS = { pipeline: runPipeline, ansible: runAnsible, db_apply: runDbApply, db_plan: runDbPlan, db_changeset: runDbChangeset, code: runPipeline }

/** 0.6.0: não pega job enquanto o Docker não responde (dind subindo, soquete sem permissão). */
async function waitForDocker() {
  for (;;) {
    const r = await run('docker', ['version', '--format', '{{.Server.Version}}'], { timeoutMs: 15_000 })
    if (r.code === 0) return
    console.error(`[aiuby-runner] Docker não responde; nova tentativa em 5 s: ${r.out.trim().slice(-300)}`)
    await new Promise((resolve) => setTimeout(resolve, 5_000))
  }
}

async function main() {
  await mkdir(WORK, { recursive: true })
  await chmod(WORK, 0o700)
  if (KINDS.some((k) => HANDLERS[k] === runPipeline)) await waitForDocker()
  console.log(`[aiuby-runner ${VERSION}] conectando em ${BASE}`)
  // 0.6.0: `docker stop` e o rollout do Kubernetes não pegam job novo; parado, sai na hora.
  let busy = false
  let stopping = false
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => { stopping = true; if (!busy) process.exit(0) })
  while (!stopping) {
    let job = null
    try {
      ;({ job } = await postJson('/claim', { agentVersion: VERSION, waitSeconds: 20, kinds: KINDS }))
    } catch (error) {
      console.error(`[aiuby-runner] ${connectionProblem(error)}; nova tentativa em 10 s`)
      await new Promise((r) => setTimeout(r, 10_000))
      continue
    }
    if (!job) continue
    busy = true
    console.log(`[aiuby-runner] job ${job.id} (${job.kind})`)
    const tmp = await mkdtemp(join(WORK, 'job-'))
    let result
    try {
      const handler = KINDS.includes(job.kind) ? HANDLERS[job.kind] : null
      result = await (handler ?? (async () => ({ state: 'failed', message: 'tipo de job não atendido por este runner' })))(job, tmp)
    } catch (error) {
      result = { state: 'failed', message: String(error?.message ?? error).slice(0, 300) }
    } finally {
      await rm(tmp, { recursive: true, force: true })
    }
    await postJson(`/jobs/${job.id}`, { type: 'finish', state: result.state, message: result.message?.slice(0, 500), ...(result.log ? { log: result.log } : {}), ...(result.result ? { result: result.result } : {}) }).catch((e) => console.error(`[aiuby-runner] fim do job ${job.id}: ${e.message}`))
    busy = false
  }
}

await main()
