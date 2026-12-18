#!/bin/sh
# GIT_ASKPASS do executor (executor-ci 0.2.0, modo patch do Code Automation, repositório privado). O git chama este script com o texto do
# pedido como único argumento e lê a resposta pelo stdout (pipe): o token nunca vai para argv, ambiente
# nem URL. Só responde aos pedidos EXATOS do github.com por HTTPS; qualquer outro host (redirecionamento,
# submódulo, URL trocada) não recebe nada e o fetch falha.
# O token está em /work/.cred/token (0600, dono 10002, diretório 0700): o entrypoint o grava ali, pelo
# pipe, a partir da rota de credencial da plataforma (modelo "pull"), e o apaga logo depois do fetch.
case "$1" in
  "Username for 'https://github.com': ") printf '%s\n' x-access-token ;;
  "Password for 'https://x-access-token@github.com': ")
    [ -r /work/.cred/token ] || exit 1
    cat /work/.cred/token
    printf '\n' ;;
  *) exit 1 ;;
esac
