#!/bin/sh
# GIT_ASKPASS do executor para GitLab (gitlab.com e self-managed; rodada 2 do Cosmos, modo patch do Code Automation).
# Mesmo desenho do askpass.sh do GitHub: o git chama este script com o texto do pedido e lê a resposta pelo stdout,
# então o token nunca vai para argv, ambiente nem URL. Responde SÓ aos pedidos da origem exata do projeto
# (/work/.cred/origin, gravada pelo entrypoint ao lado do token); qualquer outro host (redirecionamento, submódulo,
# URL trocada) não recebe nada e o fetch falha. Usuário `oauth2`: o GitLab aceita token de projeto ou pessoal como senha.
[ -r /work/.cred/origin ] || exit 1
origin="$(cat /work/.cred/origin)"
case "$origin" in https://*) ;; *) exit 1 ;; esac
host="${origin#https://}"
case "$1" in
  "Username for '$origin': ") printf '%s\n' oauth2 ;;
  "Password for 'https://oauth2@$host': ")
    [ -r /work/.cred/token ] || exit 1
    cat /work/.cred/token
    printf '\n' ;;
  *) exit 1 ;;
esac
