#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA — incidente "cancelado no portal com PC no Omie" fecha quando o Omie prova o    ║
# ║  PC ENCERRADO (publicação de encerrados fresca + habilitada)                           ║
# ║  Migration: 20261220161500_sayerlack_incidente_fecha_por_encerrado_omie                ║
# ║  Incidente: 11 incidentes po_no_app (ids 25–35) resolvidos à mão em 2026-12-20; 3 deles║
# ║  (1332/1340/1352) com o PC encerrado no Omie desde 02/12.                              ║
# ║                                                                                        ║
# ║      bash db/test-sayerlack-incidente-fecha-por-encerrado.sh > /tmp/t.log 2>&1; echo $? ║
# ║  (NÃO pipe pra tail — engole o exit≠0.)                                                ║
# ║                                                                                        ║
# ║   B  BASELINE  — corpos de PROD: PC encerrado não fecha nada (o bug).                  ║
# ║   T  cenário   — assinatura de 14 desfechos (fecha só com prova; abertura; não reabre; ║
# ║                  painel; portas antigas intactas; fail-open).                          ║
# ║   M  migration — reaplicar é idempotente; PRE aborta corpo desconhecido.               ║
# ║   F  falsificação — remove UMA condição por vez e exige assinatura diferente, com      ║
# ║                    controle verde na MESMA invocação do laço.                          ║
# ╚══════════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5488}"
SLUG="incidente-encerrado"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"
export LC_ALL="${LC_ALL_TESTE:-C}" LANG="${LC_ALL_TESTE:-C}"
MIG="$REPO_ROOT/supabase/migrations/20261220161500_sayerlack_incidente_fecha_por_encerrado_omie.sql"
PRED="$REPO_ROOT/db/fixtures/sayerlack-incidente-encerrado-prod-20261220.sql"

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
CREATE TYPE public.empresa_reposicao AS ENUM ('OBEN', 'COLACOR', 'COLACOR_SC');
CREATE TABLE public.pedido_compra_sugerido (
  id bigint PRIMARY KEY, empresa text DEFAULT 'OBEN', portal_protocolo text, status text,
  importado_portal_em timestamptz, enviado_portal_em timestamptz, portal_situacao_codigo text,
  portal_situacao_texto text, portal_situacao_em timestamptz, omie_pedido_compra_numero text,
  omie_pedido_compra_id text, portal_divergencia_aberta_id bigint, valor_total numeric, importado_portal_por text,
  disparo_claim_em timestamptz, cancelamento_pos_disparo_por text, cancelado_por text, data_ciclo date, status_envio_portal text);
CREATE TABLE public.pedido_compra_item (pedido_id bigint, sku_codigo_omie text, qtde_final numeric);
CREATE TABLE public.sku_estoque_atual (empresa text, sku_codigo_omie text, ultima_sincronizacao timestamptz);
CREATE TABLE public.purchase_orders_tracking (empresa public.empresa_reposicao NOT NULL, omie_codigo_pedido bigint NOT NULL,
  omie_codigo_integracao text, numero_contrato_fornecedor text);
CREATE TABLE public.sayerlack_portal_divergencia (id bigint PRIMARY KEY, detectada_em timestamptz,
  diferencas jsonb, resolvida_em timestamptz);
CREATE TABLE public.sayerlack_varredura_falha (protocolo text, mensagem text, tentativas int,
  primeira_em timestamptz, ultima_em timestamptz, resolvido_em timestamptz);
CREATE TABLE public.sku_fornecedor_externo (id bigint, sku_omie text, empresa text, ativo boolean, fornecedor_nome text);
CREATE TABLE public.omie_products (omie_codigo_produto bigint, account text, ncm text);
CREATE TABLE public.ipi_aliquota_ncm (ncm text);
-- Forma de PROD (\d via psql-ro, 2026-12-20).
CREATE TABLE public.reposicao_encerrados_omie_publicacao (
  empresa public.empresa_reposicao PRIMARY KEY, seq bigint NOT NULL, coletado_em timestamptz NOT NULL,
  ids bigint[] NOT NULL, janela_de date, janela_ate date, status text NOT NULL, motivo text, tentativa_em timestamptz,
  novos integer, limpos integer, publicado_em timestamptz, habilitado boolean NOT NULL DEFAULT false,
  CHECK (status IN ('coletando', 'observado', 'publicado', 'invalidado')));
CREATE TABLE public.sayerlack_incidente_cancelado_com_po (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, pedido_id bigint NOT NULL, protocolo text NOT NULL,
  po_omie text, motivo text NOT NULL, aberto_em timestamptz NOT NULL DEFAULT now(), resolvido_em timestamptz,
  resolucao text, resolvido_por text, justificativa text,
  CONSTRAINT sayerlack_incidente_motivo_check CHECK (
    motivo IN ('po_no_app', 'disparo_pendente', 'po_no_espelho_apos_encerrar')),
  CONSTRAINT sayerlack_incidente_resolucao_check CHECK (
    (resolvido_em IS NULL AND resolucao IS NULL AND resolvido_por IS NULL)
    OR (resolvido_em IS NOT NULL AND resolucao IN ('cancelado_pos_disparo', 'humano') AND resolvido_por IS NOT NULL)));
CREATE UNIQUE INDEX sayerlack_incidente_cancelado_com_po_aberto_uq
  ON public.sayerlack_incidente_cancelado_com_po (pedido_id) WHERE resolvido_em IS NULL;
-- Só-resolve: corpo de 20261110120000 (md5 de prod e445c0a3… conferido).
CREATE FUNCTION public.sayerlack__incidente_so_resolve() RETURNS trigger LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp' AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND NULLIF(current_setting('app.sayerlack_incidente_resolver', true), '') IS NOT DISTINCT FROM OLD.id::text
     AND OLD.resolvido_em IS NULL AND NEW.resolvido_em IS NOT NULL
     AND (NEW.id, NEW.pedido_id, NEW.protocolo, NEW.po_omie, NEW.motivo, NEW.aberto_em)
         IS NOT DISTINCT FROM (OLD.id, OLD.pedido_id, OLD.protocolo, OLD.po_omie, OLD.motivo, OLD.aberto_em) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION USING ERRCODE = '42501',
    MESSAGE = '[INCIDENTE-SO-RESOLVE] incidente de cancelado com PO só se resolve pelas portas (' || TG_OP || ')';
END;
$$;
CREATE TRIGGER trg_incidente_so_resolve BEFORE UPDATE OR DELETE ON public.sayerlack_incidente_cancelado_com_po
  FOR EACH ROW EXECUTE FUNCTION public.sayerlack__incidente_so_resolve();
INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-00000000000a');
INSERT INTO public.cap_compras VALUES ('00000000-0000-0000-0000-00000000000a');
SQL

echo "B — baseline (corpos de PROD)"
P -q -f "$PRED"
P -q -c "CREATE TRIGGER trg_incidente_cancelado_com_po AFTER INSERT OR UPDATE OF portal_situacao_codigo, omie_pedido_compra_id, status
           ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION public.sayerlack__incidente_pelo_pedido();"
md5de() { Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid='$1'::regprocedure"; }
eq "painel predecessor é o de prod" "$(md5de 'public.sayerlack_painel_portal()')" "06bb2680a1ae531f7c00bed97693f780"
eq "trigger do pedido predecessor é o de prod" "$(md5de 'public.sayerlack__incidente_pelo_pedido()')" "2efdb678e86fe7860b371ff39fc7db57"

COMO_COMPRAS="SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);"
painel_ids() { Pq -c "$COMO_COMPRAS" -c "SELECT COALESCE(string_agg(e->>'pedido_id', ',' ORDER BY (e->>'pedido_id')::int), '-') FROM jsonb_array_elements(public.sayerlack_painel_portal()->'cancelado_com_po') e;" | tail -1; }
res() { Pq -c "SELECT COALESCE(string_agg(COALESCE(resolucao, 'aberto'), '+' ORDER BY id), 'nenhum') FROM public.sayerlack_incidente_cancelado_com_po WHERE pedido_id = $1"; }

# Publicação: OBEN, seq 7, PCs encerrados 101, 102, 104, 106. Parâmetros: status, habilitado, idade.
publicar() {  # $1 status, $2 habilitado, $3 idade (interval)
  P -q -c "INSERT INTO public.reposicao_encerrados_omie_publicacao (empresa, seq, coletado_em, ids, status, publicado_em, habilitado)
           VALUES ('OBEN', 7, now() - interval '$3', '{101,102,104,106,107,108,109}', '$1', now() - interval '$3', $2)
           ON CONFLICT (empresa) DO UPDATE SET status = EXCLUDED.status, habilitado = EXCLUDED.habilitado,
             publicado_em = EXCLUDED.publicado_em, coletado_em = EXCLUDED.coletado_em, seq = public.reposicao_encerrados_omie_publicacao.seq + 1;"
}

# Cenário completo; devolve a assinatura dos desfechos (uma palavra por caso).
cenario() {
  P -q -c "TRUNCATE public.sayerlack_incidente_cancelado_com_po RESTART IDENTITY; TRUNCATE public.pedido_compra_sugerido;
           TRUNCATE public.purchase_orders_tracking; TRUNCATE public.pedido_compra_item; TRUNCATE public.sku_estoque_atual; DELETE FROM public.reposicao_encerrados_omie_publicacao;"
  # espelho do Omie: o vínculo pedido↔PC (AFI-<pedido> ou protocolo nos contratos)
  P -q -c "INSERT INTO public.purchase_orders_tracking (empresa, omie_codigo_pedido, omie_codigo_integracao, numero_contrato_fornecedor) VALUES
    ('OBEN', 101, 'AFI-1', NULL), ('OBEN', 102, NULL, '2100005/2100011/2100012/2100013'), ('OBEN', 104, NULL, '2100004'),
    ('OBEN', 106, NULL, '2100006/2100008 / 2100014'), ('OBEN', 200, 'AFI-2', NULL),
    ('OBEN', 107, 'AFI-1', '2100015'), ('OBEN', 108, 'AFI-16', NULL), ('OBEN', 109, 'AFI-17', NULL);"
  # pedidos já cancelados no portal antes (situação vista há 10 min): incidentes abrem pelo trigger do pedido
  P -q -c "INSERT INTO public.pedido_compra_sugerido (id, portal_protocolo, status, portal_situacao_codigo, portal_situacao_em, omie_pedido_compra_id, data_ciclo) VALUES
    (1, '2100001', 'disparado', '6', now() - interval '10 min', '101', current_date - 30),  -- A: PC encerrado, AFI-1 → fecha
    (2, '2100002', 'disparado', '6', now() - interval '10 min', '200', current_date - 30),  -- B: PC fora do conjunto → fica
    (3, '2100003', 'disparado', '6', now() - interval '10 min', 'PO-X', current_date - 30), -- C: PO não numérico → fica, sem erro
    (4, '2100004', 'disparado', '6', now() - interval '10 min', '0104', current_date - 30), -- D: zeros à esquerda + vínculo por contrato → fecha
    (7, '2100007', 'disparado', '6', now() - interval '10 min', '101', current_date - 30),  -- G: PC encerrado de OUTRO pedido (AFI-1) → fica
    (8, '2100008', 'disparado', '6', now() - interval '10 min', '106', current_date - 3),   -- F: pedido recente (em_transito no motor) → fica
    (15, '2100015', 'disparado', '6', now() - interval '10 min', '107', current_date - 30), -- G2: AFI- de OUTRO pedido contradiz o contrato → fica
    (16, '2100016', 'disparado', '6', now() - interval '10 min', '108', current_date - 30), -- H: retrato velho do SKU, motor ainda conta → fica
    (5, '2100005', 'cancelado_humano', '6', now() - interval '10 min', '102', current_date - 30) -- (dono do E: já cancelado, o trigger não abre)
  ;"
  P -q -c "INSERT INTO public.pedido_compra_sugerido (id, portal_protocolo, status, portal_situacao_codigo, portal_situacao_em, omie_pedido_compra_id, data_ciclo, status_envio_portal)
           VALUES (17, '2100017', 'disparado', '6', now() - interval '10 min', '109', current_date - 30, 'sucesso_portal');  -- I: portal aceito sem nº Omie, motor conta → fica
           INSERT INTO public.pedido_compra_item VALUES (16, 'S1', 5), (1, 'S2', 5);
           INSERT INTO public.sku_estoque_atual VALUES ('OBEN', 'S1', now() - interval '40 days'), ('OBEN', 'S2', now() - interval '1 day');"
  # E: incidente de OUTRO motivo com PC encerrado → fica (escopo só po_no_app)
  P -q -c "INSERT INTO public.sayerlack_incidente_cancelado_com_po (pedido_id, protocolo, po_omie, motivo) VALUES (5, '2100005', '102', 'po_no_espelho_apos_encerrar');"
  local s=""
  # publicação NÃO válida: nada fecha
  # (cada estado inválido também é testado pela ABERTURA, que chama o resolvedor sem o filtro do gatilho da publicação)
  abrir() { P -q -c "INSERT INTO public.pedido_compra_sugerido (id, portal_protocolo, status, portal_situacao_codigo, portal_situacao_em, omie_pedido_compra_id, data_ciclo)
                     VALUES ($1, '$(printf '21%05d' "$1")', 'disparado', '6', now() - interval '1 min', '$2', current_date - 30);"; }
  publicar observado true '1 hour';   abrir 11 102; s="$s obs=$(res 1)/$(res 11)"
  publicar publicado false '1 hour';  abrir 12 102; s="$s deslig=$(res 1)/$(res 12)"
  publicar publicado true '27 hours'; abrir 13 102; s="$s velha=$(res 1)/$(res 13)"
  # publicação válida: fecha A e D; B, C, E, F, G ficam
  publicar publicado true '1 hour'
  s="$s A=$(res 1) B=$(res 2) C=$(res 3) D=$(res 4) E=$(res 5) F=$(res 8) G=$(res 7) G2=$(res 15) H=$(res 16) I=$(res 17)"
  s="$s trilha=$(Pq -c "SELECT (resolvido_por = 'sistema:encerrados_omie' AND justificativa LIKE 'PO 101 ENCERRADO no Omie%seq 10 (%')::text FROM public.sayerlack_incidente_cancelado_com_po WHERE pedido_id = 1")"
  # ABERTURA com o PC já encerrado (caso 1332): abre e fecha na mesma transação
  abrir 6 106; s="$s abre=$(res 6)"
  # nova leitura do portal (6→6) não reabre a ocorrência fechada pelo Omie
  P -q -c "UPDATE public.pedido_compra_sugerido SET portal_situacao_codigo = '6' WHERE id IN (1, 6);"
  s="$s reabre=$(res 1),$(res 6)"
  # 2º episódio (6 → 1 → 6, situação renovada): reabre — e, com o PC ainda encerrado, fecha de novo pela abertura
  P -q -c "UPDATE public.pedido_compra_sugerido SET portal_situacao_codigo = '1' WHERE id = 6;"
  P -q -c "UPDATE public.pedido_compra_sugerido SET portal_situacao_codigo = '6', portal_situacao_em = clock_timestamp() WHERE id = 6;"
  s="$s episodio2=$(res 6)"
  # publicação em voo (escritor do R59 segura a trava consultiva): a abertura se abstém
  P -q -c "SELECT pg_advisory_lock(hashtext('reposicao_registrar_encerrados_omie:OBEN')); SELECT pg_sleep(3);" >/dev/null &
  local trava=$!
  sleep 1; abrir 14 106; s="$s trava=$(res 14)"; wait "$trava"
  # porta antiga intacta: cancelamento pós-disparo fecha B como cancelado_pos_disparo
  P -q -c "BEGIN; SELECT set_config('app.correcao_cancelamento_pos_disparo', '2', true);
           UPDATE public.pedido_compra_sugerido SET status = 'cancelado_humano', cancelamento_pos_disparo_por = 'u' WHERE id = 2; COMMIT;" >/dev/null
  s="$s porta=$(res 2)"
  # painel: A, D, 6, 11–13 saem (resolução do Omie do episódio atual); C, F, G, 14 ficam (abertos)
  s="$s painel=$(painel_ids)"
  echo "${s# }"
}

ESPERADO_BUG="obs=aberto/aberto deslig=aberto/aberto velha=aberto/aberto A=aberto B=aberto C=aberto D=aberto E=aberto F=aberto G=aberto G2=aberto H=aberto I=aberto trilha= abre=aberto reabre=aberto,aberto episodio2=aberto trava=aberto porta=cancelado_pos_disparo painel=1,3,4,6,7,8,11,12,13,14,15,16,17"
ESPERADO="obs=aberto/aberto deslig=aberto/aberto velha=aberto/aberto A=encerrado_omie B=aberto C=aberto D=encerrado_omie E=aberto F=aberto G=aberto G2=aberto H=aberto I=aberto trilha=true abre=encerrado_omie reabre=encerrado_omie,encerrado_omie episodio2=encerrado_omie+encerrado_omie trava=aberto porta=cancelado_pos_disparo painel=3,7,8,14,15,16,17"

echo "B — o bug: com os corpos de prod, PC encerrado no Omie não fecha nada"
eq "assinatura de prod" "$(cenario)" "$ESPERADO_BUG"

echo "M — aplicar a migration"
P -q -f "$MIG" >/dev/null
MD5_PAINEL="$(md5de 'public.sayerlack_painel_portal()')"; MD5_PEDIDO="$(md5de 'public.sayerlack__incidente_pelo_pedido()')"
eq "PÓS da migration conhece o painel vivo" "$(grep -c "$MD5_PAINEL" "$MIG")" "2"
eq "PÓS da migration conhece o trigger vivo" "$(grep -c "$MD5_PEDIDO" "$MIG")" "2"

echo "T — cenário"
eq "assinatura com a migration" "$(cenario)" "$ESPERADO"

echo "T — fail-open: resolvedor quebrado não derruba a publicação nem a abertura"
P -q -c "ALTER FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint) RENAME TO resolvedor_guardado;"
P -q -c "CREATE FUNCTION public.sayerlack__resolver_incidente_por_encerrado(p bigint DEFAULT NULL) RETURNS integer LANGUAGE plpgsql AS \$x\$ BEGIN RAISE EXCEPTION 'quebrado de proposito'; END \$x\$;"
if saida="$(publicar publicado true '1 hour' 2>&1)"; then ok "publicação passa com o resolvedor quebrado"; else nok "publicação caiu: $saida"; fi
case "$saida" in *"incidentes não fechados"*"quebrado de proposito"*) ok "e avisa com WARNING marcado";; *) nok "sem WARNING: [$saida]";; esac
if saida="$(P -q -c "INSERT INTO public.pedido_compra_sugerido (id, portal_protocolo, status, portal_situacao_codigo, portal_situacao_em, omie_pedido_compra_id) VALUES (9, '2100009', 'disparado', '6', now(), '101');" 2>&1)"; then
  ok "abertura passa com o resolvedor quebrado"; else nok "abertura caiu: $saida"; fi
eq "e o incidente fica aberto (ausência de prova ≠ resolvido)" "$(res 9)" "aberto"
P -q -c "DROP FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint);
         ALTER FUNCTION public.resolvedor_guardado(bigint) RENAME TO sayerlack__resolver_incidente_por_encerrado;"

echo "M — idempotência e PRE"
if P -q -f "$MIG" >/dev/null 2>&1; then ok "reaplicar sobre si mesma passa (PRE aceita 'este')"; else nok "reaplicar falhou"; fi
eq "e o cenário segue igual" "$(cenario)" "$ESPERADO"
P -q -c "CREATE OR REPLACE FUNCTION public.sayerlack_painel_portal() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS \$x\$ BEGIN RETURN '{}'::jsonb; END \$x\$;"
estranho="$(md5de 'public.sayerlack_painel_portal()')"
saida="$(P -q -f "$MIG" 2>&1 || true)"
case "$saida" in *"PRE FALHOU: sayerlack_painel_portal"*) ok "PRE aborta painel desconhecido";; *) nok "PRE não abortou: [$saida]";; esac
eq "e não sobrescreveu o corpo desconhecido" "$(md5de 'public.sayerlack_painel_portal()')" "$estranho"
P -q -f "$PRED"; P -q -f "$MIG" >/dev/null

echo "F — falsificação (uma condição por vez, controle verde na mesma invocação)"
sabotar() {  # $1 rótulo, $2 função (regprocedure), $3 trecho, $4 substituto
  local corpo="$RODADA/corpo.sql" s="$RODADA/sab.sql"
  { Pq -c "SELECT pg_get_functiondef('$2'::regprocedure)"; echo ";"; } > "$corpo"
  python3 - "$corpo" "$s" "$3" "$4" <<'PY'
import sys
c = open(sys.argv[1]).read(); t = sys.argv[3]
assert c.count(t) == 1, "trecho de sabotagem não encontrado exatamente uma vez: " + t
open(sys.argv[2], 'w').write(c.replace(t, sys.argv[4]))
PY
  P -q -f "$s"
  local veio; veio="$(cenario)"
  if [ "$veio" != "$ESPERADO" ]; then ok "$1 → vermelho"; else nok "$1 → continuou verde: a condição não protege nada"; fi
  P -q -f "$corpo"
}
R='public.sayerlack__resolver_incidente_por_encerrado(bigint)'
eq "controle (corpos intactos)" "$(cenario)" "$ESPERADO"
sabotar "sem status='publicado' (observado fecharia)" "$R" "AND p.status = 'publicado' " ""
sabotar "sem habilitado (publicação desligada fecharia)" "$R" "AND p.habilitado IS TRUE" ""
sabotar "sem frescor (publicação de 27 h fecharia)" "$R" "AND p.publicado_em >= now() - interval '26 hours'" ""
sabotar "sem o motivo (po_no_espelho fecharia)" "$R" "AND i.motivo = 'po_no_app'" ""
sabotar "sem o casamento do PO (fecharia PC fora do conjunto)" "$R" "(CASE WHEN i.po_omie ~ '^[0-9]{1,18}$' THEN i.po_omie::bigint END) = ANY (v_pub.ids)" "true"
sabotar "sem a régua de não-reabrir (6→6 recriaria o incidente)" 'public.sayerlack__incidente_pelo_pedido()' \
  " OR (r.resolucao = 'encerrado_omie' AND r.resolvido_em >= NEW.portal_situacao_em)" ""
sabotar "não-reabrir permanente (2º episódio ficaria sem incidente)" 'public.sayerlack__incidente_pelo_pedido()' \
  " AND r.resolvido_em >= NEW.portal_situacao_em)" ")"
sabotar "sem o vínculo pedido↔PC (PC de outro pedido fecharia o G)" "$R" \
  "(btrim(COALESCE(t.omie_codigo_integracao, '')) = 'AFI-' || i.pedido_id" "(true"
sabotar "sem o piso de 10 dias (pedido recente F fecharia)" "$R" \
  "AND p.data_ciclo < (now() AT TIME ZONE 'America/Sao_Paulo')::date - 10" ""
sabotar "sem o ramo do retrato velho (H fecharia)" "$R" \
  "AND p.data_ciclo >= LEAST(" "AND false AND p.data_ciclo >= LEAST("
sabotar "sem o ramo portal-aceito-sem-nº (I fecharia)" "$R" \
  "AND (p.status_envio_portal IN ('sucesso_portal', 'enviado_portal') AND p.omie_pedido_compra_numero IS NULL) IS NOT TRUE" ""
sabotar "contrato vale mesmo com AFI- de outro pedido (G2 fecharia)" "$R" \
  "(btrim(COALESCE(t.omie_codigo_integracao, '')) NOT LIKE 'AFI-%'" "(true"
sabotar "sem a trava consultiva (fecharia com publicação em voo)" "$R" \
  "IF NOT pg_try_advisory_xact_lock_shared(hashtext('reposicao_registrar_encerrados_omie:OBEN')) THEN" "IF false THEN"
sabotar "painel sem encerrado_omie (linha resolvida pelo Omie voltaria)" 'public.sayerlack_painel_portal()' \
  "AND r.resolucao IN ('humano', 'encerrado_omie')" "AND r.resolucao = 'humano'"
sabotar "sem o gatilho de abertura (caso 1332 ficaria aberto)" 'public.sayerlack__incidente_fecha_na_abertura()' \
  "PERFORM public.sayerlack__resolver_incidente_por_encerrado(NEW.id);" "NULL;"
sabotar "sem o gatilho da publicação (A ficaria aberto)" 'public.sayerlack__incidente_fecha_pela_publicacao()' \
  "PERFORM public.sayerlack__resolver_incidente_por_encerrado(NULL);" "NULL;"
eq "controle final (corpos restaurados)" "$(cenario)" "$ESPERADO"

if [ "$FALHAS" -eq 0 ]; then echo "PROVA_INCIDENTE_FECHA_POR_ENCERRADO_OK"; exit 0; fi
echo "PROVA FALHOU: $FALHAS"; exit 1
