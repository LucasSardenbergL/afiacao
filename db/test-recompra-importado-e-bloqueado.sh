#!/usr/bin/env bash
# PROVA — o que já foi recomprado não é aprovado nem disparado, também quando a recompra foi importada do portal ou quando o
# pedido estava bloqueado (20270101170000_reposicao_recompra_importado_e_bloqueado.sql):
#   A · antes: as duas brechas existem;   R · depois: recusa, e o pedido fica intacto;   P · o que não pode mudar;
#   C · corrida com o motor;   S · sabotagens, uma por vez, com controle;   G · a migration recusa o que não conhece.
# Schema da prod (snapshot) e funções reais.
#
# Rodar: bash db/test-recompra-importado-e-bloqueado.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6691}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20270101170000_reposicao_recompra_importado_e_bloqueado.sql"
MIG_ANTES="$M/20261231190000_reposicao_split_recusa_disparo_pendente.sql"
MIG_SELO="$M/20260906170000_reposicao_selo_aprovacao_m1_expandir.sql"
MIG_CLAIM="$M/20261229170000_reposicao_disparo_sem_desfecho_segura_compra.sql"
TOTAL_ESPERADO=70

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-recompra-imp.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c fsync=off -c synchronous_commit=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null || { echo "INFRA: o Postgres não subiu"; tail -5 "$TMPD/pg.log"; exit 1; }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d postgres -q -c "ALTER DATABASE prove SET lc_messages='$HARNESS_LC';"
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
PASS=0; FAIL=0
eq() {
  if [ "$3" = "$4" ]; then PASS=$((PASS+1)); echo "  ✅ $1 OK — $2"
  else FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — $2: esperado [$4], veio [$(printf '%s' "$3" | tr '\n' ' ' | head -c 300)]"; fi
}

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$TMPD/snap.sql" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
so_funcao() { # $1 arquivo | $2 função → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}
# colunas e tabelas de prod que o snapshot ainda não traz e o claim lê
P -q >/dev/null 2>&1 <<'SQL'
CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente');
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS portal_situacao_codigo text, ADD COLUMN IF NOT EXISTS portal_situacao_protocolo text,
  ADD COLUMN IF NOT EXISTS portal_situacao_em timestamptz, ADD COLUMN IF NOT EXISTS portal_divergencia_aberta_id bigint,
  ADD COLUMN IF NOT EXISTS importado_portal_em timestamptz, ADD COLUMN IF NOT EXISTS importado_portal_lido_de timestamptz,
  ADD COLUMN IF NOT EXISTS disparo_claim_ultimo_em timestamptz;
CREATE TABLE IF NOT EXISTS public.sayerlack_portal_evidencia (id bigserial PRIMARY KEY, protocolo text, situacao_codigo text, lido_de timestamptz, lido_ate timestamptz);
SQL
so_funcao "$MIG_ANTES" reposicao_falha_recomprada > "$TMPD/fr-antes.sql"
so_funcao "$MIG_SELO" aprovar_pedido_sugerido > "$TMPD/ap-antes.sql"
so_funcao "$MIG_CLAIM" reposicao_claim_disparo > "$TMPD/claim.sql"
P -q -f "$TMPD/fr-antes.sql" -f "$TMPD/ap-antes.sql" -f "$TMPD/claim.sql" >/dev/null
P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.reposicao_falha_recomprada(bigint[]), public.aprovar_pedido_sugerido(bigint,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]), public.aprovar_pedido_sugerido(bigint,text,jsonb) TO authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role; ALTER ROLE service_role BYPASSRLS;
SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido','id'), 1000);
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, ativo) SELECT 'OBEN','RENNER SAYERLACK S/A', (840000+g)::text, 'X'||g, true FROM generate_series(1,5) g;
SQL

# #700 (D0, 2 itens) e #800 (mais novo, 1 item em comum), horários fixos. $1 = colunas do 700 | $2 = colunas do 800 | $3 = SKU do 800
cena() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.sku_substituicao;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, criado_em, aprovado_em)
 VALUES (700,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-28','aprovado_aguardando_disparo','normal',20,2,'nao_aplicavel','2026-12-28 12:00+00','2026-12-28 13:00+00'),
        (800,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','disparado','normal',10,1,'nao_aplicavel','2026-12-29 12:00+00','2026-12-29 12:00+00');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario)
 VALUES (700,'840001',1,1,10),(700,'840002',1,1,10),(800,'${3:-840001}',1,1,10);
UPDATE public.pedido_compra_sugerido SET ${1:-num_skus=2} WHERE id=700;
UPDATE public.pedido_compra_sugerido SET ${2:-num_skus=1} WHERE id=800;
SQL
}
# troca o id de um pedido. $1 = de | $2 = para | $3 = colunas a mais
renumera() {
  P -q -c "SET session_replication_role=replica; UPDATE public.pedido_compra_sugerido SET id=$2${3:+, $3} WHERE id=$1; UPDATE public.pedido_compra_item SET pedido_id=$2 WHERE pedido_id=$1" >/dev/null
}
IMP="importado_portal_em='2026-12-29 12:00+00', portal_protocolo='1998000', omie_pedido_compra_numero='9001'"
BLOQ="status='bloqueado_guardrail', aprovado_em=NULL"
PEND="status='pendente_aprovacao', aprovado_em=NULL"
FORA="status='cancelado'"
# depois de renumerar: um #700 bloqueado do mesmo item, ao lado do lote #900
cena2_bloq() {
  P -q -c "SET session_replication_role=replica; INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, criado_em) VALUES (700,'OBEN','RENNER SAYERLACK S/A','2026-12-29','bloqueado_guardrail','normal',10,1,'nao_aplicavel','2026-12-29 12:00+00'); INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (700,'840001',1,1,10)" >/dev/null
}
# DISPARA | RECOMPRADO:<novos> | OUTRO:<resposta>
dispara() {
  P -qAt 2>&1 <<SQL | tail -1
SET ROLE service_role;
SELECT CASE WHEN (r->>'claimed')::boolean THEN 'DISPARA' WHEN r->>'bloqueio'='recomprado' THEN 'RECOMPRADO:'||substring(r->>'motivo' from '#[0-9, #]*[0-9]') ELSE 'OUTRO:'||r::text END
  FROM (SELECT public.reposicao_claim_disparo(${1:-700},'prova') r) x;
SQL
}
# APROVA | DOBRO:<novos> | GERANDO | OUTRO:<resposta>. A aprovação real, com o selo, confirmada.
aprova() {
  P -qAt 2>&1 <<'SQL' | tail -1
SELECT CASE WHEN r->>'status'='ok' THEN 'APROVA' WHEN r->>'error' LIKE '%compraria em dobro%' THEN 'DOBRO:'||substring(r->>'error' from '#[0-9, #]*[0-9]')
            WHEN r->>'error' LIKE '%gerando pedidos%' THEN 'GERANDO' ELSE 'OUTRO:'||r::text END
  FROM (SELECT public.aprovar_pedido_sugerido(700,'prova',NULL::jsonb) r) x;
SQL
}
estado() { P -qAt -c "SELECT status||'|'||(disparo_claim_em IS NULL)||'|'||COALESCE(aprovado_por,'-')||'|'||(aprovacao_selo IS NULL) FROM public.pedido_compra_sugerido WHERE id=700"; }

echo "── A: antes da migration, as brechas existem"
cena "" "$IMP";                                  eq A1 "aprovado, comprado à mão e importado no dia seguinte: disparava" "$(dispara)" DISPARA
cena "$BLOQ" "";                                 eq A2 "bloqueado e recomprado: aceitava aprovação" "$(aprova)" APROVA
eq A3 "…e em seguida disparava" "$(dispara)" DISPARA
cena "$PEND" "$IMP";                             eq A4 "pendente com importado mais novo: aceitava aprovação" "$(aprova)" APROVA

P -q --single-transaction -f "$MIG" >/dev/null
eq G1 "aplica de novo sobre si mesma" "$(P -q --single-transaction -f "$MIG" >/dev/null 2>&1 && echo APLICA)" APLICA

echo "── R: recusa, e o pedido fica intacto"
cena "" "$IMP";                                  eq R1 "aprovado × importado no dia seguinte" "$(dispara)" "RECOMPRADO:#800"
eq R2 "o recusado não ganha marca de disparo" "$(estado)" "aprovado_aguardando_disparo|true|-|true"
cena "aprovado_em='2026-12-29 15:00+00'" "";     eq R3 "aprovado depois de o mais novo nascer" "$(dispara)" "RECOMPRADO:#800"
cena "$BLOQ" "";                                 eq R4 "bloqueado recomprado: aprovação recusada" "$(aprova)" "DOBRO:#800"
eq R5 "…sem selo, sem aprovador, ainda bloqueado" "$(estado)" "bloqueado_guardrail|true|-|true"
cena "$BLOQ" "$PEND";                            eq R6 "bloqueado × sugestão nova ainda pendente" "$(aprova)" "DOBRO:#800"
cena "$PEND" "$IMP";                             eq R7 "pendente × importado mais novo" "$(aprova)" "DOBRO:#800"
cena "" "$IMP" 840009
P -q -c "INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','840001','840009','consolidar_demanda','2026-12-01','aplicada')" >/dev/null
eq R8 "importado pelo código que substituiu o item" "$(dispara)" "RECOMPRADO:#800"
cena "" "$IMP"; renumera 700 900 split_parent_id=700
eq R9 "lote #900 do #700: compara pelo pedido de origem" "$(dispara 900)" "RECOMPRADO:#800"
eq R10 "a função diz o pedido e o item" "$(P -qAt -c "SELECT bloqueado||'|'||pedidos_novos::text||'|'||skus::text FROM public.reposicao_falha_recomprada(ARRAY[900]::bigint[])")" "true|{800}|{840001}"

subst() { P -q -c "INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','840009','840001','consolidar_demanda','2026-12-01','aplicada')" >/dev/null; }
cena "" "$IMP" 840009; subst
eq R11 "pedido no código novo × importado pelo código antigo" "$(dispara)" "RECOMPRADO:#800"
# 840001 e 840008 são embalagens do mesmo produto; 840009 foi substituído pelo 840008
emb() {
  P -q -c "DELETE FROM public.sku_embalagem_equivalencia" >/dev/null
  [ "${1:-}" = limpa ] && return 0
  P -q -c "INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','840009','840008','consolidar_demanda','2026-12-01','aplicada'); SET session_replication_role=replica; INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, unidade_base, ativo) VALUES ('oben','00000000-0000-4000-8000-000000000001','840001',1,'L',true),('oben','00000000-0000-4000-8000-000000000001','840008',4,'L',true)" >/dev/null
}
cena "" "$IMP" 840009; emb
eq R12 "importado pelo código antigo de OUTRA embalagem do item" "$(dispara)" "RECOMPRADO:#800"; emb limpa
# cadeias mais longas (sem o gatilho que hoje recusa cadeia e ciclo: a função tem de terminar mesmo assim). $1 = de-para antigo:novo, separados por espaço | $2 = outra embalagem do 840001
cadeia() {
  local p; P -q -c "DELETE FROM public.sku_embalagem_equivalencia" >/dev/null
  for p in $1; do P -q -c "SET session_replication_role=replica; INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','${p%:*}','${p##*:}','consolidar_demanda','2026-12-01','aplicada')" >/dev/null; done
  [ -z "${2:-}" ] || P -q -c "SET session_replication_role=replica; INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, unidade_base, ativo) VALUES ('oben','00000000-0000-4000-8000-000000000001','840001',1,'L',true),('oben','00000000-0000-4000-8000-000000000001','$2',4,'L',true)" >/dev/null
}
cena "" "$IMP" 840009; cadeia "840007:840009" 840007
eq R14 "importado pelo código novo de OUTRA embalagem do item" "$(dispara)" "RECOMPRADO:#800"
cena "$BLOQ" "" 840009; cadeia "840007:840009" 840007
eq R15 "bloqueado × recompra do motor por esse código novo" "$(aprova)" "DOBRO:#800"; emb limpa
cena "" "$IMP" 840005; cadeia "840001:840009 840005:840009"
eq R16 "dois códigos antigos do mesmo novo" "$(dispara)" "RECOMPRADO:#800"
cena "" "$IMP" 840005; cadeia "840001:840009 840009:840001"
eq R17 "substituição em ciclo termina, e outro item não conta" "$(dispara)" DISPARA
# #800 (12:00) comprou o item, #700 foi aprovado depois (12:30), e só então o #800 virou o lote #900 (13:00)
dividido() {
  cena "aprovado_em='2026-12-29 12:30+00'" "status='split_em_filhos'"
  P -q -c "SET session_replication_role=replica; INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, criado_em, split_parent_id) VALUES (900,'OBEN','RENNER SAYERLACK S/A','2026-12-29','disparado','normal',10,1,'nao_aplicavel','2026-12-29 13:00+00',800); UPDATE public.pedido_compra_item SET pedido_id=900 WHERE pedido_id=800" >/dev/null
}
dividido;                                        eq R13 "o mais novo dividido depois da aprovação" "$(dispara)" "RECOMPRADO:#900"

echo "── P: o que não pode mudar"
cena "" "";                                      eq P1 "mais novo do motor, nascido depois da aprovação: só o que faltava" "$(dispara)" DISPARA
cena "" "$IMP, status='cancelado_humano'";       eq P2 "importado cancelado não conta" "$(dispara)" DISPARA
cena "" "$IMP" 840005;                           eq P3 "importado de outro item" "$(dispara)" DISPARA
cena "" "$IMP"; P -q -c "UPDATE public.pedido_compra_item SET qtde_final=0 WHERE pedido_id=800" >/dev/null
eq P4 "importado com o item zerado" "$(dispara)" DISPARA
cena "" "$IMP"; renumera 800 600
eq P5 "importado ANTES do pedido: o motor já o contou" "$(dispara)" DISPARA
cena "$BLOQ" "" 840005;                          eq P6 "bloqueado sem recompra: aprova" "$(aprova)" APROVA
eq P7 "…e dispara" "$(dispara)" DISPARA
cena "$PEND" "";                                 eq P8 "pendente × mais novo do motor: aprova" "$(aprova)" APROVA
cena "$BLOQ" "$IMP, empresa='COLACOR'";          eq P9 "outra empresa não conta" "$(aprova)" APROVA
cena "portal_protocolo='1997000'" "$IMP";        eq P10 "com protocolo da fábrica: segue como era" "$(dispara)" DISPARA
cena "data_ciclo='2026-12-20'" "";               eq P11 "fora dos 7 dias: segue recusado" "$(dispara)" "RECOMPRADO:#800"
cena "status='falha_envio'" "";                  eq P12 "falha recomprada: segue recusada" "$(dispara)" "RECOMPRADO:#800"

cena "" "" 840009; subst
eq P13 "código antigo num pedido que não é compra à mão: segue como era" "$(dispara)" DISPARA
# #700 (28/12) dividido no lote #900 depois de o motor sugerir o complemento #800: aqui o #800 é quem dispara
LOTE="split_parent_id=650, criado_em='2026-12-29 14:00+00'"
cena "$LOTE" "aprovado_em='2026-12-29 15:00+00', status='aprovado_aguardando_disparo', status_envio_portal='nao_aplicavel', data_ciclo='2026-12-27'"; renumera 700 900
eq P14 "complemento × lote de pedido mais velho" "$(dispara 800)" DISPARA
cena "split_parent_id=650" "$FORA"; renumera 700 900; cena2_bloq
eq P15 "bloqueado × lote de pedido mais velho: aprova" "$(aprova)" APROVA
cena "data_ciclo='2026-12-29', aprovado_em='2026-12-29 12:01+00'" ""
eq P16 "aprovado no meio da rodada do mesmo dia" "$(dispara)" DISPARA

echo "── C: corrida com o motor"
motor() { # segura a trava por $1 s e só então a compra dele (#800) aparece
  P -q >/dev/null 2>&1 <<SQL &
BEGIN; SELECT pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));
SELECT pg_sleep($1);
SET LOCAL session_replication_role=replica; UPDATE public.pedido_compra_sugerido SET status='disparado' WHERE id=800; COMMIT;
SQL
  MPID=$!
  for _ in $(seq 1 50); do
    [ "$(P -qAt -c "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND granted")" -ge 1 ] && return 0
    sleep 0.05
  done
  echo "INFRA: a trava do motor não foi tomada"; exit 1
}
cena "$BLOQ" "$FORA"; motor 1;                   eq C1 "a rodada termina durante a espera: vê a compra dela" "$(aprova)" "DOBRO:#800"; wait "$MPID"
cena "$BLOQ" "$FORA"; motor 5;                   eq C2 "a rodada não termina em 3 s: pede para tentar de novo" "$(aprova)" GERANDO
eq C3 "…e nada mudou" "$(estado)" "bloqueado_guardrail|true|-|true"; wait "$MPID"
cena "$PEND" "$FORA"; motor 5
eq C4 "o pendente não espera o motor: aprova com a trava ainda tomada" "$(aprova)|$(P -qAt -c "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND granted")" "APROVA|1"; wait "$MPID"

echo "── S: sabotagens"
so_funcao "$MIG" reposicao_falha_recomprada > "$TMPD/fr.sql"; so_funcao "$MIG" aprovar_pedido_sugerido > "$TMPD/ap.sql"
sabota() { # $1 arquivo | $2 de | $3 para: troca a 1ª ocorrência, e ela tem de existir
  python3 -c 'import sys
t=open(sys.argv[1],encoding="utf-8").read()
if sys.argv[2] not in t: sys.exit("INFRA: sabotagem nao casou: "+sys.argv[2])
print(t.replace(sys.argv[2],sys.argv[3],1))' "$1" "$2" "$3" > "$TMPD/sab.sql"
  P -q -f "$TMPD/sab.sql" >/dev/null
}
volta() { P -q -f "$TMPD/fr.sql" -f "$TMPD/ap.sql" >/dev/null; }
sabota "$TMPD/fr.sql" "OR n.importado_portal_em IS NOT NULL
                    OR f" "OR f"
cena "" "$IMP";                                  eq S1 "sem o importado, R1 dispara" "$(dispara)" DISPARA
cena "$BLOQ" "";                                 eq S1c "controle: o bloqueado segue recusado" "$(aprova)" "DOBRO:#800"; volta
sabota "$TMPD/fr.sql" "COALESCE(o.criado_em, n.criado_em) < f.aprovado_em)" "false)"
cena "aprovado_em='2026-12-29 15:00+00'" "";     eq S2 "sem o horário da aprovação, R3 dispara" "$(dispara)" DISPARA
cena "" "$IMP";                                  eq S2c "controle: o importado segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "OR f.status = 'bloqueado_guardrail'" ""
cena "$BLOQ" "";                                 eq S3 "sem o bloqueado na regra, R4 aprova" "$(aprova)" APROVA
eq S3c "controle: o disparo ainda o segura, pelo horário" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/ap.sql" "IF v_novos IS NOT NULL THEN" "IF false THEN"
cena "$BLOQ" "";                                 eq S4 "sem a recusa na aprovação, R4 aprova" "$(aprova)" APROVA
eq S4c "controle: o disparo ainda o segura" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/ap.sql" "IF v_pedido.status = 'bloqueado_guardrail' THEN" "IF false THEN"
cena "$BLOQ" "$FORA"; motor 1;                   eq S5 "sem esperar o motor, C1 aprova" "$(aprova)" APROVA; wait "$MPID"
cena "$BLOQ" "";                                 eq S5c "controle: sem corrida, segue recusado" "$(aprova)" "DOBRO:#800"; volta
sabota "$TMPD/fr.sql" "n.id) > COALESCE(f.split_parent_id, f.id)" "n.id) > f.id"
cena "" "$IMP"; renumera 700 900 split_parent_id=700
eq S6 "comparando pelo lote, R9 dispara" "$(dispara 900)" DISPARA
cena "" "$IMP";                                  eq S6c "controle: o pedido inteiro segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "SELECT btrim(s.sku_codigo_novo), btrim(s.sku_codigo_antigo)" "SELECT NULL::text, NULL::text"
cena "" "$IMP" 840009; subst;                    eq S8 "sem o sentido novo→antigo, R11 dispara" "$(dispara)" DISPARA
cena "" "$IMP";                                  eq S8c "controle: pelo mesmo código segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "meu.ativo" "false"
cena "" "$IMP" 840009; emb;                      eq S9 "sem as embalagens, R12 dispara" "$(dispara)" DISPARA; emb limpa
cena "" "$IMP" 840009; subst;                    eq S9c "controle: R11 segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "COALESCE(n.split_parent_id, n.id) >" "n.id >"
cena "split_parent_id=650" "$FORA"; renumera 700 900; cena2_bloq
eq S10 "sem a origem do mais novo, P15 é recusado à toa" "$(aprova)" "DOBRO:#900"; volta
sabota "$TMPD/fr.sql" "f.data_ciclo < n.data_ciclo AND COALESCE" "COALESCE"
cena "data_ciclo='2026-12-29', aprovado_em='2026-12-29 12:01+00'" ""
eq S11 "sem exigir outro ciclo, P16 é recusado à toa" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "v ON v.de = a.sku" "v ON v.de = a.sku AND a.sku = btrim(fi.sku_codigo_omie::text)"
cena "" "$IMP" 840009; emb;                      eq S12 "um passo só em vez da cadeia, R12 dispara" "$(dispara)" DISPARA; emb limpa
cena "" "$IMP" 840009; subst;                    eq S12c "controle: R11 segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
sabota "$TMPD/fr.sql" "COALESCE(o.criado_em, n.criado_em)" "n.criado_em"
dividido;                                        eq S13 "pelo horário do lote, R13 dispara" "$(dispara)" DISPARA
cena "aprovado_em='2026-12-29 15:00+00'" "";     eq S13c "controle: R3 segue recusado" "$(dispara)" "RECOMPRADO:#800"; volta
cena "" "$IMP";                                  eq S7 "restaurada, recusa de novo" "$(dispara)" "RECOMPRADO:#800"

echo "── G: a migration recusa o que não conhece"
recusa() { P -q --single-transaction -f "$MIG" 2>&1 | grep -oE 'PRE FALHOU: public\.[a-z_]+|POS-[0-9] FALHOU' | head -1; }
for par in fr:reposicao_falha_recomprada ap:aprovar_pedido_sugerido; do
  sabota "$TMPD/${par%%:*}.sql" "WHERE " "/* outra sessão */ WHERE "
  eq "G2-${par%%:*}" "corpo de outra sessão: aborta" "$(recusa)" "PRE FALHOU: public.${par#*:}"; volta
done
P -q -c "GRANT EXECUTE ON FUNCTION public.aprovar_pedido_sugerido(bigint,text,jsonb) TO anon" >/dev/null
eq G3 "anon com EXECUTE: aborta" "$(recusa)" "POS-4 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.aprovar_pedido_sugerido(bigint,text,jsonb) FROM anon" >/dev/null
P -q -c "REVOKE EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]) FROM service_role" >/dev/null
eq G5 "service_role sem a trava: aborta" "$(recusa)" "POS-4 FALHOU"
P -q -c "GRANT EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]) TO service_role" >/dev/null
eq G4 "controle: sem isso, aplica" "$(P -q --single-transaction -f "$MIG" >/dev/null 2>&1 && echo APLICA)" APLICA

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || exit 1
echo "RECOMPRA-IMP-BLOQ-PROVA-OK"
