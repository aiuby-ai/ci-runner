#!/bin/sh
# Executor de CI (ADR-E06), 0.24.0. Uma execução = UM job de pipeline: clone raso (repositório público; privado só
# com EXECUTOR_CLONE_AUTH=platform, token de leitura pela rota assinada git-credential, do GitHub ou do Code Repository da AIUBY),
# steps em sequência como usuário sem privilégio (uid 10002), relatórios (JUnit, cobertura) e um
# retorno assinado. Roda no Cloud Run Jobs com conta de serviço sem papéis; nunca na VPS.
#
# 0.2.0: modo `patch` (Code Automation, docs/developers/code-automation.md). Mesmo isolamento; depois
# do clone, aplica o diff validado pela plataforma (`git apply --check` e `git apply`), captura o diff
# final ANTES de qualquer step (o código do cliente não consegue mudar o que é revisado), roda os steps
# (preparação e teste do repositório) e devolve `kind: "code_patch"` assinado. Repositório privado:
# token SÓ LEITURA do Cortex buscado uma vez (modelo "pull", como o executor de scanners), via askpass.
#
# 0.23.0 (Code Repository): no modo ci, EXECUTOR_GIT_PROVIDER=aiuby clona de https://git.aiuby.com/<espaço>/<repo>.git
# (host fixo) com o token aiubygit_ buscado pela mesma rota assinada git-credential e entregue só pelo askpass-aiuby.sh.
#
# 0.22.1 (runner próprio): o env do step aceita as variáveis de cache de npm, pnpm, pip e build do Go, só quando apontam
# para /aiuby-cache (a pasta que o runner do cliente monta). Antes o job com esses presets era recusado. O gerenciado não muda.
#
# 0.22.0 (Cosmos R2, Ambientes do agente): segredos buscados também no modo patch (mesma rota relativa ao callback e
# mesma assinatura `ci-secrets:v1:<id>`; o Code Automation entrega uma vez por tentativa) e a imagem ruby33.
# 0.21.1 (15/12/2026): modos patch/update devolvem até 256 KiB do fim de cada step (LOG_CAP; o Code Automation guarda o
# log inteiro em code_run.log_full, até 1 MiB). Modo ci segue em 32 KiB (CI_LOG_CAP): a plataforma guarda só 32 KiB por
# step de pipeline, e log maior só tiraria cobertura e JUnit do corpo.
# Também na 0.21.1 (Lote 5 de dez/2026, item C): modo `load`, gerador de carga GERENCIADO (lib/resilience-ops/managed). Como o dast:
# só imagem node, sem clone, spec nem patch; load.mjs gera GET/HEAD contra as URLs do plano (HTTPS, sem credencial, IP
# interno recusado depois do DNS, teto de RPS e duração) e devolve só as medidas, assinadas. Usuário 10002, ambiente limpo.
#
# 0.21.0 (revisão do Lote 2, 15/12/2026): nome de serviço reservado (localhost, metadata, broadcasthost, ip6-*) nunca
# entra no /etc/hosts; pg_hba dos services só com o soquete e 127.0.0.1/32 (sem ::1 e sem replicação). Sem mudança de
# imagem base: só o entrypoint muda. A dotnet8 leva junto as variáveis da 0.20.1.
#
# 0.20.0 (Lote 2 de dez/2026): imagens java21 (Alpine, JDK 21 + Maven + Gradle) e dotnet8 (Alpine, SDK .NET 8); preset de
# cache nuget (NUGET_PACKAGES da imagem dotnet8). Job longo: com `long: true` na especificação (a plataforma só manda
# para as VMs do Cloud Batch, PIPELINES_LONG_JOBS_ENABLED), cada step vai até 7.200 s e a soma também; sem ele, 780 s
# como antes. `services` no executor gerenciado (PIPELINES_MANAGED_SERVICES_ENABLED): postgres e redis sobem como
# processos no PRÓPRIO contêiner, antes dos steps, com o usuário 10003 (nem root nem o dos steps), só em 127.0.0.1;
# o nome do serviço vai para o /etc/hosts. Sem PostgreSQL/Redis na imagem (flutter344) ou falha ao subir: services_failed.
#
# 0.19.0: presets de cache yarn (yarn.lock; Yarn 1 em $XDG_CACHE_HOME/yarn e Yarn 2+ com YARN_GLOBAL_FOLDER no mesmo
# diretório), pnpm (pnpm-lock.yaml; store padrão sob o HOME dos steps) e maven (pom.xml; ~/.m2/repository). A
# plataforma só os manda com PIPELINES_CACHE_AUTO_ENABLED=on (o 0.18.0 recusa o plano inteiro com um id que não conhece).
#
# 0.18.0: modo `update` (atualização de dependência SEM IA, lib/remediation, tarefas A2–A6 de dez/2026). Mesmo
# isolamento do `patch`. Depois do clone: aplica o patch de texto opcional (EXECUTOR_PATCH, ex.: linha do requirements),
# roda os comandos do gerenciador de pacotes de EXECUTOR_UPDATE (argv sem shell, programa da lista fixa: npm, yarn,
# corepack, composer, go, python3) como o usuário sem privilégio, na pasta do plano, com prazo; depois põe no índice SÓ os
# arquivos do plano (manifesto e lockfiles) e captura o diff ANTES dos steps (preparação e testes do pipeline). Retorno
# `kind: "dependency_update"` assinado em /api/platform/security/remediation/attempts/<id>/result, com o fim do log da
# atualização em `apply_log` quando ela falha (`update_failed`) e `update_no_change` quando nada mudou.
#
# 0.17.0: espelhos de dependências (estudo de egress do CI, 02/12/2026). EXECUTOR_MIRRORS traz, em base64, os
# repositórios REMOTOS do Artifact Registry do projeto do CI (npm, PyPI, Go, Maven Central e Google Maven) e um token
# que só BAIXA desses repositórios, com o prazo do job. Só no modo ci (no patch, ignorado). O root confere o plano,
# sonda cada espelho (GET pequeno, 5 s; falhou, segue sem ele), põe o token na redação e prepara o ambiente
# dos steps: ~/.npmrc (registro e token; o .npmrc do projeto prevalece), PIP_INDEX_URL e UV_DEFAULT_INDEX, GOPROXY com
# volta ao proxy público e ~/.netrc, init script do Gradle e ~/.m2/settings.xml. As variáveis do pipeline e do step
# vêm depois e prevalecem. O tráfego sai pelo acesso privado às APIs do Google, sem o Cloud NAT. Plano fora do formato:
# o job roda sem espelho, como na 0.16.0. Cache: sem lockfile nenhum, o arquivo restaurado (parcial) não é reenviado a
# cada execução.
# 0.16.0: actions do GitHub (importador de GitHub Actions, etapa 2). Um step pode ser `action` (JavaScript node20/node24
# ou composite, já resolvida pela plataforma: sha fixo e contentSha256 do conteúdo extraído) em vez de `run`; `id` liga as
# saídas (STEPS_<ID>_OUTPUTS_<NOME>). Com qualquer step `action`/`id` (ou `github: true`) o job roda no "modo GitHub":
# ambiente do runner do GitHub (GITHUB_*, RUNNER_*, INPUT_*), arquivos de comando (GITHUB_ENV/PATH/OUTPUT/STATE/
# STEP_SUMMARY) e comandos de workflow no log (::add-mask::, ::error::, ::group::...), pre e post. Node 24 das actions em
# /opt/executor/actions-node, fora do PATH dos steps. Tudo em gha.sh, gha-log.awk, gha-file.awk e actions-extract.mjs.
# Sem o modo GitHub, os steps rodam exatamente como na 0.15.1.
# 0.14.0: modo patch cujo patch muda package.json/composer.json devolve, no fim do diff final, a mudança do lockfile
# (yarn.lock, package-lock.json, pnpm-lock.yaml, composer.lock) feita pelo setup, com teto; e `lockfiles` com o
# resultado de cada um (included, too_large, missing). Ver "lockfile regenerado pelo setup" abaixo (case RemédiosJÁ, L5).
# 0.13.0: modo patch com `git apply` recusado devolve `apply_log` (até 30 linhas finais, redigidas, até 4 KB) com o
# motivo (`git apply --check -v`), para a plataforma mostrar e o próximo plano corrigir (case RemédiosJÁ, L15).
# 0.12.0: JUnit acima de 64 KiB não é mais descartado: até 1 MiB por arquivo, em gzip + base64 (`content_gz`, `size`);
# até 64 KiB segue em texto puro (formato antigo). Ver junit_entry e lib/pipelines/junit-input.ts.
# 0.11.0: imagens php83 (Alpine) e flutter344 (Ubuntu, Dockerfile.debian). A imagem pode trazer dois arquivos do
# root, fixos no build: /opt/executor/image-env (KEY=valor por linha, ambiente base dos steps, ex.: JAVA_HOME,
# ANDROID_HOME, PUB_CACHE; as variáveis do pipeline vêm depois e prevalecem) e /opt/executor/step-nproc (teto de
# processos e threads do usuário dos steps, 64 a 4096; o Gradle passa dos 256 padrão). Presets de cache novos:
# composer, pub e gradle. Sem esses arquivos (node, python, go), o comportamento é o da 0.10.0.
#
# 0.10.0: o retorno do modo ci traz `cache: [{preset, result: exact|partial|miss, restore_ms}]` (insights da
# plataforma: acertos, erros e tempo de restauração). Só metadado; nada do conteúdo do cache.
# Reexecução com debug (`debug: true` na especificação): AIUBY_DEBUG=1 nos steps, cabeçalho de diagnóstico no
# log de cada step (arquitetura, usuário, nomes das variáveis, disco) e o comando roda com `sh -x`. O log segue
# redigido como sempre (segredo conhecido sai como [redigido]). Sem SSH nem shell interativo.
#
# 0.9.0: cache de dependências no modo ci (executor gerenciado). EXECUTOR_CACHE traz, em base64, URLs ASSINADAS
# curtas que a plataforma emitiu para o prefixo do workspace no bucket de cache (nenhuma credencial do bucket):
# GET dos arquivos existentes e, só em disparo confiável, uma política de POST presa ao prefixo e ao tamanho.
# Antes dos steps restaura o arquivo do hash dos lockfiles (ou o mais novo do preset); depois, se todos os steps
# passaram e não houve acerto exato, envia o novo. Melhor esforço: falha de cache nunca reprova o job.
#
# 0.8.0: log ao vivo no modo ci. Durante cada step, pedaços do log (só linhas completas, redigidos pela mesma
# `redact` do retorno) vão por POST assinado (`<ts>.ci-log:v1:<id>.<corpo>`) para <callback>/../log. Melhor
# esforço e com tetos; o retorno final continua sendo a fonte da verdade. Ver "Log ao vivo" abaixo.
#
# Separação de usuários: este orquestrador começa como root SÓ para manter o token e o segredo do
# retorno fora do alcance do código do cliente. Os steps, o git e a leitura dos relatórios rodam como
# 10002 com `env -i` (sem herdar nada); /proc/1/environ e /run/executor são do root e ficam ilegíveis.
#
# Entrada (variáveis, overrides de uma execução):
#   EXECUTOR_JOB_ID           id do job na plataforma (uuid)
#   EXECUTOR_DISPATCH_KEY     <id>-<tentativa> (identifica a execução no provedor)
#   EXECUTOR_REPO_URL         só https://github.com/<dono>/<repo> (público; clone sem credencial); com EXECUTOR_GIT_PROVIDER=aiuby,
#                             só https://git.aiuby.com/<espaço>/<repo>.git (espaço [a-z0-9][a-z0-9-]{0,38}, repo [a-z0-9][a-z0-9._-]{0,99}, sem `..` nem porta)
#   EXECUTOR_REF              branch, tag ou commit
#   EXECUTOR_CI_SPEC          base64 de {version:1, steps:[{name,run,timeout,env}], reports:{junit:[...], coverage}, artifacts:[...],
#                             variables:{NOME:valor} (0.5.0), secrets:[NOME] (0.5.0: só nomes; os valores são buscados em <callback>/../secrets)}
#   EXECUTOR_CALLBACK_URL     https://<host>/api/platform/pipelines/jobs/<id>/result (vazia: JSON assinado no stdout)
#   EXECUTOR_CALLBACK_TOKEN   token de uso único do job
#   EXECUTOR_CALLBACK_SECRET  segredo HMAC do job
#   EXECUTOR_MODE             (0.2.0) `ci` (padrão) ou `patch`; (0.3.0) `dast` (só imagem node, ver abaixo)
#   EXECUTOR_DAST_PLAN        (dast) base64url do plano {v, origin, interval_ms, timeout_ms, max_body, r:[{m,u,h}]}
#   EXECUTOR_DEADLINE_SECONDS (dast) prazo do runner (padrão 240); EXECUTOR_LAB=1 só no laboratório
#   No modo dast, EXECUTOR_CALLBACK_URL é https://<host>/api/platform/api-security/test-runs/<id>/result.
#   EXECUTOR_LOAD_PLAN        (load, 0.21.1) base64url do plano {v, max_rps, max_seconds, timeout_ms, s:[{name,method,url,rps,durationSeconds,phases?}]}
#   No modo load, EXECUTOR_CALLBACK_URL é https://<host>/api/platform/resilience/load-runs/<id>/result.
#   EXECUTOR_PATCH            (patch) base64 do diff unificado (≤ 24 KiB)
#   EXECUTOR_CLONE_AUTH       (ci, opcional) `platform`: token de leitura em <callback>/../git-credential (GitHub: ghs_/github_pat_;
#                             Code Repository: aiubygit_, obrigatório com EXECUTOR_GIT_PROVIDER=aiuby)
#                             (patch, opcional) `cortex`: busca o token só leitura em <callback>/../credential
#                             (patch, rodada 2 do Cosmos) `gitlab`: token de projeto do GitLab pela mesma rota, só com EXECUTOR_GIT_PROVIDER=gitlab
#   EXECUTOR_GIT_PROVIDER     (opcional) vazio/`github` (padrão, caminho de sempre) ou `gitlab`: aceita
#                             https://<host>[:porta]/<grupo>[/<subgrupo>...]/<projeto>[.git] (gitlab.com ou self-managed;
#                             IP literal, localhost, .local/.internal recusados). O token vai só pelo askpass-gitlab.sh
#                             (usuário oauth2), nunca na URL, em argumento nem no log.
#                             (0.23.0) `aiuby`: Code Repository da AIUBY, SÓ no modo ci e SÓ com EXECUTOR_CLONE_AUTH=platform;
#                             host fixo git.aiuby.com, token só pelo askpass-aiuby.sh (usuário x-token).
#   No modo patch, EXECUTOR_CALLBACK_URL é https://<host>/api/platform/code-automation/runs/<id>/result.
#
# Retorno: POST com x-aiuby-timestamp e x-aiuby-signature = v1=HMAC-SHA256(segredo, "timestamp.corpo")
# (mesmo esquema do executor de scanners) e x-aiuby-executor-token.
set -eu
umask 022
# C1: PATH do orquestrador fixo, só com diretórios do root (o build da imagem confere dono e permissão
# de cada um e que não há binário setuid). Nada do PATH da imagem base (a do Go tinha /go/bin 1777).
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
JQ=/usr/bin/jq
SU=/sbin/su-exec
CURL=/usr/bin/curl

fail_early() { echo "[executor-ci] $1" >&2; exit 2; }
# >>> guarda-host-gitlab (testada em tests/unit/executor-gitlab-host.test.ts: o teste extrai este bloco)
# Host que o resolvedor leria como IP: rótulo 0x…, ou só dígitos e pontos (decimal/octal puro, 2130706433, 0177.1).
gitlab_host_numeric() {
  printf '%s' "$1" | grep -Eq '(^|\.)0x' && return 0
  printf '%s' "$1" | grep -Eq '^[0-9.]+$' && return 0
  return 1
}
# 0 = endereço proibido (privado, loopback, link-local, CGNAT, multicast/reservado, IPv6 local ou com IPv4 embutido).
private_addr() {
  a="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
  case "$a" in
    *:*)
      case "$a" in
        ::|::1|fe8*|fe9*|fea*|feb*|fc*|fd*|ff*|64:ff9b:*|::ffff:*|2002:*) return 0 ;;
      esac
      return 1 ;;
  esac
  printf '%s' "$a" | grep -Eqx '[0-9]{1,3}(\.[0-9]{1,3}){3}' || return 0
  o1="${a%%.*}"; r="${a#*.}"; o2="${r%%.*}"
  case "$o1" in 0|10|127) return 0 ;; esac
  [ "$o1" -ge 224 ] && return 0
  [ "$o1" = 169 ] && [ "$o2" = 254 ] && return 0
  [ "$o1" = 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ] && return 0
  [ "$o1" = 192 ] && [ "$o2" = 168 ] && return 0
  [ "$o1" = 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ] && return 0
  [ "$o1" = 198 ] && { [ "$o2" = 18 ] || [ "$o2" = 19 ]; } && return 0
  case "$a" in 192.0.0.*|192.0.2.*|198.51.100.*|203.0.113.*) return 0 ;; esac
  return 1
}
# <<< guarda-host-gitlab
# >>> guarda-git-aiuby (testada em tests/unit/executor-aiuby-git.test.ts: o teste extrai este bloco)
# Code Repository da AIUBY (0.23.0): host FIXO, nada de host vindo de variável. $1 = EXECUTOR_REPO_URL.
aiuby_repo_url_ok() {
  [ "$(printf '%s' "$1" | wc -l)" -eq 0 ] || return 1  # uma linha só (o grep -x casaria qualquer linha)
  printf '%s\n' "$1" | grep -Eqx 'https://git\.aiuby\.com/[a-z0-9][a-z0-9-]{0,38}/[a-z0-9][a-z0-9._-]{0,99}\.git' || return 1
  case "$1" in *..*) return 1 ;; esac
  return 0
}
# Só nos modos ci (pipelines) e patch (0.24.0, Code Automation) e só com a credencial da plataforma (sem ela o clone
# falharia com 401). $1 = modo, $2 = EXECUTOR_CLONE_AUTH.
aiuby_mode_ok() { { [ "$1" = ci ] || [ "$1" = patch ]; } && [ "$2" = platform ]; }
# Formato do token do Code Repository (lib/code-hosting/service.ts): aiubygit_ + 43 caracteres base64url.
AIUBY_TOKEN_RE='aiubygit_[A-Za-z0-9_-]{43}'
# <<< guarda-git-aiuby
[ "$(id -u)" = 0 ] || fail_early "o orquestrador precisa começar como root (separação do usuário dos steps)"

NL='
'
for name in EXECUTOR_JOB_ID EXECUTOR_DISPATCH_KEY EXECUTOR_REPO_URL EXECUTOR_REF EXECUTOR_CI_SPEC EXECUTOR_CALLBACK_URL \
            EXECUTOR_CALLBACK_TOKEN EXECUTOR_CALLBACK_SECRET EXECUTOR_MODE EXECUTOR_PATCH EXECUTOR_CLONE_AUTH \
            EXECUTOR_DAST_PLAN EXECUTOR_DEADLINE_SECONDS EXECUTOR_LAB EXECUTOR_CACHE EXECUTOR_LAB_SOURCE EXECUTOR_LAB_ACTIONS EXECUTOR_LAB_SECRETS \
            EXECUTOR_MIRRORS EXECUTOR_UPDATE EXECUTOR_LOAD_PLAN EXECUTOR_GIT_PROVIDER; do
  eval "value=\${$name:-}"
  case "$value" in *"$NL"*|*"$(printf '\r')"*) fail_early "$name com quebra de linha" ;; esac
done

JOB_ID="${EXECUTOR_JOB_ID:-}"
DISPATCH_KEY="${EXECUTOR_DISPATCH_KEY:-}"
REPO_URL="${EXECUTOR_REPO_URL:-}"
REF="${EXECUTOR_REF:-HEAD}"
SPEC_B64="${EXECUTOR_CI_SPEC:-}"
CALLBACK_URL="${EXECUTOR_CALLBACK_URL:-}"
TOKEN="${EXECUTOR_CALLBACK_TOKEN:-}"
SECRET="${EXECUTOR_CALLBACK_SECRET:-}"
MODE="${EXECUTOR_MODE:-ci}"
PATCH_B64="${EXECUTOR_PATCH:-}"
CLONE_AUTH="${EXECUTOR_CLONE_AUTH:-}"
GIT_PROVIDER="${EXECUTOR_GIT_PROVIDER:-}"
CACHE_B64="${EXECUTOR_CACHE:-}"
MIRRORS_B64="${EXECUTOR_MIRRORS:-}"
UPDATE_B64="${EXECUTOR_UPDATE:-}"
[ "$MODE" = load ] || [ -z "${EXECUTOR_LOAD_PLAN:-}" ] || fail_early "EXECUTOR_LOAD_PLAN só no modo load"
unset EXECUTOR_CALLBACK_TOKEN EXECUTOR_CALLBACK_SECRET EXECUTOR_CI_SPEC EXECUTOR_PATCH EXECUTOR_CACHE EXECUTOR_MIRRORS EXECUTOR_UPDATE
case "$MODE" in ci|patch|dast|update|load) ;; *) fail_early "EXECUTOR_MODE inválido" ;; esac
# 0.7.0: `platform` no modo ci (repositório privado no CI: token de LEITURA só daquele repositório, do GitHub App
# ou o colado, buscado em <callback>/../git-credential). `cortex` continua só no modo patch.
case "$CLONE_AUTH" in ''|cortex|platform|gitlab) ;; *) fail_early "EXECUTOR_CLONE_AUTH inválido" ;; esac
case "$MODE:$CLONE_AUTH" in *:|patch:cortex|update:cortex|ci:platform|patch:gitlab|patch:platform) ;; *) fail_early "EXECUTOR_CLONE_AUTH não vale neste modo" ;; esac
# Rodada 2 do Cosmos: GitLab (gitlab.com e self-managed) só no modo patch do Code Automation; o GitHub segue como sempre.
# 0.23.0: `aiuby` (Code Repository, git.aiuby.com) no modo ci; 0.24.0: também no patch; sempre com EXECUTOR_CLONE_AUTH=platform.
# `patch:platform` só existe com aiuby (GitHub no patch segue com cortex).
case "$GIT_PROVIDER" in ''|github) GIT_PROVIDER=github ;; gitlab|aiuby) ;; *) fail_early "EXECUTOR_GIT_PROVIDER inválido" ;; esac
[ "$GIT_PROVIDER" != gitlab ] || [ "$MODE" = patch ] || fail_early "EXECUTOR_GIT_PROVIDER=gitlab só no modo patch"
[ "$GIT_PROVIDER" != aiuby ] || aiuby_mode_ok "$MODE" "$CLONE_AUTH" || fail_early "EXECUTOR_GIT_PROVIDER=aiuby só nos modos ci e patch com EXECUTOR_CLONE_AUTH=platform"
[ "$MODE:$CLONE_AUTH" != patch:platform ] || [ "$GIT_PROVIDER" = aiuby ] || fail_early "EXECUTOR_CLONE_AUTH=platform no modo patch só com EXECUTOR_GIT_PROVIDER=aiuby"
[ "$CLONE_AUTH" != gitlab ] || [ "$GIT_PROVIDER" = gitlab ] || fail_early "EXECUTOR_CLONE_AUTH=gitlab exige EXECUTOR_GIT_PROVIDER=gitlab"
[ "$GIT_PROVIDER" != gitlab ] || [ -z "$CLONE_AUTH" ] || [ "$CLONE_AUTH" = gitlab ] || fail_early "repositório GitLab só com EXECUTOR_CLONE_AUTH vazio ou gitlab"
[ "$MODE" = patch ] || [ "$MODE" = update ] || [ -z "$PATCH_B64" ] || fail_early "EXECUTOR_PATCH só nos modos patch e update"
[ "$MODE" = update ] || [ -z "$UPDATE_B64" ] || fail_early "EXECUTOR_UPDATE só no modo update"
[ "$MODE" != update ] || [ -n "$UPDATE_B64" ] || fail_early "EXECUTOR_UPDATE ausente no modo update"

echo "$JOB_ID" | grep -Eqx '[0-9a-f-]{36}' || fail_early "EXECUTOR_JOB_ID inválido"
[ -z "$DISPATCH_KEY" ] || echo "$DISPATCH_KEY" | grep -Eqx '[0-9a-f-]{36}-[0-9]{1,2}' || fail_early "EXECUTOR_DISPATCH_KEY inválido"

# ── Modo dast (0.3.0): teste seguro de API. Nada de clone nem código do cliente: o runner Node só executa
# a lista de requisições que a plataforma decidiu (dast.mjs confere tudo de novo) e devolve o retorno
# assinado. Roda como 10002 com ambiente limpo; segredo e token pela entrada padrão, nunca pelo ambiente.
if [ "$MODE" = dast ]; then
  [ -x /usr/local/bin/node ] || fail_early "modo dast só na imagem node"
  [ -z "$REPO_URL$SPEC_B64$PATCH_B64$CLONE_AUTH${EXECUTOR_GIT_PROVIDER:-}" ] || fail_early "modo dast não aceita repositório, spec nem patch"
  [ -n "$SECRET" ] || fail_early "EXECUTOR_CALLBACK_SECRET ausente"
  if [ -n "$CALLBACK_URL" ]; then
    echo "$CALLBACK_URL" | grep -Eqx "https://[A-Za-z0-9.-]+(:[0-9]{2,5})?/api/platform/api-security/test-runs/$JOB_ID/result" || fail_early "EXECUTOR_CALLBACK_URL inválida"
    [ -n "$TOKEN" ] || fail_early "EXECUTOR_CALLBACK_TOKEN ausente"
  fi
  case "${EXECUTOR_DAST_PLAN:-}" in ''|*[!A-Za-z0-9_-]*) fail_early "EXECUTOR_DAST_PLAN ausente ou fora do base64url" ;; esac
  case "${EXECUTOR_DEADLINE_SECONDS:-240}" in ''|*[!0-9]*) fail_early "EXECUTOR_DEADLINE_SECONDS inválido" ;; esac
  case "${EXECUTOR_LAB:-}" in ''|1) ;; *) fail_early "EXECUTOR_LAB inválido" ;; esac
  exec "$SU" 10002:10002 env -i HOME=/work/home TMPDIR=/work/tmp PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 NODE_ENV=production \
    EXECUTOR_JOB_ID="$JOB_ID" EXECUTOR_CALLBACK_URL="$CALLBACK_URL" EXECUTOR_DAST_PLAN="${EXECUTOR_DAST_PLAN}" \
    EXECUTOR_DEADLINE_SECONDS="${EXECUTOR_DEADLINE_SECONDS:-240}" EXECUTOR_LAB="${EXECUTOR_LAB:-}" \
    /usr/local/bin/node /opt/executor/dast.mjs <<EOF_SECRETS
$SECRET
$TOKEN
EOF_SECRETS
fi
# ── Modo load (0.21.1): gerador de carga gerenciado. Mesmo isolamento do dast: nada de clone nem código do cliente.
if [ "$MODE" = load ]; then
  [ -x /usr/local/bin/node ] || fail_early "modo load só na imagem node"
  [ -z "$REPO_URL$SPEC_B64$PATCH_B64$CLONE_AUTH$CACHE_B64$MIRRORS_B64${EXECUTOR_GIT_PROVIDER:-}" ] || fail_early "modo load não aceita repositório, spec, patch, cache nem espelhos"
  [ -n "$SECRET" ] || fail_early "EXECUTOR_CALLBACK_SECRET ausente"
  if [ -n "$CALLBACK_URL" ]; then
    echo "$CALLBACK_URL" | grep -Eqx "https://[A-Za-z0-9.-]+(:[0-9]{2,5})?/api/platform/resilience/load-runs/$JOB_ID/result" || fail_early "EXECUTOR_CALLBACK_URL inválida"
    [ -n "$TOKEN" ] || fail_early "EXECUTOR_CALLBACK_TOKEN ausente"
  fi
  case "${EXECUTOR_LOAD_PLAN:-}" in ''|*[!A-Za-z0-9_-]*) fail_early "EXECUTOR_LOAD_PLAN ausente ou fora do base64url" ;; esac
  case "${EXECUTOR_DEADLINE_SECONDS:-360}" in ''|*[!0-9]*) fail_early "EXECUTOR_DEADLINE_SECONDS inválido" ;; esac
  case "${EXECUTOR_LAB:-}" in ''|1) ;; *) fail_early "EXECUTOR_LAB inválido" ;; esac
  exec "$SU" 10002:10002 env -i HOME=/work/home TMPDIR=/work/tmp PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 NODE_ENV=production \
    EXECUTOR_JOB_ID="$JOB_ID" EXECUTOR_CALLBACK_URL="$CALLBACK_URL" EXECUTOR_LOAD_PLAN="${EXECUTOR_LOAD_PLAN}" \
    EXECUTOR_DEADLINE_SECONDS="${EXECUTOR_DEADLINE_SECONDS:-360}" EXECUTOR_LAB="${EXECUTOR_LAB:-}" \
    /usr/local/bin/node /opt/executor/load.mjs <<EOF_SECRETS
$SECRET
$TOKEN
EOF_SECRETS
fi
if [ "$GIT_PROVIDER" = gitlab ]; then
  # Host DNS em minúsculas (sem usuário/senha na URL: `@` e `:` fora da porta não passam), porta opcional, 2 a 20 níveis de caminho.
  echo "$REPO_URL" | grep -Eqx 'https://[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+(:[0-9]{2,5})?(/[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}){2,20}' \
    || fail_early "EXECUTOR_REPO_URL: só https://<host>/<grupo>/<projeto> no GitLab"
  GIT_ORIGIN="$(printf '%s' "$REPO_URL" | sed -E 's#^(https://[^/]+)/.*$#\1#')"
  GIT_HOST="$(printf '%s' "$GIT_ORIGIN" | sed -E 's#^https://([^:/]+).*$#\1#')"
  echo "$GIT_HOST" | grep -Eq '\.[0-9]+$' && fail_early "EXECUTOR_REPO_URL: IP literal recusado"
  gitlab_host_numeric "$GIT_HOST" && fail_early "EXECUTOR_REPO_URL: IP em hexadecimal/octal/decimal recusado"
  case "$GIT_HOST" in localhost|*.localhost|*.local|*.internal|*.localdomain|metadata|metadata.*) fail_early "EXECUTOR_REPO_URL: host interno recusado" ;; esac
  # Resolve aqui e recusa se QUALQUER endereço for privado/loopback/link-local; o git usa o endereço conferido
  # (http.curloptResolve), sem segunda consulta ao DNS (rebinding).
  GIT_PORT="$(printf '%s' "$GIT_ORIGIN" | sed -nE 's#^https://[^:/]+:([0-9]+)$#\1#p')"
  [ -n "$GIT_PORT" ] || GIT_PORT=443
  GIT_ADDRS="$(getent ahosts "$GIT_HOST" 2>/dev/null | awk '{print $1}' | sort -u)" || GIT_ADDRS=''
  [ -n "$GIT_ADDRS" ] || fail_early "EXECUTOR_REPO_URL: host do GitLab não resolve"
  for addr in $GIT_ADDRS; do
    private_addr "$addr" && fail_early "EXECUTOR_REPO_URL: host do GitLab resolve para endereço interno"
  done
  GIT_PIN_ADDR="$(printf '%s\n' $GIT_ADDRS | grep -v ':' | head -n 1)"
  if [ -n "$GIT_PIN_ADDR" ]; then GIT_PIN="$GIT_HOST:$GIT_PORT:$GIT_PIN_ADDR"
  else GIT_PIN="$GIT_HOST:$GIT_PORT:[$(printf '%s\n' $GIT_ADDRS | head -n 1)]"; fi
elif [ "$GIT_PROVIDER" = aiuby ]; then
  aiuby_repo_url_ok "$REPO_URL" || fail_early "EXECUTOR_REPO_URL: só https://git.aiuby.com/<espaço>/<repo>.git no Code Repository"
else
echo "$REPO_URL" | grep -Eqx 'https://github\.com/[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}' || fail_early "EXECUTOR_REPO_URL: só https://github.com/<dono>/<repo>"
fi
case "$REPO_URL" in *..*) fail_early "EXECUTOR_REPO_URL inválido" ;; esac
echo "$REF" | grep -Eqx '[A-Za-z0-9][A-Za-z0-9._/-]{0,199}' || fail_early "EXECUTOR_REF inválido"
case "$REF" in *..*|*//*|*.lock|*/) fail_early "EXECUTOR_REF inválido" ;; esac
[ -n "$SECRET" ] || fail_early "EXECUTOR_CALLBACK_SECRET ausente"
if [ -n "$CALLBACK_URL" ]; then
  case "$MODE" in patch) CB_PATH='code-automation/runs' ;; update) CB_PATH='security/remediation/attempts' ;; *) CB_PATH='pipelines/jobs' ;; esac
  echo "$CALLBACK_URL" | grep -Eqx "https://[A-Za-z0-9.-]+(:[0-9]{2,5})?/api/platform/$CB_PATH/[0-9a-f-]{36}/result" || fail_early "EXECUTOR_CALLBACK_URL inválida"
  [ -n "$TOKEN" ] || fail_early "EXECUTOR_CALLBACK_TOKEN ausente"
fi
# 0.16.0: laboratório do modo GitHub (teste local da imagem, nunca a plataforma): EXECUTOR_LAB=1 SÓ no modo ci e SEM
# retorno (JSON assinado no stdout). EXECUTOR_LAB_SOURCE: diretório montado copiado para /work/src no lugar do clone
# (um commit local dá o GITHUB_SHA). EXECUTOR_LAB_ACTIONS: diretório com <dono>__<repo>__<sha>.tar.gz no lugar do
# download do codeload; o resto (teto, contentSha256, extração) é o mesmo caminho. EXECUTOR_LAB_SECRETS: arquivo JSON
# {NOME: valor} no lugar do GET assinado dos segredos (mesma conferência). Vêm só do ambiente do contêiner, nunca do spec.
LAB=0
LAB_SOURCE="${EXECUTOR_LAB_SOURCE:-}"
LAB_ACTIONS="${EXECUTOR_LAB_ACTIONS:-}"
LAB_SECRETS="${EXECUTOR_LAB_SECRETS:-}"
if [ -n "$LAB_SOURCE$LAB_ACTIONS$LAB_SECRETS" ]; then
  [ "${EXECUTOR_LAB:-}" = 1 ] && [ "$MODE" = ci ] && [ -z "$CALLBACK_URL" ] || fail_early "EXECUTOR_LAB_SOURCE/ACTIONS/SECRETS só no laboratório (EXECUTOR_LAB=1, modo ci, sem retorno)"
  for lab_dir in $LAB_SOURCE $LAB_ACTIONS $LAB_SECRETS; do
    echo "$lab_dir" | grep -Eqx '/lab/[A-Za-z0-9._-]{1,64}' || fail_early "diretório do laboratório fora de /lab"
  done
  LAB=1
fi

BUILD="10002:10002"
WORK=/work
SRC="$WORK/src"
RUN_DIR=/run/executor
OUT="$RUN_DIR/out"
CI_PATH="${EXECUTOR_CI_PATH:-/usr/local/bin:/usr/bin:/bin}"
CLONE_TIMEOUT=90
MAX_REPO_MB=500
LOG_CAP=262144
CI_LOG_CAP=32768
REPORT_CAP=65536
# 0.12.0: JUnit até 1 MiB por arquivo; acima de REPORT_CAP vai em gzip + base64 (`content_gz`) com o tamanho do arquivo
# (`size`). A soma do JUnit no retorno (texto puro + base64) fica em JUNIT_WIRE_CAP; o que não couber encolhe o começo.
JUNIT_CAP=1048576
JUNIT_WIRE_CAP=524288
MAX_BODY_BYTES=950000
# Escrita de log por step: só o fim fica (tail com memória limitada), nunca mais que isto em disco. 0.21.1: um byte
# acima do LOG_CAP (antes 64 KiB fixos, que cortavam o log do patch e escondiam o log_truncated).
LOG_KEEP=$((LOG_CAP + 1))
# Por step: processos do usuário 10002 e tamanho de arquivo (blocos de 512 B: 1 GiB).
STEP_NPROC=256
STEP_FSIZE_BLOCKS=2097152
# 0.11.0: a imagem pode subir o teto (arquivo do root, fixo no build; valor fora da faixa é ignorado).
if [ -f /opt/executor/step-nproc ] && [ ! -L /opt/executor/step-nproc ]; then
  nproc_img="$(head -c 8 /opt/executor/step-nproc | tr -d '\n ')"
  case "$nproc_img" in ''|*[!0-9]*) ;; *) [ "$nproc_img" -ge 64 ] && [ "$nproc_img" -le 4096 ] && STEP_NPROC="$nproc_img" ;; esac
fi
# 0.11.0: ambiente base dos steps vindo da imagem (só linhas NOME=valor com nome em maiúsculas; o resto é ignorado).
IMAGE_ENV=/opt/executor/image-env
# O regex do busybox não aceita repetição acima de 255: o tamanho da linha (até 600) é conferido pelo awk.
# Nome com minúscula só aqui (arquivo do root, fixo no build): o runtime do .NET lê DOTNET_EnableWriteXorExecute assim (0.20.1).
image_env() { [ -f "$IMAGE_ENV" ] && [ ! -L "$IMAGE_ENV" ] && grep -E '^[A-Za-z][A-Za-z0-9_]{0,63}=[^[:cntrl:]]*$' "$IMAGE_ENV" | awk 'length($0) <= 600' || true; }

rm -rf "$OUT"
mkdir -p "$OUT"
chmod 0700 "$RUN_DIR" "$OUT"
# Segredo e token só em arquivos 0600 do root (nunca em argumento de processo): HMAC e redação leem daqui.
( umask 077; printf '%s' "$SECRET" >"$OUT/key"; printf '%s\n%s\n' "$TOKEN" "$SECRET" >"$OUT/known" )
SPEC="$OUT/spec.json"
printf '%s' "$SPEC_B64" | base64 -d >"$SPEC" 2>/dev/null || fail_early "EXECUTOR_CI_SPEC não é base64"
# A plataforma já validou; aqui é a segunda barreira (tipos, tetos e nomes).
# Quebra de linha e NUL são conferidos por código de caractere (explode), não por regex: no jq 1.8 da imagem,
# `\u0000` dentro de uma classe vira as letras "u" e "0" e recusava valor legítimo (ex.: NODE_ENV=production).
# 0.16.0: step `action` (GitHub Actions) no lugar de `run`, com `with` e `id`; composite com até 20 passos e actions
# aninhadas até a profundidade 3; até 20 actions por job. Integridade por `contentSha256` (conteúdo extraído) e
# `secretInputs` ({input: NOME_DO_SEGREDO}, valor do segredo do stage em INPUT_<NOME>) e `secretEnv` ({VARIAVEL: NOME_DO_SEGREDO}):
# o código de terceiros (action e passos de composite) só recebe esses segredos; os steps `run` do pipeline recebem todos.
# Repositório `.`, `..` ou começando por `.git` é recusado (mesma regra do app). `shell` (sh, bash, python) opcional no `run`.
"$JQ" -e '
  def cacheok: (.key | IN("npm_config_cache", "npm_config_store_dir", "PIP_CACHE_DIR", "GOCACHE")) and (.value | type == "string" and test("^/aiuby-cache/(deps|build)/[a-z0-9]{1,20}$"));
  def envok: type == "object" and length <= 40 and all(to_entries[]; cacheok or
      (.key | test("^[A-Z_][A-Z0-9_]{0,63}$") and (test("^(PATH|HOME|TMPDIR|USER|SHELL|PWD|HOSTNAME|IFS|ENV|BASH_ENV|LANG|CI|AIUBY_CI|XDG_CACHE_HOME|PIP_CACHE_DIR|GOPATH|GOCACHE|GOTOOLCHAIN|GOFLAGS|NODE_OPTIONS|PYTHONPATH|PYTHONSTARTUP|MATRIX_.*|LD_.*|EXECUTOR_.*|GIT_.*)$") | not))
      and (.value | type == "string" and length <= 500 and all(explode[]; . != 0 and . != 10 and . != 13)));
  def rel: type == "string" and test("^[A-Za-z0-9._-][A-Za-z0-9._/-]{0,199}$") and (contains("..") | not) and (contains("//") | not);
  def withok: type == "object" and length <= 50 and all(to_entries[];
      (.key | test("^[A-Za-z_][A-Za-z0-9_-]{0,99}$")) and (.value | type == "string" and length <= 16384 and all(explode[]; . != 0)));
  def secok: type == "object" and length <= 20 and all(to_entries[];
      (.key | test("^[A-Za-z_][A-Za-z0-9_-]{0,99}$")) and (.value | type == "string" and test("^[A-Z_][A-Z0-9_]{0,63}$")));
  def senvok: type == "object" and length <= 10 and all(to_entries[];
      (.key | test("^[A-Z_][A-Z0-9_]{0,63}$") and (test("^(PATH|HOME|TMPDIR|USER|SHELL|PWD|HOSTNAME|IFS|ENV|BASH_ENV|LANG|CI|AIUBY_CI|XDG_CACHE_HOME|PIP_CACHE_DIR|GOPATH|GOCACHE|GOTOOLCHAIN|GOFLAGS|NODE_OPTIONS|PYTHONPATH|PYTHONSTARTUP|MATRIX_.*|LD_.*|EXECUTOR_.*|GIT_.*|GITHUB_.*|RUNNER_.*|INPUT_.*|STATE_.*|STEPS_.*|ACTIONS_.*|AIUBY_.*)$") | not))
      and (.value | type == "string" and test("^[A-Z_][A-Z0-9_]{0,63}$")));
  def shellok: . == null or . == "sh" or . == "bash" or . == "python";
  def act($d):
    def csub: type == "object" and ((.env // {}) | envok)
      and (if has("action") then $d < 3 and (has("run") | not) and (.action | act($d + 1)) and ((.with // {}) | withok) and ((.secretInputs // {}) | secok) and ((.secretEnv // {}) | senvok)
           else (.run | type == "string" and length >= 1 and length <= 8000) and ((.shell // null) | shellok)
             and ((.workingDirectory // "") | . == "" or rel) end);
    type == "object"
    and (.repo | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$") and (contains("..") | not)
      and (split("/")[1] | . != "." and (startswith(".git") | not)))
    and (.sha | type == "string" and test("^[0-9a-f]{40}$"))
    and (.contentSha256 | type == "string" and test("^[0-9a-f]{64}$"))
    and ((.path // "") | . == "" or rel)
    and (if .using == "node20" or .using == "node24" then
           (.main | rel) and ((.pre // null) | . == null or rel) and ((.post // null) | . == null or rel) and ((.steps // null) == null)
         elif .using == "composite" then
           (.main // null) == null and (.pre // null) == null and (.post // null) == null
           and (.steps | type == "array" and length >= 1 and length <= 20 and all(.[]; csub))
         else false end);
  ((.long // false) == true) as $long
  | (.version == 1)
  and ((.long // false) | type == "boolean")
  and (.steps | type == "array" and length >= 1 and length <= 10)
  and all(.steps[];
    (.name | type == "string" and test("^[a-z][a-z0-9_-]{0,39}$"))
    and (if has("action") then (has("run") | not) and (has("shell") | not) and (.action | act(1)) and ((.with // {}) | withok) and ((.secretInputs // {}) | secok) and ((.secretEnv // {}) | senvok)
         else (.run | type == "string" and length >= 1 and length <= 2000) and ((.shell // null) | shellok) and (has("with") | not) and (has("secretInputs") | not) and (has("secretEnv") | not) end)
    and ((.id // null) | . == null or (type == "string" and test("^[A-Za-z_][A-Za-z0-9_-]{0,39}$")))
    and (.timeout | type == "number" and . >= 10 and . <= (if $long then 7200 else 780 end) and . == floor)
    and ((.env // {}) | envok))
  and ([.steps[].timeout] | add <= (if $long then 7200 else 780 end))
  and ((.services // []) | type == "array" and length <= 2 and all(.[]; type == "object"
    and (.name | type == "string" and test("^[a-z][a-z0-9-]{0,29}$"))
    and (.image | type == "string" and test("^(docker\\.io/)?(library/)?(postgres|redis)(:[A-Za-z0-9._-]{1,128})?$"))
    and ((.env // {}) | type == "object" and length <= 3 and all(to_entries[]; (.key | IN("POSTGRES_USER", "POSTGRES_PASSWORD", "POSTGRES_DB"))
      and (.value | type == "string" and length <= 500 and all(explode[]; . != 0 and . != 10 and . != 13))))))
  and ([.steps[] | .id // empty] | length == (unique | length))
  and ([.steps[] | .. | objects | select(has("contentSha256"))] | length <= 20)
  and ((.github // false) | type == "boolean")
  and ((.matrix // {}) | type == "object" and length <= 2 and all(to_entries[];
    (.key | test("^MATRIX_[A-Z0-9_]{1,20}$")) and (.value | type == "string" and test("^[A-Za-z0-9._-]{1,40}$"))))
  and ((.variables // {}) | type == "object" and length <= 20 and all(to_entries[];
    (.key | test("^[A-Z_][A-Z0-9_]{0,63}$") and (test("^(PATH|HOME|TMPDIR|USER|SHELL|PWD|HOSTNAME|IFS|ENV|BASH_ENV|LANG|CI|AIUBY_CI|XDG_CACHE_HOME|PIP_CACHE_DIR|GOPATH|GOCACHE|GOTOOLCHAIN|GOFLAGS|NODE_OPTIONS|PYTHONPATH|PYTHONSTARTUP|MATRIX_.*|LD_.*|EXECUTOR_.*|GIT_.*)$") | not))
    and (.value | type == "string" and length <= 500 and all(explode[]; . != 0 and . != 10 and . != 13))))
  and ((.secrets // []) | type == "array" and length <= 20 and all(.[];
    type == "string" and test("^[A-Z_][A-Z0-9_]{0,63}$") and (test("^(PATH|HOME|TMPDIR|USER|SHELL|PWD|HOSTNAME|IFS|ENV|BASH_ENV|LANG|CI|AIUBY_CI|XDG_CACHE_HOME|PIP_CACHE_DIR|GOPATH|GOCACHE|GOTOOLCHAIN|GOFLAGS|NODE_OPTIONS|PYTHONPATH|PYTHONSTARTUP|MATRIX_.*|LD_.*|EXECUTOR_.*|GIT_.*)$") | not)))
  and ((.reports.junit // []) | type == "array" and length <= 4 and all(.[]; type == "string" and test("^[A-Za-z0-9._*-][A-Za-z0-9._/*-]{0,199}$") and (contains("..") | not)))
  and ((.artifacts // []) | type == "array" and length <= 5 and all(.[]; type == "string" and test("^[A-Za-z0-9._*-][A-Za-z0-9._/*-]{0,199}$") and (contains("..") | not)))
  and ((.debug // false) | type == "boolean")
  and ((.reports.coverage // null) | . == null or ((.format == "lcov" or .format == "cobertura") and (.path | type == "string" and test("^[A-Za-z0-9._-][A-Za-z0-9._/-]{0,199}$") and (contains("..") | not))))
' "$SPEC" >/dev/null || fail_early "especificação do job fora do formato"
DEBUG="$("$JQ" -r 'if .debug == true then 1 else 0 end' "$SPEC")"
# 0.16.0: modo GitHub (actions de terceiros). Funções em gha.sh; sem step action/id, GHA=0 e nada dele roda.
. /opt/executor/gha.sh
gha_init
MAX_PATCH_BYTES=24576
DIFF_CAP=65536
if [ "$MODE" = patch ]; then
  printf '%s' "$PATCH_B64" | base64 -d >"$OUT/patch" 2>/dev/null || fail_early "EXECUTOR_PATCH não é base64"
  PATCH_B64=""
  [ -s "$OUT/patch" ] && [ "$(wc -c <"$OUT/patch")" -le "$MAX_PATCH_BYTES" ] || fail_early "EXECUTOR_PATCH vazio ou grande demais"
fi
# ── 0.18.0: plano do modo update. A plataforma já validou; aqui é a segunda barreira (formato, tetos, programas). ──
UPDATE_DIFF_CAP=524288
UPDATE_TIMEOUT=240
if [ "$MODE" = update ]; then
  : >"$OUT/patch"
  if [ -n "$PATCH_B64" ]; then
    printf '%s' "$PATCH_B64" | base64 -d >"$OUT/patch" 2>/dev/null || fail_early "EXECUTOR_PATCH não é base64"
    [ "$(wc -c <"$OUT/patch")" -le "$MAX_PATCH_BYTES" ] || fail_early "EXECUTOR_PATCH grande demais"
  fi
  PATCH_B64=""
  printf '%s' "$UPDATE_B64" | base64 -d >"$OUT/update.json" 2>/dev/null || fail_early "EXECUTOR_UPDATE não é base64"
  UPDATE_B64=""
  # Formato, tetos e a lista FECHADA de (programa, subcomando, flags) em update-plan.jq (mesmo quadro de lib/remediation/argv.ts).
  "$JQ" -e -f /opt/executor/update-plan.jq "$OUT/update.json" >/dev/null || fail_early "EXECUTOR_UPDATE fora do formato"
  UPDATE_TIMEOUT="$("$JQ" -r '.timeout // 240' "$OUT/update.json")"
  [ "$("$JQ" '.commands | length' "$OUT/update.json")" -gt 0 ] || [ -s "$OUT/patch" ] || fail_early "EXECUTOR_UPDATE sem comando e sem patch"
fi
[ -z "$CLONE_AUTH" ] || [ -n "$CALLBACK_URL" ] || fail_early "EXECUTOR_CLONE_AUTH exige EXECUTOR_CALLBACK_URL"
# 0.24.0: no modo patch a credencial vem da rota do Code Automation (`credential`), também para o Code Repository.
if [ "$CLONE_AUTH" = platform ] && [ "$MODE" = ci ]; then
  CREDENTIAL_URL="${CALLBACK_URL%/result}/git-credential"; CREDENTIAL_CONTEXT=git-credential
else
  CREDENTIAL_URL="${CALLBACK_URL%/result}/credential"; CREDENTIAL_CONTEXT=credential
fi
CRED="$WORK/.cred"

# Usuário dos steps: ambiente limpo, só o necessário. Caches dentro de /work (memória da tarefa).
as_build() {
  "$SU" "$BUILD" env -i HOME="$WORK/home" PATH="$CI_PATH" TMPDIR="$WORK/tmp" LANG=C.UTF-8 \
    GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 "$@"
}
# Mata tudo do usuário 10002 e repete até o `pgrep` (rodando como root) não achar nada. Devolve 1 se não conseguir.
kill_build() {
  n=0
  while pgrep -u 10002 >/dev/null 2>&1; do
    "$SU" "$BUILD" kill -9 -1 2>/dev/null || true
    n=$((n + 1))
    [ "$n" -lt 50 ] || return 1
    sleep 0.1
  done
  return 0
}
now_ms() { awk '{ printf "%d", $1 * 1000 }' /proc/uptime; }

# Segredos do próprio job nunca aparecem no log (o usuário dos steps não os vê; isto é a segunda barreira).
redact() { awk 'NR == FNR { if (length($0) >= 8) k[++n] = $0; next } { for (j = 1; j <= n; j++) while ((p = index($0, k[j])) > 0) $0 = substr($0, 1, p - 1) "[redigido]" substr($0, p + length(k[j])); print }' "$OUT/known" -; }

# HMAC-SHA256 sem a chave em argumento de processo: chave lida de arquivo 0600, ipad/opad por xxd/awk e
# sha256sum sobre arquivos (RFC 2104). $1 arquivo da chave, $2 arquivo da mensagem; imprime o hex.
xor_hex() { awk -v x="$1" 'BEGIN { h = "0123456789abcdef" } { o = ""; for (i = 1; i <= length($0); i += 2) { b = (index(h, substr($0, i, 1)) - 1) * 16 + index(h, substr($0, i + 1, 1)) - 1; o = o sprintf("%02x", xor(b, x)) } printf "%s", o }'; }
hmac_sha256() {
  kh="$(xxd -p "$1" | tr -d '\n')"
  [ "${#kh}" -le 128 ] || kh="$(sha256sum <"$1" | cut -d' ' -f1)"
  while [ "${#kh}" -lt 128 ]; do kh="${kh}00"; done
  printf '%s' "$kh" | xor_hex 54 | xxd -r -p >"$OUT/ipad"
  printf '%s' "$kh" | xor_hex 92 | xxd -r -p >"$OUT/opad"
  kh=""
  cat "$OUT/ipad" "$2" | sha256sum | cut -d' ' -f1 | xxd -r -p >"$OUT/inner"
  cat "$OUT/opad" "$OUT/inner" | sha256sum | cut -d' ' -f1
  rm -f "$OUT/ipad" "$OUT/opad" "$OUT/inner"
}

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
STATUS=ok
ERROR=""
COMMIT=""

# ── Clone raso, sem credencial, como o usuário dos steps ──────────────────────────────────────────────
# Credencial só leitura do Cortex (modo patch, repositório privado): GET assinado com a mensagem fixa
# "credential:v1:<id>"; a resposta vai do curl, por pipe, para um arquivo 0600 do 10002 fora do
# repositório, lido pelo askpass.sh quando o git pede a senha do github.com, e apagado logo depois do
# fetch, ANTES de qualquer step (os processos do 10002 que viram o token morrem antes).
fetch_credential() {
  printf '%s:v1:%s' "$CREDENTIAL_CONTEXT" "$JOB_ID" >"$OUT/cred-msg"
  cts="$(date +%s)"
  { printf '%s.' "$cts"; cat "$OUT/cred-msg"; } >"$OUT/cred-signed"
  csig="$(hmac_sha256 "$OUT/key" "$OUT/cred-signed")"
  ( umask 077; printf 'x-aiuby-timestamp: %s\nx-aiuby-signature: v1=%s\nx-aiuby-executor-token: %s\n' "$cts" "$csig" "$TOKEN" >"$OUT/cred-headers" )
  rm -f "$OUT/cred-signed" "$OUT/cred-msg"
  set +e
  ( set -o pipefail
    env -i PATH=/usr/bin:/bin "$CURL" -sS -f --proto '=https' --max-redirs 0 --max-time 20 --retry 2 --retry-delay 2 --max-filesize 4096 \
      -H 'user-agent: AIUBY-Executor-CI/1' -H @"$OUT/cred-headers" -o - "$CREDENTIAL_URL" \
    | as_build sh -c 'umask 077 && mkdir -p "$1" && chmod 0700 "$1" && head -c 4096 >"$1/token"' sh "$CRED" )
  code=$?
  set -e
  rm -f "$OUT/cred-headers"
  [ "$code" = 0 ] || return 1
  # 0.7.1: token fine-grained colado (`github_pat_`) ou token de instalação do GitHub App (`ghs_`, 1 h, um repositório;
  # o formato novo do GitHub passa de 300 caracteres, por isso o teto de 2000 e a leitura de até 4 KiB).
  # O regex do busybox não aceita repetição acima de 255: o tamanho do `ghs_` é conferido à parte (20 a 2000).
  if [ "$CLONE_AUTH" = gitlab ]; then
    # Token de projeto/pessoal do GitLab (glpat-… ou prefixo próprio do self-managed): 20 a 300 caracteres, mesmo formato
    # que a plataforma aceita ao ligar o projeto. A origem esperada vai ao lado, para o askpass-gitlab.sh responder só a ela.
    as_build grep -Eqx '[A-Za-z0-9_.-]+' "$CRED/token" || return 1
    tok_len="$(as_build sh -c 'wc -c <"$1"' sh "$CRED/token" | tr -d ' ')"
    [ "$tok_len" -ge 20 ] && [ "$tok_len" -le 301 ] || return 1
    printf '%s' "$GIT_ORIGIN" | as_build sh -c 'umask 077 && cat >"$1/origin"' sh "$CRED" || return 1
  elif [ "$GIT_PROVIDER" = aiuby ]; then
    # 0.23.0: token do Code Repository (rota git-credential no ci; 0.24.0: rota credential no patch); o tamanho exato vem do regex.
    as_build grep -Eqx "$AIUBY_TOKEN_RE" "$CRED/token" || return 1
  else
  as_build grep -Eqx '(github_pat_[A-Za-z0-9_]{20,250}|ghs_[A-Za-z0-9_.-]+)' "$CRED/token" || return 1
  tok_len="$(as_build sh -c 'wc -c <"$1"' sh "$CRED/token" | tr -d ' ')"
  [ "$tok_len" -ge 24 ] && [ "$tok_len" -le 2004 ] || return 1
  fi
  ( umask 077; as_build cat "$CRED/token" >>"$OUT/known"; printf '\n' >>"$OUT/known" )
}
drop_cred() { as_build rm -rf "$CRED"; }
git_fetch() {
  if [ -n "${GIT_PIN:-}" ]; then
    # GitLab: o host vai ao endereço conferido na validação (sem nova consulta ao DNS).
    as_build "$@" timeout -s KILL "$CLONE_TIMEOUT" git -C "$SRC" -c protocol.version=2 -c http.followRedirects=false -c protocol.allow=never \
      -c protocol.https.allow=always -c http.curloptResolve="$GIT_PIN" fetch -q --depth 1 --no-tags origin "$REF"
    return
  fi
  as_build "$@" timeout -s KILL "$CLONE_TIMEOUT" git -C "$SRC" -c protocol.version=2 -c http.followRedirects=false -c protocol.allow=never \
    -c protocol.https.allow=always fetch -q --depth 1 --no-tags origin "$REF"
}
fetch_repo() {
  [ -n "$CLONE_AUTH" ] || { git_fetch env; return; }
  fetch_credential || { CLONE_ERROR=credential_failed; drop_cred; return 1; }
  set +e
  # O askpass segue o provedor: GitLab (origem gravada ao lado do token), Code Repository (origem fixa git.aiuby.com) ou GitHub.
  case "$GIT_PROVIDER" in
    gitlab) ASKPASS=/opt/executor/askpass-gitlab.sh ;;
    aiuby) ASKPASS=/opt/executor/askpass-aiuby.sh ;;
    *) ASKPASS=/opt/executor/askpass.sh ;;
  esac
  git_fetch env GIT_ASKPASS="$ASKPASS"
  code=$?
  set -e
  drop_cred
  kill_build || fail_early "processos do usuário dos steps não morreram depois do fetch"
  return $code
}
CLONE_ERROR=clone_failed
clone() {
  as_build sh -c 'rm -rf "$1" && mkdir -p "$1" "$2/home" "$2/tmp" "$2/.cache"' sh "$SRC" "$WORK"
  as_build git -C "$SRC" init -q
  as_build git -C "$SRC" config credential.helper ''
  as_build git -C "$SRC" config core.hooksPath /dev/null
  as_build git -C "$SRC" remote add origin "$REPO_URL"
  if [ "$LAB" = 1 ] && [ -n "$LAB_SOURCE" ]; then
    # Laboratório (0.16.0): cópia do diretório montado e um commit local no lugar do clone.
    as_build sh -c 'cp -R "$1/." "$2/" && cd "$2" && git add -A && git -c user.name=lab -c user.email=lab@example.invalid -c commit.gpgsign=false commit -qm lab' \
      sh "$LAB_SOURCE" "$SRC" || return 1
  else
    fetch_repo || return 1
    as_build git -C "$SRC" -c advice.detachedHead=false checkout -q FETCH_HEAD || return 1
  fi
  COMMIT="$(as_build git -C "$SRC" rev-parse HEAD)"
  echo "$COMMIT" | grep -Eqx '[0-9a-f]{40}' || return 1
}
if ! clone >"$OUT/clone.log" 2>&1; then
  STATUS=failed; ERROR="$CLONE_ERROR"; COMMIT=""
  echo "[executor-ci] clone falhou ($CLONE_ERROR: repositório privado sem credencial, inexistente ou ref inválido)" >&2
elif [ "$(as_build du -sm "$SRC" | cut -f1)" -gt "$MAX_REPO_MB" ]; then
  STATUS=failed; ERROR=repo_too_large
fi
drop_cred
kill_build || fail_early "processos do usuário dos steps não morreram"

# ── Modo patch: aplica o diff e captura o diff final ANTES dos steps ─────────────────────────────────
# O patch chega ao 10002 pelo stdin (o arquivo do root não é legível por ele). `git apply` recusa
# caminho fora da árvore e escrita através de link simbólico; --check antes, para não aplicar pela metade.
APPLIED=false
: >"$OUT/apply.tail"
DIFF_TRUNC=false
TREE_CHANGED=false
UPDATE_OUTSIDE=false
: >"$OUT/diff"
GITSAFE='-c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.quotepath=off'
apply_patch() {
  as_build sh -c 'umask 077 && cat >"$1"' sh "$WORK/tmp/aiuby.patch" <"$OUT/patch" || return 1
  as_build git -C "$SRC" $GITSAFE apply --check -v --whitespace=nowarn "$WORK/tmp/aiuby.patch" || return 1
  as_build git -C "$SRC" $GITSAFE apply --whitespace=nowarn "$WORK/tmp/aiuby.patch" || return 1
  as_build rm -f "$WORK/tmp/aiuby.patch"
  as_build git -C "$SRC" $GITSAFE add -A || return 1
  # Sinal para a plataforma: o gerenciador mexeu em arquivo FORA do plano (versionado ou novo, não ignorado), além das
  # pastas de instalação (node_modules, .yarn, .pnp). Esses arquivos não entram no diff; a plataforma recusa o PR.
  as_build git -C "$SRC" $GITSAFE status --porcelain=v1 -z --no-renames --untracked-files=all >"$OUT/status.z" || return 1
  if tr '\0' '\n' <"$OUT/status.z" | awk 'substr($0, 2, 1) != " "' | cut -c4- \
      | grep -v -E '(^|/)(node_modules|\.yarn)/|(^|/)\.pnp\.(c?js|loader\.mjs)$' | grep -q .; then
    UPDATE_OUTSIDE=true
    echo "[executor-ci] o gerenciador mexeu em arquivos fora do plano (ficam fora do diff)" >&2
  fi
  rm -f "$OUT/status.z"
  as_build git -C "$SRC" $GITSAFE diff --cached --no-color --no-ext-diff --no-renames HEAD | head -c $((DIFF_CAP + 1)) >"$OUT/diff.raw" || return 1
  as_build git -C "$SRC" $GITSAFE diff --cached --name-only --no-renames HEAD >"$OUT/changed" || return 1
  TREE_BEFORE="$(as_build git -C "$SRC" $GITSAFE write-tree)" || return 1
}

# ── 0.14.0: lockfile regenerado pelo setup (case RemédiosJÁ, L5) ────────────────────────────────────
# Patch que muda package.json/composer.json: o setup (ex.: `yarn install`) reescreve o lockfile DEPOIS do diff
# capturado. Só os lockfiles conhecidos, na mesma pasta do manifesto, já versionados no HEAD e não tocados pelo
# patch. Antes dos steps o root guarda uma cópia (lida pelo 10002, só arquivo regular até LOCK_MAX_BYTES); depois
# dos steps, se todos passaram, lê de novo e o diff entre as duas cópias sai de um `git diff --no-index` do ROOT,
# fora do repositório (nenhuma configuração do repositório, que os steps podem ter mexido, vale). O trecho vai no
# fim do diff final, redigido, só se couber (LOCK_DIFF_CAP e DIFF_CAP); senão o resultado diz `too_large`.
# Retorno: `lockfiles: [{path, result: included|too_large|missing}]` (campo novo e opcional).
LOCK_MAX_BYTES=4194304
LOCK_DIFF_CAP=32768
LOCK_MAX_FILES=12
: >"$OUT/locks.list"
: >"$OUT/locks.jsonl"
lock_candidates() {
  while IFS= read -r f; do
    case "$f" in ''|/*|*..*|*[!A-Za-z0-9._/@+-]*) continue ;; esac
    case "$f" in */*) d="${f%/*}/" ;; *) d="" ;; esac
    case "${f##*/}" in
      package.json) printf '%s\n' "${d}yarn.lock" "${d}package-lock.json" "${d}pnpm-lock.yaml" ;;
      composer.json) printf '%s\n' "${d}composer.lock" ;;
    esac
  done <"$OUT/changed" | sort -u | head -n "$LOCK_MAX_FILES"
}
lock_size() { # tamanho do arquivo regular (não link) no repositório, lido pelo usuário dos steps; vazio se não há
  timeout -s KILL 20 "$SU" "$BUILD" sh -c 'f="$1/$2"; [ -f "$f" ] && [ ! -L "$f" ] && wc -c <"$f"' ls "$SRC" "$1" 2>/dev/null | tr -d ' '
}
lock_copy() { # $1 caminho, $2 destino (do root); 0 se copiou inteiro
  timeout -s KILL 30 "$SU" "$BUILD" sh -c 'f="$1/$2"; [ -f "$f" ] && [ ! -L "$f" ] && head -c "$3" "$f"' lc "$SRC" "$1" "$((LOCK_MAX_BYTES + 1))" >"$2" 2>/dev/null || return 1
  [ "$(wc -c <"$2")" -le "$LOCK_MAX_BYTES" ]
}
lock_result() { "$JQ" -nc --arg p "$1" --arg r "$2" '{path: $p, result: $r}' >>"$OUT/locks.jsonl"; }
lock_snapshot() {
  lock_candidates >"$OUT/locks.cand" || return 0
  while IFS= read -r c; do
    grep -qxF -- "$c" "$OUT/changed" && continue
    as_build git -C "$SRC" $GITSAFE ls-files --error-unmatch -- "$c" >/dev/null 2>&1 || continue
    s="$(lock_size "$c")"
    [ -n "$s" ] || continue
    if [ "$s" -gt "$LOCK_MAX_BYTES" ]; then lock_result "$c" too_large; continue; fi
    mkdir -p "$OUT/lk/a/$(dirname "$c")" "$OUT/lk/b/$(dirname "$c")"
    if lock_copy "$c" "$OUT/lk/a/$c"; then printf '%s\n' "$c" >>"$OUT/locks.list"; else lock_result "$c" too_large; fi
  done <"$OUT/locks.cand"
  rm -f "$OUT/locks.cand"
}
lock_capture() {
  : >"$OUT/lock.diff"
  while IFS= read -r c; do
    if ! lock_copy "$c" "$OUT/lk/b/$c"; then
      if [ -n "$(lock_size "$c")" ]; then lock_result "$c" too_large; else lock_result "$c" missing; fi
      continue
    fi
    cmp -s "$OUT/lk/a/$c" "$OUT/lk/b/$c" && continue
    set +e
    ( cd "$OUT/lk" && env -i PATH=/usr/bin:/bin HOME="$OUT/lk" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CEILING_DIRECTORIES="$OUT" \
      timeout -s KILL 60 git diff --no-index --no-prefix --no-color --no-ext-diff --no-textconv --no-renames -- "a/$c" "b/$c" ) >"$OUT/lock.one" 2>/dev/null
    code=$?
    set -e
    if [ "$code" != 1 ] || [ ! -s "$OUT/lock.one" ]; then lock_result "$c" too_large; continue; fi
    if [ $(( $(wc -c <"$OUT/lock.diff") + $(wc -c <"$OUT/lock.one") )) -gt "$LOCK_DIFF_CAP" ] \
      || [ $(( $(wc -c <"$OUT/diff") + $(wc -c <"$OUT/lock.diff") + $(wc -c <"$OUT/lock.one") )) -gt "$DIFF_CAP" ]; then
      lock_result "$c" too_large; continue
    fi
    cat "$OUT/lock.one" >>"$OUT/lock.diff"
    lock_result "$c" included
  done <"$OUT/locks.list"
  [ ! -s "$OUT/lock.diff" ] || redact <"$OUT/lock.diff" >>"$OUT/diff"
  rm -rf "$OUT/lk" "$OUT/lock.one" "$OUT/lock.diff"
}

# ── 0.18.0: modo update. Patch de texto opcional, comandos do gerenciador (argv do plano, sem shell, como o usuário dos
# steps, na pasta do plano, com prazo e ambiente limpo), e o diff SÓ dos arquivos do plano, capturado antes dos steps.
update_apply() {
  if [ -s "$OUT/patch" ]; then
    as_build sh -c 'umask 077 && cat >"$1"' sh "$WORK/tmp/aiuby.patch" <"$OUT/patch" || return 1
    # Antes de aplicar: o patch só toca arquivos do plano (sem renomear, sem caminho fora da lista).
    as_build git -C "$SRC" $GITSAFE apply --numstat -z "$WORK/tmp/aiuby.patch" >"$OUT/patch.numstat" || return 1
    psum="$(as_build git -C "$SRC" $GITSAFE apply --summary "$WORK/tmp/aiuby.patch")" || return 1
    "$JQ" -e -R -s --argjson files "$("$JQ" -c '.files' "$OUT/update.json")" --arg summary "$psum" -f /opt/executor/patch-files.jq "$OUT/patch.numstat" >/dev/null \
      || { echo "[executor-ci] o patch da plataforma toca arquivo fora do plano" >&2; return 1; }
    as_build git -C "$SRC" $GITSAFE apply --check -v --whitespace=nowarn "$WORK/tmp/aiuby.patch" || return 1
    as_build git -C "$SRC" $GITSAFE apply --whitespace=nowarn "$WORK/tmp/aiuby.patch" || return 1
    as_build rm -f "$WORK/tmp/aiuby.patch"
  fi
  udir="$("$JQ" -r '.dir' "$OUT/update.json")"
  # A pasta tem de existir e ser diretório de verdade dentro do clone (link simbólico para fora é recusado).
  as_build sh -c 'd="$1/$2"; [ -d "$d" ] && r="$(cd "$d" && pwd -P)" && case "$r/" in "$1"/*) exit 0 ;; *) exit 1 ;; esac' ud "$SRC" "$udir" || { echo "[executor-ci] pasta do plano inválida" >&2; return 1; }
  cn="$("$JQ" '.commands | length' "$OUT/update.json")"
  ci_=0
  while [ "$ci_" -lt "$cn" ]; do
    echo "[executor-ci] atualização $ci_: $("$JQ" -r --argjson i "$ci_" '.commands[$i] | join(" ")' "$OUT/update.json")"
    # argv por NUL → xargs -0: nenhum argumento passa por shell. Cada comando com o prazo inteiro da atualização.
    ( cd "$SRC/$udir" && "$JQ" -j --argjson i "$ci_" '.commands[$i][] | ., "\u0000"' "$OUT/update.json" \
      | xargs -0 -r timeout -s KILL "$UPDATE_TIMEOUT" "$SU" "$BUILD" env -i HOME="$WORK/home" PATH="$CI_PATH" TMPDIR="$WORK/tmp" LANG=C.UTF-8 CI=true \
          XDG_CACHE_HOME="$WORK/.cache" npm_config_cache="$WORK/.cache/npm" PIP_CACHE_DIR="$WORK/.cache/pip" COMPOSER_HOME="$WORK/.cache/composer" \
          GOPATH="$WORK/go" GOCACHE="$WORK/.cache/go-build" GOTOOLCHAIN=local GOFLAGS=-mod=mod COREPACK_ENABLE_DOWNLOAD_PROMPT=0 COREPACK_HOME="$WORK/.cache/corepack" \
          GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 ) </dev/null || return 1
    kill_build || return 1
    ci_=$((ci_ + 1))
  done
  # Só os arquivos do plano entram no índice (node_modules, caches e o que mais o gerenciador criar ficam de fora).
  # Arquivo do plano que não existe nem é versionado (ex.: npm-shrinkwrap.json) é pulado.
  "$JQ" -j '.files[] | ., "\u0000"' "$OUT/update.json" | as_build sh -c 'cd "$1" && shift && xargs -0 sh -c '"'"'for f; do
      if [ -e "$f" ] || git ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then git -c core.hooksPath=/dev/null -c core.fsmonitor=false add -A -- "$f" || exit 1; fi
    done'"'"' add' up "$SRC" || return 1
  as_build git -C "$SRC" $GITSAFE diff --cached --no-color --no-ext-diff --no-renames HEAD | head -c $((DIFF_CAP + 1)) >"$OUT/diff.raw" || return 1
  as_build git -C "$SRC" $GITSAFE diff --cached --name-only --no-renames HEAD >"$OUT/changed" || return 1
  TREE_BEFORE="$(as_build git -C "$SRC" $GITSAFE write-tree)" || return 1
}
if [ "$MODE" = update ] && [ "$STATUS" = ok ]; then
  DIFF_CAP="$UPDATE_DIFF_CAP"
  if update_apply >"$OUT/apply.log" 2>&1; then
    if [ ! -s "$OUT/changed" ]; then
      STATUS=failed; ERROR=update_no_change
      echo "[executor-ci] a atualização não mudou nenhum arquivo do plano" >&2
    else
      APPLIED=true
      if [ "$(wc -c <"$OUT/diff.raw")" -gt "$DIFF_CAP" ]; then DIFF_TRUNC=true; : >"$OUT/diff"; else redact <"$OUT/diff.raw" >"$OUT/diff"; fi
    fi
  else
    STATUS=failed; ERROR=update_failed
    echo "[executor-ci] a atualização do gerenciador de pacotes falhou" >&2
  fi
  [ "$APPLIED" = true ] || tail -n 30 "$OUT/apply.log" | redact | head -c 4000 >"$OUT/apply.tail" || : >"$OUT/apply.tail"
  kill_build || fail_early "processos do usuário dos steps não morreram depois da atualização"
fi

if [ "$MODE" = patch ] && [ "$STATUS" = ok ]; then
  if apply_patch >"$OUT/apply.log" 2>&1; then
    APPLIED=true
    if [ "$(wc -c <"$OUT/diff.raw")" -gt "$DIFF_CAP" ]; then DIFF_TRUNC=true; : >"$OUT/diff"; else redact <"$OUT/diff.raw" >"$OUT/diff"; fi
    [ "$DIFF_TRUNC" = true ] || lock_snapshot || echo "[executor-ci] lockfile: cópia antes do setup falhou; segue sem" >&2
  else
    STATUS=failed; ERROR=patch_did_not_apply
    echo "[executor-ci] o patch não aplicou na base" >&2
    # 0.13.0: o fim do log do `git apply`, redigido, volta no resultado (nenhum segredo conhecido passa).
    tail -n 30 "$OUT/apply.log" | redact | head -c 4000 >"$OUT/apply.tail" || : >"$OUT/apply.tail"
  fi
  kill_build || fail_early "processos do usuário dos steps não morreram depois do patch"
fi

# ── Segredos do pipeline (0.5.0, modo ci) e do ambiente do agente (0.22.0, modo patch) ────────────────
# 0.22.0 (Cosmos R2, Ambientes): o Code Automation manda os nomes dos segredos do ambiente escolhido e a execução os
# busca do mesmo jeito em <callback>/../secrets (rota do Code Automation, entrega única por tentativa).
# A especificação traz só os NOMES. Os valores vêm por GET assinado com a mensagem fixa "ci-secrets:v1:<id>"
# (uma vez por tentativa), ficam em arquivo 0600 do root, entram na lista da redação do log e só chegam aos
# steps como variável de ambiente. Falhou a busca: nenhum step roda (erro `secrets_failed`).
# 0.16.0: um arquivo por segredo em $OUT/secrets/<NOME> (valor exato, pode ter várias linhas, como uma chave privada):
# nada de lista NOME=valor por linha. Os steps recebem o valor como argumento do `env -i`, nunca por linha.
rm -rf "$OUT/secrets"; mkdir -m 0700 "$OUT/secrets"
# Acrescenta ao "$@" do chamador NOME=valor de cada segredo do stage (valor inteiro, quebras de linha incluídas).
# Uso: eval "$SECRET_ARGS" dentro da função/subshell que monta os argumentos.
SECRET_ARGS='for sf in "$OUT/secrets"/*; do [ -f "$sf" ] || continue; sv="$(cat "$sf"; printf x)"; set -- "$@" "${sf##*/}=${sv%x}"; done; sv=""'
fetch_secrets() {
  printf 'ci-secrets:v1:%s' "$JOB_ID" >"$OUT/sec-msg"
  sts="$(date +%s)"
  { printf '%s.' "$sts"; cat "$OUT/sec-msg"; } >"$OUT/sec-signed"
  ssig="$(hmac_sha256 "$OUT/key" "$OUT/sec-signed")"
  ( umask 077; printf 'x-aiuby-timestamp: %s\nx-aiuby-signature: v1=%s\nx-aiuby-executor-token: %s\n' "$sts" "$ssig" "$TOKEN" >"$OUT/sec-headers" )
  rm -f "$OUT/sec-signed" "$OUT/sec-msg"
  set +e
  if [ "$LAB" = 1 ] && [ -n "$LAB_SECRETS" ]; then
    ( umask 077; head -c 131072 "$LAB_SECRETS" >"$OUT/secrets.json" )
  else
  ( umask 077
    env -i PATH=/usr/bin:/bin "$CURL" -sS -f --proto '=https' --max-redirs 0 --max-time 20 --retry 2 --retry-delay 2 --max-filesize 131072 \
      -H 'user-agent: AIUBY-Executor-CI/1' -H @"$OUT/sec-headers" -o "$OUT/secrets.json" "${CALLBACK_URL%/result}/secrets" )
  fi
  code=$?
  set -e
  rm -f "$OUT/sec-headers"
  [ "$code" = 0 ] || return 1
  # Só nomes que a especificação pediu; valor de 8 a 4000 caracteres, sem NUL. 0.16.0: quebra de linha aceita (chave
  # privada); cada linha de 8+ caracteres entra na redação.
  "$JQ" -e --slurpfile spec "$SPEC" '
    type == "object" and length >= 1 and length <= 20
    and ((keys - ($spec[0].secrets // [])) | length == 0)
    and all(to_entries[]; (.value | type == "string" and length >= 8 and length <= 4000 and all(explode[]; . != 0)))
  ' "$OUT/secrets.json" >/dev/null || return 1
  ( umask 077
    "$JQ" -r 'keys[]' "$OUT/secrets.json" | while IFS= read -r sk; do
      "$JQ" -j --arg k "$sk" '.[$k]' "$OUT/secrets.json" >"$OUT/secrets/$sk"
    done
    "$JQ" -r '.[]' "$OUT/secrets.json" | tr '\r' '\n' >>"$OUT/known" )
  rm -f "$OUT/secrets.json"
}
if { [ "$MODE" = ci ] || [ "$MODE" = patch ]; } && [ "$STATUS" = ok ] && [ "$("$JQ" '(.secrets // []) | length' "$SPEC")" -gt 0 ]; then
  if { [ -z "$CALLBACK_URL" ] && [ -z "$LAB_SECRETS" ]; } || ! fetch_secrets; then
    STATUS=failed; ERROR=secrets_failed
    rm -f "$OUT/secrets.json"; rm -rf "$OUT/secrets"; mkdir -m 0700 "$OUT/secrets"
    echo "[executor-ci] não foi possível buscar os segredos do pipeline" >&2
  fi
fi

# ── Cache de dependências (0.9.0), só no modo ci ─────────────────────────────────────────────────────
# Diretório e lockfiles de cada preset são FIXOS aqui (o plano só escolhe quais presets): o job não manda
# restaurar nem empacotar outro lugar. Download e envio pelo root (curl só https para storage.googleapis.com);
# extração e empacotamento como o usuário dos steps, dentro de /work. Tarball com caminho absoluto ou `..` é
# recusado antes de extrair.
CACHE=0
: >"$OUT/cache-result.jsonl"
CACHE_GET_TIMEOUT=120
CACHE_PUT_TIMEOUT=180
if [ "$MODE" = ci ] && [ -n "$CACHE_B64" ] && [ "$STATUS" = ok ]; then
  case "$CACHE_B64" in *[!A-Za-z0-9+/=]*) echo "[executor-ci] cache: EXECUTOR_CACHE fora do base64; sem cache" >&2 ;; *)
    if printf '%s' "$CACHE_B64" | base64 -d >"$OUT/cache.json" 2>/dev/null && "$JQ" -e '
      (.v == 1) and (.max | type == "number" and . >= 1 and . <= 2147483648 and . == floor)
      and (.presets | type == "array" and length >= 1 and length <= 4 and all(.[];
        (.id | IN("npm", "pip", "gomod", "gobuild", "composer", "pub", "gradle", "yarn", "pnpm", "maven", "nuget")) and (.key | type == "string" and test("^[a-z0-9][a-z0-9._-]{0,63}$"))))
      and (.entries | type == "array" and length <= 12 and all(.[];
        (.preset | IN("npm", "pip", "gomod", "gobuild", "composer", "pub", "gradle", "yarn", "pnpm", "maven", "nuget")) and (.hash | type == "string" and test("^[0-9a-f]{64}$"))
        and (.url | type == "string" and test("^https://storage\\.googleapis\\.com/[a-z0-9][a-z0-9_.-]{2,62}/ws/[^?#]+\\.tgz\\?[A-Za-z0-9%._~=&-]+$") and length <= 4000)))
      and (.put == null or ((.put.url | test("^https://storage\\.googleapis\\.com/[a-z0-9][a-z0-9_-]{2,62}$"))
        and (.put.prefix | type == "string" and test("^ws/[A-Za-z0-9_-]{1,64}/[a-z0-9]{2,25}/[a-z0-9]{2,12}/$"))
        and (.put.fields | type == "object" and all(to_entries[]; (.key | IN("policy", "x-goog-algorithm", "x-goog-credential", "x-goog-date", "x-goog-signature"))
          and (.value | type == "string" and length <= 8000 and all(explode[]; . != 0 and . != 10 and . != 13)))) and (.put.fields | length == 5)))
    ' "$OUT/cache.json" >/dev/null; then CACHE=1; else echo "[executor-ci] cache: plano fora do formato; sem cache" >&2; fi ;;
  esac
fi
CACHE_B64=""
cache_dir() { case "$1" in npm) echo .cache/npm ;; pip) echo .cache/pip ;; gomod) echo go/pkg/mod ;; gobuild) echo .cache/go-build ;;
  composer) echo .cache/composer ;; pub) echo .cache/pub ;; gradle) echo .cache/gradle/caches/modules-2 ;;
  yarn) echo .cache/yarn ;; pnpm) echo home/.local/share/pnpm/store ;; maven) echo home/.m2/repository ;; nuget) echo .cache/nuget/packages ;; esac; }
cache_locks() { case "$1" in npm) echo 'package-lock.json npm-shrinkwrap.json' ;; pip) echo 'requirements.txt requirements-dev.txt poetry.lock Pipfile.lock uv.lock' ;; gomod|gobuild) echo go.sum ;;
  composer) echo composer.lock ;; pub) echo pubspec.lock ;; yarn) echo yarn.lock ;; pnpm) echo pnpm-lock.yaml ;; maven) echo pom.xml ;;
  nuget) echo 'packages.lock.json Directory.Packages.props Directory.Build.props global.json nuget.config NuGet.Config' ;;
  gradle) echo 'pubspec.lock android/gradle/wrapper/gradle-wrapper.properties android/settings.gradle android/settings.gradle.kts android/build.gradle android/build.gradle.kts android/app/build.gradle android/app/build.gradle.kts gradle/wrapper/gradle-wrapper.properties settings.gradle settings.gradle.kts build.gradle build.gradle.kts' ;; esac; }
# Hash dos lockfiles (nome e conteúdo, na raiz do repositório), lidos como o usuário dos steps; sem lockfile: hash do vazio.
cache_hash() {
  timeout -s KILL 20 "$SU" "$BUILD" sh -c 'cd "$1" || exit 0; shift; for f in "$@"; do [ -f "$f" ] && [ ! -L "$f" ] && { printf "%s\n" "$f"; cat -- "$f"; }; done; exit 0' ch "$SRC" $(cache_locks "$1") 2>/dev/null | sha256sum | cut -d' ' -f1
}
cache_restore() { # $1 índice do preset no plano
  cid="$("$JQ" -r ".presets[$1].id" "$OUT/cache.json")"; ckey="$("$JQ" -r ".presets[$1].key" "$OUT/cache.json")"
  chash="$(cache_hash "$cid")"; echo "$chash" >"$OUT/cache-hash-$1"
  # Exato primeiro; sem ele, o mais novo do mesmo preset e chave (o plano já vem do mais novo para o mais velho).
  # 0.11.0: sem lockfile nenhum (hash do vazio), nunca é "exato": senão o primeiro arquivo gravado ficaria para sempre.
  if [ "$chash" = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]; then curl_url=""
  else curl_url="$("$JQ" -r --arg p "$cid" --arg k "$ckey" --arg h "$chash" '[.entries[] | select(.preset == $p and .key == $k and .hash == $h)][0].url // empty' "$OUT/cache.json")"; fi
  ckind=exact
  if [ -z "$curl_url" ]; then
    ckind=partial
    curl_url="$("$JQ" -r --arg p "$cid" --arg k "$ckey" '[.entries[] | select(.preset == $p and .key == $k)][0].url // empty' "$OUT/cache.json")"
  fi
  [ -n "$curl_url" ] || { echo miss >"$OUT/cache-kind-$1"; echo "[executor-ci] cache $cid: nada para restaurar" >&2; return 0; }
  t0="$(now_ms)"
  printf 'url = "%s"\n' "$curl_url" >"$OUT/cache-curl"
  curl_url=""
  set +e
  env -i PATH=/usr/bin:/bin "$CURL" -sS -f --proto '=https' --max-redirs 0 --max-time "$CACHE_GET_TIMEOUT" --max-filesize "$("$JQ" -r .max "$OUT/cache.json")" \
    -H 'user-agent: AIUBY-Executor-CI/1' -K "$OUT/cache-curl" -o "$OUT/cache-in.tgz"
  code=$?
  set -e
  rm -f "$OUT/cache-curl"
  if [ "$code" != 0 ]; then echo miss >"$OUT/cache-kind-$1"; rm -f "$OUT/cache-in.tgz"; echo "[executor-ci] cache $cid: download falhou (curl $code)" >&2; return 0; fi
  chmod 0644 "$OUT/cache-in.tgz"
  # Lista antes de extrair: nada absoluto, nada com `..`.
  if ! timeout -s KILL 60 "$SU" "$BUILD" tar -tzf - <"$OUT/cache-in.tgz" >"$OUT/cache-list" 2>/dev/null || grep -Eq '(^/|(^|/)\.\.(/|$))' "$OUT/cache-list"; then
    echo miss >"$OUT/cache-kind-$1"; rm -f "$OUT/cache-in.tgz" "$OUT/cache-list"; echo "[executor-ci] cache $cid: arquivo recusado" >&2; return 0
  fi
  cdir="$WORK/$(cache_dir "$cid")"
  if timeout -s KILL "$CACHE_GET_TIMEOUT" "$SU" "$BUILD" sh -c 'mkdir -p "$1" && tar -xzf - -C "$1"' cx "$cdir" <"$OUT/cache-in.tgz" 2>/dev/null; then
    echo "$ckind" >"$OUT/cache-kind-$1"; echo "$(( $(now_ms) - t0 ))" >"$OUT/cache-ms-$1"
    echo "[executor-ci] cache $cid: restaurado ($ckind, $(( $(wc -c <"$OUT/cache-in.tgz") / 1024 )) KiB, $(( $(now_ms) - t0 )) ms)" >&2
  else
    echo miss >"$OUT/cache-kind-$1"; echo "[executor-ci] cache $cid: extração falhou" >&2
  fi
  rm -f "$OUT/cache-in.tgz" "$OUT/cache-list"
  kill_build || fail_early "processos do usuário dos steps não morreram depois do cache"
}
cache_save() { # $1 índice do preset no plano
  cid="$("$JQ" -r ".presets[$1].id" "$OUT/cache.json")"; ckey="$("$JQ" -r ".presets[$1].key" "$OUT/cache.json")"
  [ "$(cat "$OUT/cache-kind-$1" 2>/dev/null)" != exact ] || return 0
  chash="$(cat "$OUT/cache-hash-$1")"
  # 0.17.0: sem lockfile (hash do vazio) e com algo restaurado, não reenvia a cada execução: o arquivo se renova quando o
  # lifecycle do bucket o apaga (o cache automático por imagem liga presets em repositório que não tem lockfile).
  if [ "$chash" = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] && [ "$(cat "$OUT/cache-kind-$1" 2>/dev/null)" = partial ]; then
    echo "[executor-ci] cache $cid: sem lockfile e já restaurado; não reenvia" >&2; return 0
  fi
  cdir="$WORK/$(cache_dir "$cid")"
  t0="$(now_ms)"
  set +e
  timeout -s KILL "$CACHE_PUT_TIMEOUT" "$SU" "$BUILD" sh -c '[ -d "$1" ] && cd "$1" && tar -czf - .' cs "$cdir" >"$OUT/cache-out.tgz" 2>/dev/null
  code=$?
  set -e
  kill_build || fail_early "processos do usuário dos steps não morreram depois do cache"
  size="$(wc -c <"$OUT/cache-out.tgz")"
  if [ "$code" != 0 ] || [ "$size" -lt 1 ] || [ "$size" -gt "$("$JQ" -r .max "$OUT/cache.json")" ]; then
    rm -f "$OUT/cache-out.tgz"; echo "[executor-ci] cache $cid: nada a enviar (vazio, falhou ou passou do teto)" >&2; return 0
  fi
  # Campos da política em arquivos (fora da linha de comando); o nome sai do prefixo que a política exige.
  for f in policy x-goog-algorithm x-goog-credential x-goog-date x-goog-signature; do "$JQ" -j --arg f "$f" '.put.fields[$f]' "$OUT/cache.json" >"$OUT/cache-f-$f"; done
  printf '%s%s-%s-%s.tgz' "$("$JQ" -r .put.prefix "$OUT/cache.json")" "$cid" "$ckey" "$chash" >"$OUT/cache-f-key"
  set +e
  http="$(env -i PATH=/usr/bin:/bin "$CURL" -sS -o /dev/null -w '%{http_code}' --proto '=https' --max-redirs 0 --max-time "$CACHE_PUT_TIMEOUT" -H 'user-agent: AIUBY-Executor-CI/1' \
    -F "key=<$OUT/cache-f-key" -F "policy=<$OUT/cache-f-policy" -F "x-goog-algorithm=<$OUT/cache-f-x-goog-algorithm" -F "x-goog-credential=<$OUT/cache-f-x-goog-credential" \
    -F "x-goog-date=<$OUT/cache-f-x-goog-date" -F "x-goog-signature=<$OUT/cache-f-x-goog-signature" -F "file=@$OUT/cache-out.tgz;type=application/gzip" \
    "$("$JQ" -r .put.url "$OUT/cache.json")")"
  set -e
  rm -f "$OUT/cache-out.tgz" "$OUT"/cache-f-*
  echo "[executor-ci] cache $cid: enviado (HTTP $http, $((size / 1024)) KiB, $(( $(now_ms) - t0 )) ms)" >&2
}
if [ "$CACHE" = 1 ]; then
  ci=0; cn="$("$JQ" '.presets | length' "$OUT/cache.json")"
  while [ "$ci" -lt "$cn" ]; do cache_restore "$ci"; ci=$((ci + 1)); done
  # 0.10.0: resultado por preset para o retorno (insights). Melhor esforço, como o resto do cache.
  ci=0
  while [ "$ci" -lt "$cn" ]; do
    ckind="$(cat "$OUT/cache-kind-$ci" 2>/dev/null || echo miss)"; case "$ckind" in exact|partial) ;; *) ckind=miss ;; esac
    cms="$(cat "$OUT/cache-ms-$ci" 2>/dev/null || echo 0)"; case "$cms" in ''|*[!0-9]*) cms=0 ;; esac
    "$JQ" -nc --arg p "$("$JQ" -r ".presets[$ci].id" "$OUT/cache.json")" --arg r "$ckind" --argjson ms "$cms" \
      '{preset: $p, result: $r, restore_ms: (if $ms > 600000 then 600000 else $ms end)}' >>"$OUT/cache-result.jsonl" 2>/dev/null || :
    ci=$((ci + 1))
  done
fi

# ── Espelhos de dependências (0.17.0), modos ci e patch ──────────────────────────────────────────────
# Repositórios remotos do Artifact Registry (pacote público em cache, mesma região): o tráfego vai a
# <região>-<formato>.pkg.dev pelo acesso privado às APIs do Google, sem Cloud NAT. URLs conferidas aqui (só
# *.pkg.dev, repositório `mirror-*`), token no formato do Google e na redação. Os arquivos do usuário dos steps são
# gravados COMO ele (su-exec), nunca pelo root dentro do /work dele. Melhor esforço: plano ruim = sem espelho.
MIRRORS=0
: >"$OUT/mirror-env"; chmod 0600 "$OUT/mirror-env"
mirror_env() { [ "$MIRRORS" = 1 ] && cat "$OUT/mirror-env" || true; }
# Modo patch (Code Automation): nunca. O setup regenera lockfile (package-lock, uv.lock) que entra no diff revisado, e
# ele levaria o host do espelho no lugar de registry.npmjs.org/pypi.org (revisão de 02/12/2026, M4).
if { [ "$MODE" = patch ] || [ "$MODE" = update ]; } && [ -n "$MIRRORS_B64" ]; then echo "[executor-ci] espelhos: ignorados no modo $MODE" >&2; MIRRORS_B64=""; fi
if [ "$MODE" = ci ] && [ -n "$MIRRORS_B64" ]; then
  case "$MIRRORS_B64" in *[!A-Za-z0-9+/=]*) echo "[executor-ci] espelhos: EXECUTOR_MIRRORS fora do base64; sem espelho" >&2 ;; *)
    ( umask 077; printf '%s' "$MIRRORS_B64" | base64 -d >"$OUT/mirrors.json" 2>/dev/null ) || :
    # \\A e \\z: no Oniguruma do jq, ^ e $ casam em cada linha (L1). Caractere de controle é recusado à parte.
    if "$JQ" -e '
      def clean: all(explode[]; . >= 32 and . != 127);
      def ar($fmt; $repo): type == "string" and clean and test("\\Ahttps://[a-z]+-[a-z]+[0-9]-" + $fmt + "\\.pkg\\.dev/[a-z][a-z0-9-]{4,28}[a-z0-9]/" + $repo + "\\z");
      (.v == 1) and ((keys - ["v", "token", "npm", "pypi", "go", "maven"]) == [])
      and (.token | type == "string" and clean and test("\\Aya29\\.[A-Za-z0-9._-]{20,2048}\\z"))
      and ((.npm // null) == null or (.npm | ar("npm"; "mirror-npm")))
      and ((.pypi // null) == null or (.pypi | ar("python"; "mirror-pypi")))
      and ((.go // null) == null or (.go | ar("go"; "mirror-go")))
      and ((.maven // null) == null or ((.maven | type == "object" and (keys == ["central", "google"]))
        and (.maven.central | ar("maven"; "mirror-maven-central")) and (.maven.google | ar("maven"; "mirror-google-maven"))))
    ' "$OUT/mirrors.json" >/dev/null 2>&1; then MIRRORS=1; else echo "[executor-ci] espelhos: plano fora do formato; sem espelho" >&2; fi ;;
  esac
fi
MIRRORS_B64=""
# Grava $2 (arquivo do root) em $1 como o usuário dos steps, 0600. Caminho sempre dentro do /work.
mirror_put() {
  case "$1" in "$WORK"/*) ;; *) return 1 ;; esac
  timeout -s KILL 10 "$SU" "$BUILD" sh -c 'umask 077; mkdir -p "$(dirname "$1")" && cat >"$1"' mp "$1" <"$2"
}
# Laboratório (EXECUTOR_LAB=1, sem rede): EXECUTOR_LAB_MIRROR_PROBE=skip pula a sonda. Fora do laboratório, nunca.
MIRROR_PROBE_SKIP=0
if [ "${EXECUTOR_LAB:-}" = 1 ] && [ -z "$CALLBACK_URL" ] && [ "${EXECUTOR_LAB_MIRROR_PROBE:-}" = skip ]; then MIRROR_PROBE_SKIP=1; fi
mirror_probe() { # $1 nome, $2 URL
  [ "$MIRROR_PROBE_SKIP" = 0 ] || return 0
  pcode="$(env -i PATH=/usr/bin:/bin "$CURL" -s -o /dev/null -w '%{http_code}' --proto '=https' --max-redirs 0 --max-time 5 \
    -H 'user-agent: AIUBY-Executor-CI/1' -H @"$OUT/m-auth" "$2" 2>/dev/null)" || pcode="${pcode:-000}"
  case "$pcode" in 2??) return 0 ;; esac
  echo "[executor-ci] espelhos: sonda do $1 falhou (HTTP $pcode); segue sem esse espelho" >&2
  return 1
}
mirror_setup() {
  mtok="$("$JQ" -r .token "$OUT/mirrors.json")"
  ( umask 077; printf '%s\n' "$mtok" >>"$OUT/known" )
  npm="$("$JQ" -r '.npm // empty' "$OUT/mirrors.json")"; pypi="$("$JQ" -r '.pypi // empty' "$OUT/mirrors.json")"
  goproxy="$("$JQ" -r '.go // empty' "$OUT/mirrors.json")"
  mcentral="$("$JQ" -r '.maven.central // empty' "$OUT/mirrors.json")"; mgoogle="$("$JQ" -r '.maven.google // empty' "$OUT/mirrors.json")"
  umask 077
  # Sonda (M3): um GET pequeno em cada espelho, com o token num arquivo de cabeçalho (nunca em argumento). Falhou
  # (token recusado ou vencido, repositório ausente, rede): segue sem AQUELE espelho; o log não leva o token.
  printf 'authorization: Bearer %s\n' "$mtok" >"$OUT/m-auth"
  [ -z "$npm" ] || mirror_probe npm "$npm/isarray" || npm=""
  [ -z "$pypi" ] || mirror_probe pypi "$pypi/simple/six/" || pypi=""
  [ -z "$goproxy" ] || mirror_probe go "$goproxy/golang.org/x/text/@v/list" || goproxy=""
  if [ -n "$mcentral" ]; then
    mirror_probe maven-central "$mcentral/junit/junit/maven-metadata.xml" && mirror_probe google-maven "$mgoogle/androidx/annotation/annotation/maven-metadata.xml" \
      || { mcentral=""; mgoogle=""; }
  fi
  rm -f "$OUT/m-auth"
  [ -n "$npm$pypi$goproxy$mcentral" ] || { echo "[executor-ci] espelhos: nenhuma sonda passou; job sem espelho" >&2; : >"$OUT/mirror-env"; return 1; }
  if [ -n "$npm" ]; then
    # Nível do usuário: o .npmrc do projeto (registro privado) prevalece. O npm 7+ troca registry.npmjs.org do lockfile
    # pelo registro configurado (replace-registry-host=npmjs). Corepack (pnpm, yarn) baixa pelo mesmo espelho.
    printf 'registry=%s/\n//%s/:_authToken=%s\n' "$npm" "${npm#https://}" "$mtok" >"$OUT/m-npmrc"
    mirror_put "$WORK/home/.npmrc" "$OUT/m-npmrc" || echo "[executor-ci] espelhos: ~/.npmrc não gravado" >&2
    printf 'COREPACK_NPM_REGISTRY=%s\nCOREPACK_NPM_TOKEN=%s\n' "$npm" "$mtok" >>"$OUT/mirror-env"
  fi
  if [ -n "$pypi" ]; then
    printf 'PIP_INDEX_URL=https://oauth2accesstoken:%s@%s/simple/\nUV_DEFAULT_INDEX=https://oauth2accesstoken:%s@%s/simple/\n' \
      "$mtok" "${pypi#https://}" "$mtok" "${pypi#https://}" >>"$OUT/mirror-env"
  fi
  if [ -n "$goproxy" ]; then
    # `|`: qualquer erro do espelho cai no proxy público (pelo NAT), depois direto. O checksum segue no sum.golang.org.
    printf 'GOPROXY=%s|https://proxy.golang.org|direct\n' "$goproxy" >>"$OUT/mirror-env"
    ghost="${goproxy#https://}"; ghost="${ghost%%/*}"
    printf 'machine %s\nlogin oauth2accesstoken\npassword %s\n' "$ghost" "$mtok" >"$OUT/m-netrc"
    mirror_put "$WORK/home/.netrc" "$OUT/m-netrc" || echo "[executor-ci] espelhos: ~/.netrc não gravado" >&2
  fi
  if [ -n "$mcentral" ]; then
    # Gradle: init script troca a URL do Maven Central e do Google Maven (mavenCentral(), google()) pelo espelho, com o
    # token. Vai no GRADLE_USER_HOME da imagem (flutter344: /work/.cache/gradle) ou no ~/.gradle. Fora do diretório do
    # cache (caches/modules-2): nunca é enviado ao bucket.
    cat >"$OUT/m-gradle" <<GRADLE
// AIUBY (executor 0.17.0): espelhos do Maven Central e do Google Maven no Artifact Registry.
def aiubyMirrors = [
  'https://repo.maven.apache.org/maven2': '$mcentral',
  'https://repo1.maven.org/maven2': '$mcentral',
  'https://dl.google.com/dl/android/maven2': '$mgoogle',
  'https://maven.google.com': '$mgoogle',
]
def aiubyFix = { repo ->
  if (!(repo instanceof MavenArtifactRepository)) return
  def target = aiubyMirrors[repo.url.toString().replaceAll('/+\$', '')]
  if (target == null) return
  repo.url = target
  repo.credentials { username = 'oauth2accesstoken'; password = '$mtok' }
}
beforeSettings { s ->
  s.pluginManagement.repositories.all(aiubyFix)
  s.dependencyResolutionManagement.repositories.all(aiubyFix)
}
allprojects {
  buildscript.repositories.all(aiubyFix)
  repositories.all(aiubyFix)
}
GRADLE
    guh="$(image_env | sed -n 's/^GRADLE_USER_HOME=//p' | head -1)"
    case "$guh" in "$WORK"/*) case "$guh" in *..*) guh="$WORK/home/.gradle" ;; esac ;; *) guh="$WORK/home/.gradle" ;; esac
    mirror_put "$guh/init.d/aiuby-mirrors.gradle" "$OUT/m-gradle" || echo "[executor-ci] espelhos: init script do Gradle não gravado" >&2
    cat >"$OUT/m-m2" <<M2
<settings>
  <servers><server><id>aiuby-mirror-central</id><username>oauth2accesstoken</username><password>$mtok</password></server></servers>
  <mirrors><mirror><id>aiuby-mirror-central</id><mirrorOf>central</mirrorOf><url>$mcentral</url></mirror></mirrors>
</settings>
M2
    mirror_put "$WORK/home/.m2/settings.xml" "$OUT/m-m2" || echo "[executor-ci] espelhos: ~/.m2/settings.xml não gravado" >&2
  fi
  rm -f "$OUT"/m-npmrc "$OUT"/m-netrc "$OUT"/m-gradle "$OUT"/m-m2 "$OUT/mirrors.json"
  umask 022
  mtok=""
  echo "[executor-ci] espelhos: $(printf '%s ' ${npm:+npm} ${pypi:+pypi} ${goproxy:+go} ${mcentral:+maven})(Artifact Registry, sem NAT)" >&2
}
if [ "$MIRRORS" = 1 ]; then mirror_setup || { MIRRORS=0; echo "[executor-ci] espelhos: preparação falhou; sem espelho" >&2; }; fi
umask 022
rm -f "$OUT/mirrors.json"

# ── Log ao vivo (0.8.0), só no modo ci com retorno ───────────────────────────────────────────────────
# A saída do step vai também (tee) para um cano lido por `dd` com teto LIVE_CAP (o resto é descartado: memória
# limitada). Um laço do root (o usuário dos steps não lê /run/executor) manda, a cada LIVE_EVERY s, o trecho novo
# SÓ ATÉ A ÚLTIMA QUEBRA DE LINHA: valor de segredo não tem quebra de linha, então nenhum fica partido entre dois
# pedaços e a redação vale inteira. Linha maior que um pedaço inteiro é pulada (o log final a traz). Texto
# redigido pela mesma `redact` do retorno, POST assinado com o segredo do job sobre `<ts>.ci-log:v1:<id>.<corpo>`,
# sequência crescente. Melhor esforço: falha de rede não para o job; recusa definitiva (401/403/404/409/413) ou
# LIVE_MAX_FAILS falhas seguidas desligam o ao vivo até o fim.
LIVE=0
if [ "$MODE" = ci ] && [ -n "$CALLBACK_URL" ]; then LIVE=1; fi
LIVE_URL="${CALLBACK_URL%/result}/log"
LIVE_CAP=262144
LIVE_CHUNK=16384
LIVE_EVERY=3
LIVE_MAX_FAILS=5
LIVE_FLUSH_MAX=8
echo 0 >"$OUT/live-seq"
echo 0 >"$OUT/live-fails"

live_post() { # $1 step, $2 arquivo do texto já redigido
  lseq=$(( $(cat "$OUT/live-seq") + 1 ))
  # A sequência anda a cada tentativa: um pedaço que chegou sem a resposta voltar não vira 409 no seguinte.
  echo "$lseq" >"$OUT/live-seq"
  "$JQ" -jcn --arg job "$JOB_ID" --argjson seq "$lseq" --argjson step "$1" --rawfile text "$2" \
    '{version: 1, kind: "ci_log", job_id: $job, seq: $seq, step: $step, text: $text}' >"$OUT/live-body" || return 1
  lts="$(date +%s)"
  { printf '%s.ci-log:v1:%s.' "$lts" "$JOB_ID"; cat "$OUT/live-body"; } >"$OUT/live-signed"
  lsig="$(hmac_sha256 "$OUT/key" "$OUT/live-signed")"
  ( umask 077; printf 'x-aiuby-timestamp: %s\nx-aiuby-signature: v1=%s\nx-aiuby-executor-token: %s\n' "$lts" "$lsig" "$TOKEN" >"$OUT/live-headers" )
  rm -f "$OUT/live-signed"
  lcode="$(env -i PATH=/usr/bin:/bin "$CURL" -sS -o /dev/null -w '%{http_code}' --proto '=https' --max-redirs 0 --max-time 8 \
    -X POST -H 'content-type: application/json' -H 'user-agent: AIUBY-Executor-CI/1' -H @"$OUT/live-headers" \
    --data-binary "@$OUT/live-body" "$LIVE_URL" 2>/dev/null)" || lcode=000
  rm -f "$OUT/live-headers" "$OUT/live-body"
  case "$lcode" in
    2??) echo 0 >"$OUT/live-fails" ;;
    401|403|404|409|413) touch "$OUT/live-off"; echo "[executor-ci] log ao vivo desligado (HTTP $lcode)" >&2 ;;
    *) lf=$(( $(cat "$OUT/live-fails") + 1 )); echo "$lf" >"$OUT/live-fails"
       if [ "$lf" -ge "$LIVE_MAX_FAILS" ]; then touch "$OUT/live-off"; echo "[executor-ci] log ao vivo desligado ($lf falhas seguidas, último HTTP $lcode)" >&2; fi ;;
  esac
}

# Manda o próximo pedaço do step $1. $2 = 1 no fim do step: o resto sem quebra final também vai (a linha acabou),
# a não ser que o teto LIVE_CAP a tenha cortado. Devolve 0 se mandou (ou tentou) algo, 1 se não havia o que mandar.
live_send() {
  [ ! -f "$OUT/live-off" ] || return 1
  loff="$(cat "$OUT/live-off-$1")"
  lsize="$(wc -c <"$OUT/live-$1")"
  [ "$lsize" -gt "$loff" ] || return 1
  ltake=$((lsize - loff))
  [ "$ltake" -le "$LIVE_CHUNK" ] || ltake="$LIVE_CHUNK"
  tail -c +"$((loff + 1))" "$OUT/live-$1" | head -c "$ltake" >"$OUT/live-win"
  if [ "$(tail -c 1 "$OUT/live-win" | wc -l)" -eq 1 ]; then lkeep="$ltake"
  elif [ "${2:-0}" = 1 ] && [ "$ltake" -lt "$LIVE_CHUNK" ] && [ "$lsize" -lt "$LIVE_CAP" ]; then lkeep="$ltake"
  else lkeep=$((ltake - $(tail -n 1 "$OUT/live-win" | wc -c)))
  fi
  if [ "$lkeep" -le 0 ]; then
    # Janela cheia sem quebra de linha: pula (o próximo envio continua depois dela).
    [ "$ltake" -ge "$LIVE_CHUNK" ] || return 1
    echo $((loff + ltake)) >"$OUT/live-off-$1"
    echo 1 >"$OUT/live-skip-$1"
    return 0
  fi
  echo $((loff + lkeep)) >"$OUT/live-off-$1"
  head -c "$lkeep" "$OUT/live-win" >"$OUT/live-cut"
  if [ -f "$OUT/live-skip-$1" ]; then
    # O começo (até a primeira quebra) é o fim da linha longa pulada: sai inteiro, com um aviso no lugar.
    lfirst="$(head -n 1 "$OUT/live-cut" | wc -c)"
    { echo '[linha longa omitida no log ao vivo; o log final do job traz o trecho]'; tail -c +"$((lfirst + 1))" "$OUT/live-cut"; } >"$OUT/live-cut2"
    mv "$OUT/live-cut2" "$OUT/live-cut"
    rm -f "$OUT/live-skip-$1"
  fi
  redact <"$OUT/live-cut" >"$OUT/live-text"
  rm -f "$OUT/live-win" "$OUT/live-cut"
  [ -s "$OUT/live-text" ] && live_post "$1" "$OUT/live-text"
  rm -f "$OUT/live-text"
  return 0
}
live_loop() { # $1 step; em segundo plano até o arquivo de parada aparecer
  set +e
  lt=0
  while [ ! -f "$OUT/live-stop-$1" ]; do
    sleep 1
    lt=$((lt + 1))
    [ "$lt" -ge "$LIVE_EVERY" ] || continue
    lt=0
    live_send "$1" 0
  done
}
# Começo do step: cano, leitor com teto e laço de envio. Sem ao vivo, o tee vira cat.
live_start() {
  LIVE_STEP=0
  [ "$LIVE" = 1 ] && [ ! -f "$OUT/live-off" ] || return 0
  rm -f "$OUT/fifo-$1"
  mkfifo -m 0600 "$OUT/fifo-$1" || return 0
  : >"$OUT/live-$1"
  echo 0 >"$OUT/live-off-$1"
  # dd com count_bytes grava cada leitura na hora (o `head -c` do busybox segura o texto no buffer até o fim).
  { dd bs=4096 count="$LIVE_CAP" iflag=count_bytes of="$OUT/live-$1" 2>/dev/null; cat >/dev/null; } <"$OUT/fifo-$1" &
  LIVE_READER=$!
  live_loop "$1" &
  LIVE_LOOP=$!
  LIVE_STEP=1
}
live_tee() { if [ "$LIVE_STEP" = 1 ]; then tee "$OUT/fifo-$1"; else cat; fi; }
# Fim do step: para o laço, espera o leitor e manda o que faltou (até LIVE_FLUSH_MAX pedaços).
live_finish() {
  [ "$LIVE_STEP" = 1 ] || return 0
  touch "$OUT/live-stop-$1"
  wait "$LIVE_LOOP" 2>/dev/null || true
  wait "$LIVE_READER" 2>/dev/null || true
  lfl=0
  while [ "$lfl" -lt "$LIVE_FLUSH_MAX" ] && live_send "$1" 1; do lfl=$((lfl + 1)); done
  rm -f "$OUT/live-$1" "$OUT/live-off-$1" "$OUT/live-skip-$1" "$OUT/live-stop-$1" "$OUT/fifo-$1"
  LIVE_STEP=0
}
LIVE_STEP=0

# ── Serviços do job (0.20.0), só no modo ci ─────────────────────────────────────────────────────────
# postgres e redis como processos do usuário 10003 (imagem: /var/lib/aiuby-svc, 0700). O kill_build dos steps não os
# alcança (outro usuário) e o código do cliente não lê o diretório de dados; os steps falam por TCP em 127.0.0.1.
SVC_USER="10003:10003"
SVC_DIR=/var/lib/aiuby-svc
SVC_N=0
svc_env() { "$JQ" -r --arg k "$2" ".services[$1].env[\$k] // empty" "$SPEC"; }
svc_kind() { "$JQ" -r ".services[$1].image" "$SPEC" | sed -e 's#^docker\.io/##' -e 's#^library/##' -e 's#:.*$##'; }
svc_run() { "$SU" "$SVC_USER" env -i HOME="$SVC_DIR" PATH=/usr/bin:/bin LANG=C.UTF-8 "$@"; }
svc_postgres() { # $1 índice do serviço
  pg="$(ls -d /usr/libexec/postgresql[0-9]* 2>/dev/null | sort | tail -n 1)"
  [ -n "$pg" ] && [ -x "$pg/initdb" ] && [ -x "$pg/pg_ctl" ] || { echo "[executor-ci] services: não há PostgreSQL nesta imagem" >&2; return 1; }
  pu="$(svc_env "$1" POSTGRES_USER)"; pu="${pu:-postgres}"
  pd="$(svc_env "$1" POSTGRES_DB)"; pd="${pd:-$pu}"
  if printf '%s\n%s\n' "$pu" "$pd" | grep -Eqvx '[A-Za-z_][A-Za-z0-9_]{0,62}'; then echo "[executor-ci] services: POSTGRES_USER/POSTGRES_DB fora do formato" >&2; return 1; fi
  ( umask 077; svc_env "$1" POSTGRES_PASSWORD >"$OUT/svc-pw" )
  auth=trust; pwopt=""
  if [ -s "$OUT/svc-pw" ]; then auth=scram-sha-256; pwopt="--pwfile=$SVC_DIR/pw"; fi
  "$SU" "$SVC_USER" sh -c 'umask 077; rm -rf "$1/pg" "$1/sock"; mkdir -p "$1/pg" "$1/sock" && cat >"$1/pw"' sp "$SVC_DIR" <"$OUT/svc-pw" || return 1
  rm -f "$OUT/svc-pw"
  # shellcheck disable=SC2086
  timeout -s KILL 90 "$SU" "$SVC_USER" env -i HOME="$SVC_DIR" PATH=/usr/bin:/bin LANG=C.UTF-8 "$pg/initdb" -D "$SVC_DIR/pg" -U "$pu" -E UTF8 --locale=C \
    --auth-local=trust --auth-host="$auth" $pwopt </dev/null >"$OUT/svc-log" 2>&1 || { tail -n 5 "$OUT/svc-log" >&2; return 1; }
  svc_run rm -f "$SVC_DIR/pw"
  # pg_hba enxuto (revisão do Lote 2): soquete (pasta 0700 do 10003) e 127.0.0.1 com o método escolhido; sem ::1 (o
  # banco não escuta nele) e sem replicação. Sem POSTGRES_PASSWORD continua `trust`, como o postgres do runner próprio
  # com POSTGRES_HOST_AUTH_METHOD=trust: só os processos deste contêiner alcançam 127.0.0.1.
  svc_run sh -c 'printf "local all all trust\nhost all all 127.0.0.1/32 %s\n" "$2" >"$1/pg/pg_hba.conf"' sp "$SVC_DIR" "$auth" || return 1
  timeout -s KILL 60 "$SU" "$SVC_USER" env -i HOME="$SVC_DIR" PATH=/usr/bin:/bin LANG=C.UTF-8 "$pg/pg_ctl" -D "$SVC_DIR/pg" -l "$SVC_DIR/pg.log" -w -t 45 \
    -o "-c listen_addresses=127.0.0.1 -p 5432 -k $SVC_DIR/sock -c fsync=off -c synchronous_commit=off -c full_page_writes=off -c shared_buffers=64MB" start \
    </dev/null >"$OUT/svc-log" 2>&1 || { tail -n 5 "$OUT/svc-log" >&2; svc_run tail -n 5 "$SVC_DIR/pg.log" >&2 2>/dev/null; return 1; }
  if [ "$pd" != postgres ]; then
    timeout -s KILL 30 "$SU" "$SVC_USER" env -i HOME="$SVC_DIR" PATH=/usr/bin:/bin "$pg/createdb" -h "$SVC_DIR/sock" -p 5432 -U "$pu" -- "$pd" </dev/null >"$OUT/svc-log" 2>&1 \
      || { tail -n 5 "$OUT/svc-log" >&2; return 1; }
  fi
  echo "[executor-ci] services: postgres $("$pg/postgres" --version 2>/dev/null | awk '{print $NF}') em 127.0.0.1:5432 (usuário $pu, banco $pd)" >&2
}
svc_redis() {
  [ -x /usr/bin/redis-server ] && [ -x /usr/bin/redis-cli ] || { echo "[executor-ci] services: não há Redis nesta imagem" >&2; return 1; }
  svc_run /usr/bin/redis-server --bind 127.0.0.1 --port 6379 --protected-mode yes --save '' --appendonly no --daemonize yes \
    --dir "$SVC_DIR" --logfile "$SVC_DIR/redis.log" --maxmemory 512mb </dev/null >/dev/null 2>&1 || return 1
  k=0
  until [ "$(svc_run /usr/bin/redis-cli -h 127.0.0.1 -p 6379 ping 2>/dev/null)" = PONG ]; do
    k=$((k + 1)); [ "$k" -lt 60 ] || { echo "[executor-ci] services: o Redis não respondeu" >&2; return 1; }; sleep 0.25
  done
  echo "[executor-ci] services: redis $(/usr/bin/redis-server --version 2>/dev/null | sed -n 's/.* v=\([0-9.]*\).*/\1/p') em 127.0.0.1:6379" >&2
}
svc_stop() {
  [ "$SVC_N" -gt 0 ] || return 0
  n=0
  while pgrep -u 10003 >/dev/null 2>&1; do
    "$SU" "$SVC_USER" kill -9 -1 2>/dev/null || true
    n=$((n + 1)); [ "$n" -lt 50 ] || return 0
    sleep 0.1
  done
}
if [ "$MODE" = ci ] && [ "$STATUS" = ok ]; then
  SVC_N="$("$JQ" '.services // [] | length' "$SPEC")"
  si=0
  while [ "$si" -lt "$SVC_N" ] && [ "$STATUS" = ok ]; do
    sname="$("$JQ" -r ".services[$si].name" "$SPEC")"
    case "$(svc_kind "$si")" in
      postgres) svc_postgres "$si" || { STATUS=failed; ERROR=services_failed; } ;;
      redis) svc_redis || { STATUS=failed; ERROR=services_failed; } ;;
      *) STATUS=failed; ERROR=services_failed ;;
    esac
    # O nome do serviço resolve para 127.0.0.1 (como no runner próprio, onde é o nome na rede); melhor esforço.
    # Nome reservado (a definição já recusa) nunca entra: não sombreia loopback nem o servidor de metadados.
    case "$sname" in localhost | metadata | broadcasthost | ip6-*) ;; *)
      [ "$STATUS" = ok ] && { printf '127.0.0.1 %s\n' "$sname" >>/etc/hosts; } 2>/dev/null || : ;;
    esac
    si=$((si + 1))
  done
  [ "$STATUS" = ok ] || echo "[executor-ci] services: não subiram; os steps não rodam" >&2
fi

# ── Steps em sequência. O primeiro que falhar (ou estourar o tempo) pula os seguintes ────────────────
N="$(jq '.steps | length' "$SPEC")"
# 0.16.0: modo GitHub: /work/actions do root e o diretório do runner; depois os `pre` das actions (ver gha.sh).
if [ "$GHA" = 1 ] && [ "$STATUS" = ok ]; then gha_setup; gha_pre_phase; fi
i=0
while [ "$i" -lt "$N" ]; do
  name="$("$JQ" -r ".steps[$i].name" "$SPEC")"
  t="$("$JQ" -r ".steps[$i].timeout" "$SPEC")"
  : >"$OUT/log-$i"
  if [ "$GHA" = 1 ] && [ -f "$OUT/gha/prefail-$i" ]; then
    cp "$OUT/gha/prelog-$i" "$OUT/log-$i" 2>/dev/null || :
    printf '%s failed %s 0\n' "$name" "$(cat "$OUT/gha/prefail-$i")" >"$OUT/meta-$i"
    i=$((i + 1)); continue
  fi
  if [ "$STATUS" != ok ]; then
    printf '%s skipped null 0\n' "$name" >"$OUT/meta-$i"
    i=$((i + 1)); continue
  fi
  if [ "$GHA" = 1 ]; then
    gha_step "$i" "$name" "$t"
  else
  run="$("$JQ" -r ".steps[$i].run" "$SPEC")"
  # Ordem (a última definição vale): variáveis do pipeline, env do step, matriz e, por fim, os segredos.
  ( umask 077; { image_env; mirror_env; "$JQ" -r '.variables // {} | to_entries[] | "\(.key)=\(.value)"' "$SPEC"; } >"$OUT/env-$i" )
  "$JQ" -r ".steps[$i].env // {} | to_entries[] | \"\(.key)=\(.value)\"" "$SPEC" >>"$OUT/env-$i"
  echo "[executor-ci] step $i ($name), timeout ${t}s" >&2
  "$JQ" -r '.matrix // {} | to_entries[] | "\(.key)=\(.value)"' "$SPEC" >>"$OUT/env-$i"
  [ "$DEBUG" = 1 ] && echo "AIUBY_DEBUG=1" >>"$OUT/env-$i"
  start="$(now_ms)"
  live_start "$i"
  set +e
  (
    set --
    while IFS= read -r kv; do set -- "$@" "$kv"; done <"$OUT/env-$i"
    # Segredos por último (prevalecem), cada um inteiro (0.16.0: valor de várias linhas não quebra mais a lista).
    eval "$SECRET_ARGS"
    # 0.11.0: o dash (Ubuntu, flutter344) chama de -p o que o busybox chama de -u.
    ulimit -u "$STEP_NPROC" 2>/dev/null || ulimit -p "$STEP_NPROC" || exit 126
    ulimit -f "$STEP_FSIZE_BLOCKS" || exit 126
    "$SU" "$BUILD" env -i HOME="$WORK/home" PATH="$CI_PATH" TMPDIR="$WORK/tmp" LANG=C.UTF-8 CI=true AIUBY_CI=true \
      XDG_CACHE_HOME="$WORK/.cache" npm_config_cache="$WORK/.cache/npm" PIP_CACHE_DIR="$WORK/.cache/pip" YARN_GLOBAL_FOLDER="$WORK/.cache/yarn/berry" \
      GOPATH="$WORK/go" GOCACHE="$WORK/.cache/go-build" GOTOOLCHAIN=local GOFLAGS=-modcacherw GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 \
      "$@" sh -c 'cd "$1" || exit 125
        if [ "$4" = 1 ]; then
          echo "[aiuby debug] step $5 · timeout $2 s · $(uname -m) · usuário $(id -u) · $(nproc 2>/dev/null || echo ?) CPU"
          echo "[aiuby debug] variáveis (só nomes): $(env | cut -d= -f1 | sort | tr "\n" " ")"
          echo "[aiuby debug] disco livre: $(df -h . 2>/dev/null | awk "NR==2 {print \$4}")"
          exec timeout -s KILL "$2" sh -xc "$3"
        fi
        exec timeout -s KILL "$2" sh -c "$3"' ci-step "$SRC" "$t" "$run" "$DEBUG" "$name" </dev/null
    echo "$?" >"$OUT/code-$i"
    # Processo deixado em segundo plano segura o cano do log: morre aqui, e o log termina.
    kill_build || true
  ) 2>&1 | live_tee "$i" | tail -c "$LOG_KEEP" >"$OUT/log-$i"
  live_finish "$i"
  rm -f "$OUT/env-$i"
  code="$(cat "$OUT/code-$i" 2>/dev/null || echo 125)"
  case "$code" in ''|*[!0-9]*) code=125 ;; esac
  set -e
  fi
  elapsed=$(( $(now_ms) - start ))
  kill_build || fail_early "processos do usuário dos steps não morreram"
  if [ "$elapsed" -ge $((t * 1000)) ]; then st=timeout; STATUS=failed; ERROR=step_timeout
  elif [ "$code" -eq 0 ]; then st=passed
  else st=failed; STATUS=failed; ERROR=step_failed
  fi
  printf '%s %s %s %s\n' "$name" "$st" "$code" "$elapsed" >"$OUT/meta-$i"
  echo "[executor-ci] step $i ($name): $st (código $code, ${elapsed} ms)" >&2
  i=$((i + 1))
done
# 0.16.0: `post` das actions, na ordem inversa, mesmo com step falho (falha do post reprova o job: post_failed).
gha_post_phase

if { [ "$MODE" = patch ] || [ "$MODE" = update ]; } && [ "$APPLIED" = true ]; then
  if [ "$MODE" = patch ] && [ "$STATUS" = ok ] && [ -s "$OUT/locks.list" ]; then
    lock_capture || { : >"$OUT/locks.jsonl"; echo "[executor-ci] lockfile: captura depois do setup falhou; segue sem" >&2; }
    kill_build || fail_early "processos do usuário dos steps não morreram"
  fi
  TREE_AFTER="$(timeout -s KILL 20 "$SU" "$BUILD" env -i HOME="$WORK/home" PATH="$CI_PATH" sh -c 'cd "$1" && /usr/bin/git -c core.hooksPath=/dev/null -c core.fsmonitor=false add -A >/dev/null 2>&1 && /usr/bin/git -c core.hooksPath=/dev/null write-tree' t "$SRC" 2>/dev/null || echo unknown)"
  [ "$TREE_AFTER" = "$TREE_BEFORE" ] || TREE_CHANGED=true
  kill_build || fail_early "processos do usuário dos steps não morreram"
fi

# ── Relatórios: lidos como o usuário dos steps (link simbólico para arquivo do root não abre) ────────
REPORT_N=0
JUNIT_WIRE=0
: >"$OUT/junit.jsonl"
COV_FILE=""
COV_TRUNC=false
read_report() { # $1 caminho relativo, $2 destino; devolve 0 se coube no teto
  timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" && [ -f "$2" ] && [ ! -L "$2" ] && head -c "$3" -- "$2"' rr "$SRC" "$1" "$((REPORT_CAP + 1))" >"$2" 2>/dev/null || return 2
  [ "$(wc -c <"$2")" -le "$REPORT_CAP" ]
}
# JUnit (0.12.0): até 64 KiB vai como texto puro (formato antigo, que a plataforma anterior entende); acima disso, o
# começo do arquivo (até 1 MiB) em gzip + base64 e o tamanho do arquivo inteiro, com `content: ""` e `truncated: true`
# (a plataforma anterior cai no caminho de hoje). Lido como o usuário dos steps; a compressão roda como root sobre a cópia.
junit_entry() { # $1 caminho relativo, $2 destino
  j_size="$(timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" && [ -f "$2" ] && [ ! -L "$2" ] && wc -c <"$2"' rs "$SRC" "$1" 2>/dev/null | tr -cd '0-9' | head -c 15)" || j_size=""
  timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" && [ -f "$2" ] && [ ! -L "$2" ] && head -c "$3" -- "$2"' rr "$SRC" "$1" "$JUNIT_CAP" >"$2" 2>/dev/null || : >"$2"
  j_got=$(($(wc -c <"$2")))
  case "$j_size" in ''|*[!0-9]*) j_size=$j_got ;; esac
  [ "$j_size" -ge "$j_got" ] || j_size=$j_got
  j_left=$((JUNIT_WIRE_CAP - JUNIT_WIRE))
  if [ "$j_size" -le "$REPORT_CAP" ] && [ "$j_got" -le "$j_left" ]; then
    "$JQ" -nc --arg path "$1" --rawfile content "$2" '{path: $path, content: $content, truncated: false}' >>"$OUT/junit.jsonl"
    JUNIT_WIRE=$((JUNIT_WIRE + j_got))
    rm -f "$2"
    return 0
  fi
  # Comprimido maior que a sobra: o começo encolhe pela metade (a plataforma conta só os casos completos).
  j_keep=$j_got
  while [ "$j_keep" -gt 0 ]; do
    head -c "$j_keep" "$2" | gzip -c | base64 -w 0 >"$2.gz"
    j_gz=$(($(wc -c <"$2.gz")))
    [ "$j_gz" -le "$j_left" ] && break
    if [ "$j_keep" -le 4096 ]; then j_keep=0; else j_keep=$((j_keep / 2)); fi
  done
  if [ "$j_keep" -gt 0 ]; then
    "$JQ" -nc --arg path "$1" --rawfile gz "$2.gz" --argjson size "$j_size" '{path: $path, content: "", truncated: true, content_gz: $gz, size: $size}' >>"$OUT/junit.jsonl"
    JUNIT_WIRE=$((JUNIT_WIRE + j_gz))
  else
    "$JQ" -nc --arg path "$1" --argjson size "$j_size" '{path: $path, content: "", truncated: true, size: $size}' >>"$OUT/junit.jsonl"
  fi
  rm -f "$2" "$2.gz"
}
if [ -z "$ERROR" ] || [ "$ERROR" = step_failed ] || [ "$ERROR" = step_timeout ]; then
  for pat in $("$JQ" -r '(.reports.junit // [])[]' "$SPEC"); do
    # Expansão do padrão como o usuário dos steps; só caminhos com caracteres seguros.
    for f in $(timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" 2>/dev/null && for x in $2; do [ -f "$x" ] && [ ! -L "$x" ] && echo "$x"; done' ls "$SRC" "$pat" 2>/dev/null | grep -Ex '[A-Za-z0-9._/@+-]{1,200}' | head -8); do
      [ "$REPORT_N" -lt 8 ] || break
      junit_entry "$f" "$OUT/junit-$REPORT_N"
      REPORT_N=$((REPORT_N + 1))
    done
  done
  COV_PATH="$("$JQ" -r '.reports.coverage.path // empty' "$SPEC")"
  if [ -n "$COV_PATH" ]; then
    COV_FILE="$OUT/coverage"
    if ! read_report "$COV_PATH" "$COV_FILE"; then
      if [ -s "$COV_FILE" ]; then COV_TRUNC=true; : >"$COV_FILE"; else COV_FILE=""; fi
    fi
  fi
fi
# ── Artefatos de build (0.4.0): arquivos declarados em `artifacts`, lidos como o usuário dos steps ──
# Até 5 arquivos, 256 KiB cada e 512 KiB no total; vão em base64 no retorno. Só quando todos os steps passaram.
ART_N=0
ART_TOTAL=0
ART_CAP=262144
ART_TOTAL_CAP=524288
: >"$OUT/artifacts.jsonl"
if [ "$MODE" = ci ] && [ "$STATUS" = ok ]; then
  for pat in $("$JQ" -r '(.artifacts // [])[]' "$SPEC"); do
    for f in $(timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" 2>/dev/null && for x in $2; do [ -f "$x" ] && [ ! -L "$x" ] && echo "$x"; done' ls "$SRC" "$pat" 2>/dev/null | grep -Ex '[A-Za-z0-9._/@+-]{1,200}' | head -5); do
      [ "$ART_N" -lt 5 ] || break
      dest="$OUT/art-$ART_N"
      timeout -s KILL 10 "$SU" "$BUILD" sh -c 'cd "$1" && [ -f "$2" ] && [ ! -L "$2" ] && head -c "$3" -- "$2"' ra "$SRC" "$f" "$((ART_CAP + 1))" >"$dest" 2>/dev/null || : >"$dest"
      size="$(wc -c <"$dest")"
      if [ "$size" -ge 1 ] && [ "$size" -le "$ART_CAP" ] && [ $((ART_TOTAL + size)) -le "$ART_TOTAL_CAP" ]; then
        ART_TOTAL=$((ART_TOTAL + size))
        base64 -w 0 "$dest" >"$dest.b64"
        "$JQ" -nc --arg path "$f" --rawfile content "$dest.b64" '{path: $path, content_b64: $content, truncated: false}' >>"$OUT/artifacts.jsonl"
      else
        "$JQ" -nc --arg path "$f" '{path: $path, content_b64: "", truncated: true}' >>"$OUT/artifacts.jsonl"
      fi
      rm -f "$dest" "$dest.b64"
      ART_N=$((ART_N + 1))
    done
  done
fi
# ── Anotação de build (0.6.0): `.aiuby/summary.md` escrito pelos steps, lido como o usuário dos steps ──
# Até 8 KiB (o resto é cortado e marcado). Vai como texto; a plataforma redige e nunca renderiza como HTML.
ANN_CAP=8192
echo null >"$OUT/annotation.json"
if [ "$MODE" = ci ]; then
  timeout -s KILL 10 "$SU" "$BUILD" sh -c 'f="$1/.aiuby/summary.md"; [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "$1/.aiuby" ] && head -c "$2" -- "$f"' ann "$SRC" "$((ANN_CAP + 1))" >"$OUT/annotation.raw" 2>/dev/null || : >"$OUT/annotation.raw"
  # 0.16.0: o GITHUB_STEP_SUMMARY dos steps (modo GitHub) entra depois, no mesmo teto.
  if [ "$GHA" = 1 ] && [ -s "$OUT/gha/summary.md" ]; then head -c "$((ANN_CAP + 1))" "$OUT/gha/summary.md" >>"$OUT/annotation.raw"; fi
  if [ -s "$OUT/annotation.raw" ]; then
    ann_trunc=false
    [ "$(wc -c <"$OUT/annotation.raw")" -gt "$ANN_CAP" ] && ann_trunc=true
    head -c "$ANN_CAP" "$OUT/annotation.raw" >"$OUT/annotation.md"
    "$JQ" -nc --rawfile content "$OUT/annotation.md" --argjson truncated "$ann_trunc" '{content: $content, truncated: $truncated}' >"$OUT/annotation.json" || echo null >"$OUT/annotation.json"
  fi
  rm -f "$OUT/annotation.raw" "$OUT/annotation.md"
fi
# Cache (0.9.0): só com todos os steps passando e quando a plataforma deu a política de envio (disparo confiável).
if [ "$CACHE" = 1 ] && [ "$STATUS" = ok ] && [ "$("$JQ" '.put != null' "$OUT/cache.json")" = true ]; then
  kill_build || fail_early "processos do usuário dos steps não morreram"
  ci=0; cn="$("$JQ" '.presets | length' "$OUT/cache.json")"
  while [ "$ci" -lt "$cn" ]; do cache_save "$ci"; ci=$((ci + 1)); done
fi
rm -f "$OUT/cache.json"
svc_stop
# Nada do usuário dos steps fica vivo daqui em diante (o retorno é preparado e assinado depois disto).
kill_build || fail_early "processos do usuário dos steps não morreram; retorno não assinado"
pgrep -u 10002 >/dev/null 2>&1 && fail_early "processos do usuário dos steps ainda vivos; retorno não assinado"

FINISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Steps com o log cortado no teto (fim do log) e redigido.
build_steps_cap() { CAP="$1"; : >"$OUT/steps.jsonl"; j=0
  while [ "$j" -lt "$N" ]; do
    read -r s_name s_status s_code s_dur <"$OUT/meta-$j"
    size="$(wc -c <"$OUT/log-$j")"
    tail -c "$CAP" "$OUT/log-$j" | redact >"$OUT/logc-$j"
    if [ "$size" -gt "$CAP" ]; then lt=true; else lt=false; fi
    "$JQ" -nc --argjson index "$j" --arg name "$s_name" --arg status "$s_status" --arg code "$s_code" --argjson dur "$s_dur" --rawfile log "$OUT/logc-$j" --argjson lt "$lt" \
      '{index: $index, name: $name, status: $status, exit_code: (if $code == "null" then null else ($code | tonumber | if . > 255 then 255 elif . < -1 then -1 else . end) end), duration_ms: $dur, log: $log, log_truncated: $lt}' >>"$OUT/steps.jsonl"
    j=$((j + 1))
  done
}

payload() { # $1 teto do log, $2 inclui JUnit (1/0), $3 inclui cobertura (1/0), $4 inclui artefatos (1/0)
  build_steps_cap "$1"
  if [ "${4:-1}" = 1 ]; then cp "$OUT/artifacts.jsonl" "$OUT/artifacts.use"; else : >"$OUT/artifacts.use"; fi
  if [ "$2" = 1 ]; then cp "$OUT/junit.jsonl" "$OUT/junit.use"; else : >"$OUT/junit.use"; fi
  if [ "$3" = 1 ] && [ -n "$COV_FILE" ]; then
    "$JQ" -nc --arg format "$("$JQ" -r '.reports.coverage.format' "$SPEC")" --arg path "$COV_PATH" --rawfile content "$COV_FILE" --argjson truncated "$COV_TRUNC" \
      '{format: $format, path: $path, content: $content, truncated: $truncated}' >"$OUT/cov.use"
  else echo null >"$OUT/cov.use"; fi
  truncated=false
  [ "$1" -ge "$CI_LOG_CAP" ] && [ "$2" = 1 ] && [ "$3" = 1 ] && [ "${4:-1}" = 1 ] || truncated=true
  "$JQ" -jcn --arg job "$JOB_ID" --arg status "$STATUS" --arg error "$ERROR" --arg commit "$COMMIT" --arg started "$STARTED_AT" --arg finished "$FINISHED_AT" \
    --slurpfile steps "$OUT/steps.jsonl" --slurpfile junit "$OUT/junit.use" --slurpfile cov "$OUT/cov.use" --slurpfile artifacts "$OUT/artifacts.use" --slurpfile ann "$OUT/annotation.json" --slurpfile cache "$OUT/cache-result.jsonl" --argjson truncated "$truncated" \
    '{version: 1, kind: "ci", job_id: $job, status: $status, error: (if $error == "" then null else $error end),
      commit: (if $commit == "" then null else $commit end), started_at: $started, finished_at: $finished,
      steps: $steps, reports: {junit: $junit, coverage: $cov[0]}, artifacts: $artifacts, annotation: ($ann[0] // null), cache: $cache, truncated: $truncated}'
}

payload_patch() { # $1 teto do log
  build_steps_cap "$1"
  truncated=false
  [ "$1" -ge "$LOG_CAP" ] || truncated=true
  "$JQ" -jcn --arg job "$JOB_ID" --arg status "$STATUS" --arg error "$ERROR" --arg commit "$COMMIT" --arg started "$STARTED_AT" --arg finished "$FINISHED_AT" \
    --slurpfile steps "$OUT/steps.jsonl" --rawfile diff "$OUT/diff" --rawfile applylog "$OUT/apply.tail" --argjson applied "$APPLIED" --argjson dtrunc "$DIFF_TRUNC" \
    --argjson changed "$TREE_CHANGED" --argjson outside "$UPDATE_OUTSIDE" --argjson truncated "$truncated" --slurpfile locks "$OUT/locks.jsonl" \
    --arg kind "$( [ "$MODE" = update ] && echo dependency_update || echo code_patch )" \
    '{version: 1, kind: $kind, job_id: $job, status: $status, error: (if $error == "" then null else $error end),
      commit: (if $commit == "" then null else $commit end), started_at: $started, finished_at: $finished, applied: $applied,
      apply_log: $applylog, diff: {content: $diff, truncated: $dtrunc}, steps: $steps, tree_changed: $changed, lockfiles: $locks, truncated: $truncated}
      + (if $kind == "dependency_update" then {update_outside_plan: $outside} else {} end)'
}

CAP="$LOG_CAP"
if [ "$MODE" = patch ] || [ "$MODE" = update ]; then
  payload_patch "$CAP" >"$OUT/body.json"
  while [ "$(wc -c <"$OUT/body.json")" -gt "$MAX_BODY_BYTES" ] && [ "$CAP" -gt 1024 ]; do
    CAP=$((CAP / 2)); payload_patch "$CAP" >"$OUT/body.json"
  done
else
# Corpo grande demais: sai a cobertura, os logs encolhem até 8 KiB, depois sai o JUnit, os artefatos e os logs
# encolhem até 1 KiB (0.12.0: o JUnit, que decide a política de testes, sai depois dos logs longos).
CAP="$CI_LOG_CAP"; JU=1; CO=1; AR=1
payload "$CAP" "$JU" "$CO" "$AR" >"$OUT/body.json"
while [ "$(wc -c <"$OUT/body.json")" -gt "$MAX_BODY_BYTES" ]; do
  if [ "$CO" = 1 ]; then CO=0
  elif [ "$CAP" -gt 8192 ]; then CAP=$((CAP / 2))
  elif [ "$JU" = 1 ]; then JU=0
  elif [ "$AR" = 1 ]; then AR=0
  elif [ "$CAP" -gt 1024 ]; then CAP=$((CAP / 2))
  else break
  fi
  payload "$CAP" "$JU" "$CO" "$AR" >"$OUT/body.json"
done
fi

TS="$(date +%s)"
{ printf '%s.' "$TS"; cat "$OUT/body.json"; } >"$OUT/signed"
SIG="$(hmac_sha256 "$OUT/key" "$OUT/signed")"

if [ -z "$CALLBACK_URL" ]; then
  # Modo de prova: o JSON assinado vai para o log da execução.
  "$JQ" -c --arg ts "$TS" --arg sig "v1=$SIG" '{timestamp: $ts, signature: $sig, body: .}' "$OUT/body.json"
  exit 0
fi

# Token e assinatura vão por arquivo de cabeçalhos (0600, do root), não pela linha de comando.
printf 'x-aiuby-timestamp: %s\nx-aiuby-signature: v1=%s\nx-aiuby-executor-token: %s\n' "$TS" "$SIG" "$TOKEN" >"$OUT/headers"
chmod 0600 "$OUT/headers"
set +e
HTTP="$(env -i PATH=/usr/bin:/bin "$CURL" -sS -o "$OUT/resp.txt" -w '%{http_code}' --proto '=https' --max-time 30 --retry 3 --retry-all-errors --retry-delay 5 \
  -X POST -H 'content-type: application/json' -H 'user-agent: AIUBY-Executor-CI/1' \
  -H "x-aiuby-delivery: $JOB_ID" -H "x-aiuby-event: executor.$MODE.result" \
  -H @"$OUT/headers" \
  --data-binary "@$OUT/body.json" "$CALLBACK_URL")"
set -e
echo "[executor-ci] retorno: HTTP $HTTP" >&2
case "$HTTP" in 2??) exit 0 ;; *) exit 1 ;; esac
