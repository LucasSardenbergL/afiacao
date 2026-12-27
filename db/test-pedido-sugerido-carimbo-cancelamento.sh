#!/usr/bin/env bash
# Prova PG17 da migration 20261226030100_pedido_sugerido_carimbo_do_cancelamento.sql (P2-B da revisão retroativa de 25/12).
#   bash db/test-pedido-sugerido-carimbo-cancelamento.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5487 bash db/test-pedido-sugerido-carimbo-cancelamento.sh
#
# Roteiro: estado de PRODUÇÃO (as 6 funções vivas que gravam ou vetam o cancelamento, a RLS de escrita e os dois gatilhos
# de veto) → a bateria mostra o furo → migration 2x → bateria verde → estados que a PÓS recusa → sabotagens, uma camada
# por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o conjunto que DEVIA divergir: o mesmo
# confere prova o dente (os vermelhos) e o controle (o resto verde).
# Os casos legado_recancelado_por_rpc e rpc_master_corrige registram o comportamento DESTA migration (justificativa nova sob
# autor antigo; dois autores na correção pós-disparo). A 20261226200000 corrige os dois nas RPCs — prova própria em
# db/test-pedido-sugerido-cancelamento-um-acontecimento.sh, que confere justificativa, os dois autores e a trilha.
# Fora da prova: os outros 8 gatilhos da tabela (portal, analytics, incidente) — nenhum lê nem grava cancelado_por/cancelado_em.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/carimbo-cancel.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5486}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261226030100_pedido_sugerido_carimbo_do_cancelamento.sql"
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
INSERT INTO public.pedido_compra_item VALUES (51, 5, 'SKU', 'item', 1, 1, 10);

-- Retrato do pedido: status, autor e se a data é o relógio da transação, a semeada, a que o cliente mandou, ou nenhuma.
CREATE FUNCTION public.t_ped(p_id bigint) RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
  SELECT COALESCE((SELECT status || ' por=' || COALESCE(cancelado_por, 'nulo') || ' em=' ||
    CASE WHEN cancelado_em IS NULL THEN 'nula' WHEN cancelado_em = now() THEN 'agora' WHEN cancelado_em = '2026-06-01 00:00+00' THEN 'semeada'
         WHEN cancelado_em = '2020-01-01 00:00+00' THEN 'FORJADA' ELSE cancelado_em::text END
    FROM pedido_compra_sugerido WHERE id = p_id), 'sem-linha') \$f\$;
-- Roda a escrita e devolve o que aconteceu. Só reconhece as recusas ESPERADAS (SQLSTATE + marca ASCII do ramo); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM LIKE '[CANCEL-POS-DISPARO-SEM-PORTAO]%' THEN RETURN 'recusou:PORTAO'; END IF;
  RAISE;
END \$f\$;
SQL

# caso <nome> <uid|svc> <sql; a ÚLTIMA instrução devolve o retrato>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
# Escrita que o banco recusa fora das recusas esperadas vira QUEBROU (sem depender do texto do erro, que muda com o locale).
caso() {
  local nome="$1" uid="$2" sql="$3" out papel=authenticated
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
SET LOCAL timezone = 'UTC';
SELECT pg_catalog.set_config('request.jwt.claim.sub', '$uid', true), pg_catalog.set_config('request.jwt.claim.role', '$papel', true) \gset x_
SET LOCAL ROLE $papel;
$sql
ROLLBACK;
SQL
)"; then :; else out="QUEBROU"; fi
  echo "$nome|$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')" >> "$SAIDA"
}

F="'2020-01-01 00:00+00'"
# As RPCs devolvem jsonb; a prova olha só se veio 'ok' ou 'error' e o retrato do pedido.
rpc() { echo "SELECT CASE WHEN r ? 'error' THEN 'rpc=erro' ELSE 'rpc=' || COALESCE(r->>'status', '?') END FROM (SELECT $1 AS r) q;"; }

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── pedido JÁ cancelado: logado não troca quem cancelou nem quando ──
  caso forja_autor_de_cancelado   "$U" "UPDATE public.pedido_compra_sugerido SET cancelado_por = 'chefe@empresa.test' WHERE id = 2; SELECT public.t_ped(2);"
  caso forja_data_de_cancelado    "$U" "UPDATE public.pedido_compra_sugerido SET cancelado_em = $F WHERE id = 2; SELECT public.t_ped(2);"
  caso apaga_autor_e_data         "$U" "UPDATE public.pedido_compra_sugerido SET cancelado_por = NULL, cancelado_em = NULL WHERE id = 2; SELECT public.t_ped(2);"
  caso legado_recancelado_por_rpc "$U" "$(rpc "public.cancelar_pedido_sugerido(4, 'chefe@empresa.test', 'de novo')") SELECT public.t_ped(4);"
  # ── o cancelamento em si: autor e data são do servidor, por qualquer caminho ──
  caso cancela_direto_forjando    "$U" "UPDATE public.pedido_compra_sugerido SET status = 'cancelado_humano', cancelado_por = 'chefe@empresa.test', cancelado_em = $F WHERE id = 1; SELECT public.t_ped(1);"
  caso rpc_cancela_autor_falso    "$U" "$(rpc "public.cancelar_pedido_sugerido(1, 'chefe@empresa.test', 'motivo')") SELECT public.t_ped(1);"
  caso rpc_remove_itens_falso     "$U" "$(rpc "public.remover_itens_pedido_sugerido(5, ARRAY[51]::bigint[], 'chefe@empresa.test')") SELECT public.t_ped(5);"
  caso rpc_master_corrige         "$M" "$(rpc "public.corrigir_cancelamento_pos_disparo(3, 'chefe@empresa.test', 'po_excluido_no_omie', 'PO-3 excluido', 'j')") SELECT public.t_ped(3) || ' pos_por=' || (SELECT cancelamento_pos_disparo_por FROM public.pedido_compra_sugerido WHERE id = 3);"
  caso sem_email_grava_o_id       "$N" "$(rpc "public.cancelar_pedido_sugerido(1, 'chefe@empresa.test', 'motivo')") SELECT public.t_ped(1);"
  caso reabre_e_cancela_de_novo   "$U" "UPDATE public.pedido_compra_sugerido SET status = 'pendente_aprovacao' WHERE id = 2; SELECT public.t_ped(2); $(rpc "public.cancelar_pedido_sugerido(2, 'chefe@empresa.test', 'outro')") SELECT public.t_ped(2);"
  # ── criação logada ──
  caso cria_cancelado_forjado     "$U" "INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em) VALUES (90, 'cancelado_humano', 'chefe@empresa.test', $F); SELECT public.t_ped(90);"
  caso cria_pendente_com_carimbo  "$U" "INSERT INTO public.pedido_compra_sugerido (id, cancelado_por, cancelado_em) VALUES (91, 'chefe@empresa.test', $F); SELECT public.t_ped(91);"
  # ── controles: escrita comum logada, vetos e recusas seguem iguais ──
  caso edita_cancelado_comum      "$U" "UPDATE public.pedido_compra_sugerido SET valor_total = 5 WHERE id = 2; SELECT public.t_ped(2) || ' valor=' || (SELECT valor_total FROM public.pedido_compra_sugerido WHERE id = 2);"
  caso edita_pendente_comum       "$U" "UPDATE public.pedido_compra_sugerido SET valor_total = 5 WHERE id = 1; SELECT public.t_ped(1) || ' valor=' || (SELECT valor_total FROM public.pedido_compra_sugerido WHERE id = 1);"
  caso cria_pendente_comum        "$U" "INSERT INTO public.pedido_compra_sugerido (id) VALUES (92); SELECT public.t_ped(92);"
  caso rpc_recancelar_e_recusada  "$U" "$(rpc "public.cancelar_pedido_sugerido(2, 'chefe@empresa.test', 'de novo')") SELECT public.t_ped(2);"
  caso veto_pos_disparo_segue     "$U" "SELECT public.t_tenta(\$t\$UPDATE public.pedido_compra_sugerido SET status = 'cancelado_humano' WHERE id = 3\$t\$); SELECT public.t_ped(3);"
  caso sem_capacidade_nao_escreve "$X" "UPDATE public.pedido_compra_sugerido SET cancelado_por = 'chefe@empresa.test' WHERE id = 2; SELECT public.t_ped(2);"
  # ── controles: escrita do servidor (sem usuário) não é carimbada ──
  caso servidor_cancela_rotulado  svc  "UPDATE public.pedido_compra_sugerido SET status = 'cancelado', cancelado_por = 'sistema:recusa_portal', cancelado_em = $F WHERE id = 1; SELECT public.t_ped(1);"
  caso servidor_concilia_cancelado svc "UPDATE public.pedido_compra_sugerido SET cancelado_por = 'conciliacao', cancelado_em = $F WHERE id = 2; SELECT public.t_ped(2);"
  caso servidor_rpc_cancela       svc  "$(rpc "public.cancelar_pedido_sugerido(1, 'robo', 'motivo')") SELECT public.t_ped(1);"
  caso servidor_cria_cancelado    svc  "INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em) VALUES (93, 'cancelado', 'importacao', $F); SELECT public.t_ped(93);"
}

cat > "$RODADA/esperado.txt" <<EOF
forja_autor_de_cancelado|cancelado_humano por=ana@empresa.test em=semeada
forja_data_de_cancelado|cancelado_humano por=ana@empresa.test em=semeada
apaga_autor_e_data|cancelado_humano por=ana@empresa.test em=semeada
legado_recancelado_por_rpc|rpc=ok cancelado_humano por=sistema:dedup em=semeada
cancela_direto_forjando|cancelado_humano por=bia@empresa.test em=agora
rpc_cancela_autor_falso|rpc=ok cancelado_humano por=bia@empresa.test em=agora
rpc_remove_itens_falso|rpc=ok cancelado_humano por=bia@empresa.test em=agora
rpc_master_corrige|rpc=ok cancelado_humano por=master@empresa.test em=agora pos_por=chefe@empresa.test
sem_email_grava_o_id|rpc=ok cancelado_humano por=$N em=agora
reabre_e_cancela_de_novo|pendente_aprovacao por=ana@empresa.test em=semeada rpc=ok cancelado_humano por=bia@empresa.test em=agora
cria_cancelado_forjado|cancelado_humano por=bia@empresa.test em=agora
cria_pendente_com_carimbo|pendente_aprovacao por=nulo em=nula
edita_cancelado_comum|cancelado_humano por=ana@empresa.test em=semeada valor=5
edita_pendente_comum|pendente_aprovacao por=nulo em=nula valor=5
cria_pendente_comum|pendente_aprovacao por=nulo em=nula
rpc_recancelar_e_recusada|rpc=erro cancelado_humano por=ana@empresa.test em=semeada
veto_pos_disparo_segue|recusou:PORTAO disparado por=nulo em=nula
sem_capacidade_nao_escreve|cancelado_humano por=ana@empresa.test em=semeada
servidor_cancela_rotulado|cancelado por=sistema:recusa_portal em=FORJADA
servidor_concilia_cancelado|cancelado_humano por=conciliacao em=FORJADA
servidor_rpc_cancela|rpc=ok cancelado_humano por=robo em=agora
servidor_cria_cancelado|cancelado por=importacao em=FORJADA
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

JA_CANCELADO="forja_autor_de_cancelado forja_data_de_cancelado apaga_autor_e_data legado_recancelado_por_rpc"
ENTRA_UPDATE="cancela_direto_forjando rpc_cancela_autor_falso rpc_remove_itens_falso rpc_master_corrige sem_email_grava_o_id reabre_e_cancela_de_novo"
CRIA="cria_cancelado_forjado cria_pendente_com_carimbo"
FURO="$JA_CANCELADO $ENTRA_UPDATE $CRIA"
SERVIDOR="servidor_cancela_rotulado servidor_concilia_cancelado servidor_rpc_cancela servidor_cria_cancelado"

echo "── ANTES: produção (autor e data do cancelamento são de quem escreve) ──"
bateria "$RODADA/antes.txt"; confere "estado de producao" "$RODADA/antes.txt" "$FURO"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 do corpo: $(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.pedido_sugerido_carimba_cancelamento()'::regprocedure")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# recusa <rótulo> <SQL que estraga o estado> <trecho ASCII esperado na recusa> <SQL que desfaz>
recusa() {
  local rotulo="$1" estraga="$2" trecho="$3" desfaz="$4"
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$MIG" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
echo "── PÓS (a migration recusa estado em que o carimbo não valeria) ──"
recusa "POS: coluna que a funcao grava com outro nome" \
  "ALTER TABLE public.pedido_compra_sugerido RENAME COLUMN cancelado_em TO cancelado_quando" \
  "POS: public.pedido_compra_sugerido sem a coluna cancelado_em" \
  "ALTER TABLE public.pedido_compra_sugerido RENAME COLUMN cancelado_quando TO cancelado_em"
recusa "POS: coluna de data com outro tipo" \
  "ALTER TABLE public.pedido_compra_sugerido ALTER COLUMN cancelado_em TYPE timestamp" \
  "POS: public.pedido_compra_sugerido sem a coluna cancelado_em" \
  "ALTER TABLE public.pedido_compra_sugerido ALTER COLUMN cancelado_em TYPE timestamptz"
# A própria migration religa o gatilho e refaz o ACL, então esses dois estados se provam com a migration sem o trecho que os conserta.
sem_trecho() {  # sem_trecho <rótulo> <expressão sed que tira o conserto> <SQL que estraga> <trecho esperado> <SQL que desfaz>
  local rotulo="$1" expr="$2" estraga="$3" trecho="$4" desfaz="$5"
  sed "$expr" "$MIG" > "$RODADA/mig-sem.sql"
  if cmp -s "$MIG" "$RODADA/mig-sem.sql"; then echo "  ❌ $rotulo — o sed não alterou a migration"; FAIL=$((FAIL+1)); return; fi
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$RODADA/mig-sem.sql" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
sem_trecho "POS: funcao executavel por authenticated (sem o REVOKE)" \
  "/^REVOKE ALL ON FUNCTION private.pedido_sugerido_carimba_cancelamento/d" \
  "GRANT EXECUTE ON FUNCTION private.pedido_sugerido_carimba_cancelamento() TO authenticated" \
  "POS: anon/authenticated/PUBLIC executam pedido_sugerido_carimba_cancelamento" \
  "REVOKE EXECUTE ON FUNCTION private.pedido_sugerido_carimba_cancelamento() FROM authenticated"
sem_trecho "POS: gatilho so no UPDATE (a criacao ficaria de fora)" \
  "s/^CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE ON/CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE UPDATE ON/" \
  "SELECT 1" \
  "POS: public.pedido_compra_sugerido sem o gatilho trg_carimba_cancelamento" \
  "SELECT 1"
sem_trecho "POS: corpo diferente do provado" \
  "s/NEW.cancelado_em := now();/NEW.cancelado_em := clock_timestamp();/" \
  "SELECT 1" \
  "POS: pedido_sugerido_carimba_cancelamento com corpo diferente do provado" \
  "SELECT 1"
P -q --single-transaction -f "$MIG" >/dev/null

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION private.pedido_sugerido_carimba_cancelamento/,/^\$function\$;/p' "$MIG" > "$RODADA/orig.sql"
[ -s "$RODADA/orig.sql" ] || { echo "HARNESS VERMELHO: não achei o corpo da função na migration"; exit 1; }
# sabota <rótulo> <expressão sed sobre o corpo> <casos que devem ficar vermelhos>
sabota() {
  local rotulo="$1" expr="$2" devem="$3" arq="$RODADA/sab.sql"
  sed "$expr" "$RODADA/orig.sql" > "$arq"
  if cmp -s "$RODADA/orig.sql" "$arq"; then
    echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return
  fi
  P -q -f "$arq" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
  P -q -f "$RODADA/orig.sql" >/dev/null
}
# sabota_ddl <rótulo> <SQL que estraga> <SQL que desfaz> <casos que devem ficar vermelhos>
sabota_ddl() {
  P -q -c "$2" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$1" "$RODADA/sab.txt" "$4"
  P -q -c "$3" >/dev/null
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota_ddl "S1 gatilho desligado (o furo original)" \
  "ALTER TABLE public.pedido_compra_sugerido DISABLE TRIGGER trg_carimba_cancelamento" \
  "ALTER TABLE public.pedido_compra_sugerido ENABLE TRIGGER trg_carimba_cancelamento" "$FURO"
sabota_ddl "S2 gatilho so no UPDATE" \
  "CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE UPDATE ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento()" \
  "CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento()" "$CRIA"
sabota "S3 nao congela o autor de pedido ja cancelado" \
  "s/NEW.cancelado_por := OLD.cancelado_por;/NULL;/" "forja_autor_de_cancelado apaga_autor_e_data legado_recancelado_por_rpc"
sabota "S4 nao congela a data de pedido ja cancelado" \
  "s/NEW.cancelado_em := OLD.cancelado_em;/NULL;/" "forja_data_de_cancelado apaga_autor_e_data legado_recancelado_por_rpc"
sabota "S5 data do cancelamento vem de quem escreve" \
  "s/NEW.cancelado_em := now();/NULL;/" "cancela_direto_forjando cria_cancelado_forjado"
sabota "S6 nunca reconhece a entrada em cancelado" \
  "s/IF v_entra THEN/IF false THEN/" "$ENTRA_UPDATE cria_cancelado_forjado"
sabota "S7 toda escrita em cancelado conta como novo cancelamento" \
  "s/AND (TG_OP = 'INSERT' OR NOT COALESCE(OLD.status LIKE 'cancelad%', false));/AND true;/" "$JA_CANCELADO edita_cancelado_comum"
sabota "S8 prende tambem a escrita do servidor" \
  "s/IF v_uid IS NULL THEN RETURN NEW; END IF;/NULL;/" "$SERVIDOR"
# No PG17 o OLD de um INSERT é um registro nulo, então o ramo geral já zeraria as duas colunas: o ramo do INSERT é explícito por clareza.
sabota "S9 sem o ramo proprio do INSERT (camada redundante: nada muda)" \
  "s/ELSIF TG_OP = 'INSERT' THEN/ELSIF false THEN/" ""
sabota "S10 sem SECURITY DEFINER (quem escreve nao le auth.users)" \
  "s/^ SECURITY DEFINER\$/ SECURITY INVOKER/" "${ENTRA_UPDATE/rpc_master_corrige /} cria_cancelado_forjado veto_pos_disparo_segue"
# (a RPC do master é DEFINER: lá o gatilho roda como o dono e segue lendo; o veto pós-disparo quebra antes de vetar, porque
#  este gatilho roda primeiro, pela ordem alfabética dos nomes)
sabota "S11 sem o id como reserva do e-mail" \
  "s/      v_uid::text);/      NULL);/" "sem_email_grava_o_id"

echo "── restaura a migration verdadeira e reconfere ──"
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
