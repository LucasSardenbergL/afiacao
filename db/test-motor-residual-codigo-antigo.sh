#!/usr/bin/env bash
# Prova PG17 — o motor soma o saldo que resta no código SUBSTITUÍDO ao do código novo (money-path).
# Migration: supabase/migrations/20261224210000_reposicao_motor_soma_saldo_codigo_antigo.sql
# Rodar: bash db/test-motor-residual-codigo-antigo.sh > /tmp/t.log 2>&1; echo "exit=$?"   (LOCALE_TEST=pt_BR.UTF-8 no outro)
# Aplica a função REAL (db/embalagem-motor-rpc.sql), executa e FALSIFICA. Cada sabotagem exige, na mesma invocação, o
# alvo mudado para o valor EXATO previsto e o controle A0 intacto.
# Régua: ponto 10, máximo 14, estoque próprio 0 → sem nada do antigo compra 14.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGVER=17
PGBIN="/opt/homebrew/opt/postgresql@${PGVER}/bin"
PORT="${PGPORT_TEST:-5497}"
SLUG="codigo-antigo"
LOC="${LOCALE_TEST:-C}"   # rodar nos dois: LOCALE_TEST=C e LOCALE_TEST=pt_BR.UTF-8
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"   # dir ÚNICO desta rodada (o trap apaga): temporário mora aqui, nunca em /tmp/<nome-fixo>
export LC_ALL="$LOC" LANG="$LOC"
MIG="$REPO_ROOT/db/embalagem-motor-rpc.sql"   # fixture VIVA (= migration, pelo guard de paridade)
# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/portal-aberto.sh"
MIG="$(portal_aberto "$MIG")" || exit 1   # a Sayerlack é o fornecedor de teste: sem isto, vermelho todo fim de semana

[ -x "$PGBIN/initdb" ] || { echo "postgresql@${PGVER} ausente"; exit 1; }
CELLAR="$(brew --prefix "postgresql@${PGVER}")"
cp -Rn "$CELLAR"/share/postgresql/. "/opt/homebrew/share/postgresql@${PGVER}/" 2>/dev/null || true
mkdir -p "/opt/homebrew/lib/postgresql@${PGVER}"
cp -Rn "$CELLAR"/lib/postgresql/. "/opt/homebrew/lib/postgresql@${PGVER}/" 2>/dev/null || true
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

echo "═══ setup PG17 :$PORT ═══"

# ── ZONA 1: stubs (sku_estoque_atual TEM fonte_sync; tabela de log presente) ──
P -q <<'SQL'
CREATE TABLE public.sku_parametros (empresa text, sku_codigo_omie bigint, sku_descricao text, fornecedor_nome text,
  ponto_pedido numeric, estoque_maximo numeric, minimo_forcado_manual numeric,
  habilitado_reposicao_automatica boolean, tipo_reposicao text, demanda_media_diaria numeric, classe_abc character(1), classe_forcada text);
CREATE TABLE public.sku_estoque_atual (empresa text, sku_codigo_omie text, estoque_fisico numeric, estoque_pendente_entrada numeric, fonte_sync text,
  ultima_sincronizacao timestamptz);  -- [RELOGIO UNICO 20261118120000] o em_transito do motor le a coluna
CREATE TABLE public.sku_embalagem_equivalencia (empresa text, grupo_id uuid, sku_codigo_omie text, fator_para_base numeric, ativo boolean);
CREATE TABLE public.sku_preco_fornecedor_capturado (empresa text, sku_codigo_omie text, preco numeric, status text, capturado_em timestamptz);
CREATE TABLE public.sku_fornecedor_externo (empresa text, fornecedor_nome text, sku_omie text, sku_portal text, ativo boolean,
  fator_conversao numeric NOT NULL DEFAULT 1);  -- [EMBALAGEM PORTAL] a funcao le fornecedor_nome + fator_conversao (20260904232555)
CREATE TABLE public.inventory_position (omie_codigo_produto bigint, account text, saldo numeric DEFAULT 0, cmc numeric, synced_at timestamptz);
CREATE TABLE public.company_config (key text, value text);
-- [COMPROMETIDO] o motor lê sales_orders desde a 20261010210000 (o vendido em pedido aberto) e a fixture concede
-- SELECT de uma coluna dela ao authenticated: stub com as colunas que o motor lê, vazio (o desconto é zero aqui).
DO $r$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF; END $r$;
-- [COMPRA SUSPENSA] a cauda da fixture (20261101090000) cria as tabelas da suspensão com RLS/GRANT: exige anon,
-- service_role, auth.uid() e private.cap_compras_ler (stubs; a prova de ACL real é db/test-compra-suspensa-motor.sh).
DO $r$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $r$;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
CREATE SCHEMA IF NOT EXISTS private;
CREATE OR REPLACE FUNCTION private.cap_compras_ler(p uuid) RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT true $$;
-- [CÓDIGO ANTIGO] o motor soma o saldo do código substituído (20261224210000).
CREATE TABLE public.sku_substituicao (empresa text, sku_codigo_antigo text, sku_codigo_novo text, acao_parametros text, status text);
CREATE TABLE public.venda_items_history (empresa text, sku_codigo_omie bigint, quantidade numeric, data_emissao date);
CREATE TABLE public.sales_orders (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), items jsonb NOT NULL DEFAULT '[]'::jsonb,
  status text NOT NULL DEFAULT 'rascunho', account text NOT NULL DEFAULT 'oben', hash_payload text, omie_numero_pedido text,
  omie_reconciliado_em timestamptz, deleted_at timestamptz);
CREATE TABLE public.omie_products (omie_codigo_produto bigint, account text, descricao text, familia text, ativo boolean, tipo_produto text, metadata jsonb DEFAULT '{}');
CREATE TABLE public.sku_grupo_producao (empresa text, sku_codigo_omie text, grupo_codigo text);
CREATE TABLE public.sku_leadtime_history (empresa text, tracking_id uuid, sku_codigo_omie text, quantidade_recebida numeric, valor_total numeric);
-- [NOTA A CAMINHO] o motor lê a nota emitida sem PC (20261225220000): stub vazio (nada a caminho aqui).
CREATE TABLE public.purchase_orders_tracking (id uuid, empresa text, numero_pedido text, status text, nfe_chave_acesso text,
  t2_data_faturamento timestamptz, t4_data_recebimento timestamptz);
-- [#1366] A CTE preco_medio do motor passou a ler a fonte deduplicada por NFe. Stub 1:1 sobre a tabela acima:
-- o assunto DESTE harness é o gate de estoque-não-confirmado, não o dedup (esse é provado com a view REAL em
-- db/test-preco-medio-leadtime-efetivo.sh), e os seeds daqui não têm NFe duplicada — 1:1 é fiel para eles.
-- Sem este stub a função dá 'relation does not exist' em RUNTIME: o CREATE OR REPLACE passa (late-bound).
CREATE VIEW public.v_sku_leadtime_efetivo AS
  SELECT empresa, sku_codigo_omie, quantidade_recebida, valor_total FROM public.sku_leadtime_history;
CREATE TABLE public.fornecedor_habilitado_reposicao (empresa text, fornecedor_nome text, horario_corte_pedido interval, valor_maximo_mensal numeric, delta_max_perc numeric, lt_logistica_dias int);
CREATE TABLE public.familia_nao_comprada (id bigserial PRIMARY KEY, empresa text, familia text);
CREATE TABLE public.sku_status_omie (empresa text, sku_codigo_omie text, ativo_no_omie boolean);
CREATE TABLE public.pedido_compra_sugerido (id bigserial PRIMARY KEY, empresa text, fornecedor_nome text, grupo_codigo text,
  data_ciclo date, horario_corte_planejado timestamptz, valor_total numeric, num_skus int, status text,
  condicao_pagamento_codigo text, condicao_pagamento_descricao text, num_parcelas int, dias_parcelas text, condicao_origem text,
  tipo_ciclo text, status_envio_portal text, portal_protocolo text, omie_pedido_compra_numero text, atualizado_em timestamptz);
CREATE TABLE public.pedido_compra_item (id bigserial PRIMARY KEY, pedido_id bigint REFERENCES pedido_compra_sugerido(id) ON DELETE CASCADE,
  sku_codigo_omie text, sku_descricao text, estoque_atual numeric, ponto_pedido numeric, estoque_maximo numeric,
  qtde_sugerida numeric, qtde_final numeric, preco_unitario numeric, valor_linha numeric, primeira_compra boolean,
  estoque_fisico numeric, estoque_a_caminho numeric, qtde_sem_teto numeric, teto_cobertura_aplicado boolean NOT NULL DEFAULT false,
  fator_embalagem_portal numeric);  -- [EMBALAGEM PORTAL] o fixture grava esta coluna (migration 20260904232555)
CREATE TABLE public.reposicao_estoque_nao_confirmado_log (id uuid DEFAULT gen_random_uuid(), run_id uuid, criado_em timestamptz DEFAULT now(),
  empresa text, sku_codigo_omie text, sku_descricao text, grupo_codigo text, motivo text, estoque_efetivo numeric, ponto_pedido numeric, fonte_sync text);
-- [TETO cobertura 2026-07-29] stub minimo — o CTE log_teto_ins e DML e executa SEMPRE (mesmo sem linha capada);
-- sem config de teto (company_config vazio p/ as chaves) o cap fica NULL e os asserts destes harnesses ficam intactos.
CREATE TABLE public.reposicao_teto_cobertura_log (id uuid DEFAULT gen_random_uuid(), run_id uuid, criado_em timestamptz DEFAULT now(),
  empresa text, sku_codigo_omie text, sku_descricao text, grupo_codigo text, classe_abc text, teto_dias numeric,
  demanda_diaria numeric, estoque_efetivo numeric, ponto_pedido numeric, estoque_maximo numeric,
  cap_teto_ancora numeric, qtde_sem_teto numeric, qtde_final numeric, motivo text);
-- [FILA] marcador de run: a RPC carimba TODO run (limpo ou não) → a tela ancora no ÚLTIMO recálculo.
CREATE TABLE public.reposicao_motor_run (id uuid DEFAULT gen_random_uuid(), run_id uuid, empresa text, data_ciclo date,
  pedidos_gerados int, skus_incluidos int, suprimidos_n int, capados_n int DEFAULT 0, criado_em timestamptz DEFAULT now());
SQL

# ── ZONA 2: aplicar a função REAL (fixture viva = galão+gate) ──
P -q -f "$MIG"
echo "migration aplicada"


# ── ZONA 3: cenários ──
P -q <<'SQL'
INSERT INTO fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido, lt_logistica_dias)
VALUES ('OBEN','Sayerlack', interval '18:00:00', 7);
CREATE TEMP TABLE c (novo bigint, antigo bigint, nome text, saldo numeric, idade interval, status text, acao text);
INSERT INTO c VALUES
 (800000, NULL,   'A0 SEM SUBSTITUICAO',       NULL, NULL, NULL, NULL),                             -- 14
 (800001, 900001, 'A1 CASO REAL',              8, '0', 'aplicada', 'consolidar_demanda'),           -- 6
 (800002, 900002, 'A2 ACIMA DO PONTO',        11, '0', 'aplicada', 'consolidar_demanda'),           -- 11 > 10: nao compra
 (800003, 900003, 'A3 POSICAO DE 25H',         8, '25 hours', 'aplicada', 'consolidar_demanda'),    -- 14
 (800004, 900004, 'A4 POSICAO DE 23H',         8, '23 hours', 'aplicada', 'consolidar_demanda'),    -- 6
 (800005, 900005, 'A5 REVERTIDA',              8, '0', 'revertida', 'consolidar_demanda'),          -- 14
 (800006, 900006, 'A6 OUTRA ACAO',             8, '0', 'aplicada', 'copiar_parametros'),            -- 14
 (800007, 900007, 'A7 VENDIDO EM ABERTO',      8, '0', 'aplicada', 'consolidar_demanda'),           -- 8 - 3 = 5 -> 9
 (800008, 900008, 'A8 VENDIDO MAIS QUE TEM',   8, '0', 'aplicada', 'consolidar_demanda'),           -- max(0, 8-20) -> 14
 (800009, 900009, 'A9 ANTIGO EM GRUPO',        8, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800010, 900010, 'A10 DOIS NOVOS (1)',        8, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800011, 900010, 'A10 DOIS NOVOS (2)',     NULL, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800012, 900012, 'A12 DOIS ANTIGOS',          3, '0', 'aplicada', 'consolidar_demanda'),           -- 3 + 4 -> 7
 (800013, 900013, 'A13 SALDO NEGATIVO',       -5, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800014, 900014, 'A14 SEM POSICAO',        NULL, '0', 'aplicada', 'consolidar_demanda'),           -- estoque congelado 6 nao conta: 14
 (800015, 900015, 'A15 POSICAO SEM DATA',      8, NULL, 'aplicada', 'consolidar_demanda'),          -- 14
 (800016, 900016, 'A16 POSICAO NO FUTURO',     8, '-3 hours', 'aplicada', 'consolidar_demanda'),    -- 14
 (800019, 900019, 'A19 INATIVO NO CATALOGO',  8, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800020, 900020, 'A20 INATIVO NO STATUS',    8, '0', 'aplicada', 'consolidar_demanda'),           -- 14
 (800021, 900021, 'A21 SEM VENDA EM 90D',     8, '0', 'aplicada', 'consolidar_demanda'),           -- 14 (saldo parado)
 (800022, 900022, 'A22 VENDA HA 90D',         8, '0', 'aplicada', 'consolidar_demanda'),           -- 6
 (800018, 900018, 'A18 DIVIDA DE UM ANTIGO',  8, '0', 'aplicada', 'consolidar_demanda'),           -- max(0, 8-20) + 5 -> 9
 (800017, 900017, 'A17 NOVO EM GRUPO',         8, '0', 'aplicada', 'consolidar_demanda');           -- 14 (grupo nao recebe)
INSERT INTO sku_substituicao SELECT 'OBEN', antigo::text, novo::text, acao, status FROM c WHERE antigo IS NOT NULL;
INSERT INTO sku_substituicao VALUES ('OBEN','900112','800012','consolidar_demanda','aplicada'),
                                    ('OBEN','900118','800018','consolidar_demanda','aplicada'),
                                    ('COLACOR','900001','800000','consolidar_demanda','aplicada');   -- outra empresa nao conta
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto)
 SELECT novo,'oben',nome,'Concentrados',true,'00' FROM c;
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN',novo,nome,'Sayerlack',10,14,true,'automatica' FROM c;
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN',novo::text,0,0,'ListarPosEstoque',now() FROM c UNION ALL
 SELECT 'OBEN','900014',6,0,'ListarPosEstoque',now();
INSERT INTO inventory_position (omie_codigo_produto, account, saldo, cmc, synced_at)
 SELECT antigo,'vendas',saldo,50,now()-idade FROM c WHERE saldo IS NOT NULL UNION ALL SELECT 900112,'vendas',4,50,now() UNION ALL SELECT 900118,'vendas',5,50,now();
INSERT INTO venda_items_history SELECT 'OBEN', antigo, 1,
  CURRENT_DATE - CASE antigo WHEN 900021 THEN 91 WHEN 900022 THEN 90 ELSE 5 END FROM c WHERE antigo IS NOT NULL;
INSERT INTO venda_items_history VALUES ('OBEN',900112,1,CURRENT_DATE-5), ('OBEN',900118,1,CURRENT_DATE-5),
  ('OBEN',900021,-3,CURRENT_DATE-1), ('COLACOR',900021,3,CURRENT_DATE-1);   -- devolucao e outra empresa nao sao venda
INSERT INTO omie_products (omie_codigo_produto, account, ativo) VALUES (900019,'oben',false), (900020,'oben',true);
INSERT INTO sku_status_omie VALUES ('OBEN','900020',false);
INSERT INTO sales_orders (items, status, hash_payload, omie_numero_pedido, omie_reconciliado_em) VALUES
 ('[{"omie_codigo_produto":900007,"quantidade":3}]','importado','omie_1','1',now()),
 ('[{"omie_codigo_produto":900008,"quantidade":20}]','importado','omie_2','2',now()),
 ('[{"omie_codigo_produto":900018,"quantidade":20}]','importado','omie_3','3',now());
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo) VALUES
 ('oben','a9a9a9a9-0000-0000-0000-000000000009','900009',1,true),
 ('oben','a7a7a7a7-0000-0000-0000-000000000017','800017',1,true);
SQL
run_ciclo() { Pq -c "SELECT 1 FROM gerar_pedidos_sugeridos_ciclo('OBEN', CURRENT_DATE);" >/dev/null; }
J="pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id AND s.status='pendente_aprovacao'"
qtd()    { Pq -c "SELECT COALESCE(sum(i.qtde_final),0)::int FROM $J WHERE i.sku_codigo_omie='$1';"; }
rastro() { Pq -c "SELECT COALESCE(i.estoque_codigo_antigo::int::text,'null')||'/'||i.estoque_atual::int FROM $J WHERE i.sku_codigo_omie='$1';"; }

echo "── a regra ──"
run_ciclo
eq "A0 sem substituicao"               "$(qtd 800000)" "14"
eq "A1 desconta os 8 do antigo"        "$(qtd 800001)" "6"
eq "A1 rastro e efetivo"               "$(rastro 800001)" "8/8"
eq "A2 antigo segura o gatilho"        "$(qtd 800002)" "0"
eq "A3 posicao velha nao conta"        "$(qtd 800003)" "14"
eq "A4 posicao de 23h conta"           "$(qtd 800004)" "6"
eq "A5 revertida nao conta"            "$(qtd 800005)" "14"
eq "A6 outra acao nao conta"           "$(qtd 800006)" "14"
eq "A7 desconta o vendido do antigo"   "$(qtd 800007)" "9"
eq "A8 vendido alem do saldo = 0"      "$(qtd 800008)" "14"
eq "A8 sem rastro"                     "$(rastro 800008)" "null/0"
eq "A9 antigo de grupo nao conta"      "$(qtd 800009)" "14"
eq "A10 dois novos: nenhum recebe (1)" "$(qtd 800010)" "14"
eq "A10 dois novos: nenhum recebe (2)" "$(qtd 800011)" "14"
eq "A12 dois antigos somam"            "$(qtd 800012)" "7"
eq "A13 negativo nao fabrica compra"   "$(qtd 800013)" "14"
eq "A14 numero congelado nao conta"    "$(qtd 800014)" "14"
eq "A15 posicao sem data nao conta"    "$(qtd 800015)" "14"
eq "A16 posicao no futuro nao conta"   "$(qtd 800016)" "14"
eq "A18 divida de um nao come o outro"  "$(qtd 800018)" "9"
eq "A19 inativo no catalogo nao conta" "$(qtd 800019)" "14"
eq "A20 inativo no status nao conta"   "$(qtd 800020)" "14"
eq "A21 saldo parado nao conta"        "$(qtd 800021)" "14"
eq "A22 venda ha 90 dias conta"        "$(qtd 800022)" "6"
eq "A17 novo em grupo nao recebe"      "$(qtd 800017)" "14"

echo "── falsificação ──"
falsify() { # $1 desc | $2 de | $3 para | $4 sku alvo | $5 valor furado previsto | $6 $7 2ª troca (camada redundante)
  python3 - "$MIG" "$RODADA/sab.sql" "$2" "$3" "${6:-}" "${7:-}" <<'PY' || { bad "FALSIFY $1 — a sabotagem não aplicou"; return 0; }
import sys
o,d,a,b,a2,b2=sys.argv[1:]
s=open(o,encoding="utf-8").read()
f=s.index("\n$function$;\n")+1                # só o CORPO: a PÓS recusaria a sabotagem antes de o motor rodar
c=s[:f]
if a not in c or a2 not in c: sys.exit(1)
c=c.replace(a,b)
if a2: c=c.replace(a2,b2)
open(d,"w",encoding="utf-8").write(c+"$function$;\n")
PY
  P -q -f "$RODADA/sab.sql" >/dev/null; run_ciclo
  local got ctl; got="$(qtd "$4")"; ctl="$(qtd 800000)"
  if [ "$got" = "$5" ] && [ "$ctl" = "14" ]; then ok "FALSIFY $1 ($4 → $got; controle 14)"
  else bad "FALSIFY $1 — alvo $4 deu $got (previsto $5), controle $ctl"; fi
  P -q -f "$MIG" >/dev/null 2>&1
}
SOMA='- COALESCE(cp.qtde, 0) + COALESCE(ra.qtde, 0))'
falsify "sem-somar"        "$SOMA" '- COALESCE(cp.qtde, 0))' 800001 14
# a 2ª camada (skus_inseriveis) segura o gatilho sozinha: a prova sabota as duas
falsify "gatilho-sem-soma" "$SOMA <= COALESCE" '- COALESCE(cp.qtde, 0)) <= COALESCE' 800002 3 \
        "AND sn.estoque_efetivo <= sn.ponto_pedido" ""
falsify "posicao-velha"    "inv.synced_at >= v_retrato_ref - INTERVAL '24 hours' AND inv.synced_at <= v_retrato_teto" "inv.synced_at <= v_retrato_teto" 800003 6
falsify "limiar-1h"        "AND inv.synced_at >= v_retrato_ref - INTERVAL '24 hours'" "AND inv.synced_at >= v_retrato_ref - INTERVAL '1 hour'" 800004 14
falsify "futuro-conta"     " AND inv.synced_at <= v_retrato_teto" "" 800016 6
falsify "revertida-conta"  "AND status = 'aplicada' AND acao_parametros" "AND acao_parametros" 800005 6
falsify "acao-qualquer"    " AND acao_parametros = 'consolidar_demanda'" "" 800006 6
falsify "ignora-vendido"   "inv.saldo - COALESCE(cpa.qtde, 0)" "inv.saldo" 800007 6
falsify "divida-do-antigo" "SUM(GREATEST(0, inv.saldo - COALESCE(cpa.qtde, 0)))" "SUM(inv.saldo - COALESCE(cpa.qtde, 0))" 800018 14
falsify "grupo-conta"      "WHERE NOT EXISTS (SELECT 1 FROM equiv eqa WHERE eqa.sku = ss.antigo)" "" 800009 6
falsify "dois-novos"       "HAVING count(DISTINCT btrim(sku_codigo_novo)) = 1" "" 800010 6
falsify "inativo-catalogo" "opa.ativo = false" "false" 800019 6
falsify "inativo-status"   "ssa.ativo_no_omie = false" "false" 800020 6
falsify "saldo-parado"     "vh.data_emissao >= p_data_ciclo - 90" "true" 800021 6
falsify "devolucao-conta"  "vh.quantidade > 0" "true" 800021 6
falsify "outra-empresa"    "WHERE empresa = p_empresa AND status = 'aplicada' AND acao" "WHERE status = 'aplicada' AND acao" 800001 14

echo "── a PÓS recusa a função sem a regra ──"
python3 - "$MIG" "$RODADA/pos.sql" <<'PY'
import sys
s=open(sys.argv[1],encoding="utf-8").read(); a=" + COALESCE(ra.qtde, 0)) <= COALESCE"; assert s.count(a)==1
open(sys.argv[2],"w",encoding="utf-8").write(s.replace(a,") <= COALESCE"))
PY
if P -q -f "$RODADA/pos.sql" > "$RODADA/pos.log" 2>&1; then bad "POS aceitou gatilho sem a soma"
elif grep -q "POS-CA1 FALHOU" "$RODADA/pos.log"; then ok "POS-CA1 recusa o gatilho sem a soma"
else bad "POS falhou por outro motivo"; fi

echo "═══ $PASS ok · $FAIL falha(s) · locale $LOC ═══"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 42 ]
