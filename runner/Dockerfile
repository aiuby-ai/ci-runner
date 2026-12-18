# aiuby-ci-runner: Node puro, sem dependências npm. Publicada em ghcr.io/aiuby-ai/ci-runner (infra/ci-runner/publico).
# Em VM, usa o Docker do host pelo soquete (--group-add); em Kubernetes (install.yaml), um sidecar dind. Ansible, git
# e psql vêm da imagem.
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a
LABEL org.opencontainers.image.source="https://github.com/aiuby-ai/ci-runner" \
      org.opencontainers.image.description="Runner próprio da AIUBY / AIUBY self-hosted runner"
RUN apk add --no-cache docker-cli git openssh-client ansible-core postgresql17-client tar
WORKDIR /runner
COPY package.json runner.mjs lib.mjs changesets.mjs ./
# Processo sem root. 10001 é fixo: é o dono das pastas que o cliente cria na VM.
RUN addgroup -S -g 10001 runner && adduser -S -u 10001 -G runner -h /home/runner runner \
  && mkdir -p /var/lib/aiuby-runner && chown runner:runner /var/lib/aiuby-runner
USER 10001:10001
ENTRYPOINT ["node", "/runner/runner.mjs"]
