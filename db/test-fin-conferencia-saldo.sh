#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# ║  PROVA PG17 — db/2026-11-28-fin-conferencia-saldo.sql (item 7 da DRE)         ║
# ║  N1 Omie × espelho · N2 banco × Omie · tolerância R$ 0,01 · ausente ≠ zero.   ║
# ║      bash db/test-fin-conferencia-saldo.sh > /tmp/t.log 2>&1; echo "exit=$?"  ║
# ║      LC_ALL=pt_BR.UTF-8 bash db/test-fin-conferencia-saldo.sh  (2º idioma)    ║
# ║  Falsificação na MESMA invocação: CONTROLE (script real) tem de ficar verde   ║
# ║  e cada sabotagem (espelho em tmpdir, sem o bloco $post$) tem de ficar        ║
# ║  vermelha no assert que ela mira.                                             ║
# ╚═════════════════════════════════════════════════════════════════
# Fixtures inventadas (oben, out/2026 — mês fechado; 2099 = mês aberto). Uma conta por comportamento:
#   101 confere: baixa com 2 versões (vale a última), ótica CONTA_A_* duplicada, baixa cancelada,
#       MANR fora da lista, valor 0, baixa de novembro, EXTP e TRAR interna — todos tratados
#   102 sem leitura do fim do mês        103 inativa, espelho vazio (R$ 0 medido) ⇒ diverge
#   104 N2 confere (extrato aceito E conferido terminando em 31/10)
#   105 N2 sem_extrato (extrato aceito NÃO conferido)   106 diferença 0,01 ⇒ confere (≤ tolerância)
#   107 diferença 0,02 ⇒ diverge         108 leitura do dia 01/11 feita ANTES do fim do mês ⇒ sem_leitura
#   109 N2 diverge pelo saldo de referência manual
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5468}"
SLUG="conferencia-saldo"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

SCRIPT="$REPO_ROOT/db/2026-11-28-fin-conferencia-saldo.sql"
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
-- Como no Supabase: service_role atravessa a RLS (é o escritor único da tabela nova).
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
CREATE TABLE public.fin_contas_correntes (company text, omie_ncodcc bigint, descricao text, ativo boolean);
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, omie_ncodcc bigint, natureza text, valor numeric,
  omie_codigo_lancamento bigint, omie_ncodbaixa bigint, categoria_descricao text,
  data_credito_omie date, data_pagamento_omie date,
  created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now());
CREATE TABLE public.fin_contas_receber (company text, omie_codigo_lancamento bigint, status_titulo text);
CREATE TABLE public.fin_contas_pagar (company text, omie_codigo_lancamento bigint, status_titulo text);
CREATE TABLE public.banco_conta_omie (banco_conta_id uuid, company text, omie_ncodcc bigint);
CREATE TABLE public.banco_extrato_arquivo (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, banco_conta_id uuid, periodo_inicio date,
  periodo_fim date, saldo_final_centavos bigint, status text, conferido_em timestamptz);
CREATE TABLE public.banco_conta_ancora (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, banco_conta_id uuid, data date,
  saldo_final_dia_centavos bigint, registrado_em timestamptz DEFAULT now());
GRANT SELECT ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;

INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-0000000000a1', 'employee');
INSERT INTO public.fin_contas_correntes VALUES
  ('oben',101,'A confere',true), ('oben',102,'B sem leitura',true), ('oben',103,'C inativa',false),
  ('oben',104,'D banco confere',true), ('oben',105,'E banco sem conferir',true), ('oben',106,'F 0,01',true),
  ('oben',107,'G 0,02',true), ('oben',108,'H leitura cedo',true), ('oben',109,'I ancora',true),
  ('oben',110,'V1',true), ('oben',111,'V2',true), ('oben',112,'W1',true), ('oben',113,'W2 sem leitura',true),
  ('colacor',201,'outra empresa',true);
INSERT INTO public.fin_contas_receber VALUES ('oben', 9003, 'ATRASADO'), ('oben', 9001, 'RECEBIDO');
INSERT INTO public.fin_contas_pagar VALUES ('oben', 9020, 'ATRASADO');

-- 101: entradas 200 (vale a versão nova da baixa 1) + TRAR 25; saídas EXTP 50 ⇒ espelho +175
INSERT INTO public.fin_movimentacoes (company, omie_ncodcc, natureza, valor, omie_codigo_lancamento, omie_ncodbaixa,
       categoria_descricao, data_credito_omie, data_pagamento_omie, updated_at) VALUES
  ('oben',101,'BAXR',999.00,9001,1,'CONTA_CORRENTE_REC','2026-10-05',null,'2026-10-05'),
  ('oben',101,'BAXR',200.00,9001,1,'CONTA_CORRENTE_REC','2026-10-06',null,'2026-10-20'),
  ('oben',101,'BAXR',210.00,9001,1,'CONTA_A_RECEBER','2026-10-06',null,'2026-10-21'),
  ('oben',101,'BAXR',70.00,9003,3,'CONTA_CORRENTE_REC','2026-10-07',null,'2026-10-07'),
  ('oben',101,'MANR',30.00,9004,null,'CONTA_CORRENTE_REC','2026-10-08',null,'2026-10-08'),
  ('oben',101,'BAXR',0.00,9005,5,'CONTA_CORRENTE_REC','2026-10-09',null,'2026-10-09'),
  ('oben',101,'BAXR',44.00,9006,6,'CONTA_CORRENTE_REC','2026-11-02',null,'2026-11-02'),
  ('oben',101,'EXTP',50.00,9007,null,'CONTA_CORRENTE_PAG',null,'2026-10-10','2026-10-10'),
  ('oben',101,'TRAR',25.00,9008,null,'CONTA_CORRENTE_REC','2026-10-11',null,'2026-10-11'),
  -- BAXP de título a pagar que voltou a ATRASADO (baixa cancelada): fora
  ('oben',101,'BAXP',33.00,9020,20,'CONTA_CORRENTE_PAG','2026-10-13',null,'2026-10-13'),
  -- pago 31/10, creditado 01/11: vale o CRÉDITO (novembro), não o pagamento
  ('oben',101,'BAXR',12.00,9021,21,'CONTA_CORRENTE_REC','2026-11-01','2026-10-31','2026-11-01'),
  -- sem data nenhuma: não entra em mês algum (como na regra v1)
  ('oben',101,'EXTR',9.00,9022,null,'CONTA_CORRENTE_REC',null,null,'2026-10-15'),
  ('oben',104,'TRAP',25.00,9008,null,'CONTA_CORRENTE_PAG','2026-10-11',null,'2026-10-11'),
  ('oben',106,'BAXR',100.00,9010,10,'CONTA_CORRENTE_REC','2026-10-12',null,'2026-10-12'),
  ('oben',107,'BAXR',100.00,9011,11,'CONTA_CORRENTE_REC','2026-10-12',null,'2026-10-12');

-- Bancos: X (104, extrato conferido), Y (105, extrato só aceito), Z (109, saldo de referência manual)
INSERT INTO public.banco_conta_omie VALUES
  ('00000000-0000-0000-0000-00000000000a','oben',104),
  ('00000000-0000-0000-0000-00000000000b','oben',105),
  ('00000000-0000-0000-0000-00000000000c','oben',109),
  ('00000000-0000-0000-0000-00000000000d','oben',110), ('00000000-0000-0000-0000-00000000000d','oben',111),
  ('00000000-0000-0000-0000-00000000000e','oben',112), ('00000000-0000-0000-0000-00000000000e','oben',113);
INSERT INTO public.banco_extrato_arquivo (company, banco_conta_id, periodo_inicio, periodo_fim, saldo_final_centavos, status, conferido_em) VALUES
  ('oben','00000000-0000-0000-0000-00000000000a','2026-10-01','2026-10-31',97500,'aceito','2026-11-03'),
  ('oben','00000000-0000-0000-0000-00000000000a','2026-10-01','2026-10-20',11111,'aceito','2026-11-04'),
  ('oben','00000000-0000-0000-0000-00000000000b','2026-10-01','2026-10-31',50000,'aceito',null),
  ('oben','00000000-0000-0000-0000-00000000000d','2026-10-01','2026-10-31',50000,'aceito','2026-11-03'),
  ('oben','00000000-0000-0000-0000-00000000000e','2026-10-01','2026-10-31',10000,'aceito','2026-11-03');
INSERT INTO public.banco_conta_ancora (company, banco_conta_id, data, saldo_final_dia_centavos) VALUES
  ('oben','00000000-0000-0000-0000-00000000000c','2026-10-31',50000);
SQL
}

semear_leituras() {
  P -q <<'SQL'
SET ROLE service_role;
INSERT INTO public.fin_saldo_omie_leitura (company, omie_ncodcc, data, saldo_anterior, lido_em, versao_edge) VALUES
  ('oben',101,'2026-10-01',1000.00,'2026-11-28','t'), ('oben',101,'2026-11-01',1175.00,'2026-11-28','t'),
  ('oben',102,'2026-10-01',10.00,'2026-11-28','t'),
  ('oben',103,'2026-10-01',300.00,'2026-11-28','t'), ('oben',103,'2026-11-01',310.00,'2026-11-28','t'),
  ('oben',104,'2026-10-01',1000.00,'2026-11-28','t'), ('oben',104,'2026-11-01',975.00,'2026-11-28','t'),
  ('oben',105,'2026-10-01',0.00,'2026-11-28','t'),   ('oben',105,'2026-11-01',0.00,'2026-11-28','t'),
  ('oben',106,'2026-10-01',0.00,'2026-11-28','t'),   ('oben',106,'2026-11-01',100.01,'2026-11-28','t'),
  ('oben',107,'2026-10-01',0.00,'2026-11-28','t'),   ('oben',107,'2026-11-01',100.02,'2026-11-28','t'),
  ('oben',108,'2026-10-01',0.00,'2026-11-28','t'),   ('oben',108,'2026-11-01',0.00,'2026-10-31 15:00:00+00','t'),
  ('oben',109,'2026-10-01',400.00,'2026-11-28','t'), ('oben',109,'2026-11-01',400.00,'2026-11-28','t'),
  ('oben',110,'2026-10-01',300.00,'2026-11-28','t'), ('oben',110,'2026-11-01',300.00,'2026-11-28','t'),
  ('oben',111,'2026-10-01',200.00,'2026-11-28','t'), ('oben',111,'2026-11-01',200.00,'2026-11-28','t'),
  ('oben',112,'2026-10-01',100.00,'2026-11-28','t'), ('oben',112,'2026-11-01',100.00,'2026-11-28','t'),
  ('oben',113,'2026-10-01',0.00,'2026-11-28','t');
SQL
}

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
# C <ncodcc> <campo>: campo da conta no resultado de oben 2026-10 (como service_role)
C()   { Pq -q -c "SET ROLE service_role; SELECT x->>'$2' FROM jsonb_array_elements(public.fin_conferencia_saldo_mes('oben',2026,10)->'contas') x WHERE (x->>'omie_ncodcc')::bigint = $1"; }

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
  semear_leituras
  echo "── N1: Omie × espelho (oben 2026-10) ──"
  eq "A1 101 confere" "$(C 101 n1_estado)" "confere"
  eq "A1b 101 espelho = 200 (versão nova) + 25 (TRAR) − 50 (EXTP)" "$(C 101 variacao_espelho)" "175.00"
  eq "A1c 101 entradas sem ótica CONTA_A, sem cancelada, sem MANR/valor 0/novembro" "$(C 101 entradas_espelho)" "225.00"
  eq "A1d 101 diferença 0" "$(C 101 n1_diferenca)" "0.00"
  eq "A2 102 sem leitura do fim do mês" "$(C 102 n1_estado)" "sem_leitura"
  eq "A2b 102 saldo_fim NULL (nunca 0)" "$(C 102 saldo_fim)" ""
  eq "A2c 102 diferença NULL" "$(C 102 n1_diferenca)" ""
  eq "A3 103 inativa listada e diverge com espelho vazio" "$(C 103 n1_estado)" "diverge"
  eq "A3b 103 espelho sem linha = 0 medido" "$(C 103 linhas_espelho)" "0"
  eq "A4 104 TRAP interna entra (espelho −25)" "$(C 104 variacao_espelho)" "-25.00"
  eq "A4b 104 N1 confere" "$(C 104 n1_estado)" "confere"
  eq "A5 106 diferença 0,01 ⇒ confere (≤ tolerância)" "$(C 106 n1_estado)" "confere"
  eq "A6 107 diferença 0,02 ⇒ diverge" "$(C 107 n1_estado)" "diverge"
  eq "A6b 107 diferença 0.02" "$(C 107 n1_diferenca)" "0.02"
  eq "A7 108 leitura feita antes do fim do mês ⇒ sem_leitura" "$(C 108 n1_estado)" "sem_leitura"
  eq "A8 outra empresa fora" "$(Pq -q -c "SET ROLE service_role; SELECT jsonb_array_length(public.fin_conferencia_saldo_mes('oben',2026,10)->'contas')")" "13"
  eq "A8b tolerância no contrato" "$(Pq -q -c "SET ROLE service_role; SELECT public.fin_conferencia_saldo_mes('oben',2026,10)->>'tolerancia'")" "0.01"
  eq "A9 mês aberto ⇒ mes_aberto" "$(Pq -q -c "SET ROLE service_role; SELECT string_agg(DISTINCT x->>'n1_estado', ',') FROM jsonb_array_elements(public.fin_conferencia_saldo_mes('oben',2099,1)->'contas') x")" "mes_aberto"

  echo "── N2: banco × Omie ──"
  eq "B1 104 extrato conferido terminando em 31/10 ⇒ confere" "$(C 104 n2_estado)" "confere"
  eq "B1b 104 saldo do banco do arquivo que fecha o mês" "$(C 104 saldo_banco_fim)" "975.00"
  eq "B2 105 extrato só aceito ⇒ sem_extrato" "$(C 105 n2_estado)" "sem_extrato"
  eq "B2b 105 saldo do banco NULL (nunca 0)" "$(C 105 saldo_banco_fim)" ""
  eq "B3 109 saldo de referência manual ⇒ diverge" "$(C 109 n2_estado)" "diverge"
  eq "B3b 109 diferença Omie − banco" "$(C 109 n2_diferenca)" "-100.00"
  eq "B4 101 sem conta bancária ⇒ sem_vinculo" "$(C 101 n2_estado)" "sem_vinculo"
  eq "B5 banco com 2 contas Omie: compara a SOMA (300 + 200 = extrato 500)" "$(C 110 saldo_omie_fim_banco)" "500.00"
  eq "B5b … e confere" "$(C 111 n2_estado)" "confere"
  eq "B6 banco com uma conta Omie sem leitura ⇒ sem_leitura, nunca soma parcial" "$(C 112 n2_estado)" "sem_leitura"
  eq "B6b … soma NULL" "$(C 112 saldo_omie_fim_banco)" ""
  eq "B7 mês aberto também no N2" "$(Pq -q -c "SET ROLE service_role; SELECT string_agg(DISTINCT x->>'n2_estado', ',') FROM jsonb_array_elements(public.fin_conferencia_saldo_mes('oben',2099,1)->'contas') x")" "mes_aberto"

  echo "── Fronteira ──"
  eq "R1 staff lê as leituras" "$(Pq -q -c "SET request.jwt.claim.sub = '$STAFF'; SET ROLE authenticated; SELECT count(*) FROM public.fin_saldo_omie_leitura")" "24"
  eq "R2 usuário sem acesso financeiro não lê nenhuma" "$(Pq -q -c "SET request.jwt.claim.sub = '$ALHEIO'; SET ROLE authenticated; SELECT count(*) FROM public.fin_saldo_omie_leitura")" "0"
  eq "R2b … e a RPC devolve as contas sem saldo para ele" "$(Pq -q -c "SET request.jwt.claim.sub = '$ALHEIO'; SET ROLE authenticated; SELECT count(*) FROM jsonb_array_elements(public.fin_conferencia_saldo_mes('oben',2026,10)->'contas') x WHERE x->>'saldo_fim' IS NOT NULL")" "0"
  negado R3 authenticated "$STAFF" "INSERT INTO public.fin_saldo_omie_leitura (company, omie_ncodcc, data, saldo_anterior, versao_edge) VALUES ('oben',1,'2026-01-01',1,'x')" insufficient_privilege
  negado R4a anon - "PERFORM public.fin_conferencia_saldo_mes('oben', 2026, 10)" insufficient_privilege
  # a leitura acima também é barrada pela tabela (2ª camada); o REVOKE da função se prova pelo privilégio:
  eq "R4 anon sem EXECUTE na função" "$(Pq -c "SELECT has_function_privilege('anon','public.fin_conferencia_saldo_mes(text,integer,integer)','EXECUTE')")" "f"
  negado R5 service_role - "INSERT INTO public.fin_saldo_omie_leitura (company, omie_ncodcc, data, saldo_anterior, versao_edge) VALUES ('oben',1,'2026-01-01',NULL,'x')" not_null_violation
  negado R6 service_role - "PERFORM public.fin_conferencia_saldo_mes('oben', 2026, 13)" invalid_parameter_value
  negado R7 service_role - "PERFORM public.fin_conferencia_saldo_mes('outra', 2026, 10)" invalid_parameter_value
  eq "R8 staff executa a RPC" "$(Pq -q -c "SET request.jwt.claim.sub = '$STAFF'; SET ROLE authenticated; SELECT public.fin_conferencia_saldo_mes('oben',2026,10)->>'versao'")" "conferencia-saldo-v1"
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
sabotar tolerancia 's/abs(f.variacao_omie - f.variacao_espelho) <= v_tol/abs(f.variacao_omie - f.variacao_espelho) < v_tol/' "A5 "
sabotar dedup      's/SELECT DISTINCT ON (l.omie_codigo_lancamento, l.omie_ncodbaixa) l\.\*/SELECT l.*/; s/ORDER BY l.omie_codigo_lancamento, l.omie_ncodbaixa,/ORDER BY l.omie_codigo_lancamento, l.omie_ncodbaixa, l.id,/' "A1 "
sabotar cancelada  "s/AND r.status_titulo NOT IN ('RECEBIDO', 'PAGTO PARCIAL')/AND false/" "A1 "
sabotar otica      "s/AND m.categoria_descricao IN ('CONTA_CORRENTE_REC', 'CONTA_CORRENTE_PAG')/AND true/" "A1c"
sabotar natureza   "s/AND m.natureza IN ('BAXR', 'APBR', 'TRAR', 'EXTR', 'BAXP', 'APEP', 'TRAP', 'EXTP')/AND true/" "A1c"
sabotar leitura    "s/AND (l.lido_em AT TIME ZONE 'America\/Sao_Paulo')::date >= l.data/AND true/" "A7 "
sabotar conferido  's/AND a.status = .aceito. AND a.conferido_em IS NOT NULL/AND a.status = '"'"'aceito'"'"'/' "B2 "
sabotar fimdomes   's/AND a.periodo_fim = v_fim - 1 AND a.saldo_final_centavos IS NOT NULL/AND a.saldo_final_centavos IS NOT NULL/' "B1 "
sabotar ancora     's/WHERE k.banco_conta_id = bo.banco_conta_id AND k.data = v_fim - 1/WHERE false/' "B3 "
sabotar zero_fim   's/lf.saldo_anterior AS saldo_fim,/coalesce(lf.saldo_anterior, 0) AS saldo_fim,/' "A2 "
sabotar rls        's/FOR SELECT TO authenticated USING (public.fin_user_can_access(company));/FOR SELECT TO authenticated USING (true);/' "R2 "
sabotar anon       's/REVOKE ALL ON FUNCTION public.fin_conferencia_saldo_mes(text, integer, integer) FROM PUBLIC, anon;/SELECT 1;/' "R4 "
sabotar cancel_pag  "s/AND p.status_titulo NOT IN ('PAGO', 'PAGTO PARCIAL')/AND false/" "A1 "
sabotar data_ordem "s/COALESCE(m.data_credito_omie, m.data_pagamento_omie) AS data_efetiva/COALESCE(m.data_pagamento_omie, m.data_credito_omie) AS data_efetiva/" "A1 "
sabotar soma_banco 's/THEN sum(n.saldo_fim) END AS saldo_omie_fim/THEN max(n.saldo_fim) END AS saldo_omie_fim/' "B5 "
sabotar parcial    's/CASE WHEN bool_and(n.saldo_fim IS NOT NULL) THEN/CASE WHEN true THEN/' "B6 "
sabotar transfer   "s/AND m.natureza IN ('BAXR', 'APBR', 'TRAR', 'EXTR', 'BAXP', 'APEP', 'TRAP', 'EXTP')/AND m.natureza IN ('BAXR', 'APBR', 'EXTR', 'BAXP', 'APEP', 'EXTP')/" "A4 "

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
