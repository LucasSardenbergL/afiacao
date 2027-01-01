#!/usr/bin/env bash
# PROVA — a fila feita pelo código substituído abate também do item SEM mínimo forçado
# (20261231210000_reposicao_fila_codigo_antigo_sem_minimo.sql). Regra do Lucas, 2026-12-31: "descontar sempre".
#   A · antes: a brecha existe    D · depois: abate da falta e do teto de cobertura    I · o que não pode mudar
#   S · sabotagens, uma por vez, com controle ao lado
# Mesmo banco e mesmos casos de db/test-minimo-forcado-fila.sh. Schema da prod (snapshot), função real.
#
# Rodar: bash db/test-fila-codigo-antigo-sem-minimo.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6687}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261231210000_reposicao_fila_codigo_antigo_sem_minimo.sql"
MIG_MINIMO="$M/20261228030000_reposicao_minimo_forcado_desconta_fila.sql"
MIG_ANTES="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_BLOQUEIO="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_OPORT="$M/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
MIG_TRAVAS="$M/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_RETRY="$M/20261224235500_reposicao_falha_recomprada_saidas.sql"
MIG_PILOTO="$M/20261206180000_tint_politica_wp_pre_piloto.sql"
MOT=gerar_pedidos_sugeridos_ciclo
TOTAL_ESPERADO=22

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-fila-antigo.XXXXXX")"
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
P -q --single-transaction -f "$MIG_MINIMO" >/dev/null
P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.gerar_pedidos_sugeridos_ciclo(text,date) FROM PUBLIC, anon;   -- como em prod
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_sugeridos_ciclo(text,date) TO authenticated, service_role;
INSERT INTO public.company_config (key, value) VALUES ('reposicao_teto_cobertura_oben_ativa','true'), ('reposicao_teto_cobertura_oben_dias_c','30');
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
teto() { # $1 demanda diária do 830006 ('' = sem teto)
  P -q -c "UPDATE public.sku_parametros SET classe_forcada = CASE WHEN '$1' <> '' THEN 'C' END, demanda_media_diaria = NULLIF('$1','')::numeric WHERE sku_codigo_omie=830006" >/dev/null
}
rastro() { # qtde_final/qtde_sem_teto/teto aplicado do que foi sugerido, e o log de teto desse ciclo
  P -Atc "SELECT trim_scale(qtde_final)||'/'||trim_scale(qtde_sem_teto)||'/'||teto_cobertura_aplicado FROM public.pedido_compra_item WHERE pedido_id<>700" | tr '\n' ' '
  P -Atc "SELECT COALESCE((SELECT trim_scale(qtde_sem_teto)||'>'||trim_scale(qtde_final) FROM public.reposicao_teto_cobertura_log WHERE run_id=(SELECT run_id FROM public.reposicao_motor_run ORDER BY criado_em DESC LIMIT 1)),'-')"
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
    N1) subst $S1; compra 830006 "" 10 830005 6 ;;                               # fila cobre a falta
    N2) subst $S1; compra 830006 "" 2 "" 0 ;;                                    # nada na fila
    N3) subst $S1; compra 830006 "" 2 830005 6 disparado sucesso_portal 123 P1 ;; # já despachado
    N4) subst 830005:830006:pendente; compra 830006 "" 2 830005 6 ;;             # substituição não aplicada
    N5) subst $S1; vendido 8 2; compra 830006 "" 2 830005 6; vendido 0 0 ;;       # fila do antigo toda vendida
    T1) subst $S1; teto 0.4; compra 830006 "" 2 830005 6; teto "" ;;             # teto 30 d × 0,4 = 12
    T2) subst $S1; teto 0.4; compra 830006 "" 2 "" 0; teto "" ;;
    T3) subst $S1; teto 0.1; compra 830006 "" 2 830005 6; teto "" ;;             # teto 3 < ponto: manda o piso de serviço
    T4) subst $S1; teto 0.1; compra 830006 "" 2 "" 0; teto "" ;;
  esac
}
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[A-Z0-9]+) FALHOU' "$TMPD/ap.out" | head -1 || { echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; }; fi; }
P -q >/dev/null <<'SQL'
DROP FUNCTION IF EXISTS public.tint_politica_wp_decisao_em(text,timestamptz);
CREATE FUNCTION public.tint_politica_wp_decisao_em(p_empresa text, p_agora timestamptz)
 RETURNS TABLE(ancora_sku text, tint_corante_id uuid, wp_codigo text, politica_wp_id bigint, pp_ef numeric, max_ef numeric, posicao_ef numeric, fisico_ef numeric, acaminho_ef numeric, estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric)
 LANGUAGE sql STABLE AS $$ SELECT '830003', NULL::uuid, 'WP', 1::bigint, 10, 14, 10, 6, 4, 'estimado', 'confiavel', 6 $$;
SQL


IGUAIS="F1 F2 F3 F4 F5 F7 F11 G1 G2 G3 G4 C1 C2 C3 C4 C6 C7 C8 N2 N3 N4 N5 T2 T4"
lista() { local c r=""; for c in $1; do r="$r$c=$(caso "$c" | tr ' ' '+') "; done; echo "${r% }"; }
echo "── antes: o item sem mínimo compra por cima da fila do código antigo ──"
eq A1 "falta 12, 6 na fila: comprava 12" "$(caso C5)" "6x12"
eq A2 "falta 4, 6 na fila: comprava 4" "$(caso N1)" "6x4"
eq A3 "teto de cobertura: enchia até o teto por cima da fila" "$(caso T1) $(caso T3)" "6x10 6x8"
ANTES="$(lista "$IGUAIS")"

echo "── a migration real ──"
eq P1 "aplica, e de novo" "$(aplica "$MIG") $(aplica "$MIG")" "APLICOU APLICOU"

echo "── depois ──"
eq D1 "falta 12, 6 na fila: compra 6" "$(caso C5)" "6x6"
eq D2 "a fila cobre a falta: não compra" "$(caso N1)" "nada"
eq D3 "teto 12, 2 em estoque e 6 na fila: compra 4" "$(caso T1)" "6x4"
eq D4 "teto abaixo do ponto: repõe só até o ponto, contando a fila" "$(caso T3)" "6x2"
eq D5 "o rastro do teto mede só o corte do teto: 4 de 6" "$(caso T1 >/dev/null; rastro)" "4/6/true 6>4"
eq D6 "sem teto a fila não vira corte de teto" "$(caso C5 >/dev/null; rastro)" "6/6/false -"
eq I1 "com mínimo, grupo, WP, despachado, vendido, sem fila e teto sem fila: nada muda" "$(lista "$IGUAIS")" "$ANTES"
eq I2 "e a lista mede valores de verdade" "$(caso F1) $(caso N2) $(caso N3) $(caso N4) $(caso N5) $(caso T2) $(caso T4)" "1x4 6x12 6x12 6x12 6x12 6x10 6x8"

echo "── sabotagens ──"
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
sabota "ceil(LEAST(b.falta_com_minimo," "ceil(LEAST(b.estoque_maximo - b.estoque_efetivo,"
eq S1 "quantidade volta a ignorar a fila (com teto o teto ainda segura)" "$(caso C2) $(caso T1)" "6x6 6x4"
sabota "COALESCE(b.cap_teto_ancora, b.falta_com_minimo)) / " "COALESCE(b.cap_teto_ancora, b.estoque_maximo - b.estoque_efetivo)) / "
eq S2 "a outra ponta sozinha é redundante" "$(caso C5)" "6x6"
sabota "ceil(LEAST(b.falta_com_minimo,
                             COALESCE(b.cap_teto_ancora, b.falta_com_minimo))" "ceil(LEAST(b.estoque_maximo - b.estoque_efetivo,
                             COALESCE(b.cap_teto_ancora, b.estoque_maximo - b.estoque_efetivo))"
eq S3 "as duas pontas: compra em dobro" "$(caso C5) $(caso N1) $(caso C2)" "6x12 6x4 6x6"
sabota "b0.demanda_diaria_linha - b0.estoque_efetivo - b0.fila_codigo_antigo)" "b0.demanda_diaria_linha - b0.estoque_efetivo)"
eq S4 "teto sem a fila" "$(caso T1) $(caso C5)" "6x6 6x6"
sabota "ceil(b0.ponto_pedido - b0.estoque_efetivo - b0.fila_codigo_antigo)" "ceil(b0.ponto_pedido - b0.estoque_efetivo)"
eq S5 "piso de serviço sem a fila" "$(caso T3) $(caso C5)" "6x6 6x6"
sabota "ELSE ceil(b.falta_com_minimo / COALESCE(b.conv_ancora, 1))" "ELSE ceil((b.estoque_maximo - b.estoque_efetivo) / COALESCE(b.conv_ancora, 1))"
eq S7 "o rastro sem a fila vira corte de teto falso" "$(caso C5 >/dev/null; rastro)" "6/12/true 12>6"
so_funcao "$MIG" "$MOT" > "$TMPD/f.sql"; P -q -f "$TMPD/f.sql" >/dev/null
eq S6 "controle: restaurado" "$(caso C5) $(caso N1) $(caso T1) $(caso T3)" "6x6 nada 6x4 6x2"
P -q -c "GRANT EXECUTE ON FUNCTION public.$MOT(text,date) TO anon" >/dev/null
eq G1 "motor aberto a anônimo: a PÓS aborta" "$(aplica "$MIG")" "POS-FA2 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.$MOT(text,date) FROM anon" >/dev/null
sed 's/- b0.fila_codigo_antigo),$/),/' "$MIG" > "$TMPD/mut.sql"
eq G2 "corpo diferente do revisado: a PÓS aborta" "$(aplica "$TMPD/mut.sql")" "POS-FA1 FALHOU"
P -q -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('public.$MOT(text,date)'::regprocedure), 'AS \$function\$', 'AS \$function\$ /* outra sessao */'); END \$x\$;" >/dev/null
eq G3 "motor de outra sessão: a PRE aborta" "$(aplica "$MIG")" "PRE FALHOU"

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ $((PASS+FAIL)) -eq "$TOTAL_ESPERADO" ] || exit 1
echo "FILA-ANTIGO-PROVA-OK"
