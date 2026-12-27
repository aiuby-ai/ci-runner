// Funções puras do runner próprio da AIUBY (sem rede, sem processo): testadas em tests/unit/ci-runner.test.ts.

export const VERSION = '0.6.4'
export const MAX_LOG = 32 * 1024

/** Presets de cache → tipos (`deps`, `build`); espelha lib/delivery-ops/plugins.ts. */
const PRESET_KIND = { npm: 'deps', pnpm: 'deps', yarn: 'deps', pip: 'deps', gomod: 'deps', maven: 'deps', composer: 'deps', pub: 'deps', nuget: 'deps', gradle: 'build', gobuild: 'build' }

export function decodeSpec(b64) {
  try {
    return JSON.parse(Buffer.from(String(b64 ?? ''), 'base64').toString('utf8'))
  } catch {
    return null
  }
}

/** Tipos de cache e a chave pedidos pela especificação do job. */
export function cachePlan(spec) {
  const c = spec?.cache
  if (!c || !Array.isArray(c.presets) || typeof c.key !== 'string' || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(c.key)) return null
  const kinds = [...new Set(c.presets.map((p) => PRESET_KIND[p]).filter(Boolean))]
  return kinds.length ? { key: c.key, kinds } : null
}

const SERVICE_NAME = /^[a-z][a-z0-9-]{0,29}$/
const IMAGE = /^[a-z0-9][a-z0-9._/-]{0,199}(:[A-Za-z0-9._-]{1,128})?(@sha256:[0-9a-f]{64})?$/
const ENV_KEY = /^[A-Z][A-Z0-9_]{0,63}$/

/** Serviços auxiliares conferidos de novo aqui (a plataforma já validou; o runner não confia). */
export function servicesOf(spec) {
  const list = Array.isArray(spec?.services) ? spec.services.slice(0, 4) : []
  return list.filter((s) => SERVICE_NAME.test(s?.name ?? '') && IMAGE.test(s?.image ?? '')).map((s) => ({
    name: s.name, image: s.image, env: Object.fromEntries(Object.entries(s.env ?? {}).filter(([k, v]) => ENV_KEY.test(k) && typeof v === 'string' && !v.includes('\n'))),
  }))
}

/**
 * Especificação que vai para o executor: sem `services`. Quem sobe os serviços aqui é o runner, em contêineres na rede
 * do job; desde o 0.20.0 o executor leria o campo como os serviços internos dele (só postgres:17 e redis:8) e recusaria o job.
 */
export function executorSpec(spec) {
  const { services: _services, ...rest } = spec ?? {}
  return Buffer.from(JSON.stringify(rest), 'utf8').toString('base64')
}

/** `docker stats`: "12.50%;100.5MiB / 2GiB" → milicores e MB. */
export function parseDockerStats(line) {
  const m = /^\s*([\d.]+)%;\s*([\d.]+)\s*([KMGT]i?B|B)/.exec(String(line ?? ''))
  if (!m) return null
  const unit = { B: 1 / 1048576, KiB: 1 / 1024, KB: 1 / 1024, MiB: 1, MB: 1, GiB: 1024, GB: 1024, TiB: 1048576, TB: 1048576 }[m[3]] ?? 1
  return { cpuMillicores: Math.round(Number(m[1]) * 10), memoryMb: Math.round(Number(m[2]) * unit) }
}

/** Variável local com a conexão do banco: só `AIUBY_...` (o pedido nunca traz o segredo). */
export const isLocalEnvName = (name) => /^AIUBY_[A-Z0-9_]{1,60}$/.test(String(name ?? ''))

/** Caminho relativo seguro (playbook, inventário). */
export const isRelativePath = (p) => /^(?!\/)[A-Za-z0-9._/-]{1,200}$/.test(String(p ?? '')) && !String(p).includes('..')

/** Fim do log, sem segredos conhecidos (valores das variáveis do job com 8+ caracteres). */
export function tail(text, secrets = []) {
  let out = String(text ?? '')
  for (const s of secrets) if (typeof s === 'string' && s.length >= 8) out = out.split(s).join('***')
  return out.length > MAX_LOG ? out.slice(out.length - MAX_LOG) : out
}

/** Versão do executor de CI publicada em ghcr.io/aiuby-ai (a mesma de infra/executor-ci/build.sh). */
export const EXECUTOR_VERSION = '0.24.0'
const PUBLIC_EXECUTORS = { node22: 'node', python312: 'python', go126: 'go', php83: 'php', java21: 'java', dotnet8: 'dotnet', ruby33: 'ruby' }

/**
 * Imagem do executor de CI para a imagem do job. 0.6.0: a pública por padrão; `AIUBY_RUNNER_IMAGE_NODE22` etc.
 * troca (espelho no registro do cliente). Variável preenchida e inválida falha, não cai na pública em silêncio.
 */
export function executorImage(image, env) {
  const value = env[`AIUBY_RUNNER_IMAGE_${String(image ?? '').toUpperCase()}`]
  if (typeof value === 'string' && value !== '') return IMAGE.test(value) ? value : null
  const language = Object.hasOwn(PUBLIC_EXECUTORS, String(image)) ? PUBLIC_EXECUTORS[image] : null
  return language ? `ghcr.io/aiuby-ai/executor-ci-${language}:${EXECUTOR_VERSION}` : null
}

/** Arquivo de variáveis do `docker run --env-file` (sem quebra de linha: valor com \n fica de fora). */
export function envFile(env) {
  return Object.entries(env).filter(([k, v]) => /^[A-Z_][A-Z0-9_]*$/.test(k) && typeof v === 'string' && !/[\r\n]/.test(v)).map(([k, v]) => `${k}=${v}`).join('\n') + '\n'
}

/**
 * Mesma barreira de lib/delivery-ops/sql-guard.ts (revisão A4): o runner não confia no SQL recebido.
 * Nulo = aceito; senão, o motivo.
 */
export function migrationSqlProblem(sql) {
  const raw = String(sql ?? '')
  if (raw.includes('\\')) return 'barra invertida (metacomando do psql) não é aceita'
  const stripped = raw.replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/--[^\n]*/g, ' ')
  for (const text of [raw, stripped]) {
    if (/(^|;)\s*DO\b/i.test(text) || /\bDO\s*(\$[A-Za-z0-9_]*\$|'|LANGUAGE\b)/i.test(text)) return 'bloco DO não é aceito'
    if (/\bEXECUTE\b(?!\s+(FUNCTION|PROCEDURE)\b)/i.test(text)) return 'EXECUTE dinâmico não é aceito'
    if (/\bPROGRAM\b/i.test(text)) return 'COPY ... PROGRAM não é aceito'
  }
  return null
}

/** Variável local com a conexão do banco `slug` (revisão M1): o runner só usa esta, nunca a que o pedido nomeia. */
export const dbConnectionEnv = (slug) => `AIUBY_DB_${String(slug ?? '').toUpperCase().replace(/-/g, '_')}`
export const isDatabaseSlug = (slug) => /^[a-z0-9][a-z0-9-]{1,62}$/.test(String(slug ?? ''))

/**
 * Endurecimento dos contêineres do job e dos serviços (revisão M12): limites de memória, CPU e processos
 * (configuráveis), sem capabilities além das necessárias e sem ganho de privilégio.
 * Executor: troca root → 10002 (SETUID/SETGID), prepara diretórios (CHOWN/DAC_OVERRIDE/FOWNER) e mata os
 * processos do 10002 (KILL). Serviço: o mesmo e NET_BIND_SERVICE (porta baixa como root).
 */
export function containerHardening(env, kind) {
  const memory = /^[1-9][0-9]{0,5}[mg]$/.test(env.AIUBY_RUNNER_MEMORY ?? '') ? env.AIUBY_RUNNER_MEMORY : '4g'
  const cpus = /^[0-9]{1,3}(\.[0-9]{1,2})?$/.test(env.AIUBY_RUNNER_CPUS ?? '') && Number(env.AIUBY_RUNNER_CPUS) > 0 ? env.AIUBY_RUNNER_CPUS : '2'
  const pids = /^[1-9][0-9]{1,5}$/.test(env.AIUBY_RUNNER_PIDS ?? '') ? env.AIUBY_RUNNER_PIDS : '1024'
  const caps = ['CHOWN', 'DAC_OVERRIDE', 'FOWNER', 'SETUID', 'SETGID', 'KILL', ...(kind === 'service' ? ['NET_BIND_SERVICE'] : [])]
  return ['--memory', memory, '--memory-swap', memory, '--cpus', cpus, '--pids-limit', pids, '--cap-drop', 'ALL', ...caps.flatMap((c) => ['--cap-add', c]), '--security-opt', 'no-new-privileges']
}

/**
 * Revisão M4: o tgz do cache é produzido pelo código do job; antes de extrair NO HOST do runner, só aceita
 * arquivos e pastas comuns sob `<tipo>/` (nada de link simbólico, hardlink, dispositivo, caminho absoluto ou `..`).
 * `verbose` é a saída de `tar -tvzf`, `names` a de `tar -tzf`.
 */
export function cacheArchiveProblem(verbose, names, kind) {
  const list = String(names ?? '').split('\n').filter(Boolean)
  if (list.length === 0) return 'cache vazio'
  for (const name of list) {
    if (name.startsWith('/') || name.split('/').includes('..')) return 'caminho absoluto ou com ..'
    if (name !== kind && !name.startsWith(`${kind}/`)) return 'caminho fora do tipo do cache'
  }
  for (const line of String(verbose ?? '').split('\n').filter(Boolean)) {
    if (line[0] !== '-' && line[0] !== 'd') return 'link ou arquivo especial no cache'
  }
  return null
}

/** Tipos de job que este runner atende (AIUBY_RUNNER_KINDS, vírgulas). Vazio ou ausente: todos. */
// 0.5.0 (Cosmos R2): `code` = execução do agente do Code Automation num ambiente com runner próprio (mesmo executor
// de CI no modo patch; o resultado volta pelo retorno HMAC do executor, como no `pipeline`).
export const JOB_KINDS = ['pipeline', 'ansible', 'db_apply', 'db_plan', 'db_changeset', 'code']
export function runnerKinds(value) {
  const asked = String(value ?? '').split(',').map((k) => k.trim()).filter(Boolean)
  if (asked.length === 0) return [...JOB_KINDS]
  const bad = asked.find((k) => !JOB_KINDS.includes(k))
  if (bad) throw new Error(`AIUBY_RUNNER_KINDS: tipo desconhecido ${bad}`)
  return [...new Set(asked)]
}

export const isCommitSha = (v) => typeof v === 'string' && /^[0-9a-f]{40}$/.test(v)

/** 0.6.3: "fetch failed" esconde o motivo em `cause` (DNS, TLS, conexão recusada): o log diz qual foi. */
export function connectionProblem(error) {
  const cause = error?.cause
  const detail = [cause?.code, cause?.message].filter(Boolean).join(': ')
  return `sem conexão com a AIUBY: ${error?.message ?? error}${detail ? ` (${detail.slice(0, 200)})` : ''}`
}
