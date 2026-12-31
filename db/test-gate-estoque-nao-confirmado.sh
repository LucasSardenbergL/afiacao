#!/usr/bin/env bash
# Prova PG17 — GATE de estoque-NÃO-CONFIRMADO em gerar_pedidos_sugeridos_ciclo (money-path).
# Spec: docs/superpowers/specs/2026-06-27-reposicao-gate-estoque-nao-confirmado-spec.md
# Rodar: bash db/test-gate-estoque-nao-confirmado.sh > /tmp/t.log 2>&1; echo "exit=$?"  (NÃO pipe pra tail — engole exit)
# Lei de Ferro: aplica a função REAL (db/embalagem-motor-rpc.sql = fixture viva galão+gate); FALSIFICA (sabota → vermelho → restaura).
# Invariante: estoque cuja ÚNICA fonte é 'cold_start_seed' (sem inventory_position) é DESCONHECIDO → o motor SUPRIME
#   a sugestão (LINHA e GRUPO) + LOGA. Zero CONFIRMADO (ListarPosEstoque/0) e inventory_position presente seguem comprando.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGVER=17
PGBIN="/opt/homebrew/opt/postgresql@${PGVER}/bin"
PORT="${PGPORT_TEST:-5468}"
SLUG="gate-estoque"
LOC="${LOCALE_TEST:-C}"   # rodar nos dois: LOCALE_TEST=C e LOCALE_TEST=pt_BR.UTF-8
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"   # dir ÚNICO desta rodada (o trap apaga): temporário mora aqui, nunca em /tmp/<nome-fixo>
export LC_ALL="$LOC" LANG="$LOC"
MIG="$REPO_ROOT/db/embalagem-motor-rpc.sql"   # fixture VIVA: galão + gate estoque-não-confirmado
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
-- [CÓDIGO ANTIGO] o motor soma o saldo do código substituído (20261224210000): stub vazio (nada a somar aqui).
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

# ── ZONA 3: seeds dos 5 cenários do gate (todos: ativo, tipo 00, Sayerlack, ponto 5/max 10, dispara compra) ──
P -q <<'SQL'
INSERT INTO fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido, lt_logistica_dias)
VALUES ('OBEN','Sayerlack', interval '18:00:00', 7);
INSERT INTO company_config (key, value) VALUES ('embalagem_preco_motor_stale_dias','45');

INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto) VALUES
 (100001,'oben','C1 SEED-ONLY','Concentrados',true,'00'),        -- C1: cold_start_seed sem inv → SUPRIME (linha)
 (100002,'oben','C2 CONFIRM ZERO','Concentrados',true,'00'),     -- C2: ListarPosEstoque/0 sem inv → COMPRA
 (100003,'oben','C3 CONFIRM SALDO','Concentrados',true,'00'),    -- C3: ListarPosEstoque/2 → COMPRA
 (100005,'oben','C5 SEED+INV','Concentrados',true,'00'),         -- C5: cold_start_seed MAS inv presente → COMPRA
 (200001,'oben','C4 ANCORA QT','Concentrados',true,'00'),        -- C4 âncora (confirmada) — grupo tem membro seed-only
 (200002,'oben','C4 GALAO GL','Concentrados',true,'00');         -- C4 galão (cold_start_seed) → GRUPO SUPRIME

INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, minimo_forcado_manual, habilitado_reposicao_automatica, tipo_reposicao) VALUES
 ('OBEN',100001,'C1 SEED-ONLY','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',100002,'C2 CONFIRM ZERO','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',100003,'C3 CONFIRM SALDO','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',100005,'C5 SEED+INV','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',200001,'C4 ANCORA QT','Sayerlack',5,10,NULL,true,'automatica');   -- só a âncora tem parâmetro (galão não)

-- sku_estoque_atual com fonte_sync (a chave do gate)
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync) VALUES
 ('OBEN','100001',0,0,'cold_start_seed'),     -- C1: seed-only
 ('OBEN','100002',0,0,'ListarPosEstoque'),    -- C2: zero CONFIRMADO
 ('OBEN','100003',2,0,'ListarPosEstoque'),    -- C3: saldo confirmado abaixo do ponto
 ('OBEN','100005',0,0,'cold_start_seed'),     -- C5: seed MAS terá inv presente
 ('OBEN','200001',0,0,'ListarPosEstoque'),    -- C4 âncora: CONFIRMADA (não é ela que suprime)
 ('OBEN','200002',0,0,'cold_start_seed');     -- C4 galão: seed-only → contamina o grupo

-- inventory_position: SÓ C5 tem (saldo 0, mas presente = confirma). C1/C2/C3/C4 NÃO têm.
INSERT INTO inventory_position (omie_codigo_produto, account, saldo, cmc, synced_at) VALUES
 (100005,'vendas',0,50, now());

-- C4: grupo de equivalência (âncora fator 1 + galão fator 4)
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo) VALUES
 ('oben','c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4','200001',1,true),
 ('oben','c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4','200002',4,true);
SQL

# ── seeds das correções pós-Codex (xhigh): C6 missing-sea, C7 membro inativo não envenena ──
P -q <<'SQL'
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto) VALUES
 (100006,'oben','C6 MISSING-SEA','Concentrados',true,'00'),   -- C6: SEM linha em sku_estoque_atual (sea ausente)
 (300001,'oben','C7 ANCORA','Concentrados',true,'00'),        -- C7 âncora (confirmada)
 (300002,'oben','C7 GALAO INATIVO','Concentrados',true,'00'); -- C7 galão seed-only MAS inativo no Omie → não vota
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, minimo_forcado_manual, habilitado_reposicao_automatica, tipo_reposicao) VALUES
 ('OBEN',100006,'C6 MISSING-SEA','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',300001,'C7 ANCORA','Sayerlack',5,10,NULL,true,'automatica');
-- C6: NENHUMA linha em sku_estoque_atual (sea ausente = desconhecido). C7: âncora confirmada + galão seed.
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync) VALUES
 ('OBEN','300001',0,0,'ListarPosEstoque'),
 ('OBEN','300002',0,0,'cold_start_seed');
-- C7: galão 300002 INATIVO no Omie → NÃO deve votar no gate de grupo (senão envenenaria a âncora p/ sempre)
INSERT INTO sku_status_omie (empresa, sku_codigo_omie, ativo_no_omie) VALUES ('OBEN','300002',false);
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo) VALUES
 ('oben','c7c7c7c7-c7c7-c7c7-c7c7-c7c7c7c7c7c7','300001',1,true),
 ('oben','c7c7c7c7-c7c7-c7c7-c7c7-c7c7c7c7c7c7','300002',4,true);
SQL

run_ciclo() { Pq -c "SELECT 1 FROM gerar_pedidos_sugeridos_ciclo('OBEN', CURRENT_DATE);" >/dev/null; }
G="s.status='pendente_aprovacao' AND COALESCE(s.tipo_ciclo,'normal')='normal'"
conta()     { Pq -c "SELECT count(*) FROM pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id WHERE i.sku_codigo_omie='$1' AND $G;"; }
log_conta() { Pq -c "SELECT count(*) FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie='$1';"; }
log_motivo(){ Pq -c "SELECT motivo FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie='$1' LIMIT 1;"; }
marker_n()  { Pq -c "SELECT count(*) FROM reposicao_motor_run;"; }

echo "── asserts (regra verdadeira) ──"
P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log;"
run_ciclo

# C1 — LINHA seed-only: NÃO compra + loga linha_seed_only
eq "C1 seed-only NÃO gera"       "$(conta '100001')" "0"
eq "C1 logou suprimido"          "$(log_conta '100001')" "1"
eq "C1 motivo=linha_seed_only"   "$(log_motivo '100001')" "linha_seed_only"
# C2 — zero CONFIRMADO (ListarPosEstoque/0): COMPRA (1ª compra legítima, não trapeia zero-real)
eq "C2 confirm-zero COMPRA"      "$(conta '100002')" "1"
eq "C2 não logou"                "$(log_conta '100002')" "0"
# C3 — saldo CONFIRMADO abaixo do ponto: COMPRA normalmente
eq "C3 confirm-saldo COMPRA"     "$(conta '100003')" "1"
# C4 — GRUPO com membro seed-only: âncora NÃO compra + loga grupo_membro_seed_only
eq "C4 grupo SUPRIME âncora"     "$(conta '200001')" "0"
eq "C4 logou grupo"              "$(log_conta '200001')" "1"
eq "C4 motivo=grupo_membro"      "$(log_motivo '200001')" "grupo_membro_seed_only"
# C5 — cold_start_seed MAS inventory_position presente: CONFIRMADO → COMPRA
eq "C5 seed+inv COMPRA"          "$(conta '100005')" "1"
eq "C5 não logou"                "$(log_conta '100005')" "0"
# C6 — missing-sea (sem linha de estoque): NÃO compra (desconhecido ≠ zero confirmado) + loga
eq "C6 missing-sea NÃO gera"     "$(conta '100006')" "0"
eq "C6 logou suprimido"          "$(log_conta '100006')" "1"
# C7 — grupo com membro seed-only INATIVO no Omie: NÃO envenena → âncora ativa COMPRA
eq "C7 inativo não envenena"     "$(conta '300001')" "1"
eq "C7 âncora não logou"         "$(log_conta '300001')" "0"
# total logado = C1 + C4 + C6
eq "log total = 3"               "$(Pq -c 'SELECT count(*) FROM reposicao_estoque_nao_confirmado_log;')" "3"

# ── [MARCADOR DE RUN] a fila ancora no ÚLTIMO recálculo, não no último COM supressão ──
echo "── marcador de run (fila) ──"
# M1 — o run 1 (acima) teve 3 supressões → carimba 1 linha em reposicao_motor_run com suprimidos_n=3
eq "M1 marker do run existe"     "$(Pq -c 'SELECT count(*) FROM reposicao_motor_run;')" "1"
eq "M1 suprimidos_n=3"           "$(Pq -c 'SELECT suprimidos_n FROM reposicao_motor_run;')" "3"
eq "M1 pedidos_gerados coerente" "$(Pq -c 'SELECT (pedidos_gerados > 0)::int FROM reposicao_motor_run;')" "1"
# run_id do marcador == run_id do log (mesma execução carimbou os dois)
eq "M1 run_id casa o log"        "$(Pq -c 'SELECT count(*) FROM reposicao_motor_run r WHERE r.run_id = (SELECT run_id FROM reposicao_estoque_nao_confirmado_log LIMIT 1);')" "1"

# ── ZONA 5: FALSIFICAÇÃO (sabota → exige VERMELHO → restaura) ──
echo "── falsificação ──"
# As PÓS da fixture pinam o TEXTO do motor e abortam a sabotagem antes de ela ser medida (foi o rc=3 da FAL2 desde a
# POS-BQ1): elas saem, TODAS, para a prova medir COMPORTAMENTO. O controle em falsifica_de prova que tirá-las não muda nada.
# shellcheck disable=SC2016  # é regex do perl, não variável do shell
SEM_POS='s/DO (\$pos\w*\$).*?\1;//sg;'
falsifica_de() { # $1 desc | $2 valor | $3 são — usa base-sab.sql (controle) e mig-gate-sab.sql (sabotada)
  P -q -f "$RODADA/base-sab.sql" >/dev/null   # CONTROLE: sem as PÓS e sem sabotagem o valor é o são
  P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null; run_ciclo
  local ctl; ctl="$(eval "$2")"
  P -q -f "$RODADA/mig-gate-sab.sql" >/dev/null
  P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null; run_ciclo
  local got; got="$(eval "$2")"
  if [ "$ctl" = "$3" ] && [ "$got" != "$3" ]; then ok "FALSIFY $1 (são=$ctl → furado=$got)"; else bad "FALSIFY $1 — controle=$ctl furado=$got (são=$3)"; fi
  P -q -f "$MIG" >/dev/null
}
falsify() { # $1 desc | $2 sed-expr (tem de casar) | $3 SQL-valor (eval) | $4 valor_são (deve MUDAR após sabotar)
  perl -0pe "$SEM_POS" "$MIG" > "$RODADA/base-sab.sql"
  sed "$2" "$RODADA/base-sab.sql" > "$RODADA/mig-gate-sab.sql"
  if cmp -s "$RODADA/base-sab.sql" "$RODADA/mig-gate-sab.sql"; then bad "FALSIFY $1 — a sabotagem não casou"; return; fi
  falsifica_de "$1" "$3" "$4"
}

# FAL1 — gate-off: remove "AND NOT sn.suprimido" (os 2 inserts) → C1 seed-only volta a GERAR pedido
falsify "gate-off" \
  's/ AND NOT sn.suprimido//g' \
  'conta 100001' "0"
# FAL2 — grupo-blind: ignora grupo_nao_confirmado (usa só a linha) → C4 âncora (confirmada) deixa de ser suprimida → GERA
#   (desde o [RETRATO FORA DO SYNC] o 1º argumento do COALESCE é "grupo_nc OR grupo_rf": NULL nele = decide a linha)
falsify "grupo-blind" \
  's/COALESCE(b.grupo_nao_confirmado OR b.grupo_retrato_fora_do_sync,/COALESCE(NULL::boolean,/' \
  'conta 200001' "0"
# FAL3 — suprime-tudo: suprimido := true → C2 (zero CONFIRMADO) deixa de comprar (gate super-restritivo)
falsify "suprime-tudo" \
  's/COALESCE(b.grupo_nao_confirmado OR b.grupo_retrato_fora_do_sync,/COALESCE(true,/' \
  'conta 100002' "1"
# FAL4 — inativo-vota: remove "membro inativo não vota" → C7 galão inativo passa a envenenar → âncora SUPRIME
falsify "inativo-vota" \
  's/AND COALESCE(ssg.ativo_no_omie, true) = true//' \
  'conta 300001' "1"
# FAL5 — marker-off: remove o INSERT do carimbo → reposicao_motor_run fica VAZIO (a fila perderia a âncora do run)
falsify "marker-off" \
  '/INSERT INTO public.reposicao_motor_run/,/v_run_id));/d' \
  'marker_n' "1"

# ── [MARCADOR DE RUN] M2 — run LIMPO apaga o fantasma (o conserto do bug reportado) ──
echo "── marcador: run limpo apaga o fantasma ──"
P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null
run_ciclo   # run A: 3 supressões (estado original dos seeds: C1 linha, C4 galão, C6 sea-ausente)
P -q -c "UPDATE sku_estoque_atual SET fonte_sync='ListarPosEstoque' WHERE sku_codigo_omie IN ('100001','200002');" >/dev/null
P -q -c "INSERT INTO sku_estoque_atual (empresa,sku_codigo_omie,estoque_fisico,estoque_pendente_entrada,fonte_sync) VALUES ('OBEN','100006',0,0,'ListarPosEstoque');" >/dev/null
run_ciclo   # run B: LIMPO — o sync confirmou os 3
eq "M2 dois markers (A+B)"       "$(marker_n)" "2"
eq "M2 run limpo tem n=0"        "$(Pq -c 'SELECT count(*) FROM reposicao_motor_run WHERE suprimidos_n=0;')" "1"
eq "M2 run A mantém n=3"         "$(Pq -c 'SELECT count(*) FROM reposicao_motor_run WHERE suprimidos_n=3;')" "1"
# a FILA ancorada no ÚLTIMO run (limpo) fica VAZIA: nenhuma linha de log pertence a um run com suprimidos_n=0
eq "M2 fila do último=vazia"     "$(Pq -c 'SELECT count(*) FROM reposicao_estoque_nao_confirmado_log l JOIN reposicao_motor_run r ON r.run_id=l.run_id WHERE r.suprimidos_n=0;')" "0"

# ── [RETRATO FORA DO SYNC] (2026-12-21) linha mais de 24 h atrás do retrato mais novo da empresa = número de outra
#    época (o sync só renova habilitado ∪ membro: SKU re-habilitado antes do próximo sync, membro que sumiu da
#    listagem). Medido em prod: 116 linhas OBEN velhas, todas de não habilitados; o 8689731064 tinha retrato de 24/10.
echo "── retrato fora do sync ──"
P -q <<'SQL'
UPDATE sku_estoque_atual SET ultima_sincronizacao = now();   -- tudo fresco: a referência é agora
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto) VALUES
 (400001,'oben','R1 LINHA VELHA','Concentrados',true,'00'),       -- 30 d atrás → SUPRIME (linha)
 (400002,'oben','R2 LINHA 23H','Concentrados',true,'00'),         -- 23 h atrás → dentro do limiar → COMPRA
 (400003,'oben','R3 VELHA+INV','Concentrados',true,'00'),         -- velha MAS inv presente → SUPRIME (inv não entra na conta da linha)
 (500001,'oben','R4 ANCORA','Concentrados',true,'00'),            -- âncora fresca, galão ATIVO velho → GRUPO SUPRIME
 (500002,'oben','R4 GALAO VELHO','Concentrados',true,'00'),
 (600001,'oben','R5 ANCORA','Concentrados',true,'00'),            -- âncora fresca, galão velho INATIVO → não vota → COMPRA
 (600002,'oben','R5 GALAO INATIVO','Concentrados',true,'00'),
 (400007,'oben','R7 DATA NULL','Concentrados',true,'00');        -- sem data = época desconhecida → não compra + LOGA (nunca some calado)
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, minimo_forcado_manual, habilitado_reposicao_automatica, tipo_reposicao) VALUES
 ('OBEN',400001,'R1 LINHA VELHA','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',400002,'R2 LINHA 23H','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',400003,'R3 VELHA+INV','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',500001,'R4 ANCORA','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',600001,'R5 ANCORA','Sayerlack',5,10,NULL,true,'automatica'),
 ('OBEN',400007,'R7 DATA NULL','Sayerlack',5,10,NULL,true,'automatica');
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao) VALUES
 ('OBEN','400001',0,0,'ListarPosEstoque', now() - interval '30 days'),
 ('OBEN','400002',0,0,'ListarPosEstoque', now() - interval '23 hours'),
 ('OBEN','400003',0,0,'ListarPosEstoque', now() - interval '30 days'),
 ('OBEN','500001',0,0,'ListarPosEstoque', now()),
 ('OBEN','500002',0,0,'ListarPosEstoque', now() - interval '30 days'),
 ('OBEN','600001',0,0,'ListarPosEstoque', now()),
 ('OBEN','600002',0,0,'ListarPosEstoque', now() - interval '30 days'),
 ('OBEN','400007',0,0,'ListarPosEstoque', NULL);
INSERT INTO inventory_position (omie_codigo_produto, account, saldo, cmc, synced_at) VALUES (400003,'vendas',0,50, now());
INSERT INTO sku_status_omie (empresa, sku_codigo_omie, ativo_no_omie) VALUES ('OBEN','600002',false);
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo) VALUES
 ('oben','d4d4d4d4-0000-0000-0000-000000000004','500001',1,true),
 ('oben','d4d4d4d4-0000-0000-0000-000000000004','500002',4,true),
 ('oben','d5d5d5d5-0000-0000-0000-000000000005','600001',1,true),
 ('oben','d5d5d5d5-0000-0000-0000-000000000005','600002',4,true);
TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;
SQL
run_ciclo
eq "R1 linha velha NÃO gera"        "$(conta '400001')" "0"
eq "R1 motivo=linha_retrato"        "$(log_motivo '400001')" "linha_retrato_fora_do_sync"
eq "R2 linha 23h COMPRA"            "$(conta '400002')" "1"
eq "R2 não logou"                   "$(log_conta '400002')" "0"
eq "R3 velha+inv NÃO gera"          "$(conta '400003')" "0"
eq "R4 grupo velho SUPRIME âncora"  "$(conta '500001')" "0"
eq "R4 motivo=grupo_retrato"        "$(log_motivo '500001')" "grupo_membro_retrato_fora_do_sync"
eq "R5 galão velho inativo não vota" "$(conta '600001')" "1"
eq "R0 controle C2 segue comprando" "$(conta '100002')" "1"
eq "R7 data NULL não compra"        "$(conta '400007')" "0"
eq "R7 data NULL LOGA (suprimido nunca NULL)" "$(log_motivo '400007')" "linha_retrato_fora_do_sync"

falsify "linha-retrato-off" \
  "s/COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false) AS linha_retrato_fora_do_sync/false AS linha_retrato_fora_do_sync/" \
  'conta 400001' "0"
falsify "grupo-retrato-off" \
  "s/bool_or(COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false)/bool_or(false/" \
  'conta 500001' "0"
falsify "limiar-1h" \
  "s/v_retrato_ref - INTERVAL '24 hours'/v_retrato_ref - INTERVAL '1 hour'/g" \
  'conta 400002' "1"
falsify "inv-salva-linha" \
  's/, false) AS linha_retrato_fora_do_sync/, false) AND isl.sku IS NULL AS linha_retrato_fora_do_sync/' \
  'conta 400003' "0"
# ── [RETRATO VELHO ALTO] + [MEMBRO INATIVO VELHO] (2026-12-22) os 2 P2 da revisão independente do #4734 ──
# V*: "acima do ponto" com número de outra época não prova que não precisa comprar → não compra E loga.
# I*: membro inativo que SOMA número velho (retrato ou posição) suprime e loga o grupo; com contribuição zero não vota.
echo "── retrato velho alto / membro inativo velho ──"
P -q <<'SQL'
CREATE TEMP TABLE s (anc bigint, gal bigint, nome text, anc_fis numeric, anc_idade interval, gal_fis numeric, gal_pend numeric,
                     gal_idade interval, gal_ativo boolean);
INSERT INTO s VALUES
 (710001, NULL,  'V1 LINHA VELHA ALTA',          90, '30 days', NULL, NULL, NULL, NULL),    -- não compra + LOGA
 (710002, NULL,  'V2 LINHA FRESCA ALTA',         90, '0',       NULL, NULL, NULL, NULL),    -- controle: não compra, NÃO loga
 (710003, 710013,'V3 GRUPO ATIVO VELHO ALTO',     0, '0',         90,    0, '30 days', true), -- não compra + LOGA grupo
 (710004, NULL,  'V4 LINHA 23H ALTA',            90, '23 hours', NULL, NULL, NULL, NULL),   -- dentro do limiar: não loga
 (710005, 710015,'V5 ANCORA VELHA EM GRUPO',     90, '30 days',    0,    0, '0', true),     -- a âncora também é membro: LOGA grupo
 (710006, NULL,  'V6 LINHA FRESCA ENTRE PP E MAX', 7, '0',      NULL, NULL, NULL, NULL),    -- 5 < 7 < 10: não compra, NÃO loga
 (720001, 720011,'I1 INATIVO VELHO FISICO',       0, '0',         90,    0, '30 days', false), -- não compra + LOGA
 (720002, 720012,'I2 INATIVO VELHO PENDENTE',     0, '0',          0,   90, '30 days', false), -- não compra + LOGA
 (720003, 720013,'I3 INATIVO FRESCO',             0, '0',         90,    0, '0', false),       -- saldo existe: não compra, NÃO loga
 (720004, 720014,'I4 INATIVO VELHO ZERADO',       0, '0',          0,    0, '30 days', false), -- não trava o grupo: COMPRA 10
 (720005, 720015,'I5 INATIVO FRESCO POS VELHA',   0, '0',          0,    0, '0', false),       -- posição congelada em 90: LOGA
 (720006, 720016,'I6 INATIVO VELHO A CAMINHO',    0, '0',          0,    0, '30 days', false), -- janela aberta pelo retrato velho: LOGA
 (720007, 720017,'I7 INATIVO FRESCO POS FRESCA',  0, '0',          0,    0, '0', false),       -- posição de agora (90): soma, NÃO loga
 (720008, 720018,'I8 INATIVO FRESCO POS VELHA 0', 0, '0',          0,    0, '0', false),       -- o caso de prod (06/10, saldo 0): COMPRA 10
 (720009, 720019,'I9 INATIVO FRESCO POS SEM DATA', 0, '0',        0,    0, '0', false),       -- posição 90 sem data = desconhecida: LOGA
 (730001, 730011,'W1 WP ESTIMADO ACIMA',          0, '0',         90,    0, '30 days', true),  -- contagem 7 > pp 5: não compra, NÃO loga
 (730002, 730012,'W2 WP ESTIMADO ABAIXO',         0, '0',         90,    0, '30 days', true);  -- contagem 3 <= pp 5: COMPRA 7 (isento do retrato)
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto)
 SELECT anc,'oben',nome,'Concentrados',true,'00' FROM s UNION ALL
 SELECT gal,'oben',nome||' GALAO','Concentrados',true,'00' FROM s WHERE gal IS NOT NULL;
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN',anc,nome,'Sayerlack',5,10,true,'automatica' FROM s;
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN',anc::text,anc_fis,0,'ListarPosEstoque',now()-anc_idade FROM s UNION ALL
 SELECT 'OBEN',gal::text,gal_fis,gal_pend,'ListarPosEstoque',now()-gal_idade FROM s WHERE gal IS NOT NULL;
INSERT INTO sku_status_omie (empresa, sku_codigo_omie, ativo_no_omie) SELECT 'OBEN',gal::text,gal_ativo FROM s WHERE gal IS NOT NULL;
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo)
 SELECT 'oben', md5(anc::text)::uuid, anc::text, 1, true FROM s WHERE gal IS NOT NULL UNION ALL
 SELECT 'oben', md5(anc::text)::uuid, gal::text, 4, true FROM s WHERE gal IS NOT NULL;
INSERT INTO inventory_position (omie_codigo_produto, account, saldo, cmc, synced_at) VALUES
 (720015,'vendas',90,50, now() - interval '30 days'), (720017,'vendas',90,50, now()), (720018,'vendas',0,50, now() - interval '77 days'),
 (720019,'vendas',90,50, NULL);
WITH p AS (INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, data_ciclo, status, omie_pedido_compra_numero)
  VALUES ('OBEN','Sayerlack',CURRENT_DATE-20,'disparado','N20') RETURNING id)
INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_final) SELECT id, '720016', 20 FROM p;
-- WP estimado: stub da decisão (a real tem prova própria em db/test-tint-politica-wp-motor.sh) com o físico da contagem.
INSERT INTO company_config (key, value) VALUES ('reposicao_politica_wp_oben_ativo','true');
CREATE FUNCTION public.tint_politica_wp_decisao_em(p_empresa text, p_em timestamptz)
RETURNS TABLE (ancora_sku text, politica_wp_id bigint, pp_ef numeric, max_ef numeric, posicao_ef numeric, fisico_ef numeric,
               acaminho_ef numeric, estoque_fonte text, estimativa_estado text, estoque_wp_total_l numeric) LANGUAGE sql STABLE AS
$$ VALUES ('730001', 1::bigint, 5::numeric, 10::numeric, 7::numeric, 7::numeric, 0::numeric, 'estimado', 'ok', 7::numeric),
          ('730002', 2::bigint, 5::numeric, 10::numeric, 3::numeric, 3::numeric, 0::numeric, 'estimado', 'ok', 3::numeric) $$;
TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;
SQL
qtd() { Pq -c "SELECT COALESCE(sum(i.qtde_final),0)::int FROM pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id WHERE i.sku_codigo_omie='$1' AND $G;"; }
run_ciclo
eq "V1 linha velha alta NÃO compra"        "$(conta 710001)" "0"
eq "V1 linha velha alta LOGA"              "$(log_conta 710001)" "1"
eq "V1 motivo=linha_retrato"               "$(log_motivo 710001)" "linha_retrato_fora_do_sync"
eq "V2 fresca alta não compra"             "$(conta 710002)" "0"
eq "V2 fresca alta NÃO loga"               "$(log_conta 710002)" "0"
eq "V3 grupo com membro velho alto NÃO compra" "$(conta 710003)" "0"
eq "V3 motivo=grupo_retrato"               "$(log_motivo 710003)" "grupo_membro_retrato_fora_do_sync"
eq "V4 23h alta NÃO loga"                  "$(log_conta 710004)" "0"
eq "V5 âncora velha em grupo loga grupo"   "$(log_motivo 710005)" "grupo_membro_retrato_fora_do_sync"
eq "V* suprimidos_n do marcador = log"     "$(Pq -c 'SELECT (SELECT suprimidos_n FROM reposicao_motor_run) = (SELECT count(*) FROM reposicao_estoque_nao_confirmado_log);')" "t"
eq "V6 fresca entre ponto e máximo não compra" "$(conta 710006)" "0"
eq "V6 fresca entre ponto e máximo NÃO loga"   "$(log_conta 710006)" "0"
eq "I1 inativo com físico velho NÃO compra"    "$(qtd 720001)" "0"
eq "I1 motivo=grupo_retrato"                   "$(log_motivo 720001)" "grupo_membro_retrato_fora_do_sync"
eq "I2 inativo com pendente velho NÃO compra"  "$(qtd 720002)" "0"
eq "I2 motivo=grupo_retrato"                   "$(log_motivo 720002)" "grupo_membro_retrato_fora_do_sync"
eq "I3 inativo fresco segue somando"           "$(qtd 720003)" "0"
eq "I3 não logou"                              "$(log_conta 720003)" "0"
eq "I4 inativo velho zerado não trava o grupo" "$(qtd 720004)" "10"
eq "I4 não logou"                              "$(log_conta 720004)" "0"
eq "I5 posição velha de inativo LOGA"          "$(log_motivo 720005)" "grupo_membro_retrato_fora_do_sync"
eq "I6 a caminho pela janela velha LOGA"       "$(log_motivo 720006)" "grupo_membro_retrato_fora_do_sync"
eq "I7 posição fresca de inativo soma"         "$(qtd 720007)" "0"
eq "I7 não logou"                              "$(log_conta 720007)" "0"
eq "I8 posição velha ZERO não trava o grupo"   "$(qtd 720008)" "10"
eq "I9 posição sem data de inativo LOGA"        "$(log_motivo 720009)" "grupo_membro_retrato_fora_do_sync"
eq "W1 WP estimado acima do ponto não compra"  "$(qtd 730001)" "0"
eq "W1 WP estimado acima do ponto não loga"    "$(log_conta 730001)" "0"
eq "W2 WP estimado abaixo compra (isento)"     "$(qtd 730002)" "7"

# S: a saída que a tela oferece (Embalagem econômica → "Desativar no grupo") destrava MESMO a compra. I5 acima é o
# controle travado; o UPDATE é o que useDesativarMembro faz. Volta ao fim: as sabotagens abaixo usam o grupo inteiro.
P -q -c "UPDATE sku_embalagem_equivalencia SET ativo=false WHERE sku_codigo_omie = '720015'; TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null; run_ciclo
eq "S1 membro desativado destrava a compra"    "$(qtd 720005)" "10"
eq "S1 grupo destravado não loga"              "$(log_conta 720005)" "0"
eq "S1 outro grupo travado continua travado"   "$(log_conta 720001)" "1"
P -q -c "UPDATE sku_embalagem_equivalencia SET ativo=true WHERE sku_codigo_omie='720015'; TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null; run_ciclo
eq "S1 membro de volta trava de novo"          "$(log_conta 720005)" "1"

# ── [SEM DATA] + [SEED ALTO] + [RELÓGIO ADIANTADO] (2026-12-23) os casos menores da revisão do #4743 ──
echo "── sem data / seed alto / relógio adiantado ──"
P -q <<'SQL'
CREATE TEMP TABLE z (anc bigint, gal bigint, nome text, anc_fis numeric, anc_fonte text, anc_data timestamptz,
                     gal_fis numeric, gal_fonte text, gal_data timestamptz, gal_ativo boolean);
INSERT INTO z VALUES
 (740001, NULL,  'Z1 LINHA SEM DATA ALTA',   90, 'ListarPosEstoque', NULL,  NULL, NULL, NULL, NULL),               -- LOGA
 (740003, 740013,'Z3 GRUPO ATIVO SEM DATA',   0, 'ListarPosEstoque', now(), 90, 'ListarPosEstoque', NULL, true),   -- LOGA grupo
 (740004, 740014,'Z4 INATIVO SEM DATA ALTO',  0, 'ListarPosEstoque', now(), 90, 'ListarPosEstoque', NULL, false),  -- LOGA grupo
 (740005, 740015,'Z5 INATIVO SEM DATA ZERO',  0, 'ListarPosEstoque', now(),  0, 'ListarPosEstoque', NULL, false),  -- COMPRA 10
 (740006, NULL,  'Z6 SEED FRESCO ALTO',      90, 'cold_start_seed',  now(), NULL, NULL, NULL, NULL),               -- LOGA seed
 (740007, 740017,'Z7 GRUPO SEED FRESCO ALTO', 0, 'ListarPosEstoque', now(), 90, 'cold_start_seed', now(), true),   -- LOGA grupo seed
 (740008, NULL,  'Z8 SEED ALTO COM POSICAO', 90, 'cold_start_seed',  now(), NULL, NULL, NULL, NULL),               -- confirmado: não loga
 (740009, 740019,'Z9 GALAO SEM LINHA',        0, 'ListarPosEstoque', now(), NULL, NULL, NULL, true);               -- linha ausente não vota: COMPRA 10
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto)
 SELECT anc,'oben',nome,'Concentrados',true,'00' FROM z UNION ALL
 SELECT gal,'oben',nome||' GALAO','Concentrados',true,'00' FROM z WHERE gal IS NOT NULL;
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN',anc,nome,'Sayerlack',5,10,true,'automatica' FROM z;
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN',anc::text,anc_fis,0,anc_fonte,anc_data FROM z UNION ALL
 SELECT 'OBEN',gal::text,gal_fis,0,gal_fonte,gal_data FROM z WHERE gal_fonte IS NOT NULL;
INSERT INTO sku_status_omie (empresa, sku_codigo_omie, ativo_no_omie) SELECT 'OBEN',gal::text,gal_ativo FROM z WHERE gal IS NOT NULL;
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo)
 SELECT 'oben', md5(anc::text)::uuid, anc::text, 1, true FROM z WHERE gal IS NOT NULL UNION ALL
 SELECT 'oben', md5(anc::text)::uuid, gal::text, 4, true FROM z WHERE gal IS NOT NULL;
INSERT INTO inventory_position (omie_codigo_produto, account, saldo, cmc, synced_at) VALUES (740008,'vendas',90,50,now());
SQL
roda() { P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null; run_ciclo; }
log_total() { Pq -c "SELECT count(*) FROM reposicao_estoque_nao_confirmado_log;"; }
roda
eq "Z1 linha sem data alta não compra"         "$(conta 740001)" "0"
eq "Z1 linha sem data alta LOGA"               "$(log_motivo 740001)" "linha_retrato_fora_do_sync"
eq "Z3 galão ativo sem data LOGA o grupo"      "$(log_motivo 740003)" "grupo_membro_retrato_fora_do_sync"
eq "Z4 galão inativo sem data LOGA o grupo"    "$(log_motivo 740004)" "grupo_membro_retrato_fora_do_sync"
eq "Z5 inativo sem data e zerado não trava"    "$(qtd 740005)" "10"
eq "Z6 seed alto não compra"                   "$(conta 740006)" "0"
eq "Z6 seed alto LOGA"                         "$(log_motivo 740006)" "linha_seed_only"
eq "Z7 seed alto no grupo LOGA"                "$(log_motivo 740007)" "grupo_membro_seed_only"
eq "Z8 seed com posição não loga"              "$(log_conta 740008)" "0"
eq "Z9 galão sem linha de estoque não vota"    "$(qtd 740009)" "10"
# o marcador contra um número contado à mão, não contra o próprio log que ele conta
eq "Z marcador conta os 5 suprimidos do bloco a mais" \
  "$(Pq -c "SELECT (SELECT suprimidos_n FROM reposicao_motor_run) - (SELECT count(*) FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie NOT LIKE '74%');")" "5"
# T1: uma linha adiantada não suprime as outras. T2: o relógio do sync adiantou (todas as frescas no futuro, a velha não).
BASE_LOG="$(log_total)"
futuro() { P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = now() + INTERVAL '3 days' WHERE sku_codigo_omie='740009';" >/dev/null; roda; }
volta()  { P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = now() WHERE sku_codigo_omie='740009';" >/dev/null; }
# as OUTRAS: a própria 740009 vale como sem data e é o T6
log_com_futuro() { futuro; Pq -c "SELECT count(*) FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie <> '740009';"; volta; }
eq "T1 linha com data no futuro não suprime as outras" "$(log_com_futuro)" "$BASE_LOG"
relogio_do_sync() { P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = ultima_sincronizacao $1 INTERVAL '3 days' WHERE ultima_sincronizacao > now() - INTERVAL '20 days';" >/dev/null; }
velha_com_sync_adiantado() { relogio_do_sync +; roda; Pq -c "SELECT (SELECT count(*) FROM pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id WHERE i.sku_codigo_omie='400001' AND $G) || '/' || (SELECT count(*) FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie IN ('400001','710001'));"; relogio_do_sync -; }
eq "T2 sync adiantado: a velha não compra e as 2 logam" "$(velha_com_sync_adiantado)" "0/2"
# T3: o relógio adiantou 3 dias em TODAS as linhas, e a velha atrasou 3 dias e 18 h (cai 18 h ANTES de agora): parar em
# agora a faria parecer fresca. O 1º número é C2, que é fresco e compra: a maioria adiantada não pode suprimir todo mundo.
c2_velha_logs() { Pq -c "SELECT string_agg(n::text, '/' ORDER BY o) FROM (SELECT 1 o, count(*) n FROM pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id WHERE i.sku_codigo_omie='100002' AND $G UNION ALL SELECT 2, count(*) FROM pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id WHERE i.sku_codigo_omie='400001' AND $G UNION ALL SELECT 3, count(*) FROM reposicao_estoque_nao_confirmado_log WHERE sku_codigo_omie IN ('400001','710001')) x;"; }
guarda_datas() { P -q -c "DROP TABLE IF EXISTS t_datas; CREATE TABLE t_datas AS SELECT empresa, sku_codigo_omie, ultima_sincronizacao d FROM sku_estoque_atual;" >/dev/null; }
volta_datas()  { P -q -c "DELETE FROM sku_estoque_atual WHERE sku_codigo_omie::text LIKE '75%'; UPDATE sku_estoque_atual s SET ultima_sincronizacao = t.d FROM t_datas t WHERE t.empresa = s.empresa AND t.sku_codigo_omie = s.sku_codigo_omie;" >/dev/null; }
adianta_todas() { P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = ultima_sincronizacao + INTERVAL '3 days'; UPDATE sku_estoque_atual SET ultima_sincronizacao = now() - INTERVAL '18 hours' WHERE sku_codigo_omie::text IN ('400001','710001');" >/dev/null; }
velha_18h_atras() { guarda_datas; adianta_todas; roda; c2_velha_logs; volta_datas; }
eq "T3 todas adiantadas: a fresca compra, a velha não, e as 2 logam" "$(velha_18h_atras)" "1/0/2"
# T4: a fronteira da maioria, contada no motor. Empate para em agora (C2 compra); uma linha a mais vale o max cru (C2 fica velha).
empate() { # $1 = linhas no futuro além da metade exata das recentes
  guarda_datas
  P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = now() - INTERVAL '40 days' WHERE sku_codigo_omie::text = '740009' AND (SELECT count(*) % 2 FROM sku_estoque_atual WHERE empresa='OBEN' AND fonte_sync LIKE 'ListarPosEstoque%' AND ultima_sincronizacao > now() - INTERVAL '24 hours') = 1;" >/dev/null
  P -q -c "WITH r AS (SELECT sku_codigo_omie, row_number() OVER (ORDER BY (sku_codigo_omie::text = '100002'), sku_codigo_omie) k, count(*) OVER () n FROM sku_estoque_atual WHERE empresa='OBEN' AND fonte_sync LIKE 'ListarPosEstoque%' AND ultima_sincronizacao > now() - INTERVAL '24 hours') UPDATE sku_estoque_atual s SET ultima_sincronizacao = now() + INTERVAL '3 days' FROM r WHERE s.empresa='OBEN' AND s.sku_codigo_omie = r.sku_codigo_omie AND r.k <= r.n / 2 + $1;" >/dev/null
  roda; conta 100002; volta_datas
}
eq "T4 metade exata no futuro ainda é minoria"  "$(empate 0)" "1"
eq "T4 metade mais uma já é o relógio do sync"  "$(empate 1)" "0"
# T5: a maioria é entre as RECENTES: 500 linhas mortas não diluem um sync inteiro adiantado.
com_mortas() { guarda_datas; P -q -c "INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao) SELECT 'OBEN', (750000+k)::text, 0, 0, 'ListarPosEstoque', now() - INTERVAL '100 days' FROM generate_series(1,500) k;" >/dev/null; adianta_todas; roda; c2_velha_logs; volta_datas; }
eq "T5 linhas mortas não mudam a maioria"       "$(com_mortas)" "1/0/2"
# T6: a própria linha isolada no futuro é número de época desconhecida: não compra (zero) nem cala (alto) sem log.
data_em() { P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = now() + INTERVAL '$2' WHERE sku_codigo_omie::text='$1';" >/dev/null; }
isolada() { guarda_datas; data_em "$1" "$2"; roda; echo "$(conta "$1")/$(log_conta "$1")"; volta_datas; }
galao_futuro() { guarda_datas; data_em 740013 '3 days'; roda; log_conta 740003; volta_datas; }
eq "T6 zero com data no futuro não compra e LOGA" "$(isolada 100002 '3 days')" "0/1"
eq "T6 alto com data no futuro LOGA"              "$(isolada 740001 '3 days')" "0/1"
eq "T6 galão do grupo com data no futuro LOGA"    "$(galao_futuro)" "1"
eq "T6 dentro da folga de 1 h é fresca"           "$(isolada 100002 '30 minutes')" "1/0"
# T7: a posição de um inativo com data no futuro também não confirma (a I7 é o par fresco: não loga).
posicao_futura() { P -q -c "UPDATE inventory_position SET synced_at = now() + INTERVAL '3 days' WHERE omie_codigo_produto::text='720019';" >/dev/null; roda; log_conta 720009; P -q -c "UPDATE inventory_position SET synced_at = NULL WHERE omie_codigo_produto::text='720019';" >/dev/null; }
eq "T7 posição de inativo com data no futuro LOGA" "$(posicao_futura)" "1"
# N1: empresa sem nenhum retrato = sem referência: o gate de retrato não morde, nem pela posição sem data do inativo (I9).
log_sem_ref() { P -q -c "UPDATE sku_estoque_atual SET fonte_sync='x_'||fonte_sync WHERE fonte_sync='ListarPosEstoque';" >/dev/null; roda; log_conta 720009
  P -q -c "UPDATE sku_estoque_atual SET fonte_sync='ListarPosEstoque' WHERE fonte_sync='x_ListarPosEstoque';" >/dev/null; }
eq "N1 sem referência a posição sem data não vota" "$(log_sem_ref)" "0"
roda
eq "N1 com a referência de volta ela vota"     "$(log_conta 720009)" "1"

falsify_sem_pos() { # $1 desc | $2 programa perl (tem de casar) | $3 valor | $4 são
  perl -0pe "$SEM_POS" "$MIG" > "$RODADA/base-sab.sql"
  if ! perl -0pe "\$n = $2; END { exit(\$n == 1 ? 0 : 3) }" "$RODADA/base-sab.sql" > "$RODADA/mig-gate-sab.sql"; then
    bad "FALSIFY $1 — a sabotagem não casou"; return
  fi
  falsifica_de "$1" "$3" "$4"
}
falsify_sem_pos "gatilho-cego-ao-velho" 's/OR COALESCE\(CASE WHEN dw\.estoque_fonte/OR false AND COALESCE(CASE WHEN dw.estoque_fonte/' 'log_conta 710001' "1"
falsify_sem_pos "log-so-qtde-positiva"  's/\(sn\.qtde_sugerida > 0 OR sn\.retrato_fora_do_sync\)/(sn.qtde_sugerida > 0)/' 'log_conta 710001' "1"
falsify_sem_pos "gatilho-cego-ao-grupo" 's/ELSE ge\.grupo_retrato_fora_do_sync END,\n/ELSE false END,\n/' 'log_conta 710003' "1"
# shellcheck disable=SC2016  # $1 é o grupo capturado do perl, não variável do shell
falsify_sem_pos "loga-todo-mundo"       's/(OR COALESCE\(CASE WHEN dw\.estoque_fonte)/OR true $1/ && s/COALESCE\(b\.grupo_retrato_fora_do_sync OR b\.grupo_nao_confirmado,.*?\) AS retrato_fora_do_sync/true AS retrato_fora_do_sync/s && s/b\.linha_nao_confirmada OR b\.linha_retrato_fora_do_sync\)\) AS suprimido/true)) AS suprimido/' 'log_conta 710002' "0"
falsify_sem_pos "inativo-soma-calado"   's/OR bool_or\(COALESCE\(ssg\.ativo_no_omie, true\) = false/OR bool_or(false/' 'log_conta 720001' "1"
falsify_sem_pos "pendente-velho-calado" 's/\+ COALESCE\(sea\.estoque_pendente_entrada, 0\) \+ COALESCE\(et\.qtde, 0\) \* e\.conv <> 0/+ COALESCE(et.qtde, 0) * e.conv <> 0/' 'log_conta 720002' "1"
falsify_sem_pos "caminho-velho-calado"  's/ \+ COALESCE\(et\.qtde, 0\) \* e\.conv <> 0/ <> 0/' 'log_conta 720006' "1"
# shellcheck disable=SC2016  # $1 é o grupo capturado do perl, não variável do shell
falsify_sem_pos "inativo-fresco-vota"   's/= false\n(\s+AND \()COALESCE\(sea\.ultima_sincronizacao < v_retrato_ref - INTERVAL .24 hours., false\)/= false\n$1true/' 'log_conta 720003' "0"
falsify_sem_pos "inativo-zerado-trava"  's/\* e\.conv <> 0/* e.conv IS NOT NULL/' 'qtd 720004' "10"
falsify_sem_pos "posicao-velha-calada"  's/OR COALESCE\((?=COALESCE\(CASE WHEN inv\.synced_at)/OR COALESCE(false AND /' 'log_conta 720005' "1"
falsify_sem_pos "posicao-fresca-vota"   's/COALESCE\(CASE WHEN inv\.synced_at <= v_retrato_teto THEN inv\.synced_at END, .-infinity.::timestamptz\) < v_retrato_ref - INTERVAL .24 hours./true/' 'log_conta 720007' "0"
falsify_sem_pos "posicao-sem-data-soma" 's/COALESCE\(CASE WHEN inv\.synced_at <= v_retrato_teto THEN inv\.synced_at END, .-infinity.::timestamptz\)/inv.synced_at/' 'log_conta 720009' "1"
falsify_sem_pos "posicao-zero-trava"    's/AND inv\.saldo > GREATEST/AND inv.saldo >= GREATEST/' 'qtd 720008' "10"
# As 2 camadas do WP estimado: sem a isenção no gatilho a linha entra; só vira pedido se a 2ª camada também cair.
falsify_sem_pos "wp-estimado-acima-compra" 's/OR COALESCE\(CASE WHEN dw\.estoque_fonte = .estimado. THEN false ELSE/OR COALESCE(CASE WHEN false THEN false ELSE/ && s/AND sn\.estoque_efetivo <= sn\.ponto_pedido//' 'qtd 730001' "0"
# casos menores (2026-12-23)
falsify_sem_pos "sem-data-confirma-linha"  's/COALESCE\(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, .-infinity.::timestamptz\)(?= AS ultima_sincronizacao\n +FROM sku_estoque_atual\) sea ON sea\.empresa = sp\.empresa)/ultima_sincronizacao/' 'log_conta 740001' "1"
falsify_sem_pos "sem-data-confirma-grupo"  's/COALESCE\(CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END, .-infinity.::timestamptz\)(?= AS ultima_sincronizacao\n +FROM sku_estoque_atual\) sea ON sea\.empresa = p_empresa)/ultima_sincronizacao/' 'log_conta 740003' "1"
falsify_sem_pos "posicao-sem-data-sem-ref" 's/COALESCE\(CASE WHEN inv\.synced_at <= v_retrato_teto THEN inv\.synced_at END, .-infinity.::timestamptz\) < v_retrato_ref - INTERVAL .24 hours./(inv.synced_at IS NULL OR inv.synced_at < v_retrato_ref - INTERVAL \x2724 hours\x27)/' 'log_sem_ref' "0"
falsify_sem_pos "seed-linha-calado"        's/sea\.fonte_sync = .cold_start_seed. AND isl\.sku IS NULL, false\)\)/false, false))/' 'log_conta 740006' "1"
falsify_sem_pos "seed-grupo-calado"        's/OR COALESCE\(CASE WHEN dw\.estoque_fonte = .estimado. THEN false ELSE ge\.grupo_nao_confirmado END,/OR COALESCE(false,/' 'log_conta 740007' "1"
falsify_sem_pos "seed-fora-do-log"         's/COALESCE\(b\.linha_fonte_sync, ..\) = .cold_start_seed./false/' 'log_conta 740006' "1"
falsify_sem_pos "futuro-vira-referencia"   's/THEN now\(\) ELSE max\(ultima_sincronizacao\) END/THEN max(ultima_sincronizacao) ELSE max(ultima_sincronizacao) END/' 'log_com_futuro' "$BASE_LOG"
falsify_sem_pos "teto-sempre-em-agora"     's/AND 2 \* count\(\*\)/AND 0 * count(*)/' 'velha_18h_atras' "1/0/2"
falsify_sem_pos "futuro-descartado"        's/ELSE max\(ultima_sincronizacao\) END/ELSE max(ultima_sincronizacao) FILTER (WHERE ultima_sincronizacao <= now()) END/' 'velha_com_sync_adiantado' "0/2"
falsify_sem_pos "sem-retrato-vira-agora"   's/ELSE max\(ultima_sincronizacao\) END/ELSE COALESCE(max(ultima_sincronizacao), now()) END/' 'log_sem_ref' "0"
falsify_sem_pos "empate-vira-maioria"      's/<= count\(\*\) FILTER/< count(*) FILTER/' 'empate 0' "1"
falsify_sem_pos "mortas-diluem"            's/<= count\(\*\) FILTER \(WHERE ultima_sincronizacao > now\(\) - INTERVAL .24 hours.\)/<= count(*)/' 'com_mortas' "1/0/2"
falsify_sem_pos "futuro-confirma-linha"    's/CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END(?=, .-infinity.::timestamptz\) AS ultima_sincronizacao\n +FROM sku_estoque_atual\) sea ON sea\.empresa = sp\.empresa)/ultima_sincronizacao/' "isolada 740001 '3 days'" "0/1"
falsify_sem_pos "futuro-confirma-grupo"    's/CASE WHEN ultima_sincronizacao <= v_retrato_teto THEN ultima_sincronizacao END(?=, .-infinity.::timestamptz\) AS ultima_sincronizacao\n +FROM sku_estoque_atual\) sea ON sea\.empresa = p_empresa)/ultima_sincronizacao/' 'galao_futuro' "1"
falsify_sem_pos "futuro-confirma-posicao"  's/CASE WHEN inv\.synced_at <= v_retrato_teto THEN inv\.synced_at END/inv.synced_at/' 'posicao_futura' "1"
falsify_sem_pos "teto-sem-folga"           's/GREATEST\(v_retrato_ref, now\(\)\) \+ INTERVAL .1 hour./GREATEST(v_retrato_ref, now())/' "isolada 100002 '30 minutes'" "1/0"

# 2ª camada sozinha: com o gatilho aberto para todo mundo, quem está acima do ponto e não é suspeito continua sem comprar.
if perl -0pe "$SEM_POS"' $n = s/(OR COALESCE\(CASE WHEN dw\.estoque_fonte = .estimado. THEN false ELSE ge\.grupo_retrato_fora_do_sync END)/OR true $1/; END { exit($n == 1 ? 0 : 3) }' "$MIG" > "$RODADA/aberto.sql"; then ok "2a camada: a abertura do gatilho casou"; else bad "2a camada: a abertura do gatilho não casou"; fi
P -q -f "$RODADA/aberto.sql" >/dev/null; roda
eq "2a camada segura sozinha a linha entre ponto e máximo" "$(conta 710006)" "0"
perl -0pe '$n = s/AND sn\.estoque_efetivo <= sn\.ponto_pedido//g; END { exit($n >= 1 ? 0 : 3) }' "$RODADA/aberto.sql" > "$RODADA/aberto-sem2.sql" || bad "2a camada: a remoção não casou"
P -q -f "$RODADA/aberto-sem2.sql" >/dev/null; roda
eq "FALSIFY sem a 2a camada a mesma linha compra" "$(conta 710006)" "1"
P -q -f "$MIG" >/dev/null


# RELATIVO: o sync inteiro parado (tudo 60 d mais velho) NÃO suprime todo mundo — só quem ficou para trás DELE.
P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = ultima_sincronizacao - interval '60 days';" >/dev/null
P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null
run_ciclo
eq "R6 sync parado: C2 segue comprando"   "$(conta '100002')" "1"
eq "R6 sync parado: R1 segue suprimido"   "$(conta '400001')" "0"
falsify_sem_pos "relogio-absoluto" \
  's/ELSE max\(ultima_sincronizacao\) END/ELSE now() END/' \
  'conta 100002' "1"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
