#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — 20261204155654_v_titulo_baixas_foto_vigente                      ║
# ║      bash db/test-v-titulo-baixas-foto-vigente.sh > logs/t.log 2>&1; echo $?   ║
# ║  LOCALE=pt_BR.UTF-8 bash db/test-v-titulo-baixas-foto-vigente.sh  (2º ambiente)║
# ╚══════════════════════════════════════════════════════════════════════════════╝
# O DISTINCT ON da ótica do título passa de `valor DESC` (a foto antiga MAIOR vencia) para a foto
# VIGENTE (`updated_at DESC NULLS LAST, created_at DESC NULLS LAST, id DESC`), na view e nas 3
# cópias com guarda de md5. A prova:
#   - parte da fixture VERBATIM da PROD (db/fixtures/v-titulo-baixas-prod-2026-12-04.sql) e
#     confere os 5 md5 de lá, então o PRE e as guardas são exercitados de verdade;
#   - ANTES da migration a view velha devolve a foto antiga maior (o defeito reproduzido);
#   - DEPOIS: corrigido para menos (CR e CP) devolve o vigente; controles: corrigido para mais,
#     foto única, só a data mudou, conta corrente pura, foto vigente com valor 0 (ausente ≠ zero:
#     vence a mais recente COM valor, nunca 0) e as cópias iguais às views;
#   - controle verde na MESMA invocação + 1 sabotagem por camada sobre CÓPIA da migration.
# Asserções ASCII, caixa fixa, sem -i.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5493}"
SLUG="v-titulo-baixas-foto-vigente"
TMPD="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMPD/data"
LOC="${LOCALE:-C}"
export LC_ALL="$LOC" LANG="$LOC"
MIG="$REPO_ROOT/supabase/migrations/20261204155654_v_titulo_baixas_foto_vigente.sql"
FIXTURE="$REPO_ROOT/db/fixtures/v-titulo-baixas-prod-2026-12-04.sql"

# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMPD/pg.log" -w start >/dev/null
P()  { "$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

FALHAS=0
PASS=0
ok()    { PASS=$((PASS + 1)); echo "OK   $1"; }
falha() { echo "FAIL $1"; FALHAS=$((FALHAS + 1)); }

preparar_banco() {
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists prove
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
  P -f "$REPO_ROOT/db/stubs-supabase.sql"
  P <<'SQL'
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL, omie_codigo_lancamento bigint, tipo text, data_movimento date,
  valor numeric NOT NULL, categoria_descricao text,
  created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now());
CREATE TABLE public.fin_contas_receber (
  company text, omie_codigo_lancamento bigint, data_emissao date, status_titulo text,
  UNIQUE (company, omie_codigo_lancamento));
CREATE TABLE public.fin_contas_pagar (
  company text, omie_codigo_lancamento bigint, data_emissao date, status_titulo text,
  UNIQUE (company, omie_codigo_lancamento));
-- Como no Supabase: tabelas legíveis pelo service_role, e o default privilege que dá EXECUTE de
-- toda função nova a anon/authenticated/service_role.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO service_role;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
SQL
  P -f "$FIXTURE"
  P <<'SQL'
-- `updated_at` = o instante em que o sync VIU a foto. 'v' = velha (vista antes), 'n' = nova.
INSERT INTO fin_contas_receber VALUES
  ('a', 1, '2026-07-01', 'RECEBIDO'),   -- corrigido para MENOS: 957 (velha) -> 478.50 (vigente)
  ('a', 2, '2026-07-01', 'RECEBIDO'),   -- corrigido para MAIS: 100 (velha) -> 150 (vigente)
  ('a', 3, '2026-07-01', 'LIQUIDADO'),  -- foto unica
  ('a', 4, '2026-07-01', 'RECEBIDO'),   -- so a data mudou: 240 em 07-03 (velha) -> 240 em 06-12
  ('a', 5, '2026-07-01', 'RECEBIDO'),   -- so conta corrente: 2 movimentos somam
  ('a', 6, '2026-07-01', 'RECEBIDO'),   -- vigente com valor 0 (ausente): vence a mais recente COM valor
  ('a', 7, '2026-07-01', 'RECEBIDO'),   -- empate em updated_at: created_at mais recente vence (120)
  ('a', 8, '2026-07-01', 'RECEBIDO'),   -- updated_at NULL perde (NULLS LAST): vence 90, nao 500
  ('a', 11, '2026-07-01', 'RECEBIDO'),  -- empate em updated_at e created_at: id DESC (ff.. = 10)
  ('b', 1, '2026-07-01', 'RECEBIDO');   -- MESMO cod em outra empresa: foto unica 80
INSERT INTO fin_contas_pagar VALUES
  ('a', 9, '2026-07-01', 'PAGO'),       -- CP corrigido para MENOS: 2508.36 em 08-10 -> 2432.15 em 08-08
  ('a', 10, '2026-07-01', 'PAGO');      -- CP foto unica (da peso ao PMP: a ordem velha muda o PMP)
INSERT INTO fin_movimentacoes (company, omie_codigo_lancamento, tipo, data_movimento, valor, categoria_descricao, updated_at) VALUES
  ('a', 1, 'E', '2026-07-29', 957.00,  'CONTA_A_RECEBER',    '2026-08-01'),
  ('a', 1, 'E', '2026-08-24', 478.50,  'CONTA_A_RECEBER',    '2026-09-01'),
  ('a', 1, 'E', '2026-08-25', 478.50,  'CONTA_CORRENTE_REC', '2026-09-01'),
  ('a', 2, 'E', '2026-07-10', 100.00,  'CONTA_A_RECEBER',    '2026-08-01'),
  ('a', 2, 'E', '2026-07-20', 150.00,  'CONTA_A_RECEBER',    '2026-09-01'),
  ('a', 3, 'E', '2026-07-15', 300.00,  'CONTA_A_RECEBER',    '2026-09-01'),
  ('a', 4, 'E', '2026-07-03', 240.00,  'CONTA_A_RECEBER',    '2026-08-01'),
  ('a', 4, 'E', '2026-06-12', 240.00,  'CONTA_A_RECEBER',    '2026-09-01'),
  ('a', 5, 'E', '2026-07-15', 50.00,   'CONTA_CORRENTE_REC', '2026-08-01'),
  ('a', 5, 'E', '2026-07-20', 70.00,   'CONTA_CORRENTE_REC', '2026-09-01'),
  ('a', 6, 'E', '2026-07-05', 999.00,  'CONTA_A_RECEBER',    '2026-07-01'),
  ('a', 6, 'E', '2026-07-08', 200.00,  'CONTA_A_RECEBER',    '2026-08-01'),
  ('a', 6, 'E', '2026-07-09', 0,       'CONTA_A_RECEBER',    '2026-09-01'),
  ('b', 1, 'E', '2026-07-12', 80.00,   'CONTA_A_RECEBER',    '2026-09-01'),
  ('a', 9, 'S', '2026-08-10', 2508.36, 'CONTA_A_PAGAR',      '2026-08-12'),
  ('a', 9, 'S', '2026-08-08', 2432.15, 'CONTA_A_PAGAR',      '2026-09-01'),
  ('a', 10, 'S', '2026-08-20', 1000.00, 'CONTA_A_PAGAR',     '2026-09-01'),
  ('a', 8, 'E', '2026-07-21', 500.00,  'CONTA_A_RECEBER',    NULL),
  ('a', 8, 'E', '2026-07-22', 90.00,   'CONTA_A_RECEBER',    '2026-08-01');
INSERT INTO fin_movimentacoes (id, company, omie_codigo_lancamento, tipo, data_movimento, valor, categoria_descricao, created_at, updated_at) VALUES
  (gen_random_uuid(), 'a', 7, 'E', '2026-07-16', 150.00, 'CONTA_A_RECEBER', '2026-08-01', '2026-09-01'),
  (gen_random_uuid(), 'a', 7, 'E', '2026-07-17', 120.00, 'CONTA_A_RECEBER', '2026-08-15', '2026-09-01'),
  ('00000000-0000-0000-0000-000000000000', 'a', 11, 'E', '2026-07-18', 20.00, 'CONTA_A_RECEBER', '2026-08-01', '2026-09-01'),
  ('ffffffff-ffff-ffff-ffff-ffffffffffff', 'a', 11, 'E', '2026-07-19', 10.00, 'CONTA_A_RECEBER', '2026-08-01', '2026-09-01');
SQL
}

# -1: uma transação, como o executor do db:aplicar (é ele que dá sentido ao SET LOCAL).
aplicar() { P -1 -f "$1" >"$TMPD/apply.log" 2>&1; }

linha() { # $1 company $2 tipo $3 cod → "valor|data|n|origem"
  Pq -c "SELECT valor_baixado::numeric(15,2) || '|' || data_baixa_final || '|' || n_movimentos || '|' || origem_baixa
           FROM v_titulo_baixas WHERE company = '$1' AND tipo = '$2' AND omie_codigo_lancamento = $3"
}
espera() { # $1 nome $2 obtido $3 esperado
  if [ "$2" = "$3" ]; then ok "$1"; else falha "$1: obtido [$2] esperado [$3]"; fi
}

MD5S="SELECT md5(pg_get_viewdef('public.v_titulo_baixas'::regclass, true)) || ' '
          || md5(pg_get_viewdef('public.v_capital_giro_prazos'::regclass, true)) || ' '
          || (SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc
               WHERE proname IN ('fin_titulo_baixas_cr_mapa', 'fin_titulo_baixas_cp_mapa', 'fin_capital_giro_prazos_empresa'))"
MD5_PROD="57e98392e33a254d924927f8e07dea5f 795031892dfb09f69f166648affec5d7 42c8fb4e718af5302403516f16558b93 c938022763a321e2b1309f3930727067 c5ff122a6bca696c5bfbd53f697e7dc0"
MD5_NOVO="f2245803867082eada25395cd9deeb7b 795031892dfb09f69f166648affec5d7 2359506b69f95e6cd11be5a27a4d2c69 bc08bb7b99dc5bfd5906d1c93febed1d 8fe1828c988ff6a64ea39e93ff537486"

# ── CONTROLE (verde obrigatório) ────────────────────────────────────────────────
preparar_banco
espera "fixture local tem os 5 md5 da PROD" "$(Pq -c "$MD5S")" "$MD5_PROD"
# O defeito reproduzido: a view velha devolve a foto ANTIGA maior.
espera "ANTES: CR corrigido para menos devolve a foto antiga (957)" "$(linha a CR 1)" "957.00|2026-07-29|1|titulo"
espera "ANTES: CP corrigido para menos devolve a foto antiga (2508.36)" "$(linha a CP 9)" "2508.36|2026-08-10|1|titulo"
espera "ANTES: updated_at NULL e o maior valor venciam (500)" "$(linha a CR 8)" "500.00|2026-07-21|1|titulo"

if aplicar "$MIG" && grep -q "POSCONDICAO_OK" "$TMPD/apply.log"; then ok "migration aplica (TRAVA, PRE, P1-P6)"; else falha "migration nao aplicou"; cat "$TMPD/apply.log"; fi
if aplicar "$MIG" && grep -q "POSCONDICAO_OK" "$TMPD/apply.log"; then ok "migration idempotente (2a aplicacao)"; else falha "2a aplicacao falhou"; cat "$TMPD/apply.log"; fi
espera "depois: os 5 md5 sao os desta migration" "$(Pq -c "$MD5S")" "$MD5_NOVO"
espera "view segue security_invoker=on" "$(Pq -c "SELECT array_to_string(reloptions, ',') FROM pg_class WHERE oid = 'public.v_titulo_baixas'::regclass")" "security_invoker=on"

espera "CR corrigido para menos: vigente 478.50" "$(linha a CR 1)" "478.50|2026-08-24|1|titulo"
espera "CP corrigido para menos: vigente 2432.15" "$(linha a CP 9)" "2432.15|2026-08-08|1|titulo"
espera "empate em updated_at: created_at mais recente (120)" "$(linha a CR 7)" "120.00|2026-07-17|1|titulo"
espera "updated_at NULL perde (NULLS LAST): 90" "$(linha a CR 8)" "90.00|2026-07-22|1|titulo"
espera "empate total: id DESC (10)" "$(linha a CR 11)" "10.00|2026-07-19|1|titulo"
espera "controle corrigido para mais: vigente 150" "$(linha a CR 2)" "150.00|2026-07-20|1|titulo"
espera "controle foto unica" "$(linha a CR 3)" "300.00|2026-07-15|1|titulo"
espera "controle so a data mudou: data vigente" "$(linha a CR 4)" "240.00|2026-06-12|1|titulo"
espera "controle conta corrente pura soma os 2" "$(linha a CR 5)" "120.00|2026-07-20|2|conta_corrente"
espera "ausente nao e zero: vigente com valor 0 cede a mais recente com valor (200)" "$(linha a CR 6)" "200.00|2026-07-08|1|titulo"
espera "mesmo cod em outra empresa nao vaza" "$(linha b CR 1)" "80.00|2026-07-12|1|titulo"
espera "cr_mapa da empresa a: datas vigentes" "$(Pq -c "SELECT public.fin_titulo_baixas_cr_mapa('a')::text")" \
  '{"pares": [[1, "2026-08-24"], [2, "2026-07-20"], [3, "2026-07-15"], [4, "2026-06-12"], [5, "2026-07-20"], [6, "2026-07-08"], [7, "2026-07-17"], [8, "2026-07-22"], [11, "2026-07-19"]], "total": 9}'
espera "cp_mapa da empresa a" "$(Pq -c "SELECT public.fin_titulo_baixas_cp_mapa('a')::text")" '{"pares": [[9, "2026-08-08"], [10, "2026-08-20"]], "total": 2}'
espera "capital_giro_prazos_empresa igual a view (empresa a)" \
  "$(Pq -c "SELECT (j->>'pmr')::numeric = v.pmr AND (j->>'pmp')::numeric = v.pmp FROM public.fin_capital_giro_prazos_empresa('a') j, v_capital_giro_prazos v WHERE v.company = 'a'")" "t"
# SQLSTATE (não o texto, que o lc_messages traduz em pt_BR).
R="$(P -tA -v VERBOSITY=sqlstate -c "SET ROLE authenticated; SELECT public.fin_titulo_baixas_cr_mapa('a')" 2>&1 || true)"
case "$R" in *"42501"*) ok "authenticated sem EXECUTE (42501)";; *) falha "authenticated executou: $R";; esac
R="$(P -tA -c "SET ROLE service_role; SELECT jsonb_typeof(public.fin_capital_giro_prazos_empresa('a'))" 2>&1 || true)"
if [ "$R" = "object" ]; then ok "service_role executa a copia (guarda de md5 aceita a view nova)"; else falha "service_role: [$R]"; fi

# Deriva DEPOIS do apply: as cópias falham explícitas (P0001), não divergem em silêncio.
P <<'SQL'
ALTER VIEW public.v_titulo_baixas RENAME TO v_titulo_baixas_antiga;
CREATE VIEW public.v_titulo_baixas WITH (security_invoker = on) AS SELECT * FROM public.v_titulo_baixas_antiga;
SQL
R="$(P -tA -v VERBOSITY=sqlstate -c "SELECT public.fin_titulo_baixas_cr_mapa('a')" 2>&1 || true)"
case "$R" in *"P0001"*) ok "deriva pos-apply: copia falha explicita (P0001)";; *) falha "deriva pos-apply passou: $R";; esac

# View viva derivou ANTES (outra sessão mudou v_titulo_baixas): o PRE barra.
preparar_banco
P <<'SQL'
ALTER VIEW public.v_titulo_baixas RENAME TO v_titulo_baixas_antiga;
CREATE VIEW public.v_titulo_baixas WITH (security_invoker = on) AS SELECT * FROM public.v_titulo_baixas_antiga;
SQL
if aplicar "$MIG"; then falha "view derivada passou pelo PRE"; elif grep -q "PRE FALHOU: v_titulo_baixas" "$TMPD/apply.log"; then ok "view derivada barrada pelo PRE"; else falha "view derivada: motivo errado"; cat "$TMPD/apply.log"; fi

# ── SABOTAGENS (cada uma TEM de ficar vermelha, pelo motivo certo) ─────────────
# perl -0: a N-ésima ocorrência (1 = view, 2 = cr_mapa, 3 = cp_mapa, 4 = capital), sem GNU sed.
ORD_NOVA='base\.updated_at DESC NULLS LAST, base\.created_at DESC NULLS LAST, base\.id DESC'
ORD_VELHA='base.valor DESC, base.data_movimento DESC'
sabotar() { # $1 nome  $2 programa perl  $3 trecho esperado no erro
  local copia="$TMPD/sab.sql"
  perl -0pe "$2" "$MIG" >"$copia"
  if cmp -s "$copia" "$MIG"; then falha "sabotagem $1 nao alterou a copia"; return; fi
  preparar_banco
  if aplicar "$copia"; then falha "sabotagem $1 passou verde"; return; fi
  if grep -q "$3" "$TMPD/apply.log"; then ok "sabotagem $1 vermelha ($3)"; else falha "sabotagem $1 vermelha pelo motivo errado"; cat "$TMPD/apply.log"; fi
}
nth() { echo "my \$n=0; s/$ORD_NOVA/++\$n==$1 ? '$ORD_VELHA' : \$&/ge"; }
sabotar "view volta a valor DESC" "$(nth 1)" "P2 FALHOU"
sabotar "cr_mapa volta a valor DESC" "$(nth 2)" "P3 FALHOU: fin_titulo_baixas_cr_mapa"
sabotar "cp_mapa volta a valor DESC" "$(nth 3)" "P3 FALHOU: fin_titulo_baixas_cp_mapa"
sabotar "capital volta a valor DESC" "$(nth 4)" "P3 FALHOU: fin_capital_giro_prazos_empresa"
sabotar "view sem o WITH security_invoker" "s/CREATE OR REPLACE VIEW public.v_titulo_baixas WITH \(security_invoker = on\) AS/CREATE OR REPLACE VIEW public.v_titulo_baixas AS/" "P1 FALHOU"
sabotar "PRE com predecessor errado" "s/'57e98392e33a254d924927f8e07dea5f', 'f2245803867082eada25395cd9deeb7b'/'00000000000000000000000000000000', 'f2245803867082eada25395cd9deeb7b'/" "PRE FALHOU: v_titulo_baixas"
sabotar "service_role revogado" "s/^GRANT EXECUTE ON FUNCTION public.fin_titulo_baixas_cp_mapa\(text\) TO service_role;/REVOKE ALL ON FUNCTION public.fin_titulo_baixas_cp_mapa(text) FROM service_role;/m" "P3 FALHOU: service_role"
# Camadas sozinhas (a de cima desligada): P2 = md5/texto da view; P3 = md5 das cópias.
SEM_P2="s/RAISE EXCEPTION 'P2 FALHOU: v_titulo_baixas viva nao e a desta migration';/NULL;/; s/RAISE EXCEPTION 'P2 FALHOU: v_titulo_baixas ainda elege a foto por valor';/NULL;/"
SEM_P3="s/RAISE EXCEPTION 'P3 FALHOU: % viva nao e a desta migration', r\\.alvo;/NULL;/"
# P6 (a régua medida por fora da view) sozinha: a view volta a valor DESC.
sabotar "so P6: view volta a valor DESC" "$SEM_P2; $(nth 1)" "P6 FALHOU"
# Ausente ≠ zero: sem o `valor > 0` na view, a foto vigente de valor 0 venceria (título a/6).
sabotar "so P6: view sem o filtro valor > 0" "$SEM_P2; s/(CREATE OR REPLACE VIEW.*?) AND fin_movimentacoes\.valor > 0::numeric/\$1/s" "P6 FALHOU"
# P5 (cópia = view) sozinha: o cr_mapa volta a valor DESC com a P3 desligada.
sabotar "so P5: cr_mapa volta a valor DESC" "$SEM_P3; $(nth 2)" "P5 FALHOU: fin_titulo_baixas_cr_mapa/cp_mapa"
sabotar "so P5: cp_mapa volta a valor DESC" "$SEM_P3; $(nth 3)" "P5 FALHOU: fin_titulo_baixas_cr_mapa/cp_mapa"
sabotar "so P5: capital volta a valor DESC" "$SEM_P3; $(nth 4)" "P5 FALHOU: fin_capital_giro_prazos_empresa"
# P6 sem NULLS LAST na view: a foto de updated_at NULL (500) venceria.
sabotar "so P6: view sem NULLS LAST" "$SEM_P2; s/base\\.updated_at DESC NULLS LAST/base.updated_at DESC/" "P6 FALHOU: v_titulo_baixas devolve"
# P6 completude: a view suprime um título quitado de ótica título.
sabotar "so P6: view suprime titulo quitado" "$SEM_P2; s/WHERE base\\.origem = 'titulo'::text\\n/WHERE base.origem = 'titulo'::text AND base.cod <> 3\\n/" "P6 FALHOU: titulo quitado"
# P4 (a guarda de md5 da cópia, por execução) sozinha: o cr_mapa guarda o md5 da view velha.
sabotar "so P4: guarda do cr_mapa com md5 velho" "$SEM_P3; s/IS DISTINCT FROM 'f2245803867082eada25395cd9deeb7b' THEN\n    RAISE EXCEPTION 'fin_titulo_baixas_cr_mapa/IS DISTINCT FROM '57e98392e33a254d924927f8e07dea5f' THEN\n    RAISE EXCEPTION 'fin_titulo_baixas_cr_mapa/" "refaca a copia do ramo CR"

echo "---"
echo "PASS=$PASS FAIL=$FALHAS"
if [ "$FALHAS" -eq 0 ]; then echo "PROVA-V-TITULO-BAIXAS-FOTO-VIGENTE: TUDO VERDE"; exit 0; fi
echo "PROVA-V-TITULO-BAIXAS-FOTO-VIGENTE: $FALHAS FALHA(S)"; exit 1
