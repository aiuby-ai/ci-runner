# Base da imagem php83 do executor de CI (0.11.0): PHP 8.3 CLI (Alpine) com Composer e as extensões que um
# Laravel/6amMart usa. A camada do executor (../Dockerfile) vem por cima, com BASE=esta imagem (build.sh).
#
# Já vêm na imagem oficial: mbstring, curl, xml/dom/simplexml/xmlreader/xmlwriter, sodium, openssl, pdo_sqlite,
# sqlite3, fileinfo, tokenizer, ctype, iconv, phar. Aqui entram: pdo_mysql, mysqli, gd (jpeg, png, webp, freetype),
# zip, intl, bcmath, exif, pcntl e redis (PECL). A compilação usa as dependências de build num grupo virtual do apk,
# apagado no fim da mesma camada (só ficam as bibliotecas de execução).
ARG PHP_BASE
ARG COMPOSER_IMAGE
FROM ${COMPOSER_IMAGE} AS composer
FROM ${PHP_BASE}
ARG REDIS_VERSION=6.3.0
RUN set -eux; \
    apk add --no-cache icu-libs libzip libpng libjpeg-turbo libwebp freetype; \
    apk add --no-cache --virtual .build-deps $PHPIZE_DEPS icu-dev libzip-dev libpng-dev libjpeg-turbo-dev libwebp-dev freetype-dev linux-headers; \
    docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp; \
    docker-php-ext-install -j"$(nproc)" pdo_mysql mysqli gd zip intl bcmath exif pcntl; \
    pecl install "redis-${REDIS_VERSION}"; \
    docker-php-ext-enable redis; \
    apk del --no-network .build-deps; \
    rm -rf /tmp/pear /usr/src/php.tar.xz /usr/src/php; \
    { echo 'memory_limit=1G'; echo 'error_reporting=E_ALL'; echo 'display_errors=stderr'; } >"$PHP_INI_DIR/conf.d/zz-aiuby-ci.ini"; \
    php -m | tr 'A-Z' 'a-z' >/tmp/mods; \
    for m in pdo_mysql mysqli gd zip intl bcmath mbstring exif xml curl sodium redis pdo_sqlite openssl tokenizer fileinfo ctype dom; do grep -qx "$m" /tmp/mods || { echo "extensão faltando: $m" >&2; exit 1; }; done; \
    rm /tmp/mods
COPY --from=composer /usr/bin/composer /usr/local/bin/composer
# Ambiente base dos steps (lido pelo entrypoint 0.11.0; as variáveis do pipeline prevalecem).
RUN set -eux; chmod 0755 /usr/local/bin/composer; composer --version; mkdir -p /opt/executor; \
    printf '%s\n' 'COMPOSER_HOME=/work/.cache/composer-home' 'COMPOSER_CACHE_DIR=/work/.cache/composer' 'COMPOSER_NO_INTERACTION=1' \
      'COMPOSER_PROCESS_TIMEOUT=600' >/opt/executor/image-env; \
    chmod 0444 /opt/executor/image-env
