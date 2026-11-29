#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — db/2026-11-29-fin-movimentos-ausentes-omie.sql                  ║
# ║  Movimento que o Omie deixou de devolver: 1ª falta marca, 2ª falta seguida    ║
# ║  arquiva e remove; conciliação retém; ciclo suspeito não mexe em nada.        ║
# ║      bash db/test-fin-movimentos-ausentes-omie.sh > /tmp/t.log 2>&1; echo $?  ║
# ║      LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-ausentes-omie.sh          ║
# ║  Falsificação na MESMA invocação: CONTROLE (script real) tem de ficar verde   ║
# ║  e cada sabotagem (espelho em tmpdir, sem o bloco $post$) vermelha no assert. ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
# Fixtures (oben; ciclo T1 = 2026-11-29 10:00Z; janela 2026-09-01..2026-11-29):
#   m1 vista              m2 não vista, nunca faltou ⇒ 1ª falta     m3 já faltava ⇒ arquiva e remove
#   m4 já faltava + conciliada ⇒ retida      m5 vista mas marcada ⇒ revive
#   m6 fora da janela, já faltava ⇒ intocada  m7 colacor, já faltava ⇒ intocada
#   m8 marcada DENTRO deste ciclo (ausente ≥ T1) ⇒ não remove   m9..m12 vistas (universo 10, vistas 6)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5469}"
SLUG="movimentos-ausentes"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

SCRIPT="$REPO_ROOT/db/2026-11-29-fin-movimentos-ausentes-omie.sql"
[ -f "$SCRIPT" ] || { echo "script ausente: $SCRIPT"; exit 2; }

DB=""
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

STAFF='00000000-0000-0000-0000-0000000000a1'
ALHEIO='00000000-0000-0000-0000-0000000000b2'

preparar() {
  DB="$1"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
  P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
-- Espelha o Supabase: objeto novo em public nasce com GRANT para anon/authenticated.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
CREATE TABLE public.user_roles (user_id uuid, role text);
CREATE TABLE public.fin_permissoes (user_id uuid, pode_ver_todas_empresas boolean, empresas text[]);
-- Corpo de PROD (pg_get_functiondef, psql-ro 2026-11-28).
CREATE FUNCTION public.fin_user_can_access(check_company text DEFAULT NULL::text) RETURNS boolean
  LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $f$
DECLARE v_perm RECORD;
BEGIN
  IF EXISTS (SELECT 1 FROM user_roles WHERE user_id = auth.uid() AND role IN ('master','employee')) THEN
    RETURN true;
  END IF;
  SELECT * INTO v_perm FROM fin_permissoes WHERE user_id = auth.uid();
  IF v_perm IS NULL THEN RETURN false; END IF;
  IF check_company IS NULL THEN RETURN true; END IF;
  RETURN v_perm.pode_ver_todas_empresas OR check_company = ANY(v_perm.empresas);
END; $f$;
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov text NOT NULL, omie_ncodcc bigint,
  data_movimento date NOT NULL, valor numeric, natureza text, categoria_descricao text,
  created_at timestamptz DEFAULT now(), updated_at timestamptz,
  UNIQUE (company, omie_ncodmov));
CREATE TABLE public.fin_conciliacao (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mov_id uuid REFERENCES public.fin_movimentacoes(id));
CREATE TABLE public.fin_sync_cursor (company text, resource text, next_page int, updated_at timestamptz NOT NULL DEFAULT now(),
  backfill_desde date, PRIMARY KEY (company, resource));
CREATE TABLE public.fin_fechamentos (company text, ano int, mes int, status text, aprovado_em timestamptz);
INSERT INTO public.fin_fechamentos VALUES ('colacor_sc', 2026, 9, 'fechado', '2026-10-05'), ('colacor_sc', 2026, 10, 'aberto', null);
INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-0000000000a1', 'employee');
SQL
}

semear() {
  P -q <<'SQL'
-- updated_at: vista ⇔ ≥ T1 (2026-11-29 10:00Z)
INSERT INTO public.fin_movimentacoes (id, company, omie_ncodmov, data_movimento, valor, natureza, categoria_descricao, updated_at, ausente_omie_desde) VALUES
 ('00000000-0000-0000-0000-000000000001','oben','m1','2026-10-05',10,'BAXR','CONTA_CORRENTE_REC','2026-11-29 10:30Z',null),
 ('00000000-0000-0000-0000-000000000002','oben','m2','2026-10-06',20,'BAXP','CONTA_CORRENTE_PAG','2026-11-27 10:00Z',null),
 ('00000000-0000-0000-0000-000000000003','oben','m3','2026-09-30',26524.62,'BAXP','CONTA_CORRENTE_PAG','2026-10-23 10:00Z','2026-11-28 10:00Z'),
 ('00000000-0000-0000-0000-000000000004','oben','m4','2026-09-15',40,'BAXR','CONTA_CORRENTE_REC','2026-10-23 10:00Z','2026-11-28 10:00Z'),
 ('00000000-0000-0000-0000-000000000005','oben','m5','2026-10-07',50,'BAXR','CONTA_CORRENTE_REC','2026-11-29 10:40Z','2026-11-28 10:00Z'),
 ('00000000-0000-0000-0000-000000000006','oben','m6','2026-08-15',60,'BAXR','CONTA_CORRENTE_REC','2026-10-23 10:00Z','2026-11-28 10:00Z'),
 ('00000000-0000-0000-0000-000000000007','colacor','m7','2026-10-08',70,'BAXR','CONTA_CORRENTE_REC','2026-10-23 10:00Z','2026-11-28 10:00Z'),
 ('00000000-0000-0000-0000-000000000008','oben','m8','2026-10-09',80,'BAXR','CONTA_CORRENTE_REC','2026-10-23 10:00Z','2026-11-29 10:05Z'),
 ('00000000-0000-0000-0000-000000000009','oben','m9','2026-10-10',1,'BAXR','CONTA_CORRENTE_REC','2026-11-29 11:00Z',null),
 ('00000000-0000-0000-0000-00000000000a','oben','m10','2026-10-11',1,'BAXR','CONTA_CORRENTE_REC','2026-11-29 11:00Z',null),
 ('00000000-0000-0000-0000-00000000000b','oben','m11','2026-10-12',1,'BAXR','CONTA_CORRENTE_REC','2026-11-29 11:00Z',null),
 ('00000000-0000-0000-0000-00000000000c','oben','m12','2026-10-13',1,'BAXR','CONTA_CORRENTE_REC','2026-11-29 11:00Z',null);
INSERT INTO public.fin_conciliacao (mov_id) VALUES ('00000000-0000-0000-0000-000000000004');
-- Cenário do TETO (colacor_sc): 25 candidatas a remoção + 25 vistas ⇒ universo 50, teto max(20, 1) = 20.
-- As 3 marcadas há mais tempo são de setembro (mês FECHADO e aprovado) ⇒ removidas_periodo_fechado = 3.
INSERT INTO public.fin_movimentacoes (id, company, omie_ncodmov, data_movimento, valor, natureza, categoria_descricao, updated_at, ausente_omie_desde)
SELECT gen_random_uuid(), 'colacor_sc', 'c' || g, CASE WHEN g <= 3 THEN date '2026-09-20' ELSE date '2026-10-20' END, 1, 'BAXR',
       'CONTA_CORRENTE_REC', '2026-10-23 10:00Z', timestamptz '2026-11-20 10:00Z' + g * interval '1 minute'
  FROM generate_series(1, 25) g;
INSERT INTO public.fin_movimentacoes (id, company, omie_ncodmov, data_movimento, valor, natureza, categoria_descricao, updated_at)
SELECT gen_random_uuid(), 'colacor_sc', 'v' || g, date '2026-10-21', 1, 'BAXR', 'CONTA_CORRENTE_REC', '2026-11-29 11:00Z'
  FROM generate_series(1, 25) g;
SQL
}

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
CHAMAR="SET ROLE service_role; SELECT public.fin_movimentacoes_marcar_ausencia('oben', '2026-11-29 10:00Z', '2026-09-01', '2026-11-29')"
existe() { Pq -q -c "SELECT count(*) FROM public.fin_movimentacoes WHERE omie_ncodmov = '$1'"; }
marca()  { Pq -q -c "SELECT CASE WHEN ausente_omie_desde IS NULL THEN 'nula' ELSE 'marcada' END FROM public.fin_movimentacoes WHERE omie_ncodmov = '$1'"; }

negado() {  # negado <id> <papel> <uid|-> <sql> <sqlstate-nome>: passa só com a SQLSTATE esperada
  local r
  r="$(P -tA 2>&1 <<SQL || true
SET request.jwt.claim.sub = '${3/-/}';
SET ROLE $2;
DO \$\$ BEGIN
  $4;
  RAISE NOTICE 'SENTINELA_${1}_EXECUTOU';
EXCEPTION WHEN $5 THEN RAISE NOTICE 'SENTINELA_${1}_NEGADO';
END \$\$;
SQL
)"
  case "$r" in *"SENTINELA_${1}_NEGADO"*) ok "$1 $2 barrado ($5)";; *) bad "$1 $2 não foi barrado ou erro inesperado: $r";; esac
}

asserts() {
  semear
  # A8: ciclo suspeito (ninguém visto depois de T2) não mexe em nada — dentro de transação desfeita
  local susp
  susp="$(Pq -q -c "BEGIN; SET LOCAL ROLE service_role; SELECT (public.fin_movimentacoes_marcar_ausencia('oben', '2026-11-29 12:00Z', '2026-09-01', '2026-11-29'))->>'motivo' || ':' || (SELECT count(*) FROM public.fin_movimentacoes WHERE company = 'oben' AND ausente_omie_desde IS NOT NULL) || ':' || (SELECT count(*) FROM public.fin_movimentacoes WHERE company = 'oben'); ROLLBACK;" | grep ':' || true)"
  eq "A8 ciclo que viu < 50% não marca nem remove" "$susp" "ciclo_suspeito:5:11"

  local res
  res="$(Pq -q -c "$CHAMAR" 2>/dev/null | tail -n 1 || true)"
  [ -n "$res" ] || res='{}' 
  eq "A7 contrato e contagens" "$(Pq -q -c "SELECT r->>'contrato', r->>'marcou', r->>'universo', r->>'vistas', r->>'primeira_falta', r->>'removidas', r->>'revividas', r->>'retidas_conciliacao' FROM (SELECT '$res'::jsonb r) z" | tr '|' ' ')" \
     "ausencia-v1 true 10 6 1 1 1 1"
  eq "A1 já faltava ⇒ removida do espelho" "$(existe m3)" "0"
  eq "A1b arquivada com o valor e o ciclo" "$(Pq -q -c "SELECT valor || '|' || natureza || '|' || (ciclo_iniciado_em = '2026-11-29 10:00Z') || '|' || (ausente_omie_desde = '2026-11-28 10:00Z') FROM public.fin_movimentacoes_ausentes WHERE omie_ncodmov = 'm3'")" "26524.62|BAXP|true|true"
  eq "A1c restaurável a partir do arquivo" "$(Pq -q -c "BEGIN; INSERT INTO public.fin_movimentacoes SELECT (jsonb_populate_record(NULL::public.fin_movimentacoes, linha)).* FROM public.fin_movimentacoes_ausentes WHERE omie_ncodmov = 'm3'; SELECT valor || '|' || data_movimento FROM public.fin_movimentacoes WHERE omie_ncodmov = 'm3'; ROLLBACK;" | grep '|' || true)" "26524.62|2026-09-30"
  eq "A2 1ª falta: fica e é marcada" "$(existe m2):$(marca m2)" "1:marcada"
  # A3 exige a chamada CONCLUÍDA (a FK da conciliação abortaria tudo) e a linha retida
  eq "A3 conciliada: retida (fica) e contada" "$(existe m4):$(Pq -q -c "SELECT coalesce(('$res'::jsonb)->>'retidas_conciliacao', 'sem_resultado')" 2>/dev/null || echo sem_resultado)" "1:1"
  eq "A4 vista: marca desfeita" "$(marca m5)" "nula"
  eq "A5 fora da janela: intocada" "$(existe m6):$(marca m6)" "1:marcada"
  eq "A5b outras empresas: intocadas pela chamada da oben" "$(existe m7):$(marca m7):$(Pq -q -c "SELECT count(*) FROM public.fin_movimentacoes WHERE company = 'colacor_sc'")" "1:marcada:50"
  eq "A6 marcada dentro do próprio ciclo: não remove" "$(existe m8)" "1"
  eq "A6b vista: fica sem marca" "$(existe m1):$(marca m1)" "1:nula"
  eq "A9 rodar de novo o mesmo ciclo não remove mais nada" "$(Pq -q -c "$CHAMAR" | tail -n 1 | grep -o '"removidas": [0-9]*')" '"removidas": 0'

  local rt
  rt="$(Pq -q -c "SET ROLE service_role; SELECT r->>'removidas', r->>'teto_remocao', r->>'pendentes_remocao', r->>'removidas_periodo_fechado', r->>'fechado_ate' FROM (SELECT public.fin_movimentacoes_marcar_ausencia('colacor_sc', '2026-11-29 10:00Z', '2026-09-01', '2026-11-29') r) z" 2>/dev/null | tail -n 1 | tr '|' ' ' || true)"
  eq "A12 teto: remove no máximo max(20, 2%) e conta o resto" "$(echo "$rt" | cut -d' ' -f1-3)" "20 20 5"
  eq "A12b ficam no espelho as 5 marcadas mais recentes" "$(Pq -q -c "SELECT string_agg(omie_ncodmov, ',' ORDER BY omie_ncodmov) FROM public.fin_movimentacoes WHERE company = 'colacor_sc' AND omie_ncodmov LIKE 'c%'")" "c21,c22,c23,c24,c25"
  eq "A13 remoção em mês fechado contada à parte" "$(echo "$rt" | cut -d' ' -f4-5)" "3 2026-09-30"
  negado A10 service_role - "PERFORM public.fin_movimentacoes_marcar_ausencia(NULL, now(), '2026-09-01', '2026-11-29')" null_value_not_allowed
  negado A11 service_role - "PERFORM public.fin_movimentacoes_marcar_ausencia('oben', now(), '2026-11-29', '2026-09-01')" invalid_parameter_value
  negado R1 authenticated "$STAFF" "PERFORM public.fin_movimentacoes_marcar_ausencia('oben', now(), '2026-09-01', '2026-11-29')" insufficient_privilege
  negado R1b anon - "PERFORM public.fin_movimentacoes_marcar_ausencia('oben', now(), '2026-09-01', '2026-11-29')" insufficient_privilege
  # R3 por privilégio (a RLS também daria 42501 no INSERT — assert por SQLSTATE não separaria as camadas)
  eq "R3 authenticated sem INSERT/DELETE no arquivo" "$(Pq -q -c "SELECT has_table_privilege('authenticated', 'public.fin_movimentacoes_ausentes', 'INSERT') OR has_table_privilege('authenticated', 'public.fin_movimentacoes_ausentes', 'DELETE')")" "f"
  eq "R2 staff lê o arquivo" "$(Pq -q -c "SET request.jwt.claim.sub = '$STAFF'; SET ROLE authenticated; SELECT count(*) FROM public.fin_movimentacoes_ausentes WHERE company = 'oben'" | tail -n 1)" "1"
  eq "R2b sem permissão não lê o arquivo" "$(Pq -q -c "SET request.jwt.claim.sub = '$ALHEIO'; SET ROLE authenticated; SELECT count(*) FROM public.fin_movimentacoes_ausentes" | tail -n 1)" "0"
}

suite() {  # suite <nome-db> <arquivo.sql> → FAIL desta suíte em $FAIL_SUITE
  local antes=$FAIL
  preparar "$1"
  if ! P -q -f "$2" > "$TMP/$1.apply.log" 2>&1; then
    bad "apply de $(basename "$2") falhou: $(tail -c 400 "$TMP/$1.apply.log")"
  else
    asserts
  fi
  FAIL_SUITE=$((FAIL - antes))
}

echo "═══ CONTROLE: script real (com a postcondição) ═══"
suite controle "$SCRIPT"
[ "$FAIL_SUITE" = "0" ] || { echo "❌ CONTROLE VERMELHO — falsificação não roda sobre base vermelha"; echo "RESULTADO: $PASS ok / $FAIL fail"; exit 1; }
echo "✅ controle verde ($PASS asserts)"
eq "P1 reaplicar é idempotente" "$(P -q -f "$SCRIPT" >/dev/null 2>&1 && echo ok)" "ok"

# ── FALSIFICAÇÃO: espelho sem o bloco $post$ (cada sabotagem prova o ASSERT, não a postcondição) ──
sem_post() { awk '/^DO \$post\$/{exit} {print}' "$SCRIPT"; }
sabotar() {  # sabotar <nome> <sed-expr> <assert esperado vermelho>
  local f="$TMP/sab-$1.sql"
  sem_post | sed -e "$2" > "$f"
  if cmp -s "$f" <(sem_post); then echo "  ❌ sabotagem $1 não alterou o script (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
  local pass0=$PASS fail0=$FAIL
  echo "═══ SABOTAGEM $1 (espera vermelho em $3) ═══"
  suite "sab_$1" "$f" > "$TMP/sab-$1.log" 2>&1 || true
  if grep -q "❌ $3" "$TMP/sab-$1.log"; then
    PASS=$pass0; FAIL=$fail0; ok "falsificação $1 → $3 ficou VERMELHO"
  else
    PASS=$pass0; FAIL=$fail0; bad "falsificação $1 → $3 seguiu VERDE (assert sem dente)"; sed -n '1,40p' "$TMP/sab-$1.log"
  fi
}
sabotar guarda      's/v_vistas \* 2 < v_universo/false/' "A8 "
sabotar mesmo_ciclo 's/AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em/AND m.ausente_omie_desde IS NOT NULL/g' "A6 "
sabotar conciliacao 's/AND NOT EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id)/AND true/' "A3 "
sabotar janela      's/WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate/WHERE m.company = p_company/g' "A5 "
sabotar empresa     's/WHERE m.company = p_company AND m.data_movimento/WHERE m.data_movimento/g' "A5b"
sabotar revive      's/SET ausente_omie_desde = NULL$/SET ausente_omie_desde = ausente_omie_desde/' "A4 "
sabotar arquivo     "s/a.ausente_omie_desde, p_ciclo_iniciado_em, to_jsonb(a)/a.ausente_omie_desde, p_ciclo_iniciado_em, '{}'::jsonb/" "A1c"
sabotar primeira    's/SET ausente_omie_desde = now()/SET ausente_omie_desde = NULL/' "A2 "
sabotar rls         's/FOR SELECT TO authenticated USING (public.fin_user_can_access(company));/FOR SELECT TO authenticated USING (true);/' "R2b"
sabotar revoke      's/^REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) FROM authenticated;/SELECT 1;/' "R1 "
sabotar teto        's/     LIMIT v_teto$/     LIMIT NULL/' "A12 "
sabotar ordem_teto  's/     ORDER BY m.ausente_omie_desde, m.id$/     ORDER BY m.ausente_omie_desde DESC, m.id/' "A12b"
sabotar fechado     's/count(\*) FILTER (WHERE v_fechado_ate IS NOT NULL AND a.data_movimento <= v_fechado_ate)/count(*) FILTER (WHERE false)/' "A13 "
sabotar escrita     's/^REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fin_movimentacoes_ausentes FROM authenticated, anon;/SELECT 1;/' "R3 "

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
