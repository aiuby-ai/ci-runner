# Comandos de workflow do GitHub Actions na saída dos steps (executor de CI 0.16.0, modo GitHub; ver gha.sh).
# Roda como root sobre a saída do usuário dos steps, que chega já quebrada em linhas de até 8 KiB (fold).
#   -v masks=<arquivo>  valores de ::add-mask:: (de steps anteriores; os novos são acrescentados)
#   -v known=<arquivo>  lista da redação do executor (máscara de 8+ caracteres também entra nela)
#   -v so=<arquivo> -v ss=<arquivo>  ::set-output e ::save-state (obsoletos), no formato do GITHUB_OUTPUT
#   -v delim=<texto>    delimitador aleatório do job (o usuário dos steps não o conhece)
#   -v debug=0|1        ::debug:: só aparece com debug
#   -v codef=<arquivo>  código de saída do trecho (lido no fim, para a dica do runtime do GitHub)
# Máscara: valor de 3+ caracteres (cada linha de um valor de várias linhas), até 500 por job; vira "***".
function unesc(s) { gsub(/%0D/, "\r", s); gsub(/%0A/, "\n", s); gsub(/%25/, "%", s); return s }
function unescp(s) { gsub(/%0D/, "\r", s); gsub(/%0A/, "\n", s); gsub(/%3A/, ":", s); gsub(/%2C/, ",", s); gsub(/%25/, "%", s); return s }
function hide(s,   j, k, p, o) {
  for (j = 1; j <= nm; j++) {
    k = m[j]; o = ""
    while ((p = index(s, k)) > 0) { o = o substr(s, 1, p - 1) "***"; s = substr(s, p + length(k)) }
    s = o s
  }
  return s
}
function out(s) { print hide(s); fflush() }
function outml(pre, s,   n, a, j) { n = split(s, a, "\n"); for (j = 1; j <= n; j++) out(pre a[j]) }
function addmask(v,   n, a, j) {
  n = split(v, a, "\n")
  for (j = 1; j <= n; j++) {
    sub(/\r$/, "", a[j])
    if (length(a[j]) < 3 || nm >= 500) continue
    m[++nm] = a[j]
    print a[j] >> masks; close(masks)
    if (length(a[j]) >= 8) { print a[j] >> known; close(known) }
  }
}
function prop(props, key,   n, a, j) {
  n = split(props, a, ",")
  for (j = 1; j <= n; j++) if (index(a[j], key "=") == 1) return unescp(substr(a[j], length(key) + 2))
  return ""
}
function record(f, name, v) {
  if (name !~ /^[A-Za-z_][A-Za-z0-9_-]*$/ || length(name) > 100 || index(v, delim) > 0) { out("##[warning][executor-ci] comando com nome inválido ignorado"); return }
  printf "%s<<%s\n%s\n%s\n", name, delim, v, delim >> f; close(f)
}
function hint(s) {
  if (s ~ /ACTIONS_RUNTIME_(TOKEN|URL)|ACTIONS_CACHE_URL|ACTIONS_RESULTS_URL|ACTIONS_ID_TOKEN_REQUEST_(URL|TOKEN)|GITHUB_TOKEN|[Ii]nput required and not supplied: (token|github-token)|[Cc]ache service|[Aa]rtifact.*(service|storage)/) hinted = 1
}
BEGIN { nm = 0; while ((getline l < masks) > 0) if (length(l) >= 3) m[++nm] = l; close(masks); stop = ""; hinted = 0 }
{
  line = $0; sub(/\r$/, "", line); hint(line)
  if (stop != "") { if (line == "::" stop "::") stop = ""; else out(line); next }
  if (substr(line, 1, 2) != "::") { out(line); next }
  rest = substr(line, 3); p = index(rest, "::")
  if (p == 0) { out(line); next }
  head = substr(rest, 1, p - 1); data = substr(rest, p + 2)
  sp = index(head, " ")
  if (sp > 0) { cmd = substr(head, 1, sp - 1); props = substr(head, sp + 1) } else { cmd = head; props = "" }
  if (cmd == "add-mask") { addmask(unesc(data)); next }
  if (cmd == "error" || cmd == "warning" || cmd == "notice") {
    loc = prop(props, "file"); ln = prop(props, "line"); t = prop(props, "title")
    pre = "##[" cmd "]"
    if (loc != "") pre = pre loc (ln != "" ? ":" ln : "") ": "
    if (t != "") pre = pre t ": "
    outml(pre, unesc(data)); next
  }
  if (cmd == "group") { out("##[group]" unesc(data)); next }
  if (cmd == "endgroup") { out("##[endgroup]"); next }
  if (cmd == "debug") { if (debug == 1) outml("##[debug]", unesc(data)); next }
  if (cmd == "set-output") { record(so, prop(props, "name"), unesc(data)); next }
  if (cmd == "save-state") { record(ss, prop(props, "name"), unesc(data)); next }
  if (cmd == "stop-commands") { if (data != "") stop = data; next }
  if (cmd == "set-env" || cmd == "add-path") { out("##[error]O comando ::" cmd ":: foi desativado pelo GitHub; use os arquivos GITHUB_ENV ou GITHUB_PATH"); next }
  if (cmd == "echo" || cmd == "add-matcher" || cmd == "remove-matcher") next
  out(line)
}
END {
  if (hinted) {
    code = ""
    if ((getline code < codef) > 0) close(codef)
    if (code != "" && code != "0") out("##[error][executor-ci] Este passo parece depender do runtime do GitHub (GITHUB_TOKEN, ACTIONS_RUNTIME_TOKEN, ACTIONS_CACHE_URL, artefatos ou OIDC), que o executor da AIUBY não fornece. Use o cache gerenciado e os artefatos do pipeline ou troque a action por um step run equivalente.")
  }
}
