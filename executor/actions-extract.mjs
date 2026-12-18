// Extrator do tarball de uma action do GitHub (executor de CI 0.16.0). Roda como ROOT, com ambiente limpo, só com
// módulos embutidos do Node: o tarball já teve o SHA-256 conferido pelo entrypoint, mas o conteúdo continua sendo de
// terceiros. Por isso nada de `tar` do sistema (o busybox, como root, preserva dono e bits setuid):
//   - só arquivo regular, diretório e link simbólico; link físico, dispositivo, FIFO e tipo desconhecido recusam tudo;
//   - todas as entradas sob o MESMO diretório de topo (`<repo>-<sha>/` do codeload), que é removido;
//   - nada absoluto, nada com `..`, nada com NUL; caminho até MAX_PATH;
//   - link simbólico só relativo e cujo alvo, resolvido no texto, fica dentro do diretório da action; no fim, o
//     realpath de cada link é conferido de novo (link pendurado é apagado);
//   - nenhuma escrita atravessa link simbólico (cada componente do caminho é conferido com lstat) e arquivo é aberto
//     com O_EXCL|O_NOFOLLOW;
//   - dono root, modo 0755 (diretório e arquivo executável) ou 0644, sem setuid/setgid/sticky;
//   - tetos: 256 MiB descomprimidos (bomba de gzip) e 20 mil entradas (os mesmos da plataforma; 50 MB comprimido no gha.sh).
// Grava em <base>/<dono>/<repo>/.tmp-<sha>-<pid> e renomeia para <base>/<dono>/<repo>/<sha> só no fim, e só se o
// contentSha256 bater (definição do contrato com a plataforma, igual byte a byte à de lib/pipelines):
//   uma linha `<tipo> <caminho> <sha256>\n` por entrada que não é diretório (tipo f = regular sem x do dono, x = regular
//   com mode & 0o100, l = link simbólico com o sha256 do TEXTO do alvo), caminho relativo à raiz da action (sem o
//   diretório de topo), linhas ordenadas pelos bytes UTF-8 do caminho (LC_ALL=C sort); contentSha256 = sha256 da
//   concatenação. Componentes vazios e `.` saem do caminho; caminho com caractere de controle ou repetido recusa tudo;
//   cabeçalho pax global é ignorado, pax path/linkpath e nomes longos GNU (L/K) valem. O SHA-256 dos bytes do tar.gz NÃO é usado (o GitHub não garante
//   bytes estáveis do codeload).
// <base> precisa ser diretório real (não link), do usuário que roda o extrator e sem escrita para grupo e outros.
//
// Uso: node actions-extract.mjs <tarball.tgz> <base> <dono> <repo> <sha> <contentSha256>
// Saída: uma linha JSON {files, dirs, symlinks, bytes, contentSha256}; erro: mensagem em stderr e código 1.
import { closeSync, constants, createReadStream, fchmodSync, lstatSync, mkdirSync, openSync, readdirSync, realpathSync, renameSync, rmSync, symlinkSync, unlinkSync, writeSync } from 'node:fs'
import { createHash } from 'node:crypto'
import path from 'node:path'
import { createGunzip } from 'node:zlib'

const MAX_TOTAL = 256 * 1024 * 1024
const MAX_ENTRIES = 20000
const MAX_PATH = 400
const MAX_META = 64 * 1024

class Refused extends Error {}
const refuse = (msg) => { throw new Refused(msg) }

/** Lê o fluxo descomprimido em blocos, com teto do total lido. */
class Reader {
  constructor(stream) {
    this.it = stream[Symbol.asyncIterator]()
    this.buf = Buffer.alloc(0)
    this.done = false
    this.total = 0
  }
  async fill(n) {
    while (this.buf.length < n && !this.done) {
      const r = await this.it.next()
      if (r.done) { this.done = true; break }
      this.total += r.value.length
      if (this.total > MAX_TOTAL) refuse(`conteúdo descomprimido passa de ${MAX_TOTAL / 1048576} MiB`)
      this.buf = this.buf.length ? Buffer.concat([this.buf, r.value]) : r.value
    }
    return this.buf.length >= n
  }
  async read(n) {
    if (!(await this.fill(n))) refuse('tarball truncado')
    const out = this.buf.subarray(0, n)
    this.buf = this.buf.subarray(n)
    return out
  }
  async skip(n) {
    let left = n
    while (left > 0) {
      if (this.buf.length === 0 && !(await this.fill(1))) refuse('tarball truncado')
      const take = Math.min(left, this.buf.length)
      this.buf = this.buf.subarray(take)
      left -= take
    }
  }
  async copyTo(fd, n, hash) {
    let left = n
    while (left > 0) {
      if (this.buf.length === 0 && !(await this.fill(1))) refuse('tarball truncado')
      const take = Math.min(left, this.buf.length)
      writeSync(fd, this.buf, 0, take)
      hash.update(this.buf.subarray(0, take))
      this.buf = this.buf.subarray(take)
      left -= take
    }
  }
}

const str = (b) => { const z = b.indexOf(0); return b.subarray(0, z < 0 ? b.length : z).toString('utf8') }
function octal(b) {
  if (b[0] & 0x80) refuse('tamanho em base 256 (arquivo gigante) não é aceito')
  const s = str(b).trim()
  if (s === '') return 0
  if (!/^[0-7]+$/.test(s)) refuse('campo numérico fora do formato')
  return parseInt(s, 8)
}
function checksumOk(h) {
  let sum = 0
  for (let i = 0; i < 512; i++) sum += i >= 148 && i < 156 ? 32 : h[i]
  return sum === octal(h.subarray(148, 156))
}
function parsePax(buf) {
  const out = {}
  let i = 0
  while (i < buf.length) {
    const sp = buf.indexOf(0x20, i)
    if (sp < 0) break
    const len = parseInt(buf.subarray(i, sp).toString(), 10)
    if (!Number.isInteger(len) || len <= 0 || i + len > buf.length) refuse('cabeçalho pax fora do formato')
    const rec = buf.subarray(sp + 1, i + len - 1).toString('utf8')
    const eq = rec.indexOf('=')
    if (eq > 0) out[rec.slice(0, eq)] = rec.slice(eq + 1)
    i += len
  }
  return out
}

/** Caminho do arquivo → relativo à raiz da action (sem o diretório de topo). */
function relPath(name, state) {
  if (/[\u0000-\u001f\u007f]/.test(name) || name.length > MAX_PATH) refuse('nome de entrada inválido (caractere de controle ou longo demais)')
  if (name.startsWith('/')) refuse(`caminho absoluto: ${name}`)
  const parts = name.split('/').filter((s) => s !== '' && s !== '.')
  if (parts.some((s) => s === '..')) refuse(`caminho com "..": ${name}`)
  if (parts.length === 0) refuse('entrada sem nome')
  const top = parts.shift()
  if (state.top === null) state.top = top
  else if (state.top !== top) refuse('entradas fora do diretório de topo do tarball')
  return parts.join('/')
}

/** Cria (ou confere) cada diretório do caminho, sem atravessar link simbólico. */
function ensureDirs(root, rel) {
  let cur = root
  for (const part of rel.split('/').filter(Boolean)) {
    cur = path.join(cur, part)
    let st = null
    try { st = lstatSync(cur) } catch (e) { if (e.code !== 'ENOENT') throw e }
    if (st === null) { mkdirSync(cur, { mode: 0o755 }); continue }
    if (!st.isDirectory() || st.isSymbolicLink()) refuse(`caminho atravessa algo que não é diretório: ${rel}`)
  }
}
function removeIfFile(p) {
  let st = null
  try { st = lstatSync(p) } catch (e) { if (e.code !== 'ENOENT') throw e }
  if (st === null) return
  if (st.isDirectory()) refuse(`entrada repetida sobre diretório: ${p}`)
  unlinkSync(p)
}
function safeBaseDir(dir) {
  const st = lstatSync(dir)
  if (!st.isDirectory() || st.isSymbolicLink()) refuse(`${dir} não é diretório`)
  if (st.uid !== process.getuid()) refuse(`${dir} não é do usuário do extrator`)
  if (st.mode & 0o022) refuse(`${dir} aceita escrita de grupo ou outros`)
}

async function extract(tarball, base, owner, repo, sha, expected) {
  if (!/^[A-Za-z0-9][A-Za-z0-9-]{0,38}$/.test(owner) || !/^[A-Za-z0-9._-]{1,100}$/.test(repo) || repo.includes('..') || !/^[0-9a-f]{40}$/.test(sha)) refuse('dono, repositório ou sha inválido')
  if (!/^[0-9a-f]{64}$/.test(expected ?? '')) refuse('contentSha256 esperado ausente ou inválido')
  process.umask(0o022)
  safeBaseDir(base)
  let dir = base
  for (const part of [owner, repo]) {
    dir = path.join(dir, part)
    try { mkdirSync(dir, { mode: 0o755 }) } catch (e) { if (e.code !== 'EEXIST') throw e }
    safeBaseDir(dir)
  }
  const final = path.join(dir, sha)
  const stage = path.join(dir, `.tmp-${sha}-${process.pid}`)
  stageToClean = stage
  rmSync(stage, { recursive: true, force: true })
  mkdirSync(stage, { mode: 0o755 })
  const counts = { files: 0, dirs: 0, symlinks: 0, bytes: 0 }
  const state = { top: null }
  const links = []
  const manifest = new Map()
  const seen = new Set()
  const reader = new Reader(createReadStream(tarball).pipe(createGunzip()))
  let pax = {}
  let longName = null
  let longLink = null
  let entries = 0
  for (;;) {
    if (!(await reader.fill(512))) refuse('tarball sem o bloco final')
    const h = await reader.read(512)
    if (h.every((b) => b === 0)) break
    if (!checksumOk(h)) refuse('soma de verificação de cabeçalho inválida')
    if (++entries > MAX_ENTRIES) refuse(`mais de ${MAX_ENTRIES} entradas`)
    const type = String.fromCharCode(h[156] || 0x30)
    let size = octal(h.subarray(124, 136))
    const padded = Math.ceil(size / 512) * 512
    if (type === 'x' || type === 'g' || type === 'L' || type === 'K') {
      if (size > MAX_META) refuse('cabeçalho estendido grande demais')
      const data = (await reader.read(padded)).subarray(0, size)
      if (type === 'x') pax = parsePax(data)
      else if (type === 'L') longName = str(data)
      else if (type === 'K') longLink = str(data)
      continue
    }
    const prefix = str(h.subarray(345, 500))
    let name = longName ?? pax.path ?? (prefix ? `${prefix}/${str(h.subarray(0, 100))}` : str(h.subarray(0, 100)))
    const linkname = longLink ?? pax.linkpath ?? str(h.subarray(157, 257))
    if (pax.size !== undefined) {
      if (!/^[0-9]{1,12}$/.test(pax.size)) refuse('tamanho pax inválido')
      size = Number(pax.size)
    }
    const dataPadded = Math.ceil(size / 512) * 512
    pax = {}; longName = null; longLink = null
    const mode = octal(h.subarray(100, 108))
    if (type === '5') name = name.replace(/\/+$/, '')
    const rel = relPath(name, state)
    if (rel !== '') {
      if (seen.has(rel)) refuse(`caminho repetido no tarball: ${rel}`)
      seen.add(rel)
    }
    if (rel === '') { if (type !== '5') refuse('arquivo no lugar do diretório de topo'); await reader.skip(dataPadded); continue }
    const dest = path.join(stage, rel)
    if (type === '5') {
      ensureDirs(stage, rel); counts.dirs++
      await reader.skip(dataPadded)
    } else if (type === '0' || type === '7') {
      ensureDirs(stage, path.posix.dirname(rel))
      removeIfFile(dest)
      const fd = openSync(dest, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o644)
      const h = createHash('sha256')
      try {
        await reader.copyTo(fd, size, h)
        fchmodSync(fd, mode & 0o111 ? 0o755 : 0o644)
      } finally { closeSync(fd) }
      await reader.skip(dataPadded - size)
      counts.files++; counts.bytes += size
      manifest.set(rel, `${mode & 0o100 ? 'x' : 'f'} ${rel} ${h.digest('hex')}\n`)
    } else if (type === '2') {
      if (!linkname || linkname.includes('\0') || linkname.startsWith('/') || linkname.length > MAX_PATH) refuse(`link simbólico absoluto ou inválido: ${rel}`)
      const target = path.posix.normalize(path.posix.join(path.posix.dirname(rel), linkname))
      if (target === '..' || target.startsWith('../') || path.posix.isAbsolute(target)) refuse(`link simbólico para fora da action: ${rel} -> ${linkname}`)
      ensureDirs(stage, path.posix.dirname(rel))
      removeIfFile(dest)
      symlinkSync(linkname, dest)
      links.push(dest); counts.symlinks++
      manifest.set(rel, `l ${rel} ${createHash('sha256').update(linkname, 'utf8').digest('hex')}\n`)
      await reader.skip(dataPadded)
    } else {
      refuse(`tipo de entrada não aceito (${JSON.stringify(type)}): ${rel}`)
    }
  }
  const keys = [...manifest.keys()].sort((a, b) => Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8')))
  const content = createHash('sha256')
  for (const k of keys) content.update(manifest.get(k), 'utf8')
  counts.contentSha256 = content.digest('hex')
  if (counts.contentSha256 !== expected) refuse(`contentSha256 do conteúdo (${counts.contentSha256}) diferente do resolvido pela plataforma (${expected})`)
  // Conferência final: todo link simbólico resolve para dentro (pendurado é apagado).
  const realStage = realpathSync(stage)
  for (const l of links) {
    let real = null
    try { real = realpathSync(l) } catch { unlinkSync(l); counts.symlinks--; continue }
    if (real !== realStage && !real.startsWith(realStage + path.sep)) refuse(`link simbólico resolve para fora da action: ${path.relative(stage, l)}`)
  }
  // Nada de setuid, setgid ou sticky e nada gravável por grupo ou outros (o umask e os modos acima já garantem; esta é a segunda barreira).
  const walk = (d) => {
    for (const e of readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name)
      const st = lstatSync(p)
      if (!st.isSymbolicLink() && (st.mode & 0o7022)) refuse(`modo inesperado em ${path.relative(stage, p)}`)
      if (e.isDirectory()) walk(p)
    }
  }
  walk(stage)
  rmSync(final, { recursive: true, force: true })
  renameSync(stage, final)
  return counts
}

const [tarball, base, owner, repo, sha, expected] = process.argv.slice(2)
let stageToClean = null
extract(tarball, base, owner, repo, sha, expected).then(
  (c) => { process.stdout.write(`${JSON.stringify(c)}\n`) },
  (e) => {
    process.stderr.write(`actions-extract: ${e instanceof Refused ? e.message : `falha ao extrair (${e.code ?? e.message})`}\n`)
    try { if (stageToClean) rmSync(stageToClean, { recursive: true, force: true }) } catch { /* melhor esforço */ }
    process.exitCode = 1
  },
)
