# Plano do modo `update` (executor-ci 0.18.0): SEGUNDA barreira, depois da plataforma (lib/remediation/argv.ts).
# Formato, tetos e a lista FECHADA de comandos: (programa, subcomando[, sub-subcomando]), flags conhecidas de cada um,
# flags obrigatórias (scripts desligados, só lockfile) e o formato dos valores. Valor que não é flag nunca começa com
# `-`; exec/run/dlx/run-script/generate/-c não existem no quadro. O quadro `rules` é o mesmo ARGV_RULES do TypeScript
# (o teste tests/unit/remediation-argv.test.ts compara os dois e roda este filtro). Uso: jq -e -f update-plan.jq.
def rules: [
  {"p":["npm","install"],"f":["--package-lock-only","--ignore-scripts","--no-audit","--no-fund","--save-exact","--save-prefix=^","--save-prefix=~","--save-dev"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}(@[\\^~]?v?[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":0,"max":20,"req":[["--package-lock-only"],["--ignore-scripts"]]},
  {"p":["npm","update"],"f":["--package-lock-only","--ignore-scripts","--no-audit","--no-fund"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}$","min":1,"max":20,"req":[["--package-lock-only"],["--ignore-scripts"]]},
  {"p":["npm","pkg","set"],"f":[],"v":{},"pos":"^(overrides|resolutions|pnpm\\.overrides)\\.(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}=[\\^~<>=]{0,2}v?[0-9][0-9A-Za-z.+!_-]{0,60}$","min":1,"max":1,"req":[]},
  {"p":["yarn","add"],"f":["--ignore-scripts","--ignore-engines","--non-interactive","--dev","--optional"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}(@[\\^~]?v?[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":1,"max":20,"req":[["--ignore-scripts"]]},
  {"p":["yarn","up"],"f":["--mode=update-lockfile"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}(@[\\^~]?v?[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":1,"max":20,"req":[["--mode=update-lockfile"]]},
  {"p":["yarn","install"],"f":["--ignore-scripts","--ignore-engines","--non-interactive","--mode=update-lockfile"],"v":{},"pos":"","min":0,"max":0,"req":[["--ignore-scripts","--mode=update-lockfile"]]},
  {"p":["corepack","yarn","up"],"f":["--mode=update-lockfile"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}(@[\\^~]?v?[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":1,"max":20,"req":[["--mode=update-lockfile"]]},
  {"p":["corepack","yarn","install"],"f":["--ignore-scripts","--ignore-engines","--non-interactive","--mode=update-lockfile"],"v":{},"pos":"","min":0,"max":0,"req":[["--ignore-scripts","--mode=update-lockfile"]]},
  {"p":["corepack","pnpm","add"],"f":["--lockfile-only","--ignore-scripts","--save-dev","--save-optional"],"v":{},"pos":"^(@[a-z0-9][a-z0-9._-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9._-]{0,199}(@[\\^~]?v?[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":1,"max":20,"req":[["--lockfile-only"],["--ignore-scripts"]]},
  {"p":["corepack","pnpm","install"],"f":["--lockfile-only","--ignore-scripts"],"v":{},"pos":"","min":0,"max":0,"req":[["--lockfile-only"],["--ignore-scripts"]]},
  {"p":["composer","require"],"f":["--no-install","--no-scripts","--no-plugins","--no-interaction","--no-progress","--update-with-dependencies","--dev"],"v":{},"pos":"^[a-z0-9][a-z0-9_.-]{0,99}/[a-z0-9][a-z0-9_.-]{0,99}(:[\\^~<]?v?[0-9][0-9A-Za-z.+_-]{0,60})?$","min":1,"max":20,"req":[["--no-install"],["--no-scripts"],["--no-plugins"]]},
  {"p":["composer","update"],"f":["--no-install","--no-scripts","--no-plugins","--no-interaction","--no-progress","--with-all-dependencies"],"v":{},"pos":"^[a-z0-9][a-z0-9_.-]{0,99}/[a-z0-9][a-z0-9_.-]{0,99}(:[\\^~<]?v?[0-9][0-9A-Za-z.+_-]{0,60})?$","min":1,"max":20,"req":[["--no-install"],["--no-scripts"],["--no-plugins"]]},
  {"p":["go","get"],"f":[],"v":{},"pos":"^[A-Za-z0-9][A-Za-z0-9._~/+-]{0,250}@v[0-9][0-9A-Za-z.+!_-]{0,60}$","min":1,"max":20,"req":[]},
  {"p":["go","mod","tidy"],"f":[],"v":{},"pos":"","min":0,"max":0,"req":[]},
  {"p":["python3","-m","pip","install"],"f":["--user","--quiet","--disable-pip-version-check","--no-warn-script-location","--only-binary=:all:"],"v":{},"pos":"^(poetry>=2\\.1,<3|uv>=0\\.8,<1)$","min":1,"max":1,"req":[["--user"],["--only-binary=:all:"]]},
  {"p":["python3","-m","poetry","add"],"f":["--lock"],"v":{"--group":"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"},"pos":"^[A-Za-z0-9][A-Za-z0-9._-]{0,199}@\\^?[0-9][0-9A-Za-z.+!_-]{0,60}$","min":1,"max":20,"req":[["--lock"]]},
  {"p":["python3","-m","poetry","lock"],"f":[],"v":{},"pos":"","min":0,"max":0,"req":[]},
  {"p":["python3","-m","uv","lock"],"f":["--no-build"],"v":{"--upgrade-package":"^[A-Za-z0-9][A-Za-z0-9._-]{0,199}(==[0-9][0-9A-Za-z.+!_-]{0,60})?$"},"pos":"","min":0,"max":0,"req":[["--no-build"]]},
  {"p":["python3","-m","uv","add"],"f":["--no-build","--no-sync","--frozen"],"v":{},"pos":"^[A-Za-z0-9][A-Za-z0-9._-]{0,199}(==[0-9][0-9A-Za-z.+!_-]{0,60})?$","min":1,"max":20,"req":[["--no-build"],["--no-sync"]]}
];
def rel: type == "string" and test("^[A-Za-z0-9._@+-][A-Za-z0-9._/@+-]{0,199}$") and (contains("..") | not) and (contains("//") | not) and (endswith("/") | not);
def arg: type == "string" and length >= 1 and length <= 300 and all(explode[]; . >= 32 and . != 127);
def has_flag($seen; $f): any($seen[]; . == $f);
# Confere o resto do argv (depois do prefixo) contra uma regra.
def rest_ok($r):
  (reduce .[] as $t ({ok: true, want: null, n: 0, seen: []};
    if .ok | not then .
    elif .want != null then
      (.want as $w | if ($t | startswith("-") | not) and ($t | test($r.v[$w])) then .want = null else .ok = false end)
    elif $t | startswith("-") then
      (if $r.v | has($t) then .want = $t | .seen += [$t]
       elif any($r.f[]; . == $t) then .seen += [$t]
       else .ok = false end)
    elif $r.pos != "" and ($t | test($r.pos)) then .n += 1
    else .ok = false end)) as $s
  | $s.ok and $s.want == null and $s.n >= $r.min and $s.n <= $r.max
    and all($r.req[]; any(.[]; has_flag($s.seen; .)));
def argv_ok:
  type == "array" and length >= 2 and length <= 24 and all(.[]; arg)
  and (. as $a | any(rules[]; . as $r | ($r.p | length) as $k
    | ($a | length) >= $k and $a[0:$k] == $r.p and ($a[$k:] | rest_ok($r))));
(.version == 1)
and (.dir | type == "string" and (. == "" or rel))
and (.files | type == "array" and length >= 1 and length <= 6 and all(.[]; rel))
and (.commands | type == "array" and length <= 12 and all(.[]; argv_ok))
and ((.timeout // 240) | type == "number" and . >= 30 and . <= 300 and . == floor)
