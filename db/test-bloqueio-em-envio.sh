#!/usr/bin/env bash
# PROVA — nenhuma compra nova do item enquanto o pedido dele está sendo enviado ao portal
# (20261226040000_reposicao_bloqueio_item_em_envio.sql):
#   M · motor: mínimo forçado, código substituído (dois sentidos) e embalagem do grupo não compram; o resto compra; fica registro;
#   O · gerador REAL de oportunidade: pedido antigo reenviado agora bloqueia;
#   U · reenvio de aprovado que o portal recusou: só sai se ninguém recomprou;
#   C · duas sessões ao mesmo tempo, nas duas ordens: motor, oportunidade, reservas, reenvio e importação;
#   e as sabotagens, uma por vez, com controle.
# Schema da prod (snapshot), triggers ligados. Só a view v_oportunidade_economica_hoje é trocada por uma tabela de ofertas.
#
# Rodar: bash db/test-bloqueio-em-envio.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5697}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_MOTOR="$M/20261226010000_reposicao_motor_nota_recebida_nao_conta.sql"
MIG_RESERVA="$M/20261226000000_reposicao_portal_em_envio_conta_a_caminho.sql"
MIG_OPORT="$M/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
MIG_TRAVAS="$M/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_RECOMPRA="$M/20261224233000_reposicao_falha_recomprada_disparo_sem_desfecho.sql"
MIG_IMPORTA="$M/20261116130000_sayerlack_cancelado_antes_do_pedido.sql"
MIG_PILOTO="$M/20261206180000_tint_politica_wp_pre_piloto.sql"
MIG_NAO0="$M/20261227150000_reposicao_portal_nao_recebeu.sql"
MIG_NAO="$M/20261227230000_reposicao_nao_recebeu_recusa_aceito.sql"
TOTAL_ESPERADO=134

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-bloqueio.XXXXXX")"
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
P -q >/dev/null <<'SQL'
CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente', UNIQUE (empresa, sku_codigo_antigo, status));
CREATE SCHEMA IF NOT EXISTS net; CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name text, decrypted_secret text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.envio_portal_claim_ids(bigint[]), public.envio_portal_lock_candidatos(integer) FROM PUBLIC, anon, authenticated;
SQL
aplica_so() { P -q --single-transaction -f "$1" >/dev/null; }
for f in 20261224190000_reposicao_falha_recomprada 20261224230000_reposicao_falha_recomprada_codigo_substituido \
         20261224233000_reposicao_falha_recomprada_disparo_sem_desfecho 20261224235500_reposicao_falha_recomprada_saidas; do aplica_so "$M/$f.sql"; done
# Os predecessores vivos em prod (a PRE da migration confere o md5 dos seis).
so_funcao() { # $1 arquivo | $2 função | $3 trecho que ela contém → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" "${3:-}" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
m=[x for x in m if sys.argv[3] in x]
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}

# O banco como está em prod antes desta migration.
aplica_so "$M/20261119100000_calendario_operacao.sql"
aplica_so "$M/20261119130000_pedido_portal_ajuste_qtde.sql"
{ sed -n '/^ALTER TABLE public.sku_embalagem_equivalencia/,$p' "$MIG_MOTOR"   # sem a TRAVA e a PRE
  so_funcao "$MIG_RESERVA" envio_portal_claim_ids; so_funcao "$MIG_RESERVA" envio_portal_lock_candidatos
  so_funcao "$MIG_PILOTO" tint_politica_wp_skus_piloto
  so_funcao "$MIG_TRAVAS" oportunidade_sku_bloqueio
  so_funcao "$MIG_OPORT" oportunidade_proximo_dia_util; so_funcao "$MIG_OPORT" gerar_pedidos_oportunidade_ciclo
  so_funcao "$MIG_RECOMPRA" reposicao_falha_recomprada
  so_funcao "$MIG_IMPORTA" sayerlack_importar_pedido_portal _importar_portal_itens; } > "$TMPD/antes.sql"
P -q -f "$TMPD/antes.sql" >/dev/null

P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.sayerlack_importar_pedido_portal(text,date,numeric,jsonb,uuid,text,timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text,date,text[]), public.reposicao_falha_recomprada(bigint[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text,date,text[]), public.reposicao_falha_recomprada(bigint[]) TO authenticated;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO service_role;
-- como em prod (2026-12-27): sem isto a PÓS passou aqui e reprovou no ensaio de produção
GRANT EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text,date,text[]), public.gerar_pedidos_sugeridos_ciclo(text,date) TO anon;
CREATE TABLE public.oferta_teste AS SELECT * FROM public.v_oportunidade_economica_hoje LIMIT 0;
DROP VIEW public.v_oportunidade_economica_hoje CASCADE;
CREATE VIEW public.v_oportunidade_economica_hoje AS SELECT * FROM public.oferta_teste;
SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido','id'), 1000);   -- pedido novo tem id maior, como em prod
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido) VALUES ('OBEN','RENNER SAYERLACK S/A',interval '10 hours');
-- 810001 item · 810002 o código que o substituiu · 810003/810004 quartinho e galão do mesmo grupo · 810009 sem relação
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
 SELECT s, 'P'||s, 'oben', 'VERNIZ '||s, 'Vernizes', true, '00' FROM unnest(ARRAY[810001,810002,810003,810004,810009]) s;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, minimo_forcado_manual, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN', s, 'VERNIZ', 'RENNER SAYERLACK S/A', 10, 14, 14, false, 'automatica' FROM unnest(ARRAY[810001,810002,810003,810009]) s;
INSERT INTO public.sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN', s::text, 0, 0, 'ListarPosEstoque', now() FROM unnest(ARRAY[810001,810002,810003,810004,810009]) s;
INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','810001','810002','consolidar_demanda',CURRENT_DATE,'aplicada');
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, unidade_base, ativo) VALUES ('oben','00000000-0000-4000-8000-000000000001',810003,1,'L',true), ('oben','00000000-0000-4000-8000-000000000001',810004,4,'L',true);
SQL
F="'RENNER SAYERLACK S/A'"
# Pedido 700 de 10 un.; só o SKU olhado está habilitado e em oferta. Ponto 10, máximo 14, mínimo forçado 14: o "a caminho" não segura.
cena() { # $1 status | $2 status do portal | $3 item do pedido | $4 item que os geradores olham | $5 dias do pedido | $6 nº no Omie | $7 qtde
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.reposicao_estoque_nao_confirmado_log; DELETE FROM public.oferta_teste;
UPDATE public.sku_parametros SET habilitado_reposicao_automatica = (sku_codigo_omie = $4) WHERE empresa='OBEN';
INSERT INTO public.oferta_teste (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, cenario, desconto_total_perc, aumento_evitado_perc, preco_item_eoq, aumentos_json, demanda_diaria, qtde_base, qtde_oportunidade, economia_bruta_estimada, custo_capital_efetivo_perc)
 VALUES ('OBEN',$4,'VERNIZ',$F,'aumento_apenas',8,8,10,'[[{"aumento_id":1}]]',1,14,30,24,12);
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, omie_pedido_compra_numero, portal_tentativas, aprovado_em)
 VALUES (700,'OBEN',$F,CURRENT_DATE-${5:-1},'$1','normal',100,1,'$2',NULLIF('${6:-}',''),0,now()-interval '1 day'),
        (600,'OBEN',$F,CURRENT_DATE-30,'disparado','normal',100,1,'sucesso_portal','9',0,now()-interval '30 days');
UPDATE public.pedido_compra_sugerido SET portal_protocolo='600600' WHERE id=600;
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (700,'$3',${7:-10},${7:-10},10);
SQL
}
MOTOR="SELECT 1 FROM public.gerar_pedidos_sugeridos_ciclo('OBEN', CURRENT_DATE);"
OPORT="SELECT 2 FROM public.gerar_pedidos_oportunidade_ciclo('OBEN', CURRENT_DATE);"
CLAIM="SELECT COALESCE(string_agg(id::text,','),'nenhum') FROM public.envio_portal_claim_ids(ARRAY[700]::bigint[]);"
# O reagrupamento pega a trava e depois a linha; o reenvio, a linha e depois a trava.
cruzada() {
  local a; P -At -v VERBOSITY=verbose -c "BEGIN; SELECT pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben')); SELECT pg_sleep(1.5); SELECT 'linha' FROM public.pedido_compra_sugerido WHERE id=700 FOR UPDATE; COMMIT;" >"$TMPD/a.out" 2>&1 & a=$!
  for _ in $(seq 1 100); do [ "$(P -Atc "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND granted")" = 0 ] || break; sleep 0.05; done
  P -At -v VERBOSITY=verbose -c "$LIBERA" >"$TMPD/b.out" 2>&1 || true; wait "$a" || true
  if grep -q 40P01 "$TMPD/a.out" "$TMPD/b.out"; then echo "40P01"; else grep -oE '^linha$' "$TMPD/a.out" || echo "INFRA"; fi
}
# "A fábrica não recebeu", como usuário real: $1 papel | $2 justificativa. Devolve ok, NEGADO, o início do erro.
declara() {
  local u=00000000-0000-0000-0000-0000000000a1; [ "$1" = master ] || u=00000000-0000-0000-0000-0000000000b2
  P -At -v VERBOSITY=verbose -c "SET request.jwt.claim.sub='$u'; SET ROLE authenticated; SELECT COALESCE(r->>'status', left(r->>'error', 14)) FROM public.reposicao_portal_nao_recebeu(700, '${3:-$(estado)}', '${2-conferi a lista do portal}') r;" 2>&1 | grep -v '^SET$' | sed -E 's/.*42501: Só o master.*/NEGADO/' | head -1
}
velho() { P -q -c "UPDATE public.pedido_compra_sugerido SET atualizado_em=now()-interval '16 minutes' WHERE id=700" >/dev/null; }
LOTE="SELECT COALESCE(string_agg(id::text,','),'nenhum') FROM public.envio_portal_lock_candidatos(5);"
SISTEMA="UPDATE public.pedido_compra_sugerido SET status_envio_portal='pendente_envio_portal', portal_tentativas=0 WHERE id=700 RETURNING 'liberado';"
LIBERA="SET request.jwt.claim.sub='00000000-0000-0000-0000-000000000001'; UPDATE public.pedido_compra_sugerido SET status_envio_portal='pendente_envio_portal', portal_tentativas=0 WHERE id=700 RETURNING 'liberado';"
IMPORTA="SELECT public.sayerlack_importar_pedido_portal('600600', CURRENT_DATE, 100, '[{\"sku_portal\":\"X\",\"qtde_portal\":1,\"valor_mercadoria\":100}]'::jsonb, NULL, '30 DIAS', now())->>'pedido_id';"
novos() { P -Atc "SELECT COALESCE(sum(i.qtde_final),0)::int FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido s ON s.id=i.pedido_id WHERE s.id>1000 AND s.status NOT LIKE 'cancelado%';"; }
npeds() { P -Atc "SELECT count(*) FROM public.pedido_compra_sugerido WHERE id>1000;"; }
estado() { P -Atc "SELECT status_envio_portal FROM public.pedido_compra_sugerido WHERE id=700;"; }
roda() { P -Atc "$1" >/dev/null 2>"$TMPD/g.err" || { echo "ERRO $(head -c 200 "$TMPD/g.err")"; return 0; }; novos; }
registro() { P -Atc "SELECT COALESCE(string_agg(sku_codigo_omie||'='||motivo, ' '),'sem') FROM public.reposicao_estoque_nao_confirmado_log;"; }
tenta() { P -At -v VERBOSITY=verbose -c "$1" 2>&1 | grep -oE 'liberado|REENVIO-RECOMPRADO|55P03|IP008|UPDATE [0-9]+' | head -1 || true; }
# Duas sessões, sem tempo fixo: a 1ª faz e só commita quando a 2ª está parada na trava ou terminou ("ate_o_fim": só quando terminou).
dupla() { # $1 SQL da 1ª | $2 SQL da 2ª | $3 ate_o_fim, para medir a espera máxima
  local a b; rm -f "$TMPD/feito" "$TMPD/solta"
  # shellcheck disable=SC2016  # o laço é do sh que o psql abre
  { printf 'BEGIN;\n%s\n\\! touch %s\n\\! for i in $(seq 1 600); do [ -e %s ] && break; sleep 0.1; done\nCOMMIT;\n' "$1" "$TMPD/feito" "$TMPD/solta"; } | P -At >"$TMPD/a.out" 2>&1 & a=$!
  for _ in $(seq 1 600); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
  [ -e "$TMPD/feito" ] || { echo "INFRA: a 1ª sessão não chegou ao meio: $(head -c 200 "$TMPD/a.out")"; touch "$TMPD/solta"; wait "$a" || true; return 0; }
  PGAPPNAME=segunda P -At -v VERBOSITY=verbose -c "$2" >"$TMPD/b.out" 2>&1 & b=$!
  while kill -0 "$b" 2>/dev/null; do
    [ -n "${3:-}" ] || [ "$(P -Atc "SELECT count(*) FROM pg_stat_activity WHERE application_name='segunda' AND wait_event_type='Lock'")" = 0 ] || break
    sleep 0.1
  done
  touch "$TMPD/solta"
  wait "$b" || true; wait "$a" || echo "A_FALHOU"
  grep -oE '^(1|2|700|600|nenhum|liberado)$|REENVIO-RECOMPRADO|55P03|IP008' "$TMPD/b.out" | head -1 || true
}

# ── cada caso devolve UM valor; as sabotagens re-executam o mesmo caso ──
A=810001; B=810002; QT=810003; GL=810004; Z=810009
caso() {
  case "$1" in
    M1) cena falha_envio enviando_portal $A $A; echo "$(roda "$MOTOR") $(registro)" ;;
    M2) cena falha_envio erro_retentavel $A $A; echo "$(roda "$MOTOR") $(registro)" ;;
    M3) cena falha_envio enviando_portal $A $B; roda "$MOTOR" ;;
    M4) cena falha_envio enviando_portal $B $A; roda "$MOTOR" ;;
    M5) cena falha_envio enviando_portal $GL $QT 1 "" 2; roda "$MOTOR" ;;
    M6) cena falha_envio enviando_portal $A $Z; roda "$MOTOR" ;;
    M7) cena falha_envio enviando_portal $A $A 1 4321; roda "$MOTOR" ;;
    M8) cena cancelado enviando_portal $A $A; roda "$MOTOR" ;;
    M9) cena aprovado_aguardando_disparo enviando_portal $A $A; roda "$MOTOR" ;;
    M10) cena falha_envio indeterminado_requer_conciliacao $A $A; echo "$(roda "$MOTOR") $(registro)" ;;
    M11) cena falha_envio aceito_portal_sem_protocolo $A $A; echo "$(roda "$MOTOR") $(registro)" ;;
    M12) cena cancelado indeterminado_requer_conciliacao $A $A; roda "$MOTOR" ;;
    O5) cena falha_envio indeterminado_requer_conciliacao $A $A 10; roda "$OPORT" ;;
    O1) cena falha_envio enviando_portal $A $A 10; roda "$OPORT" ;;
    O2) cena falha_envio erro_nao_retentavel $A $A 10; roda "$OPORT" ;;
    O3) cena falha_envio enviando_portal $A $B 10; roda "$OPORT" ;;
    O4) cena falha_envio enviando_portal $A $Z 10; roda "$OPORT" ;;
    U1) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; echo "$(roda "$MOTOR") $(tenta "$LIBERA") $(estado)" ;;
    U2) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; echo "$(tenta "$LIBERA") $(estado)" ;;
    U3) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; P -Atc "$MOTOR" >/dev/null; P -q -c "UPDATE public.pedido_compra_sugerido SET status='cancelado' WHERE id>1000" >/dev/null; tenta "$LIBERA" ;;
    U4) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; P -Atc "$LIBERA" >/dev/null; P -Atc "$MOTOR" >/dev/null; P -Atc "SELECT bloqueado FROM public.reposicao_falha_recomprada(ARRAY[700]::bigint[])" ;;
    R1) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; P -Atc "$MOTOR" >/dev/null
        P -q -c "UPDATE public.sku_parametros SET sku_descricao='SENHA' WHERE sku_codigo_omie=$Z; $SISTEMA" >/dev/null 2>&1 || true
        echo "$(P -Atc "SELECT sku_descricao FROM public.sku_parametros WHERE sku_codigo_omie=$Z") $(estado)"
        P -q -c "UPDATE public.sku_parametros SET sku_descricao='VERNIZ' WHERE sku_codigo_omie=$Z" ;;
    R2) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; echo "$(tenta "$SISTEMA") $(estado)" ;;
    R3) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; echo "$(dupla "$MOTOR" "$SISTEMA" ate_o_fim)$(estado)" ;;
    R4) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; cruzada ;;
    N1) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; echo "$(declara master) $(roda "$MOTOR") $(P -Atc "SELECT status||' '||status_envio_portal||' '||(justificativa_cancelamento LIKE '[PORTAL-NAO-RECEBEU] (estava em indeterminado%conferi%')||' '||(cancelado_por IS NOT NULL) FROM public.pedido_compra_sugerido WHERE id=700")" ;;
    N2) cena falha_envio aceito_portal_sem_protocolo $A $A; velho; echo "$(declara master) $(estado)" ;;
    N3) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; echo "$(declara employee) $(estado)" ;;
    N4) cena falha_envio indeterminado_requer_conciliacao $A $A; P -q -c "UPDATE public.pedido_compra_sugerido SET atualizado_em=now()-interval '14 minutes' WHERE id=700" >/dev/null; echo "$(declara master) $(estado)" ;;
    N5) cena falha_envio enviando_portal $A $A; velho; echo "$(declara master) $(estado)" ;;
    N6) cena falha_envio indeterminado_requer_conciliacao $A $A 1 4321; velho; echo "$(declara master) $(estado)" ;;
    N7) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; echo "$(declara master curto) $(estado)" ;;
    N8) cena disparado indeterminado_requer_conciliacao $A $A; velho; echo "$(declara master) $(estado)" ;;
    N9) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "UPDATE public.pedido_compra_sugerido SET portal_resposta='{\"status\":\"sucesso_portal\",\"protocolo\":\"777\"}', atualizado_em=now()-interval '16 minutes' WHERE id=700" >/dev/null; echo "$(declara master) $(estado)" ;;
    N10) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "INSERT INTO public.pedidos_portal_tentativas (pedido_id, iniciado_em, status_resultado, evidence) VALUES (700, now()-interval '1 hour', 'sucesso_portal', '{\"protocolo\":\"777\"}')" >/dev/null; echo "$(declara master) $(estado)"; P -q -c "DELETE FROM public.pedidos_portal_tentativas WHERE pedido_id=700" >/dev/null ;;
    N11) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; echo "$(declara master 'conferi a lista do portal' aceito_portal_sem_protocolo) $(estado)" ;;
    N14) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "INSERT INTO public.pedidos_portal_tentativas (pedido_id, iniciado_em, status_resultado, evidence) VALUES (700, now()-interval '1 hour', 'aceito_portal_sem_protocolo', '{\"protocolo\":null}')" >/dev/null; echo "$(declara master) $(estado)"; P -q -c "DELETE FROM public.pedidos_portal_tentativas WHERE pedido_id=700" >/dev/null ;;
    N16) cena falha_envio indeterminado_requer_conciliacao $A $A; P -q -c "UPDATE public.pedido_compra_sugerido SET portal_resposta='{\"status\":\"aceito_portal_sem_protocolo\",\"protocolo\":null}' WHERE id=700" >/dev/null; velho; echo "$(declara master) $(estado)" ;;
    N17) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "INSERT INTO public.pedidos_portal_tentativas (pedido_id, iniciado_em, status_resultado, evidence) VALUES (700, now()-interval '1 hour', 'indeterminado_requer_conciliacao', '{\"envelopeStatus\":\"aceito_portal_sem_protocolo\",\"protocolo\":null}')" >/dev/null; echo "$(declara master) $(estado)"; P -q -c "DELETE FROM public.pedidos_portal_tentativas WHERE pedido_id=700" >/dev/null ;;
    N18) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "INSERT INTO public.pedido_portal_ajuste_qtde (pedido_id, pedido_item_id, empresa, sku_portal, qtde_omie, qtde_portal_necessaria, qtde_portal_lancada, lote_minimo, status_envio, portal_protocolo) SELECT 700, id, 'OBEN', 'X', 1, 1, 2, 2, 'sucesso_portal', '777' FROM public.pedido_compra_item WHERE pedido_id=700" >/dev/null; echo "$(declara master) $(estado)"; P -q -c "DELETE FROM public.pedido_portal_ajuste_qtde WHERE pedido_id=700" >/dev/null ;;
    N15) cena aprovado_aguardando_disparo indeterminado_requer_conciliacao $A $A; velho; echo "$(declara master) $(roda "$MOTOR")" ;;
    N12) cena falha_envio indeterminado_requer_conciliacao $A $A; velho; P -q -c "UPDATE public.pedido_compra_sugerido SET portal_resposta='{\"protocolo\":null}', atualizado_em=now()-interval '16 minutes' WHERE id=700" >/dev/null; echo "$(declara master) $(estado)" ;;
    N13) cena falha_envio indeterminado_requer_conciliacao $A $A; velho
      P -q -c "BEGIN; INSERT INTO public.pedidos_portal_tentativas (pedido_id, iniciado_em, status_resultado, evidence) VALUES (700, now()-interval '1 hour', 'sucesso_portal', '{\"protocolo\":\"777\"}'); SELECT pg_sleep(3); COMMIT" >/dev/null &
      local gravando=$!; sleep 1; echo "$(declara master) $(estado)"; wait "$gravando"; P -q -c "DELETE FROM public.pedidos_portal_tentativas WHERE pedido_id=700" >/dev/null ;;
    U6) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; P -q -c "UPDATE public.pedido_compra_sugerido SET omie_pedido_compra_id='0', omie_pedido_compra_numero='0' WHERE id=700" >/dev/null; echo "$(roda "$MOTOR") $(tenta "$LIBERA")" ;;
    U5) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; P -q -c "UPDATE public.pedido_compra_sugerido SET omie_pedido_compra_id='0' WHERE id=700" >/dev/null; echo "$(roda "$MOTOR") $(tenta "$LIBERA")" ;;
    C1) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$MOTOR" "$CLAIM") $(novos) $(estado)" ;;
    C2) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$CLAIM" "$MOTOR") $(novos) $(estado)" ;;
    C3) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$OPORT" "$CLAIM") $(novos) $(estado)" ;;
    C4) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$CLAIM" "$OPORT") $(novos) $(estado)" ;;
    C5) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$OPORT" "$LOTE") $(novos) $(estado)" ;;
    C6) cena falha_envio erro_retentavel $A $A 10; echo "$(dupla "$LOTE" "$OPORT") $(novos) $(estado)" ;;
    C7) cena cancelado nao_aplicavel $A $A; echo "$(dupla "$MOTOR" "$OPORT") $(npeds)" ;;
    C8) cena cancelado nao_aplicavel $A $A; echo "$(dupla "$OPORT" "$MOTOR") $(npeds)" ;;
    C9) cena aprovado_aguardando_disparo erro_nao_retentavel $A $A; echo "$(dupla "$MOTOR" "$LIBERA") $(estado)" ;;
    T1) cena falha_envio erro_retentavel $A $A; echo "$(dupla "$MOTOR" "$CLAIM" ate_o_fim) $(estado)" ;;
    I1) cena falha_envio erro_retentavel $A $A; echo "$(dupla "$IMPORTA" "$CLAIM" ate_o_fim) $(estado)" ;;
    I2) cena falha_envio erro_retentavel $A $A; dupla "$MOTOR" "$IMPORTA" ate_o_fim ;;
    I3) cena falha_envio erro_retentavel $A $A; P -Atc "$IMPORTA" ;;
  esac
}
NOMES="('envio_portal_claim_ids'),('envio_portal_lock_candidatos'),('gerar_pedidos_oportunidade_ciclo'),('gerar_pedidos_sugeridos_ciclo'),('reposicao_falha_recomprada'),('reposicao_skus_em_envio'),('reposicao__veta_reenvio_recomprado'),('sayerlack_importar_pedido_portal')"
# corpo E atributos (o md5 do corpo sozinho não vê o lock_timeout)
FOTO="SELECT md5(string_agg(p.oid::regprocedure::text||md5(p.prosrc)||COALESCE(p.proconfig::text,'')||p.prosecdef::text||p.provolatile::text||COALESCE(p.proacl::text,''), ' ' ORDER BY p.oid::regprocedure::text)) FROM pg_proc p JOIN (VALUES $NOMES) n(f) ON n.f=p.proname WHERE p.pronamespace='public'::regnamespace;"
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[A-Z0-9]+) FALHOU' "$TMPD/ap.out" | head -1 || { echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; }; fi; }

echo "── antes da migration: a brecha existe (senão a prova não mede nada) ──"
eq A1 "motor compra pelo mínimo forçado durante o envio" "$(caso M1)" "14 sem"
eq A2 "motor compra o código substituto durante o envio" "$(caso M3)" "14"
eq A3 "oportunidade compra durante o envio de pedido antigo" "$(caso O1)" "30"
eq A4 "os dois geradores juntos: dois pedidos" "$(caso C7)" "2 2"
eq A5 "aprovado recusado e já recomprado: reenvio liberado" "$(caso U1)" "14 liberado pendente_envio_portal"
eq A6 "reserva não espera a importação" "$(caso I1)" "700 enviando_portal"

eq A7 "envio de 2 galões (8 L): o quartinho é comprado" "$(caso M5)" "14"

echo "── a migration real ──"
eq P1 "aplica" "$(aplica "$MIG")" "APLICOU"; NOVO="$(P -Atc "$FOTO")"
eq P2 "aplica de novo e nada muda" "$(aplica "$MIG") $(P -Atc "$FOTO")" "APLICOU $NOVO"
eq M1 "mínimo forçado não compra, e fica o registro" "$(caso M1)" "0 810001=pedido_em_envio_portal"
eq M2 "falha parada segue sendo recomprada" "$(caso M2)" "14 sem"
eq M3 "envio do código antigo segura o novo" "$(caso M3)" "0"
eq M4 "envio do código novo segura o antigo" "$(caso M4)" "0"
eq M5 "envio do galão segura o quartinho" "$(caso M5)" "0"
eq M6 "item sem relação compra igual" "$(caso M6)" "14"
eq M7 "com nº no Omie não segura" "$(caso M7)" "14"
eq M8 "cancelado não segura" "$(caso M8)" "14"
eq M9 "aprovado em envio também segura" "$(caso M9)" "0"
eq M10 "resultado incerto no portal segura" "$(caso M10)" "0 810001=pedido_em_envio_portal"
eq M11 "aceito sem protocolo segura" "$(caso M11)" "0 810001=pedido_em_envio_portal"
eq M12 "incerto cancelado não segura" "$(caso M12)" "14"
eq O5 "oportunidade: incerto antigo segura" "$(caso O5)" "0"
eq O1 "oportunidade: pedido antigo em envio segura" "$(caso O1)" "0"
eq O2 "oportunidade: falha antiga parada não segura" "$(caso O2)" "30"
eq O3 "oportunidade: vale para o código substituto" "$(caso O3)" "0"
eq O4 "oportunidade: item sem relação compra igual" "$(caso O4)" "30"
eq U1 "recusado e recomprado: reenvio não sai, estado fica" "$(caso U1)" "14 REENVIO-RECOMPRADO erro_nao_retentavel"
eq U2 "recusado sem recompra: reenvio sai" "$(caso U2)" "liberado pendente_envio_portal"
eq U3 "recompra cancelada libera o reenvio" "$(caso U3)" "liberado"
eq U4 "depois de liberado, compra nova não o trava" "$(caso U4)" "f"
eq R1 "troca de senha: o pedido recomprado fica, o resto grava" "$(caso R1)" "SENHA erro_nao_retentavel"
eq R2 "troca de senha: o não recomprado volta à fila" "$(caso R2)" "liberado pendente_envio_portal"
eq R3 "troca de senha com o gerador ocupado: não falha" "$(caso R3)" "erro_nao_retentavel"
eq R4 "reenvio e reagrupamento juntos: sem travamento mútuo" "$(caso R4)" "linha"
P -q >/dev/null <<'SQL'
INSERT INTO auth.users (id, email) VALUES ('00000000-0000-0000-0000-0000000000a1','m@x'),('00000000-0000-0000-0000-0000000000b2','e@x') ON CONFLICT DO NOTHING;
-- os grants de prod que o snapshot não traz (conferidos em 2026-12-27)
GRANT USAGE ON SCHEMA private, public, auth TO authenticated; GRANT SELECT ON public.pedidos_portal_tentativas TO authenticated;
GRANT EXECUTE ON FUNCTION private.cap_compras_escrever(uuid), private.cap_compras_ler(uuid), public.has_role(uuid, public.app_role) TO authenticated;
GRANT SELECT, UPDATE ON public.pedido_compra_sugerido TO authenticated;
SET session_replication_role=replica;
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-0000-0000-0000000000a1','master'),('00000000-0000-0000-0000-0000000000b2','employee');
SQL
eq N0p "sem a versão anterior, a correção recusa" "$(aplica "$MIG_NAO")" "PRE FALHOU"
eq N0 "a saída aplica" "$(aplica "$MIG_NAO0")" "APLICOU"
eq N0a "antes da correção: aceito era liberado (a brecha existe)" "$(caso N2)" "ok nao_aplicavel"
eq N0b "a correção aplica, duas vezes" "$(aplica "$MIG_NAO") $(aplica "$MIG_NAO")" "APLICOU APLICOU"
eq N1 "não recebeu: cancela, assina e o motor compra" "$(caso N1)" "ok 14 cancelado_humano nao_aplicavel true true"
eq N2 "aceito sem protocolo: não libera" "$(caso N2)" "o portal aceit aceito_portal_sem_protocolo"
eq N3 "funcionário não declara" "$(caso N3)" "NEGADO indeterminado_requer_conciliacao"
eq N4 "robô mexeu há 14 min: espera" "$(caso N4)" "o robô mexeu n indeterminado_requer_conciliacao"
eq N5 "em envio agora: não" "$(caso N5)" "só vale para p enviando_portal"
eq N6 "com nº no Omie: não" "$(caso N6)" "o pedido já te indeterminado_requer_conciliacao"
eq N7 "sem justificativa: não" "$(caso N7)" "escreva como v indeterminado_requer_conciliacao"
eq N8 "já disparado: não" "$(caso N8)" "só vale para p indeterminado_requer_conciliacao"
eq N9 "protocolo na resposta do robô: não" "$(caso N9)" "o portal confi indeterminado_requer_conciliacao"
eq N10 "protocolo só na tentativa: não" "$(caso N10)" "o portal confi indeterminado_requer_conciliacao"
eq N11 "estado mudou desde a tela: não" "$(caso N11)" "o resultado do indeterminado_requer_conciliacao"
eq N14 "aceito só no histórico: não libera" "$(caso N14)" "o portal aceit indeterminado_requer_conciliacao"
eq N16 "aceite só na resposta do robô: não libera" "$(caso N16)" "o portal aceit indeterminado_requer_conciliacao"
eq N17 "aceite só no envelope da tentativa: não libera" "$(caso N17)" "o portal aceit indeterminado_requer_conciliacao"
eq N18 "número só no ajuste de lote: não libera" "$(caso N18)" "o portal confi indeterminado_requer_conciliacao"
eq N15 "aprovado com resultado incerto (o caso comum): libera e o motor compra" "$(caso N15)" "ok 14"
eq N12 "protocolo nulo na resposta não é prova" "$(caso N12)" "ok nao_aplicavel"
eq N13 "protocolo sendo gravado agora: espera e recusa" "$(caso N13)" "o portal confi indeterminado_requer_conciliacao"
eq U6 "id e número '0': recomprado não volta" "$(caso U6)" "14 REENVIO-RECOMPRADO"
eq U5 "PO '0' é sem PO: recomprado não volta" "$(caso U5)" "14 REENVIO-RECOMPRADO"
eq C1 "motor primeiro: envio recusado" "$(caso C1)" "nenhum 14 erro_retentavel"
eq C2 "envio primeiro: motor não compra" "$(caso C2)" "1 0 enviando_portal"
eq C3 "oportunidade primeiro: envio recusado" "$(caso C3)" "nenhum 30 erro_retentavel"
eq C4 "envio primeiro: oportunidade não compra" "$(caso C4)" "2 0 enviando_portal"
eq C5 "oportunidade primeiro: lote recusado" "$(caso C5)" "nenhum 30 erro_retentavel"
eq C6 "lote primeiro: oportunidade não compra" "$(caso C6)" "2 0 enviando_portal"
eq C7 "motor e oportunidade juntos: um pedido" "$(caso C7)" "2 1"
eq C8 "oportunidade e motor juntos: um pedido" "$(caso C8)" "1 1"
eq C9 "motor primeiro: reenvio do recusado espera e não sai" "$(caso C9)" "55P03 erro_nao_retentavel"
eq T1 "gerador demorado: erro, nada reservado" "$(caso T1)" "55P03 erro_retentavel"
eq I1 "importação em curso: a reserva espera e desiste" "$(caso I1)" "55P03 erro_retentavel"
eq I2 "gerador em curso: a importação recusa com aviso próprio" "$(caso I2)" "IP008"
eq I3 "importação sem disputa: igual a antes" "$(caso I3)" "600"

echo "── sabotagens (uma por vez; o controle roda na mesma invocação) ──"
sabota() { # $1 nome | $2 função | $3 de | $4 para | $5 caso | $6 valor furado | $7 caso controle | $8 valor do controle
  so_funcao "$MIG" "$2" > "$TMPD/ok.sql"
  python3 - "$TMPD/ok.sql" "$TMPD/sab.sql" "$3" "$4" <<'PY' || { FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — sabotagem não aplicou"; return 0; }
import sys
o,d,a,b=sys.argv[1:]
t=open(o,encoding='utf-8').read()
if t.count(a)!=1: sys.exit(1)
open(d,'w',encoding='utf-8').write(t.replace(a,b))
PY
  P -q -f "$TMPD/sab.sql" >/dev/null
  eq "$1" "sabotado fura" "$(caso "$5")" "$6"
  eq "$1c" "controle segue igual" "$(caso "$7")" "$8"
  P -q -f "$TMPD/ok.sql" >/dev/null
}
MO=gerar_pedidos_sugeridos_ciclo; OP=gerar_pedidos_oportunidade_ciclo; EV=reposicao_skus_em_envio
sabota S1 $MO "(e.em_envio OR COALESCE(" "(COALESCE(" M1 "14 sem" M2 "14 sem"
sabota S2 $EV "SELECT btrim(s.sku_codigo_antigo) AS de, btrim(s.sku_codigo_novo) AS para" "SELECT NULL::text AS de, NULL::text AS para" M3 "14" M4 "0"
sabota S3 $EV "SELECT btrim(s.sku_codigo_novo), btrim(s.sku_codigo_antigo)" "SELECT NULL::text, NULL::text" M4 "14" M3 "0"
sabota S4 $EV "SELECT meu.sku_codigo_omie::text, par.sku_codigo_omie::text" "SELECT NULL::text, NULL::text" M5 "14" M3 "0"
sabota S5 $EV "AND NULLIF(btrim(p.omie_pedido_compra_numero), '') IS NULL" "" M7 "0" M6 "14"
sabota S16 $EV "'indeterminado_requer_conciliacao', " "" M10 "14 sem" M11 "0 810001=pedido_em_envio_portal"
sabota S17 $EV ", 'aceito_portal_sem_protocolo')" ")" M11 "14 sem" M10 "0 810001=pedido_em_envio_portal"
sabota S6 $EV "AND p.status_envio_portal IN ('enviando_portal', 'indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')" "" M2 "0 810001=pedido_em_envio_portal" M6 "14"
sabota S7 $OP "AND NOT (voeh.sku_codigo_omie::text = ANY (v_em_envio))" "" O1 "30" O2 "30"
sabota S8 $OP "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p_empresa)));" "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_oportunidade_ciclo:' || lower(p_empresa)));" C7 "2 2" O1 "0"
sabota S9 reposicao_falha_recomprada "OR (f.status = 'aprovado_aguardando_disparo' AND f.status_envio_portal = 'erro_nao_retentavel')" "" U1 "14 liberado pendente_envio_portal" C1 "nenhum 14 erro_retentavel"
sabota S10 reposicao__veta_reenvio_recomprado "v_livre := pg_try_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(OLD.empresa)));" "v_livre := true;" C9 "liberado pendente_envio_portal" U1 "14 REENVIO-RECOMPRADO erro_nao_retentavel"
sabota S18 reposicao__veta_reenvio_recomprado "auth.uid() IS NULL AND (" "false AND (" R1 "VERNIZ erro_nao_retentavel" R2 "liberado pendente_envio_portal"
sabota S19 reposicao__veta_reenvio_recomprado "v_livre := pg_try_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(OLD.empresa)));" "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(OLD.empresa))); v_livre := true;" R4 "40P01" U1 "14 REENVIO-RECOMPRADO erro_nao_retentavel"
NR=reposicao_portal_nao_recebeu; MIG_BLOQ="$MIG"; MIG="$MIG_NAO"
sabota S20 $NR "IF NOT private.cap_compras_escrever(auth.uid()) THEN" "IF false THEN" N3 "ok nao_aplicavel" N1 "ok 14 cancelado_humano nao_aplicavel true true"
sabota S21 $NR "AND p.atualizado_em < now() - interval '15 minutes'" "" N4 "ok nao_aplicavel" N5 "só vale para p enviando_portal"
sabota S22 $NR "AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'" "" N6 "ok nao_aplicavel" N4 "o robô mexeu n indeterminado_requer_conciliacao"
sabota S23 $NR "SELECT p.portal_resposta AS doc" "SELECT NULL::jsonb AS doc" N9 "ok nao_aplicavel" N10 "o portal confi indeterminado_requer_conciliacao"
sabota S24 $NR "WHERE t.pedido_id = p_pedido_id" "WHERE false" N10 "ok nao_aplicavel" N9 "o portal confi indeterminado_requer_conciliacao"
sabota S26 $NR "WHERE p.id = p_pedido_id FOR UPDATE" "WHERE p.id = p_pedido_id" N13 "ok nao_aplicavel" N10 "o portal confi indeterminado_requer_conciliacao"
sabota S25 $NR "     AND p.status_envio_portal = p_estado_visto" "" N11 "ok nao_aplicavel" N4 "o robô mexeu n indeterminado_requer_conciliacao"
sabota S29 $NR ", e.doc->>'status'" "" N16 "ok nao_aplicavel" N17 "o portal aceit indeterminado_requer_conciliacao"
sabota S30 $NR ", e.doc->>'envelopeStatus'" "" N17 "ok nao_aplicavel" N16 "o portal aceit indeterminado_requer_conciliacao"
sabota S31 $NR "WHERE a.pedido_id = p_pedido_id" "WHERE false" N18 "ok nao_aplicavel" N10 "o portal confi indeterminado_requer_conciliacao"
sabota S27 $NR ", 'aceito_portal_sem_protocolo']" "]" N14 "ok nao_aplicavel" N10 "o portal confi indeterminado_requer_conciliacao"
sabota S28 $NR "p.status_envio_portal AS resultado" "NULL::text AS resultado" N2 "só vale para p aceito_portal_sem_protocolo" N14 "o portal aceit indeterminado_requer_conciliacao"
MIG="$MIG_BLOQ"
sabota S11 sayerlack_importar_pedido_portal "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));" "" I1 "700 enviando_portal" I3 "600"
sabota S12 envio_portal_claim_ids "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));" "" C3 "700 30 enviando_portal" M1 "0 810001=pedido_em_envio_portal"
sabota S13 envio_portal_lock_candidatos "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));" "" C5 "700 30 enviando_portal" C3 "nenhum 30 erro_retentavel"
eq S14 "restaurado: corpos e atributos da migration" "$(P -Atc "$FOTO")" "$NOVO"

echo "── a migration recusa o que não conhece ──"
so_funcao "$MIG" envio_portal_claim_ids > "$TMPD/ok.sql"
sed 's/portal_erro = NULL,/portal_erro = NULL, /' "$TMPD/ok.sql" > "$TMPD/deriva.sql"; P -q -f "$TMPD/deriva.sql" >/dev/null
eq G1 "corpo vivo desconhecido aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -f "$TMPD/ok.sql" >/dev/null
P -q -c "GRANT EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) TO authenticated" >/dev/null
eq G2 "reserva aberta a usuário comum aborta" "$(aplica "$MIG")" "POS-BE2 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) FROM authenticated" >/dev/null
python3 - "$MIG" "$TMPD/sem.sql" "(e.em_envio OR COALESCE(b.grupo_nao_confirmado" "(COALESCE(b.grupo_nao_confirmado" <<'PY'
import sys
o,d,a,b=sys.argv[1:]; t=open(o,encoding='utf-8').read(); assert t.count(a)==2
i=t.index(a); open(d,'w',encoding='utf-8').write(t[:i]+b+t[i+len(a):])
PY
eq G3 "motor sem o bloqueio aborta" "$(aplica "$TMPD/sem.sql")" "POS-BQ1 FALHOU"
eq G4 "controle: a migration real aplica, com os mesmos corpos e atributos" "$(aplica "$MIG") $(P -Atc "$FOTO")" "APLICOU $NOVO"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO, $HARNESS_LC)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || { echo "REPROVADO"; exit 1; }
echo "BLOQUEIO_EM_ENVIO_OK"
