#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA — painel do portal: "cancelado com PC no Omie" respeita o incidente         ║
# ║  Migration: 20261219211623_sayerlack_painel_cancelado_com_po_respeita_incidente   ║
# ║  Incidente: 11 pedidos presos na seção vermelha (18/12/2026), sem saída na tela.  ║
# ║                                                                                    ║
# ║      bash db/test-painel-cancelado-com-po-incidente.sh > /tmp/t.log 2>&1; echo $?  ║
# ║  (NÃO pipe pra tail — engole o exit≠0.)                                            ║
# ║                                                                                    ║
# ║   B  BASELINE  — corpo de PROD mostra o pedido com incidente já resolvido (o bug). ║
# ║   T  casos     — aberto fica (com id) · resolvido some · sem incidente fica ·      ║
# ║                  resolvido de OUTRO PO fica · resolvido + novo aberto fica.        ║
# ║   G  gate      — sem capacidade de compras → recusa com a marca do gate.           ║
# ║   M  migration — reaplicar é idempotente; PRE aborta corpo desconhecido.           ║
# ║   F  falsificação — remove UMA condição por vez; o caso que ela protege fica       ║
# ║                    vermelho. Com controle verde na MESMA invocação do laço.        ║
# ╚══════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5487}"
SLUG="painel-cancelado-com-po"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261219211623_sayerlack_painel_cancelado_com_po_respeita_incidente.sql"
PRED="$REPO_ROOT/db/fixtures/sayerlack-painel-portal-prod-20261219.sql"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

FALHAS=0
ok()   { echo "  ✓ $1"; }
nok()  { echo "  ✗ $1"; FALHAS=$((FALHAS + 1)); }
eq()   { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 — esperado [$3], veio [$2]"; fi; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE public.user_roles (user_id uuid PRIMARY KEY);
CREATE TABLE public.cap_compras (user_id uuid PRIMARY KEY);
CREATE FUNCTION private.cap_compras_ler(p uuid) RETURNS boolean LANGUAGE sql STABLE AS
  $$ SELECT EXISTS (SELECT 1 FROM public.cap_compras c WHERE c.user_id = p) $$;
CREATE TABLE public.acoes_execucoes (id bigint GENERATED ALWAYS AS IDENTITY, acao text, status text,
  iniciado_em timestamptz DEFAULT now(), finalizado_em timestamptz, detalhes jsonb);
CREATE TABLE public.pedido_compra_sugerido (
  id bigint PRIMARY KEY, empresa text DEFAULT 'OBEN', portal_protocolo text, status text,
  importado_portal_em timestamptz, enviado_portal_em timestamptz, portal_situacao_codigo text,
  portal_situacao_texto text, portal_situacao_em timestamptz, omie_pedido_compra_numero text,
  omie_pedido_compra_id text, portal_divergencia_aberta_id bigint, valor_total numeric, importado_portal_por text);
CREATE TABLE public.sayerlack_portal_divergencia (id bigint PRIMARY KEY, detectada_em timestamptz,
  diferencas jsonb, resolvida_em timestamptz);
CREATE TABLE public.sayerlack_varredura_falha (protocolo text, mensagem text, tentativas int,
  primeira_em timestamptz, ultima_em timestamptz, resolvido_em timestamptz);
CREATE TABLE public.sku_fornecedor_externo (id bigint, sku_omie text, empresa text, ativo boolean, fornecedor_nome text);
CREATE TABLE public.omie_products (omie_codigo_produto bigint, account text, ncm text);
CREATE TABLE public.ipi_aliquota_ncm (ncm text);
-- Forma de PROD (\d via psql-ro, 2026-12-19), sem o trigger de só-resolve (fora do escopo desta prova).
CREATE TABLE public.sayerlack_incidente_cancelado_com_po (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, pedido_id bigint NOT NULL, protocolo text NOT NULL,
  po_omie text, motivo text NOT NULL, aberto_em timestamptz NOT NULL DEFAULT now(), resolvido_em timestamptz,
  resolucao text, resolvido_por text, justificativa text);
CREATE UNIQUE INDEX sayerlack_incidente_cancelado_com_po_aberto_uq
  ON public.sayerlack_incidente_cancelado_com_po (pedido_id) WHERE resolvido_em IS NULL;

INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-00000000000a'), ('00000000-0000-0000-0000-00000000000b');
INSERT INTO public.cap_compras VALUES ('00000000-0000-0000-0000-00000000000a');

-- A: aberto · B: resolvido (mesmo PO) · C: sem incidente · D: resolvido de OUTRO PO · E: resolvido + novo aberto
-- F: resolução de episódio anterior · G: resolução de outro motivo · H: disparo_pendente aberto
INSERT INTO public.pedido_compra_sugerido (id, portal_protocolo, status, portal_situacao_codigo, portal_situacao_em,
  omie_pedido_compra_numero, omie_pedido_compra_id, valor_total) VALUES
  (1, '2100001', 'disparado', '6', now(), '1001', 'PO-A', 1500.50),
  (2, '2100002', 'disparado', '6', now(), '1002', 'PO-B', 200),
  (3, '2100003', 'disparado', '6', now(), '1003', 'PO-C', NULL),
  (4, '2100004', 'disparado', '6', now(), '1004', 'PO-D2', 300),
  (5, '2100005', 'disparado', '6', now(), '1005', 'PO-E', 400),
  (6, '2100006', 'disparado', '6', now(), '1006', 'PO-F', 500),
  (7, '2100007', 'disparado', '6', now(), '1007', 'PO-G', 600),
  (8, '2100008', 'disparado', '6', now(), '1008', 'PO-H', 700);
INSERT INTO public.sayerlack_incidente_cancelado_com_po (pedido_id, protocolo, po_omie, motivo, resolvido_em, resolucao, resolvido_por, justificativa) VALUES
  (1, '2100001', 'PO-A',  'po_no_app', NULL, NULL, NULL, NULL),
  (2, '2100002', 'PO-B',  'po_no_app', now(), 'humano', 'u', 'fornecedor reabriu o pedido'),
  (4, '2100004', 'PO-D1', 'po_no_app', now(), 'humano', 'u', 'PO antigo foi ajustado'),
  (5, '2100005', 'PO-E',  'po_no_app', now(), 'humano', 'u', 'resolvido antes da nova ocorrencia'),
  (5, '2100005', 'PO-E',  'po_no_app', NULL, NULL, NULL, NULL),
  -- F: 2º cancelamento do mesmo PO — a resolução é de um episódio ANTERIOR (antes de situacao_em)
  (6, '2100006', 'PO-F',  'po_no_app', now() - interval '2 days', 'humano', 'u', 'fornecedor reabriu da 1a vez'),
  -- G: resolução de OUTRO motivo, mesmo PO
  (7, '2100007', 'PO-G',  'po_no_espelho_apos_encerrar', now(), 'humano', 'u', 'outro motivo, mesmo PO'),
  -- H: disparo_pendente (PO nulo) ainda aberto, e o pedido já tem PO
  (8, '2100008', NULL,    'disparo_pendente', NULL, NULL, NULL, NULL);
SQL

COMO_COMPRAS="SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);"
ids()   { Pq -c "$COMO_COMPRAS" -c "SELECT string_agg(e->>'pedido_id', ',' ORDER BY (e->>'pedido_id')::int) FROM jsonb_array_elements(public.sayerlack_painel_portal()->'cancelado_com_po') e;" | tail -1; }
campo() { Pq -c "$COMO_COMPRAS" -c "SELECT COALESCE(e->>'$2', 'null') FROM jsonb_array_elements(public.sayerlack_painel_portal()->'cancelado_com_po') e WHERE e->>'pedido_id' = '$1';" | tail -1; }
total() { Pq -c "$COMO_COMPRAS" -c "SELECT public.sayerlack_painel_portal()->>'total_cancelado_com_po';" | tail -1; }
md5vivo() { Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid='public.sayerlack_painel_portal()'::regprocedure"; }

echo "B — baseline (corpo de PROD)"
P -q -f "$PRED"
eq "md5 do predecessor é o de prod" "$(md5vivo)" "722d90a453137cbbc23e676cf4c57eb5"
eq "prod mostra o B, cujo incidente já foi resolvido (o bug)" "$(ids)" "1,2,3,4,5,6,7,8"

echo "M — aplicar a migration"
P -q -f "$MIG" >/dev/null
eq "corpo vivo é o da migration" "$(md5vivo)" "06bb2680a1ae531f7c00bed97693f780"

echo "T — casos"
eq "só o B some (resolução humana po_no_app do episódio atual); A,C,D,E,F,G,H ficam" "$(ids)" "1,3,4,5,6,7,8"
eq "total acompanha a lista" "$(total)" "7"
eq "F (2º cancelamento) fica, sem botão (não há incidente aberto)" "$(campo 6 incidente_id)" "null"
eq "H disparo_pendente aberto: fica, sem botão (resolver não tiraria a linha)" "$(campo 8 incidente_id)" "null"
eq "A traz o id do incidente aberto" "$(campo 1 incidente_id)" "$(Pq -c "SELECT id FROM public.sayerlack_incidente_cancelado_com_po WHERE pedido_id=1")"
eq "E traz o id do NOVO aberto, não o resolvido" "$(campo 5 incidente_id)" "$(Pq -c "SELECT id FROM public.sayerlack_incidente_cancelado_com_po WHERE pedido_id=5 AND resolvido_em IS NULL")"
eq "C sem incidente → incidente_id null" "$(campo 3 incidente_id)" "null"
eq "A traz valor_total" "$(campo 1 valor_total)" "1500.50"
eq "C sem valor → null (ausente ≠ zero)" "$(campo 3 valor_total)" "null"

echo "G — gate"
saida="$(P -c "SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);" -c "SELECT public.sayerlack_painel_portal();" 2>&1 || true)"
case "$saida" in *"Acesso negado: requer capacidade de compras"*) ok "sem capacidade → recusa com a marca do gate";; *) nok "gate: veio [$saida]";; esac

echo "M — idempotência e PRE"
if P -q -f "$MIG" >/dev/null 2>&1; then ok "reaplicar sobre si mesma passa (PRE aceita 'este')"; else nok "reaplicar falhou"; fi
P -q -c "CREATE OR REPLACE FUNCTION public.sayerlack_painel_portal() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS \$x\$ BEGIN RETURN '{}'::jsonb; END \$x\$;"
estranho="$(md5vivo)"
saida="$(P -q -f "$MIG" 2>&1 || true)"
case "$saida" in *"PRE FALHOU"*) ok "PRE aborta corpo desconhecido";; *) nok "PRE não abortou: [$saida]";; esac
eq "e não sobrescreveu o corpo desconhecido" "$(md5vivo)" "$estranho"
P -q -f "$PRED"; P -q -f "$MIG" >/dev/null

echo "F — falsificação (uma condição por vez, controle verde na mesma invocação)"
CORPO="$RODADA/corpo-vivo.sql"
{ Pq -c "SELECT pg_get_functiondef('public.sayerlack_painel_portal()'::regprocedure)"; echo ";"; } > "$CORPO"
sabotar() {  # $1 = rótulo, $2 = trecho removido do corpo vivo
  local s="$RODADA/sab.sql"
  python3 - "$CORPO" "$s" "$2" <<'PY'
import sys
c = open(sys.argv[1]).read(); t = sys.argv[3]
assert c.count(t) == 1, "trecho de sabotagem não encontrado exatamente uma vez: " + t
open(sys.argv[2], 'w').write(c.replace(t, ''))
PY
  P -q -f "$s"
  local veio; veio="$(ids)"
  if [ "$veio" != "1,3,4,5,6,7,8" ]; then ok "$1 → vermelho (veio $veio)"; else nok "$1 → continuou verde: a condição não protege nada"; fi
  P -q -f "$CORPO"
}
eq "controle (corpo intacto)" "$(ids)" "1,3,4,5,6,7,8"
sabotar "sem o casamento de PO (resolvido de outro PO esconderia o D)" "
                                AND r.po_omie IS NOT DISTINCT FROM b.po_id
"
sabotar "sem a régua de episódio (resolução antiga esconderia o 2º cancelamento F)" "
                                AND b.situacao_em IS NOT NULL AND r.resolvido_em >= b.situacao_em"
sabotar "sem o motivo (resolução de outro motivo esconderia o G)" " AND r.motivo = 'po_no_app'"
sabotar "sem o 'há aberto' (resolvido antigo esconderia o E)" "ia.id IS NOT NULL
              OR "
sabotar "sem a condição inteira (volta o bug: B resolvido reaparece)" "
         AND (ia.id IS NOT NULL
              OR NOT EXISTS (SELECT 1 FROM public.sayerlack_incidente_cancelado_com_po r
                              WHERE r.pedido_id = b.id AND r.resolvido_em IS NOT NULL
                                AND r.resolucao = 'humano' AND r.motivo = 'po_no_app'
                                AND r.po_omie IS NOT DISTINCT FROM b.po_id
                                AND b.situacao_em IS NOT NULL AND r.resolvido_em >= b.situacao_em))"
# Botão: sem o filtro do CASE, o H (disparo_pendente) ganharia botão — o assert é sobre o campo, não a lista.
s2="$RODADA/sab-botao.sql"
python3 - "$CORPO" "$s2" <<'PY'
import sys
c = open(sys.argv[1]).read()
t = "CASE WHEN ia.motivo = 'po_no_app' AND ia.po_omie IS NOT DISTINCT FROM b.po_id THEN ia.id END"
assert c.count(t) == 1
open(sys.argv[2], 'w').write(c.replace(t, "ia.id"))
PY
P -q -f "$s2"
if [ "$(campo 8 incidente_id)" != "null" ]; then ok "sem o filtro do botão → H ganharia botão (vermelho)"; else nok "filtro do botão não protege nada"; fi
P -q -f "$CORPO"
eq "controle final (corpo restaurado)" "$(ids)" "1,3,4,5,6,7,8"

if [ "$FALHAS" -eq 0 ]; then echo "PROVA_PAINEL_CANCELADO_COM_PO_OK"; exit 0; fi
echo "PROVA FALHOU: $FALHAS"; exit 1
