#!/usr/bin/env bash
# PROVA — 20261231160000_reposicao_aprovar_pedido_com_condicao.sql (sobre a 20261230214406): as DUAS aprovações só aprovam a condição que a
# pessoa viu e que segue ativa no catálogo, com o pedido travado (inclusive com outra conexão mudando o pedido no meio); o lote recusa
# guardrail e o individual não. A recusa é registrada uma vez e a conferência dos itens continua.
# Cada sabotagem roda uma por vez, com o controle verde ao lado. Schema da prod (snapshot).
#
# Rodar: bash db/test-reposicao-aprovar-do-lote.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5761}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG_CONFERIDO="$M/20261227234500_reposicao_retry_minimo_e_trava_promocao.sql"
MIG_RETRY="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_PROMO="$M/20261226233000_preco_portal_item_sem_preco.sql"
MIG_RECOMPRADA="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_TRILHA="$M/20261120120000_pedido_sugerido_evento_auditoria.sql"
TOTAL_ESPERADO=45
MIG_SITUACAO="$M/20261227233000_preco_portal_situacao_e_condicao.sql"

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-aprovar-lote.XXXXXX")"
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
so_funcao() { # $1 arquivo | $2 função → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" "${3:-}" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
m=[x for x in m if sys.argv[3] in x]
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$TMPD/snap.sql" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
P -q >/dev/null <<'SQL'
CREATE SCHEMA IF NOT EXISTS net; CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name text, decrypted_secret text);
CREATE OR REPLACE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
CREATE OR REPLACE FUNCTION public.reposicao_portal_fechado_para(p_empresa text, p_fornecedor text, p_em timestamptz) RETURNS boolean LANGUAGE sql AS 'SELECT false';
SQL
# Colunas e trilha que o snapshot ainda não tem.
sed -n '/^ALTER TABLE public.pedido_compra_item/,/;$/p' "$MIG_PROMO" > "$TMPD/colunas.sql"
grep -q preco_portal_motivo "$TMPD/colunas.sql" || { echo "INFRA: colunas do preço do portal ausentes"; exit 1; }
P -q -f "$TMPD/colunas.sql" >/dev/null
P -q --single-transaction -f "$MIG_TRILHA" >/dev/null
# Permissões de prod que o snapshot não traz (conferidas em 27/12/2026: authenticated tem as duas).
P -q -c "GRANT USAGE ON SCHEMA private, auth TO authenticated; GRANT EXECUTE ON FUNCTION private.cap_compras_ler(uuid) TO authenticated;" >/dev/null
# O corpo que está em prod antes desta migration (a PRE confere o md5 das duas).
{ so_funcao "$MIG_RECOMPRADA" reposicao_falha_recomprada; so_funcao "$MIG_RETRY" sayerlack_retry_orfaos
  so_funcao "$MIG_PROMO" aplicar_promocoes_no_ciclo; so_funcao "$MIG_SITUACAO" reposicao_aposentar_preco_portal; } > "$TMPD/antes.sql"
sed -n '/^ALTER TABLE public.sku_preco_fornecedor_capturado/,/;$/p' "$MIG_PROMO" > "$TMPD/captura.sql"
grep -q condicao_portal "$TMPD/captura.sql" || { echo "INFRA: coluna da condição ausente"; exit 1; }
P -q -f "$TMPD/captura.sql" >/dev/null
P -q -f "$TMPD/antes.sql" >/dev/null
P -q -c "REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated;" >/dev/null   # a ACL de prod
P -q --single-transaction -f "$MIG_CONFERIDO" >/dev/null
MIG="$M/20261230214406_reposicao_aprovar_pedido_do_lote.sql"
P -q --single-transaction -f "$MIG" >/dev/null
MIG2="$M/20261231160000_reposicao_aprovar_pedido_com_condicao.sql"
aplica2() { # "aplicou" só com a saída zero do psql; senão, o motivo da PRE ou o erro como veio
  if P -q --single-transaction -f "$MIG2" > "$TMPD/ap.log" 2>&1; then echo aplicou
  else grep -oE 'PRE FALHOU: [a-z_]+ mudou' "$TMPD/ap.log" | head -1 || head -c 300 "$TMPD/ap.log"; fi; }
P -q --single-transaction -f "$MIG2" >/dev/null
P -q --single-transaction -f "$MIG2" >/dev/null   # de novo: idempotente
sabota() { # $1 função | $2 trecho | $3 troca — o corpo vivo, trocado só ali
  P -Atc "SELECT pg_get_functiondef(p.oid) FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname='$1'" > "$TMPD/bom.sql"
  python3 - "$TMPD/bom.sql" "$2" "$3" > "$TMPD/ruim.sql" <<'PY'
import sys
t=open(sys.argv[1],encoding='utf-8').read()
if t.count(sys.argv[2])!=1: sys.exit('INFRA: sabotagem não casou: '+sys.argv[2])
print(t.replace(sys.argv[2],sys.argv[3]))
PY
  P -q -f "$TMPD/ruim.sql" >/dev/null
}
restaura() { P -q -f "$TMPD/bom.sql" >/dev/null; }


MASTER=00000000-0000-0000-0000-0000000000a1; COMUM=00000000-0000-0000-0000-0000000000a2
P -q -c "SET session_replication_role=replica; INSERT INTO auth.users (id) VALUES ('$MASTER'),('$COMUM'); INSERT INTO public.user_roles (user_id, role) VALUES ('$MASTER','master'),('$COMUM','employee');" >/dev/null
ITENS="'[{\"id\":11,\"sku_codigo_omie\":\"820002\",\"qtde_final\":\"2\",\"fator_embalagem_portal\":null,\"preco_unitario\":\"10\"}]'::jsonb"
P -q -c "INSERT INTO public.omie_condicao_pagamento_catalogo (empresa, codigo, descricao, num_parcelas, ativo) VALUES ('OBEN','030','30 dias',1,true),('OBEN','000','A vista',1,true),('OBEN','099','Fora de uso',1,false),('COLACOR','777','So na outra',1,true);" >/dev/null
OUTRO="'[{\"id\":11,\"sku_codigo_omie\":\"820002\",\"qtde_final\":\"2\",\"fator_embalagem_portal\":null,\"preco_unitario\":\"9\"}]'::jsonb"
pedido() { # $1 status | $2 condição | $3 origem (SQL)
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.pedido_sugerido_evento;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, condicao_pagamento_codigo, condicao_origem)
 VALUES (920,'OBEN','FORNECEDOR TESTE',CURRENT_DATE,'${1:-pendente_aprovacao}','normal',20,1,${2:-'030'},${3:-'padrao_fornecedor'});
INSERT INTO public.pedido_compra_item (id, pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha) VALUES (11,920,'820002',2,2,10,20);
SQL
}
estado() { P -Atc "SELECT '$1 | '||status||' | '||(SELECT count(*) FROM public.pedido_sugerido_evento WHERE evento='aprovacao_recusada') FROM public.pedido_compra_sugerido WHERE id=920"; }
# A tela de verdade: papel authenticated e identidade. Só os vereditos conhecidos passam; o resto aparece como está.
aprova() { # $1 condição | $2 origem | $3 itens | $4 usuário | $5 número → "resposta | status | recusas registradas"
  local r; r="$(P -At -v VERBOSITY=sqlstate -c "SET request.jwt.claim.sub='${4:-$MASTER}'" -c "SET ROLE authenticated" \
    -c "SELECT CASE WHEN x->>'status'='ok' THEN 'aprovou' WHEN x->>'error' ~ 'guardrail' AND x->>'error' ~ 'sozinho' THEN 'guardrail'
          WHEN x->>'error' ~ 'pagamento mudou' THEN 'condicao' WHEN x->>'error' ~ 'conferida ausente' THEN 'sem-condicao' WHEN x->>'error' ~ 'mais ativa' THEN 'inativa'
          WHEN x->>'error' ~ 'os itens mudaram' THEN 'itens' WHEN x->>'error' ~ 'encontrado' THEN 'sumiu' WHEN x->>'error' ~ 'no estado' THEN 'estado' ELSE x::text END
        FROM public.$FN(${5:-920},'prova@teste',${3:-$ITENS},$1,$2) x" 2>&1 | grep -vE '^SET$|: +01000$' | head -1 || true)"
  case "$r" in *42501*) r=42501 ;; esac
  estado "$r"
}
corrida() { # $1 o que a outra conexão muda, com o pedido travado, enquanto o lote aprova
  pedido
  P -q >/dev/null <<SQL &
BEGIN;
UPDATE public.pedido_compra_sugerido SET $1 WHERE id=920;
SELECT pg_advisory_lock(4545);
SELECT pg_sleep(2);
COMMIT;
SQL
  local a=$! n=0
  until [ "$(P -Atc "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=4545 AND granted")" = 1 ]; do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "INFRA: a outra conexão não travou"; return 1; }; sleep 0.1; done
  aprova "'030'" "'padrao_fornecedor'"
  wait "$a"
}
V="'030'"; O="'padrao_fornecedor'"
FN=aprovar_pedido_do_lote

echo "== o que a pessoa viu é o que vale"
pedido; eq A1 "igual ao resumo aprova" "$(aprova "$V" "$O")" "aprovou | aprovado_aguardando_disparo | 0"
pedido pendente_aprovacao "'030'" NULL; eq A2 "sem origem dos dois lados aprova" "$(aprova "$V" NULL)" "aprovou | aprovado_aguardando_disparo | 0"
pedido bloqueado_guardrail; eq B1 "guardrail fica fora do lote" "$(aprova "$V" "$O")" "guardrail | bloqueado_guardrail | 1"
pedido pendente_aprovacao "'000'"; eq B2 "outra condição recusa" "$(aprova "$V" "$O")" "condicao | pendente_aprovacao | 1"
pedido pendente_aprovacao "'030'" "'default_a_vista'"; eq B3 "outra origem recusa" "$(aprova "$V" "$O")" "condicao | pendente_aprovacao | 1"
pedido pendente_aprovacao NULL; eq B4 "condição que sumiu recusa" "$(aprova "$V" "$O")" "condicao | pendente_aprovacao | 1"
pedido pendente_aprovacao "'030'" NULL; eq B5 "origem que sumiu recusa" "$(aprova "$V" "$O")" "condicao | pendente_aprovacao | 1"
pedido pendente_aprovacao NULL; eq B6 "sem condição dos dois lados não aprova" "$(aprova NULL "$O")" "sem-condicao | pendente_aprovacao | 1"
echo "== o que já era conferido continua"
pedido; eq C1 "item que mudou recusa, registrado uma vez só" "$(aprova "$V" "$O" "$OUTRO")" "itens | pendente_aprovacao | 1"
pedido disparado; eq C2 "já disparado recusa, registrado uma vez só" "$(aprova "$V" "$O")" "estado | disparado | 1"
pedido; eq C3 "número que não existe recusa" "$(aprova "$V" "$O" "$ITENS" "$MASTER" 999999)" "sumiu | pendente_aprovacao | 1"
pedido; eq C4 "sem número recusa, sem registro" "$(aprova "$V" "$O" "$ITENS" "$MASTER" NULL)" "sumiu | pendente_aprovacao | 0"
echo "== permissão"
pedido bloqueado_guardrail; eq U1 "quem não é de compras não passa, nem descobre o status" "$(aprova "$V" "$O" "$ITENS" "$COMUM")" "42501 | bloqueado_guardrail | 0"
eq U2 "anônimo não executa" "$(P -Atc "SELECT has_function_privilege('anon','public.aprovar_pedido_do_lote(bigint,text,jsonb,text,text)','EXECUTE')")" f
echo "== condição que saiu do catálogo (lote)"
pedido pendente_aprovacao "'099'"; eq L1 "inativa recusa" "$(aprova "'099'" "$O")" "inativa | pendente_aprovacao | 1"
echo "== aprovação individual"
FN=aprovar_pedido_com_condicao
pedido; eq I1 "igual ao que a pessoa viu aprova" "$(aprova "$V" "$O")" "aprovou | aprovado_aguardando_disparo | 0"
pedido bloqueado_guardrail; eq I2 "guardrail continua aprovável sozinho" "$(aprova "$V" "$O")" "aprovou | aprovado_aguardando_disparo | 0"
pedido bloqueado_guardrail "'000'"; eq I3 "guardrail com outra condição recusa" "$(aprova "$V" "$O")" "condicao | bloqueado_guardrail | 1"
pedido pendente_aprovacao "'099'"; eq I4 "inativa recusa" "$(aprova "'099'" "$O")" "inativa | pendente_aprovacao | 1"
pedido pendente_aprovacao "'777'"; eq I5 "ativa só em outra empresa recusa" "$(aprova "'777'" "$O")" "inativa | pendente_aprovacao | 1"
pedido pendente_aprovacao "'555'"; eq I6 "fora do catálogo recusa" "$(aprova "'555'" "$O")" "inativa | pendente_aprovacao | 1"
pedido disparado "'099'"; eq I7 "já disparado responde o estado, não o catálogo" "$(aprova "'099'" "$O")" "estado | disparado | 1"
pedido; eq I8 "item que mudou recusa, registrado uma vez só" "$(aprova "$V" "$O" "$OUTRO")" "itens | pendente_aprovacao | 1"
pedido; eq I9 "quem não é de compras não passa" "$(aprova "$V" "$O" "$ITENS" "$COMUM")" "42501 | pendente_aprovacao | 0"
eq I10 "anônimo não executa" "$(P -Atc "SELECT has_function_privilege('anon','public.aprovar_pedido_com_condicao(bigint,text,jsonb,text,text)','EXECUTE')")" f
eq I11 "condição trocada durante a aprovação" "$(corrida "condicao_pagamento_codigo='000'")" "condicao | pendente_aprovacao | 1"
FN=aprovar_pedido_do_lote
echo "== outra conexão mudando o pedido no meio"
eq R1 "condição trocada durante a aprovação" "$(corrida "condicao_pagamento_codigo='000'")" "condicao | pendente_aprovacao | 1"
eq R2 "guardrail entrando durante a aprovação" "$(corrida "status='bloqueado_guardrail'")" "guardrail | bloqueado_guardrail | 1"

echo "== sabotagens"
L=aprovar_pedido_do_lote; C=aprovar_pedido_com_condicao; TRAVA="WHERE id = p_pedido_id FOR UPDATE"; GATE="IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN"
PASSOU="aprovou | aprovado_aguardando_disparo | 0"
sabota $L "$TRAVA" "WHERE id = p_pedido_id"; eq S1 "lote sem a trava aprova o guardrail" "$(corrida "status='bloqueado_guardrail'")" "$PASSOU"; restaura
sabota $L "v_status IS DISTINCT FROM 'bloqueado_guardrail'" "true"; pedido bloqueado_guardrail; eq S2 "sem a regra do guardrail ele passa no lote" "$(aprova "$V" "$O")" "$PASSOU"; restaura
sabota $L "$GATE" "IF false THEN"; pedido bloqueado_guardrail; eq S3 "lote sem o gate revela o status" "$(aprova "$V" "$O" "$ITENS" "$COMUM")" "guardrail | bloqueado_guardrail | 0"; restaura
sabota $L "PERFORM private.registrar_evento_pedido_sugerido(" "PERFORM concat("; pedido bloqueado_guardrail; eq S4 "lote sem a trilha perde a recusa" "$(aprova "$V" "$O")" "guardrail | bloqueado_guardrail | 0"; restaura
FN=$C
sabota $C "$TRAVA" "WHERE id = p_pedido_id"; eq S5 "sem a trava aprova a condição que ninguém viu" "$(corrida "condicao_pagamento_codigo='000'")" "$PASSOU"; restaura
sabota $C "v_codigo IS DISTINCT FROM p_condicao_codigo OR " ""; pedido pendente_aprovacao "'000'"; eq S6 "sem comparar o código aprova outra condição" "$(aprova "$V" "$O")" "$PASSOU"; restaura
sabota $C " OR v_origem IS DISTINCT FROM p_condicao_origem" ""; pedido pendente_aprovacao "'030'" "'default_a_vista'"; eq S7 "sem comparar a origem aprova outra escolha" "$(aprova "$V" "$O")" "$PASSOU"; restaura
sabota $C " AND c.ativo)" ")"; pedido pendente_aprovacao "'099'"; eq S8 "sem exigir ativa aprova a que saiu de uso" "$(aprova "'099'" "$O")" "$PASSOU"; restaura
sabota $C "c.empresa = v_empresa AND " ""; pedido pendente_aprovacao "'777'"; eq S9 "sem a empresa aprova a condição da outra" "$(aprova "'777'" "$O")" "$PASSOU"; restaura
sabota $C "IN ('pendente_aprovacao', 'bloqueado_guardrail')" "= 'pendente_aprovacao'"; pedido bloqueado_guardrail "'000'"; eq S10 "guardrail fora da regra aprova outra condição" "$(aprova "$V" "$O")" "$PASSOU"; restaura
sabota $C "$GATE" "IF false THEN"; pedido pendente_aprovacao "'000'"; eq S11 "sem o gate, quem não é de compras descobre a condição" "$(aprova "$V" "$O" "$ITENS" "$COMUM")" "condicao | pendente_aprovacao | 0"; restaura
sabota $C "PERFORM private.registrar_evento_pedido_sugerido(" "PERFORM concat("; pedido pendente_aprovacao "'000'"; eq S12 "sem a trilha a recusa some" "$(aprova "$V" "$O")" "condicao | pendente_aprovacao | 0"; restaura
echo "== a migration não apaga correção que o repositório não conhece"
sabota $L "sozinho" "sozinho!"; eq M1 "corpo desconhecido aborta" "$(aplica2)" "PRE FALHOU: aprovar_pedido_do_lote mudou"; restaura
sabota $C "e escolha outra" "e escolha outra!"; eq M2 "o mesmo na função nova" "$(aplica2)" "PRE FALHOU: aprovar_pedido_com_condicao mudou"; restaura
eq M3 "corpo conhecido reaplica" "$(aplica2)" "aplicou"
FN=$L
echo "== controle depois de restaurar"
pedido; eq K1 "igual ao resumo aprova" "$(aprova "$V" "$O")" "aprovou | aprovado_aguardando_disparo | 0"
eq K2 "condição trocada durante a aprovação" "$(corrida "condicao_pagamento_codigo='000'")" "condicao | pendente_aprovacao | 1"

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ $((PASS+FAIL)) -eq "$TOTAL_ESPERADO" ] || exit 1
echo "APROVAR-DO-LOTE-PROVA-OK"
