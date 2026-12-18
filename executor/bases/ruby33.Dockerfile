# Base da imagem ruby33 do executor de CI (0.22.0, Cosmos R2, lote Ambientes): Ruby 3.3 oficial em Alpine (fixada por
# digest no build.sh) com o Bundler que vem nela. A camada do executor (../Dockerfile) vem por cima, com BASE=esta.
#
# Gems nativas comuns (pg, mysql2, sqlite3, nokogiri, psych, ffi) compilam no `bundle install` do step: build-base e os
# -dev delas ficam na imagem (o step roda como 10002, sem apk). As gems vão para /work/.cache/bundle (GEM_HOME; executáveis em bin/, no PATH),
# fora do repositório: o diff final do Code Automation não as vê. BUNDLE_APP_CONFIG no HOME do step: o `bundle config`
# do usuário não escreve em .bundle/ do repositório. tzdata: Rails e ActiveSupport consultam o fuso.
ARG RUBY_BASE
FROM ${RUBY_BASE}
RUN set -eux; \
    apk add --no-cache build-base git postgresql17-dev mariadb-connector-c-dev sqlite-dev yaml-dev libffi-dev libxml2-dev libxslt-dev tzdata; \
    ruby --version | grep -q '^ruby 3\.3\.'; bundle --version; mkdir -p /opt/executor; \
    printf '%s\n' 'GEM_HOME=/work/.cache/bundle' 'BUNDLE_APP_CONFIG=/work/home/.bundle' \
      'BUNDLE_SILENCE_ROOT_WARNING=1' 'BUNDLE_JOBS=4' 'BUNDLE_RETRY=2' 'BUNDLE_DISABLE_SHARED_GEMS=1' >/opt/executor/image-env; \
    echo 1024 >/opt/executor/step-nproc; \
    chmod 0444 /opt/executor/image-env /opt/executor/step-nproc; \
    rm -rf /root/.gem /root/.bundle /tmp/*
