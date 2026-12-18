# Base da imagem java21 do executor de CI (0.20.0, Lote 2 de dez/2026): JDK 21 (Eclipse Temurin, Alpine 3.24) com
# Maven 3.9 e Gradle 9, baixados das fontes oficiais e conferidos por SHA-512 (Maven, .sha512 da Apache) e SHA-256
# (Gradle, .sha256 do services.gradle.org); versões e somas fixas no build.sh. A camada do executor (../Dockerfile)
# vem por cima, com BASE=esta imagem. Projeto com wrapper (mvnw, gradlew) usa a versão do wrapper; sem ele, a daqui.
#
# Maven e Gradle são do root e ficam FORA do PATH do root (só no PATH dos steps, CI_PATH do build.sh). O cache das
# dependências fica no /work: ~/.m2/repository (preset maven) e GRADLE_USER_HOME=/work/.cache/gradle (preset gradle).
ARG JDK_BASE
FROM ${JDK_BASE}
ARG MAVEN_VERSION
ARG MAVEN_SHA512
ARG GRADLE_VERSION
ARG GRADLE_SHA256
RUN set -eux; \
    apk add --no-cache curl unzip; \
    curl -fsSL --retry 3 -o /tmp/maven.tgz "https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/apache-maven-${MAVEN_VERSION}-bin.tar.gz"; \
    echo "${MAVEN_SHA512}  /tmp/maven.tgz" | sha512sum -c -; \
    mkdir -p /opt/maven; tar -xzf /tmp/maven.tgz -C /opt/maven --strip-components=1; rm /tmp/maven.tgz; \
    curl -fsSL --retry 3 -o /tmp/gradle.zip "https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip"; \
    echo "${GRADLE_SHA256}  /tmp/gradle.zip" | sha256sum -c -; \
    unzip -q /tmp/gradle.zip -d /opt; mv "/opt/gradle-${GRADLE_VERSION}" /opt/gradle; rm /tmp/gradle.zip; \
    chown -R root:root /opt/maven /opt/gradle; chmod -R go-w /opt/maven /opt/gradle; \
    JAVA_HOME=/opt/java/openjdk /opt/maven/bin/mvn -v; \
    JAVA_HOME=/opt/java/openjdk GRADLE_USER_HOME=/tmp/gradle-home /opt/gradle/bin/gradle --version --no-daemon; rm -rf /tmp/gradle-home /root/.m2
# Ambiente base dos steps (lido pelo entrypoint 0.11.0+; as variáveis do pipeline prevalecem).
RUN set -eux; mkdir -p /opt/executor; \
    printf '%s\n' 'JAVA_HOME=/opt/java/openjdk' 'MAVEN_HOME=/opt/maven' 'GRADLE_USER_HOME=/work/.cache/gradle' \
      'GRADLE_OPTS=-Dorg.gradle.daemon=false -Dorg.gradle.vfs.watch=false' 'MAVEN_ARGS=--no-transfer-progress' >/opt/executor/image-env; \
    echo 2048 >/opt/executor/step-nproc; \
    chmod 0444 /opt/executor/image-env /opt/executor/step-nproc
