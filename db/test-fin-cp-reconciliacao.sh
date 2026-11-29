#!/usr/bin/env bash
# ╔════════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — 20261129190000_fin_cp_reconciliacao_exclusoes.sql                ║
# ║  CP excluído no Omie vira CANCELADO atestado SÓ com prova; título real nunca.  ║
# ║  Nunca DELETE: a linha fica, com excluido_omie_em e registro da linha original.║
# ║  Rode: bash db/test-fin-cp-reconciliacao.sh > /tmp/t.log 2>&1                  ║
# ║                                                                                ║
# ║   X exclusão (marca → candidato → prova → CANCELADO + registro, sem DELETE)    ║
# ║   V o Omie volta a listar: o upsert regrava o status e o ciclo limpa as marcas ║
# ║   D deslize se cura · R retry do MESMO ciclo não vira candidato                ║
# ║   P observação positiva no ciclo vence a prova · N/S não-marcado e fechado     ║
# ║   F emissão em período FECHADO não muda · C corrida (FOR UPDATE + guardas)     ║
# ║   T teto só sobre ausentes RECENTES; acervo velho passa · K falha no registro  ║
# ║   desfaz o UPDATE · I isolamento por empresa · A ACL/argumentos                ║
# ║  FALSIFICAÇÃO na MESMA invocação com controle verde antes e depois; cada       ║
# ║  sabotagem tem de reprovar O SEU invariante (rótulo exigido).                  ║
# ╚════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5488}"
SLUG="fin-cp-reconciliacao"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C PGTZ=UTC

# shellcheck disable=SC1091  # o gate roda sem -x; o helper e versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

TMPD="$(dirname "$DATA")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA -q "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

echo "═══ setup PG17 :$PORT ═══"

# Forma de PROD medida via psql-ro em 2026-11-29: PK uuid, UNIQUE(company, omie_codigo_lancamento), status
# default 'ABERTO', updated_at default now() SEM trigger de updated_at; os dois triggers de prod (audit e period
# lock) pulam service_role — o stub do lock reproduz isso e BARRA o resto. fin_fechamentos com (company, ano, mes,
# status, aprovado_em), a forma que o fin_period_lock_trigger lê.
P -q <<'SQL'
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon')          THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role')  THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END $$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
CREATE TABLE public.fin_contas_pagar (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL CHECK (company = ANY (ARRAY['oben','colacor','colacor_sc'])),
  omie_codigo_lancamento bigint NOT NULL,
  omie_codigo_cliente_fornecedor bigint,
  status_titulo text DEFAULT 'ABERTO',
  data_emissao date,
  valor_documento numeric,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now(),
  UNIQUE (company, omie_codigo_lancamento)
);
CREATE TABLE public.fin_fechamentos (company text, ano int, mes int, status text, aprovado_em timestamptz);
GRANT ALL ON public.fin_contas_pagar TO service_role, authenticated, anon;
GRANT SELECT ON public.fin_fechamentos TO service_role;
CREATE FUNCTION public.lock_stub() RETURNS trigger LANGUAGE plpgsql AS $f$
BEGIN
  IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;
  RAISE EXCEPTION 'PERIOD_LOCKED: stub (role=%)', auth.role();
END $f$;
CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_contas_pagar
  FOR EACH ROW EXECUTE FUNCTION public.lock_stub();
SQL

MIG="$REPO_ROOT/supabase/migrations/20261129190000_fin_cp_reconciliacao_exclusoes.sql"
P -q -f "$MIG"
if P -q -f "$MIG" >/dev/null 2>&1; then ok "L0 migration aplica 2× (idempotente)"; else bad "L0 migration NÃO re-aplica"; fi

# ── helpers (sempre como service_role, que é quem chama na edge) ──
SR="SET test.role='service_role'; SET ROLE service_role;"
T1="2026-11-29 08:00:00+00"; T2="2026-11-29 14:00:00+00"; T3="2026-11-29 16:00:00+00"; T4="2026-11-29 17:00:00+00"
VELHO="2026-11-29 01:00:00+00"     # vistos DEPOIS do corte fixo da migration (2026-11-29 00:00): contam no teto
ACERVO="2026-08-01 00:00:00+00"    # parados antes do corte: acervo, NÃO conta no teto
reset() { P -q -c "SET test.role='service_role'; TRUNCATE public.fin_contas_pagar_excluidos_omie, public.fin_fechamentos; DELETE FROM public.fin_contas_pagar;"; }
# tit <empresa> <codigo> <status> [updated_at] [emissao]
tit() { P -q -c "SET test.role='service_role'; INSERT INTO public.fin_contas_pagar(company,omie_codigo_lancamento,omie_codigo_cliente_fornecedor,status_titulo,data_emissao,updated_at) VALUES ('$1',$2,900,'$3','${5:-2026-10-01}','${4:-$VELHO}');"; }
semeia_oben() { reset; for c in 1 2 3 4 5 6 7 8 9 10; do tit oben "$c" 'A VENCER'; done; }
# ve <empresa> <t0> <códigos vistos "1,2,3"> — o sync regravou esses no ciclo que começou em t0 (upsert = updated_at > t0)
ve() { P -q -c "SET test.role='service_role'; UPDATE public.fin_contas_pagar SET updated_at = '$2'::timestamptz + interval '1 minute' WHERE company='$1' AND omie_codigo_lancamento = ANY ('{$3}'::bigint[]);"; }
# marcar <empresa> <t0> → jsonb ou "ERRO:<msg>"
marcar() { { P -tA -q -c "$SR SELECT public.fin_cp_marcar_ausentes('$1','$2'::timestamptz);" 2>&1 || true; } | sed -n 's/.*ERROR:  *\(.*\)/ERRO:\1/p; /^{/p'; }
# ciclo <empresa> <t0> <vistos> → ve + marcar
ciclo() { ve "$1" "$2" "$3"; marcar "$1" "$2"; }
confirmar() { { P -tA -q -c "$SR SELECT public.fin_cp_marcar_excluidos_confirmados('$1','$2'::jsonb,'$3'::timestamptz);" 2>&1 || true; } | sed -n 's/.*ERROR:  *\(.*\)/ERRO:\1/p; /^{/p'; }
EV='{"fornecedor":900,"emissao_de":null,"emissao_ate":null,"total_de_registros":0}'
conf() { local out="[" sep=""; for c in "$@"; do out="$out$sep{\"codigo\":$c,\"evidencia\":$EV}"; sep=","; done; echo "$out]"; }
status() { Pq -c "SET test.role='service_role'; SELECT coalesce(status_titulo,'NULL') FROM public.fin_contas_pagar WHERE company='$1' AND omie_codigo_lancamento=$2;"; }
existe() { Pq -c "SET test.role='service_role'; SELECT count(*) FROM public.fin_contas_pagar WHERE company='$1' AND omie_codigo_lancamento=$2;"; }
marca()  { Pq -c "SET test.role='service_role'; SELECT coalesce(ausente_omie_desde::text,'NULL') FROM public.fin_contas_pagar WHERE company='$1' AND omie_codigo_lancamento=$2;"; }
excl()   { Pq -c "SET test.role='service_role'; SELECT (excluido_omie_em IS NOT NULL)::text FROM public.fin_contas_pagar WHERE company='$1' AND omie_codigo_lancamento=$2;"; }
reg()    { Pq -c "SELECT count(*) FROM public.fin_contas_pagar_excluidos_omie WHERE company='$1' AND omie_codigo_lancamento=$2;"; }
campo()  { printf '%s' "$1" | sed -n "s/.*\"$2\": *\([0-9]*\).*/\1/p"; }
cands()  { printf '%s' "$1" | grep -o '"codigo": *[0-9]*' | sed 's/.*: *//' | paste -sd, -; }
SEM7="1,2,3,4,5,6,8,9,10"

cenarios() {
  echo "── X exclusão (7 some de 2 ciclos; a edge prova; vira CANCELADO atestado, sem DELETE) ──"
  semeia_oben
  r=$(ciclo oben "$T1" "$SEM7")
  eq "X1 ciclo1 marca 1" "$(campo "$r" marcados)" "1"
  eq "X2 ciclo1 não devolve candidato (ausência de 1 ciclo não basta)" "$(cands "$r")" ""
  eq "X3 marca = início do ciclo1" "$(marca oben 7)" "2026-11-29 08:00:00+00"
  r=$(ciclo oben "$T2" "$SEM7")
  eq "X4 ciclo2 devolve o candidato" "$(cands "$r")" "7"
  eq "X5 marcar NUNCA muda status" "$(status oben 7)" "A VENCER"
  local ua; ua=$(Pq -c "SET test.role='service_role'; SELECT updated_at::text FROM public.fin_contas_pagar WHERE company='oben' AND omie_codigo_lancamento=7;")
  r=$(confirmar oben "$(conf 7)" "$T2")
  eq "X6 prova → marca 1" "$(campo "$r" marcados)" "1"
  eq "X7 status atestado CANCELADO" "$(status oben 7)" "CANCELADO"
  eq "X8 linha NÃO apagada" "$(existe oben 7)" "1"
  eq "X9 excluido_omie_em preenchido" "$(excl oben 7)" "true"
  eq "X10 registro com status anterior, linha e evidência" \
    "$(Pq -c "SELECT (status_anterior='A VENCER' AND linha->>'id' = cp_id::text AND evidencia->>'total_de_registros'='0')::text FROM public.fin_contas_pagar_excluidos_omie WHERE omie_codigo_lancamento=7;")" "true"
  eq "X11 updated_at intocado (senão o ciclo seguinte o leria como visto)" \
    "$(Pq -c "SET test.role='service_role'; SELECT updated_at::text FROM public.fin_contas_pagar WHERE company='oben' AND omie_codigo_lancamento=7;")" "$ua"
  eq "X12 os outros 9 seguem A VENCER" "$(Pq -c "SET test.role='service_role'; SELECT count(*) FROM public.fin_contas_pagar WHERE company='oben' AND status_titulo='A VENCER';")" "9"
  r=$(ciclo oben "$T3" "$SEM7")
  eq "X13 ciclo3 (7 segue fora do Omie) mantém o atestado" "$(excl oben 7)" "true"

  echo "── V o Omie volta a listar o 7 (upsert regrava status A VENCER) ──"
  P -q -c "SET test.role='service_role'; UPDATE public.fin_contas_pagar SET status_titulo='A VENCER', updated_at='2026-11-29 17:01:00+00' WHERE company='oben' AND omie_codigo_lancamento=7;"
  r=$(ciclo oben "$T4" "1,2,3,4,5,6,7,8,9,10")
  eq "V1 ciclo limpa excluido_omie_em do revisto" "$(excl oben 7)" "false"
  eq "V2 e a marca de ausência" "$(marca oben 7)" "NULL"
  eq "V3 registro histórico fica" "$(reg oben 7)" "1"

  echo "── D deslize (4 some só no ciclo1) ──"
  semeia_oben
  ciclo oben "$T1" "1,2,3,5,6,7,8,9,10" >/dev/null
  r=$(ciclo oben "$T2" "1,2,3,4,5,6,7,8,9,10")
  eq "D1 ciclo2 limpou a marca" "$(marca oben 4)" "NULL"
  eq "D2 ciclo2 sem candidato" "$(cands "$r")" ""

  echo "── R retry do MESMO ciclo (mesmo início) ──"
  semeia_oben
  ciclo oben "$T1" "1,2,3,4,5,6,7,8,9" >/dev/null
  r=$(marcar oben "$T1")
  eq "R1 retry com o mesmo início não vira candidato" "$(cands "$r")" ""
  r=$(confirmar oben "$(conf 10)" "$T1")
  eq "R2 confirmar no mesmo início da marca não muda" "$(status oben 10)" "A VENCER"

  echo "── P observação positiva neste ciclo vence a prova ──"
  semeia_oben
  ciclo oben "$T1" "$SEM7" >/dev/null
  ciclo oben "$T2" "$SEM7" >/dev/null
  P -q -c "SET test.role='service_role'; UPDATE public.fin_contas_pagar SET updated_at='2026-11-29 14:21:00+00' WHERE company='oben' AND omie_codigo_lancamento=7;"
  r=$(confirmar oben "$(conf 7)" "$T2")
  eq "P1 regravado no ciclo não muda" "$(status oben 7)" "A VENCER"
  eq "P1b regravado no ciclo não ganha registro" "$(reg oben 7)" "0"

  echo "── C corrida: writer regrava o candidato com a transação ABERTA durante o C3 ──"
  semeia_oben
  ciclo oben "$T1" "$SEM7" >/dev/null
  ciclo oben "$T2" "$SEM7" >/dev/null
  P -q -c "SET test.role='service_role'; BEGIN; UPDATE public.fin_contas_pagar SET updated_at='2026-11-29 14:21:00+00' WHERE company='oben' AND omie_codigo_lancamento=7; SELECT pg_sleep(2); COMMIT;" >/dev/null 2>&1 &
  local wpid=$! emvoo=0
  for _ in $(seq 1 50); do
    if [ "$(Pq -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event='PgSleep'")" = "1" ]; then emvoo=1; break; fi
    sleep 0.1
  done
  eq "C0 writer em voo (linha travada) antes do C3" "$emvoo" "1"
  r=$(confirmar oben "$(conf 7)" "$T2")
  wait "$wpid" || true
  eq "C1 regravado em transação concorrente não muda" "$(status oben 7)" "A VENCER"
  eq "C1b sem registro do regravado" "$(reg oben 7)" "0"
  case "$r" in
    *ERRO*) bad "C2 C3 esperou o writer e saiu limpo — veio [$r]" ;;
    *) eq "C2 C3 esperou o writer e saiu limpo (marcados)" "$(campo "$r" marcados)" "0" ;;
  esac

  echo "── N/S não-marcado e fechado não mudam, mesmo com 'prova' ──"
  semeia_oben
  r=$(confirmar oben "$(conf 5)" "$T2")
  eq "N1 sem marca: não muda" "$(status oben 5)" "A VENCER"
  ciclo oben "$T1" "1,2,3,4,5,6,7,8,9" >/dev/null
  P -q -c "SET test.role='service_role'; UPDATE public.fin_contas_pagar SET status_titulo='PAGO' WHERE omie_codigo_lancamento=10;"
  r=$(confirmar oben "$(conf 10)" "$T2")
  eq "S1 pago: não muda" "$(status oben 10)" "PAGO"

  echo "── F emissão em período FECHADO não muda (service_role pula o lock; a guarda é da função) ──"
  semeia_oben
  P -q -c "INSERT INTO public.fin_fechamentos VALUES ('oben',2026,10,'fechado',now()), ('oben',2026,11,'aberto',NULL), ('colacor',2026,12,'fechado',now());"
  ciclo oben "$T1" "$SEM7" >/dev/null
  r=$(ciclo oben "$T2" "$SEM7")
  eq "F0 fechado não volta como candidato (não gasta prova)" "$(cands "$r")" ""
  eq "F0b e é contado" "$(campo "$r" bloqueados_fechamento)" "1"
  r=$(confirmar oben "$(conf 7)" "$T2")
  eq "F1 emissão 2026-10-01 com out/26 fechado: não muda" "$(status oben 7)" "A VENCER"
  eq "F2 contado como bloqueado" "$(campo "$r" bloqueados_fechamento)" "1"
  P -q -c "TRUNCATE public.fin_fechamentos; INSERT INTO public.fin_fechamentos VALUES ('oben',2026,9,'fechado',now()), ('oben',2026,10,'fechado',NULL);"
  r=$(confirmar oben "$(conf 7)" "$T2")
  eq "F3 fechado só até set/26 (out sem aprovação): muda" "$(status oben 7)" "CANCELADO"

  echo "── T teto (só ausentes RECENTES contam) ──"
  semeia_oben
  r=$(ciclo oben "$T1" "1,2,3,4")
  case "$r" in *TETO*) ok "T1 RAISE com TETO (6 recentes > max(5,1))";; *) bad "T1 esperava TETO, veio [$r]";; esac
  eq "T2 nada marcado" "$(Pq -c "SET test.role='service_role'; SELECT count(*) FROM public.fin_contas_pagar WHERE ausente_omie_desde IS NOT NULL;")" "0"
  r=$(marcar oben "$T1")
  case "$r" in *TETO*) ok "T2b retry do teto segue barrando";; *) bad "T2b esperava TETO, veio [$r]";; esac
  r=$(marcar oben "$T4")
  case "$r" in *TETO*) ok "T4 ciclos depois, os mesmos ausentes seguem barrando (corte fixo, não janela)";; *) bad "T4 esperava TETO, veio [$r]";; esac
  reset; for c in 1 2 3 4 5 6 7 8 9 10; do tit oben "$c" 'A VENCER' "$ACERVO"; done
  r=$(ciclo oben "$T1" "1,2,3")
  eq "T3 acervo velho (7 parados há meses) passa e marca" "$(campo "$r" marcados)" "7"

  echo "── K falha no registro desfaz o UPDATE ──"
  semeia_oben
  ciclo oben "$T1" "$SEM7" >/dev/null
  ciclo oben "$T2" "$SEM7" >/dev/null
  P -q -c "REVOKE INSERT ON public.fin_contas_pagar_excluidos_omie FROM service_role;"
  r=$(confirmar oben "$(conf 7)" "$T2")
  P -q -c "GRANT INSERT ON public.fin_contas_pagar_excluidos_omie TO service_role;"
  case "$r" in ERRO:*) ok "K1 confirmar lança sem registro";; *) bad "K1 esperava erro, veio [$r]";; esac
  eq "K2 título continua A VENCER" "$(status oben 7)" "A VENCER"

  echo "── I isolamento por empresa ──"
  semeia_oben; tit colacor 7 'ATRASADO'
  ciclo oben "$T1" "$SEM7" >/dev/null
  ciclo oben "$T2" "$SEM7" >/dev/null
  confirmar oben "$(conf 7)" "$T2" >/dev/null
  eq "I1 o código 7 da colacor não é tocado" "$(status colacor 7)" "ATRASADO"
  eq "I2 nem marcado" "$(marca colacor 7)" "NULL"
}

cenarios_acl() {
  echo "── A ACL e argumentos ──"
  local fm="public.fin_cp_marcar_ausentes(text,timestamptz)" fe="public.fin_cp_marcar_excluidos_confirmados(text,jsonb,timestamptz)" e
  eq "A1 anon sem EXECUTE (2 funções)" "$(Pq -c "SELECT has_function_privilege('anon','$fm','EXECUTE')::text||has_function_privilege('anon','$fe','EXECUTE')::text;")" "falsefalse"
  eq "A2 authenticated sem EXECUTE (2)" "$(Pq -c "SELECT has_function_privilege('authenticated','$fm','EXECUTE')::text||has_function_privilege('authenticated','$fe','EXECUTE')::text;")" "falsefalse"
  eq "A3 service_role com EXECUTE (2)" "$(Pq -c "SELECT has_function_privilege('service_role','$fm','EXECUTE')::text||has_function_privilege('service_role','$fe','EXECUTE')::text;")" "truetrue"
  e=$(P -tA -q -c "SET ROLE authenticated; SELECT public.fin_cp_marcar_excluidos_confirmados('oben','[]',now());" 2>&1 || true)
  case "$e" in *"permission denied"*) ok "A4 authenticated barrado na execução";; *) bad "A4 veio [$e]";; esac
  e=$(P -tA -q -c "$SR SELECT public.fin_cp_marcar_ausentes('oben',NULL);" 2>&1 || true)
  case "$e" in *"argumento ausente"*) ok "A5 início NULL lança (ausente ≠ agora)";; *) bad "A5 veio [$e]";; esac
  e=$(P -tA -q -c "$SR SELECT public.fin_cp_marcar_ausentes('oben',now() + interval '1 hour');" 2>&1 || true)
  case "$e" in *"no futuro"*) ok "A6 início no futuro lança";; *) bad "A6 veio [$e]";; esac
  e=$(confirmar oben '[{"codigo":"7","evidencia":{}}]' "$T2"; confirmar oben '[{"codigo":7}]' "$T2")
  eq "A7 código não-numérico / sem evidência → recusa (2×)" "$(printf '%s\n' "$e" | grep -c 'sem codigo')" "2"
  e=$(P -tA -q -c "SET test.role='authenticated'; UPDATE public.fin_contas_pagar SET status_titulo='X';" 2>&1 || true)
  case "$e" in *PERIOD_LOCKED*) ok "A8 controle do stub: fora do service_role o lock barra";; *) bad "A8 veio [$e]";; esac
}

echo "═══ CONTROLE (migration real) ═══"
cenarios; cenarios_acl
CONTROLE_FAIL=$FAIL

# ── FALSIFICAÇÃO: cada sabotagem re-aplica as funções a partir de uma CÓPIA da migration (o arquivo do repo
# nunca é tocado) e exige que o assert DO SEU invariante (rótulo) reprove; depois a real volta. ──
sabota() {   # sabota <rótulo-exigido> <âncora> <substituto> [<âncora> <substituto> …]
  local rotulo="$1" cop="$TMPD/sabotada.sql" saida
  shift
  python3 -I - "$MIG" "$cop" "$@" <<'PY'
import sys
src, dst, *pares = sys.argv[1:]
s = open(src).read()
for old, new in zip(pares[::2], pares[1::2]):
    if old.startswith("TODAS:"):   # mesma regra repetida em 2 funções: sabota todas as cópias
        old = old[len("TODAS:"):]
        if s.count(old) < 2:
            sys.exit(f"ANCORA TODAS com menos de 2 ({s.count(old)}): {old!r}")
        s = s.replace(old, new)
        continue
    if s.count(old) != 1:
        sys.exit(f"ANCORA NAO UNICA ({s.count(old)}): {old!r}")
    s = s.replace(old, new)
open(dst, "w").write(s.split("DO $post$")[0])
PY
  P -q -f "$cop"
  local antes_pass=$PASS antes_fail=$FAIL
  saida=$(cenarios 2>&1 || true)
  PASS=$antes_pass; FAIL=$antes_fail
  [ -n "${PROVA_VERBOSE:-}" ] && printf '%s\n' "$saida" | sed "s/^/    [sab $rotulo] /" >&2
  if grep -q "❌ $rotulo" <<<"$saida"; then ok "FALS [$rotulo] reprova com a sabotagem"; else bad "FALS [$rotulo] ficou VERDE com a sabotagem — a prova não morde"; fi
  P -q -f "$MIG" >/dev/null
}

echo "═══ FALSIFICAÇÃO ═══"
if [ "$CONTROLE_FAIL" -ne 0 ]; then
  bad "controle vermelho — falsificação abortada (sabotar sem controle verde é teatro)"
else
  # X2: candidato exige marca de ciclo ANTERIOR.
  sabota "X2" "     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;

  RETURN" "     AND p.ausente_omie_desde <= p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;

  RETURN"
  # P1 tem DUAS camadas (guarda no SELECT travado e no UPDATE + contagem que reprova divergência).
  sabota "P1" "       AND p.updated_at < p_inicio_ciclo
       FOR UPDATE OF p" "       FOR UPDATE OF p" \
    "     AND p.updated_at < p_inicio_ciclo;
  GET DIAGNOSTICS v_marcados" "     ;
  GET DIAGNOSTICS v_marcados" \
    "  IF v_marcados <> coalesce(array_length(v_ids, 1), 0) THEN" "  IF false THEN"
  # Corrida, uma camada por vez: sem a trava o C3 deixa de sair limpo (C2); sem a trava E sem as guardas, muda (C1).
  sabota "C2" "       FOR UPDATE OF p
  )" "  )"
  sabota "C1" "       FOR UPDATE OF p
  )" "  )" \
    "   WHERE p.id = ANY (v_ids)
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;" "   WHERE p.id = ANY (v_ids);" \
    "  IF v_marcados <> coalesce(array_length(v_ids, 1), 0) THEN" "  IF false THEN"
  # N1: a guarda de marca no SELECT travado, no UPDATE, e o NOT NULL do registro (coalesce).
  sabota "N1" "       AND p.ausente_omie_desde < p_inicio_ciclo
       AND p.updated_at" "       AND p.updated_at" \
    "   WHERE p.id = ANY (v_ids)
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
     AND p.ausente_omie_desde < p_inicio_ciclo" "   WHERE p.id = ANY (v_ids)
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')" \
    "p.status_titulo, to_jsonb(p), p.ausente_omie_desde, v.evid" "p.status_titulo, to_jsonb(p), coalesce(p.ausente_omie_desde, p_inicio_ciclo), v.evid"
  sabota "T1" "IF v_recentes > v_teto THEN" "IF false THEN"
  sabota "T3" "count(*) FILTER (WHERE p.updated_at < p_inicio_ciclo AND p.updated_at >= c_corte)," "count(*) FILTER (WHERE p.updated_at < p_inicio_ciclo),"
  # T4: a janela móvel de antes (3 dias) — ausentes envelhecidos sairiam do teto sozinhos.
  sabota "T4" "AND p.updated_at >= c_corte)," "AND p.updated_at >= p_inicio_ciclo - interval '3 hours'),"
  sabota "F0" "FILTER (WHERE NOT (v_fechado IS NOT NULL AND p.data_emissao IS NOT NULL AND p.data_emissao <= v_fechado))" "FILTER (WHERE true)"
  # S1: a guarda de status ABERTO tem duas camadas (SELECT travado e UPDATE) — as duas saem juntas.
  sabota "S1" "     WHERE p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
       AND p.ausente_omie_desde < p_inicio_ciclo
       AND p.updated_at < p_inicio_ciclo
       FOR UPDATE OF p" "     WHERE p.ausente_omie_desde < p_inicio_ciclo
       AND p.updated_at < p_inicio_ciclo
       FOR UPDATE OF p" \
    "   WHERE p.id = ANY (v_ids)
     AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE', 'PAGTO PARCIAL', 'PARCIAL', 'ABERTO', 'VENCIDO')
     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;" "   WHERE p.id = ANY (v_ids)
     AND p.ausente_omie_desde < p_inicio_ciclo
     AND p.updated_at < p_inicio_ciclo;"
  sabota "F1" "(v_fechado IS NOT NULL AND p.data_emissao IS NOT NULL AND p.data_emissao <= v_fechado) AS fechado" "false AS fechado"
  sabota "F3" "TODAS:WHERE f.company = p_company AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL" "WHERE f.company = p_company"
  sabota "X10" "    JOIN public.fin_contas_pagar p ON p.id = v.id;" "    JOIN public.fin_contas_pagar p ON p.id = v.id WHERE false;"
  sabota "V1" "     SET ausente_omie_desde = NULL, excluido_omie_em = NULL" "     SET ausente_omie_desde = NULL"
  sabota "X11" "     SET status_titulo = 'CANCELADO', excluido_omie_em = now()" "     SET status_titulo = 'CANCELADO', excluido_omie_em = now(), updated_at = now()"
  echo "═══ CONTROLE de novo (real re-aplicada) ═══"
  antes=$FAIL; cenarios > "$TMPD/final.log" 2>&1
  if [ "$FAIL" -eq "$antes" ]; then ok "controle pós-falsificação verde"; else grep '❌' "$TMPD/final.log" || true; bad "controle pós-falsificação VERMELHO"; fi
fi

echo "═══ resultado: $PASS ok · $FAIL falha(s) ═══"
echo "RESULTADO: $PASS ok / $FAIL fail"   # formato que o db/roda-nucleo-ci.sh extrai
[ "$FAIL" -eq 0 ] && echo "PROVA_FIN_CP_RECONCILIACAO_OK"
[ "$FAIL" -eq 0 ]
