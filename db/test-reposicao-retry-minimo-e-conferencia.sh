#!/usr/bin/env bash
# PROVA — 20261227234500_reposicao_retry_minimo_e_trava_promocao.sql (revisão do Codex de 27/12/2026):
#   F · pedido barrado pelo mínimo não segura a fila da retentativa;
#   T · promoção e preço do portal ao mesmo tempo: o total do pedido é a soma dos itens (duas conexões de verdade);
#   C · aprovação conferida: recusa o que mudou, registra a recusa, exige a lista;
#   e as sabotagens, uma por vez, cada uma com o controle verde ao lado.
# Schema da prod (snapshot). Trocados: a janela do portal (provada em test-sayerlack-portal-fechado.sh) e a vista de promoções.
#
# Rodar: bash db/test-reposicao-retry-minimo-e-conferencia.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5743}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261227234500_reposicao_retry_minimo_e_trava_promocao.sql"
MIG_RETRY="$M/20261227200000_reposicao_sayerlack_portal_fechado.sql"
MIG_PROMO="$M/20261226233000_preco_portal_item_sem_preco.sql"
MIG_RECOMPRADA="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
MIG_TRILHA="$M/20261120120000_pedido_sugerido_evento_auditoria.sql"
TOTAL_ESPERADO=31
MIG_SITUACAO="$M/20261227233000_preco_portal_situacao_e_condicao.sql"

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-retry-minimo.XXXXXX")"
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
MD5_ANTES="$(P -Atc "SELECT md5(prosrc) FROM pg_proc WHERE proname='sayerlack_retry_orfaos'")"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null   # de novo: idempotente
P -q >/dev/null <<'SQL'
CREATE TABLE public.av_teste AS SELECT * FROM public.v_promocao_avaliacao_hoje LIMIT 0;
DROP VIEW public.v_promocao_avaliacao_hoje CASCADE;
CREATE VIEW public.v_promocao_avaliacao_hoje AS SELECT * FROM public.av_teste;
SQL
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

limpa() { P -q -c "SET session_replication_role=replica; DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido; DELETE FROM public.av_teste; DELETE FROM public.promocao_campanha; DELETE FROM public.pedido_sugerido_evento;" >/dev/null; }

fila() { # $1 resposta_canal do pedido mais antigo → quem a retentativa manda
  limpa
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, valor_total, num_skus, status_envio_portal, portal_tentativas, aprovado_em, resposta_canal) VALUES
 (901,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'falha_envio',100,1,'pendente_envio_portal',0,now()-interval '2 days',$1),
 (902,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'aprovado_aguardando_disparo',100,1,'pendente_envio_portal',0,now()-interval '1 day',NULL);
SQL
  P -Atc "SELECT COALESCE(public.sayerlack_retry_orfaos()->>'disparado','ninguem')"
}
BARRADO="'{\"gate\":\"minimo_faturamento\",\"erro\":\"teste\"}'::jsonb"

# Item 1 recebe promoção de 10%; item 2 recebe preço do portal na outra conexão, com o cabeçalho travado, como na função real.
corrida() {
  limpa
  P -q >/dev/null <<'SQL'
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus)
 VALUES (910,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'pendente_aprovacao','normal',100,2);
INSERT INTO public.pedido_compra_item (id, pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
 VALUES (1,910,'820001',1,1,100,100),(2,910,'820002',1,1,NULL,NULL);
INSERT INTO public.promocao_campanha (id, empresa, nome, fornecedor_nome, tipo_origem, data_inicio, data_fim) VALUES (77,'OBEN','teste','RENNER SAYERLACK S/A','fornecedor_impoe',CURRENT_DATE-1,CURRENT_DATE+1);
INSERT INTO public.av_teste (item_id, campanha_id, empresa, fornecedor_nome, sku_codigo_omie, desconto_perc, modo_aplicacao)
 VALUES (NULL,77,'OBEN','RENNER SAYERLACK S/A',820001,10,'flat');
SQL
  P -q >/dev/null <<'SQL' &
BEGIN;
SELECT 1 FROM public.pedido_compra_sugerido WHERE id=910 FOR UPDATE;
UPDATE public.pedido_compra_item SET preco_unitario=50, valor_linha=50 WHERE id=2;
UPDATE public.pedido_compra_sugerido SET valor_total=(SELECT sum(valor_linha) FROM public.pedido_compra_item WHERE pedido_id=910) WHERE id=910;
SELECT pg_advisory_lock(4242);
SELECT pg_sleep(3);
COMMIT;
SQL
  local portal=$! n=0
  until [ "$(P -Atc "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=4242 AND granted")" = 1 ]; do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "INFRA: a outra conexão não travou"; return 1; }; sleep 0.1; done
  P -q -c "SELECT * FROM public.aplicar_promocoes_no_ciclo('OBEN', CURRENT_DATE)" >/dev/null
  wait "$portal"
  P -Atc "SELECT 'total='||trim_scale(s.valor_total)||' soma='||trim_scale(sum(i.valor_linha)) FROM public.pedido_compra_sugerido s JOIN public.pedido_compra_item i ON i.pedido_id=s.id GROUP BY s.valor_total"
}

# 930 bloqueado (forward buying) e 940 pendente, os dois com item de preço do portal vencido. A promoção segura 940 por 3 s no meio; a
# aposentadoria entra aí. Travas fora de ordem = impasse: a promoção segura 940 e pede 930, a outra segura 930 e pede 940.
impasse() {
  limpa
  P -q >/dev/null <<'SQL'
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus) VALUES
 (930,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'bloqueado_guardrail','normal',100,1),
 (940,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'pendente_aprovacao','normal',150,2);
INSERT INTO public.pedido_compra_item (id, pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha, modo_promocao, preco_portal_captura_id, preco_portal_unitario, preco_portal_lido_em, preco_portal_condicao) VALUES
 (31,930,'820003',1,1,100,100,'forward_buying',1,100,now()-interval '1 day','COND A'),
 (41,940,'820001',1,1,100,100,NULL,NULL,NULL,NULL,NULL),
 (42,940,'820004',1,1,50,50,NULL,1,50,now()-interval '1 day','COND A');
INSERT INTO public.promocao_campanha (id, empresa, nome, fornecedor_nome, tipo_origem, data_inicio, data_fim) VALUES (77,'OBEN','teste','RENNER SAYERLACK S/A','fornecedor_impoe',CURRENT_DATE-1,CURRENT_DATE+1);
INSERT INTO public.av_teste (item_id, campanha_id, empresa, fornecedor_nome, sku_codigo_omie, desconto_perc, modo_aplicacao)
 VALUES (NULL,77,'OBEN','RENNER SAYERLACK S/A',820001,10,'flat');
INSERT INTO public.sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal)
 VALUES ('oben','1','X',1,'portal_capturado_ok','COND B');
CREATE OR REPLACE FUNCTION public.pausa_teste() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN PERFORM pg_advisory_lock(4343); PERFORM pg_sleep(3); RETURN NEW; END';
DROP TRIGGER IF EXISTS pausa_teste ON public.pedido_compra_item;
CREATE TRIGGER pausa_teste BEFORE UPDATE ON public.pedido_compra_item FOR EACH ROW WHEN (OLD.id = 41 AND NEW.modo_promocao = 'flat') EXECUTE FUNCTION public.pausa_teste();
SQL
  P -q -v VERBOSITY=sqlstate -c "SELECT * FROM public.aplicar_promocoes_no_ciclo('OBEN', CURRENT_DATE)" >/dev/null 2>"$TMPD/promo.err" &
  local promo=$! n=0 a=ok b=ok
  until [ "$(P -Atc "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=4343 AND granted")" = 1 ]; do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "INFRA: a promoção não chegou à pausa: $(head -c 200 "$TMPD/promo.err")"; return 1; }; sleep 0.1; done
  P -q -v VERBOSITY=sqlstate -c "SELECT public.reposicao_aposentar_preco_portal()" >/dev/null 2>"$TMPD/apos.err" || b=erro
  wait "$promo" || a=erro
  P -q -c "DROP TRIGGER pausa_teste ON public.pedido_compra_item; DELETE FROM public.sku_preco_fornecedor_capturado" >/dev/null
  if grep -q '40P01' "$TMPD/promo.err" "$TMPD/apos.err"; then echo "impasse"; return 0; fi
  echo "$a $b $(P -Atc "SELECT string_agg(id||'='||trim_scale(valor_total), ' ' ORDER BY id) FROM public.pedido_compra_sugerido")"
}

pedido() { limpa; P -q >/dev/null <<'SQL'
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus)
 VALUES (920,'OBEN','MIRKA BRASIL LTDA',CURRENT_DATE,'pendente_aprovacao','normal',100,1);
INSERT INTO public.pedido_compra_item (id, pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
 VALUES (11,920,'820002',2,2,10.123456789012345678,20.246913578024691356);
SQL
}
# O preço A entra no pedido enquanto a condição B é gravada: o gatilho da leitura não vê o preço ainda não confirmado. A aprovação vê.
vencido() { # → "resposta | status | preço"
  pedido
  P -q -c "UPDATE public.pedido_compra_item SET preco_unitario=NULL, valor_linha=NULL WHERE id=11" >/dev/null
  P -q >/dev/null <<'SQL' &
BEGIN;
SELECT 1 FROM public.pedido_compra_sugerido WHERE id=920 FOR UPDATE;
UPDATE public.pedido_compra_item SET preco_unitario=7, valor_linha=14, preco_portal_captura_id=1, preco_portal_unitario=7, preco_portal_lido_em=now()-interval '1 hour', preco_portal_condicao='COND A' WHERE id=11;
SELECT pg_advisory_lock(4444);
SELECT pg_sleep(3);
COMMIT;
SQL
  local a=$! n=0 r
  until [ "$(P -Atc "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=4444 AND granted")" = 1 ]; do
    n=$((n+1)); [ "$n" -lt 100 ] || { echo "INFRA: o preço não entrou"; return 1; }; sleep 0.1; done
  P -q -c "INSERT INTO public.sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal) VALUES ('oben','1','X',1,'portal_capturado_ok','COND B'); SELECT public.reposicao_aposentar_preco_portal();" >/dev/null
  [ "${1:-}" = "durante" ] || wait "$a"
  r="$(P -Atc "SELECT CASE WHEN x ? 'error' THEN 'recusou' ELSE 'aprovou' END FROM public.aprovar_pedido_conferido(920,'prova@teste',$(visto 2 7)) x")"
  wait "$a"
  P -Atc "SELECT '$r | '||status||' | '||COALESCE((SELECT preco_unitario::text FROM public.pedido_compra_item WHERE id=11),'NULL') FROM public.pedido_compra_sugerido WHERE id=920"
  P -q -c "DELETE FROM public.sku_preco_fornecedor_capturado" >/dev/null
}
sem_numero() { # aprova com pedido nulo: preço vencido de outro pedido não pode sair
  pedido
  P -q -c "UPDATE public.pedido_compra_item SET preco_unitario=7, valor_linha=14, preco_portal_captura_id=1, preco_portal_unitario=7, preco_portal_lido_em=now()-interval '1 hour', preco_portal_condicao='COND A' WHERE id=11; INSERT INTO public.sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal) VALUES ('oben','1','X',1,'portal_capturado_ok','COND B');" >/dev/null
  P -Atc "SELECT CASE WHEN x ? 'error' THEN 'recusou' ELSE 'aprovou' END FROM public.aprovar_pedido_conferido(NULL,'prova@teste',$(visto 2 7)) x"
  P -Atc "SELECT preco_unitario FROM public.pedido_compra_item WHERE id=11"
  P -q -c "DELETE FROM public.sku_preco_fornecedor_capturado" >/dev/null
}
MASTER=00000000-0000-0000-0000-0000000000a1; COMUM=00000000-0000-0000-0000-0000000000a2
P -q -c "SET session_replication_role=replica; INSERT INTO auth.users (id) VALUES ('$MASTER'),('$COMUM'); INSERT INTO public.user_roles (user_id, role) VALUES ('$MASTER','master'),('$COMUM','employee');" >/dev/null
como() { # $1 usuário | $2 lista vista → a tela de verdade: papel authenticated e identidade
  local r; r="$(P -At -v VERBOSITY=sqlstate -c "SET request.jwt.claim.sub='$1'" -c "SET ROLE authenticated" \
    -c "SELECT CASE WHEN x ? 'error' THEN 'recusou' ELSE 'aprovou' END FROM public.aprovar_pedido_conferido(920,'prova@teste',$2) x" 2>&1 | grep -v '^SET$' | grep -oE 'recusou|aprovou|42501' | head -1)"
  P -Atc "SELECT '$r | '||status||' | '||(SELECT count(*) FROM public.pedido_sugerido_evento WHERE pedido_id=920 AND evento='aprovacao_recusada' AND auth_uid='$1') FROM public.pedido_compra_sugerido WHERE id=920"
}
aprova() { # $1 lista vista → "resposta | status | recusas registradas"
  local r; r="$(P -Atc "SELECT CASE WHEN x ? 'error' THEN 'recusou' ELSE 'aprovou' END FROM public.aprovar_pedido_conferido(920,'prova@teste',$1) x")"
  P -Atc "SELECT '$r | '||status||' | '||(SELECT count(*) FROM public.pedido_sugerido_evento WHERE pedido_id=920 AND evento='aprovacao_recusada') FROM public.pedido_compra_sugerido WHERE id=920"
}
visto() { echo "'[{\"id\":11,\"sku_codigo_omie\":\"820002\",\"qtde_final\":\"$1\",\"fator_embalagem_portal\":null,\"preco_unitario\":\"$2\"}]'::jsonb"; }
EXATO=10.123456789012345678

echo "== fila da retentativa"
eq F1 "barrado pelo mínimo não segura o seguinte" "$(fila "$BARRADO")" 902
eq F2 "falha comum continua sendo a primeira" "$(fila "'{\"erro\":\"teste\"}'::jsonb")" 901
eq F3 "sem resposta registrada continua na fila" "$(fila NULL)" 901
echo "== promoção e preço do portal ao mesmo tempo"
eq T1 "o total é a soma dos itens" "$(corrida)" "total=140 soma=140"
eq T2 "promoção e aposentadoria juntas: sem impasse, totais certos" "$(impasse)" "ok ok 930=0 940=90"
echo "== aprovação conferida"
pedido; eq C1 "lista igual aprova, com o preço de 18 casas" "$(aprova "$(visto 2 $EXATO)")" "aprovou | aprovado_aguardando_disparo | 0"
pedido; eq C2 "preço que mudou recusa e registra" "$(aprova "$(visto 2 9)")" "recusou | pendente_aprovacao | 1"
pedido; eq C3 "quantidade que mudou recusa e registra" "$(aprova "$(visto 3 $EXATO)")" "recusou | pendente_aprovacao | 1"
pedido; eq C4 "preço que chegou onde a tela via vazio" "$(aprova "'[{\"id\":11,\"sku_codigo_omie\":\"820002\",\"qtde_final\":\"2\",\"fator_embalagem_portal\":null,\"preco_unitario\":null}]'::jsonb")" "recusou | pendente_aprovacao | 1"
pedido; eq C5 "sem lista não aprova" "$(aprova NULL::jsonb)" "recusou | pendente_aprovacao | 1"
pedido; eq C6 "lista vazia não aprova" "$(aprova "'[]'::jsonb")" "recusou | pendente_aprovacao | 1"
pedido; eq U1 "comprador logado aprova" "$(como $MASTER "$(visto 2 $EXATO)")" "aprovou | aprovado_aguardando_disparo | 0"
pedido; eq U2 "comprador logado: a recusa fica registrada no nome dele" "$(como $MASTER "$(visto 2 9)")" "recusou | pendente_aprovacao | 1"
pedido; eq U3 "quem não é de compras não aprova" "$(como $COMUM "$(visto 2 $EXATO)")" "42501 | pendente_aprovacao | 0"
eq V1 "preço de condição vencida, gravado em paralelo, não é aprovado" "$(vencido)" "recusou | pendente_aprovacao | NULL"
eq V2 "o mesmo, aprovando enquanto o preço ainda está entrando" "$(vencido durante)" "recusou | pendente_aprovacao | NULL"
eq V3 "sem número de pedido recusa e não mexe nos outros" "$(sem_numero | tr '\n' ' ')" "recusou 7 "
eq C7 "anônimo não executa" "$(P -Atc "SELECT has_function_privilege('anon','public.aprovar_pedido_conferido(bigint,text,jsonb)','EXECUTE')")" f
eq C8 "retentativa segue fechada para a tela" "$(P -Atc "SELECT has_function_privilege('authenticated','public.sayerlack_retry_orfaos()','EXECUTE')")" f

echo "== sabotagens"
sabota sayerlack_retry_orfaos "<> 'minimo_faturamento'" "<> 'sabotado'"; eq S1 "sem a regra o barrado segura a fila" "$(fila "$BARRADO")" 901; restaura
sabota sayerlack_retry_orfaos "COALESCE(resposta_canal->>'gate', '')" "(resposta_canal->>'gate')"; eq S2 "sem o COALESCE some quem não tem resposta" "$(fila NULL)" ninguem; restaura
sabota aplicar_promocoes_no_ciclo "ORDER BY id FOR UPDATE" "ORDER BY id"; eq S3 "sem a trava o total fica menor que a soma" "$(corrida)" "total=90 soma=140"; restaura
sabota aplicar_promocoes_no_ciclo "status IN ('pendente_aprovacao', 'bloqueado_guardrail') AND tipo_ciclo = 'normal'
    ORDER BY id FOR UPDATE" "status = 'pendente_aprovacao' AND tipo_ciclo = 'normal'
    ORDER BY id FOR UPDATE"; eq S7 "sem travar o bloqueado, as duas se prendem" "$(impasse)" impasse; restaura
sabota aprovar_pedido_conferido "p_usuario, p_itens_vistos);" "p_usuario, NULL::jsonb);"; pedido; eq S4 "sem repassar a lista aprova o que mudou" "$(aprova "$(visto 2 9)")" "aprovou | aprovado_aguardando_disparo | 0"; restaura
sabota aprovar_pedido_conferido "PERFORM public.reposicao_aposentar_preco_portal(p_pedido_id);" ""; eq S8 "sem conferir a condição aprova o preço vencido" "$(vencido)" "aprovou | aprovado_aguardando_disparo | 7"; restaura
sabota aprovar_pedido_conferido "IF p_pedido_id IS NULL THEN" "IF false THEN"; eq S9 "sem barrar o nulo, o preço de outro pedido some" "$(sem_numero | tr '\n' ' ')" "recusou  "; restaura
sabota aprovar_pedido_conferido "IF v_res ? 'error' AND" "IF false AND"; pedido; eq S5 "sem a trilha a recusa some" "$(aprova "$(visto 2 9)")" "recusou | pendente_aprovacao | 0"; restaura
sabota aprovar_pedido_conferido "p_itens_vistos IS NULL OR" "false OR"; pedido; eq S6 "sem exigir a lista, nulo ainda é barrado pelo tipo" "$(aprova NULL::jsonb)" "recusou | pendente_aprovacao | 1"; restaura
echo "== controle depois de restaurar"
pedido; eq K1 "aprovação" "$(aprova "$(visto 2 $EXATO)")" "aprovou | aprovado_aguardando_disparo | 0"
pedido; eq K3 "a tela continua aprovando" "$(como $MASTER "$(visto 2 $EXATO)")" "aprovou | aprovado_aguardando_disparo | 0"
eq K2 "a cópia de antes era a de produção" "$MD5_ANTES" 2a1ef316bab7def72daf0a12888f2505

echo; echo "RESULTADO: $PASS ok / $FAIL fail · total $((PASS+FAIL)) (esperado $TOTAL_ESPERADO) · lc=$HARNESS_LC"
[ "$FAIL" -eq 0 ] && [ $((PASS+FAIL)) -eq "$TOTAL_ESPERADO" ] || exit 1
echo "RETRY-MINIMO-PROVA-OK"
