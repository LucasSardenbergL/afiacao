#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — cobranca_regua_sombra (predicado pago fresco + plano em sombra)   ║
# ║      bash db/test-cobranca-regua-sombra.sh > /tmp/t.log 2>&1; echo "exit=$?"    ║
# ║  Migration REAL aplicada (2×: idempotência). Asserts positivos, negativos com   ║
# ║  SQLSTATE, RLS sob SET ROLE e sabotagens INLINE: cada uma reaplica a migration  ║
# ║  furada, exige o SEU vermelho e o CONTROLE verde na mesma invocação, e restaura.║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5471}"
SLUG="cobranca-regua-sombra"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

SAB="$(mktemp "/tmp/sab-${SLUG}.XXXXXX")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

P -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

MIG="$REPO_ROOT/supabase/migrations/20261212160000_cobranca_regua_sombra.sql"
CRON="$REPO_ROOT/supabase/migrations/20261212160100_cobranca_regua_sombra_cron.sql"

# ══ ZONA 1 — pré-requisitos (stubs das tabelas/funções que a migration LÊ) ══
P <<'SQL'
CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE public.t_gestao (uid uuid PRIMARY KEY);
CREATE FUNCTION private.pode_ver_carteira_completa(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS $f$ SELECT EXISTS (SELECT 1 FROM public.t_gestao g WHERE g.uid = _uid) $f$;
CREATE FUNCTION private.cobranca_operador_ativo(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS $f$ SELECT false $f$;
GRANT USAGE ON SCHEMA private TO authenticated, anon, service_role;
GRANT EXECUTE ON FUNCTION private.pode_ver_carteira_completa(uuid), private.cobranca_operador_ativo(uuid) TO authenticated;

CREATE TABLE public.fin_contas_receber (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, omie_codigo_lancamento bigint NOT NULL,
  omie_codigo_cliente bigint, data_emissao date, data_vencimento date, valor_documento numeric, saldo numeric,
  status_titulo text, ausente_omie_desde timestamptz, UNIQUE (company, omie_codigo_lancamento));
CREATE TABLE public.fin_movimentacoes (company text, omie_codigo_lancamento bigint, omie_ncodbaixa bigint, natureza text);
CREATE TABLE public.fin_sync_log (action text, status text, companies text[], completed_at timestamptz);
CREATE TABLE public.banco_conta (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, ativo boolean);
CREATE TABLE public.banco_extrato_linha (company text, banco_conta_id uuid, data date, sentido char(1), valor_centavos bigint);
CREATE TABLE public.cobranca_caso (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, omie_codigo_cliente bigint,
  estado text, fechado_em timestamptz);
CREATE TABLE public.cobranca_promessa (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), caso_id uuid, data_prometida date,
  substituida_em timestamptz);
CREATE FUNCTION public.t_hoje() RETURNS date LANGUAGE sql STABLE AS $f$ SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date $f$;
-- pg_cron stub: cron.schedule faz upsert por jobname (como o pg_cron ≥ 1.3).
CREATE SEQUENCE cron.jobid_seq;
CREATE FUNCTION cron.schedule(p_name text, p_sched text, p_cmd text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint; BEGIN
  DELETE FROM cron.job WHERE jobname = p_name;
  INSERT INTO cron.job (jobid, schedule, command, active, jobname) VALUES (nextval('cron.jobid_seq'), p_sched, p_cmd, true, p_name)
  RETURNING jobid INTO v; RETURN v; END $f$;
SQL

# ══ ZONA 2 — migration REAL, aplicada DUAS vezes (re-run idempotente) + cron ══
P -f "$MIG" 2>/dev/null
P -f "$MIG" 2>/dev/null
P -f "$CRON" 2>/dev/null
P -f "$CRON" 2>/dev/null
echo "migrations aplicadas (2× cada)"

# ══ ZONA 3 — mundo VERDE (colacor) ══
P <<'SQL'
UPDATE public.cobranca_regua_config SET baixa_automatica_desde = public.t_hoje() - 60 WHERE company = 'colacor';
INSERT INTO public.fin_sync_log VALUES
  ('sync_contas_receber', 'complete', ARRAY['colacor'], now() - interval '1 hour'),
  ('sync_movimentacoes',  'complete', ARRAY['colacor'], now() - interval '1 hour');
INSERT INTO public.banco_conta (id, company, ativo) VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'colacor', true);
-- crédito NÃO casável (1 centavo) mantém a cobertura do extrato fresca
INSERT INTO public.banco_extrato_linha VALUES ('colacor', 'aaaaaaaa-0000-0000-0000-000000000001', public.t_hoje(), 'C', 1);
-- T1 controle (cliente 100, D-3) e T2 (cliente 100, D+7)
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, saldo, status_titulo) VALUES
  ('colacor', 1, 100, public.t_hoje() - 10, public.t_hoje() + 3, 1000.00, 1000.00, 'A VENCER'),
  ('colacor', 2, 100, public.t_hoje() - 40, public.t_hoje() - 7, 777.77, 777.77, 'ATRASADO');
SQL

echo "── predicado: controle ──"
CTRL_SQL="SELECT public.cobranca_pago_fresco_motivos('colacor', 1)::text || '|' || public.cobranca_pago_fresco('colacor', 1)::text;"
eq "P0 controle T1 pago fresco" "$(Pq -c "$CTRL_SQL")" "{}|true"
eq "P0b controle T2 pago fresco" "$(Pq -c "SELECT public.cobranca_pago_fresco('colacor', 2)::text")" "true"

# branch <mutação SQL> <título> <motivo> → '1' se o motivo aparece e pago_fresco = false (em transação desfeita)
branch() {
  Pq <<SQL | tail -1
BEGIN;
$1
SELECT CASE WHEN '$3' = ANY (public.cobranca_pago_fresco_motivos('colacor', $2))
             AND public.cobranca_pago_fresco('colacor', $2) = false THEN 1 ELSE 0 END;
ROLLBACK;
SQL
}

declare -a BR_NOME BR_MUT BR_TIT BR_MOT
add() { BR_NOME+=("$1"); BR_MUT+=("$2"); BR_TIT+=("$3"); BR_MOT+=("$4"); }
add config_ausente      "DELETE FROM public.cobranca_regua_config WHERE company='colacor';" 1 config_ausente
add titulo_ausente      "SELECT 1;" 999 titulo_ausente
add ausente_omie        "UPDATE public.fin_contas_receber SET ausente_omie_desde=now() WHERE omie_codigo_lancamento=1;" 1 titulo_ausente_omie
add fechado             "UPDATE public.fin_contas_receber SET status_titulo='RECEBIDO' WHERE omie_codigo_lancamento=1;" 1 titulo_fechado
add parcial_status      "UPDATE public.fin_contas_receber SET status_titulo='PAGTO PARCIAL' WHERE omie_codigo_lancamento=1;" 1 pagamento_parcial
add parcial_saldo       "UPDATE public.fin_contas_receber SET saldo=400 WHERE omie_codigo_lancamento=1;" 1 pagamento_parcial
add status_ambiguo      "UPDATE public.fin_contas_receber SET status_titulo='ABERTO' WHERE omie_codigo_lancamento=1;" 1 status_ambiguo
add status_nulo         "UPDATE public.fin_contas_receber SET status_titulo=NULL WHERE omie_codigo_lancamento=1;" 1 status_ambiguo
add saldo_nulo          "UPDATE public.fin_contas_receber SET saldo=NULL WHERE omie_codigo_lancamento=1;" 1 saldo_invalido
add saldo_nan           "UPDATE public.fin_contas_receber SET saldo='NaN' WHERE omie_codigo_lancamento=1;" 1 saldo_invalido
add saldo_zero          "UPDATE public.fin_contas_receber SET saldo=0 WHERE omie_codigo_lancamento=1;" 1 saldo_invalido
add baixa_baxr          "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'BAXR');" 1 baixa_registrada
add baixa_ncod          "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,123,'VENR');" 1 baixa_registrada
add cr_velho            "UPDATE public.fin_sync_log SET completed_at=now()-interval '30 hours' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_outra_empresa    "UPDATE public.fin_sync_log SET companies=ARRAY['oben'] WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_incompleto       "UPDATE public.fin_sync_log SET status='running' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add mov_velhos          "UPDATE public.fin_sync_log SET completed_at=now()-interval '30 hours' WHERE action='sync_movimentacoes';" 1 movimentos_velhos
add baixa_manual        "UPDATE public.cobranca_regua_config SET baixa_automatica_desde=NULL WHERE company='colacor';" 1 baixa_manual
add emitido_antes       "UPDATE public.fin_contas_receber SET data_emissao=public.t_hoje()-90 WHERE omie_codigo_lancamento=1;" 1 baixa_manual
add sem_conta           "UPDATE public.banco_conta SET ativo=false;" 1 extrato_sem_conta
add extrato_velho       "UPDATE public.banco_extrato_linha SET data=public.t_hoje()-2;" 1 extrato_defasado
add conta_sem_linha     "INSERT INTO public.banco_conta (company, ativo) VALUES ('colacor', true);" 1 extrato_defasado
add webhook_perdido     "INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);" 1 liquidacao_candidata
add mesmo_valor_outro   "INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, saldo, status_titulo) VALUES ('colacor', 50, 900, public.t_hoje()-5, public.t_hoje()+3, 1000, 1000, 'A VENCER'); INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);" 1 liquidacao_candidata
add candidata_documento "UPDATE public.fin_contas_receber SET saldo=600 WHERE omie_codigo_lancamento=1; INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);" 1 liquidacao_candidata

echo "── predicado: cada ramo bloqueia (fail-closed) ──"
for i in "${!BR_NOME[@]}"; do
  eq "P-${BR_NOME[$i]}" "$(branch "${BR_MUT[$i]}" "${BR_TIT[$i]}" "${BR_MOT[$i]}")" "1"
done
# crédito ANTES da emissão não é candidato (precisão do casamento) e débito não é liquidação
eq "P-credito-antes-emissao nao bloqueia" "$(branch "INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-30,'C',100000);" 1 liquidacao_candidata)" "0"
eq "P-debito nao e liquidacao" "$(branch "INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje(),'D',100000);" 1 liquidacao_candidata)" "0"
eq "P-empresa sem config/sinais (oben) nao e fresco" "$(Pq -c "SELECT public.cobranca_pago_fresco('oben', 1)::text")" "false"

# ══ gerador ══
echo "── gerador ──"
P <<'SQL'
-- contas de conta-motivo e reivindicação (colacor)
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, saldo, status_titulo) VALUES
  ('colacor', 20, 200, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER'),   -- disputa
  ('colacor', 30, 300, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER'),   -- promessa vigente
  ('colacor', 40, 400, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER'),   -- dívida antiga
  ('colacor', 41, 400, public.t_hoje()-400, public.t_hoje()-200, 900, 900, 'ATRASADO'),
  ('colacor', 50, 500, public.t_hoje()-5, public.t_hoje()+3, 500, 300, 'A VENCER'),   -- só título parcial
  ('colacor', 60, 600, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER'),   -- baixa entre plano e disparo
  ('colacor', 70, 700, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER'),   -- plano de outro dia
  ('colacor', 80, 800, public.t_hoje()-5, public.t_hoje()+4, 500, 500, 'A VENCER'),   -- fora de marco
  ('colacor', 90, 950, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'RECEBIDO'),   -- fechado em marco
  ('oben',     1, 100, public.t_hoje()-5, public.t_hoje()+3, 500, 500, 'A VENCER');   -- mesmo código, outro credor
INSERT INTO public.cobranca_caso (id, company, omie_codigo_cliente, estado) VALUES
  ('cccccccc-0000-0000-0000-000000000200', 'colacor', 200, 'disputa'),
  ('cccccccc-0000-0000-0000-000000000300', 'colacor', 300, 'contatado');
INSERT INTO public.cobranca_promessa (caso_id, data_prometida) VALUES ('cccccccc-0000-0000-0000-000000000300', public.t_hoje() + 2);
-- Fase 1.1 simulada: contato verificado para todos (troca a DEPENDÊNCIA, não a função sob teste)
CREATE OR REPLACE FUNCTION private.cobranca_contato_verificado(p_company text, p_codigo bigint) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $f$ SELECT true $f$;
SQL
R1=$(Pq -c "SELECT (public.cobranca_plano_gerar())->>'contas_novas'")
eq "G1 contas novas na 1ª rodada (100,200,300,400,500,600,700 colacor + 100 oben)" "$R1" "8"
plano() { Pq -c "SELECT estado || '|' || array_to_string(motivos, ',') || '|' || array_to_string(marcos, ',') || '|' || n_titulos || '/' || n_titulos_elegiveis FROM public.cobranca_plano WHERE company='$1' AND omie_codigo_cliente=$2"; }
eq "G2 conta 100: 1 linha, 2 marcos, planejado" "$(plano colacor 100)" "planejado||D+7,D-3|2/2"
eq "G3 conta 200 disputa" "$(plano colacor 200)" "bloqueado|caso_disputa|D-3|1/1"
eq "G4 conta 300 promessa vigente" "$(plano colacor 300)" "bloqueado|promessa_vigente|D-3|1/1"
eq "G5 conta 400 dívida antiga" "$(plano colacor 400)" "bloqueado|divida_antiga|D-3|1/1"
eq "G6 conta 500 nenhum título fresco" "$(plano colacor 500)" "bloqueado|nenhum_titulo_pago_fresco|D-3|1/0"
eq "G7 oben (mesmo código, outro credor) separado e bloqueado" "$(Pq -c "SELECT estado || '|' || ('baixa_manual' = ANY (motivos)) FROM public.cobranca_plano WHERE company='oben'")" "bloqueado|false"
eq "G7b oben bloqueia por nenhum título fresco" "$(Pq -c "SELECT ('nenhum_titulo_pago_fresco' = ANY (motivos))::text FROM public.cobranca_plano WHERE company='oben'")" "true"
eq "G7c título oben guarda baixa_manual" "$(Pq -c "SELECT ('baixa_manual' = ANY (t.motivos))::text FROM public.cobranca_plano_titulo t JOIN public.cobranca_plano p ON p.id=t.plano_id WHERE p.company='oben'")" "true"
eq "G8 fora de marco e fechado não entram" "$(Pq -c "SELECT count(*) FROM public.cobranca_plano WHERE omie_codigo_cliente IN (800, 950)")" "0"
eq "G9 valor elegível conta 100 = soma dos saldos" "$(Pq -c "SELECT valor_elegivel FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=100")" "1777.77"
eq "G9b conta bloqueada sem elegível: valor NULL (ausente ≠ zero)" "$(Pq -c "SELECT coalesce(valor_elegivel::text,'NULL') FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=500")" "NULL"
# idempotência: o pago muda à tarde, mas a 1ª foto do dia vale e nada duplica
P -c "UPDATE public.fin_contas_receber SET status_titulo='RECEBIDO' WHERE company='colacor' AND omie_codigo_lancamento=2;"
R2=$(Pq -c "SELECT (public.cobranca_plano_gerar())->>'contas_novas'")
eq "G10 2ª rodada no mesmo dia: 0 contas novas" "$R2" "0"
eq "G10b continua 1 linha por conta+dia" "$(Pq -c "SELECT count(*) FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=100")" "1"
eq "G10c títulos não duplicam" "$(Pq -c "SELECT count(*) FROM public.cobranca_plano_titulo")" "9"
eq "G10d rodada registra 2 execuções" "$(Pq -c "SELECT n_rodadas || '/' || contas_novas FROM public.cobranca_plano_rodada WHERE dia = public.t_hoje()")" "2/8"
P -c "UPDATE public.fin_contas_receber SET status_titulo='ATRASADO' WHERE company='colacor' AND omie_codigo_lancamento=2;"

# ══ reivindicação ══
echo "── reivindicação ──"
rv() { Pq -c "SELECT public.cobranca_plano_reivindicar((SELECT id FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=$1))"; }
eq "R1 kill-switch desligado: não reivindica" "$(rv 100)" "kill_switch"
eq "R1b estado segue planejado" "$(Pq -c "SELECT estado FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=100")" "planejado"
P -c "INSERT INTO public.fin_movimentacoes VALUES ('colacor', 60, 555, 'BAXR');"
eq "R2 baixa entre plano e disparo cancela" "$(rv 600)" "cancelado_revalidacao"
eq "R2b motivo da revalidação registrado" "$(Pq -c "SELECT ('baixa_registrada' = ANY (revalidacao_motivos))::text FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=600")" "true"
P -c "UPDATE public.cobranca_plano SET dia = dia - 1 WHERE company='colacor' AND omie_codigo_cliente=700;"
eq "R3 plano de outro dia recusado" "$(rv 700)" "plano_de_outro_dia"
eq "R4 plano bloqueado não reivindica" "$(rv 200)" "estado_bloqueado"
P -c "UPDATE public.cobranca_regua_config SET envio_ativo = true WHERE company='colacor';"
eq "R5 com envio ativo e pago fresco: reivindica" "$(rv 100)" "reivindicado"
eq "R6 2ª reivindicação não duplica" "$(rv 100)" "estado_reivindicado"
eq "R7 inexistente" "$(Pq -c "SELECT public.cobranca_plano_reivindicar(gen_random_uuid())")" "inexistente"
P -c "UPDATE public.cobranca_regua_config SET envio_ativo = false WHERE company='colacor';"

# ══ negativos: ACL, RLS, CHECK ══
echo "── ACL / RLS / CHECK ──"
neg() { # $1 rótulo, $2 sqlstate, $3 sql, $4 role
  local out
  out=$(P -tA 2>&1 <<SQL || true
SET test.uid = '11111111-1111-1111-1111-111111111111';
SET ROLE $4;
DO \$n\$ BEGIN
  $3;
  RAISE NOTICE 'SENTINELA-SEM-ERRO';
EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'SENTINELA-ESPERADA-$2';
  WHEN OTHERS THEN RAISE;
END \$n\$;
SQL
)
  case "$out" in *"SENTINELA-ESPERADA-$2"*) ok "$1 ($2)";; *) bad "$1 — veio: $(echo "$out" | head -c 300)";; esac
}
neg "N1 authenticated não executa o gerador"     42501 "PERFORM public.cobranca_plano_gerar()" authenticated
neg "N2 authenticated não executa reivindicar"   42501 "PERFORM public.cobranca_plano_reivindicar(gen_random_uuid())" authenticated
neg "N3 authenticated não executa o predicado"   42501 "PERFORM public.cobranca_pago_fresco('colacor', 1)" authenticated
neg "N4 anon não executa o predicado"            42501 "PERFORM public.cobranca_pago_fresco_motivos('colacor', 1)" anon
neg "N5 anon não lê o plano"                     42501 "PERFORM count(*) FROM public.cobranca_plano" anon
neg "N6 authenticated não escreve no plano"      42501 "UPDATE public.cobranca_plano SET estado='planejado'" authenticated
neg "N7 authenticated não liga o kill-switch"    42501 "UPDATE public.cobranca_regua_config SET envio_ativo=true" authenticated
neg "N8 CHECK: planejado com motivo"             23514 "INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, motivos, n_titulos, n_titulos_elegiveis, valor_elegivel) VALUES ('colacor', 1, public.t_hoje()+50, 'planejado', ARRAY['D-3'], ARRAY['x'], 1, 1, 10)" postgres
neg "N9 CHECK: planejado sem elegível"           23514 "INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, motivos, n_titulos, n_titulos_elegiveis) VALUES ('colacor', 1, public.t_hoje()+51, 'planejado', ARRAY['D-3'], '{}', 1, 0)" postgres
neg "N10 UNIQUE conta+dia"                       23505 "INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, motivos, n_titulos, n_titulos_elegiveis) SELECT company, omie_codigo_cliente, dia, 'bloqueado', ARRAY['D-3'], ARRAY['x'], 1, 0 FROM public.cobranca_plano WHERE omie_codigo_cliente=200" postgres
neg "N11 marco desconhecido"                     23514 "INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, motivos, n_titulos, n_titulos_elegiveis) VALUES ('colacor', 1, public.t_hoje()+52, 'bloqueado', ARRAY['D0'], ARRAY['x'], 1, 0)" postgres
eq "N12 RLS: authenticated sem gestão vê 0" "$(Pq -c "SET test.uid='11111111-1111-1111-1111-111111111111'; SET ROLE authenticated; SELECT count(*) FROM public.cobranca_plano;")" "0"
P -c "INSERT INTO public.t_gestao VALUES ('22222222-2222-2222-2222-222222222222');"
eq "N13 RLS: gestão vê todos" "$(Pq -c "SET test.uid='22222222-2222-2222-2222-222222222222'; SET ROLE authenticated; SELECT count(*) FROM public.cobranca_plano;")" "8"
eq "N14 kill-switch nasce desligado nas 3" "$(Pq -c "SELECT count(*) FROM public.cobranca_regua_config WHERE NOT envio_ativo")" "3"
eq "N15 cron agendado 1× no padrão" "$(Pq -c "SELECT count(*) FROM cron.job WHERE jobname='cobranca-plano-sombra' AND schedule='30 11 * * *' AND command LIKE '%cobranca_plano_gerar()%'")" "1"

# ══ ZONA 5 — FALSIFICAÇÃO INLINE (sabota → vermelho do ramo + controle verde → restaura) ══
echo "── falsificação ──"
sabota() { # $1 rótulo, $2 perl de/para (literal), $3 comando que deve dar o valor $4 quando a defesa está viva
  local de="$2" para="$3"
  DE="$de" PARA="$para" perl -0pe 'BEGIN{$d=$ENV{DE};$p=$ENV{PARA}} $n = s/\Q$d\E/$p/g; END{ exit($n == 1 ? 0 : 3) }' "$MIG" > "$SAB" \
    || { bad "S-$1 — texto a sabotar não achado 1× na migration"; return; }
  P -f "$SAB" >/dev/null 2>&1 || { bad "S-$1 — migration sabotada não aplicou"; P -f "$MIG" >/dev/null 2>&1; return; }
  local v c
  v=$(eval "$4")
  c=$(Pq -c "$CTRL_SQL")
  P -f "$MIG" >/dev/null 2>&1
  if [ "$v" != "$5" ] && [ "$c" = "{}|true" ]; then ok "S-$1 sabotado → vermelho (veio $v), controle verde"
  else bad "S-$1 — sabotagem não ficou vermelha (veio $v) ou controle quebrou ($c)"; fi
}
mbr() { branch "$1" "$2" "$3"; }
sabota baixa_manual       "m := array_append(m, 'baixa_manual');" "NULL;" "mbr \"UPDATE public.cobranca_regua_config SET baixa_automatica_desde=NULL WHERE company='colacor';\" 1 baixa_manual" 1
sabota emitido_antes      "OR r.data_emissao < c.baixa_automatica_desde THEN" "THEN" "mbr \"UPDATE public.fin_contas_receber SET data_emissao=public.t_hoje()-90 WHERE omie_codigo_lancamento=1;\" 1 baixa_manual" 1
sabota candidata          "m := array_append(m, 'liquidacao_candidata');" "NULL;" "mbr \"INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);\" 1 liquidacao_candidata" 1
sabota candidata_doc      "AND l.valor_centavos = round(r.valor_documento * 100)::bigint" "AND false" "mbr \"UPDATE public.fin_contas_receber SET saldo=600 WHERE omie_codigo_lancamento=1; INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);\" 1 liquidacao_candidata" 1
sabota extrato_defasado   "m := array_append(m, 'extrato_defasado');" "NULL;" "mbr \"UPDATE public.banco_extrato_linha SET data=public.t_hoje()-2;\" 1 extrato_defasado" 1
sabota extrato_sem_conta  "m := array_append(m, 'extrato_sem_conta');" "NULL;" "mbr \"UPDATE public.banco_conta SET ativo=false;\" 1 extrato_sem_conta" 1
sabota cr_velho           "m := array_append(m, 'espelho_cr_velho');" "NULL;" "mbr \"UPDATE public.fin_sync_log SET completed_at=now()-interval '30 hours' WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 1
sabota cr_empresa         "AND p_company = ANY (l.companies)
                    AND l.completed_at > now() - make_interval(hours => c.frescor_horas)) THEN
    m := array_append(m, 'espelho_cr_velho');" "AND l.completed_at > now() - make_interval(hours => c.frescor_horas)) THEN
    m := array_append(m, 'espelho_cr_velho');" "mbr \"UPDATE public.fin_sync_log SET companies=ARRAY['oben'] WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 1
sabota mov_velhos         "m := array_append(m, 'movimentos_velhos');" "NULL;" "mbr \"UPDATE public.fin_sync_log SET completed_at=now()-interval '30 hours' WHERE action='sync_movimentacoes';\" 1 movimentos_velhos" 1
sabota baixa_registrada   "m := array_append(m, 'baixa_registrada');" "NULL;" "mbr \"INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'BAXR');\" 1 baixa_registrada" 1
sabota parcial_saldo      "OR r.saldo < r.valor_documento THEN" "OR false THEN" "mbr \"UPDATE public.fin_contas_receber SET saldo=400 WHERE omie_codigo_lancamento=1;\" 1 pagamento_parcial" 1
sabota parcial_status     "ELSIF r.status_titulo IN ('PAGTO PARCIAL', 'PARCIAL') THEN
    m := array_append(m, 'pagamento_parcial');" "ELSIF false THEN NULL;" "mbr \"UPDATE public.fin_contas_receber SET status_titulo='PAGTO PARCIAL' WHERE omie_codigo_lancamento=1;\" 1 pagamento_parcial" 1
sabota status_ambiguo     "m := array_append(m, 'status_ambiguo');" "NULL;" "mbr \"UPDATE public.fin_contas_receber SET status_titulo='ABERTO' WHERE omie_codigo_lancamento=1;\" 1 status_ambiguo" 1
sabota saldo_invalido     "m := array_append(m, 'saldo_invalido');" "NULL;" "mbr \"UPDATE public.fin_contas_receber SET saldo=NULL WHERE omie_codigo_lancamento=1;\" 1 saldo_invalido" 1
sabota ausente_omie       "m := array_append(m, 'titulo_ausente_omie');" "NULL;" "mbr \"UPDATE public.fin_contas_receber SET ausente_omie_desde=now() WHERE omie_codigo_lancamento=1;\" 1 titulo_ausente_omie" 1
sabota titulo_fechado     "m := array_append(m, 'titulo_fechado');" "NULL;" "mbr \"UPDATE public.fin_contas_receber SET status_titulo='RECEBIDO' WHERE omie_codigo_lancamento=1;\" 1 titulo_fechado" 1
CM() { Pq -c "SELECT ('$2' = ANY (private.cobranca_conta_motivos('colacor', $1, public.t_hoje())))::text"; }
# controles das 4 defesas de conta com a migration VERDADEIRA (stub de contato = false de novo)
eq "C1 controle: sem contato verificado" "$(CM 100 sem_contato_verificado)" "true"
eq "C2 controle: caso em disputa" "$(CM 200 caso_disputa)" "true"
eq "C3 controle: promessa vigente" "$(CM 300 promessa_vigente)" "true"
eq "C4 controle: divida antiga" "$(CM 400 divida_antiga)" "true"
sabota sem_contato        "m := array_append(m, 'sem_contato_verificado');" "NULL;" "CM 100 sem_contato_verificado" true
sabota caso_disputa       "m := array_append(m, 'caso_' || v_estado);" "NULL;" "CM 200 caso_disputa" true
sabota promessa           "m := array_append(m, 'promessa_vigente');" "NULL;" "CM 300 promessa_vigente" true
sabota divida_antiga      "m := array_append(m, 'divida_antiga');" "NULL;" "CM 400 divida_antiga" true
# reivindicação: revalidação e kill-switch (planos recriados em transação desfeita)
RV_SQL() { Pq <<SQL | tail -1
BEGIN;
CREATE OR REPLACE FUNCTION private.cobranca_contato_verificado(p_company text, p_codigo bigint) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS \$f\$ SELECT true \$f\$;
UPDATE public.cobranca_regua_config SET envio_ativo = $2 WHERE company='colacor';
UPDATE public.cobranca_plano SET estado='planejado', reivindicado_em=NULL, revalidacao_motivos=NULL, dia=public.t_hoje() WHERE company='colacor' AND omie_codigo_cliente=$1;
SELECT public.cobranca_plano_reivindicar((SELECT id FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=$1));
ROLLBACK;
SQL
}
# controle destas duas fora da sabotagem
eq "S0 controle reivindicação: 600 (baixa) cancela" "$(RV_SQL 600 false)" "cancelado_revalidacao"
eq "S0b controle reivindicação: 100 com kill-switch" "$(RV_SQL 100 false)" "kill_switch"
sabota revalidacao        "IF cardinality(v_motivos) > 0 THEN" "IF false THEN" "RV_SQL 600 false" cancelado_revalidacao
sabota kill_switch        "IF NOT coalesce(v_ativo, false) THEN" "IF false THEN" "RV_SQL 100 false" kill_switch

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
