#!/usr/bin/env bash
# Prova PG17 da migration 20261226210000_pedido_sugerido_cancelamento_sem_volta.sql (P2 deixados pela revisão da 20261226030100).
#   bash db/test-pedido-sugerido-cancelamento-sem-volta.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5489 bash db/test-pedido-sugerido-cancelamento-sem-volta.sh
#
# Roteiro: funções vivas + 20261226030100 (estado de PRODUÇÃO) → a bateria mostra o furo → migration 2x → bateria verde →
# estados recusados → sabotagens, uma camada por vez. Cada rodada compara o CONJUNTO de casos divergentes com o que DEVIA
# divergir: o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
# Fora da prova: os outros 8 gatilhos da tabela (portal, analytics, incidente).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/cancel-semvolta.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5488}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261226210000_pedido_sugerido_cancelamento_sem_volta.sql"
BASE="$REPO_ROOT/supabase/migrations/20261226030100_pedido_sugerido_carimbo_do_cancelamento.sql"   # o que está em prod
ANTES="$REPO_ROOT/db/fixtures/pedido-sugerido-cancelamento-prod-antes.sql"

U=00000000-0000-0000-0000-0000000000a1   # compradora logada (bia@empresa.test)
M=00000000-0000-0000-0000-0000000000a2   # master (master@empresa.test)
N=00000000-0000-0000-0000-0000000000a3   # logado sem e-mail em auth.users
X=00000000-0000-0000-0000-0000000000a4   # logado sem capacidade de compras

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<SQL
ALTER DATABASE prove SET timezone = 'UTC';
SET timezone = 'UTC';
-- auth.uid() do stub já lê request.jwt.claim.sub, como o do Supabase; auth.role() passa a ler o claim irmão.
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('request.jwt.claim.role', true), '') \$f\$;
CREATE SCHEMA IF NOT EXISTS private;
-- Em prod authenticated tem USAGE em auth e em private (as policies chamam auth.uid() e private.cap_*), e NÃO lê auth.users.
GRANT USAGE ON SCHEMA auth, private TO authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;   -- como em prod (pg_roles.rolbypassrls); o stub cria a role sem o atributo
INSERT INTO auth.users (id, email) VALUES ('$U', 'bia@empresa.test'), ('$M', 'master@empresa.test'), ('$N', NULL), ('$X', 'visita@empresa.test');

CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
  AS \$f\$ SELECT (_user_id = '$M' AND _role = 'master') OR (_user_id IN ('$U', '$N', '$X') AND _role = 'employee') \$f\$;
CREATE FUNCTION private.cap_compras_escrever(p_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT p_uid IN ('$U', '$M', '$N') \$f\$;
CREATE FUNCTION private.cap_compras_ler(p_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT p_uid IN ('$U', '$M', '$N') \$f\$;

-- Só as colunas que as funções de cancelamento leem ou gravam; tipos e defaults como em prod (information_schema, psql-ro, 2026-12-26).
CREATE TABLE public.pedido_compra_sugerido (
  id bigint PRIMARY KEY, empresa text NOT NULL DEFAULT 'OBEN', status text NOT NULL DEFAULT 'pendente_aprovacao',
  valor_total numeric NOT NULL DEFAULT 0, num_skus integer NOT NULL DEFAULT 0,
  cancelado_por text, cancelado_em timestamptz, justificativa_cancelamento text,
  status_envio_portal text DEFAULT 'nao_aplicavel', portal_proximo_retry_em timestamptz, portal_erro text, portal_protocolo text,
  portal_resposta jsonb, portal_recusa_definitiva_em timestamptz,
  horario_disparo_real timestamptz, omie_pedido_compra_id text, omie_pedido_compra_numero text,
  disparo_claim_em timestamptz, disparo_claim_por text,
  cancelamento_pos_disparo_motivo text, cancelamento_pos_disparo_evidencia text, cancelamento_pos_disparo_por text,
  cancelamento_pos_disparo_em timestamptz, criado_em timestamptz DEFAULT now(), atualizado_em timestamptz DEFAULT now());
CREATE TABLE public.pedido_compra_item (id bigint PRIMARY KEY, pedido_id bigint NOT NULL, sku_codigo_omie text, sku_descricao text,
  qtde_sugerida numeric, qtde_final numeric, preco_unitario numeric);
CREATE TABLE public.reposicao_cancelamento_pos_disparo_audit (id bigserial PRIMARY KEY, pedido_id bigint NOT NULL, status_anterior text NOT NULL,
  status_novo text NOT NULL, motivo text NOT NULL, evidencia text NOT NULL, justificativa text, omie_pedido_compra_id text, valor_total numeric,
  executado_por text NOT NULL, executado_por_uid uuid, executado_em timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.t_eventos (pedido_id bigint, evento text, usuario text);
CREATE FUNCTION private.registrar_evento_pedido_sugerido(p_pedido_id bigint, p_evento text, p_usuario text, p_detalhe jsonb) RETURNS void
  LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS \$f\$ INSERT INTO public.t_eventos VALUES (p_pedido_id, p_evento, p_usuario) \$f\$;

-- Default do Supabase: tabela nova em public nasce com tudo para authenticated/service_role. Quem barra é a RLS.
GRANT ALL ON public.pedido_compra_sugerido, public.pedido_compra_item TO authenticated, service_role;
ALTER TABLE public.pedido_compra_sugerido ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_compra_item ENABLE ROW LEVEL SECURITY;
-- Policies de prod (pg_policies, 2026-12-26).
CREATE POLICY staff_pedido_compra_sugerido_select ON public.pedido_compra_sugerido FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master')) OR (SELECT public.has_role(auth.uid(), 'employee')));
CREATE POLICY staff_pedido_compra_sugerido_insert ON public.pedido_compra_sugerido FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
CREATE POLICY staff_pedido_compra_sugerido_update ON public.pedido_compra_sugerido FOR UPDATE TO authenticated
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid())))) WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
CREATE POLICY itens_compras ON public.pedido_compra_item FOR ALL TO authenticated
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid())))) WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
SQL
P -q -f "$ANTES" >/dev/null
P -q <<SQL
SET timezone = 'UTC';
-- ACL de prod (has_function_privilege, 2026-12-26): as três RPCs de tela são de authenticated; a do sistema não.
REVOKE ALL ON FUNCTION public.reposicao_encerrar_recusas_definitivas(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reposicao_encerrar_recusas_definitivas(integer) TO service_role;
-- Os dois gatilhos de veto, como em prod (pg_get_triggerdef).
CREATE TRIGGER trg_valida_cancelamento_pos_disparo BEFORE UPDATE ON public.pedido_compra_sugerido
  FOR EACH ROW EXECUTE FUNCTION public.reposicao__valida_cancelamento_pos_disparo();
CREATE TRIGGER trg_veta_cancelamento_com_disparo_pendente BEFORE UPDATE ON public.pedido_compra_sugerido
  FOR EACH ROW EXECUTE FUNCTION public.reposicao__veta_cancelamento_com_disparo_pendente();

-- Semeadura sem usuário (escrita do servidor).
INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em, justificativa_cancelamento) VALUES
  (1, 'pendente_aprovacao', NULL, NULL, NULL),
  (2, 'cancelado_humano', 'ana@empresa.test', '2026-06-01 00:00+00', 'duplicado'),
  (3, 'disparado', NULL, NULL, NULL),
  (4, 'cancelado', 'sistema:dedup', '2026-06-01 00:00+00', 'legado'),
  (5, 'pendente_aprovacao', NULL, NULL, NULL);
UPDATE public.pedido_compra_sugerido SET omie_pedido_compra_id = 'PO-3', horario_disparo_real = '2026-05-01 00:00+00' WHERE id = 3;
INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em, justificativa_cancelamento, cancelamento_pos_disparo_motivo,
    cancelamento_pos_disparo_evidencia, cancelamento_pos_disparo_por, cancelamento_pos_disparo_em) VALUES
  (6, 'cancelado_humano', 'ana@empresa.test', '2026-06-01 00:00+00', 'erro', 'po_excluido_no_omie', 'PO-6', 'ana@empresa.test', '2026-06-01 00:00+00');
INSERT INTO public.pedido_compra_item VALUES (51, 5, 'SKU', 'item', 1, 1, 10);

-- Retrato do pedido: status, autor e se a data é o relógio da transação, a semeada, a que o cliente mandou, ou nenhuma.
CREATE FUNCTION public.t_ped(p_id bigint) RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
  SELECT COALESCE((SELECT status || ' por=' || COALESCE(cancelado_por, 'nulo') || ' em=' ||
    CASE WHEN cancelado_em IS NULL THEN 'nula' WHEN cancelado_em = now() THEN 'agora' WHEN cancelado_em = '2026-06-01 00:00+00' THEN 'semeada'
         WHEN cancelado_em = '2020-01-01 00:00+00' THEN 'FORJADA' ELSE cancelado_em::text END
    FROM pedido_compra_sugerido WHERE id = p_id), 'sem-linha') \$f\$;
-- Os campos que esta migration passa a proteger.
CREATE FUNCTION public.t_pos(p_id bigint) RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
  SELECT 'just=' || COALESCE(justificativa_cancelamento, 'nula') || ' pos=' || COALESCE(cancelamento_pos_disparo_motivo, 'nulo') || '/' ||
    COALESCE(cancelamento_pos_disparo_evidencia, 'nula') || '/' || COALESCE(cancelamento_pos_disparo_por, 'nulo') || '/' ||
    CASE WHEN cancelamento_pos_disparo_em IS NULL THEN 'nula' WHEN cancelamento_pos_disparo_em = now() THEN 'agora'
         WHEN cancelamento_pos_disparo_em = '2026-06-01 00:00+00' THEN 'semeada' ELSE 'FORJADA' END
    FROM pedido_compra_sugerido WHERE id = p_id \$f\$;
-- Roda a escrita e devolve o que aconteceu. Só reconhece as recusas ESPERADAS (SQLSTATE + marca ASCII do ramo); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM LIKE '[CANCEL-POS-DISPARO-SEM-PORTAO]%' THEN RETURN 'recusou:PORTAO'; END IF;
  IF SQLERRM LIKE '[CANCEL-SEM-VOLTA]%' THEN RETURN 'recusou:SEM-VOLTA'; END IF;
  RAISE;
END \$f\$;
SQL

# caso <nome> <uid|svc> <sql; a ÚLTIMA instrução devolve o retrato>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
# Escrita que o banco recusa fora das recusas esperadas vira QUEBROU (sem depender do texto do erro, que muda com o locale).
# Os casos de uma bateria vão numa conexão só. @@OK só sai se nenhuma instrução da transação falhou.
caso() {
  local uid="$2" papel=authenticated
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  cat >> "$SAIDA.sql" <<SQL
\echo @@$1
BEGIN;
SET LOCAL timezone = 'UTC';
SELECT pg_catalog.set_config('request.jwt.claim.sub', '$uid', true), pg_catalog.set_config('request.jwt.claim.role', '$papel', true) \gset x_
SET LOCAL ROLE $papel;
$3
SELECT '@@OK';
ROLLBACK;
SQL
}
roda_casos() {
  P -v ON_ERROR_STOP=0 -qtA -f "$SAIDA.sql" 2>/dev/null | awk '
    function fecha() { if (nome != "") print nome "|" (ok ? out : "QUEBROU") }
    $0 == "@@OK" { ok = 1; next }
    /^@@/ { fecha(); nome = substr($0, 3); out = ""; ok = 0; next }
    { out = out (out == "" ? "" : " ") $0 }
    END { fecha() }' > "$SAIDA"
}

F="'2020-01-01 00:00+00'"
# As RPCs devolvem jsonb; a prova olha só se veio 'ok' ou 'error' e o retrato do pedido.
rpc() { echo "SELECT CASE WHEN r ? 'error' THEN 'rpc=erro' ELSE 'rpc=' || COALESCE(r->>'status', '?') END FROM (SELECT $1 AS r) q;"; }

bateria() {
  SAIDA="$1"; : > "$SAIDA"; : > "$SAIDA.sql"
  local up="UPDATE public.pedido_compra_sugerido SET" pos="cancelamento_pos_disparo_motivo = 'duplicidade_operacional', cancelamento_pos_disparo_evidencia = 'FALSA', cancelamento_pos_disparo_por = 'chefe@empresa.test', cancelamento_pos_disparo_em = $F"
  # ── cancelado é final para quem está logado ──
  caso volta_para_pendente       "$U" "SELECT public.t_tenta(\$t\$$up status = 'pendente_aprovacao' WHERE id = 2\$t\$); SELECT public.t_ped(2);"
  caso volta_do_legado           "$U" "SELECT public.t_tenta(\$t\$$up status = 'expirado_sem_aprovacao' WHERE id = 4\$t\$); SELECT public.t_ped(4);"
  caso master_tambem_nao_volta   "$M" "SELECT public.t_tenta(\$t\$$up status = 'aprovado_aguardando_disparo' WHERE id = 2\$t\$); SELECT public.t_ped(2);"
  # ── campos de quem já foi cancelado ──
  caso troca_justificativa       "$U" "$up justificativa_cancelamento = 'outra' WHERE id = 2; SELECT public.t_pos(2);"
  caso troca_pos_disparo         "$U" "$up $pos WHERE id = 6; SELECT public.t_pos(6);"
  caso apaga_pos_disparo         "$U" "$up cancelamento_pos_disparo_motivo = NULL, cancelamento_pos_disparo_evidencia = NULL, cancelamento_pos_disparo_por = NULL, cancelamento_pos_disparo_em = NULL WHERE id = 6; SELECT public.t_pos(6);"
  caso legado_recancelado_rpc    "$U" "SELECT public.t_tenta(\$t\$SELECT public.cancelar_pedido_sugerido(4, 'x', 'de novo')\$t\$); SELECT public.t_ped(4) || ' ' || public.t_pos(4);"
  caso troca_rotulo              "$U" "SELECT public.t_tenta(\$t\$$up status = 'cancelado_xyz' WHERE id = 2\$t\$); SELECT public.t_ped(2);"
  # ── campos fora do cancelamento ──
  caso pendente_recebe_pos       "$U" "$up $pos WHERE id = 1; SELECT public.t_pos(1);"
  caso pendente_recebe_just      "$U" "$up justificativa_cancelamento = 'antes da hora' WHERE id = 1; SELECT public.t_pos(1);"
  caso cancela_com_pos_forjado   "$U" "$up status = 'cancelado_humano', justificativa_cancelamento = 'motivo', $pos WHERE id = 1; SELECT public.t_ped(1) || ' ' || public.t_pos(1);"
  caso porta_de_outro_pedido     "$U" "SELECT pg_catalog.set_config('app.correcao_cancelamento_pos_disparo', '99', true) \gset y_
$up status = 'cancelado_humano', $pos WHERE id = 1; SELECT public.t_ped(1) || ' ' || public.t_pos(1);"
  caso cria_cancelado_com_pos    "$U" "INSERT INTO public.pedido_compra_sugerido (id, status, justificativa_cancelamento, cancelamento_pos_disparo_motivo, cancelamento_pos_disparo_evidencia, cancelamento_pos_disparo_por, cancelamento_pos_disparo_em) VALUES (90, 'cancelado_humano', 'motivo', 'duplicidade_operacional', 'FALSA', 'chefe@empresa.test', $F); SELECT public.t_ped(90) || ' ' || public.t_pos(90);"
  caso cria_pendente_com_just    "$U" "INSERT INTO public.pedido_compra_sugerido (id, justificativa_cancelamento) VALUES (91, 'antes da hora'); SELECT public.t_ped(91) || ' ' || public.t_pos(91);"
  # ── a porta do master ──
  caso master_corrige            "$M" "$(rpc "public.corrigir_cancelamento_pos_disparo(3, 'chefe@empresa.test', 'po_excluido_no_omie', 'PO-3 excluido', 'j')") SELECT public.t_ped(3) || ' ' || public.t_pos(3);"
  # ── controles: o que já funcionava segue igual ──
  caso rpc_cancela               "$U" "$(rpc "public.cancelar_pedido_sugerido(1, 'x', 'motivo')") SELECT public.t_ped(1) || ' ' || public.t_pos(1);"
  caso rpc_remove_itens          "$U" "$(rpc "public.remover_itens_pedido_sugerido(5, ARRAY[51]::bigint[], 'x')") SELECT public.t_ped(5) || ' ' || public.t_pos(5);"
  caso forja_autor_de_cancelado  "$U" "$up cancelado_por = 'chefe@empresa.test', cancelado_em = $F WHERE id = 2; SELECT public.t_ped(2);"
  caso edita_cancelado_comum     "$U" "$up valor_total = 5 WHERE id = 6; SELECT public.t_ped(6) || ' ' || public.t_pos(6);"
  caso pendente_segue_o_fluxo    "$U" "$up status = 'aprovado_aguardando_disparo' WHERE id = 1; SELECT public.t_ped(1) || ' ' || public.t_pos(1);"
  caso veto_pos_disparo_segue    "$U" "SELECT public.t_tenta(\$t\$$up status = 'cancelado_humano' WHERE id = 3\$t\$); SELECT public.t_ped(3);"
  # ── controles: escrita do servidor segue isenta ──
  caso servidor_reabre           svc  "$up status = 'pendente_aprovacao' WHERE id = 2; SELECT public.t_ped(2);"
  caso servidor_grava_pos        svc  "$up justificativa_cancelamento = 'sistema', $pos WHERE id = 2; SELECT public.t_pos(2);"
  caso servidor_corrige          svc  "$(rpc "public.corrigir_cancelamento_pos_disparo(3, 'varredura', 'po_excluido_no_omie', 'PO-3 excluido', 'j')") SELECT public.t_ped(3) || ' ' || public.t_pos(3);"
  roda_casos
}

cat > "$RODADA/esperado.txt" <<EOF
volta_para_pendente|recusou:SEM-VOLTA cancelado_humano por=ana@empresa.test em=semeada
volta_do_legado|recusou:SEM-VOLTA cancelado por=sistema:dedup em=semeada
master_tambem_nao_volta|recusou:SEM-VOLTA cancelado_humano por=ana@empresa.test em=semeada
troca_justificativa|just=duplicado pos=nulo/nula/nulo/nula
troca_pos_disparo|just=erro pos=po_excluido_no_omie/PO-6/ana@empresa.test/semeada
apaga_pos_disparo|just=erro pos=po_excluido_no_omie/PO-6/ana@empresa.test/semeada
legado_recancelado_rpc|recusou:SEM-VOLTA cancelado por=sistema:dedup em=semeada just=legado pos=nulo/nula/nulo/nula
troca_rotulo|recusou:SEM-VOLTA cancelado_humano por=ana@empresa.test em=semeada
pendente_recebe_pos|just=nula pos=nulo/nula/nulo/nula
pendente_recebe_just|just=nula pos=nulo/nula/nulo/nula
cancela_com_pos_forjado|cancelado_humano por=bia@empresa.test em=agora just=motivo pos=nulo/nula/nulo/nula
porta_de_outro_pedido|cancelado_humano por=bia@empresa.test em=agora just=nula pos=nulo/nula/nulo/nula
cria_cancelado_com_pos|cancelado_humano por=bia@empresa.test em=agora just=motivo pos=nulo/nula/nulo/nula
cria_pendente_com_just|pendente_aprovacao por=nulo em=nula just=nula pos=nulo/nula/nulo/nula
master_corrige|rpc=ok cancelado_humano por=master@empresa.test em=agora just=j pos=po_excluido_no_omie/PO-3 excluido/master@empresa.test/agora
rpc_cancela|rpc=ok cancelado_humano por=bia@empresa.test em=agora just=motivo pos=nulo/nula/nulo/nula
rpc_remove_itens|rpc=ok cancelado_humano por=bia@empresa.test em=agora just=Todos os itens foram removidos manualmente pos=nulo/nula/nulo/nula
forja_autor_de_cancelado|cancelado_humano por=ana@empresa.test em=semeada
edita_cancelado_comum|cancelado_humano por=ana@empresa.test em=semeada just=erro pos=po_excluido_no_omie/PO-6/ana@empresa.test/semeada
pendente_segue_o_fluxo|aprovado_aguardando_disparo por=nulo em=nula just=nula pos=nulo/nula/nulo/nula
veto_pos_disparo_segue|recusou:PORTAO disparado por=nulo em=nula
servidor_reabre|pendente_aprovacao por=ana@empresa.test em=semeada
servidor_grava_pos|just=sistema pos=duplicidade_operacional/FALSA/chefe@empresa.test/FORJADA
servidor_corrige|rpc=ok cancelado_humano por=varredura em=agora just=j pos=po_excluido_no_omie/PO-3 excluido/varredura/agora
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$arq" | tr -d ' ')" = "$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')" ] || { echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    { diff "$RODADA/esperado.txt" "$arq" || true; } | sed 's/^/      /'
    FAIL=$((FAIL+1))
  fi
}

ROTULO="legado_recancelado_rpc troca_rotulo"
VOLTA="volta_para_pendente volta_do_legado master_tambem_nao_volta $ROTULO"
FURO="$VOLTA troca_justificativa troca_pos_disparo apaga_pos_disparo pendente_recebe_pos pendente_recebe_just cancela_com_pos_forjado porta_de_outro_pedido cria_cancelado_com_pos cria_pendente_com_just master_corrige"

P -q --single-transaction -f "$BASE" >/dev/null
echo "── ANTES: produção ──"
bateria "$RODADA/antes.txt"; confere "estado de producao" "$RODADA/antes.txt" "$FURO"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# recusa <rótulo> <SQL que estraga> <trecho ASCII esperado> <SQL que desfaz>
recusa() {
  P -q -c "$2" >/dev/null
  if P -q --single-transaction -f "$MIG" > "$RODADA/rec.log" 2>&1; then echo "  ❌ $1 — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$3" "$RODADA/rec.log"; then echo "  ✅ $1 — recusou"; PASS=$((PASS+1))
  else echo "  ❌ $1 — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1)); fi
  P -q -c "$4" >/dev/null
}
echo "── estados recusados ──"
recusa "POS: coluna que a funcao grava com outro nome" \
  "ALTER TABLE public.pedido_compra_sugerido RENAME COLUMN cancelamento_pos_disparo_em TO outra" \
  "POS: public.pedido_compra_sugerido sem a coluna cancelamento_pos_disparo_em" \
  "ALTER TABLE public.pedido_compra_sugerido RENAME COLUMN outra TO cancelamento_pos_disparo_em"
recusa "POS: gatilho desligado" \
  "ALTER TABLE public.pedido_compra_sugerido DISABLE TRIGGER trg_carimba_cancelamento" \
  "sem o gatilho trg_carimba_cancelamento ativo" \
  "ALTER TABLE public.pedido_compra_sugerido ENABLE TRIGGER trg_carimba_cancelamento"

# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION private.pedido_sugerido_carimba_cancelamento/,/^\$function\$;/p' "$MIG" > "$RODADA/orig.sql"
[ -s "$RODADA/orig.sql" ] || { echo "HARNESS VERMELHO: não achei o corpo da função na migration"; exit 1; }
# PRE: outra versão da função viva → não atropela.
sed "s/NEW.cancelado_em := now();/NEW.cancelado_em := clock_timestamp();/" "$RODADA/orig.sql" > "$RODADA/outra.sql"
P -q -f "$RODADA/outra.sql" >/dev/null
recusa "PRE: funcao viva com corpo desconhecido" "SELECT 1" "PRE: pedido_sugerido_carimba_cancelamento com corpo inesperado" "SELECT 1"
P -q -f "$RODADA/orig.sql" >/dev/null

# sabota <rótulo> <expressão sed sobre o corpo> <casos que devem ficar vermelhos>
sabota() {
  sed "$2" "$RODADA/orig.sql" > "$RODADA/sab.sql"
  if cmp -s "$RODADA/orig.sql" "$RODADA/sab.sql"; then echo "  ❌ $1 — sed sem efeito"; FAIL=$((FAIL+1)); return; fi
  P -q -f "$RODADA/sab.sql" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$1" "$RODADA/sab.txt" "$3"
  P -q -f "$RODADA/orig.sql" >/dev/null
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota "S1 sem o veto da volta" "s/IF v_era AND NEW.status IS DISTINCT FROM OLD.status THEN/IF false THEN/" "$VOLTA"
sabota "S2 veto vale para qualquer saida de status" "s/IF v_era AND NEW.status IS DISTINCT FROM OLD.status THEN/IF TG_OP = 'UPDATE' AND (v_era OR NOT v_fica) AND NEW.status IS DISTINCT FROM OLD.status THEN/" "pendente_segue_o_fluxo"
sabota "S3 nao congela a justificativa" "s/NEW.justificativa_cancelamento := OLD.justificativa_cancelamento;/NULL;/" "troca_justificativa pendente_recebe_just"
sabota "S4 nao zera a justificativa na criacao" "s/NEW.justificativa_cancelamento := NULL;/NULL;/" "cria_pendente_com_just"
sabota "S5 nao congela o autor pos-disparo" "s/NEW.cancelamento_pos_disparo_por := OLD.cancelamento_pos_disparo_por;/NULL;/" "troca_pos_disparo apaga_pos_disparo pendente_recebe_pos cancela_com_pos_forjado porta_de_outro_pedido"
sabota "S6 nao congela a data pos-disparo" "s/NEW.cancelamento_pos_disparo_em := OLD.cancelamento_pos_disparo_em;/NULL;/" "troca_pos_disparo apaga_pos_disparo pendente_recebe_pos cancela_com_pos_forjado porta_de_outro_pedido"
sabota "S7 nao congela motivo e evidencia" "s/NEW.cancelamento_pos_disparo_[me][ov][a-z]* := OLD[^;]*;/NULL;/" "troca_pos_disparo apaga_pos_disparo pendente_recebe_pos cancela_com_pos_forjado porta_de_outro_pedido"
sabota "S8 criacao aceita os campos pos-disparo" "s/NEW.cancelamento_pos_disparo_[a-z]* := NULL;/NULL;/" "cria_cancelado_com_pos"
sabota "S9 porta aberta para qualquer pedido" "s/IS NOT DISTINCT FROM NEW.id::text THEN/IS NOT NULL THEN/" "porta_de_outro_pedido"
sabota "S10 porta nunca reconhecida" "s/IS NOT DISTINCT FROM NEW.id::text THEN/= 'nunca' THEN/" "master_corrige"
sabota "S11 autor pos-disparo vem do navegador" "s/NEW.cancelamento_pos_disparo_por := NEW.cancelado_por;/NULL;/" "master_corrige"
sabota "S12 nao congela o carimbo original" "s/NEW.cancelado_por := OLD.cancelado_por;/NULL;/" "forja_autor_de_cancelado"
sabota "S13 prende tambem o servidor" "s/IF v_uid IS NULL THEN RETURN NEW; END IF;/NULL;/" "servidor_reabre servidor_grava_pos servidor_corrige"
sabota "S14 troca de rotulo entre cancelados passa" "s/IF v_era AND NEW.status IS DISTINCT FROM OLD.status THEN/IF v_era AND NOT v_fica THEN/" "$ROTULO"

echo "── restaura e reconfere ──"
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
