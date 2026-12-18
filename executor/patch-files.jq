# 0.18.0 (modo update): o patch de texto da plataforma (EXECUTOR_PATCH) só toca arquivos do plano. Entrada: a saída de
# `git apply --numstat -z` lida crua (jq -R -s); $files: os caminhos do plano (.files do EXECUTOR_UPDATE); $summary: a
# saída de `git apply --summary`, que tem de ser vazia (o patch só edita arquivo existente: sem criar, apagar, renomear,
# copiar nem mudar modo). Caminho fora da lista, renomeação ou patch vazio: false.
split("\u0000") | map(select(. != "")) as $recs
| $summary == "" and ($recs | length) > 0
  and all($recs[]; split("\t") as $f | ($f | length) == 3 and $f[2] != "" and any($files[]; . == $f[2]))
