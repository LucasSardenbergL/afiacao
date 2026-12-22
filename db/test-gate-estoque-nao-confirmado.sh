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
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"   # dir ÚNICO desta rodada (o trap apaga): temporário mora aqui, nunca em /tmp/<nome-fixo>
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/db/embalagem-motor-rpc.sql"   # fixture VIVA: galão + gate estoque-não-confirmado

[ -x "$PGBIN/initdb" ] || { echo "postgresql@${PGVER} ausente"; exit 1; }
CELLAR="$(brew --prefix "postgresql@${PGVER}")"
cp -Rn "$CELLAR"/share/postgresql/. "/opt/homebrew/share/postgresql@${PGVER}/" 2>/dev/null || true
mkdir -p "/opt/homebrew/lib/postgresql@${PGVER}"
cp -Rn "$CELLAR"/lib/postgresql/. "/opt/homebrew/lib/postgresql@${PGVER}/" 2>/dev/null || true
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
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
CREATE TABLE public.sales_orders (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), items jsonb NOT NULL DEFAULT '[]'::jsonb,
  status text NOT NULL DEFAULT 'rascunho', account text NOT NULL DEFAULT 'oben', hash_payload text, omie_numero_pedido text,
  omie_reconciliado_em timestamptz, deleted_at timestamptz);
CREATE TABLE public.omie_products (omie_codigo_produto bigint, account text, descricao text, familia text, ativo boolean, tipo_produto text, metadata jsonb DEFAULT '{}');
CREATE TABLE public.sku_grupo_producao (empresa text, sku_codigo_omie text, grupo_codigo text);
CREATE TABLE public.sku_leadtime_history (empresa text, sku_codigo_omie text, quantidade_recebida numeric, valor_total numeric);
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
falsify() { # $1 desc | $2 sed-expr | $3 SQL-valor (eval) | $4 valor_são (deve MUDAR após sabotar)
  sed "$2" "$MIG" > "$RODADA/mig-gate-sab.sql"
  P -q -f "$RODADA/mig-gate-sab.sql" >/dev/null
  P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null
  run_ciclo
  local got; got="$(eval "$3")"
  if [ "$got" != "$4" ]; then ok "FALSIFY $1 (são=$4 → furado=$got)"; else bad "FALSIFY $1 — assert SEM DENTE (seguiu $4)"; fi
  P -q -f "$MIG" >/dev/null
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
 (400007,'oben','R7 DATA NULL','Concentrados',true,'00');        -- sem data, confirmado, sem grupo → COMPRA (nunca some calado)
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
eq "R7 data NULL compra (suprimido nunca NULL)" "$(conta '400007')" "1"
eq "R7 data NULL não logou"         "$(log_conta '400007')" "0"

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
# sem o COALESCE da linha, data NULL deixa o suprimido NULL: nem compra nem loga (some calado) — revisão independente P3
falsify "data-null-some" \
  "s/COALESCE(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours', false) AS linha_retrato_fora_do_sync/(sea.ultima_sincronizacao < v_retrato_ref - INTERVAL '24 hours') AS linha_retrato_fora_do_sync/" \
  'conta 400007' "1"
falsify "inativo-vota-retrato" \
  's/AND COALESCE(ssg.ativo_no_omie, true) = true)\( *AS grupo_retrato_fora_do_sync\)/)\1/' \
  'conta 600001' "1"

# RELATIVO: o sync inteiro parado (tudo 60 d mais velho) NÃO suprime todo mundo — só quem ficou para trás DELE.
P -q -c "UPDATE sku_estoque_atual SET ultima_sincronizacao = ultima_sincronizacao - interval '60 days';" >/dev/null
P -q -c "TRUNCATE reposicao_estoque_nao_confirmado_log, reposicao_motor_run;" >/dev/null
run_ciclo
eq "R6 sync parado: C2 segue comprando"   "$(conta '100002')" "1"
eq "R6 sync parado: R1 segue suprimido"   "$(conta '400001')" "0"
falsify "relogio-absoluto" \
  's/SELECT max(ultima_sincronizacao) INTO v_retrato_ref/SELECT now() INTO v_retrato_ref/' \
  'conta 100002' "1"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
