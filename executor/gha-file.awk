# Arquivos de comando do GitHub Actions (GITHUB_ENV, GITHUB_OUTPUT, GITHUB_STATE), executor de CI 0.16.0.
# Roda como root sobre a cópia (lida como o usuário dos steps, com teto) e grava um arquivo por nome em <dir>.
# Formato: `NOME=valor` ou `NOME<<DELIM` / linhas / `DELIM` (valor de várias linhas).
#   -v mode=env|out|state  -v dir=<diretório do root>  -v prefix=<STEPS_<ID>_OUTPUTS_> (out)
#   -v alt=<alternância dos nomes reservados do executor> (env)
# env: nome de variável de shell; reservado do executor, GITHUB_*, RUNNER_*, INPUT_*, STATE_*, STEPS_*, ACTIONS_* e
#      AIUBY_* são ignorados com aviso (o passo não troca o que o executor controla).
# out: STEPS_<ID>_OUTPUTS_<NOME> (maiúsculas, não alfanumérico vira _). state: STATE_<nome> (como o GitHub).
# Valor acima de 32 KiB é ignorado com aviso.
function warn(s) { print "##[warning][executor-ci] " s; fflush() }
function emit(n, v,   k, f) {
  if (mode == "env") {
    if (n !~ /^[A-Za-z_][A-Za-z0-9_]*$/ || length(n) > 64) { warn("GITHUB_ENV: nome inválido ignorado"); return }
    if (n ~ reserved) { warn("GITHUB_ENV: " n " é controlada pelo executor; ignorada"); return }
    k = n
  } else {
    if (n !~ /^[A-Za-z_][A-Za-z0-9_-]*$/ || length(n) > 100) { warn("nome de saída ou estado inválido ignorado"); return }
    if (mode == "out") { k = toupper(n); gsub(/[^A-Z0-9]/, "_", k); k = prefix k } else k = "STATE_" n
  }
  if (length(v) > 32768) { warn(n ": valor acima de 32 KiB ignorado"); return }
  f = dir "/" k
  printf "%s", v > f; close(f)
}
BEGIN { reserved = "^(" alt "|GITHUB_.*|RUNNER_.*|INPUT_.*|STATE_.*|STEPS_.*|ACTIONS_.*|AIUBY_.*)$"; inh = 0 }
{
  sub(/\r$/, "")
  if (inh) {
    if ($0 == d) { emit(name, val); inh = 0 } else { val = first ? $0 : val "\n" $0; first = 0 }
    next
  }
  if ($0 == "") next
  p = index($0, "<<"); e = index($0, "=")
  if (p > 0 && (e == 0 || p < e)) {
    name = substr($0, 1, p - 1); d = substr($0, p + 2)
    if (d == "") { warn("delimitador vazio; linha ignorada"); next }
    inh = 1; first = 1; val = ""; next
  }
  if (e > 0) { emit(substr($0, 1, e - 1), substr($0, e + 1)); next }
  warn("linha sem NOME=valor ignorada")
}
END { if (inh) warn("delimitador sem fechamento; " name " ignorada") }
