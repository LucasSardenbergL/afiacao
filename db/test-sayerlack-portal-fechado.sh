#!/usr/bin/env bash
# PROVA — a Sayerlack não recebe sugestão com o portal fechado (20261227200000_reposicao_sayerlack_portal_fechado.sql):
#   J · a janela no banco = a do disparo (janela-portal.ts), de meia em meia hora por 9 dias, e só para a Sayerlack da OBEN;
#   M · motor REAL: fechado pula só a Sayerlack; aberto compra os dois; pendente de sábado some, aprovado fica;
#   L · compra evitada por suspensão não conta a Sayerlack na janela; R · o reenvio automático espera o recálculo;
#   O · gerador REAL de oportunidade: a mesma regra;
#   e as sabotagens, uma por vez, com controle;
#   T · a 20261227230000 por cima: a mesma janela para TODOS os fornecedores da OBEN;
#   U · a 20261228000000 por cima: os outros param o sábado inteiro, a Sayerlack segue até 12:00.
# Schema da prod (snapshot). A hora é a única coisa trocada: um embrulho troca o now() pela hora do teste e chama a função real.
#
# Rodar: bash db/test-sayerlack-portal-fechado.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5719}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_TODOS="$M/20261227230000_reposicao_fim_de_semana_sem_compra.sql"
MIG_SABADO="$M/20261228000000_reposicao_sabado_inteiro_so_sayerlack.sql"
MIG_ANTES="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_OPORT="$M/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
MIG_TRAVAS="$M/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_RETRY="$M/20261224235500_reposicao_falha_recomprada_saidas.sql"
MIG_RECOMPRADA="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_PILOTO="$M/20261206180000_tint_politica_wp_pre_piloto.sql"
JANELA_TS="$REPO_ROOT/supabase/functions/disparar-pedidos-aprovados/janela-portal.ts"
TOTAL_ESPERADO=67

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-portal-fechado.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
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
# O banco como está em prod antes desta migration (a PRE confere o md5 dos dois geradores).
P -q -c "CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente', UNIQUE (empresa, sku_codigo_antigo, status));" >/dev/null
P -q >/dev/null <<'SQL'
CREATE SCHEMA IF NOT EXISTS net; CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name text, decrypted_secret text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
SQL
P -q --single-transaction -f "$M/20261119100000_calendario_operacao.sql" >/dev/null
{ sed -n '/^CREATE OR REPLACE FUNCTION public.gerar_pedidos_sugeridos_ciclo/,$p' "$MIG_ANTES"
  so_funcao "$MIG_PILOTO" tint_politica_wp_skus_piloto; so_funcao "$MIG_TRAVAS" oportunidade_sku_bloqueio
  so_funcao "$MIG_OPORT" oportunidade_proximo_dia_util
  so_funcao "$MIG_RECOMPRADA" reposicao_falha_recomprada; so_funcao "$MIG_RETRY" sayerlack_retry_orfaos
  so_funcao "$MIG_ANTES" gerar_pedidos_oportunidade_ciclo; } > "$TMPD/antes.sql"
P -q -f "$TMPD/antes.sql" >/dev/null
P -q >/dev/null <<'SQL'
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO service_role;
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text,date,text[]) TO authenticated;
REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated;
CREATE TABLE public.oferta_teste AS SELECT * FROM public.v_oportunidade_economica_hoje LIMIT 0;
DROP VIEW public.v_oportunidade_economica_hoje CASCADE;
CREATE VIEW public.v_oportunidade_economica_hoje AS SELECT * FROM public.oferta_teste;
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido)
 VALUES ('OBEN','RENNER SAYERLACK S/A',interval '10 hours'),('OBEN','MIRKA BRASIL LTDA',interval '10 hours');
-- 820001 Sayerlack · 820002 Mirka, os dois zerados e abaixo do ponto
CREATE TABLE public.par_teste AS SELECT * FROM (VALUES (820001::bigint,'RENNER SAYERLACK S/A'),(820002,'MIRKA BRASIL LTDA')) v(s,f);
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
 SELECT s, 'P'||s, 'oben', 'ITEM '||s, 'Vernizes', true, '00' FROM public.par_teste;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN', s, 'ITEM', f, 10, 14, true, 'automatica' FROM public.par_teste;
INSERT INTO public.sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN', s::text, 0, 0, 'ListarPosEstoque', now() FROM public.par_teste;
INSERT INTO public.oferta_teste (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, cenario, desconto_total_perc, aumento_evitado_perc, preco_item_eoq, aumentos_json, demanda_diaria, qtde_base, qtde_oportunidade, economia_bruta_estimada, custo_capital_efetivo_perc)
 SELECT 'OBEN', s, 'ITEM', f, 'aumento_apenas', 8, 8, 10, '[[{"aumento_id":1}]]', 1, 14, 30, 24, 12 FROM public.par_teste;
SQL

limpa() { P -q -c "SET session_replication_role=replica; DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.reposicao_motor_run;" >/dev/null; }
# Gerador com o relógio em $2 (hora de SP). $1 motor|oport · $3 data do ciclo (padrão: a de $2).
gera() {
  local f=gerar_pedidos_sugeridos_ciclo; [ "$1" = motor ] || f=gerar_pedidos_oportunidade_ciclo
  P -Atc "SET teste.agora='$2-03'; SELECT 1 FROM public.$f('OBEN', '${3:-${2%% *}}');" >/dev/null 2>"$TMPD/g.err" || { echo "ERRO $(head -c 250 "$TMPD/g.err")"; return 0; }
}
# "S=qtde M=qtde cab=pedidos vivos"
foto() { P -Atc "SELECT 'S='||COALESCE(sum(i.qtde_final) FILTER (WHERE i.sku_codigo_omie='820001'),0)::int||' M='||COALESCE(sum(i.qtde_final) FILTER (WHERE i.sku_codigo_omie='820002'),0)::int||' cab='||count(DISTINCT s.id) FROM public.pedido_compra_sugerido s LEFT JOIN public.pedido_compra_item i ON i.pedido_id=s.id WHERE s.status NOT LIKE 'expirado%'"; }
# Reenvio automático com o último cálculo do motor em $1 (hora de SP; vazio = nunca calculou) e um pedido em $2 parado no portal.
reenvio() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, portal_tentativas, aprovado_em)
 VALUES (900,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE-1,'$2','normal',100,1,'pendente_envio_portal',0,now()-interval '1 day');
INSERT INTO public.reposicao_motor_run (run_id, empresa, data_ciclo, pedidos_gerados, skus_incluidos, criado_em)
 SELECT gen_random_uuid(),'OBEN','2026-12-27',0,0,t::timestamptz FROM (SELECT NULLIF('$1','')||'-03' AS t) x WHERE t IS NOT NULL;
SQL
  P -Atc "SELECT COALESCE(public.sayerlack_retry_orfaos()->>'disparado','ninguem')"
}
evitado() { # $1 hora: Sayerlack e Mirka suspensas; quem o log diz que a suspensão evitou
  P -q -c "DELETE FROM public.reposicao_compra_suspensa_log; INSERT INTO public.reposicao_compra_suspensa (empresa, sku_codigo_omie, motivo, origem, revisar_em) SELECT 'OBEN', s, 'teste da prova', 'envelope', CURRENT_DATE + 30 FROM public.par_teste" >/dev/null
  gera motor "$1"; P -Atc "SELECT COALESCE(string_agg(sku_codigo_omie,' ' ORDER BY sku_codigo_omie),'nada') FROM public.reposicao_compra_suspensa_log"
  P -q -c "DELETE FROM public.reposicao_compra_suspensa" >/dev/null
}
# 2026-12-26 sábado · 27 domingo · 28 segunda · 29 terça
caso() {
  limpa
  case "$1" in
    M1) gera motor "2026-12-27 09:15"; foto ;;
    M2) gera motor "2026-12-29 09:15"; foto ;;
    M3) gera motor "2026-12-28 06:15"; foto ;;
    M4) gera motor "2026-12-26 11:15"; foto; gera motor "2026-12-26 13:15"; foto ;;
    M5) gera motor "2026-12-26 11:15"; P -q -c "UPDATE public.pedido_compra_sugerido SET status='aprovado_aguardando_disparo', aprovado_em=now()" >/dev/null; gera motor "2026-12-26 13:15"; foto ;;
    M6) gera motor "2026-12-27 09:15" 2026-12-28; foto ;;
    M7) gera motor "2026-12-27 09:15"; P -Atc "SELECT pedidos_gerados||' '||skus_incluidos FROM public.reposicao_motor_run" ;;
    M8) gera motor "2026-12-26 13:15"; gera motor "2026-12-27 09:15"; gera motor "2026-12-28 06:15"; foto ;;
    O1) gera oport "2026-12-27 08:05"; foto ;;
    O2) gera oport "2026-12-29 08:05"; foto ;;
    L1) evitado "2026-12-27 09:15" ;;
    L2) evitado "2026-12-29 09:15" ;;
    R1) reenvio "2026-12-27 17:15" falha_envio ;;
    R2) reenvio "2026-12-28 06:15" falha_envio ;;
    R3) reenvio "2026-12-27 17:15" aprovado_aguardando_disparo ;;
    R4) reenvio "" falha_envio ;;
  esac
}
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[A-Z0-9]+) FALHOU' "$TMPD/ap.out" | head -1 || { echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; }; fi; }
# A função real sai de lado; o embrulho devolve o que ela diria no relógio do teste. Quem passar outra coisa que não now()
# (ex.: a data do ciclo) é respondido pelo que passou, e o M6 vê.
embrulha() { P -q >/dev/null <<'SQL'
DROP FUNCTION IF EXISTS public.portal_real(text,text,timestamptz);
ALTER FUNCTION public.reposicao_portal_fechado_para(text,text,timestamptz) RENAME TO portal_real;
CREATE FUNCTION public.reposicao_portal_fechado_para(e text, f text, m timestamptz) RETURNS boolean LANGUAGE sql STABLE AS
 $$ SELECT public.portal_real(e, f, CASE WHEN m = now() THEN current_setting('teste.agora')::timestamptz ELSE m END) $$;
SQL
}
desembrulha() { P -q -c "DROP FUNCTION public.reposicao_portal_fechado_para(text,text,timestamptz); ALTER FUNCTION public.portal_real(text,text,timestamptz) RENAME TO reposicao_portal_fechado_para;" >/dev/null; }

echo "── antes da migration: a brecha existe (senão a prova não mede nada) ──"
eq A1 "domingo: o motor sugere Sayerlack" "$(caso M1)" "S=14 M=14 cab=2"
eq A2 "domingo: a oportunidade sugere Sayerlack" "$(caso O1)" "S=30 M=30 cab=2"

echo "── a migration real ──"
eq P1 "aplica" "$(aplica "$MIG")" "APLICOU"
eq P2 "aplica de novo" "$(aplica "$MIG")" "APLICOU"
eq P3 "anon não executa a janela; authenticated e service_role sim" "$(P -Atc "SELECT string_agg(has_function_privilege(r,'public.reposicao_portal_fechado_para(text,text,timestamptz)','EXECUTE')::text,' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','service_role']) r")" "false true true"

echo "── a janela ──"
# 9 dias de meia em meia hora, mais o segundo antes de cada hora: SQL × a função que o disparo usa.
GRADE="SELECT to_char(t AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') FROM (SELECT g AS t FROM generate_series('2026-12-24 00:00-03'::timestamptz,'2027-01-02 00:00-03','30 min') g UNION SELECT g - interval '1 second' FROM generate_series('2026-12-24 00:00-03'::timestamptz,'2027-01-02 00:00-03','1 hour') g) x ORDER BY 1"
P -Atc "$GRADE" > "$TMPD/horas.txt"
P -Atc "SELECT public.reposicao_portal_fechado_para('OBEN','RENNER SAYERLACK S/A', h::timestamptz) FROM ($GRADE) q(h) ORDER BY h" | sed 's/^t$/true/;s/^f$/false/' > "$TMPD/sql.txt"
cat > "$TMPD/ts.mjs" <<JS
import { readFileSync } from "node:fs";
const { portalSayerlackFechado } = await import("$JANELA_TS");
for (const h of readFileSync("$TMPD/horas.txt", "utf8").trim().split("\n")) console.log(String(portalSayerlackFechado(new Date(h))));
JS
if command -v bun >/dev/null; then bun "$TMPD/ts.mjs" > "$TMPD/ts.txt"; else node --experimental-strip-types "$TMPD/ts.mjs" > "$TMPD/ts.txt"; fi
eq J1 "as duas janelas dizem o mesmo em todos os instantes" "$(wc -l < "$TMPD/ts.txt" | tr -d ' ') $(cmp "$TMPD/sql.txt" "$TMPD/ts.txt" >/dev/null 2>&1 && echo iguais || echo diferem)" "650 iguais"
eq J2 "a grade tem fechado e aberto" "$(sort -u "$TMPD/sql.txt" | tr '\n' ' ')" "false true "
eq J3 "outro fornecedor, outra empresa, NULL: nunca fechado" "$(P -Atc "SELECT string_agg(public.reposicao_portal_fechado_para(e,f,'2026-12-27 12:00-03')::text,' ' ORDER BY n) FROM (VALUES (1,'OBEN','MIRKA BRASIL LTDA'),(2,'COLACOR','RENNER SAYERLACK S/A'),(3,'OBEN',NULL),(4,NULL,'RENNER SAYERLACK S/A')) v(n,e,f)")" "false false false false"

echo "── os geradores ──"
embrulha
eq M1 "domingo: só o outro fornecedor, sem cabeçalho vazio" "$(caso M1)" "S=0 M=14 cab=1"
eq M2 "terça: os dois" "$(caso M2)" "S=14 M=14 cab=2"
eq M3 "segunda 06:15: os dois" "$(caso M3)" "S=14 M=14 cab=2"
eq M4 "sábado: 11:15 os dois, 13:15 o pendente da Sayerlack sai" "$(caso M4 | tr '\n' '|')" "S=14 M=14 cab=2|S=0 M=14 cab=1|"
eq M5 "sábado: o aprovado de manhã fica" "$(caso M5)" "S=14 M=14 cab=2"
eq M6 "domingo com ciclo de segunda: vale a hora de quem pede" "$(caso M6)" "S=0 M=14 cab=1"
eq M7 "a rodada de domingo se registra com o que gerou" "$(caso M7)" "1 1"
eq M8 "fim de semana inteiro: segunda volta com a necessidade cheia" "$(caso M8)" "S=14 M=14 cab=2"
eq O1 "oportunidade no domingo: só o outro" "$(caso O1)" "S=0 M=30 cab=1"
eq O2 "oportunidade na terça: os dois" "$(caso O2)" "S=30 M=30 cab=2"
eq L1 "domingo: a suspensão da Sayerlack não conta como compra evitada" "$(caso L1)" "820002"
eq L2 "terça: conta as duas" "$(caso L2)" "820001 820002"

echo "── sabotagens (uma por vez, com controle verde ao lado) ──"
sabota() { # $1 função | $2 trecho | $3 no lugar
  so_funcao "$MIG" "$1" > "$TMPD/f.sql"
  python3 - "$TMPD/f.sql" "$2" "$3" <<'PY'
import sys
p,a,b=sys.argv[1:]; t=open(p,encoding='utf-8').read()
if t.count(a)!=1: sys.exit('INFRA: trecho da sabotagem aparece %d vezes'%t.count(a))
open(p,'w',encoding='utf-8').write(t.replace(a,b))
PY
  P -q -f "$TMPD/f.sql" >/dev/null
}
restaura() { so_funcao "$MIG" "$1" > "$TMPD/f.sql"; P -q -f "$TMPD/f.sql" >/dev/null; }
MOT=gerar_pedidos_sugeridos_ciclo; OPO=gerar_pedidos_oportunidade_ciclo
ANT="sugere (Lucas, 2026-12-27). now() e não p_data_ciclo: vale a hora de quem pede.
      "
FM="${ANT}AND NOT public.reposicao_portal_fechado_para(sn.empresa, sn.fornecedor_nome, now())"
FO="AND NOT public.reposicao_portal_fechado_para(voeh.empresa, voeh.fornecedor_nome, now())"
FM_DATA="${ANT}AND NOT public.reposicao_portal_fechado_para(sn.empresa, sn.fornecedor_nome, p_data_ciclo + time '12:00')"
FM_FORN="${ANT}AND NOT public.reposicao_portal_fechado_para(sn.empresa, 'RENNER SAYERLACK S/A', now())"
sabota $MOT "$FM" "$ANT";                              eq S1 "motor sem o filtro: domingo volta a sugerir (terça igual)" "$(caso M1) $(caso M2)" "S=14 M=14 cab=2 S=14 M=14 cab=2"; restaura $MOT
sabota $MOT "$FM" "$FM_DATA"; eq S2 "motor pela data do ciclo: domingo pede segunda e sugere" "$(caso M6)" "S=14 M=14 cab=2"; restaura $MOT
sabota $MOT "$FM" "$FM_FORN"; eq S3 "motor sem olhar o fornecedor: domingo cala todos" "$(caso M1)" "S=0 M=0 cab=0"; restaura $MOT
sabota $OPO "$FO" "";                              eq S4 "oportunidade sem o filtro: domingo volta a sugerir" "$(caso O1)" "S=30 M=30 cab=2"; restaura $OPO
eq S5 "controle: restaurado, os dois respeitam" "$(caso M1) $(caso O1)" "S=0 M=14 cab=1 S=0 M=30 cab=1"
desembrulha
echo "── o reenvio automático ──"
eq R1 "falha, último cálculo com o portal fechado: espera" "$(caso R1)" "ninguem"
eq R2 "falha, já recalculado depois da reabertura: sai" "$(caso R2)" "900"
eq R3 "aprovado que nunca falhou não espera" "$(caso R3)" "900"
eq R4 "nenhum cálculo registrado: não trava" "$(caso R4)" "900"
sabota sayerlack_retry_orfaos "AND NOT (status = 'falha_envio'" "AND NOT (false"; eq S9 "sem a espera: sai antes do recálculo" "$(caso R1)" "900"; restaura sayerlack_retry_orfaos
eq S9c "controle: restaurado, espera" "$(caso R1)" "ninguem"
mutada() { python3 - "${3:-$MIG}" "$TMPD/mut.sql" "$1" "$2" <<'PY'
import sys
o,d,a,b=sys.argv[1:]; t=open(o,encoding='utf-8').read()
if t.count(a)!=1: sys.exit('INFRA: trecho da mutação aparece %d vezes'%t.count(a))
open(d,'w',encoding='utf-8').write(t.replace(a,b))
PY
aplica "$TMPD/mut.sql"; }
eq S6 "janela começando às 13h: a PÓS aborta" "$(mutada "extract(hour FROM sp.t) >= 12" "extract(hour FROM sp.t) >= 13")" "POS-PF3 FALHOU"
eq S7 "janela em UTC: a PÓS aborta" "$(mutada "p_momento AT TIME ZONE 'America/Sao_Paulo' AS t" "p_momento AT TIME ZONE 'UTC' AS t")" "POS-PF3 FALHOU"

echo "── todos os fornecedores (20261227230000) ──"
JAN=reposicao_portal_fechado_para
eq T1 "aplica" "$(aplica "$MIG_TODOS")" "APLICOU"
eq T2 "aplica de novo" "$(aplica "$MIG_TODOS")" "APLICOU"
eq T3 "anon não executa; authenticated e service_role sim" "$(P -Atc "SELECT string_agg(has_function_privilege(r,'public.$JAN(text,text,timestamptz)','EXECUTE')::text,' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','service_role']) r")" "false true true"
P -Atc "SELECT public.$JAN('OBEN','MIRKA BRASIL LTDA', h::timestamptz) FROM ($GRADE) q(h) ORDER BY h" | sed 's/^t$/true/;s/^f$/false/' > "$TMPD/todos.txt"
eq T4 "a janela do outro fornecedor = a do disparo da Sayerlack, em todos os instantes" "$(wc -l < "$TMPD/todos.txt" | tr -d ' ') $(cmp "$TMPD/todos.txt" "$TMPD/ts.txt" >/dev/null 2>&1 && echo iguais || echo diferem)" "650 iguais"
eq T5 "outra empresa e NULL: nunca pausado" "$(P -Atc "SELECT string_agg(public.$JAN(e,f,m::timestamptz)::text,' ' ORDER BY n) FROM (VALUES (1,'COLACOR','MIRKA BRASIL LTDA','2026-12-27 12:00-03'),(2,'OBEN',NULL,'2026-12-27 12:00-03'),(3,NULL,'MIRKA BRASIL LTDA','2026-12-27 12:00-03'),(4,'OBEN','MIRKA BRASIL LTDA',NULL)) v(n,e,f,m)")" "false false false false"
embrulha
eq T6 "domingo: ninguém, nem cabeçalho vazio" "$(caso M1)" "S=0 M=0 cab=0"
eq T7 "terça: os dois" "$(caso M2)" "S=14 M=14 cab=2"
eq T8 "sábado: 11:15 os dois, 13:15 os pendentes saem" "$(caso M4 | tr '\n' '|')" "S=14 M=14 cab=2|S=0 M=0 cab=0|"
eq T9 "sábado: os aprovados de manhã ficam" "$(caso M5)" "S=14 M=14 cab=2"
eq T10 "fim de semana inteiro: segunda 06:15 volta com a necessidade cheia" "$(caso M8)" "S=14 M=14 cab=2"
eq T11 "a rodada de domingo se registra, com zero" "$(caso M7)" "0 0"
eq T12 "oportunidade no domingo: ninguém" "$(caso O1)" "S=0 M=0 cab=0"
eq T13 "oportunidade na terça: os dois" "$(caso O2)" "S=30 M=30 cab=2"
eq T14 "domingo: a suspensão não conta compra evitada de ninguém" "$(caso L1)" "nada"
desembrulha
eq T15 "o reenvio da Sayerlack segue como era: espera, e depois do recálculo sai" "$(caso R1) $(caso R2)" "ninguem 900"
eq T16 "sabotagem: voltar a olhar só a Sayerlack, a PÓS aborta" "$(mutada "p_fornecedor_nome IS NOT NULL" "p_fornecedor_nome ILIKE '%SAYERLACK%'" "$MIG_TODOS")" "POS-FS2 FALHOU"
eq T17 "sabotagem: segunda abrindo às 7h, a PÓS aborta" "$(mutada "extract(hour FROM sp.t) < 6" "extract(hour FROM sp.t) < 7" "$MIG_TODOS")" "POS-FS2 FALHOU"

echo "── sábado inteiro (20261228000000) ──"
eq U1 "aplica" "$(aplica "$MIG_SABADO")" "APLICOU"
eq U2 "aplica de novo" "$(aplica "$MIG_SABADO")" "APLICOU"
eq U3 "anon não executa; authenticated e service_role sim" "$(P -Atc "SELECT string_agg(has_function_privilege(r,'public.$JAN(text,text,timestamptz)','EXECUTE')::text,' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','service_role']) r")" "false true true"
sed "s/portalSayerlackFechado/outrosFornecedoresFechados/g" "$TMPD/ts.mjs" > "$TMPD/ts2.mjs"
if command -v bun >/dev/null; then bun "$TMPD/ts2.mjs" > "$TMPD/ts2.txt"; else node --experimental-strip-types "$TMPD/ts2.mjs" > "$TMPD/ts2.txt"; fi
P -Atc "SELECT public.$JAN('OBEN','MIRKA BRASIL LTDA', h::timestamptz) FROM ($GRADE) q(h) ORDER BY h" | sed 's/^t$/true/;s/^f$/false/' > "$TMPD/outros.txt"
P -Atc "SELECT public.$JAN('OBEN','RENNER SAYERLACK S/A', h::timestamptz) FROM ($GRADE) q(h) ORDER BY h" | sed 's/^t$/true/;s/^f$/false/' > "$TMPD/say.txt"
eq U4 "outros: a janela do banco = a do disparo, em todos os instantes" "$(wc -l < "$TMPD/ts2.txt" | tr -d ' ') $(cmp "$TMPD/outros.txt" "$TMPD/ts2.txt" >/dev/null 2>&1 && echo iguais || echo diferem)" "650 iguais"
eq U5 "Sayerlack: a janela não mudou" "$(cmp "$TMPD/say.txt" "$TMPD/ts.txt" >/dev/null 2>&1 && echo iguais || echo diferem)" "iguais"
eq U6 "as duas janelas são diferentes entre si (senão U4 e U5 não medem nada)" "$(cmp "$TMPD/ts.txt" "$TMPD/ts2.txt" >/dev/null 2>&1 && echo iguais || echo diferem)" "diferem"
embrulha
sabado() { limpa; gera motor "2026-12-25 17:15"; foto; gera motor "2026-12-26 06:15"; foto; gera motor "2026-12-26 13:15"; foto; gera motor "2026-12-28 06:15"; foto; }
eq U7 "sexta os dois; sábado cedo só a Sayerlack; 13:15 ninguém; segunda os dois" "$(sabado | tr '\n' '|')" "S=14 M=14 cab=2|S=14 M=0 cab=1|S=0 M=0 cab=0|S=14 M=14 cab=2|"
limpa; gera motor "2026-12-25 17:15"; P -q -c "UPDATE public.pedido_compra_sugerido SET status='aprovado_aguardando_disparo', aprovado_em=now()" >/dev/null; gera motor "2026-12-26 06:15"
eq U8 "o aprovado na sexta fica no sábado" "$(foto)" "S=14 M=14 cab=2"
limpa; gera oport "2026-12-26 08:05"
eq U9 "oportunidade no sábado cedo: só a Sayerlack" "$(foto)" "S=30 M=0 cab=1"
eq U10 "domingo: ninguém" "$(caso M1)" "S=0 M=0 cab=0"
eq U11 "sábado cedo: a suspensão só conta compra evitada da Sayerlack" "$(evitado "2026-12-26 09:15")" "820001"
desembrulha
eq U12 "o reenvio da Sayerlack segue como era" "$(caso R1) $(caso R2)" "ninguem 900"
eq U13 "sabotagem: sábado só a partir das 12h para todos, a PÓS aborta" "$(mutada "p_fornecedor_nome NOT ILIKE '%SAYERLACK%' OR " "" "$MIG_SABADO")" "POS-SI2 FALHOU"
eq U14 "sabotagem: Sayerlack também parada no sábado cedo, a PÓS aborta" "$(mutada "p_fornecedor_nome NOT ILIKE '%SAYERLACK%' OR extract(hour FROM sp.t) >= 12" "true" "$MIG_SABADO")" "POS-SI2 FALHOU"
P -q -c "CREATE OR REPLACE FUNCTION public.$JAN(p_empresa text, p_fornecedor_nome text, p_momento timestamptz) RETURNS boolean LANGUAGE sql STABLE AS 'SELECT false'" >/dev/null
eq T18 "janela de outra sessão em prod: a PRE aborta" "$(aplica "$MIG_TODOS")" "PRE FALHOU"
eq U15 "idem na do sábado inteiro" "$(aplica "$MIG_SABADO")" "PRE FALHOU"

P -q -c "CREATE OR REPLACE FUNCTION public.$MOT(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date) RETURNS TABLE(pedidos_gerados integer, skus_incluidos integer, valor_total_ciclo numeric, bloqueados integer) LANGUAGE sql AS 'SELECT 0,0,0::numeric,0'" >/dev/null
eq S8 "motor de outra sessão em prod: a PRE aborta" "$(aplica "$MIG")" "PRE FALHOU"

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ $((PASS+FAIL)) -eq "$TOTAL_ESPERADO" ] || exit 1
echo "PORTAL-FECHADO-PROVA-OK"
