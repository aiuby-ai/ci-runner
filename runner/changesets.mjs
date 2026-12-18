// Changelogs do repositório (C1-B, linhas 94, 97 e 104): Flyway (V<versão>__<nome>.sql com U<versão>__ de volta) e
// Liquibase em SQL formatado (`--liquibase formatted sql`, `--changeset autor:id`, `--rollback ...`). Funções puras:
// o runner lê os arquivos, a plataforma confere o mesmo hash. Nada aqui fala com banco ou rede.
import { createHash } from 'node:crypto'

export const CHANGESET_LIMITS = { files: 200, fileBytes: 64 * 1024, items: 100, sqlChars: 20_000 }
const sha = (text) => createHash('sha256').update(text, 'utf8').digest('hex')
const FLYWAY = /^([VU])(\d{1,9}(?:[._]\d{1,9}){0,5})__([A-Za-z0-9_-]{1,80})\.sql$/
const VERSION = /^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,149}$/

/** Ordem do Flyway: segmentos numéricos (1.10 depois de 1.9). */
export function compareVersions(a, b) {
  const x = a.split('.').map(Number)
  const y = b.split('.').map(Number)
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0)
    if (d !== 0) return d
  }
  return 0
}

const item = (version, description, up, down) => ({ version, description, up, down, upSha: sha(up), downSha: down ? sha(down) : null })

/** Flyway: versionadas (V) com a volta (U) da mesma versão, em ordem de versão. Repetidas ou fora do padrão são erro. */
export function parseFlyway(files) {
  const ups = new Map()
  const downs = new Map()
  for (const f of files) {
    const m = FLYWAY.exec(f.name)
    if (!m) continue
    const version = m[2].replace(/_/g, '.')
    const target = m[1] === 'V' ? ups : downs
    if (target.has(version)) throw new Error(`versão ${version} repetida`)
    target.set(version, { description: m[3].replace(/_/g, ' '), content: f.content })
  }
  return [...ups.keys()].sort(compareVersions).map((v) => item(v, ups.get(v).description, ups.get(v).content, downs.get(v)?.content ?? null))
}

/** Liquibase SQL formatado: cada `--changeset autor:id` até o próximo; linhas `--rollback` viram a volta. */
export function parseLiquibase(files) {
  const out = []
  const seen = new Set()
  for (const f of [...files].sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))) {
    const lines = f.content.split('\n')
    if (!/^--\s*liquibase formatted sql\s*$/i.test((lines[0] ?? '').trim())) continue
    let current = null
    const close = () => {
      if (!current) return
      const up = current.up.join('\n').trim()
      if (up) out.push(item(current.id, current.id, up, current.down.length ? current.down.join('\n').trim() : null))
      current = null
    }
    for (const line of lines.slice(1)) {
      const head = /^--\s*changeset\s+([A-Za-z0-9_.-]{1,60}):([A-Za-z0-9_.-]{1,80})(\s.*)?$/.exec(line.trim())
      if (head) {
        close()
        const id = `${head[1]}:${head[2]}`
        if (seen.has(id)) throw new Error(`changeset ${id} repetido`)
        seen.add(id)
        current = { id, up: [], down: [] }
        continue
      }
      if (!current) continue
      const rb = /^--\s*rollback\s(.*)$/.exec(line.trim())
      if (rb) current.down.push(rb[1])
      else current.up.push(line)
    }
    close()
  }
  return out
}

/** Arquivos `.sql` (nome simples, sem subpasta) com teto de quantidade e tamanho. */
export function changesetsOf(tool, files) {
  const usable = files.filter((f) => /^[A-Za-z0-9._-]{1,120}\.sql$/.test(f.name)).slice(0, CHANGESET_LIMITS.files)
  for (const f of usable) if (Buffer.byteLength(f.content, 'utf8') > CHANGESET_LIMITS.fileBytes) throw new Error(`${f.name} passa de ${CHANGESET_LIMITS.fileBytes / 1024} KB`)
  const items = tool === 'flyway' ? parseFlyway(usable) : tool === 'liquibase' ? parseLiquibase(usable) : null
  if (!items) throw new Error('ferramenta desconhecida')
  if (items.length > CHANGESET_LIMITS.items) throw new Error(`mais de ${CHANGESET_LIMITS.items} changesets`)
  for (const i of items) {
    if (!VERSION.test(i.version)) throw new Error(`versão fora do formato: ${i.version.slice(0, 40)}`)
    if (i.up.length > CHANGESET_LIMITS.sqlChars || (i.down?.length ?? 0) > CHANGESET_LIMITS.sqlChars) throw new Error(`changeset ${i.version} grande demais`)
  }
  return items
}

/** Hash do que será executado: banco, commit e, por versão, o hash do SQL de ida e de volta. A aprovação fica presa a ele. */
export function planHash(database, commit, items) {
  const body = JSON.stringify({ database, commit, items: items.map((i) => [i.version, i.upSha, i.downSha ?? '']) })
  return sha(body)
}

/**
 * Aplica em ordem; na primeira falha, com `autoRollback`, desfaz as já aplicadas DESTE lote em ordem inversa
 * (a que falhou já voltou sozinha: cada uma roda numa transação). `exec(sql)` devolve { ok, message }.
 */
export async function applyChangesets(items, exec, { autoRollback }) {
  const applied = []
  for (const i of items) {
    const r = await exec(i.up)
    if (r.ok) {
      applied.push(i)
      continue
    }
    const result = { applied: applied.map((a) => a.version), failed: { version: i.version, message: String(r.message ?? '').slice(0, 300) }, rolledBack: [], rollbackFailed: [] }
    if (!autoRollback) return result
    for (const a of [...applied].reverse()) {
      if (!a.down) {
        result.rollbackFailed.push(a.version)
        break
      }
      const back = await exec(a.down)
      if (!back.ok) {
        result.rollbackFailed.push(a.version)
        break
      }
      result.rolledBack.push(a.version)
    }
    return result
  }
  return { applied: applied.map((a) => a.version), failed: null, rolledBack: [], rollbackFailed: [] }
}
