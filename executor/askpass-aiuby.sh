#!/bin/sh
# GIT_ASKPASS do executor para o Code Repository da própria AIUBY (git.aiuby.com, executor-ci 0.23.0 modo ci; 0.24.0 também modo patch).
# Mesmo desenho do askpass.sh e do askpass-gitlab.sh: o git chama este script com o texto do pedido e lê a resposta
# pelo stdout, então o token nunca vai para argv, ambiente nem URL. Origem FIXA (nada vem de variável): responde só
# aos pedidos exatos de https://git.aiuby.com; qualquer outro host (redirecionamento, submódulo, URL trocada) não
# recebe nada e o fetch falha. Usuário fixo `x-token` (o motor aceita qualquer usuário; a senha é o token aiubygit_).
# O token está em /work/.cred/token (0600, dono 10002, diretório 0700), gravado pelo entrypoint a partir da rota
# assinada git-credential da plataforma e apagado logo depois do fetch.
case "$1" in
  "Username for 'https://git.aiuby.com': ") printf '%s\n' x-token ;;
  "Password for 'https://x-token@git.aiuby.com': ")
    [ -r /work/.cred/token ] || exit 1
    cat /work/.cred/token
    printf '\n' ;;
  *) exit 1 ;;
esac
