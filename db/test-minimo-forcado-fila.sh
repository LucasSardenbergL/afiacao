#!/usr/bin/env bash
# PROVA — o mínimo forçado desconta o que já está na fila (20261228030000_reposicao_minimo_forcado_desconta_fila.sql):
#   F · o item: fila cheia, parcial, falta de verdade, já despachado, recusado, em envio, incerto, sem mínimo;
#   G · embalagens do grupo, com e sem troca, e a decisão dos concentrados (WP);
#   C · código substituído: abate, compra o resto, já despachado, já vendido, substituição não aplicada;
#   e as sabotagens, uma por vez, com controle. O caso é o mesmo antes e depois: antes, a brecha tem de aparecer.
# Schema da prod (snapshot), função real. Só tint_politica_wp_decisao_em é trocada, para ligar a decisão WP.
#
# Rodar: bash db/test-minimo-forcado-fila.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6653}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261228030000_reposicao_minimo_forcado_desconta_fila.sql"
MIG_ANTES="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_BLOQUEIO="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_OPORT="$M/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
MIG_TRAVAS="$M/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_RETRY="$M/20261224235500_reposicao_falha_recomprada_saidas.sql"
MIG_PILOTO="$M/20261206180000_tint_politica_wp_pre_piloto.sql"
MOT=gerar_pedidos_sugeridos_ciclo
TOTAL_ESPERADO=50

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-minimo-fila.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null || { echo "INFRA: o Postgres não subiu"; tail -5 "$TMPD/pg.log"; exit 1; }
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
# O banco como está em prod antes desta migration (a PRE confere o md5 do motor).
P -q -c "CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente', UNIQUE (empresa, sku_codigo_antigo, status));" >/dev/null
P -q --single-transaction -f "$M/20261119100000_calendario_operacao.sql" >/dev/null
P -q >/dev/null <<'SQL'
CREATE SCHEMA IF NOT EXISTS net; CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name text, decrypted_secret text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
SQL
{ sed -n '/^CREATE OR REPLACE FUNCTION public.gerar_pedidos_sugeridos_ciclo/,$p' "$MIG_BLOQUEIO"
  so_funcao "$MIG_PILOTO" tint_politica_wp_skus_piloto; so_funcao "$MIG_TRAVAS" oportunidade_sku_bloqueio
  so_funcao "$MIG_OPORT" oportunidade_proximo_dia_util
  so_funcao "$MIG_BLOQUEIO" reposicao_falha_recomprada; so_funcao "$MIG_RETRY" sayerlack_retry_orfaos
  so_funcao "$MIG_BLOQUEIO" gerar_pedidos_oportunidade_ciclo; } > "$TMPD/antes.sql"
P -q -f "$TMPD/antes.sql" >/dev/null
P -q >/dev/null <<'SQL'
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO service_role;
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text,date,text[]) TO authenticated;
REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated;
SQL
P -q --single-transaction -f "$MIG_ANTES" >/dev/null
P -q >/dev/null <<'SQL'
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_sugeridos_ciclo(text,date) TO authenticated, service_role;
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido) VALUES ('OBEN','MIRKA BRASIL LTDA',interval '10 hours');
-- 830001 item · 830003/830004 quartinho e galão (4) · 830005 → 830006 código e o que o substituiu. Ponto 10, máximo 14.
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
 SELECT s, 'P'||s, 'oben', 'ITEM '||s, 'Abrasivos', true, '00' FROM unnest(ARRAY[830001,830003,830004,830005,830006]) s;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN', s, 'ITEM', 'MIRKA BRASIL LTDA', 10, 14, false, 'automatica' FROM unnest(ARRAY[830001,830003,830006]) s;
INSERT INTO public.sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN', s::text, 0, 0, 'ListarPosEstoque', now() FROM unnest(ARRAY[830001,830003,830004,830005,830006]) s;
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, unidade_base, ativo) VALUES ('oben','00000000-0000-4000-8000-000000000001',830003,1,'L',true), ('oben','00000000-0000-4000-8000-000000000001',830004,4,'L',true);
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, ativo) SELECT 'OBEN','MIRKA BRASIL LTDA', s::text, 'X'||s, true FROM unnest(ARRAY[830003,830004]) s;
SQL

# $1 item olhado | $2 mínimo | $3 estoque dele | $4 item do pedido na fila ('' = nenhum) | $5 qtde | $6 status | $7 status do portal | $8 nº Omie | $9 protocolo
# Devolve "código×qtde" do que o motor sugeriu, ou "nada".
compra() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido;
UPDATE public.sku_parametros SET habilitado_reposicao_automatica = (sku_codigo_omie = $1), minimo_forcado_manual = NULLIF('$2','')::numeric WHERE empresa='OBEN';
UPDATE public.sku_estoque_atual SET estoque_fisico = CASE WHEN sku_codigo_omie='$1' THEN $3 ELSE 0 END, ultima_sincronizacao=now();
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, omie_pedido_compra_numero, portal_protocolo, aprovado_em)
 SELECT 700,'OBEN','MIRKA BRASIL LTDA',CURRENT_DATE-1,'${6:-aprovado_aguardando_disparo}','normal',100,1,NULLIF('${7:-}',''),NULLIF('${8:-}',''),NULLIF('${9:-}',''),now() WHERE '$4' <> '';
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) SELECT 700,'$4',$5,$5,10 WHERE '$4' <> '';
SQL
  P -Atc "SELECT 1 FROM public.$MOT('OBEN', CURRENT_DATE);" >/dev/null 2>"$TMPD/g.err" || { echo "ERRO $(head -c 250 "$TMPD/g.err")"; return 0; }
  P -Atc "SELECT COALESCE(string_agg(right(sku_codigo_omie,1)||'x'||trim_scale(qtde_final), ' ' ORDER BY sku_codigo_omie),'nada') FROM public.pedido_compra_item WHERE pedido_id<>700"
}
troca() { # preço das duas embalagens: $1 quartinho | $2 galão ('' = sem preço, não troca)
  P -q -c "DELETE FROM public.sku_preco_fornecedor_capturado; INSERT INTO public.sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, preco, status, fonte, capturado_em) SELECT 'oben', s, p, 'ok', 'manual_usuario', now() FROM (VALUES (830003,NULLIF('$1','')::numeric),(830004,NULLIF('$2','')::numeric)) v(s,p) WHERE p IS NOT NULL" >/dev/null
}
wp() { # $1 liga|desliga: físico 6 L + a caminho 4 L (o galão da fila), pela decisão WP
  P -q >/dev/null <<SQL
DELETE FROM public.company_config WHERE key='reposicao_politica_wp_oben_ativo';
INSERT INTO public.company_config (key, value) SELECT 'reposicao_politica_wp_oben_ativo','true' WHERE '$1'='liga';
SQL
}
vendido() { # código antigo: $1 vendido em aberto | $2 físico na posição do Omie (0 0 = limpa)
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.sales_orders WHERE hash_payload='omie_oben_9001'; DELETE FROM public.inventory_position WHERE omie_codigo_produto=830005;
INSERT INTO public.inventory_position (omie_codigo_produto, account, saldo, synced_at) SELECT 830005,'vendas',$2,now() WHERE $1 > 0;
INSERT INTO public.sales_orders (customer_user_id, created_by, account, hash_payload, omie_pedido_id, status, omie_numero_pedido, omie_reconciliado_em, order_date_kpi, items, subtotal, total)
 SELECT gen_random_uuid(), gen_random_uuid(),'oben','omie_oben_9001',9001,'importado','9001',now(),CURRENT_DATE,'[{"omie_codigo_produto":"830005","quantidade":$1}]',0,0 WHERE $1 > 0;
SQL
}
subst() { # pares antigo:novo:status
  P -q -c "DELETE FROM public.sku_substituicao" >/dev/null; local p
  for p in "$@"; do P -q -c "INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','${p%%:*}','$(echo "$p" | cut -d: -f2)','consolidar_demanda',CURRENT_DATE,'${p##*:}')" >/dev/null; done
}
AP=aprovado_aguardando_disparo; S1=830005:830006:aplicada
caso() {
  case "$1" in
    F1) compra 830001 6 4 830001 6 ;;
    F2) compra 830001 6 10 "" 0 ;;
    F3) compra 830001 6 9 830001 1 ;;
    F4) compra 830001 6 0 830001 2 ;;
    F5) compra 830001 6 4 830001 6 disparado sucesso_portal 123 P1 ;;
    F6) compra 830001 6 4 830001 6 $AP "" 123 ;;
    F7) compra 830001 6 4 830001 6 falha_envio sucesso_portal "" P1 ;;
    F8) compra 830001 6 10 830001 6 $AP erro_nao_retentavel ;;
    F9) compra 830001 6 4 830001 6 $AP enviando_portal ;;
    F10) compra 830001 6 4 830001 6 $AP indeterminado_requer_conciliacao ;;
    F11) compra 830001 "" 4 830001 6 ;;
    F12) compra 830001 6 10 830001 6 cancelado ;;
    F13) compra 830001 6 4 830001 6 disparado ;;
    G1) compra 830003 6 6 830004 1 ;;
    G2) troca 10 30; compra 830003 6 6 830004 1; troca "" "" ;;
    G3) troca 10 30; wp liga; compra 830003 6 6 830004 1; wp desliga; troca "" "" ;;
    G4) compra 830003 6 10 "" 0 ;;
    C1) subst $S1; compra 830006 6 10 830005 6 ;;
    C2) subst $S1; compra 830006 6 2 830005 6 ;;
    C3) subst $S1; compra 830006 6 10 830005 6 disparado sucesso_portal 123 P1 ;;
    C4) subst 830005:830006:pendente; compra 830006 6 10 830005 6 ;;
    C5) subst $S1; compra 830006 "" 2 830005 6 ;;
    C7) subst $S1; vendido 8 2; compra 830006 6 8 830005 6; vendido 0 0 ;;
    C8) subst $S1; vendido 5 2; compra 830006 6 8 830005 6; vendido 0 0 ;;
    C6) subst $S1; compra 830006 6 10 830005 2 ;;
  esac
}
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[A-Z0-9]+) FALHOU' "$TMPD/ap.out" | head -1 || { echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; }; fi; }
P -q >/dev/null <<'SQL'
DROP FUNCTION IF EXISTS public.tint_politica_wp_decisao_em(text,timestamptz);
CREATE FUNCTION public.tint_politica_wp_decisao_em(p_empresa text, p_agora timestamptz)
 RETURNS TABLE(ancora_sku text, tint_corante_id uuid, wp_codigo text, politica_wp_id bigint, pp_ef numeric, max_ef numeric, posicao_ef numeric, fisico_ef numeric, acaminho_ef numeric, estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric)
 LANGUAGE sql STABLE AS $$ SELECT '830003', NULL::uuid, 'WP', 1::bigint, 10, 14, 10, 6, 4, 'estimado', 'confiavel', 6 $$;
SQL

TODOS="F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 F11 F12 F13 G1 G2 G3 G4 C1 C2 C3 C4 C5 C6 C7 C8"
lista() { local c r=""; for c in $TODOS; do r="$r$c=$(caso "$c" | tr ' ' '+') "; done; echo "${r% }"; }
echo "── antes da migration: a brecha existe (senão a prova não mede nada) ──"
eq A1 "o mínimo inteiro de novo com 6 na fila; o resto como hoje" "$(lista)" "F1=1x6 F2=1x6 F3=1x6 F4=1x12 F5=1x6 F6=1x6 F7=1x6 F8=1x6 F9=nada F10=nada F11=1x4 F12=1x6 F13=1x6 G1=3x6 G2=4x2 G3=3x6 G4=3x6 C1=6x6 C2=6x12 C3=6x6 C4=6x6 C5=6x12 C6=6x6 C7=6x6 C8=6x6"

echo "── a migration real ──"
# A janela de compras tem migration própria (prod: sábado inteiro, menos a Sayerlack). Esta não pode devolvê-la à regra velha.
jan_md5() { P -tA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.reposicao_portal_fechado_para(text, text, timestamptz)')"; }
awk '/^CREATE OR REPLACE FUNCTION public.reposicao_portal_fechado_para/{p=1} p{print} p&&/^\$function\$;/{exit}' "$MIG_ANTES" > "$TMPD/jan-velha.sql"
sed "s/AND p_fornecedor_nome ILIKE '%SAYERLACK%'/AND p_fornecedor_nome IS NOT NULL/" "$TMPD/jan-velha.sql" > "$TMPD/jan-nova.sql"
P -q -f "$TMPD/jan-nova.sql" >/dev/null; JAN_NOVA="$(jan_md5)"
eq P1 "aplica" "$(aplica "$MIG")" "APLICOU"
eq J1 "a janela nova continua igual depois da primeira aplicação" "$(jan_md5)" "$JAN_NOVA"
eq P2 "aplica de novo" "$(aplica "$MIG")" "APLICOU"
eq J2 "e depois da segunda" "$(jan_md5)" "$JAN_NOVA"
P -q -f "$TMPD/jan-velha.sql" >/dev/null   # os casos abaixo não podem depender do dia da semana

echo "── depois ──"
eq F1 "precisa de 4, 6 na fila, mínimo 6: compra 4" "$(caso F1)" "1x4"
eq F2 "nada na fila: compra o mínimo" "$(caso F2)" "1x6"
eq F3 "1 na fila: completa o mínimo (5), não o repete" "$(caso F3)" "1x5"
eq F4 "falta de verdade: compra a falta inteira" "$(caso F4)" "1x12"
eq F5 "já despachado não abate: é outra compra" "$(caso F5)" "1x6"
eq F6 "aprovado que já tem número no Omie não abate" "$(caso F6)" "1x6"
eq F7 "o portal aceitou e o Omie ainda não tem: abate" "$(caso F7)" "1x4"
eq F8 "recusado de vez pelo portal: não conta, compra" "$(caso F8)" "1x6"
eq F9 "em envio: segura o item" "$(caso F9)" "nada"
eq F10 "incerto: segura o item" "$(caso F10)" "nada"
eq F11 "item sem mínimo: a conta de antes" "$(caso F11)" "1x4"
eq F12 "cancelado: não conta" "$(caso F12)" "1x6"
eq F13 "despachado sem número gravado: não abate" "$(caso F13)" "1x6"
eq G1 "galão na fila abate do mínimo do quartinho" "$(caso G1)" "3x4"
eq G2 "o mesmo quando a compra sai em galão: 1, não 2" "$(caso G2)" "4x1"
eq G3 "decisão WP: o desembolso é o da quantidade certa (1 galão)" "$(caso G3)" "4x1"
eq G4 "grupo sem fila: compra o mínimo" "$(caso G4)" "3x6"
eq C1 "código antigo com 6 na fila cobre a falta: não compra" "$(caso C1)" "nada"
eq C2 "código antigo com 6 na fila e falta de 12: compra 6" "$(caso C2)" "6x6"
eq C3 "código antigo já despachado: não abate" "$(caso C3)" "6x6"
eq C4 "substituição não aplicada: não abate" "$(caso C4)" "6x6"
eq C5 "código novo sem mínimo: a conta de antes" "$(caso C5)" "6x12"
eq C6 "código antigo com 2 na fila: completa o mínimo (4)" "$(caso C6)" "6x4"
eq C7 "fila do antigo toda já vendida: não abate" "$(caso C7)" "6x6"
eq C8 "fila do antigo com 3 já vendidas: abate as outras 3" "$(caso C8)" "6x3"

echo "── sabotagens (uma por vez, com um caso que não muda ao lado) ──"
sabota() { # $1 trecho | $2 no lugar
  so_funcao "$MIG" "$MOT" > "$TMPD/f.sql"
  python3 - "$TMPD/f.sql" "$1" "$2" <<'PY'
import sys
p,a,b=sys.argv[1:]; t=open(p,encoding='utf-8').read()
if t.count(a)!=1: sys.exit('INFRA: trecho da sabotagem aparece %d vezes'%t.count(a))
open(p,'w',encoding='utf-8').write(t.replace(a,b))
PY
  P -q -f "$TMPD/f.sql" >/dev/null
}
FILTRO="FILTER (WHERE pcs2.status IN ('aprovado_aguardando_disparo','falha_envio')
                                         AND pcs2.omie_pedido_compra_numero IS NULL)"
sabota "0) - sb.fila_propria - " "0) - ";                                eq S1 "sem abater a fila do item" "$(caso F1) $(caso G1) $(caso C1)" "1x6 3x6 nada"
sabota "sb.fila_propria - sb.fila_codigo_antigo)" "sb.fila_propria)";    eq S2 "fila do antigo fora do mínimo" "$(caso C1) $(caso F1)" "6x6 1x4"
sabota "sb.estoque_efetivo - sb.fila_codigo_antigo AS" "sb.estoque_efetivo AS"; eq S3 "fila do antigo fora da falta" "$(caso C2) $(caso F1)" "6x12 1x4"
sabota "COALESCE(ge.fila_grupo, et.na_fila, 0)" "COALESCE(et.na_fila, 0)"; eq S4 "sem a fila do grupo" "$(caso G1) $(caso F1)" "3x6 1x4"
sabota "SUM(COALESCE(et.na_fila, 0) * e.conv)" "SUM(COALESCE(et.na_fila, 0))"; eq S5 "galão contado como 1 unidade" "$(caso G1) $(caso F1)" "3x5 1x4"
sabota "$FILTRO" "FILTER (WHERE pcs2.omie_pedido_compra_numero IS NULL)"; eq S6 "sem olhar o status" "$(caso F13) $(caso F5)" "1x4 1x6"
sabota "$FILTRO" "FILTER (WHERE pcs2.status IN ('aprovado_aguardando_disparo','falha_envio'))"; eq S7 "sem olhar o número do Omie" "$(caso F6) $(caso F5)" "1x4 1x6"
sabota "$FILTRO" "FILTER (WHERE pcs2.status = 'aprovado_aguardando_disparo' AND pcs2.omie_pedido_compra_numero IS NULL)"; eq S8 "sem o aceito pelo portal" "$(caso F7) $(caso F1)" "1x6 1x4"
sabota "sf.empresa = p_empresa AND sf.status = 'aplicada' AND" "sf.empresa = p_empresa AND"; eq S9 "substituição pendente valendo" "$(caso C4) $(caso F1)" "nada 1x4"
sabota "GREATEST(mf.falta_com_minimo, mf.minimo_restante) AS wp_q" "GREATEST(mf.falta_com_minimo, COALESCE(sb.minimo_forcado_manual, 0)) AS wp_q"; eq S10 "decisão WP pelo mínimo cheio" "$(caso G3) $(caso G2)" "3x4 4x1"
sabota "GREATEST(0, COALESCE(cpf.qtde, 0) - COALESCE(invf.saldo, 0))" "0"; eq S14 "sem olhar o vendido do antigo" "$(caso C7) $(caso C1)" "nada nada"
sabota "COALESCE(cpf.qtde, 0) - COALESCE(invf.saldo, 0)" "COALESCE(cpf.qtde, 0)"; eq S15 "sem olhar o físico do antigo" "$(caso C8) $(caso C7)" "6x5 6x6"
so_funcao "$MIG" "$MOT" > "$TMPD/f.sql"; P -q -f "$TMPD/f.sql" >/dev/null
eq S11 "controle: restaurado" "$(caso F1) $(caso G1) $(caso C1) $(caso C2) $(caso G3)" "1x4 3x4 nada 6x6 4x1"
sed "s/COALESCE(ge.fila_grupo, et.na_fila, 0) AS fila_propria,/COALESCE(et.na_fila, 0) AS fila_propria,/" "$MIG" > "$TMPD/mut.sql"
eq S12 "migration com o motor sem a fila do grupo: a PÓS aborta" "$(aplica "$TMPD/mut.sql")" "POS-MF1 FALHOU"

P -q -f "$TMPD/jan-nova.sql" >/dev/null
cat "$MIG" "$TMPD/jan-velha.sql" > "$TMPD/mut.sql"; aplica "$TMPD/mut.sql" >/dev/null
eq J3 "sabotagem: com a janela velha na cauda, J2 ficaria vermelho" "$([ "$(jan_md5)" = "$JAN_NOVA" ] && echo intacta || echo desfeita)" "desfeita"
P -q -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('public.reposicao_skus_em_envio(text)'::regprocedure), 'AS \$function\$', 'AS \$function\$ /* outra sessao */'); END \$x\$;" >/dev/null
eq J4 "itens em envio de outra sessão: a PRE aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('public.reposicao_skus_em_envio(text)'::regprocedure), ' /* outra sessao */', ''); END \$x\$;" >/dev/null
P -q -c "ALTER FUNCTION public.reposicao_skus_em_envio(text) SECURITY DEFINER" >/dev/null
eq J5 "só o modo de segurança mudou: a PRE aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -c "ALTER FUNCTION public.reposicao_skus_em_envio(text) SECURITY INVOKER" >/dev/null
P -q -c "ALTER FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) RENAME TO janela_fora" >/dev/null
aplica "$MIG" >/dev/null || true
eq J6 "sem a janela: a PRE aborta por ela" "$(grep -oE 'PRE FALHOU: falta reposicao_portal_fechado_para' "$TMPD/ap.out" | head -1)" "PRE FALHOU: falta reposicao_portal_fechado_para"
P -q -c "ALTER FUNCTION public.janela_fora(text, text, timestamptz) RENAME TO reposicao_portal_fechado_para" >/dev/null
eq J7 "controle: tudo de volta, a migration aplica" "$(aplica "$MIG")" "APLICOU"

P -q -c "CREATE OR REPLACE FUNCTION public.$MOT(p_empresa text DEFAULT 'OBEN'::text, p_data_ciclo date DEFAULT ((now() AT TIME ZONE 'America/Sao_Paulo'::text))::date) RETURNS TABLE(pedidos_gerados integer, skus_incluidos integer, valor_total_ciclo numeric, bloqueados integer) LANGUAGE sql AS 'SELECT 0,0,0::numeric,0'" >/dev/null
eq S13 "motor de outra sessão: a PRE aborta" "$(aplica "$MIG")" "PRE FALHOU"

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ $((PASS+FAIL)) -eq "$TOTAL_ESPERADO" ] || exit 1
echo "MINIMO-FILA-PROVA-OK"
