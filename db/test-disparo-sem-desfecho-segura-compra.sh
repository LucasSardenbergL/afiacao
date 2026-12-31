#!/usr/bin/env bash
# PROVA — disparo sem desfecho no Omie segura a compra do item (20261229170000_reposicao_disparo_sem_desfecho_segura_compra.sql):
#   M · motor: segura o item, a embalagem e o código que o substituiu; falha sem marca, com PO, com protocolo ou cancelada não muda;
#   O · oportunidade: idem, pelo gerador real;
#   E · a saída: encerra sem recompra, nunca com tentativa recente, e depois o motor volta a comprar e o cancelamento passa;
#   C · tentativa nova no meio do encerramento: não encerra. E as sabotagens, uma por vez, com controle.
# Schema da prod (snapshot), funções reais. Só v_oportunidade_economica_hoje vira tabela de ofertas.
#
# Rodar: bash db/test-disparo-sem-desfecho-segura-compra.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6671}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261229170000_reposicao_disparo_sem_desfecho_segura_compra.sql"
MIG_MINIMO="$M/20261228030000_reposicao_minimo_forcado_desconta_fila.sql"
MIG_CLAIM="$M/20261116130000_sayerlack_cancelado_antes_do_pedido.sql"
MIG_ANTES="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_BLOQUEIO="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_OPORT="$M/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
MIG_TRAVAS="$M/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_RETRY="$M/20261224235500_reposicao_falha_recomprada_saidas.sql"
MIG_PILOTO="$M/20261206180000_tint_politica_wp_pre_piloto.sql"
TOTAL_ESPERADO=87

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-sem-desfecho.XXXXXX")"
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

P -q --single-transaction -f "$MIG_MINIMO" >/dev/null
# o que o claim lê e o snapshot ainda não traz (colunas e tipos de prod, 2026-12-29)
P -q >/dev/null 2>&1 <<'SQL'
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS portal_situacao_codigo text, ADD COLUMN IF NOT EXISTS portal_situacao_protocolo text,
  ADD COLUMN IF NOT EXISTS portal_situacao_em timestamptz, ADD COLUMN IF NOT EXISTS portal_divergencia_aberta_id bigint,
  ADD COLUMN IF NOT EXISTS importado_portal_em timestamptz, ADD COLUMN IF NOT EXISTS importado_portal_lido_de timestamptz;
CREATE TABLE IF NOT EXISTS public.sayerlack_portal_evidencia (id bigserial PRIMARY KEY, protocolo text, situacao_codigo text, lido_de timestamptz, lido_ate timestamptz);
SQL
{ so_funcao "$MIG_CLAIM" reposicao_claim_disparo; so_funcao "$MIG_RETRY" reposicao_encerrar_disparo_sem_po; } > "$TMPD/claim.sql"
P -q -f "$TMPD/claim.sql" >/dev/null
P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.reposicao_claim_disparo(bigint,text), public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_claim_disparo(bigint,text), public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role; ALTER ROLE service_role BYPASSRLS;
INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('OBEN','830005','830006','consolidar_demanda',(now() AT TIME ZONE 'America/Sao_Paulo')::date,'aplicada');
SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido','id'), 1000);
CREATE TABLE public.oferta_teste AS SELECT * FROM public.v_oportunidade_economica_hoje LIMIT 0;
DROP VIEW public.v_oportunidade_economica_hoje CASCADE;
CREATE VIEW public.v_oportunidade_economica_hoje AS SELECT * FROM public.oferta_teste;
SQL

VELHA="disparo_claim_em=now()-interval '2 days', disparo_claim_por='producao@x'"
# Pedido 700 de 10 un., há 2 dias parado. $1 item do pedido | $2 item que os geradores olham | $3 status | $4 mais colunas | $5 dias do ciclo
cena() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.oferta_teste;
UPDATE public.sku_parametros SET habilitado_reposicao_automatica = (sku_codigo_omie = $2), minimo_forcado_manual = NULL WHERE empresa='OBEN';
UPDATE public.sku_estoque_atual SET estoque_fisico=0, ultima_sincronizacao=now();
INSERT INTO public.oferta_teste (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, cenario, desconto_total_perc, aumento_evitado_perc, preco_item_eoq, aumentos_json, demanda_diaria, qtde_base, qtde_oportunidade, economia_bruta_estimada, custo_capital_efetivo_perc)
 VALUES ('OBEN',$2,'ITEM','MIRKA BRASIL LTDA','aumento_apenas',8,8,10,'[[{"aumento_id":1}]]',1,14,30,24,12);
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, criado_em, atualizado_em, aprovado_em)
 VALUES (700,'OBEN','MIRKA BRASIL LTDA',(now() AT TIME ZONE 'America/Sao_Paulo')::date-${5:-2},'$3','normal',100,1,'nao_aplicavel',now()-interval '2 days',now()-interval '2 days',now()-interval '2 days');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (700,'$1',10,10,10);
UPDATE public.pedido_compra_sugerido SET ${4:-num_skus=1} WHERE id=700;
SQL
}
novos() { P -Atc "SELECT COALESCE(sum(i.qtde_final),0)::int FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido s ON s.id=i.pedido_id WHERE s.id>1000 AND s.status NOT LIKE 'cancelado%';"; }
gera() { P -Atc "SELECT 1 FROM public.$1('OBEN', (now() AT TIME ZONE 'America/Sao_Paulo')::date);" >/dev/null 2>"$TMPD/g.err" || { echo "ERRO $(head -c 250 "$TMPD/g.err")"; return 0; }; novos; }
motor() { gera gerar_pedidos_sugeridos_ciclo; }
oport() { gera gerar_pedidos_oportunidade_ciclo; }
ENC="SET ROLE service_role; SELECT public.reposicao_encerrar_disparo_sem_po(700, (SELECT disparo_claim_em FROM public.pedido_compra_sugerido WHERE id=700), 'ERROR: Pedido nao cadastrado para o Codigo de Integracao [AFI-700]')"
encerra() { P -qAtc "$ENC" 2>&1 | head -1; }
reivindica() { P -qAtc "SET ROLE service_role; SELECT public.reposicao_claim_disparo(700,'producao@x')->>'claimed'" 2>&1 | head -1; }
cancela() { P -At -v VERBOSITY=terse -c "SELECT public.cancelar_pedido_sugerido(700,'u','j')->>'status'" 2>&1 | grep -oE 'CANCEL-COM-DISPARO-PENDENTE|^ok$' | head -1 || true; }
A=830001; QT=830003; GL=830004; ANT=830005; NOV=830006
caso() {
  case "$1" in
    M1) cena $A $A falha_envio "$VELHA"; motor ;;
    M2) cena $A $A falha_envio; motor ;;
    M3) cena $GL $QT falha_envio "$VELHA"; motor ;;
    M4) cena $ANT $NOV falha_envio "$VELHA"; motor ;;
    M5) cena $QT $A falha_envio "$VELHA"; motor ;;
    M6) cena $A $A cancelado_humano "$VELHA"; motor ;;
    M7) cena $A $A falha_envio "$VELHA, omie_pedido_compra_id='9', omie_pedido_compra_numero='9'"; motor ;;
    M8) cena $A $A falha_envio "$VELHA, omie_pedido_compra_id='0', omie_pedido_compra_numero='0'"; motor ;;
    M9) cena $A $A aprovado_aguardando_disparo "$VELHA" 40; motor ;;
    M10) cena $A $A falha_envio "$VELHA, portal_protocolo='P1', status_envio_portal='sucesso_portal'"; motor ;;
    M12) cena $A $A falha_envio "$VELHA, portal_protocolo='P1'"; motor ;;
    # re-disparado agora, ciclo de 40 dias: $LIDO é quando o estoque do item foi lido
    R1) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()" 40; lido "2 hours"; motor ;;
    R2) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()-interval '3 hours'" 40; lido "1 minute"; motor ;;
    R3) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()-interval '9 days'" 40; lido "10 days"; motor ;;
    R4) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()" 40; lido "2 hours"; oport ;;
    R5) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()" 5; lido "2 hours"; motor ;;
    R6) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()" 6; lido "2 hours"; motor ;;
    R7) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()" 8; lido "2 hours"; motor ;;
    R8) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()-interval '60 minutes'" 40; lido "1 minute"; motor ;;
    R9) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()-interval '62 minutes'" 40; lido "1 minute"; motor ;;
    R10) cena $A $A disparado "omie_pedido_compra_id='9', omie_pedido_compra_numero='9', omie_registrado_em=now()-interval '3 hours'" 40; lido "4 hours" "sku_codigo_omie='$A'"; motor ;;
    C5) # segura a trava do motor por 5 s
      cena $A $A falha_envio; rm -f "$TMPD/feito"
      printf "BEGIN;\nSELECT pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));\n\\! touch %s\nSELECT pg_sleep(5);\nCOMMIT;\n" "$TMPD/feito" | P -At >"$TMPD/a.out" 2>&1 & local k=$!
      for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
      P -qAtc "SET lc_messages='C'; SET ROLE service_role; SELECT public.reposicao_claim_disparo(700,'x')" >"$TMPD/r.out" 2>&1 || true
      echo "$(grep -o 'lock timeout' "$TMPD/r.out" | head -1) $(P -Atc "SELECT disparo_claim_em IS NOT NULL FROM public.pedido_compra_sugerido WHERE id=700")"; wait "$k" ;;
    B1) # pendência que já existia quando a migration entrou
      cena $A $A falha_envio "$VELHA"; aplica "$MIG" >/dev/null; encerra ;;
    C2) # a rodada do motor já leu o que está em envio e ainda não gravou; o disparo da falha sem marca chega no meio
      cena $A $A falha_envio; rm -f "$TMPD/feito"
      # shellcheck disable=SC2016  # $$ é do SQL
      printf 'BEGIN;\nSELECT 1 FROM public.gerar_pedidos_sugeridos_ciclo($$OBEN$$, (now() AT TIME ZONE $$America/Sao_Paulo$$)::date);\n\\! touch %s\nSELECT pg_sleep(3);\nCOMMIT;\n' "$TMPD/feito" | P -At >"$TMPD/a.out" 2>&1 & local m=$!
      for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
      reivindica > "$TMPD/r.out" & local q=$!; sleep 1
      local esp; esp="$(P -Atc "SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory'")"
      wait "$m"; wait "$q"; echo "$esp $(cat "$TMPD/r.out") $(novos)" ;;
    C3) cena $A $A falha_envio; echo "$(motor) $(reivindica)" ;;
    C4) cena $A $A falha_envio; echo "$(reivindica) $(motor)" ;;
    M11) cena $A $A falha_envio "$VELHA, omie_pedido_compra_id='9'"; motor ;;
    O1) cena $A $A falha_envio "$VELHA" 40; oport ;;
    O2) cena $A $A falha_envio "num_skus=1" 40; oport ;;
    E1) cena $A $A falha_envio "$VELHA"; echo "$(cancela) $(encerra) $(motor)" ;;
    E2) cena $A $A falha_envio "$VELHA"; echo "$(encerra) $(cancela)" ;;
    E3) cena $A $A falha_envio "$VELHA, disparo_claim_ultimo_em=now()-interval '5 minutes'"; echo "$(encerra) $(motor)" ;;
    E4) cena $A $A falha_envio "$VELHA"; echo "$(reivindica) $(encerra)" ;;
    E5) cena $A $A falha_envio "$VELHA, atualizado_em=now()-interval '5 minutes'"; encerra ;;
    E6) cena $A $A falha_envio "$VELHA, portal_protocolo='P1'"; encerra ;;
    E7) cena $A $A falha_envio "$VELHA, omie_pedido_compra_id='9'"; encerra ;;
    E8) cena $A $A falha_envio "$VELHA, status_envio_portal='indeterminado_requer_conciliacao'"; encerra ;;
    E9) cena $A $A aprovado_aguardando_disparo "$VELHA"; encerra ;;
    E10) cena $A $A falha_envio "disparo_claim_em=now()-interval '5 minutes'"; encerra ;;
    E11) cena $A $A falha_envio "$VELHA, disparo_claim_ultimo_em=now()-interval '16 minutes'"; encerra ;;
    E12) cena $A $A falha_envio "$VELHA, omie_pedido_compra_numero='9'"; encerra ;;
    C1) # a edge reivindica (ainda sem commit) enquanto alguém encerra: quem encerra espera a linha e relê a marca
      cena $A $A falha_envio "$VELHA"; rm -f "$TMPD/feito"
      # shellcheck disable=SC2016  # $$ é do SQL
      printf 'BEGIN;\nSELECT public.reposicao_claim_disparo(700,$$b$$);\n\\! touch %s\nSELECT pg_sleep(2);\nCOMMIT;\n' "$TMPD/feito" | P -At >"$TMPD/a.out" 2>&1 & local a=$!
      for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
      echo "$(encerra) $(P -Atc "SELECT disparo_claim_em IS NOT NULL FROM public.pedido_compra_sugerido WHERE id=700")"; wait "$a" ;;
  esac
}
lido() { P -q -c "SET session_replication_role=replica; UPDATE public.sku_estoque_atual SET ultima_sincronizacao=now()-interval '$1' WHERE ${2:-true}" >/dev/null; }
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[0-9]) FALHOU' "$TMPD/ap.out" | head -1 || echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; fi; }

echo "── antes: a brecha existe ──"
eq A1 "motor recompra o item sem resposta do Omie" "$(caso M1)" 14
eq A2 "a oportunidade já tinha guarda só para a janela dela" "$(caso O1)" 30
eq A4 "disparo no meio da rodada passava: duas compras" "$(caso C2)" "0 true 14"
eq A5 "re-disparado fora da janela era recomprado" "$(caso R1)" 14
eq A3 "sem recompra, a pendência não se encerrava" "$(caso E2)" "f CANCEL-COM-DISPARO-PENDENTE"
echo "── a migration ──"
eq P1 "aplica, duas vezes" "$(aplica "$MIG") $(aplica "$MIG")" "APLICOU APLICOU"
eq M1 "sem resposta do Omie: não recompra" "$(caso M1)" 0
eq M2 "falhou antes de chamar o Omie: recompra como sempre" "$(caso M2)" 14
eq M3 "segura a outra embalagem do grupo" "$(caso M3)" 0
eq M4 "segura o código que o substituiu" "$(caso M4)" 0
eq M5 "item sem relação compra igual" "$(caso M5)" 14
eq M6 "cancelado não segura" "$(caso M6)" 14
eq M7 "com PO registrado não segura" "$(caso M7)" 14
eq M8 "PO '0' é sem PO: segura" "$(caso M8)" 0
eq M9 "aprovado antigo sem desfecho também segura" "$(caso M9)" 0
eq M10 "com protocolo confirmado também segura" "$(caso M10)" 0
eq M12 "protocolo num estado que o motor não conta: segura" "$(caso M12)" 0
eq R1 "re-disparado fora da janela, estoque lido antes: segura" "$(caso R1)" 0
eq R2 "estoque relido depois do disparo: volta ao normal" "$(caso R2)" 14
eq R3 "sync parado não libera, mesmo 9 dias depois" "$(caso R3)" 0
eq R5 "ciclo de 5 dias: a janela do motor cobre, só o que falta" "$(caso R5)" 4
eq R6 "ciclo de 6 dias: já segura" "$(caso R6)" 0
eq R7 "ciclo de 8 dias, fora da janela: segura" "$(caso R7)" 0
eq R8 "estoque lido 59 min depois: ainda segura" "$(caso R8)" 0
eq R9 "estoque lido 61 min depois: libera" "$(caso R9)" 14
eq R10 "só OUTRO item foi relido: segura" "$(caso R10)" 0
eq C5 "motor demora mais que 3 s: o disparo desiste sem abrir pendência" "$(caso C5)" "lock timeout f"
eq R4 "oportunidade: idem" "$(caso R4)" 0
eq B1 "pendência anterior à migration: 15 min contados da aplicação" "$(caso B1)" f
eq C2 "disparo no meio da rodada do motor: espera, vê a recompra e recusa" "$(caso C2)" "1 false 14"
eq C3 "item já recomprado: o banco recusa o disparo" "$(caso C3)" "14 false"
eq C4 "disparo antes da rodada: vai, e o motor não recompra" "$(caso C4)" "true 0"
eq M11 "só o id do PO já basta para não segurar" "$(caso M11)" 14
eq O1 "oportunidade: não recompra" "$(caso O1)" 0
eq O2 "oportunidade: falha antiga sem marca não segura" "$(caso O2)" 30
eq E1 "cancelar é vetado; encerrada a pendência, o motor compra" "$(caso E1)" "CANCEL-COM-DISPARO-PENDENTE t 14"
eq E3 "tentativa há 5 min: não encerra e segue segurando" "$(caso E3)" "f 0"
eq E4 "a tentativa nova carimba, mesmo com pendência antiga" "$(caso E4)" "true f"
eq E5 "falha gravada há 5 min: não" "$(caso E5)" f
eq E6 "com protocolo: não" "$(caso E6)" f
eq E7 "com id do PO: não" "$(caso E7)" f
eq E12 "com número do PO: não" "$(caso E12)" f
eq E8 "portal incerto: não" "$(caso E8)" f
eq E9 "aprovado, ainda em disparo: não" "$(caso E9)" f
eq E10 "pendência de 5 min sem o carimbo novo: não" "$(caso E10)" f
eq E11 "última tentativa há 16 min: encerra" "$(caso E11)" t
eq C1 "reivindicado no meio: não encerra, pendência fica" "$(caso C1)" "f t"

echo "── sabotagens (uma por vez; o controle roda na mesma invocação) ──"
sabota() { # $1 nome | $2 função | $3 de | $4 para | $5 caso | $6 valor furado | $7 caso controle | $8 valor do controle
  so_funcao "$MIG" "$2" > "$TMPD/ok.sql"
  python3 - "$TMPD/ok.sql" "$TMPD/sab.sql" "$3" "$4" <<'PY' || { FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — sabotagem não casou 1x"; return 0; }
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
EV=reposicao_skus_em_envio; EN=reposicao_encerrar_disparo_sem_po; CL=reposicao_claim_disparo
sabota S1 $EV "p.disparo_claim_em IS NOT NULL" "false" M1 14 M2 14
sabota S2 $EV "p.disparo_claim_em IS NOT NULL" "true" M2 0 M1 0
sabota S3 $EV "IN ('aprovado_aguardando_disparo', 'falha_envio')" "IN ('falha_envio')" M9 14 M1 0
sabota S4 $EV "       AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'" "" M11 0 M7 14
sabota S5 $EV "           p.disparo_claim_em IS NOT NULL" "           p.disparo_claim_em IS NOT NULL AND p.portal_protocolo IS NULL" M12 14 M1 0
sabota S13 $EV "p.status IN ('disparado', 'disparado_simulado')" "false" R1 14 M1 0
sabota S14 $EV "::date - 6" "::date - 9" R7 14 R1 0
sabota S17 $EV "e.ultima_sincronizacao - interval '1 hour' >" "e.ultima_sincronizacao >" R8 14 R1 0
sabota S18 $EV "AND e.sku_codigo_omie = i.sku_codigo_omie::text" "" R10 14 R1 0
sabota S15 $CL "    PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(v_empresa)));" "    NULL;" C2 "0 true 14" C3 "14 false"
sabota S16 $CL "WHERE r.bloqueado" "WHERE false" C3 "14 true" C4 "true 0"
ULT="     AND COALESCE(p.disparo_claim_ultimo_em, p.disparo_claim_em) < now() - interval '15 minutes'"
sabota S6 $EN "$ULT" "" E3 "t 14" E5 f
sabota S7 $EN "$ULT" "" C1 "t f" E5 f
sabota S8 $CL "disparo_claim_ultimo_em = clock_timestamp()" "disparo_claim_ultimo_em = disparo_claim_ultimo_em" E4 "true t" E3 "f 0"
sabota S9 $EN "     AND p.atualizado_em < now() - interval '15 minutes'" "" E5 t E3 "f 0"
sabota S10 $EN "     AND NULLIF(btrim(p.portal_protocolo), '') IS NULL" "" E6 t E7 f
sabota S11 $EN "     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'" "" E7 t E6 f
sabota S12 $EN "     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'" "" E12 t E6 f

echo "── a migration recusa o que não conhece ──"
so_funcao "$MIG" $CL > "$TMPD/ok.sql"; sed 's/^  v_div    bigint;/  v_div  bigint;/' "$TMPD/ok.sql" > "$TMPD/deriva.sql"; P -q -f "$TMPD/deriva.sql" >/dev/null
eq G1 "corpo vivo desconhecido aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -f "$TMPD/ok.sql" >/dev/null
P -q -c "GRANT EXECUTE ON FUNCTION public.$EN(bigint,timestamptz,text) TO authenticated" >/dev/null
eq G2 "saída aberta ao usuário comum aborta" "$(aplica "$MIG")" "POS-3 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.$EN(bigint,timestamptz,text) FROM authenticated" >/dev/null
eq G3 "controle: a migration real aplica" "$(aplica "$MIG") $(caso M1)" "APLICOU 0"
eq E2 "encerrada sem recompra: o cancelamento passa" "$(caso E2)" "t ok"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO, $HARNESS_LC)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || { echo "REPROVADO"; exit 1; }
echo "DISPARO_SEM_DESFECHO_OK"
