# Imagem do executor de CI (ADR-E06), versão 0.24.0 (0.24.0: Code Repository também no modo patch do Code Automation, só no entrypoint; 0.23.0: askpass-aiuby.sh para clonar do Code Repository da AIUBY, git.aiuby.com, no modo ci; 0.22.0: imagem ruby33 (bases/ruby33.Dockerfile) e segredos buscados também no modo patch (ambientes do Code Automation), só no entrypoint; 0.21.1: modo `load`, gerador de carga gerenciado (load.mjs, só na variante node), e log de 256 KiB por step nos modos patch/update, só no entrypoint; 0.21.0: hosts e pg_hba dos services, só no entrypoint; 0.20.0: imagens java21 e dotnet8 (bases/), preset de cache nuget, job longo
# (`long` na especificação) e `services` postgres/redis no próprio contêiner, com o PostgreSQL 17 e o Redis 8 do Alpine e o
# usuário 10003 dos serviços; 0.19.0: presets de cache yarn, pnpm e maven, só no entrypoint; 0.18.0: modo `update` da atualização de dependência sem IA, só no entrypoint; 0.17.0: espelhos de dependências do Artifact Registry, EXECUTOR_MIRRORS; 0.16.0: Node 24 das actions do GitHub em /opt/executor/actions-node,
# fora do PATH, e o modo GitHub do entrypoint (gha.sh); 0.11.0: imagens php83 e flutter344, ambiente base dos steps
# por imagem em /opt/executor/image-env e presets de cache composer/pub/gradle; 0.10.0: o retorno do modo ci traz o resultado do cache por preset; 0.9.0: cache de dependências no modo ci: EXECUTOR_CACHE com URLs assinadas do bucket de cache; 0.8.0: log ao vivo no modo ci: pedaços assinados em <callback>/../log durante os steps; 0.7.0: repositório privado no modo ci: EXECUTOR_CLONE_AUTH=platform, token de leitura `ghs_` do GitHub App ou `github_pat_` colado, por GET assinado git-credential; 0.5.0: variáveis e segredos do pipeline: `variables` na especificação e `secrets` buscados por GET assinado, só no modo ci; 0.4.0: artefatos de build: arquivos declarados em `artifacts` voltam em base64 no retorno; 0.3.0: modo `dast` do API Security: runner Node mínimo,
# dast.mjs, só na variante node; 0.2.0: modo `patch` do Code Automation: aplica o diff validado,
# captura o diff final antes dos steps e busca o token só leitura do Cortex por askpass; ver entrypoint.sh). Uma imagem por linguagem, a partir da imagem
# oficial fixada por digest (build.sh passa BASE). Roda no Cloud Run Jobs, nunca na VPS.
# Cloud Run Jobs não roda contêiner dentro de contêiner: a "imagem do step" é a própria imagem do job.
#
#   node22    node:22-alpine     (Alpine 3.24, Node 22)
#   python312 python:3.12-alpine (Alpine 3.24, Python 3.12)
#   go126     golang:1.26-alpine (Alpine 3.24, Go 1.26)
#   php83     bases/php83.Dockerfile sobre php:8.3-cli-alpine (PHP 8.3, Composer 2, extensões do Laravel)
#   java21    bases/java21.Dockerfile sobre eclipse-temurin:21-jdk-alpine (JDK 21, Maven 3.9, Gradle 9)
#   dotnet8   bases/dotnet8.Dockerfile sobre mcr.microsoft.com/dotnet/sdk:8.0-alpine (SDK .NET 8)
#   ruby33    bases/ruby33.Dockerfile sobre ruby:3.3-alpine (Ruby 3.3, Bundler, libs de build de gems nativas)
#   flutter344 NÃO usa este arquivo: precisa de glibc, ver Dockerfile.debian e bases/flutter344.Dockerfile
#
# Sem USER: o orquestrador começa como root só para guardar o token e o segredo do retorno longe do
# código do cliente; os steps rodam como 10002 (su-exec + env -i). Ver entrypoint.sh.
ARG BASE
# 0.16.0: Node 24 LTS das actions do GitHub (node20 e node24 rodam nele), copiado da imagem oficial Alpine fixada por
# digest (build.sh). Fica em /opt/executor/actions-node, FORA do PATH dos steps: o Node do usuário não muda.
ARG ACTIONS_NODE_IMAGE
FROM ${ACTIONS_NODE_IMAGE} AS actions-node
FROM ${BASE}
ARG CI_IMAGE
ARG CI_PATH=/usr/local/bin:/usr/bin:/bin
# PATH do root fixo (C1 da revisão): a imagem do Go traz /go/bin com 1777 no PATH.
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# git (clone raso), bash e build-base (gcc, g++, make; 0.15.1: workflows importados do GitHub Actions), jq (especificação e retorno), xxd/sha256sum do busybox (HMAC sem segredo em argumento),
# curl (retorno), tini (sinais e zumbis), su-exec (troca de usuário). Versões exatas do apk não são
# fixadas (o Alpine apaga versões antigas do repositório): o SBOM fica em /opt/executor/sbom-apk.txt
# e a rotina de rebuild semanal com Trivy está no ADR-E06.
# 0.20.0: postgresql17 e redis para os `services` do executor gerenciado (processos do usuário 10003, só em 127.0.0.1;
# o diretório de dados /var/lib/aiuby-svc é dele, 0700, fora do /work dos steps).
RUN apk add --no-cache git jq curl ca-certificates tini su-exec bash build-base libstdc++ libgcc postgresql17 redis \
 && addgroup -S -g 10002 build && adduser -S -D -u 10002 -G build -h /work/home -s /bin/sh build \
 && addgroup -S -g 10003 svc && adduser -S -D -H -u 10003 -G svc -h /var/lib/aiuby-svc -s /sbin/nologin svc \
 && mkdir -p /var/lib/aiuby-svc && chown 10003:10003 /var/lib/aiuby-svc && chmod 0700 /var/lib/aiuby-svc \
 && mkdir -p /work/home /work/src /work/tmp /work/.cache /run/executor /opt/executor \
 && chown -R 10002:10002 /work && chmod 0755 /work && chmod 0700 /run/executor \
 && if [ -d /go ]; then chown root:root /go /go/bin /go/src 2>/dev/null; chmod 0755 /go; chmod 0755 /go/bin /go/src 2>/dev/null || true; fi \
 && apk info -v 2>/dev/null | sort >/opt/executor/sbom-apk.txt
COPY entrypoint.sh /opt/executor/entrypoint.sh
COPY askpass.sh askpass-gitlab.sh askpass-aiuby.sh /opt/executor/
COPY dast.mjs dast-blocklist.json load.mjs /opt/executor/
COPY gha.sh gha-log.awk gha-file.awk actions-extract.mjs update-plan.jq patch-files.jq /opt/executor/
# --chown/--chmod no COPY: um chmod num RUN depois duplicaria os ~130 MB do binário numa camada nova.
COPY --from=actions-node --chown=0:0 --chmod=0555 /usr/local/bin/node /opt/executor/actions-node/bin/node
RUN chmod 0555 /opt/executor/entrypoint.sh /opt/executor/askpass.sh /opt/executor/askpass-gitlab.sh /opt/executor/askpass-aiuby.sh && chmod 0444 /opt/executor/dast.mjs /opt/executor/dast-blocklist.json /opt/executor/load.mjs \
 && chmod 0444 /opt/executor/update-plan.jq /opt/executor/patch-files.jq /opt/executor/gha.sh /opt/executor/gha-log.awk /opt/executor/gha-file.awk /opt/executor/actions-extract.mjs \
 && for f in /opt/executor/image-env /opt/executor/step-nproc; do [ ! -e "$f" ] || { chown root:root "$f"; chmod 0444 "$f"; }; done
# Conferências do build (falha = imagem não sai):
#  1. todo diretório do PATH do root (e seus pais) é do root e não é gravável por grupo/outros;
#     todo arquivo dentro deles também (link simbólico não conta: a permissão é a do alvo);
#  2. nenhum binário setuid/setgid no sistema de arquivos.
RUN set -eu; bad=""; \
    for d in $(echo "$PATH" | tr ':' ' '); do \
      [ -e "$d" ] || continue; p="$d"; \
      while [ "$p" != "/" ] && [ -n "$p" ]; do \
        [ -n "$(find "$p" -maxdepth 0 \( ! -user 0 -o -perm -g+w -o -perm -o+w \))" ] && bad="$bad $p"; p="$(dirname "$p")"; \
      done; \
      w="$(find "$d" -maxdepth 1 ! -type l \( ! -user 0 -o -perm -g+w -o -perm -o+w \) | head -5)"; [ -z "$w" ] || bad="$bad $w"; \
    done; \
    [ -z "$bad" ] || { echo "PATH do root gravável por não-root:$bad" >&2; exit 1; }; \
    s="$(find / -xdev -type f \( -perm -4000 -o -perm -2000 \) 2>/dev/null | head -5)"; \
    [ -z "$s" ] || { echo "binário setuid/setgid: $s" >&2; exit 1; }; \
    [ "$(printf 'junit\n' | gzip -c | base64 -w 0 | base64 -d | gzip -dc)" = junit ] || { echo "gzip ou base64 -w ausente (JUnit 0.12.0)" >&2; exit 1; }; \
    /opt/executor/actions-node/bin/node -e 'process.exit(process.versions.node.split(".")[0] === "24" ? 0 : 1)' || { echo "Node das actions ausente ou não é o 24" >&2; exit 1; }; \
    sh -n /opt/executor/gha.sh; printf 'x\n' | awk -v masks=/dev/null -f /opt/executor/gha-log.awk >/dev/null; printf 'A=1\n' | awk -v mode=out -v dir=/tmp -v prefix=P_ -f /opt/executor/gha-file.awk; rm -f /tmp/P_A; \
    for t in fold tac stat sha256sum xxd timeout; do command -v "$t" >/dev/null || { echo "ferramenta ausente: $t" >&2; exit 1; }; done; \
    [ -x /usr/bin/timeout ] && [ -x /usr/bin/env ] || { echo "/usr/bin/timeout ou /usr/bin/env ausente (modo GitHub)" >&2; exit 1; }
ENV EXECUTOR_CI_IMAGE=${CI_IMAGE} \
    EXECUTOR_CI_PATH=${CI_PATH}
WORKDIR /work
ENTRYPOINT ["/sbin/tini", "--", "/opt/executor/entrypoint.sh"]
