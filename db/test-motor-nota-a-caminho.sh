#!/usr/bin/env bash
# Prova PG17 — o motor conta como "a caminho" a nota emitida e não recebida, comprada SEM pedido no Omie (money-path).
# Migrations: 20261225220000_reposicao_motor_conta_nota_a_caminho.sql e 20261226010000_reposicao_motor_nota_recebida_nao_conta.sql
# Rodar: bash db/test-motor-nota-a-caminho.sh > /tmp/t.log 2>&1; echo "exit=$?"   (LOCALE_TEST=pt_BR.UTF-8 no outro)
# Aplica a função REAL (db/embalagem-motor-rpc.sql), executa e FALSIFICA. Cada sabotagem exige, na mesma invocação, o
# alvo mudado para o valor EXATO previsto e o controle N0 intacto.
# Régua: ponto 10, máximo 14, estoque próprio 0 → sem nada a caminho compra 14.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGVER=17
PGBIN="/opt/homebrew/opt/postgresql@${PGVER}/bin"
PORT="${PGPORT_TEST:-5498}"
SLUG="nota-a-caminho"
LOC="${LOCALE_TEST:-C}"   # rodar nos dois: LOCALE_TEST=C e LOCALE_TEST=pt_BR.UTF-8
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"   # dir ÚNICO desta rodada (o trap apaga): temporário mora aqui, nunca em /tmp/<nome-fixo>
export LC_ALL="$LOC" LANG="$LOC"
MIG="$REPO_ROOT/db/embalagem-motor-rpc.sql"   # fixture VIVA (= migration, pelo guard de paridade)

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
CREATE TABLE public.sku_leadtime_history (empresa text, tracking_id uuid, sku_codigo_omie bigint, quantidade_pedida numeric, quantidade_recebida numeric, valor_total numeric);
CREATE TYPE public.status_pedido_compra AS ENUM ('CRIADO','FATURADO','EM_TRANSPORTE','RECEBIDO','DIVERGENCIA','CANCELADO');
CREATE TYPE public.empresa_reposicao AS ENUM ('OBEN','COLACOR');
CREATE TABLE public.purchase_orders_tracking (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), empresa public.empresa_reposicao, numero_pedido text,
  status public.status_pedido_compra, nfe_chave_acesso text, t2_data_faturamento timestamptz, t4_data_recebimento timestamptz);
-- [#1366] A CTE preco_medio do motor passou a ler a fonte deduplicada por NFe. Stub 1:1 sobre a tabela acima:
-- o assunto DESTE harness é o gate de estoque-não-confirmado, não o dedup (esse é provado com a view REAL em
-- db/test-preco-medio-leadtime-efetivo.sh), e os seeds daqui não têm NFe duplicada — 1:1 é fiel para eles.
-- Sem este stub a função dá 'relation does not exist' em RUNTIME: o CREATE OR REPLACE passa (late-bound).
CREATE VIEW public.v_sku_leadtime_efetivo AS
  SELECT empresa, sku_codigo_omie::text AS sku_codigo_omie, quantidade_recebida, valor_total FROM public.sku_leadtime_history;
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
INSERT INTO fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido, valor_maximo_mensal, delta_max_perc)
 VALUES ('OBEN','Fornecedor',interval '10 hours',NULL,NULL);
CREATE TEMP TABLE c (sku bigint, nome text, pend numeric, sinc interval);
INSERT INTO c VALUES
 (810000,'N0 SEM NOTA',0,'0'),(810001,'N1 NOTA SEM PC',0,'0'),(810002,'N2 NOTA SEGURA O GATILHO',0,'0'),
 (810003,'N3 NOTA COM PC',0,'0'),(810004,'N4 MESMA CHAVE COM PC',0,'0'),(810005,'N5 JA NO PENDENTE',6,'0'),
 (810006,'N6 PASSA DO PENDENTE',4,'0'),(810007,'N7 JA NO PEDIDO DO APP',0,'0'),(810008,'N8 RECEBIDA',0,'0'),
 (810009,'N9 RECEBIDA APOS O RETRATO',0,'2 hours'),(810010,'N10 VELHA 32D',0,'0'),(810011,'N11 DE 29D',0,'0'),
 (810012,'N12 CANCELADA',0,'0'),(810013,'N13 SEM QUANTIDADE',0,'0'),(810014,'N14 DUAS NOTAS',0,'0'),
 (810015,'N15 MESMA CHAVE 2X',0,'0'),(810016,'N16 OUTRA EMPRESA',0,'0'),(810017,'N17 EM GRUPO',0,'0'),
 (810018,'N18 UNIDADE DO ESTOQUE',0,'0'),(810019,'N19 SEM STATUS',0,'0'),
 (810020,'N20 CHAVE 2X UMA RECEBIDA',0,'0'),(810021,'N21 CHAVE 2X RECEBIDA APOS RETRATO',0,'2 hours'),
 (810022,'N22 DIVERGENCIA',0,'0');
INSERT INTO omie_products (omie_codigo_produto, account, descricao, familia, ativo, tipo_produto) SELECT sku,'oben',nome,'Abrasivos',true,'00' FROM c;
INSERT INTO sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 SELECT 'OBEN',sku,nome,'Fornecedor',10,14,true,'automatica' FROM c;
INSERT INTO sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 SELECT 'OBEN',sku::text,0,pend,'ListarPosEstoque',now()-sinc FROM c;
CREATE TEMP TABLE n (sku bigint, emp text, pc text, st text, chave text, dias int, receb interval, q numeric, qnota numeric);
INSERT INTO n VALUES
 (810001,'OBEN',NULL,'FATURADO','k1',3,NULL,8,8),
 (810002,'OBEN',NULL,'FATURADO','k2',3,NULL,11,11),
 (810003,'OBEN','77','CRIADO','k3',3,NULL,8,8),
 (810004,'OBEN',NULL,'FATURADO','k4',3,NULL,8,8),(810004,'OBEN','78','CRIADO','k4',3,NULL,8,8),
 (810005,'OBEN',NULL,'FATURADO','k5',3,NULL,6,6),
 (810006,'OBEN',NULL,'FATURADO','k6',3,NULL,6,6),
 (810007,'OBEN',NULL,'FATURADO','k7',3,NULL,6,6),
 (810008,'OBEN',NULL,'RECEBIDO','k8',9,'1 day',8,8),
 (810009,'OBEN',NULL,'RECEBIDO','k9',9,'1 hour',8,8),
 (810010,'OBEN',NULL,'FATURADO','k10',32,NULL,8,8),
 (810011,'OBEN',NULL,'FATURADO','k11',29,NULL,8,8),
 (810012,'OBEN',NULL,'CANCELADO','k12',3,NULL,8,8),
 (810013,'OBEN',NULL,'FATURADO','k13',3,NULL,NULL,8),
 (810014,'OBEN',NULL,'FATURADO','k14a',3,NULL,3,3),(810014,'OBEN',NULL,'FATURADO','k14b',4,NULL,5,5),
 (810015,'OBEN',NULL,'FATURADO','k15',3,NULL,5,5),(810015,'OBEN',NULL,'FATURADO','k15',3,NULL,5,5),
 (810016,'COLACOR',NULL,'FATURADO','k16',3,NULL,8,8),
 (810017,'OBEN',NULL,'FATURADO','k17',3,NULL,8,8),
 (810018,'OBEN',NULL,'FATURADO','k18',3,NULL,4,80),
 (810019,'OBEN',NULL,NULL,'k19',3,NULL,8,8),
 (810020,'OBEN',NULL,'RECEBIDO','k20',9,'1 day',8,8),(810020,'OBEN',NULL,'FATURADO','k20',9,NULL,8,8),
 (810021,'OBEN',NULL,'RECEBIDO','k21',9,'1 hour',8,8),(810021,'OBEN',NULL,'FATURADO','k21',9,NULL,8,8),
 (810022,'OBEN',NULL,'DIVERGENCIA','k22',3,NULL,8,8);
ALTER TABLE n ADD COLUMN id uuid DEFAULT gen_random_uuid();
INSERT INTO purchase_orders_tracking (id, empresa, numero_pedido, status, nfe_chave_acesso, t2_data_faturamento, t4_data_recebimento)
 SELECT id, emp::public.empresa_reposicao, pc, st::public.status_pedido_compra, chave, CURRENT_DATE - dias, now() - receb FROM n;
INSERT INTO sku_leadtime_history (empresa, tracking_id, sku_codigo_omie, quantidade_pedida, quantidade_recebida, valor_total) SELECT emp, id, sku, qnota, q, 100 FROM n;
INSERT INTO pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo) VALUES (9001,'OBEN','Fornecedor',CURRENT_DATE-1,'disparado','normal');
INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_final) VALUES (9001,'810007',5);
INSERT INTO sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, fator_para_base, ativo) VALUES
 ('oben','a7a7a7a7-0000-0000-0000-000000000017','810017',1,true);
SQL
run_ciclo() { Pq -c "SELECT 1 FROM gerar_pedidos_sugeridos_ciclo('OBEN', CURRENT_DATE);" >/dev/null; }
J="pedido_compra_item i JOIN pedido_compra_sugerido s ON s.id=i.pedido_id AND s.status='pendente_aprovacao'"
qtd()    { Pq -c "SELECT COALESCE(sum(i.qtde_final),0)::int FROM $J WHERE i.sku_codigo_omie='$1';"; }
rastro() { Pq -c "SELECT i.estoque_a_caminho::int||'/'||i.estoque_atual::int FROM $J WHERE i.sku_codigo_omie='$1';"; }

echo "── a regra ──"
run_ciclo
eq "N0 sem nota"                        "$(qtd 810000)" "14"
eq "N1 desconta a nota"                 "$(qtd 810001)" "6"
eq "N1 aparece no a caminho do item"    "$(rastro 810001)" "8/8"
eq "N2 nota segura o gatilho"           "$(qtd 810002)" "0"
eq "N3 nota com PC nao entra aqui"      "$(qtd 810003)" "14"
eq "N4 mesma chave com PC nao entra"    "$(qtd 810004)" "14"
eq "N5 ja no pendente: nao soma"        "$(qtd 810005)" "8"
eq "N6 so o que passa do pendente"      "$(qtd 810006)" "8"
eq "N7 so o que passa do pedido do app" "$(qtd 810007)" "8"
eq "N8 recebida sai da conta"           "$(qtd 810008)" "14"
eq "N9 recebida depois do retrato"      "$(qtd 810009)" "6"
eq "N10 velha nao segura"               "$(qtd 810010)" "14"
eq "N11 de 29 dias conta"               "$(qtd 810011)" "6"
eq "N12 cancelada nao conta"            "$(qtd 810012)" "14"
eq "N13 sem quantidade nao fabrica"     "$(qtd 810013)" "14"
eq "N14 duas notas somam"               "$(qtd 810014)" "6"
eq "N15 mesma nota 2x conta 1x"         "$(qtd 810015)" "9"
eq "N16 outra empresa nao conta"        "$(qtd 810016)" "14"
eq "N17 em grupo: a conta de antes"     "$(qtd 810017)" "14"
eq "N18 unidade do estoque, nao da nota" "$(qtd 810018)" "10"
eq "N19 sem status conta"               "$(qtd 810019)" "6"
eq "N20 chave ja recebida: a parada sai" "$(qtd 810020)" "14"
eq "N21 chave recebida apos o retrato"   "$(qtd 810021)" "6"
eq "N22 divergencia segue viva"          "$(qtd 810022)" "6"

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
  local got ctl; got="$(qtd "$4")"; ctl="$(qtd 810000)"
  if [ "$got" = "$5" ] && [ "$ctl" = "14" ]; then ok "FALSIFY $1 ($4 → $got; controle 14)"
  else bad "FALSIFY $1 — alvo $4 deu $got (previsto $5), controle $ctl"; fi
  P -q -f "$MIG" >/dev/null 2>&1
}
NA=' + COALESCE(na.qtde, 0)'
falsify "sem-a-nota"        "$NA" "" 810001 14
falsify "gatilho-sem-nota"  "$NA" "" 810002 14
falsify "com-PC-conta"      "AND po.numero_pedido IS NULL" "" 810003 6 "AND (pc.numero_pedido IS NOT NULL OR pc.t4_data_recebimento <= sen.ultima_sincronizacao)" "AND false"
falsify "mesma-chave-conta" "pc.numero_pedido IS NOT NULL OR " "" 810004 6
falsify "chave-recebida-conta" " OR pc.t4_data_recebimento <= sen.ultima_sincronizacao" "" 810020 6
falsify "ignora-o-retrato-da-chave" "OR pc.t4_data_recebimento <= sen.ultima_sincronizacao" "OR pc.t4_data_recebimento IS NOT NULL" 810021 14
falsify "soma-o-pendente"   " - COALESCE(MAX(n.pendente), 0)" "" 810005 0
falsify "soma-o-app"        " - COALESCE(MAX(etn.qtde), 0)" "" 810007 0
falsify "recebida-conta"    "AND (po.t4_data_recebimento IS NULL OR po.t4_data_recebimento > sen.ultima_sincronizacao)" "" 810008 6 " OR pc.t4_data_recebimento <= sen.ultima_sincronizacao" ""
falsify "ignora-o-retrato"  "OR po.t4_data_recebimento > sen.ultima_sincronizacao" "" 810009 14
falsify "sem-limite"        "p_data_ciclo - 30" "p_data_ciclo - 45" 810010 6
falsify "limite-curto"      "p_data_ciclo - 30" "p_data_ciclo - 20" 810011 14
falsify "cancelada-conta"   "AND po.status::text IS DISTINCT FROM 'CANCELADO'" "" 810012 6
falsify "status-null-blind" "po.status::text IS DISTINCT FROM 'CANCELADO'" "po.status::text <> 'CANCELADO'" 810019 14
falsify "nota-dobrada"      "COALESCE(po.nfe_chave_acesso, po.id::text) AS nota" "po.id::text AS nota" 810015 4
falsify "outra-empresa"     "WHERE po.empresa::text = p_empresa" "WHERE true" 810016 6
# N17 (grupo) sem sabotagem de propósito: o a caminho do GRUPO já vence o próprio no COALESCE; a condição do JOIN é a
# 2ª camada e tirá-la não muda número nenhum. Quem a guarda é a POS-NC2.
falsify "unidade-da-nota"   "MAX(h.quantidade_recebida) AS q" "MAX(h.quantidade_pedida) AS q" 810018 0

echo "── a PÓS recusa a função sem a regra ──"
sed 's/ + COALESCE(na.qtde, 0)//' "$MIG" > "$RODADA/pos.sql"
if P -q -f "$RODADA/pos.sql" > "$RODADA/pos.log" 2>&1; then bad "POS aceitou motor sem a nota"
elif grep -q "POS-NC1 FALHOU" "$RODADA/pos.log"; then ok "POS-NC1 recusa o motor sem a nota"
else bad "POS falhou por outro motivo"; fi
sed 's/ea\.grupo_id IS NULL AND na\.qtde > 0   --/na.qtde > 0   --/' "$MIG" > "$RODADA/pos2.sql"
if P -q -f "$RODADA/pos2.sql" > "$RODADA/pos2.log" 2>&1; then bad "POS aceitou motor sem a trava do grupo"
elif grep -q "POS-NC2 FALHOU" "$RODADA/pos2.log"; then ok "POS-NC2 recusa o motor sem a trava do grupo"
else bad "POS-NC2 falhou por outro motivo"; fi

echo "═══ $PASS ok · $FAIL falha(s) · locale $LOC ═══"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 43 ]
