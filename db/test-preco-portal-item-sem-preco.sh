#!/usr/bin/env bash
# Prova PG17 — preço do portal para item sem preço (migrations 20261226233000, 20261227220000 e 20261227233000).
#
# Rodar:  bash db/test-preco-portal-item-sem-preco.sh > log 2>&1; echo "exit=$?"   (NÃO pipe pra tail — engole o exit)
#         LOCALE_TESTE=pt_BR.UTF-8 bash db/test-preco-portal-item-sem-preco.sh      (o 2º idioma — money-path.md)
#         bash db/test-preco-portal-item-sem-preco.sh --falsificar                  (controle verde + 1 camada por vez)
#
# Aplica a MIGRATION REAL (2x: idempotência) sobre tabelas com as colunas que ela usa. O pedido nasce pela MESMA forma do
# motor (WITH cabecalho AS (INSERT … RETURNING) INSERT INTO item), que é o que o gatilho precisa enxergar.
# Todos os valores aqui são inventados.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261226233000_preco_portal_item_sem_preco.sql"
MIG_ESPERA="$REPO_ROOT/supabase/migrations/20261227220000_preco_portal_espera_falha_do_portal.sql"
MIG_SITUACAO="$REPO_ROOT/supabase/migrations/20261227233000_preco_portal_situacao_e_condicao.sql"

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<assert que TEM de acusá-la>; `POST!<marca>` = a postcondição da migration aborta.
  SABOTAGENS="sobrescreve:A_DIGITADO sem_ipi:A_IPI sem_fator:A_FATOR sem_unidade:A_UNIDADE com_grupo:A_GRUPO
    sem_condicao:A_SEM_CONDICAO sem_prazo:A_VELHO outro_codigo:A_OUTRO_CODIGO aceita_derivado:A_DERIVADO
    aprovado:A_APROVADO outro_fornecedor:A_ALVO ambiguo:A_AMBIGUO sem_total:A_TOTAL sem_motivo:A_MOTIVO
    insiste:A_ESPERA sem_gatilho:POST!gatilho_ausente gatilho_derruba:A_NAO_DERRUBA cron_sem_chave:A_CRON_DESLIGADO
    cron_sem_alvo:A_CRON_SEM_ALVO cond_mudou:A_COND_MUDOU ordem:A_ORDEM so_do_pedido:A_SO_DO_PEDIDO rascunho:A_RASCUNHO
    promo_flat:A_PROMO_FLAT promo_fb:A_PROMO_FB captura_ignora_envio:A_ENVIO_BARRA captura_dupla:A_UMA_LEITURA
    envio_ignora_leitura:A_ENVIO_ESPERA trava_envio:A_TRAVA_ENVIO trava_captura:A_TRAVA_CAPTURA status_motor:A_FORA_DO_MOTOR
    portal_gasta:A_PORTAL_CAIU sem_np:A_PORTAL_NAO_PROCESSADO portal_sem_pausa:A_PORTAL_PAUSA esquece_item:A_PORTAL_NAO_APAGA
    toda_falha:A_FALHA_DO_ITEM toda_situacao:A_RECUSA
    leitura_velha_conta:A_CONDICAO_NAO_GASTA pausa_so_do_item:A_PAUSA_GERAL pausa_eterna:A_PAUSA_LIBERA pausa_no_botao:A_PAUSA_BOTAO pausa_so_sem_preco:A_PAUSA_MENSAL
    leitura_nao_aposenta:A_APOSENTA sem_gatilho_leitura:POST!gatilho_da_leitura_ausente
    edge_antiga_captura:A_SEM_SITUACAO_CAPTURA edge_antiga_envio:A_SEM_SITUACAO_ENVIO
    incerta_solta_captura:A_INCERTA_CAPTURA incerta_solta_envio:A_INCERTA_ENVIO mesmo_instante:A_COND_EMPATE
    aposenta_digitado:A_APOSENTA_DIGITADO aposenta_aprovado:A_APOSENTA_APROVADO aposenta_sem_total:A_APOSENTA_TOTAL
    aposenta_mesma:A_APOSENTA_MESMA acl_aposenta:POST!executavel_por_usuario acl:POST!executavel_por_usuario"
  LOGDIR="$(mktemp -d "${TMPDIR:-/tmp}/falsifica-preco-portal.XXXXXX")"
  echo "== CONTROLE =="
  if ! SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1 || ! grep -q "^FIM-OK preco-portal" "$LOGDIR/controle.log"; then
    echo "controle VERMELHO: falsificacao abortada (log: $LOGDIR/controle.log)"; tail -15 "$LOGDIR/controle.log"; exit 1
  fi
  echo "controle verde"
  falhas=0; n_sab=0
  for par in $SABOTAGENS; do
    s="${par%%:*}"; a="${par#*:}"; n_sab=$((n_sab+1))
    if SABOTAGEM="$s" bash "$0" > "$LOGDIR/$s.log" 2>&1; then
      echo "FALHA $s: suite ficou VERDE"; falhas=$((falhas+1)); continue
    fi
    if ! grep -q "SABOTAGEM ATIVA: $s" "$LOGDIR/$s.log"; then
      echo "FALHA $s: sabotagem NAO aplicou"; falhas=$((falhas+1)); continue
    fi
    case "$a" in
      *!*) marca="${a#*!}"; marca="${marca//_/ }" ;;
      *)   marca="FAIL $a " ;;
    esac
    if grep -qF -- "$marca" "$LOGDIR/$s.log"; then
      echo "OK $s: vermelha em [$marca]"
    else
      echo "FALHA $s: vermelha, mas NAO no assert esperado [$marca] (log: $LOGDIR/$s.log)"; falhas=$((falhas+1))
    fi
  done
  echo "SABOTAGENS: $((n_sab - falhas)) vermelhas / $falhas falhas"   # recibo exigido por db/roda-nucleo-ci.sh
  [ "$falhas" -eq 0 ] && exit 0 || exit 1
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d "/tmp/pgtest-preco-portal.XXXXXX")"
DATA="$RODADA/data"
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC2329  # invocada via trap
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -A trust -E UTF8 >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-c listen_addresses='' -k $RODADA -c fsync=off -c timezone=UTC" -w -t 120 -l "$RODADA/pg.log" start >/dev/null
P() { "$PGBIN/psql" -X -h "$RODADA" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }

# ── Sabotagem: uma camada por vez, na CÓPIA da migration ──
cat "$MIG" "$MIG_ESPERA" "$MIG_SITUACAO" > "$RODADA/mig.sql"
sab() { # <de> <para>
  DE="$1" PARA="$2" python3 - "$RODADA/mig.sql" <<'PY'
import os, sys
p = sys.argv[1]; s = open(p, encoding='utf-8').read(); de = os.environ['DE']
if s.count(de) < 1: sys.exit('sabotagem sem alvo: ' + de)
open(p, 'w', encoding='utf-8').write(s.replace(de, os.environ['PARA']))
PY
}
case "${SABOTAGEM:-}" in
  "") ;;
  sobrescreve)      sab "i.preco_unitario IS NULL" "true" ;;
  sem_ipi)          sab " * (1 + t.aliquota_pct / 100)" "" ;;
  sem_fator)        sab "c.preco * t.fator" "c.preco" ;;
  sem_unidade)      sab "AND d.fator = 1" "AND false" ;;
  com_grupo)        sab "WHEN g.em_grupo THEN" "WHEN false THEN" ;;
  sem_condicao)     sab "AND btrim(COALESCE(c.condicao_portal, '')) <> ''" "" ;;
  sem_prazo)        sab "c.capturado_em >= now() - interval '7 days' AND " "" ;;
  outro_codigo)     sab " AND c.sku_portal = p_sku_portal" "" ;;
  aceita_derivado)  sab "c.fonte = 'portal_capturado_ok'" "true" ;;
  aprovado)         sab "AND p.status IN ('pendente_aprovacao', 'bloqueado_guardrail')" "" ;;
  outro_fornecedor) sab "x.fornecedor_nome = p.fornecedor_nome AND " "" ;;
  ambiguo)          sab "WHEN d.n > 1 THEN" "WHEN false THEN" ;;
  sem_total)        sab "COALESCE(p.valor_total, 0) + s.valor" "p.valor_total" ;;
  sem_motivo)       sab "SET preco_portal_motivo = m.motivo" "SET preco_portal_motivo = NULL" ;;
  insiste)          sab "NOT p_automatico OR " "true OR " ;;
  sem_gatilho)      sab "CREATE TRIGGER trg_item_novo_preco_portal" "CREATE TRIGGER trg_outro_nome" ;;
  gatilho_derruba)  sab "EXCEPTION WHEN OTHERS THEN" "EXCEPTION WHEN division_by_zero THEN" ;;
  cron_sem_chave)   sab "lower(btrim(value)) = 'true'" "true" ;;
  cron_sem_alvo)    sab "AND EXISTS (SELECT 1 FROM public.reposicao_sem_preco_portal_skus(true))" "" ;;
  cond_mudou)       sab "d.condicao_portal <> c.condicao_portal" "false" ;;
  ordem)            sab "ORDER BY u.em NULLS FIRST, t.sku_portal" "ORDER BY u.em DESC NULLS LAST, t.sku_portal" ;;
  so_do_pedido)     sab "reposicao_sem_preco_portal_alvo(p_pedido_ids) t
    LEFT JOIN LATERAL (
      SELECT max" "reposicao_sem_preco_portal_alvo(NULL) t
    LEFT JOIN LATERAL (
      SELECT max" ;;
  rascunho)         sab "%RASCUNHO_SUJO_HUMANO%" "%NUNCA%" ;;
  promo_flat)       sab "-- idempotência
      AND pci.preco_portal_captura_id IS NULL AND pci.preco_portal_motivo IS NULL" "-- idempotência" ;;
  promo_fb)         sab "AND pci.modo_promocao IS NULL
      AND pci.preco_portal_captura_id IS NULL AND pci.preco_portal_motivo IS NULL" "AND pci.modo_promocao IS NULL" ;;
  captura_ignora_envio) sab "WHERE status_envio_portal = 'enviando_portal') THEN" "WHERE false) THEN" ;;
  captura_dupla)    sab "(status = 'running' AND iniciado_em > now() - interval '20 minutes')" "(false)" ;;
  envio_ignora_leitura) sab "interval '8 minutes'" "interval '0 minutes'" ;;
  trava_envio)      sab "BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('sayerlack:rascunho_portal'));
  IF EXISTS (SELECT 1 FROM public.sku_preco_captura_run" "BEGIN
  IF EXISTS (SELECT 1 FROM public.sku_preco_captura_run" ;;
  trava_captura)    sab "BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('sayerlack:rascunho_portal'));
  IF EXISTS (SELECT 1 FROM public.pedido_compra_sugerido" "BEGIN
  IF EXISTS (SELECT 1 FROM public.pedido_compra_sugerido" ;;
  status_motor)     sab "c.status = 'item_avulso'" "c.status = 'ok'" ;;
  portal_gasta)     sab "FILTER (WHERE NOT (" "FILTER (WHERE true OR NOT (" ;;
  sem_np)           sab " OR COALESCE(r.detalhe, '') LIKE 'não processado%'" "" ;;
  portal_sem_pausa) sab "now() - interval '90 minutes'" "now() - 0 * interval '90 minutes'" ;;
  esquece_item)     sab "u.em_item <= now() - interval '20 hours'" "true OR u.em_item <= now() - interval '20 hours'" ;;
  toda_falha)       sab "AND (COALESCE(r.detalhe, '') LIKE 'sem retorno do browser%' OR COALESCE(r.detalhe, '') LIKE 'não processado%')" "" ;;
  toda_situacao)    sab "c.situacao = 'queda_limpa'" "true" ;;
  leitura_velha_conta) sab "d.capturado_em > r.criado_em AND" "false AND" ;;
  pausa_so_do_item) sab "r.situacao = 'recusa' AND" "false AND" ;;
  pausa_eterna)     sab "b.iniciado_em > r.iniciado_em AND" "false AND" ;;
  pausa_no_botao)   sab "IF p_disparo <> 'manual'" "IF true" ;;
  pausa_so_sem_preco) sab "IF p_disparo <> 'manual'" "IF p_disparo = 'cron' AND p_modo = 'sem_preco'" ;;
  leitura_nao_aposenta) sab "  PERFORM public.reposicao_aposentar_preco_portal();
  RETURN NULL;" "  RETURN NULL;" ;;
  sem_gatilho_leitura) sab "CREATE TRIGGER trg_leitura_aposenta_preco_portal AFTER INSERT ON public.sku_preco_fornecedor_capturado
  FOR EACH STATEMENT EXECUTE FUNCTION public.reposicao__leitura_aposenta_preco_portal();" "" ;;
  edge_antiga_captura) sab "OR ((situacao = 'incerta' OR (situacao IS NULL AND status = 'falha')) AND" "OR (situacao = 'incerta' AND" ;;
  edge_antiga_envio) sab "OR situacao = 'incerta' OR (situacao IS NULL AND status = 'falha'))" "OR situacao = 'incerta')" ;;
  incerta_solta_captura) sab "(situacao = 'incerta' OR (situacao IS NULL AND status = 'falha')) AND iniciado_em" "(situacao IS NULL AND status = 'falha') AND iniciado_em" ;;
  incerta_solta_envio) sab "(status = 'running' OR situacao = 'incerta' OR" "(status = 'running' OR" ;;
  mesmo_instante)   sab "d.capturado_em >= c.capturado_em" "d.capturado_em > c.capturado_em" ;;
  aposenta_digitado) sab "AND i.preco_unitario = i.preco_portal_unitario " "" ;;
  aposenta_aprovado) sab "WHERE p.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
       AND (p_pedido IS NULL OR p.id = p_pedido)
       AND EXISTS" "WHERE EXISTS" ;;
  aposenta_sem_total) sab "COALESCE(p.valor_total, 0) - s.valor" "p.valor_total" ;;
  aposenta_mesma)   sab "AND d.condicao_portal <> i.preco_portal_condicao" "" ;;
  acl_aposenta)     sab "REVOKE ALL ON FUNCTION public.reposicao_aposentar_preco_portal(bigint) FROM PUBLIC, anon, authenticated;" "" ;;
  acl)              sab "REVOKE ALL ON FUNCTION public.reposicao_aplicar_preco_portal(bigint[]) FROM PUBLIC, anon, authenticated;" "" ;;
  *) echo "sabotagem desconhecida: $SABOTAGEM"; exit 2 ;;
esac
[ -z "${SABOTAGEM:-}" ] || echo "SABOTAGEM ATIVA: $SABOTAGEM"

P <<'SQL'
CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
CREATE SCHEMA cron; CREATE SCHEMA net; CREATE SCHEMA vault;
CREATE TABLE cron.job (jobid serial, jobname text UNIQUE, schedule text, command text, active boolean DEFAULT true);
CREATE FUNCTION cron.schedule(n text, s text, c text) RETURNS bigint LANGUAGE sql AS
  $$ INSERT INTO cron.job(jobname, schedule, command) VALUES (n, s, c)
     ON CONFLICT (jobname) DO UPDATE SET schedule = excluded.schedule, command = excluded.command RETURNING jobid::bigint $$;
CREATE TABLE net.chamadas (body jsonb, timeout_ms int);
CREATE FUNCTION net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds int) RETURNS bigint LANGUAGE sql AS
  $$ INSERT INTO net.chamadas VALUES (body, timeout_milliseconds) RETURNING 1::bigint $$;
CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);

CREATE TABLE public.company_config (id uuid DEFAULT gen_random_uuid(), key text NOT NULL UNIQUE, value text NOT NULL);
CREATE TABLE public.pedido_compra_sugerido (id bigserial PRIMARY KEY, empresa text, fornecedor_nome text, grupo_codigo text,
  data_ciclo date DEFAULT current_date, status text, valor_total numeric NOT NULL DEFAULT 0, num_skus int, atualizado_em timestamptz DEFAULT now(),
  status_envio_portal text, tipo_ciclo text DEFAULT 'normal', pedido_anterior_valor numeric, delta_vs_anterior_perc numeric, mensagem_bloqueio text);
CREATE TABLE public.v_promocao_avaliacao_hoje (item_id bigint, campanha_id bigint, modo_aplicacao text, empresa text, fornecedor_nome text,
  sku_codigo_omie bigint, desconto_perc numeric, qtde_com_desconto numeric, qtde_base numeric);
CREATE TABLE public.promocao_campanha (id bigint, data_inicio date, data_fim date);
CREATE TABLE public.fornecedor_habilitado_reposicao (empresa text, fornecedor_nome text, delta_max_perc numeric);
CREATE TABLE public.pedido_compra_item (id bigserial PRIMARY KEY, pedido_id bigint REFERENCES public.pedido_compra_sugerido ON DELETE CASCADE,
  sku_codigo_omie text, qtde_sugerida numeric, qtde_final numeric, preco_unitario numeric, valor_linha numeric,
  preco_sem_desconto numeric, modo_promocao text, promocao_item_id bigint, desconto_perc_aplicado numeric, economia_estimada_valor numeric,
  qtde_sem_promocao numeric, ajustado_humano boolean);
CREATE TABLE public.sku_fornecedor_externo (id bigserial, empresa text, fornecedor_nome text, sku_omie text, sku_portal text,
  unidade_portal text, fator_conversao numeric, ativo boolean DEFAULT true);
CREATE TABLE public.omie_products (omie_codigo_produto bigint, account text, unidade text, ncm text);
CREATE TABLE public.ipi_aliquota_ncm (ncm text PRIMARY KEY, aliquota_pct numeric);
CREATE TABLE public.sku_embalagem_equivalencia (empresa text, sku_codigo_omie text, ativo boolean);
CREATE TABLE public.sku_preco_captura_run (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), empresa text, modo text, disparo text,
  status text DEFAULT 'running', iniciado_em timestamptz DEFAULT now(), total_alvo int, criado_por text, erro text, linhas_finais_portal int,
  CONSTRAINT sku_preco_captura_run_modo_check CHECK (modo = ANY (ARRAY['spike','full'])));
CREATE TABLE public.sku_preco_captura_run_item (id bigserial PRIMARY KEY, run_id uuid, empresa text, sku_codigo_omie text, sku_portal text,
  resultado text, detalhe text, criado_em timestamptz DEFAULT now());
CREATE TABLE public.sku_preco_fornecedor_capturado (id bigserial PRIMARY KEY, empresa text, sku_codigo_omie text, preco numeric,
  moeda text DEFAULT 'BRL', preco_tipo text DEFAULT 'liquido', capturado_em timestamptz DEFAULT now(), fonte text, status text DEFAULT 'item_avulso',
  CONSTRAINT sku_preco_fornecedor_capturado_status_check CHECK (status IN ('ok','stale','falhou')) NOT VALID);
CREATE FUNCTION public.reposicao_pedido_e_portal(p_empresa text, p_fornecedor_nome text) RETURNS boolean LANGUAGE sql IMMUTABLE AS
  $$ SELECT p_empresa = 'OBEN' AND p_fornecedor_nome ILIKE '%SAYERLACK%' $$;

INSERT INTO public.ipi_aliquota_ncm VALUES ('11111111', 0), ('22222222', 10);
-- 1 comum · 2 com IPI · 3 litro/balde fator 0,2 · 4 litro com fator 1 · 5 grupo · 6 condição ausente · 7 leitura velha
-- 8 código trocado · 9 leitura derivada · 10 ambíguo · 11 NCM sem alíquota · 12 sem código · 13 não encontrado · 14 já tem preço
INSERT INTO public.omie_products SELECT g, 'oben', CASE WHEN g IN (3,4) THEN 'L' ELSE 'UN' END,
  CASE g WHEN 2 THEN '2222.22.22' WHEN 11 THEN '9999.99.99' ELSE '1111.11.11' END FROM generate_series(1,14) g;
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, fator_conversao)
  SELECT 'OBEN', 'FORN SAYERLACK', g::text, 'P.'||g, CASE WHEN g = 3 THEN 0.2 ELSE 1 END FROM generate_series(1,14) g WHERE g <> 12;
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, fator_conversao) VALUES
  ('OBEN', 'FORN SAYERLACK', '10', 'P.10B', 1), ('OBEN', 'OUTRO', '1', 'X.1', 1);
INSERT INTO public.sku_embalagem_equivalencia VALUES ('oben', '5', true), ('oben', '1', false);
SQL

echo "== aplica a migration 2x =="
P -f "$RODADA/mig.sql" >/dev/null
P -f "$RODADA/mig.sql" >/dev/null

PASS=0; FALHAS=0
eq() { # <nome> <esperado> <obtido>
  if [ "$2" = "$3" ]; then echo "  OK $1"; PASS=$((PASS + 1)); else echo "  FAIL $1 esperado=[$2] obtido=[$3]"; FALHAS=$((FALHAS + 1)); fi
}
preco() { P -c "SELECT COALESCE(trim_scale(i.preco_unitario)::text,'NULL') FROM pedido_compra_item i WHERE sku_codigo_omie='$1' AND pedido_id=$2"; }
motivo() { P -c "SELECT COALESCE(preco_portal_motivo,'NULL') FROM pedido_compra_item WHERE sku_codigo_omie='$1' AND pedido_id=$2"; }

# O mesmo formato do INSERT do motor. 14 já nasce com preço.
GERA="WITH c AS (INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, status, valor_total, num_skus)
        VALUES ('OBEN','FORN SAYERLACK','pendente_aprovacao', 50, 14) RETURNING id)
      INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
      SELECT c.id, g::text, 9, 2, CASE WHEN g = 14 THEN 25 END, CASE WHEN g = 14 THEN 50 END FROM c, generate_series(1,14) g
      RETURNING pedido_id"

echo "== 1. pedido nasce sem preço e diz por quê =="
P1="$(P -c "$GERA" | head -1)"
eq A_NASCE NULL "$(preco 1 "$P1")"
eq A_MOTIVO "aguardando a busca no portal" "$(motivo 1 "$P1")"
eq A_UNIDADE "falta o fator de conversão: o Omie conta em L e o portal em embalagem" "$(motivo 4 "$P1")"
eq A_AMBIGUO "há mais de um código do portal ativo para este item" "$(motivo 10 "$P1")"
eq A_NCM "falta a alíquota de IPI do NCM 99999999" "$(motivo 11 "$P1")"
eq A_SEM_CODIGO "falta o código do portal deste item" "$(motivo 12 "$P1")"
eq A_MOTIVO_COM_PRECO NULL "$(motivo 14 "$P1")"

echo "== 2. o que a edge busca =="
eq A_ALVO "1,2,3,6,7,8,9,13" "$(P -c "SELECT string_agg(sku_codigo_omie, ',' ORDER BY sku_codigo_omie::int) FROM reposicao_sem_preco_portal_skus(true)")"
P -c "INSERT INTO sku_preco_captura_run_item (empresa, sku_codigo_omie, sku_portal, resultado) VALUES ('oben','13','P.13','nao_encontrado')"
eq A_ESPERA 0 "$(P -c "SELECT count(*) FROM reposicao_sem_preco_portal_skus(true) WHERE sku_codigo_omie='13'")"
eq A_MANUAL_INSISTE 1 "$(P -c "SELECT count(*) FROM reposicao_sem_preco_portal_skus(false) WHERE sku_codigo_omie='13'")"

# Queda do portal × falha do item. Cada caso numa transação desfeita: as sementes não vazam para os asserts seguintes.
R=00000000-0000-0000-0000-0000000000aa
espera() { # <situação da rodada|NULL> <resultado> <detalhe|NULL> <minutos atrás> [SQL antes] → o automático tentaria o item 2?
  P -c "BEGIN" -c "INSERT INTO sku_preco_captura_run (id, empresa, modo, disparo, status, situacao) VALUES ('$R','oben','sem_preco','cron','falha',$1)" \
    -c "${5:-SELECT 1 WHERE false}" \
    -c "INSERT INTO sku_preco_captura_run_item (run_id, empresa, sku_codigo_omie, sku_portal, resultado, detalhe, criado_em, condicao_portal) VALUES ('$R','oben','2','P.2','$2',$3, now() - interval '$4 minutes','COND A')" \
    -c "SELECT count(*) FROM reposicao_sem_preco_portal_skus(true) WHERE sku_codigo_omie='2'" -c "ROLLBACK"
}
CAIU="'queda_limpa'"
NP="'não processado (tempo esgotado no browser)'"
eq A_PORTAL_CAIU 1 "$(espera "$CAIU" falha "'sem retorno do browser (x)'" 100)"
eq A_PORTAL_NAO_PROCESSADO 1 "$(espera "$CAIU" falha "$NP" 100)"
eq A_PORTAL_PAUSA 0 "$(espera "$CAIU" falha "$NP" 60)"
eq A_PORTAL_NAO_APAGA 0 "$(espera "$CAIU" falha "$NP" 100 "INSERT INTO sku_preco_captura_run_item (empresa, sku_codigo_omie, sku_portal, resultado, criado_em) VALUES ('oben','2','P.2','nao_encontrado', now() - interval '5 hours')")"
eq A_FALHA_DO_ITEM 0 "$(espera "$CAIU" falha "'células de preço ilegíveis'" 100)"
eq A_FALHA_SEM_DETALHE 0 "$(espera "$CAIU" falha NULL 100)"
eq A_RECUSA 0 "$(espera "'recusa'" falha "$NP" 100)"
eq A_INCERTA_ITEM 0 "$(espera "'incerta'" falha "$NP" 100)"
eq A_EDGE_ANTIGA 0 "$(espera NULL falha "$NP" 100)"
eq A_PORTAL_VENCE_20H 1 "$(espera "'recusa'" falha "$NP" 1201)"
OUTRA="INSERT INTO sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal, capturado_em) VALUES ('oben','99','P.99', 5,'portal_capturado_ok','COND"
eq A_CONDICAO_NAO_GASTA 1 "$(espera NULL ok NULL 100 "$OUTRA NOVA', now())")"
eq A_CONDICAO_IGUAL_GASTA 0 "$(espera NULL ok NULL 100 "$OUTRA A', now())")"

echo "== 2b. recusa pausa a conta; transporte incerto segura o portal =="
reserva() { # <situação ou NULL> <minutos atrás> <disparo> [SQL depois] [modo] → motivo, ou 'reservou'
  P -c "BEGIN" -c "INSERT INTO sku_preco_captura_run (empresa, modo, disparo, status, situacao, iniciado_em) VALUES ('oben','sem_preco','cron','falha',NULLIF('$1','NULL'), now() - interval '$2 minutes')" \
    -c "${4:-SELECT 1 WHERE false}" \
    -c "SELECT COALESCE(x->>'motivo','reservou') FROM reposicao_captura_portal_reservar('${5:-sem_preco}','$3',1,'t') x" -c "ROLLBACK"
}
BOA="INSERT INTO sku_preco_captura_run (empresa, modo, disparo, status, situacao, iniciado_em) VALUES ('oben','sem_preco','manual'"
eq A_PAUSA_GERAL pausa_apos_recusa "$(reserva recusa 60 cron)"
eq A_PAUSA_BOTAO reservou "$(reserva recusa 60 manual)"
eq A_PAUSA_MENSAL pausa_apos_recusa "$(reserva recusa 60 cron "" full)"
eq A_PAUSA_REAJUSTE pausa_apos_recusa "$(reserva recusa 60 reajuste "" full)"
eq A_SEM_SITUACAO_CAPTURA run_ativo "$(reserva NULL 6 manual)"
eq A_SEM_SITUACAO_SOLTA reservou "$(reserva NULL 9 manual)"
eq A_PAUSA_VENCE reservou "$(reserva recusa 1201 cron)"
eq A_PAUSA_LIBERA reservou "$(reserva recusa 60 cron "$BOA,'parcial',NULL, now() - interval '30 minutes')")"
eq A_PAUSA_NAO_LIBERA_SUJA pausa_apos_recusa "$(reserva recusa 60 cron "$BOA,'parcial','recusa', now() - interval '30 minutes')")"
eq A_PAUSA_NAO_LIBERA_ANTES pausa_apos_recusa "$(reserva recusa 60 cron "$BOA,'ok',NULL, now() - interval '90 minutes')")"
eq A_QUEDA_NAO_PAUSA reservou "$(reserva queda_limpa 60 cron)"
eq A_INCERTA_CAPTURA run_ativo "$(reserva incerta 6 manual)"
eq A_INCERTA_SOLTA reservou "$(reserva incerta 9 manual)"
envio() { # <situação ou NULL> <minutos atrás> → o envio reservou o portal?
  P -c "BEGIN" -c "INSERT INTO sku_preco_captura_run (empresa, modo, disparo, status, situacao, iniciado_em) VALUES ('oben','sem_preco','cron','falha',NULLIF('$1','NULL'), now() - interval '$2 minutes')" \
    -c "WITH u AS (UPDATE pedido_compra_sugerido SET status_envio_portal='enviando_portal' WHERE id=$P1 RETURNING 1) SELECT count(*) FROM u" -c "ROLLBACK"
}
eq A_INCERTA_ENVIO 0 "$(envio incerta 6)"
eq A_SEM_SITUACAO_ENVIO 0 "$(envio NULL 6)"
eq A_INCERTA_ENVIO_SOLTA 1 "$(envio incerta 9)"
eq A_RECUSA_NAO_PRENDE_ENVIO 1 "$(envio recusa 1)"

echo "== 2c. condição mudou: o preço sai do pedido pendente =="
# Item 1 com 10 × 2 = 20 lido na COND A; o item 14 tem preço de sempre.
aposenta() { # a leitura nova, gravada, tira o preço sozinha (gatilho)
  # <SQL extra> <SELECT final>
  P -c "BEGIN" -c "UPDATE pedido_compra_item SET preco_unitario=10, valor_linha=20, preco_portal_captura_id=1, preco_portal_unitario=10, preco_portal_lido_em=now() - interval '1 day', preco_portal_condicao='COND A', preco_portal_motivo=NULL WHERE pedido_id=$P1 AND sku_codigo_omie='1'" \
    -c "UPDATE pedido_compra_sugerido SET valor_total=70 WHERE id=$P1" -c "$1" \
    -c "$2" -c "ROLLBACK"
}
PRECO1="SELECT COALESCE(trim_scale(preco_unitario)::text,'NULL') FROM pedido_compra_item WHERE pedido_id=$P1 AND sku_codigo_omie='1'"
eq A_APOSENTA NULL "$(aposenta "$OUTRA NOVA', now())" "$PRECO1")"
eq A_APOSENTA_TOTAL 50 "$(aposenta "$OUTRA NOVA', now())" "SELECT trim_scale(valor_total) FROM pedido_compra_sugerido WHERE id=$P1")"
eq A_APOSENTA_MOTIVO 1 "$(aposenta "$OUTRA NOVA', now())" "SELECT count(*) FROM pedido_compra_item WHERE pedido_id=$P1 AND preco_portal_motivo LIKE 'a condi% mudou%'")"
eq A_APOSENTA_MESMA 10 "$(aposenta "$OUTRA A', now())" "$PRECO1")"
eq A_APOSENTA_ANTERIOR 10 "$(aposenta "$OUTRA NOVA', now() - interval '2 days')" "$PRECO1")"
eq A_APOSENTA_DIGITADO 12 "$(aposenta "UPDATE pedido_compra_item SET preco_unitario=12 WHERE pedido_id=$P1 AND sku_codigo_omie='1'; $OUTRA NOVA', now())" "$PRECO1")"
eq A_APOSENTA_APROVADO 10 "$(aposenta "UPDATE pedido_compra_sugerido SET status='aprovado_aguardando_disparo' WHERE id=$P1; $OUTRA NOVA', now())" "$PRECO1")"
eq A_COND_EMPATE 0 "$(P -c BEGIN -c "$OUTRA A', now())" -c "$OUTRA NOVA', now())" -c "SELECT count(*) FROM reposicao_preco_portal_valido('99','P.99')" -c ROLLBACK)"

P -c "INSERT INTO sku_preco_captura_run_item (empresa, sku_codigo_omie, sku_portal, resultado, criado_em) VALUES ('oben','1','P.1','falha', now() - interval '2 days')"
eq A_ORDEM "2,3,6,7,8,9,1,13" "$(P -c "SELECT string_agg(sku_codigo_omie, ',') FROM reposicao_sem_preco_portal_skus(false)")"
eq A_SO_DO_PEDIDO 0 "$(P -c "SELECT count(*) FROM reposicao_sem_preco_portal_skus(false, ARRAY[-1]::bigint[])")"
P -c "INSERT INTO sku_preco_captura_run_item (empresa, sku_codigo_omie, sku_portal, resultado, detalhe) VALUES ('oben','9','P.9','falha','sem retorno do browser (RASCUNHO_SUJO_HUMANO: x)')"
P -c "SELECT reposicao_aplicar_preco_portal()" >/dev/null
eq A_RASCUNHO 1 "$(motivo 9 "$P1" | grep -c 'em digita' || true)"

echo "== 3. leituras chegam e viram preço =="
P <<'SQL'
INSERT INTO sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal, capturado_em) VALUES
  ('oben','1','P.1', 99,'portal_capturado_ok','COND B', now() - interval '3 days'),
  ('oben','1','P.1', 10,'portal_capturado_ok','COND B', now() - interval '1 hour'),
  ('oben','2','P.2', 10,'portal_capturado_ok','COND B', now()),
  ('oben','3','P.3',100,'portal_capturado_ok','COND B', now()),
  ('oben','4','P.4',100,'portal_capturado_ok','COND B', now()),
  ('oben','5','P.5', 10,'portal_capturado_ok','COND B', now()),
  ('oben','6','P.6', 10,'portal_capturado_ok', NULL,    now()),
  ('oben','7','P.7', 10,'portal_capturado_ok','COND B', now() - interval '8 days'),
  ('oben','8','VELHO.8', 10,'portal_capturado_ok','COND B', now()),
  ('oben','9','P.9', 10,'portal_capturado_parcial','COND B', now()),
  ('oben','10','P.10',10,'portal_capturado_ok','COND B', now()),
  ('oben','14','P.14',10,'portal_capturado_ok','COND B', now());
SQL
eq A_RESUMO '3|10' "$(P -c "SELECT (r->>'com_preco')||'|'||(r->>'sem_preco') FROM reposicao_aplicar_preco_portal(ARRAY[$P1]::bigint[]) r")"
eq A_ULTIMA 10 "$(preco 1 "$P1")"
eq A_IPI 11 "$(preco 2 "$P1")"
eq A_FATOR 20 "$(preco 3 "$P1")"
eq A_UNIDADE_PRECO NULL "$(preco 4 "$P1")"
eq A_GRUPO NULL "$(preco 5 "$P1")"
eq A_SEM_CONDICAO NULL "$(preco 6 "$P1")"
eq A_VELHO NULL "$(preco 7 "$P1")"
eq A_OUTRO_CODIGO NULL "$(preco 8 "$P1")"
eq A_DERIVADO NULL "$(preco 9 "$P1")"
eq A_DIGITADO 25 "$(preco 14 "$P1")"
eq A_TOTAL 132 "$(P -c "SELECT trim_scale(valor_total) FROM pedido_compra_sugerido WHERE id=$P1")"
eq A_TOTAL_BATE 0 "$(P -c "SELECT trim_scale(p.valor_total - (SELECT sum(valor_linha) FROM pedido_compra_item WHERE pedido_id=p.id)) FROM pedido_compra_sugerido p WHERE id=$P1")"
eq A_RASTRO "COND B|t|t|NULL" "$(P -c "SELECT preco_portal_condicao||'|'||(preco_portal_lido_em = c.capturado_em)||'|'||(preco_portal_unitario = preco_unitario)||'|'||COALESCE(preco_portal_motivo,'NULL') FROM pedido_compra_item i JOIN sku_preco_fornecedor_capturado c ON c.id = i.preco_portal_captura_id WHERE i.sku_codigo_omie='1' AND pedido_id=$P1" | sed 's/true/t/g')"
eq A_NAO_ACHADO "o portal não mostrou este item em $(P -c "SELECT to_char(now() AT TIME ZONE 'America/Sao_Paulo','DD/MM')")" "$(motivo 13 "$P1")"
ANTES="$(P -c "SELECT md5(string_agg(i::text, '|' ORDER BY id)) FROM pedido_compra_item i")"
P -c "SELECT reposicao_aplicar_preco_portal()" >/dev/null
eq A_IDEMPOTENTE "$ANTES" "$(P -c "SELECT md5(string_agg(i::text, '|' ORDER BY id)) FROM pedido_compra_item i")"

echo "== 4. o motor refaz o pedido e o preço volta sozinho =="
P -c "DELETE FROM pedido_compra_sugerido WHERE id=$P1"
P2="$(P -c "$GERA" | head -1)"
eq A_REFEITO 10 "$(preco 1 "$P2")"
eq A_REFEITO_TOTAL 132 "$(P -c "SELECT trim_scale(valor_total) FROM pedido_compra_sugerido WHERE id=$P2")"

echo "== 4b. promoção não desconta o preço do portal; o item de outro preço, sim =="
P -c "INSERT INTO promocao_campanha VALUES (1, current_date, current_date)"
P -c "INSERT INTO v_promocao_avaliacao_hoje VALUES (1,1,'flat','OBEN','FORN SAYERLACK',1,10,NULL,NULL),(2,1,'forward_buying','OBEN','FORN SAYERLACK',2,10,50,1),(3,1,'flat','OBEN','FORN SAYERLACK',14,10,NULL,NULL)"
P -c "SELECT aplicar_promocoes_no_ciclo('OBEN', current_date)" >/dev/null
eq A_PROMO_FLAT 10 "$(preco 1 "$P2")"
eq A_PROMO_FB "11|2" "$(P -c "SELECT trim_scale(preco_unitario)||'|'||trim_scale(qtde_final) FROM pedido_compra_item WHERE sku_codigo_omie='2' AND pedido_id=$P2")"
eq A_PROMO_NORMAL 22.5 "$(preco 14 "$P2")"

echo "== 4c. leitura mais nova em outra condição aposenta as antigas =="
P -c "INSERT INTO sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, sku_portal, preco, fonte, condicao_portal, capturado_em) VALUES ('oben','77','P.77',1,'portal_capturado_ok','COND C', now() + interval '1 second')"
P -c "DELETE FROM pedido_compra_sugerido WHERE id=$P2"
P2="$(P -c "$GERA" | head -1)"
eq A_COND_MUDOU NULL "$(preco 1 "$P2")"
P -c "DELETE FROM sku_preco_fornecedor_capturado WHERE sku_codigo_omie='77'"
P -c "DELETE FROM pedido_compra_sugerido WHERE id=$P2"

echo "== 4d. status: leitura avulsa fora do motor, e leitura do motor fora do item =="
P -c "UPDATE sku_preco_fornecedor_capturado SET status='ok' WHERE sku_codigo_omie='2'"
P2="$(P -c "$GERA" | head -1)"
eq A_FORA_DO_MOTOR "10|NULL" "$(preco 1 "$P2")|$(preco 2 "$P2")"

echo "== 4e. leitura de preço e envio de pedido se excluem =="
reserva() { P -c "SELECT COALESCE(r->>'motivo', 'reservado') FROM reposicao_captura_portal_reservar('sem_preco', 'manual', 1, 'teste') r"; }
envia() { P -c "WITH u AS (UPDATE pedido_compra_sugerido SET status_envio_portal='enviando_portal' WHERE id=$1 AND status_envio_portal='pendente_envio_portal' RETURNING id) SELECT count(*) FROM u"; }
P -c "TRUNCATE sku_preco_captura_run"
P -c "UPDATE pedido_compra_sugerido SET status_envio_portal='pendente_envio_portal' WHERE id=$P2"
eq A_RESERVA reservado "$(reserva)"
eq A_UMA_LEITURA run_ativo "$(reserva)"
eq A_ENVIO_ESPERA "0|pendente_envio_portal" "$(envia "$P2")|$(P -c "SELECT status_envio_portal FROM pedido_compra_sugerido WHERE id=$P2")"
P -c "UPDATE sku_preco_captura_run SET iniciado_em = now() - interval '9 minutes'"
eq A_LEITURA_MORTA_NAO_PRENDE 1 "$(envia "$P2")"
P -c "UPDATE sku_preco_captura_run SET status='ok'"
eq A_ENVIO_BARRA envio_em_curso "$(reserva)"
# Corrida de verdade, sem sono fixo: a 1ª sessão age e segura a transação aberta; a 2ª tenta; a 1ª só confirma quando a 2ª
# está parada na trava (como deve ser) ou já terminou (sabotagem).
P -c "CREATE TABLE solta (x int)"
ate() { for _ in $(seq 1 300); do [ "$(P -c "SELECT ($1)::int")" = 1 ] && return 0; sleep 0.1; done; echo "  FAIL SINCRONIA $1"; FALHAS=$((FALHAS + 1)); }
corrida() { # <sql da 1ª> <função da 2ª> [arg]  → resultado da 2ª em $RODADA/segunda
  local primeira segunda
  P -c "TRUNCATE solta"
  P -c "BEGIN" -c "$1" -c "SELECT pg_advisory_xact_lock(1)" \
    -c "DO \$\$ BEGIN WHILE NOT EXISTS (SELECT 1 FROM solta) LOOP PERFORM pg_sleep(0.05); END LOOP; END \$\$" -c "COMMIT" >/dev/null & primeira=$!
  ate "EXISTS (SELECT 1 FROM pg_locks WHERE locktype='advisory' AND classid=0 AND objid=1 AND granted)"
  rm -f "$RODADA/fim"; { "${@:2}" > "$RODADA/segunda"; touch "$RODADA/fim"; } & segunda=$!
  for _ in $(seq 1 300); do
    [ -e "$RODADA/fim" ] && break
    [ "$(P -c "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND NOT granted")" -ge 1 ] && break
    sleep 0.1
  done
  P -c "INSERT INTO solta VALUES (1)"
  wait "$primeira" "$segunda"
}
P -c "UPDATE pedido_compra_sugerido SET status_envio_portal='pendente_envio_portal' WHERE id=$P2"
P -c "TRUNCATE sku_preco_captura_run"
corrida "SELECT reposicao_captura_portal_reservar('full', 'manual', 1, 'a')" envia "$P2"
eq A_TRAVA_ENVIO 0 "$(cat "$RODADA/segunda")"
P -c "TRUNCATE sku_preco_captura_run"
P -c "UPDATE pedido_compra_sugerido SET status_envio_portal='pendente_envio_portal' WHERE id=$P2"
corrida "UPDATE pedido_compra_sugerido SET status_envio_portal='enviando_portal' WHERE id=$P2" reserva
eq A_TRAVA_CAPTURA envio_em_curso "$(cat "$RODADA/segunda")"
P -c "UPDATE pedido_compra_sugerido SET status_envio_portal=NULL"

echo "== 5. fora do alcance =="
novo() { P -c "WITH c AS (INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, status) VALUES ('$1','$2','$3') RETURNING id)
  INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final) SELECT id, '1', 1, 1 FROM c RETURNING pedido_id" | head -1; }
eq A_APROVADO NULL "$(preco 1 "$(novo OBEN 'FORN SAYERLACK' aprovado_aguardando_disparo)")"
eq A_OUTRA_EMPRESA NULL "$(preco 1 "$(novo COLACOR 'FORN SAYERLACK' pendente_aprovacao)")"
eq A_OUTRO_FORN NULL "$(preco 1 "$(novo OBEN 'SAYERLACK FILIAL' pendente_aprovacao)")"

echo "== 6. falha na busca do preço não derruba a geração =="
P -c "ALTER TABLE ipi_aliquota_ncm RENAME TO ipi_fora"
P3="$(P -c "$GERA" 2>"$RODADA/aviso.txt" | head -1 || true)"
eq A_NAO_DERRUBA 14 "$(P -c "SELECT count(*) FROM pedido_compra_item WHERE pedido_id=${P3:-0}")"
eq A_AVISA 1 "$(grep -c 'preco do portal nao aplicado' "$RODADA/aviso.txt" || true)"
P -c "ALTER TABLE ipi_fora RENAME TO ipi_aliquota_ncm"
P -c "DELETE FROM pedido_compra_sugerido WHERE id=${P3:-0}"

echo "== 7. cron: só com a chave ligada e com item a buscar =="
cron() { P -c "TRUNCATE net.chamadas"; P -c "SELECT command FROM cron.job WHERE jobname='sayerlack-captura-sem-preco'" > "$RODADA/cron.sql"; P -f "$RODADA/cron.sql" >/dev/null; P -c "SELECT count(*) FROM net.chamadas"; }
eq A_CRON_DESLIGADO 0 "$(cron)"
P -c "UPDATE company_config SET value='true' WHERE key='reposicao_preco_portal_automatico'"
eq A_CRON_CHAMA 1 "$(cron)"
eq A_CRON_CORPO "sem_preco|395000" "$(P -c "SELECT (body->>'modo')||'|'||timeout_ms FROM net.chamadas")"
P -c "DELETE FROM pedido_compra_sugerido"
eq A_CRON_SEM_ALVO 0 "$(cron)"

echo "== 8. permissão =="
for papel in anon authenticated; do
  saida="$(P -c "\\set VERBOSITY verbose" -c "SET ROLE $papel" -c "SELECT reposicao_aplicar_preco_portal()" 2>&1 || true)"
  eq "A_ACL_$papel" 1 "$(printf '%s\n' "$saida" | grep -c '42501' || true)"
done
eq A_ACL_SERVICO 0 "$(P -c "SET ROLE service_role" -c "SELECT (reposicao_aplicar_preco_portal()->>'com_preco')")"

echo "PASS=$PASS FAIL=$FALHAS"
[ "$FALHAS" -eq 0 ] || exit 1
echo "FIM-OK preco-portal"
