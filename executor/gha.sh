# shellcheck shell=sh
# Modo GitHub do executor de CI (0.16.0): actions JavaScript de terceiros (runs.using node20/node24) e composite,
# importadas de um workflow do GitHub Actions (docs/developers/ci-pipelines.md, "Actions do GitHub"). Lido pelo
# entrypoint.sh com `.`; usa as variáveis e funções dele (OUT, SPEC, SRC, SU, BUILD, JQ, CURL, kill_build...).
#
# O modo liga quando a especificação tem um step `action`, um `id` ou `github: true`. Sem isso, nada daqui roda e os
# steps seguem exatamente como na 0.15.1.
#
# Download: só https://codeload.github.com/<dono>/<repo>/tar.gz/<sha>, montado de dono/repo e sha já validados
# pelo jq do entrypoint; teto GHA_TAR_CAP. Integridade: `contentSha256`, o hash do CONTEÚDO extraído (definição em
# actions-extract.mjs; o GitHub não garante bytes estáveis do tar.gz), conferido antes de a action ficar disponível
# (diferente = o step falha). Extração: actions-extract.mjs como root, com o Node das actions, em /work/actions/<dono>/<repo>/<sha> (diretório
# do root, só leitura para o usuário dos steps). O root nunca escreve em /work/actions sem conferir antes que ele
# é diretório do root e não link, e só quando nenhum processo do usuário dos steps está vivo.
# Execução: tudo como 10002, com o ambiente que o runner do GitHub dá (GITHUB_*, RUNNER_*, INPUT_*, arquivos de
# comando), SEM GITHUB_TOKEN e SEM ACTIONS_RUNTIME_TOKEN/ACTIONS_CACHE_URL. Node das actions (24) fora do PATH.
# Depois de cada unidade (run, action ou passo de composite): GITHUB_ENV, GITHUB_PATH, GITHUB_OUTPUT (com `id`),
# GITHUB_STATE e GITHUB_STEP_SUMMARY valem para as seguintes. `pre` no começo do job, `post` no fim (ordem inversa,
# mesmo com falha), com o GITHUB_STATE do pre/main.

GHA_LIB=/opt/executor
ANODE=/opt/executor/actions-node/bin/node
GHA_ACTIONS=/work/actions
GHA_RUNNER=/work/runner
GHA_TAR_CAP=52428800
GHA_DL_TIMEOUT=60
GHA_HOOK_TIMEOUT=120
GHA_FC_CAP=1048576
GHA_ENV_CAP=262144
GHA_SUMMARY_CAP=65536
GHA_PATH_MAX=30
# Mesma alternância do jq do entrypoint e de lib/pipelines/definition.ts (RESERVED_ENV_ALTERNATION; teste de unidade).
GHA_RESERVED='PATH|HOME|TMPDIR|USER|SHELL|PWD|HOSTNAME|IFS|ENV|BASH_ENV|LANG|CI|AIUBY_CI|XDG_CACHE_HOME|PIP_CACHE_DIR|GOPATH|GOCACHE|GOTOOLCHAIN|GOFLAGS|NODE_OPTIONS|PYTHONPATH|PYTHONSTARTUP|MATRIX_.*|LD_.*|EXECUTOR_.*|GIT_.*'
GHA=0
GHA_DIR="$OUT/gha"

# Unidades de um step (uma por linha): run, node, ou fetch (o composite precisa do diretório dele para os scripts).
# O env e o secretEnv do composite descem para os passos dele; o `with` de cada action vira INPUT_*.
# Segredos (revisão de segurança, M1): só o `run` do próprio pipeline (pipeline: true) recebe todos os segredos do stage;
# código de terceiros (action node e passos de composite) recebe só os citados em secretInputs/secretEnv.
GHA_FLATTEN='
def flat($ap; $env; $senv):
  if has("action") then
    .action as $a
    | ("/work/actions/" + $a.repo + "/" + $a.sha + (if ($a.path // "") == "" then "" else "/" + $a.path end)) as $p
    | ($env + (.env // {})) as $e
    | ($senv + (.secretEnv // {})) as $se
    | if $a.using == "composite" then
        {kind: "fetch", repo: $a.repo, sha: $a.sha, csha: $a.contentSha256, apath: $p},
        ($a.steps[] | flat($p; $e; $se))
      else
        {kind: "node", repo: $a.repo, sha: $a.sha, csha: $a.contentSha256, apath: $p, using: $a.using, main: $a.main,
         pre: ($a.pre // null), post: ($a.post // null), with: (.with // {}), secretInputs: (.secretInputs // {}),
         secretEnv: $se, pipeline: false, env: $e}
      end
  else {kind: "run", run: .run, shell: (.shell // null), wd: (.workingDirectory // ""), env: ($env + (.env // {})), apath: $ap,
        secretEnv: $senv, pipeline: ($ap == "")}
  end;
.steps[$i] | del(.env) | flat(""; {}; {})'

gha_init() {
  GHA="$("$JQ" -r 'if (.github == true) or any(.steps[]; has("action") or has("id")) then 1 else 0 end' "$SPEC")"
  [ "$GHA" = 1 ] || return 0
  [ "$MODE" = ci ] || fail_early "actions do GitHub só no modo ci"
  [ -x "$ANODE" ] || fail_early "imagem sem o Node das actions ($ANODE)"
  mkdir -p "$GHA_DIR/env" "$GHA_DIR/out"
  chmod 0700 "$GHA_DIR"
  : >"$GHA_DIR/path"; : >"$GHA_DIR/masks"; : >"$GHA_DIR/summary.md"; : >"$GHA_DIR/posts"
  GHA_DELIM="AIUBY_EOF_$(head -c 16 /dev/urandom | xxd -p | tr -d '\n')"
  GHA_REPO="${REPO_URL#https://github.com/}"; GHA_REPO="${GHA_REPO%.git}"
  case "$REF" in
    refs/tags/*) GHA_REF="$REF"; GHA_REF_NAME="${REF#refs/tags/}"; GHA_REF_TYPE=tag ;;
    refs/heads/*) GHA_REF="$REF"; GHA_REF_NAME="${REF#refs/heads/}"; GHA_REF_TYPE=branch ;;
    *) GHA_REF="refs/heads/$REF"; GHA_REF_NAME="$REF"; GHA_REF_TYPE=branch ;;
  esac
  # GITHUB_RUN_ID é número no GitHub (há action que faz parseInt): 48 bits do id do job.
  GHA_RUN_ID=$((0x$(printf '%s' "$JOB_ID" | tr -d '-' | cut -c1-12)))
  GHA_ATTEMPT="${DISPATCH_KEY##*-}"; case "$GHA_ATTEMPT" in ''|*[!0-9]*) GHA_ATTEMPT=1 ;; esac
}

# Começo dos steps: /work/actions do root (nada do 10002 vivo aqui) e o diretório do runner do 10002.
gha_setup() {
  [ "$GHA" = 1 ] || return 0
  kill_build || fail_early "processos do usuário dos steps não morreram antes das actions"
  rm -rf "$GHA_ACTIONS"
  mkdir -m 0755 "$GHA_ACTIONS"
  as_build sh -c 'umask 022 && mkdir -p "$1/temp" "$1/tool-cache" "$1/fc" && printf "{}\n" >"$1/event.json"' sh "$GHA_RUNNER"
  # Cada linha (3+ caracteres) dos segredos do stage entra na máscara do log desde o primeiro step.
  for sf in "$OUT/secrets"/*; do [ -f "$sf" ] && { tr '\r' '\n' <"$sf"; echo; }; done | awk 'length($0) >= 3' >>"$GHA_DIR/masks"
}

gha_actions_root_ok() {
  [ -d "$GHA_ACTIONS" ] && [ ! -L "$GHA_ACTIONS" ] && [ "$(stat -c %u "$GHA_ACTIONS")" = 0 ] && [ -z "$(find "$GHA_ACTIONS" -maxdepth 0 \( -perm -g+w -o -perm -o+w \))" ]
}

# Baixa (ou reaproveita), confere e extrai a action da unidade $1. Saída vai para o log do step.
gha_fetch() {
  gha_fetch_do "$1" && return 0
  [ -z "${f_key:-}" ] || touch "$GHA_DIR/fail-$f_key"
  return 1
}
gha_fetch_do() {
  f_key=
  f_repo="$("$JQ" -r .repo "$1")"; f_sha="$("$JQ" -r .sha "$1")"; f_csha="$("$JQ" -r .csha "$1")"
  # Segunda conferência (o jq do entrypoint já recusou o spec fora disto): a URL só sai destes três campos.
  printf '%s' "$f_repo" | grep -Eqx '[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}' || { echo "[executor-ci] action: repositório inválido"; return 1; }
  case "$f_repo" in *..*|*/.|*/.git*) echo "[executor-ci] action: repositório inválido"; return 1 ;; esac
  printf '%s' "$f_sha" | grep -Eqx '[0-9a-f]{40}' || { echo "[executor-ci] action: sha inválido"; return 1; }
  printf '%s' "$f_csha" | grep -Eqx '[0-9a-f]{64}' || { echo "[executor-ci] action: contentSha256 inválido"; return 1; }
  f_owner="${f_repo%%/*}"; f_name="${f_repo#*/}"
  f_key="$f_owner@$f_name@$f_sha"
  if [ -f "$GHA_DIR/ok-$f_key" ] && [ -d "$GHA_ACTIONS/$f_owner/$f_name/$f_sha" ]; then return 0; fi
  # Já falhou no gha_prefetch (o motivo está no log logo acima): não tenta de novo.
  if [ -f "$GHA_DIR/fail-$f_key" ]; then echo "[executor-ci] action $f_repo@$f_sha: indisponível (ver acima)"; return 1; fi
  gha_actions_root_ok || { echo "[executor-ci] action $f_repo: $GHA_ACTIONS foi trocado por um step; recusado"; return 1; }
  rm -f "$GHA_DIR/act.tgz"
  if [ "${LAB:-0}" = 1 ] && [ -n "${LAB_ACTIONS:-}" ]; then
    echo "[executor-ci] action $f_repo@$f_sha: tarball do laboratório (EXECUTOR_LAB_ACTIONS)"
    # Laboratório (EXECUTOR_LAB=1, sem retorno; ver o entrypoint): o mesmo caminho, lendo o tarball de um diretório local.
    head -c $((GHA_TAR_CAP + 1)) "$LAB_ACTIONS/${f_owner}__${f_name}__$f_sha.tar.gz" >"$GHA_DIR/act.tgz" 2>/dev/null || :
  else
    echo "[executor-ci] action $f_repo@$f_sha: baixando de codeload.github.com"
    # O curl não tem teto de tamanho sem Content-Length (o codeload responde em pedaços): o `head` corta.
    env -i PATH=/usr/bin:/bin "$CURL" -sS -f --proto '=https' --max-redirs 0 --connect-timeout 15 --max-time "$GHA_DL_TIMEOUT" \
      --retry 2 --retry-delay 2 -H 'user-agent: AIUBY-Executor-CI/1' "https://codeload.github.com/$f_owner/$f_name/tar.gz/$f_sha" 2>"$GHA_DIR/curl.err" \
      | head -c $((GHA_TAR_CAP + 1)) >"$GHA_DIR/act.tgz"
    [ ! -s "$GHA_DIR/curl.err" ] || echo "[executor-ci] curl: $(head -c 300 "$GHA_DIR/curl.err" | tr '\n' ' ')"
    rm -f "$GHA_DIR/curl.err"
  fi
  f_size="$(wc -c <"$GHA_DIR/act.tgz" | tr -d ' ')"
  if [ "$f_size" -eq 0 ]; then echo "[executor-ci] action $f_repo@$f_sha: download falhou (sha inexistente, rede ou codeload fora do ar)"; return 1; fi
  if [ "$f_size" -gt "$GHA_TAR_CAP" ]; then echo "[executor-ci] action $f_repo@$f_sha: tarball maior que $((GHA_TAR_CAP / 1048576)) MB; recusado"; rm -f "$GHA_DIR/act.tgz"; return 1; fi
  if ! env -i PATH=/usr/bin:/bin "$ANODE" "$GHA_LIB/actions-extract.mjs" "$GHA_DIR/act.tgz" "$GHA_ACTIONS" "$f_owner" "$f_name" "$f_sha" "$f_csha" >"$GHA_DIR/extract.out" 2>&1; then
    echo "[executor-ci] action $f_repo@$f_sha: recusada na extração: $(head -c 500 "$GHA_DIR/extract.out")"
    rm -f "$GHA_DIR/act.tgz" "$GHA_DIR/extract.out"; return 1
  fi
  echo "[executor-ci] action $f_repo@$f_sha: extraída $(head -c 200 "$GHA_DIR/extract.out")"
  rm -f "$GHA_DIR/act.tgz" "$GHA_DIR/extract.out"
  touch "$GHA_DIR/ok-$f_key"
}

# Baixa as actions do step $1 ANTES do subshell com os ulimit do step (revisão, L3): o download e a extração rodam como
# root e não devem herdar os tetos do usuário dos steps. Falha fica marcada; a unidade correspondente falha com o motivo.
gha_prefetch() {
  pf_n=1
  while IFS= read -r pf_line; do
    case "$pf_line" in *'"kind":"fetch"'*|*'"kind":"node"'*)
      printf '%s\n' "$pf_line" >"$GHA_DIR/pf.json"
      gha_fetch "$GHA_DIR/pf.json" || : ;;
    esac
    pf_n=$((pf_n + 1))
  done <"$GHA_DIR/units-$1.jsonl"
  rm -f "$GHA_DIR/pf.json"
}

# INPUT_<NOME> (maiúsculas, hífen mantido, como o runner do GitHub) do `with` da unidade $1, um arquivo por input
# (valor de várias linhas passa inteiro). `secretInputs` ({input: NOME_DO_SEGREDO}) vem depois e prevalece: o valor é o
# do segredo do stage (buscado pelo executor, já na redação do retorno) e entra também na máscara do log. Segredo que o
# job não recebeu: falha da unidade.
gha_inputs() {
  rm -rf "$GHA_DIR/in"; mkdir -m 0700 "$GHA_DIR/in"
  "$JQ" -r '(.with // {}) | keys[]' "$1" >"$GHA_DIR/in-keys"
  while IFS= read -r k; do
    "$JQ" -j --arg k "$k" '.with[$k]' "$1" >"$GHA_DIR/in/INPUT_$(printf '%s' "$k" | tr 'a-z ' 'A-Z_')"
  done <"$GHA_DIR/in-keys"
  "$JQ" -r '(.secretInputs // {}) | to_entries[] | "\(.key) \(.value)"' "$1" >"$GHA_DIR/in-keys"
  while read -r k sname; do
    if [ ! -f "$OUT/secrets/$sname" ]; then
      echo "[executor-ci] input $k: o segredo $sname não chegou a este job (crie o segredo no stage ou confira o nome)"
      rm -f "$GHA_DIR/in-keys"; return 1
    fi
    cp "$OUT/secrets/$sname" "$GHA_DIR/in/INPUT_$(printf '%s' "$k" | tr 'a-z ' 'A-Z_')"
  done <"$GHA_DIR/in-keys"
  rm -f "$GHA_DIR/in-keys"
}

# Lê um arquivo de comando do runner como o usuário dos steps (link simbólico não abre), com teto.
gha_fc_read() { # $1 nome, $2 destino; 0 se coube
  timeout -s KILL 10 "$SU" "$BUILD" sh -c 'f="$1/fc/$2"; [ -f "$f" ] && [ ! -L "$f" ] && head -c "$3" -- "$f"' r "$GHA_RUNNER" "$1" "$((GHA_FC_CAP + 1))" >"$2" 2>/dev/null || : >"$2"
  [ "$(wc -c <"$2")" -le "$GHA_FC_CAP" ] || { echo "##[warning][executor-ci] $1: arquivo acima de $((GHA_FC_CAP / 1048576)) MiB ignorado"; : >"$2"; }
}

# Aplica GITHUB_ENV/PATH/OUTPUT/STATE/STEP_SUMMARY da unidade que acabou. $1 diretório do estado ("" fora de action).
gha_fc_apply() {
  gha_fc_read env "$GHA_DIR/fc-env"
  [ ! -s "$GHA_DIR/fc-env" ] || awk -v mode=env -v dir="$GHA_DIR/env" -v alt="$GHA_RESERVED" -f "$GHA_LIB/gha-file.awk" "$GHA_DIR/fc-env"
  gha_fc_read output "$GHA_DIR/fc-out"
  if [ -s "$GHA_DIR/fc-out" ] && [ -n "$GHA_OUT_PREFIX" ]; then
    awk -v mode=out -v dir="$GHA_DIR/out" -v prefix="$GHA_OUT_PREFIX" -f "$GHA_LIB/gha-file.awk" "$GHA_DIR/fc-out"
  fi
  gha_fc_read state "$GHA_DIR/fc-state"
  [ ! -s "$GHA_DIR/fc-state" ] || [ -z "$1" ] || awk -v mode=state -v dir="$1" -f "$GHA_LIB/gha-file.awk" "$GHA_DIR/fc-state"
  gha_fc_read path "$GHA_DIR/fc-path"
  while IFS= read -r p; do
    p="${p%"$(printf '\r')"}"
    [ -n "$p" ] || continue
    if ! printf '%s' "$p" | grep -Eqx '/[A-Za-z0-9._/+@-]{0,199}' || case "$p" in */../*|*/..|*//*) true ;; *) false ;; esac; then
      echo "##[warning][executor-ci] GITHUB_PATH: caminho recusado ($p)"; continue
    fi
    grep -qxF -- "$p" "$GHA_DIR/path" && continue
    [ "$(wc -l <"$GHA_DIR/path")" -lt "$GHA_PATH_MAX" ] || { echo "##[warning][executor-ci] GITHUB_PATH: mais de $GHA_PATH_MAX entradas; $p ignorado"; continue; }
    { printf '%s\n' "$p"; cat "$GHA_DIR/path"; } >"$GHA_DIR/path.new" && mv "$GHA_DIR/path.new" "$GHA_DIR/path"
  done <"$GHA_DIR/fc-path"
  gha_fc_read summary "$GHA_DIR/fc-sum"
  if [ -s "$GHA_DIR/fc-sum" ]; then
    s_left=$((GHA_SUMMARY_CAP - $(wc -c <"$GHA_DIR/summary.md")))
    [ "$s_left" -le 0 ] || head -c "$s_left" "$GHA_DIR/fc-sum" >>"$GHA_DIR/summary.md"
  fi
  rm -f "$GHA_DIR/fc-env" "$GHA_DIR/fc-out" "$GHA_DIR/fc-state" "$GHA_DIR/fc-path" "$GHA_DIR/fc-sum"
  e_total="$(cat "$GHA_DIR/env"/* 2>/dev/null | wc -c | tr -d ' ')"
  if [ "$e_total" -gt "$GHA_ENV_CAP" ]; then echo "##[error][executor-ci] GITHUB_ENV passou de $((GHA_ENV_CAP / 1024)) KiB no job"; return 1; fi
  o_total="$(cat "$GHA_DIR/out"/* 2>/dev/null | wc -c | tr -d ' ')"
  if [ "$o_total" -gt "$GHA_ENV_CAP" ]; then echo "##[error][executor-ci] saídas dos steps passaram de $((GHA_ENV_CAP / 1024)) KiB no job"; return 1; fi
  return 0
}

# secretEnv da unidade $1 ({VARIAVEL: NOME_DO_SEGREDO}) em arquivos VARIAVEL (valor exato do segredo) no diretório $2.
gha_secret_env() {
  rm -rf "$2"; mkdir -m 0700 "$2"
  "$JQ" -r '(.secretEnv // {}) | to_entries[] | "\(.key) \(.value)"' "$1" >"$2.keys"
  while read -r se_var se_name; do
    if [ ! -f "$OUT/secrets/$se_name" ]; then
      echo "[executor-ci] secretEnv $se_var: o segredo $se_name não chegou a este job (crie o segredo no stage ou confira o nome)"
      rm -f "$2.keys"; return 1
    fi
    cp "$OUT/secrets/$se_name" "$2/$se_var"
  done <"$2.keys"
  rm -f "$2.keys"
}

# Roda uma unidade como 10002. Entrada em variáveis: X_I (step), X_WD, X_T (segundos), X_AP (GITHUB_ACTION_PATH ou ""),
# X_ST (diretório do estado ou ""), X_UF (arquivo da unidade), X_ACT (owner/repo@sha ou ""), X_KIND e X_ARG (comando).
# Ordem do ambiente (o último vale): imagem e variáveis do pipeline, GITHUB_ENV, env do step, matriz, saídas dos steps
# (STEPS_*), env do passo do composite, segredos (todos no `run` do pipeline; só os do secretEnv no código de terceiros)
# e, por fim, o que o executor controla (INPUT_*, STATE_*, GITHUB_*). Todo valor vai inteiro como argumento (várias
# linhas passam), nunca por uma lista de uma linha por variável.
gha_exec() {
  gha_secret_env "$X_UF" "$GHA_DIR/senv" || return 1
  as_build sh -c 'cd "$1/fc" 2>/dev/null || exit 1; rm -f output env path summary state; : >output; : >env; : >path; : >summary; : >state' sh "$GHA_RUNNER" \
    || { echo "[executor-ci] diretório do runner indisponível"; return 1; }
  x_path="$(tr '\n' ':' <"$GHA_DIR/path")"
  set --
  while IFS= read -r kv; do set -- "$@" "$kv"; done <"$OUT/env-$X_I.a"
  for f in "$GHA_DIR/env"/*; do [ -f "$f" ] && set -- "$@" "${f##*/}=$(cat "$f")"; done
  while IFS= read -r kv; do set -- "$@" "$kv"; done <"$OUT/env-$X_I.b"
  for f in "$GHA_DIR/out"/*; do [ -f "$f" ] && set -- "$@" "${f##*/}=$(cat "$f")"; done
  "$JQ" -r '(.env // {}) | to_entries[] | "\(.key)=\(.value)"' "$X_UF" >"$GHA_DIR/uenv"
  while IFS= read -r kv; do set -- "$@" "$kv"; done <"$GHA_DIR/uenv"
  if [ "$("$JQ" -r 'if .pipeline == true then 1 else 0 end' "$X_UF")" = 1 ]; then
    eval "$SECRET_ARGS"
  fi
  for f in "$GHA_DIR/senv"/*; do [ -f "$f" ] || continue; x_v="$(cat "$f"; printf x)"; set -- "$@" "${f##*/}=${x_v%x}"; done
  x_v=""
  for f in "$GHA_DIR/in"/*; do [ -f "$f" ] || continue; x_v="$(cat "$f"; printf x)"; set -- "$@" "${f##*/}=${x_v%x}"; done
  x_v=""

  if [ -n "$X_ST" ]; then for f in "$X_ST"/*; do [ -f "$f" ] && set -- "$@" "${f##*/}=$(cat "$f")"; done; fi
  set -- "$@" GITHUB_ACTIONS=true GITHUB_WORKSPACE="$SRC" GITHUB_SHA="$COMMIT" GITHUB_REF="$GHA_REF" GITHUB_REF_NAME="$GHA_REF_NAME" \
    GITHUB_REF_TYPE="$GHA_REF_TYPE" GITHUB_REPOSITORY="$GHA_REPO" GITHUB_REPOSITORY_OWNER="${GHA_REPO%%/*}" GITHUB_RUN_ID="$GHA_RUN_ID" \
    GITHUB_RUN_NUMBER=1 GITHUB_RUN_ATTEMPT="$GHA_ATTEMPT" GITHUB_JOB="$GHA_STEP_NAME" GITHUB_ACTION="$GHA_STEP_ACTION" \
    GITHUB_SERVER_URL=https://github.com GITHUB_API_URL=https://api.github.com GITHUB_GRAPHQL_URL=https://api.github.com/graphql \
    GITHUB_EVENT_PATH="$GHA_RUNNER/event.json" RUNNER_OS=Linux RUNNER_ARCH=X64 RUNNER_NAME=aiuby-executor-ci RUNNER_ENVIRONMENT=self-hosted \
    RUNNER_TEMP="$GHA_RUNNER/temp" RUNNER_TOOL_CACHE="$GHA_RUNNER/tool-cache" \
    GITHUB_OUTPUT="$GHA_RUNNER/fc/output" GITHUB_ENV="$GHA_RUNNER/fc/env" GITHUB_PATH="$GHA_RUNNER/fc/path" \
    GITHUB_STEP_SUMMARY="$GHA_RUNNER/fc/summary" GITHUB_STATE="$GHA_RUNNER/fc/state"
  [ -z "$X_AP" ] || set -- "$@" GITHUB_ACTION_PATH="$X_AP"
  [ -z "$X_ACT" ] || set -- "$@" GITHUB_ACTION_REPOSITORY="${X_ACT%@*}" GITHUB_ACTION_REF="${X_ACT#*@}"
  [ "$DEBUG" != 1 ] || set -- "$@" RUNNER_DEBUG=1
  x_x=""; [ "$DEBUG" != 1 ] || x_x=x
  case "$X_KIND" in
    node) set -- "$@" "$ANODE" "$X_ARG" ;;
    legacy) set -- "$@" sh "-${x_x}c" "$X_ARG" ;;
    sh) set -- "$@" sh "-e${x_x}c" "$X_ARG" ;;
    bash) set -- "$@" bash --noprofile --norc -eo pipefail ${x_x:+-x} -c "$X_ARG" ;;
    python) set -- "$@" python3 -c "$X_ARG" ;;
    *) echo "[executor-ci] shell desconhecido"; return 1 ;;
  esac
  # O ambiente vai como ARGUMENTO do sh e só vira ambiente no `env -i` depois do `cd`: o dash (/bin/sh do Ubuntu) descarta
  # nome com hífen (INPUT_MULTI-LINE, que o GitHub mantém). sh, timeout e env por caminho absoluto: o GITHUB_PATH do
  # usuário não troca o que impõe o prazo.
  "$SU" "$BUILD" /usr/bin/env -i PATH=/usr/bin:/bin /bin/sh -c 'cd "$1" || exit 125; t="$2"; shift 2; exec /usr/bin/timeout -s KILL "$t" /usr/bin/env -i "$@"' \
    ci-unit "$X_WD" "$X_T" HOME="$WORK/home" PATH="$x_path$CI_PATH" TMPDIR="$WORK/tmp" LANG=C.UTF-8 CI=true AIUBY_CI=true \
    XDG_CACHE_HOME="$WORK/.cache" npm_config_cache="$WORK/.cache/npm" PIP_CACHE_DIR="$WORK/.cache/pip" \
    GOPATH="$WORK/go" GOCACHE="$WORK/.cache/go-build" GOTOOLCHAIN=local GOFLAGS=-modcacherw GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 \
    "$@" </dev/null
  x_code=$?
  kill_build || true
  rm -rf "$GHA_DIR/uenv" "$GHA_DIR/senv" "$GHA_DIR/in"
  gha_fc_apply "$X_ST" || { [ "$x_code" != 0 ] || x_code=1; }
  return "$x_code"
}

# Segundos que sobram até o prazo $1 (ms).
gha_left() { echo $(( ($1 - $(now_ms) + 999) / 1000 )); }

# Roda o script $3 (main, pre ou post) da action node da unidade $2 do step $1, com prazo $4 (s).
gha_node() {
  X_I="$1"; X_UF="$GHA_DIR/u-$1-$2.json"; X_T="$4"; X_WD="$SRC"; X_KIND=node
  gha_fetch "$X_UF" || return 1
  X_AP="$("$JQ" -r .apath "$X_UF")"
  n_script="$("$JQ" -r --arg k "$3" '.[$k]' "$X_UF")"
  X_ARG="$X_AP/$n_script"
  X_ACT="$("$JQ" -r '.repo + "@" + .sha' "$X_UF")"
  if [ ! -f "$X_ARG" ]; then echo "[executor-ci] action $X_ACT: $n_script ($3) não existe no tarball"; return 1; fi
  echo "[executor-ci] action $X_ACT ($("$JQ" -r .using "$X_UF"), roda no Node $("$ANODE" -v 2>/dev/null)): $3"
  [ "$3" != main ] || echo "[executor-ci] sem GITHUB_TOKEN e sem o runtime do GitHub (ACTIONS_RUNTIME_TOKEN, ACTIONS_CACHE_URL): action de cache, artefatos ou OIDC do GitHub falha"
  X_ST="$GHA_DIR/state-$1-$2"; mkdir -p "$X_ST"
  gha_inputs "$X_UF" || return 1
  gha_exec
}

# Uma unidade do step $1 (índice $2, prazo $3 em ms).
gha_unit() {
  u_f="$GHA_DIR/u-$1-$2.json"
  sed -n "${2}p" "$GHA_DIR/units-$1.jsonl" >"$u_f"
  u_left="$(gha_left "$3")"
  [ "$u_left" -ge 1 ] || { echo "[executor-ci] sem tempo para o restante do step"; return 137; }
  case "$("$JQ" -r .kind "$u_f")" in
    fetch) gha_fetch "$u_f" ;;
    node)
      gha_node "$1" "$2" main "$u_left"; u_code=$?
      [ "$("$JQ" -r '.post // empty' "$u_f")" = "" ] || echo "$1 $2" >>"$GHA_DIR/posts"
      return "$u_code" ;;
    run)
      X_I="$1"; X_UF="$u_f"; X_T="$u_left"; X_ST=""; X_ACT=""; X_ARG="$("$JQ" -r .run "$u_f")"
      X_AP="$("$JQ" -r .apath "$u_f")"
      u_wd="$("$JQ" -r .wd "$u_f")"; X_WD="$SRC${u_wd:+/$u_wd}"
      X_KIND="$("$JQ" -r '.shell // "legacy"' "$u_f")"
      rm -rf "$GHA_DIR/in"; mkdir -m 0700 "$GHA_DIR/in"
      gha_exec ;;
    *) echo "[executor-ci] unidade desconhecida"; return 1 ;;
  esac
}

# Filtro da saída: linhas de até 8 KiB (memória limitada no awk) e os comandos de workflow. $1 step, $2 arquivo do código.
gha_filter() {
  fold -b -w 8192 | awk -v masks="$GHA_DIR/masks" -v known="$OUT/known" -v so="$GHA_DIR/so-$1" -v ss="$GHA_DIR/ss-$1" \
    -v delim="$GHA_DELIM" -v debug="$DEBUG" -v codef="$2" -f "$GHA_LIB/gha-log.awk"
}

# ::set-output e ::save-state (obsoletos) do step $1, depois que a saída acabou.
gha_after_output() {
  if [ -s "$GHA_DIR/so-$1" ] && [ -n "$GHA_OUT_PREFIX" ]; then
    awk -v mode=out -v dir="$GHA_DIR/out" -v prefix="$GHA_OUT_PREFIX" -f "$GHA_LIB/gha-file.awk" "$GHA_DIR/so-$1" >&2
  fi
  if [ -s "$GHA_DIR/ss-$1" ] && [ "$("$JQ" -r --argjson i "$1" '.steps[$i].action.using // ""' "$SPEC")" != composite ] \
     && [ "$("$JQ" -r --argjson i "$1" '.steps[$i] | has("action")' "$SPEC")" = true ]; then
    mkdir -p "$GHA_DIR/state-$1-1"
    awk -v mode=state -v dir="$GHA_DIR/state-$1-1" -f "$GHA_LIB/gha-file.awk" "$GHA_DIR/ss-$1" >&2
  fi
  rm -f "$GHA_DIR/so-$1" "$GHA_DIR/ss-$1"
}

# Prepara o step $1 (unidades, prefixo das saídas, partes do ambiente).
gha_prepare_step() {
  "$JQ" -c --argjson i "$1" "$GHA_FLATTEN" "$SPEC" >"$GHA_DIR/units-$1.jsonl"
  g_id="$("$JQ" -r --argjson i "$1" '.steps[$i].id // empty' "$SPEC")"
  GHA_OUT_PREFIX=""
  [ -z "$g_id" ] || GHA_OUT_PREFIX="STEPS_$(printf '%s' "$g_id" | tr 'a-z' 'A-Z' | tr -c 'A-Z0-9' '_')_OUTPUTS_"
  GHA_STEP_NAME="$("$JQ" -r --argjson i "$1" '.steps[$i].name' "$SPEC")"
  GHA_STEP_ACTION="${g_id:-$GHA_STEP_NAME}"
  ( umask 077
    { image_env; mirror_env; "$JQ" -r '.variables // {} | to_entries[] | "\(.key)=\(.value)"' "$SPEC"; } >"$OUT/env-$1.a"
    { "$JQ" -r --argjson i "$1" '.steps[$i].env // {} | to_entries[] | "\(.key)=\(.value)"' "$SPEC"
      "$JQ" -r '.matrix // {} | to_entries[] | "\(.key)=\(.value)"' "$SPEC"
      [ "$DEBUG" != 1 ] || echo "AIUBY_DEBUG=1"; } >"$OUT/env-$1.b" )
}

# `pre` das actions node de topo, antes de qualquer step (como o GitHub). Falhou: o step fica como falho, os outros pulam.
gha_pre_phase() {
  [ "$GHA" = 1 ] || return 0
  p_i=0
  while [ "$p_i" -lt "$N" ] && [ "$STATUS" = ok ]; do
    p_pre="$("$JQ" -r --argjson i "$p_i" '.steps[$i] | if ((.action.using // "") | startswith("node")) then (.action.pre // empty) else empty end' "$SPEC")"
    if [ -n "$p_pre" ]; then
      gha_prepare_step "$p_i"
      sed -n 1p "$GHA_DIR/units-$p_i.jsonl" >"$GHA_DIR/u-$p_i-1.json"
      p_t="$("$JQ" -r --argjson i "$p_i" '.steps[$i].timeout' "$SPEC")"; [ "$p_t" -le "$GHA_HOOK_TIMEOUT" ] || p_t="$GHA_HOOK_TIMEOUT"
      echo "[executor-ci] pre do step $p_i" >&2
      set +e
      { gha_fetch "$GHA_DIR/u-$p_i-1.json" 2>&1 || :
        ( ulimit -u "$STEP_NPROC" 2>/dev/null || ulimit -p "$STEP_NPROC" || exit 126
          ulimit -f "$STEP_FSIZE_BLOCKS" || exit 126
          gha_node "$p_i" 1 pre "$p_t"; echo "$?" >"$GHA_DIR/pre-code"; kill_build || true
        ) 2>&1; } | gha_filter "$p_i" "$GHA_DIR/pre-code" | tail -c "$LOG_KEEP" >"$GHA_DIR/prelog-$p_i"
      set -e
      gha_after_output "$p_i"
      kill_build || fail_early "processos do usuário dos steps não morreram depois do pre"
      p_code="$(cat "$GHA_DIR/pre-code" 2>/dev/null || echo 125)"; case "$p_code" in ''|*[!0-9]*) p_code=125 ;; esac
      if [ "$p_code" != 0 ]; then
        echo "$p_code" >"$GHA_DIR/prefail-$p_i"; STATUS=failed; ERROR=step_failed
        echo "[executor-ci] pre do step $p_i falhou (código $p_code)" >&2
      fi
      rm -f "$OUT/env-$p_i.a" "$OUT/env-$p_i.b" "$GHA_DIR/pre-code"
    fi
    p_i=$((p_i + 1))
  done
}

# Um step no modo GitHub ($1 índice, $2 nome, $3 timeout). Mesmo registro (meta, log, código) do modo antigo.
gha_step() {
  gha_prepare_step "$1"
  g_n="$(wc -l <"$GHA_DIR/units-$1.jsonl" | tr -d ' ')"
  echo "[executor-ci] step $1 ($2), timeout ${3}s, $g_n unidade(s)" >&2
  start="$(now_ms)"
  g_deadline=$((start + $3 * 1000))
  live_start "$1"
  set +e
  { [ ! -f "$GHA_DIR/prelog-$1" ] || cat "$GHA_DIR/prelog-$1"
    gha_prefetch "$1" 2>&1
    ( ulimit -u "$STEP_NPROC" 2>/dev/null || ulimit -p "$STEP_NPROC" || exit 126
      ulimit -f "$STEP_FSIZE_BLOCKS" || exit 126
      g_u=1; g_code=0
      while [ "$g_u" -le "$g_n" ]; do
        gha_unit "$1" "$g_u" "$g_deadline"; g_code=$?
        [ "$g_code" = 0 ] || break
        g_u=$((g_u + 1))
      done
      echo "$g_code" >"$OUT/code-$1"
      kill_build || true
    ) 2>&1 | gha_filter "$1" "$OUT/code-$1"
  } | live_tee "$1" | tail -c "$LOG_KEEP" >"$OUT/log-$1"
  live_finish "$1"
  rm -f "$OUT/env-$1.a" "$OUT/env-$1.b" "$GHA_DIR/prelog-$1"
  code="$(cat "$OUT/code-$1" 2>/dev/null || echo 125)"
  case "$code" in ''|*[!0-9]*) code=125 ;; esac
  set -e
  gha_after_output "$1"
}

# `post` das actions (ordem inversa, mesmo com falha). O log vai no fim do log do step; falha reprova o job.
gha_post_phase() {
  [ "$GHA" = 1 ] && [ -s "$GHA_DIR/posts" ] || return 0
  tac "$GHA_DIR/posts" >"$GHA_DIR/posts.rev"
  while read -r q_i q_u; do
    kill_build || fail_early "processos do usuário dos steps não morreram antes do post"
    gha_prepare_step "$q_i"
    q_t="$GHA_HOOK_TIMEOUT"
    echo "[executor-ci] post do step $q_i" >&2
    set +e
    ( ulimit -u "$STEP_NPROC" 2>/dev/null || ulimit -p "$STEP_NPROC" || exit 126
      ulimit -f "$STEP_FSIZE_BLOCKS" || exit 126
      gha_node "$q_i" "$q_u" post "$q_t"; echo "$?" >"$GHA_DIR/post-code"; kill_build || true
    ) 2>&1 | gha_filter "$q_i" "$GHA_DIR/post-code" | tail -c "$LOG_KEEP" >"$GHA_DIR/postlog"
    set -e
    kill_build || fail_early "processos do usuário dos steps não morreram depois do post"
    rm -f "$OUT/env-$q_i.a" "$OUT/env-$q_i.b"
    q_code="$(cat "$GHA_DIR/post-code" 2>/dev/null || echo 125)"; case "$q_code" in ''|*[!0-9]*) q_code=125 ;; esac
    { cat "$OUT/log-$q_i"; echo "##[group]post ($("$JQ" -r '.repo + "@" + .sha' "$GHA_DIR/u-$q_i-$q_u.json"))"; cat "$GHA_DIR/postlog"; echo "##[endgroup]"; } \
      | tail -c "$LOG_KEEP" >"$GHA_DIR/log.new" && mv "$GHA_DIR/log.new" "$OUT/log-$q_i"
    rm -f "$GHA_DIR/postlog" "$GHA_DIR/post-code"
    if [ "$q_code" != 0 ]; then
      read -r s_name s_status s_code s_dur <"$OUT/meta-$q_i"
      [ "$s_status" != passed ] || printf '%s failed %s %s\n' "$s_name" "$q_code" "$s_dur" >"$OUT/meta-$q_i"
      STATUS=failed; [ -n "$ERROR" ] || ERROR=post_failed
      echo "[executor-ci] post do step $q_i falhou (código $q_code)" >&2
    fi
  done <"$GHA_DIR/posts.rev"
}
