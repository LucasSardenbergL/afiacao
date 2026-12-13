#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — cobranca_regua_sombra (predicado pago fresco + plano em sombra)   ║
# ║      bash db/test-cobranca-regua-sombra.sh > /tmp/t.log 2>&1; echo "exit=$?"    ║
# ║  Migration REAL aplicada (2×: idempotência). Asserts positivos, negativos com   ║
# ║  SQLSTATE, RLS sob SET ROLE (com a ACL de PROD dos helpers) e sabotagens INLINE:║
# ║  cada uma reaplica a migration furada, exige o valor EXATO do mutante e o       ║
# ║  CONTROLE verde na mesma invocação, e restaura.                                 ║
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

# ══ ZONA 1 — pré-requisitos (stubs das tabelas/funções que a migration LÊ, na forma de PROD) ══
P <<'SQL'
CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE public.t_gestao (uid uuid PRIMARY KEY);
CREATE FUNCTION private.pode_ver_carteira_completa(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS $f$ SELECT EXISTS (SELECT 1 FROM public.t_gestao g WHERE g.uid = _uid) $f$;
CREATE FUNCTION private.cobranca_operador_ativo(_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
  AS $f$ SELECT false $f$;
GRANT USAGE ON SCHEMA private TO authenticated, anon, service_role;
-- ACL de PROD (psql-ro 12/12): pode_ver_carteira_completa aberto a authenticated; cobranca_operador_ativo FECHADO.
REVOKE ALL ON FUNCTION private.pode_ver_carteira_completa(uuid), private.cobranca_operador_ativo(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.pode_ver_carteira_completa(uuid) TO authenticated;

-- saldo é coluna GERADA como na prod (20260328200000_financial_module.sql)
CREATE TABLE public.fin_contas_receber (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, omie_codigo_lancamento bigint NOT NULL,
  omie_codigo_cliente bigint, data_emissao date, data_vencimento date, data_recebimento date,
  valor_documento numeric, valor_recebido numeric DEFAULT 0,
  saldo numeric GENERATED ALWAYS AS (valor_documento - COALESCE(valor_recebido, 0)) STORED,
  status_titulo text, ausente_omie_desde timestamptz, UNIQUE (company, omie_codigo_lancamento));
CREATE TABLE public.fin_movimentacoes (company text, omie_codigo_lancamento bigint, omie_ncodbaixa bigint, natureza text,
  resumo_liquidado boolean, resumo_val_pago numeric);
CREATE TABLE public.fin_sync_log (action text, status text, companies text[], results jsonb, completed_at timestamptz);
CREATE TABLE public.banco_conta (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, ativo boolean);
CREATE TABLE public.banco_extrato_arquivo (banco_conta_id uuid, status text, periodo_inicio date, periodo_fim date);
CREATE TABLE public.banco_extrato_linha (company text, banco_conta_id uuid, data date, sentido char(1), valor_centavos bigint);
CREATE TABLE public.cobranca_caso (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text, omie_codigo_cliente bigint,
  estado text, fechado_em timestamptz);
CREATE TABLE public.cobranca_promessa (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), caso_id uuid, data_prometida date,
  substituida_em timestamptz);
CREATE FUNCTION public.t_hoje() RETURNS date LANGUAGE sql STABLE AS $f$ SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date $f$;
CREATE SEQUENCE cron.jobid_seq;
CREATE FUNCTION cron.schedule(p_name text, p_sched text, p_cmd text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint; BEGIN
  DELETE FROM cron.job WHERE jobname = p_name;
  INSERT INTO cron.job (jobid, schedule, command, active, jobname, username, database)
  VALUES (nextval('cron.jobid_seq'), p_sched, p_cmd, true, p_name, current_user, current_database())
  RETURNING jobid INTO v; RETURN v; END $f$;
SQL

# A F2 (conciliação por título) não existe: o mundo VERDE simula a confirmação bancária trocando a
# DEPENDÊNCIA (stub), nunca a função sob teste. Re-executado após TODO apply da migration.
stubs_verdes() {
  P <<'SQL'
CREATE OR REPLACE FUNCTION private.cobranca_conciliacao_titulo_ok(p_company text, p_omie_codigo_lancamento bigint)
  RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $f$ SELECT true $f$;
SQL
}

# ══ ZONA 2 — migration REAL, aplicada DUAS vezes (re-run idempotente) + cron ══
P -f "$MIG" 2>/dev/null
P -f "$MIG" 2>/dev/null
P -f "$CRON" 2>/dev/null
P -f "$CRON" 2>/dev/null
echo "migrations aplicadas (2× cada)"
eq "M1 sem a F2, conciliação por título nasce FALSA" "$(Pq -c "SELECT private.cobranca_conciliacao_titulo_ok('colacor', 1)::text")" "false"
eq "M2 sem a 1.1, contato verificado nasce FALSO" "$(Pq -c "SELECT private.cobranca_contato_verificado('colacor', 1)::text")" "false"
stubs_verdes

# ══ ZONA 3 — mundo VERDE (colacor) ══
P <<'SQL'
UPDATE public.cobranca_regua_config SET baixa_automatica_desde = public.t_hoje() - 60 WHERE company = 'colacor';
-- 2 ciclos COMPLETOS por entidade (o anterior marca o início do mais recente) + uma fatia incompleta mais nova
INSERT INTO public.fin_sync_log VALUES
  ('sync_contas_receber', 'complete', ARRAY['colacor'], '{"colacor": {"complete": true}}',  now() - interval '2 hours'),
  ('sync_contas_receber', 'complete', ARRAY['colacor'], '{"colacor": {"complete": true}}',  now() - interval '8 hours'),
  ('sync_movimentacoes',  'complete', ARRAY['colacor'], '{"colacor": {"complete": true}}',  now() - interval '2 hours'),
  ('sync_movimentacoes',  'complete', ARRAY['colacor'], '{"colacor": {"complete": true}}',  now() - interval '8 hours'),
  ('sync_movimentacoes',  'complete', ARRAY['colacor'], '{"colacor": {"complete": false}}', now() - interval '5 minutes');
INSERT INTO public.banco_conta (id, company, ativo) VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'colacor', true);
INSERT INTO public.banco_extrato_arquivo VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'aceito', public.t_hoje() - 120, public.t_hoje() - 1);
INSERT INTO public.banco_extrato_linha VALUES ('colacor', 'aaaaaaaa-0000-0000-0000-000000000001', public.t_hoje() - 1, 'C', 1);
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, status_titulo) VALUES
  ('colacor', 1, 100, public.t_hoje() - 10, public.t_hoje() + 3, 1000.00, 'A VENCER'),
  ('colacor', 2, 100, public.t_hoje() - 40, public.t_hoje() - 7, 777.77, 'ATRASADO');
SQL

echo "── predicado: controle ──"
CTRL_SQL="SELECT public.cobranca_pago_fresco_motivos('colacor', 1)::text || '|' || public.cobranca_pago_fresco('colacor', 1)::text;"
eq "P0 controle T1 pago fresco" "$(Pq -c "$CTRL_SQL")" "{}|true"
eq "P0b controle T2 pago fresco" "$(Pq -c "SELECT public.cobranca_pago_fresco('colacor', 2)::text")" "true"

# motivos_com <mutação> <título> → 'motivos|bool' numa transação desfeita
motivos_com() {
  Pq <<SQL | tail -1
BEGIN;
$1
SELECT public.cobranca_pago_fresco_motivos('colacor', $2)::text || '|' || public.cobranca_pago_fresco('colacor', $2)::text;
ROLLBACK;
SQL
}
# branch <mutação> <título> <motivo> → '1' se o motivo aparece e pago_fresco = false
branch() {
  Pq <<SQL | tail -1
BEGIN;
$1
SELECT CASE WHEN '$3' = ANY (public.cobranca_pago_fresco_motivos('colacor', $2))
             AND public.cobranca_pago_fresco('colacor', $2) = false THEN 1 ELSE 0 END;
ROLLBACK;
SQL
}

CR="UPDATE public.fin_contas_receber SET"
L1="WHERE omie_codigo_lancamento=1;"
CRED="INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'C',100000);"
declare -a BR_NOME BR_MUT BR_TIT BR_MOT
add() { BR_NOME+=("$1"); BR_MUT+=("$2"); BR_TIT+=("$3"); BR_MOT+=("$4"); }
add config_ausente      "DELETE FROM public.cobranca_regua_config WHERE company='colacor';" 1 config_ausente
add titulo_ausente      "SELECT 1;" 999 titulo_ausente
add ausente_omie        "$CR ausente_omie_desde=now() $L1" 1 titulo_ausente_omie
add fechado             "$CR status_titulo='RECEBIDO' $L1" 1 titulo_fechado
add parcial_status      "$CR status_titulo='PAGTO PARCIAL' $L1" 1 pagamento_parcial
add parcial_recebido    "$CR valor_recebido=600 $L1" 1 pagamento_parcial
add recebido_nulo       "$CR valor_recebido=NULL $L1" 1 pagamento_parcial
add recebido_negativo   "$CR valor_recebido=-50 $L1" 1 saldo_incoerente
add status_ambiguo      "$CR status_titulo='ABERTO' $L1" 1 status_ambiguo
add status_nulo         "$CR status_titulo=NULL $L1" 1 status_ambiguo
add documento_nulo      "$CR valor_documento=NULL $L1" 1 saldo_invalido
add documento_nan       "$CR valor_documento='NaN' $L1" 1 saldo_invalido
add documento_inf       "$CR valor_documento='Infinity' $L1" 1 saldo_invalido
add saldo_zero          "$CR valor_recebido=1000 $L1" 1 saldo_invalido
add emissao_nula        "$CR data_emissao=NULL $L1" 1 datas_incoerentes
add emissao_futura      "$CR data_emissao=public.t_hoje()+1 $L1" 1 datas_incoerentes
add emissao_infinita    "$CR data_emissao='infinity' $L1" 1 datas_incoerentes
add emissao_pos_venc    "$CR data_emissao=public.t_hoje(), data_vencimento=public.t_hoje()-1 $L1" 1 datas_incoerentes
add data_recebimento    "$CR data_recebimento=public.t_hoje()-1 $L1" 1 baixa_registrada
add baixa_baxr          "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'BAXR');" 1 baixa_registrada
add baixa_ncod          "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,123,'VENR');" 1 baixa_registrada
add baixa_liquidado_erp "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'VENR',true,NULL);" 1 baixa_registrada
add baixa_principal_pg  "INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'VENR',NULL,10);" 1 baixa_registrada
add emissao_no_corte    "$CR data_emissao=public.t_hoje() $L1" 1 extrato_sem_cobertura
add cr_velho            "UPDATE public.fin_sync_log SET completed_at=completed_at-interval '40 hours' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_so_fatias        "UPDATE public.fin_sync_log SET results='{\"colacor\": {\"complete\": false}}' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_results_ausente  "UPDATE public.fin_sync_log SET results=NULL WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_um_ciclo         "DELETE FROM public.fin_sync_log WHERE action='sync_contas_receber' AND completed_at < now()-interval '4 hours';" 1 espelho_cr_velho
add cr_futuro           "UPDATE public.fin_sync_log SET completed_at=now()+interval '1 hour' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_outra_empresa    "UPDATE public.fin_sync_log SET companies=ARRAY['oben'] WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add cr_status_falho     "UPDATE public.fin_sync_log SET status='running' WHERE action='sync_contas_receber';" 1 espelho_cr_velho
add mov_velhos          "UPDATE public.fin_sync_log SET completed_at=completed_at-interval '40 hours' WHERE action='sync_movimentacoes';" 1 movimentos_velhos
add mov_so_fatias       "UPDATE public.fin_sync_log SET results='{\"colacor\": {\"complete\": false}}' WHERE action='sync_movimentacoes';" 1 movimentos_velhos
add baixa_manual        "UPDATE public.cobranca_regua_config SET baixa_automatica_desde=NULL WHERE company='colacor';" 1 baixa_manual
add baixa_desde_futura  "UPDATE public.cobranca_regua_config SET baixa_automatica_desde=public.t_hoje()+5 WHERE company='colacor';" 1 baixa_manual
add emitido_antes       "$CR data_emissao=public.t_hoje()-90 $L1" 1 baixa_manual
add sem_conta           "UPDATE public.banco_conta SET ativo=false;" 1 extrato_sem_conta
add extrato_curto       "UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()-2;" 1 extrato_sem_cobertura
add extrato_lacuna      "UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()-6; INSERT INTO public.banco_extrato_arquivo VALUES ('aaaaaaaa-0000-0000-0000-000000000001','aceito',public.t_hoje()-4,public.t_hoje()-1);" 1 extrato_sem_cobertura
add extrato_futuro      "UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()+1;" 1 extrato_sem_cobertura
add extrato_recusado    "UPDATE public.banco_extrato_arquivo SET status='recusado';" 1 extrato_sem_cobertura
add conta_sem_arquivo   "INSERT INTO public.banco_conta (company, ativo) VALUES ('colacor', true);" 1 extrato_sem_cobertura
add webhook_perdido     "$CRED" 1 liquidacao_candidata
add mesmo_valor_outro   "INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, status_titulo) VALUES ('colacor', 55, 900, public.t_hoje()-5, public.t_hoje()+3, 1000, 'A VENCER'); $CRED" 1 liquidacao_candidata
add candidata_documento "$CR valor_recebido=400 $L1 $CRED" 1 liquidacao_candidata
add agrupado_sem_f2     "UPDATE public.banco_extrato_linha SET valor_centavos=177777; CREATE OR REPLACE FUNCTION private.cobranca_conciliacao_titulo_ok(p_company text, p_omie_codigo_lancamento bigint) RETURNS boolean LANGUAGE sql AS \$f\$ SELECT false \$f\$;" 1 conciliacao_por_titulo_ausente

echo "── predicado: cada ramo bloqueia (fail-closed) ──"
for i in "${!BR_NOME[@]}"; do
  eq "P-${BR_NOME[$i]}" "$(branch "${BR_MUT[$i]}" "${BR_TIT[$i]}" "${BR_MOT[$i]}")" "1"
done
echo "── predicado: controles de precisão (exatamente pago fresco) ──"
eq "P-credito-antes-emissao nao bloqueia" "$(motivos_com "INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-30,'C',100000);" 1)" "{}|true"
eq "P-debito nao e liquidacao" "$(motivos_com "INSERT INTO public.banco_extrato_linha VALUES ('colacor','aaaaaaaa-0000-0000-0000-000000000001',public.t_hoje()-1,'D',100000);" 1)" "{}|true"
eq "P-fatia incompleta nova nao invalida ciclos completos" "$(motivos_com "INSERT INTO public.fin_sync_log VALUES ('sync_contas_receber','complete',ARRAY['colacor'],'{\"colacor\": {\"complete\": false}}', now());" 1)" "{}|true"
eq "P-dois arquivos contiguos cobrem" "$(motivos_com "UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()-5; INSERT INTO public.banco_extrato_arquivo VALUES ('aaaaaaaa-0000-0000-0000-000000000001','aceito',public.t_hoje()-4,public.t_hoje()-1);" 1)" "{}|true"

# ══ gerador ══
echo "── gerador ──"
P <<'SQL'
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, omie_codigo_cliente, data_emissao, data_vencimento, valor_documento, valor_recebido, status_titulo) VALUES
  ('colacor', 20, 200, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),    -- disputa
  ('colacor', 30, 300, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),    -- promessa vigente
  ('colacor', 40, 400, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),    -- dívida antiga
  ('colacor', 41, 400, public.t_hoje()-400, public.t_hoje()-200, 900, 0, 'ATRASADO'),
  ('colacor', 50, 500, public.t_hoje()-5, public.t_hoje()+3, 500, 200, 'A VENCER'),  -- só título parcial
  ('colacor', 60, 600, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),    -- baixa entre plano e disparo
  ('colacor', 70, 700, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),    -- plano de outro dia
  ('colacor', 111, 110, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER'),   -- D-3 elegível
  ('colacor', 112, 110, public.t_hoje()-20, public.t_hoje()-7, 500, 10, 'ATRASADO'), -- D+7 parcial (inelegível)
  ('colacor', 80, 800, public.t_hoje()-5, public.t_hoje()+4, 500, 0, 'A VENCER'),    -- fora de marco
  ('colacor', 90, 950, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'RECEBIDO'),    -- fechado em marco
  ('oben',     1, 100, public.t_hoje()-5, public.t_hoje()+3, 500, 0, 'A VENCER');    -- mesmo código, outro credor
INSERT INTO public.cobranca_caso (id, company, omie_codigo_cliente, estado) VALUES
  ('cccccccc-0000-0000-0000-000000000200', 'colacor', 200, 'disputa'),
  ('cccccccc-0000-0000-0000-000000000300', 'colacor', 300, 'contatado');
INSERT INTO public.cobranca_promessa (caso_id, data_prometida) VALUES ('cccccccc-0000-0000-0000-000000000300', public.t_hoje() + 2);
-- Fase 1.1 simulada: contato verificado para todos (troca a DEPENDÊNCIA, não a função sob teste)
CREATE OR REPLACE FUNCTION private.cobranca_contato_verificado(p_company text, p_codigo bigint) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $f$ SELECT true $f$;
SQL
eq "P-oben (sem atestação nem sinais) não é fresco e diz por quê" "$(Pq -c "SELECT public.cobranca_pago_fresco('oben', 1)::text || '|' || ('baixa_manual' = ANY (public.cobranca_pago_fresco_motivos('oben', 1)))::text || '|' || ('espelho_cr_velho' = ANY (public.cobranca_pago_fresco_motivos('oben', 1)))::text")" "false|true|true"
R1=$(Pq -c "SELECT (public.cobranca_plano_gerar())->>'contas_novas'")
eq "G1 contas novas na 1ª rodada (100,110,200,300,400,500,600,700 colacor + 100 oben)" "$R1" "9"
plano() { Pq -c "SELECT estado || '|' || array_to_string(motivos, ',') || '|' || array_to_string(marcos, ',') || '|' || array_to_string(marcos_elegiveis, ',') || '|' || n_titulos || '/' || n_titulos_elegiveis FROM public.cobranca_plano WHERE company='$1' AND omie_codigo_cliente=$2"; }
eq "G2 conta 100: 1 linha, 2 marcos, planejado" "$(plano colacor 100)" "planejado||D+7,D-3|D+7,D-3|2/2"
eq "G2b conta 110: D+7 inelegível não entra nos marcos elegíveis" "$(plano colacor 110)" "planejado||D+7,D-3|D-3|2/1"
eq "G3 conta 200 disputa" "$(plano colacor 200)" "bloqueado|caso_disputa|D-3|D-3|1/1"
eq "G4 conta 300 promessa vigente" "$(plano colacor 300)" "bloqueado|promessa_vigente|D-3|D-3|1/1"
eq "G5 conta 400 dívida antiga" "$(plano colacor 400)" "bloqueado|divida_antiga|D-3|D-3|1/1"
eq "G6 conta 500 nenhum título fresco" "$(plano colacor 500)" "bloqueado|nenhum_titulo_pago_fresco|D-3||1/0"
eq "G7 oben (mesmo código, outro credor) separado e bloqueado" "$(plano oben 100)" "bloqueado|nenhum_titulo_pago_fresco|D-3||1/0"
eq "G7b título oben guarda baixa_manual" "$(Pq -c "SELECT ('baixa_manual' = ANY (t.motivos))::text FROM public.cobranca_plano_titulo t JOIN public.cobranca_plano p ON p.id=t.plano_id WHERE p.company='oben'")" "true"
eq "G8 fora de marco e fechado não entram" "$(Pq -c "SELECT count(*) FROM public.cobranca_plano WHERE omie_codigo_cliente IN (800, 950)")" "0"
eq "G9 valor elegível conta 100 = soma dos saldos" "$(Pq -c "SELECT valor_elegivel FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=100")" "1777.77"
eq "G9b conta bloqueada sem elegível: valor NULL (ausente ≠ zero)" "$(Pq -c "SELECT coalesce(valor_elegivel::text,'NULL') FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=500")" "NULL"
FOTO="SELECT md5(string_agg(p.id || p.estado || p.motivos::text || p.n_titulos_elegiveis || coalesce(p.valor_elegivel::text,'-'), ',' ORDER BY p.id)) FROM public.cobranca_plano p"
F1=$(Pq -c "$FOTO")
P -c "UPDATE public.fin_contas_receber SET status_titulo='RECEBIDO' WHERE company='colacor' AND omie_codigo_lancamento=2;"
R2=$(Pq -c "SELECT (public.cobranca_plano_gerar())->>'contas_novas'")
eq "G10 2ª rodada no mesmo dia: 0 contas novas" "$R2" "0"
eq "G10b a 1ª foto do dia fica intacta" "$(Pq -c "$FOTO")" "$F1"
eq "G10c títulos não duplicam" "$(Pq -c "SELECT count(*) FROM public.cobranca_plano_titulo")" "11"
eq "G10d rodada registra 2 execuções" "$(Pq -c "SELECT n_rodadas || '/' || contas_novas FROM public.cobranca_plano_rodada WHERE dia = public.t_hoje()")" "2/9"
P -c "UPDATE public.fin_contas_receber SET status_titulo='ATRASADO' WHERE company='colacor' AND omie_codigo_lancamento=2;"

# ══ reivindicação ══
echo "── reivindicação ──"
rv() { Pq -c "SELECT public.cobranca_plano_reivindicar((SELECT id FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=$1))"; }
# RV_SQL <cliente> <envio_ativo> [mutação] → reivindica numa transação desfeita, com o plano reposto em 'planejado'
RV_SQL() { Pq <<SQL | tail -1
BEGIN;
CREATE OR REPLACE FUNCTION private.cobranca_contato_verificado(p_company text, p_codigo bigint) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS \$f\$ SELECT true \$f\$;
UPDATE public.cobranca_regua_config SET envio_ativo = $2 WHERE company='colacor';
UPDATE public.cobranca_plano SET estado='planejado', reivindicado_em=NULL, revalidacao_motivos=NULL, dia=public.t_hoje() WHERE company='colacor' AND omie_codigo_cliente=$1;
${3:-SELECT 1;}
SELECT public.cobranca_plano_reivindicar((SELECT id FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=$1));
ROLLBACK;
SQL
}
eq "R1 kill-switch desligado: não reivindica" "$(rv 100)" "kill_switch"
eq "R1b estado segue planejado" "$(Pq -c "SELECT estado FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=100")" "planejado"
eq "R2 controle: envio ativo e tudo igual → reivindica" "$(RV_SQL 100 true)" "reivindicado"
BAIXA60="INSERT INTO public.fin_movimentacoes VALUES ('colacor', 60, 555, 'BAXR');"
eq "R3 baixa entre plano e disparo cancela (envio ATIVO)" "$(RV_SQL 600 true "$BAIXA60")" "cancelado_revalidacao"
MUDOU="UPDATE public.fin_contas_receber SET omie_codigo_cliente=999 WHERE company='colacor' AND omie_codigo_lancamento=1;"
eq "R4 título mudou de cliente cancela" "$(RV_SQL 100 true "$MUDOU")" "cancelado_revalidacao"
eq "R4b título mudou de saldo cancela" "$(RV_SQL 100 true "UPDATE public.fin_contas_receber SET valor_documento=1100 WHERE company='colacor' AND omie_codigo_lancamento=1;")" "cancelado_revalidacao"
P -c "$BAIXA60"
eq "R5 baixa (persistida) cancela e registra motivo" "$(rv 600)" "cancelado_revalidacao"
eq "R5b motivo da revalidação registrado" "$(Pq -c "SELECT ('baixa_registrada' = ANY (revalidacao_motivos))::text FROM public.cobranca_plano WHERE company='colacor' AND omie_codigo_cliente=600")" "true"
P -c "UPDATE public.cobranca_plano SET dia = dia - 1 WHERE company='colacor' AND omie_codigo_cliente=700;"
eq "R6 plano de outro dia recusado" "$(rv 700)" "plano_de_outro_dia"
eq "R7 plano bloqueado não reivindica" "$(rv 200)" "estado_bloqueado"
P -c "UPDATE public.cobranca_regua_config SET envio_ativo = true WHERE company='colacor';"
eq "R8 com envio ativo e pago fresco: reivindica" "$(rv 100)" "reivindicado"
eq "R9 2ª reivindicação não duplica" "$(rv 100)" "estado_reivindicado"
eq "R10 inexistente" "$(Pq -c "SELECT public.cobranca_plano_reivindicar(gen_random_uuid())")" "inexistente"
P -c "UPDATE public.cobranca_regua_config SET envio_ativo = false WHERE company='colacor';"

# ══ negativos: ACL, RLS, CHECK ══
echo "── ACL / RLS / CHECK ──"
neg() { # $1 rótulo, $2 sqlstate, $3 sql, $4 role
  local out
  out=$(P -tA 2>&1 <<SQL || true
SET test.uid = '22222222-2222-2222-2222-222222222222';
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
INS="INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, marcos_elegiveis, motivos, n_titulos, n_titulos_elegiveis, valor_elegivel) VALUES"
neg "N1 authenticated não executa o gerador"     42501 "PERFORM public.cobranca_plano_gerar()" authenticated
neg "N2 authenticated não executa reivindicar"   42501 "PERFORM public.cobranca_plano_reivindicar(gen_random_uuid())" authenticated
neg "N3 authenticated não executa o predicado"   42501 "PERFORM public.cobranca_pago_fresco('colacor', 1)" authenticated
neg "N4 anon não executa o predicado"            42501 "PERFORM public.cobranca_pago_fresco_motivos('colacor', 1)" anon
neg "N5 anon não lê o plano"                     42501 "PERFORM count(*) FROM public.cobranca_plano" anon
neg "N6 authenticated não escreve no plano"      42501 "UPDATE public.cobranca_plano SET estado='planejado'" authenticated
neg "N7 authenticated não liga o kill-switch"    42501 "UPDATE public.cobranca_regua_config SET envio_ativo=true" authenticated
neg "N8 service_role não escreve no plano (só RPC)" 42501 "UPDATE public.cobranca_plano SET estado='planejado'" service_role
neg "N9 service_role não liga o kill-switch"     42501 "UPDATE public.cobranca_regua_config SET envio_ativo=true" service_role
neg "N10 CHECK: planejado com motivo"            23514 "$INS ('colacor', 1, public.t_hoje()+50, 'planejado', ARRAY['D-3'], ARRAY['D-3'], ARRAY['x'], 1, 1, 10)" postgres
neg "N11 CHECK: planejado sem elegível"          23514 "$INS ('colacor', 1, public.t_hoje()+51, 'planejado', ARRAY['D-3'], ARRAY['D-3'], '{}', 1, 0, 10)" postgres
neg "N12 CHECK: planejado sem valor"             23514 "$INS ('colacor', 1, public.t_hoje()+52, 'planejado', ARRAY['D-3'], ARRAY['D-3'], '{}', 1, 1, NULL)" postgres
neg "N13 CHECK: planejado sem marco elegível"    23514 "$INS ('colacor', 1, public.t_hoje()+53, 'planejado', ARRAY['D-3'], '{}', '{}', 1, 1, 10)" postgres
neg "N14 UNIQUE conta+dia"                       23505 "$INS ('colacor', 200, public.t_hoje(), 'bloqueado', ARRAY['D-3'], '{}', ARRAY['x'], 1, 0, NULL)" postgres
neg "N15 marco desconhecido"                     23514 "$INS ('colacor', 1, public.t_hoje()+54, 'bloqueado', ARRAY['D0'], '{}', ARRAY['x'], 1, 0, NULL)" postgres
neg "N16 atestação de baixa infinita"            23514 "UPDATE public.cobranca_regua_config SET baixa_automatica_desde='-infinity' WHERE company='oben'" postgres
neg "N17 atestação anterior à suspensão (30/06)" 23514 "UPDATE public.cobranca_regua_config SET baixa_automatica_desde='2026-01-01' WHERE company='oben'" postgres
eq "N18 RLS: authenticated sem gestão vê 0 (sem 42501 pelo helper do operador)" "$(Pq -c "SET test.uid='11111111-1111-1111-1111-111111111111'; SET ROLE authenticated; SELECT count(*) FROM public.cobranca_plano;")" "0"
P -c "INSERT INTO public.t_gestao VALUES ('22222222-2222-2222-2222-222222222222');"
eq "N19 RLS: gestão vê todos" "$(Pq -c "SET test.uid='22222222-2222-2222-2222-222222222222'; SET ROLE authenticated; SELECT count(*) FROM public.cobranca_plano;")" "9"
eq "N20 RLS: gestão lê títulos, rodada e config" "$(Pq -c "SET test.uid='22222222-2222-2222-2222-222222222222'; SET ROLE authenticated; SELECT (SELECT count(*) FROM public.cobranca_plano_titulo) || '/' || (SELECT count(*) FROM public.cobranca_plano_rodada) || '/' || (SELECT count(*) FROM public.cobranca_regua_config);")" "11/1/3"
eq "N21 kill-switch nasce desligado nas 3" "$(Pq -c "SELECT count(*) FROM public.cobranca_regua_config WHERE NOT envio_ativo")" "3"
eq "N22 cron agendado 1× no padrão, como postgres" "$(Pq -c "SELECT count(*) FROM cron.job WHERE jobname='cobranca-plano-sombra' AND schedule='30 11 * * *' AND command='SELECT public.cobranca_plano_gerar();' AND active AND username='postgres'")" "1"

# ══ ZONA 5 — FALSIFICAÇÃO INLINE (sabota → valor EXATO do mutante + controle verde → restaura) ══
echo "── falsificação ──"
CM() { Pq -c "SELECT ('$2' = ANY (private.cobranca_conta_motivos('colacor', $1, public.t_hoje())))::text"; }
NSAB=0
sabota() { # $1 rótulo, $2 de (literal), $3 para, $4 comando, $5 valor EXATO esperado sob a sabotagem
  NSAB=$((NSAB+1))
  DE="$2" PARA="$3" perl -0pe 'BEGIN{$d=$ENV{DE};$p=$ENV{PARA}} $n = s/\Q$d\E/$p/g; END{ exit($n == 1 ? 0 : 3) }' "$MIG" > "$SAB" \
    || { bad "S-$1 — texto a sabotar não achado 1× na migration"; return; }
  P -f "$SAB" >/dev/null 2>&1 || { bad "S-$1 — migration sabotada não aplicou"; P -f "$MIG" >/dev/null 2>&1; stubs_verdes; return; }
  stubs_verdes
  local v c
  v=$(eval "$4")
  c=$(Pq -c "$CTRL_SQL")
  P -f "$MIG" >/dev/null 2>&1
  stubs_verdes
  if [ "$v" = "$5" ] && [ "$c" = "{}|true" ]; then ok "S-$1 sabotado → vermelho exato ($v), controle verde"
  else bad "S-$1 — mutante veio [$v] (esperado [$5]) ou controle quebrou [$c]"; fi
}
mbr() { branch "$1" "$2" "$3"; }
NUL="NULL;"
sabota baixa_manual       "m := array_append(m, 'baixa_manual');" "$NUL" "mbr \"UPDATE public.cobranca_regua_config SET baixa_automatica_desde=NULL WHERE company='colacor';\" 1 baixa_manual" 0
sabota emitido_antes      "OR NOT v_datas_ok OR r.data_emissao < c.baixa_automatica_desde THEN" "OR NOT v_datas_ok THEN" "mbr \"$CR data_emissao=public.t_hoje()-90 $L1\" 1 baixa_manual" 0
sabota candidata          "m := array_append(m, 'liquidacao_candidata');" "$NUL" "mbr \"$CRED\" 1 liquidacao_candidata" 0
sabota candidata_doc      "OR l.valor_centavos = round(r.valor_documento * 100)::bigint)" ")" "mbr \"$CR valor_recebido=400 $L1 $CRED\" 1 liquidacao_candidata" 0
sabota cobertura          "m := array_append(m, 'extrato_sem_cobertura');" "$NUL" "mbr \"UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()-6; INSERT INTO public.banco_extrato_arquivo VALUES ('aaaaaaaa-0000-0000-0000-000000000001','aceito',public.t_hoje()-4,public.t_hoje()-1);\" 1 extrato_sem_cobertura" 0
sabota cobertura_futuro   "AND a.periodo_fim <= v_hoje" "" "mbr \"UPDATE public.banco_extrato_arquivo SET periodo_fim=public.t_hoje()+1;\" 1 extrato_sem_cobertura" 0
sabota cobertura_aceito   "AND a.status = 'aceito'" "" "mbr \"UPDATE public.banco_extrato_arquivo SET status='recusado';\" 1 extrato_sem_cobertura" 0
sabota sem_conta          "m := array_append(m, 'extrato_sem_conta');" "$NUL" "mbr \"UPDATE public.banco_conta SET ativo=false;\" 1 extrato_sem_conta" 0
sabota cr_velho           "m := array_append(m, 'espelho_cr_velho');" "$NUL" "mbr \"UPDATE public.fin_sync_log SET completed_at=completed_at-interval '40 hours' WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 0
sabota ciclo_completo     "AND (l.results -> p_company ->> 'complete') = 'true'" "" "mbr \"UPDATE public.fin_sync_log SET results='{\\\"colacor\\\": {\\\"complete\\\": false}}' WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 0
sabota ciclo_inicio       "OFFSET 1 LIMIT 1" "LIMIT 1" "mbr \"DELETE FROM public.fin_sync_log WHERE action='sync_contas_receber' AND completed_at < now()-interval '4 hours';\" 1 espelho_cr_velho" 0
sabota ciclo_futuro       "AND isfinite(l.completed_at) AND l.completed_at <= now()" "" "mbr \"UPDATE public.fin_sync_log SET completed_at=now()+interval '1 hour' WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 0
sabota ciclo_empresa      "AND p_company = ANY (l.companies)" "" "mbr \"UPDATE public.fin_sync_log SET companies=ARRAY['oben'] WHERE action='sync_contas_receber';\" 1 espelho_cr_velho" 0
sabota mov_velhos         "m := array_append(m, 'movimentos_velhos');" "$NUL" "mbr \"UPDATE public.fin_sync_log SET completed_at=completed_at-interval '40 hours' WHERE action='sync_movimentacoes';\" 1 movimentos_velhos" 0
sabota liquidado_erp      "OR mv.resumo_liquidado IS TRUE " "" "mbr \"INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'VENR',true,NULL);\" 1 baixa_registrada" 0
sabota principal_pago     "OR mv.resumo_val_pago > 0" "" "mbr \"INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'VENR',NULL,10);\" 1 baixa_registrada" 0
sabota emissao_no_corte   "OR r.data_emissao > v_hoje - c.extrato_defasagem_max_dias " "" "mbr \"$CR data_emissao=public.t_hoje() $L1\" 1 extrato_sem_cobertura" 0
sabota baixa_registrada   "m := array_append(m, 'baixa_registrada');" "$NUL" "mbr \"INSERT INTO public.fin_movimentacoes VALUES ('colacor',1,NULL,'BAXR');\" 1 baixa_registrada" 0
sabota data_recebimento   "IF r.data_recebimento IS NOT NULL
     OR EXISTS" "IF EXISTS" "mbr \"$CR data_recebimento=public.t_hoje()-1 $L1\" 1 baixa_registrada" 0
sabota parcial_recebido   "ELSIF r.saldo < r.valor_documento OR r.valor_recebido IS DISTINCT FROM 0 THEN" "ELSIF false THEN" "mbr \"$CR valor_recebido=NULL $L1\" 1 pagamento_parcial" 0
sabota saldo_incoerente   "m := array_append(m, 'saldo_incoerente');" "$NUL" "mbr \"$CR valor_recebido=-50 $L1\" 1 saldo_incoerente" 0
sabota parcial_status     "ELSIF r.status_titulo IN ('PAGTO PARCIAL', 'PARCIAL') THEN
    m := array_append(m, 'pagamento_parcial');" "ELSIF false THEN NULL;" "mbr \"$CR status_titulo='PAGTO PARCIAL' $L1\" 1 pagamento_parcial" 0
sabota status_ambiguo     "m := array_append(m, 'status_ambiguo');" "$NUL" "mbr \"$CR status_titulo='ABERTO' $L1\" 1 status_ambiguo" 0
sabota saldo_invalido     "m := array_append(m, 'saldo_invalido');" "$NUL" "mbr \"$CR valor_documento=NULL $L1\" 1 saldo_invalido" 0
sabota datas              "IF NOT v_datas_ok THEN
    m := array_append(m, 'datas_incoerentes');" "IF false THEN NULL;" "mbr \"$CR data_emissao=public.t_hoje()+1 $L1\" 1 datas_incoerentes" 0
sabota emissao_futura     "AND r.data_emissao <= v_hoje" "" "mbr \"$CR data_emissao=public.t_hoje()+1 $L1\" 1 datas_incoerentes" 0
sabota ausente_omie       "m := array_append(m, 'titulo_ausente_omie');" "$NUL" "mbr \"$CR ausente_omie_desde=now() $L1\" 1 titulo_ausente_omie" 0
sabota titulo_fechado     "m := array_append(m, 'titulo_fechado');" "$NUL" "mbr \"$CR status_titulo='RECEBIDO' $L1\" 1 titulo_fechado" 0
# a F2 ausente: sabotar o motivo deixa o pagamento AGRUPADO (sem casamento por valor) passar como fresco
sabota conciliacao        "m := array_append(m, 'conciliacao_por_titulo_ausente');" "$NUL" "mbr \"UPDATE public.banco_extrato_linha SET valor_centavos=177777; CREATE OR REPLACE FUNCTION private.cobranca_conciliacao_titulo_ok(p_company text, p_omie_codigo_lancamento bigint) RETURNS boolean LANGUAGE sql AS \\\$f\\\$ SELECT false \\\$f\\\$;\" 1 conciliacao_por_titulo_ausente" 0
# controles das 4 defesas de conta com a migration VERDADEIRA (stub de contato = false de novo)
eq "C1 controle: sem contato verificado" "$(CM 100 sem_contato_verificado)" "true"
eq "C2 controle: caso em disputa" "$(CM 200 caso_disputa)" "true"
eq "C3 controle: promessa vigente" "$(CM 300 promessa_vigente)" "true"
eq "C4 controle: divida antiga" "$(CM 400 divida_antiga)" "true"
sabota sem_contato        "m := array_append(m, 'sem_contato_verificado');" "$NUL" "CM 100 sem_contato_verificado" false
sabota caso_disputa       "m := array_append(m, 'caso_' || v_estado);" "$NUL" "CM 200 caso_disputa" false
sabota promessa           "m := array_append(m, 'promessa_vigente');" "$NUL" "CM 300 promessa_vigente" false
sabota divida_antiga      "m := array_append(m, 'divida_antiga');" "$NUL" "CM 400 divida_antiga" false
# reivindicação (controles verdes na MESMA invocação)
eq "S0 controle reivindicação: baixa com envio ativo cancela" "$(RV_SQL 600 true)" "cancelado_revalidacao"
eq "S0b controle reivindicação: 100 com kill-switch" "$(RV_SQL 100 false)" "kill_switch"
eq "S0c controle reivindicação: 100 elegível e ativo" "$(RV_SQL 100 true)" "reivindicado"
sabota revalidacao        "IF cardinality(v_motivos) > 0 THEN" "IF false THEN" "RV_SQL 600 true" reivindicado
sabota kill_switch        "IF NOT coalesce(v_ativo, false) THEN" "IF false THEN" "RV_SQL 100 false" reivindicado
sabota titulo_mudou       "v_motivos := array_append(v_motivos, 'titulo_mudou');" "$NUL" "RV_SQL 100 true \"$MUDOU\"" reivindicado
eq "S-total de sabotagens executadas" "$NSAB" "36"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
