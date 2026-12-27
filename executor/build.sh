#!/usr/bin/env bash
# Constrói as imagens LOCAIS do executor de CI (sem push) e grava o SBOM (apk ou dpkg) de cada uma.
# Bases oficiais fixadas por digest (índice multiarquitetura; node/python/go conferidas em 14/11/2026,
# php/composer/temurin em 25/11/2026; temurin 21 e dotnet sdk 8.0 em 10/12/2026; ruby 3.3 em 17/12/2026). Downloads do Flutter e do Android
# conferidos por SHA-256; Maven por SHA-512 e Gradle por SHA-256 (java21).
# Uso: bash infra/executor-ci/build.sh [versão] [imagens...]
#   sem imagens: node python go php java dotnet ruby (Flutter fora por decisão do dono, 10/12/2026: só com `flutter` explícito).
#   Ex.: bash infra/executor-ci/build.sh 0.21.1 java dotnet
# A flutter344 é grande (~9,9 GB descomprimida, ~3,5 GB no registro) e o build leva ~10 min: rode um build pesado por vez.
set -euo pipefail
# Padrão = versão pública do runner próprio (infra/ci-runner/lib.mjs, ghcr), a mesma dos jobs gerenciados.
VERSION="${1:-0.24.0}"
shift || true
WANT="${*:-node python go php java dotnet ruby}"
DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$DIR/sbom"

PHP_BASE='php:8.3-cli-alpine@sha256:6af812ec8035623727a7a9bfa41c6e8838e93dcad82e9119f33d9da130c5a472'          # PHP 8.3.37, Alpine 3.24
COMPOSER_IMAGE='composer:2.11.3@sha256:4e5f671c4a5784b422c20fcb993a38da96529438889dbce40be27c452d18dd6d'
JDK_BASE='eclipse-temurin:17-jdk-noble@sha256:bdd7eeee8f2259194d39a9525f09abfddcb97a7bdc6fcd97de6f83652e80f772'  # Ubuntu 24.04, JDK 17
# 0.20.0 (Lote 2): JDK 21.0.13.1+2 (Alpine 3.24) e SDK .NET 8.0.428 (runtime 8.0.34, Alpine 3.24), índices conferidos em 10/12/2026.
JDK21_BASE='eclipse-temurin:21-jdk-alpine@sha256:c07bb82e004a166b5d3d63b84ad70e2e822f228505e2e0c0b8dfdc2890d22f13'
RUBY33_BASE='ruby:3.3-alpine@sha256:ecc84561df626b2053aa44529fd85489e516401eb55d0f3b972bfbd61ad62571'  # Ruby 3.3, Alpine 3.25 (Cosmos R2)
DOTNET8_BASE='mcr.microsoft.com/dotnet/sdk:8.0-alpine@sha256:4f4992f8f302150e4adb5e78c324731e968493a30c0638985ba29cb42a858cd6'
MAVEN_VERSION='3.9.16'
MAVEN_SHA512='831a8591fe20c8243b1dbe7d71e3244f31d1665b0804b2e825e38cbbe5ce0cafb8338851f90780735568773e0a6cd07bbec107cda0b896b008b861075358b6f6'
GRADLE_VERSION='9.9.4'
GRADLE_SHA256='b2e9488498a2495d12f499d55c9a16fc48b1961ef051d384e13276e333de9f9b'
FLUTTER_VERSION='3.44.9'
FLUTTER_SHA256='a9120fa4a01048bdef438ddc3a2d4b7389662ea98a95db86eeaf10382bc4efcb'
CMDLINE_TOOLS_BUILD='15859902'
CMDLINE_TOOLS_SHA256='4e4c464f145a7512b57d088ac6c278c03c9eea610886b35a5e0804e74eedf583'

# 0.16.0: Node 24 LTS das actions do GitHub (fora do PATH dos steps). Alpine: binário musl da imagem oficial (índice
# multiarquitetura conferido em 28/11/2026, Node 24.22.3); Debian (flutter): binário glibc do nodejs.org, SHA-256 do
# SHASUMS256.txt da mesma versão.
ACTIONS_NODE_IMAGE='node:24-alpine@sha256:116b800c3754b440ee0aa3ed2f20f5bf3d99a554bfd9adeea09ea8017f6e85f5'
ACTIONS_NODE_VERSION='24.22.3'
ACTIONS_NODE_SHA256='4f2b175a6d53a5c617a80dba2676238a0688cef28c6da4eba35c7d844e66fcfb'

wants() { case " $WANT " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
sbom() { # nome gerenciador (apk ou dpkg)
  docker run --rm --entrypoint /bin/cat "aiuby-executor-ci-$1:$VERSION" "/opt/executor/sbom-$2.txt" >"$DIR/sbom/$1-$2.txt"
}
build() { # nome base path
  docker build -q -t "aiuby-executor-ci-$1:$VERSION" --build-arg "BASE=$2" --build-arg "ACTIONS_NODE_IMAGE=$ACTIONS_NODE_IMAGE" \
    --build-arg "CI_IMAGE=$1" --build-arg "CI_PATH=$3" "$DIR"
  sbom "$1" apk
}

wants node && build node 'node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a' '/usr/local/bin:/usr/bin:/bin'
wants python && build python 'python:3.12-alpine@sha256:c5ba3deef00c7758561a0f03c26f44f10589263d40e732b8748e0d1f38f6dd89' '/usr/local/bin:/usr/bin:/bin'
wants go && build go 'golang:1.26-alpine@sha256:30b1e546a9c7fa3b747c2bdba3a0c7bdf3a02ebb4c5b8405d2f948d7e8aac4ec' '/usr/local/go/bin:/work/go/bin:/usr/local/bin:/usr/bin:/bin'

if wants php; then
  docker build -q -t "aiuby-ci-base-php83:$VERSION" -f "$DIR/bases/php83.Dockerfile" \
    --build-arg "PHP_BASE=$PHP_BASE" --build-arg "COMPOSER_IMAGE=$COMPOSER_IMAGE" "$DIR/bases"
  build php "aiuby-ci-base-php83:$VERSION" '/usr/local/bin:/usr/bin:/bin'
fi

if wants java; then
  docker build -q -t "aiuby-ci-base-java21:$VERSION" -f "$DIR/bases/java21.Dockerfile" --build-arg "JDK_BASE=$JDK21_BASE" \
    --build-arg "MAVEN_VERSION=$MAVEN_VERSION" --build-arg "MAVEN_SHA512=$MAVEN_SHA512" \
    --build-arg "GRADLE_VERSION=$GRADLE_VERSION" --build-arg "GRADLE_SHA256=$GRADLE_SHA256" "$DIR/bases"
  build java "aiuby-ci-base-java21:$VERSION" '/opt/java/openjdk/bin:/opt/maven/bin:/opt/gradle/bin:/usr/local/bin:/usr/bin:/bin'
fi

if wants dotnet; then
  docker build -q -t "aiuby-ci-base-dotnet8:$VERSION" -f "$DIR/bases/dotnet8.Dockerfile" --build-arg "DOTNET_BASE=$DOTNET8_BASE" "$DIR/bases"
  build dotnet "aiuby-ci-base-dotnet8:$VERSION" '/usr/local/bin:/usr/bin:/bin'
fi

if wants ruby; then
  docker build -q -t "aiuby-ci-base-ruby33:$VERSION" -f "$DIR/bases/ruby33.Dockerfile" --build-arg "RUBY_BASE=$RUBY33_BASE" "$DIR/bases"
  build ruby "aiuby-ci-base-ruby33:$VERSION" '/work/.cache/bundle/bin:/usr/local/bin:/usr/bin:/bin'
fi

if wants flutter; then
  docker build -q -t "aiuby-ci-base-flutter344:$VERSION" -f "$DIR/bases/flutter344.Dockerfile" \
    --build-arg "JDK_BASE=$JDK_BASE" --build-arg "FLUTTER_VERSION=$FLUTTER_VERSION" --build-arg "FLUTTER_SHA256=$FLUTTER_SHA256" \
    --build-arg "CMDLINE_TOOLS_BUILD=$CMDLINE_TOOLS_BUILD" --build-arg "CMDLINE_TOOLS_SHA256=$CMDLINE_TOOLS_SHA256" "$DIR/bases"
  docker build -q -t "aiuby-executor-ci-flutter:$VERSION" -f "$DIR/Dockerfile.debian" --build-arg "BASE=aiuby-ci-base-flutter344:$VERSION" \
    --build-arg "ACTIONS_NODE_VERSION=$ACTIONS_NODE_VERSION" --build-arg "ACTIONS_NODE_SHA256=$ACTIONS_NODE_SHA256" \
    --build-arg CI_IMAGE=flutter \
    --build-arg 'CI_PATH=/opt/flutter/bin:/opt/flutter/bin/cache/dart-sdk/bin:/opt/java/openjdk/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/usr/local/bin:/usr/bin:/bin' "$DIR"
  sbom flutter dpkg
fi
