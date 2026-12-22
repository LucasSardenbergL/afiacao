#!/usr/bin/env bash
# test-recebimento-1-5-c2b-i-coordenacao.sh — prova EXECUTADA do PR 1.5-C2b-i do Recebimento
# (db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com o recebimento como na PROD (psql-ro 2026-12-21): ledger com as constraints e a policy
# vivas, o resolvedor de conversão, o importador, o claim, a C1, a REC27 e a intenção antiga VIVOS
# (db/fixtures/recebimento-c2b-i-prod-20261221.sql), a guarda do 1.3 e o DEFAULT ACL da prod. NFs nascem pelo
# importador real com a conversão real. Aplica o arquivo REAL 2× e prova:
#   · E — época: sobe na reserva e no claim; incremento/intenção com época velha recusam; guarda e salto;
#   · L — ledger: CHECK de prova, guarda de INSERT, unicidade da resolução, imutabilidade, TRUNCATE, cascata;
#   · I — intenção: prova quantitativa integral, identidade, status, folga, RCB19/20/22, antiga RCB24, atômica;
#   · D — decisão: autorização × não envio nas duas ordens, repetição, pendência fechada, imutável, retomada;
#   · K — conversão em 2 sessões nas duas ordens (SHARE lock);
#   · N — encerramento manual: pré-condições, efeito sem fabricar nem apagar, ACL, RCB21 depois, C1 o vê;
#   · T — trégua: idempotência, outra chamada, liberação, REDUNDANT, vencido, canonização, 2 sessões, ACL;
#   · F — premissa fiscal (RCB18) e reparo do importador (NFE05 / legítimo);
#   · R — RLS do ledger por armazém; · G — ACL das RPCs; · P — PRE aborta (corpo vivo, intenção legada,
#     policy alheia, pendência duplicada).
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no assert
# específico, com a suíte tendo TERMINADO (vermelho por infra não conta).
# --imprimir-md5: aplica com o PÓS de md5 desligado e imprime `<nome> <md5(prosrc)>` dos corpos (manutenção).
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8 (o initdb segue o LC_ALL).
# Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql"
FIX_PROD="$REPO_ROOT/db/fixtures/recebimento-c2b-i-prod-20261221.sql"
FIX_GUARDA="$REPO_ROOT/db/fixtures/nfe-conferencia-guarda-nf-prod-20261220.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
[ "${1:-}" = "--imprimir-md5" ] && MODO=md5
export PGVER=17
PORT="${PGPORT_TEST:-5498}"
SLUG="recebimento-1-5-c2b-i"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
for f in "$SQL_REAL" "$FIX_PROD" "$FIX_GUARDA"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LC_ALL" >/dev/null 2>&1 || { echo "INFRA: initdb no locale $LC_ALL"; exit 3; }
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
echo "locale: $LC_ALL"

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }
# Como a edge: service_role, numa transação.
S()  { Pq -c "BEGIN" -c "SET LOCAL ROLE service_role" -c "$1" -c "COMMIT" 2>&1 | grep -vxE 'BEGIN|COMMIT|SET' || true; }

# ── a prod (psql-ro 2026-12-21) ──
cat > "$WORK/prereq.sql" <<'SQL'
DO $$ BEGIN CREATE ROLE sandbox_exec_fzvklzpomgnyikkfkzai; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role, sandbox_exec_fzvklzpomgnyikkfkzai;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
-- Default ACL de TABELA da prod (pg_default_acl 2026-12-22): sandbox_exec* = ar, claude_ro = r.
-- Sem isto o PG17 ficou verde e o ensaio em prod barrou na postcondição de tabela privada.
DO $$ BEGIN CREATE ROLE sandbox_exec; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE claude_ro BYPASSRLS; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT ON TABLES TO sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO claude_ro;
ALTER ROLE service_role BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
-- Staff qualquer (o RISCO do P0.3: a policy antiga deixava todo staff ler o ledger de todo armazém).
CREATE FUNCTION public.has_role(uuid, public.app_role) RETURNS boolean LANGUAGE sql AS $f$ SELECT true $f$;
-- Vínculo de armazém fora do escopo: GUC de teste ('master' ou lista de warehouse_id).
CREATE FUNCTION public.recebimento_pode_armazem(p_wh uuid) RETURNS boolean LANGUAGE sql STABLE AS $f$
  SELECT coalesce(current_setting('teste.armazens', true), '') = 'master'
      OR p_wh::text = ANY (string_to_array(coalesce(current_setting('teste.armazens', true), ''), ',')) $f$;
CREATE TABLE public.warehouses (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text NOT NULL);
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  numero_nfe varchar NOT NULL, serie_nfe varchar,
  chave_acesso varchar NOT NULL UNIQUE,
  cnpj_emitente varchar NOT NULL, razao_social_emitente text, data_emissao date, valor_total numeric,
  xml_completo text, status varchar NOT NULL DEFAULT 'pendente', omie_nfe_id bigint, omie_id_receb bigint,
  conferente_id uuid, conferido_at timestamptz, efetivado_at timestamptz, observacoes text,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
  alterar_recebimento_ok boolean NOT NULL DEFAULT false, alterar_etapa_ok boolean NOT NULL DEFAULT false,
  concluir_recebimento_ok boolean NOT NULL DEFAULT false, cte_ok boolean NOT NULL DEFAULT false,
  efetivacao_erro text, efetivacao_tentativas integer NOT NULL DEFAULT 0, efetivacao_lock_at timestamptz,
  origem text, reparada_origem text, reparada_em timestamptz
);
CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos (warehouse_id, omie_id_receb) WHERE omie_id_receb IS NOT NULL;
CREATE TABLE public.nfe_recebimento_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  sequencia integer NOT NULL, codigo_produto varchar, descricao text NOT NULL, ncm varchar, ean varchar,
  unidade_nfe varchar NOT NULL, quantidade_nfe numeric NOT NULL, valor_unitario numeric, valor_total numeric,
  unidade_estoque varchar, quantidade_convertida numeric, quantidade_conferida integer NOT NULL DEFAULT 0,
  quantidade_esperada integer, status_item varchar NOT NULL DEFAULT 'pendente', observacao_divergencia text,
  produto_omie_id bigint, created_at timestamptz NOT NULL DEFAULT now(),
  conversao_status text, conversao_id uuid, conversao_evidencia jsonb
);
CREATE TABLE public.nfe_importacao_falhas (
  chave_acesso varchar PRIMARY KEY, warehouse_id uuid, omie_id_receb bigint, origem text NOT NULL,
  sqlstate text, erro text NOT NULL, tentativas integer NOT NULL DEFAULT 1,
  primeira_em timestamptz NOT NULL DEFAULT now(), ultima_em timestamptz NOT NULL DEFAULT now()
);
-- Ledger como na prod (constraints, índices, RLS e policy de 2026-12-21).
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL DEFAULT 1, operacao text NOT NULL,
  item_id uuid REFERENCES public.nfe_recebimento_itens(id) ON DELETE SET NULL,
  sucesso boolean, erro text, omie_status text, created_at timestamptz NOT NULL DEFAULT now(),
  fase text NOT NULL DEFAULT 'resultado', detalhe jsonb, execucao_id uuid, executado_por uuid, versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
CREATE INDEX idx_nfe_efetivacao_tentativas_nfe ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, created_at DESC);
CREATE UNIQUE INDEX uq_nfe_concluir_intencao ON public.nfe_efetivacao_tentativas (nfe_recebimento_id) WHERE operacao = 'concluir_recebimento' AND fase = 'intencao';
ALTER TABLE public.nfe_efetivacao_tentativas ENABLE ROW LEVEL SECURITY;
CREATE POLICY staff_select_nfe_efetivacao_tentativas ON public.nfe_efetivacao_tentativas FOR SELECT TO authenticated
  USING ((SELECT has_role(auth.uid(), 'employee'::app_role)) OR (SELECT has_role(auth.uid(), 'master'::app_role)));
ALTER TABLE public.nfe_recebimentos ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION public.nfe_conferencia_desfecho(uuid) RETURNS text LANGUAGE sql AS $f$ SELECT 'conferido' $f$;
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN NEW.updated_at := now(); RETURN NEW; END $f$;
INSERT INTO public.warehouses (id, code) VALUES
  ('00000000-0000-0000-0000-0000000000b1', 'OB'), ('00000000-0000-0000-0000-0000000000b2', 'CC');
SQL

CHP="111111111111111111111111111111111111111111"
OB="00000000-0000-0000-0000-0000000000b1"; CC="00000000-0000-0000-0000-0000000000b2"
nf() { echo "(SELECT id FROM nfe_recebimentos WHERE chave_acesso = '${CHP}0$1')"; }
A1="$(nf 1)"; A2="$(nf 2)"; A3="$(nf 3)"; A4="$(nf 4)"; A5="$(nf 5)"; A6="$(nf 6)"; A7="$(nf 7)"
ex() { echo "00000000-0000-0000-0000-0000000000e$1"; }
MARCA="[o Omie já mostrou esta NF recebida]"
item() { # seq produto unidade qnf qomie
  echo "jsonb_build_object('sequencia', $1, 'codigo_produto', 'P$2', 'descricao', 'item $2', 'unidade_nfe', '$3', 'quantidade_nfe', $4, 'produto_omie_id', $2, 'evidencia_omie', jsonb_build_object('unidade_nfe', '$3', 'unidade_estoque', 'UN', 'quantidade_recebida', $5, 'ignorar_item', 'N', 'nao_movimenta', 'N'))"
}
cabec() { # id-final armazém receb [cnpj] [emissão]
  echo "jsonb_build_object('chave_acesso', '${CHP}0$1', 'warehouse_id', '$2', 'numero_nfe', '90$1', 'cnpj_emitente', '${4:-12.345.678/0001-90}', 'data_emissao', '${5:-2026-12-01}', 'omie_id_receb', $3)"
}
# NFs pelo importador real (conversão real): CX→UN fator 0,5 nos produtos 501/601/602; 502 mesma unidade.
cat > "$WORK/prereq2.sql" <<SQL
CREATE TRIGGER trg_nfe_conferencia_guarda_nf BEFORE INSERT OR DELETE OR UPDATE ON public.nfe_recebimentos FOR EACH ROW EXECUTE FUNCTION nfe_conferencia_guarda_nf();
CREATE TRIGGER update_nfe_recebimentos_updated_at BEFORE UPDATE ON public.nfe_recebimentos FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
INSERT INTO public.produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem)
  SELECT 'OB', p, '12345678000190', 'CX', 'UN', 0.5, '2026-01-01', 'manual' FROM unnest(ARRAY[501, 601, 602]) AS p;
SELECT importar_nfe_recebimento($(cabec 1 "$OB" 9001), jsonb_build_array($(item 1 501 CX 2 4), $(item 2 502 UN 3 3)), 'sync');
SELECT importar_nfe_recebimento($(cabec 2 "$OB" 9002), jsonb_build_array($(item 1 601 CX 2 4), $(item 2 502 UN 3 3)), 'sync');
SELECT importar_nfe_recebimento($(cabec 3 "$OB" 9003), jsonb_build_array($(item 1 502 UN 5 5)), 'sync');
SELECT importar_nfe_recebimento($(cabec 4 "$CC" 9004), jsonb_build_array($(item 1 502 UN 1 1)), 'sync');
SELECT importar_nfe_recebimento($(cabec 6 "$OB" 9006), jsonb_build_array($(item 1 602 CX 2 4)), 'sync');
SELECT importar_nfe_recebimento($(cabec 7 "$OB" 9007), jsonb_build_array($(item 1 502 UN 1 1)), 'sync');
-- A5: pendente sem itens (status que não escreve). A8: cabeçalho sem itens, reparável.
INSERT INTO public.nfe_recebimentos (warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, data_emissao, omie_id_receb) VALUES
  ('$OB', '905', '${CHP}05', '12.345.678/0001-90', '2026-12-01', 9005),
  ('$OB', '908', '${CHP}08', '12.345.678/0001-90', '2026-12-01', NULL);
-- Conferência finalizada (A1, A2, A3, A4, A6): o que a tela grava.
UPDATE public.nfe_recebimento_itens SET status_item = 'conferido', quantidade_conferida = quantidade_esperada
 WHERE nfe_recebimento_id IN ($A1, $A2, $A3, $A4, $A6);
UPDATE public.nfe_recebimentos SET status = 'conferido' WHERE id IN ($A1, $A2, $A3, $A4, $A6);
SQL

base_db() {
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -f "$FIX_PROD" >/dev/null
  P -q -f "$FIX_GUARDA" >/dev/null
  P -q -f "$WORK/prereq2.sql" >/dev/null
}

if [ "$MODO" = md5 ]; then
  base_db
  sed "s/    IF v_md5 IS DISTINCT FROM r.md5 THEN/    IF false THEN/" "$SQL_REAL" > "$WORK/sem-md5.sql"
  P -q -1 -f "$WORK/sem-md5.sql" >/dev/null
  # Uma linha por entrada da lista de md5: "<assinatura> <escrito no arquivo> <md5 do corpo aplicado>".
  grep -oE "^      \('public\.[^']+', '(@MD5:[a-z_]+@|[0-9a-f]{32})'\)" "$SQL_REAL" | sort -u | while read -r linha; do
    sig="$(printf '%s' "$linha" | sed -E "s/^ *\('([^']+)'.*/\1/")"; escrito="$(printf '%s' "$linha" | sed -E "s/.*', '([^']+)'\)$/\1/")"
    echo "$sig $escrito $(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('$sig')")"
  done | sort -u
  exit 0
fi

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
espera_sqlstate() { # <id> <sqlstate> <sql>
  local out
  out="$(P -tA -c "DO \$t\$ BEGIN $3; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'pegou-o-esperado: %', SQLERRM; END \$t\$" 2>&1 || true)"
  printf '%s' "$out" > "$WORK/ultimo-erro.txt"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $2)";; *) bad "$1" "esperava SQLSTATE $2: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-220)";; esac
}
LK() { echo "(SELECT efetivacao_lock_at FROM nfe_recebimentos WHERE id = $1)"; }
EP() { echo "(SELECT efetivacao_epoca FROM nfe_recebimentos WHERE id = $1)"; }
res()   { Pq -c "SELECT reservar_efetivacao_nfe($1, now(), now())"; }
solta() { P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = $1" >/dev/null; }
ITS() { # nf [local]
  echo "(SELECT jsonb_agg(jsonb_build_object('nSequencia', i.sequencia, 'nIdProduto', i.produto_omie_id, 'nQtdeRecebida', i.quantidade_esperada, 'unidade_estoque', i.unidade_estoque, 'conversao_status', i.conversao_status, 'unidade_nfe', i.unidade_nfe, 'quantidade_nfe', i.quantidade_nfe, 'codigo_local_estoque', ${2:-777}) ORDER BY i.sequencia) FROM nfe_recebimento_itens i WHERE i.nfe_recebimento_id = $1)"
}
DET() { # n(1..8) metodo [itens-sql] [conta] [receb]
  echo "jsonb_build_object('metodo', '$2', 'conta', '${4:-OB}', 'nIdReceb', ${5:-900$1}, 'chave', '${CHP}0$1', 'itens', ${3:-$(ITS "$(nf "$1")")})"
}
INT() { # n exec operação detalhe [lock] [época]
  echo "registrar_intencao_escrita_nfe($(nf "$1"), ${5:-$(LK "$(nf "$1")")}, ${6:-$(EP "$(nf "$1")")}, '$2'::uuid, 1, '$3', $4, NULL, 'teste')"
}
AR=AlterarRecebimento; CR=ConcluirRecebimento
pend() { # nf exec — pendência da execução (como a edge v2.5: execução e época na coluna e no JSON)
  S "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) SELECT id, 'consulta_pendente', true, 'resultado', jsonb_strip_nulls(jsonb_build_object('execucao', '$2', 'epoca', nullif(efetivacao_epoca, 0))), '$2', nullif(efetivacao_epoca, 0) FROM nfe_recebimentos WHERE id = $1" >/dev/null
}
resol() { echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($1, 'consulta_resolvida', true, 'resultado', jsonb_build_object('execucao', '$2', 'epoca', $(EP "$1")), '$2', $(EP "$1"))"; }
AUT() { echo "autorizar_envio_concluir_nfe($(nf "$1"), $(LK "$(nf "$1")"), $(EP "$(nf "$1")"), '$2'::uuid, '$3'::uuid)"; }
NAO() { echo "registrar_concluir_nao_enviado_nfe($(nf "$1"), $(LK "$(nf "$1")"), $(EP "$(nf "$1")"), '$2'::uuid, 1, '$3'::uuid, 'portão de frescor', NULL, 'teste')"; }
ENC() { echo "recebimento_encerrar_retomada_nfe($(nf "$1"), '${2:-Omie sem recebimento depois de 2 dias, conferido com o fornecedor}', '00000000-0000-0000-0000-0000000000f0'::uuid)"; }
TR()  { echo "omie_tregua_reservar('${5:-OB}', '${1:-ConsultarRecebimento}', $2, '$3'::uuid, '$4'::uuid)"; }
TL()  { echo "omie_tregua_liberar('OB', 'ConsultarRecebimento', $1, '$2'::uuid, '$3'::uuid, $4, $5)"; }
tr_r() { Pq -c "SELECT (r->>'ok') || ':' || ((r->>'espera_ms')::bigint BETWEEN $2 AND $3) FROM (SELECT $1 AS r) s"; }
SEM_TRG="ALTER TABLE nfe_efetivacao_tentativas DISABLE TRIGGER trg_nfe_efetivacao_guarda_intencao"
COM_TRG="ALTER TABLE nfe_efetivacao_tentativas ENABLE TRIGGER trg_nfe_efetivacao_guarda_intencao"
MSG_ALT="alterar_recebimento: NÃO receba manualmente no Omie — o app está escrevendo esta NF; se parar, use Reprocessar"
MSG_CON='concluir_recebimento: NÃO receba manualmente no Omie — o app pediu a conclusão desta NF; use "Já recebida no Omie?" para confirmar'
MSG_NAO="concluir_recebimento: NÃO receba manualmente no Omie — a conclusão NÃO foi enviada e o app a retoma; use Reprocessar"
MSG_ENC='retomada_encerrada: o app NÃO escreve mais nesta NF — confira no Omie: se não estiver recebida lá, receba no Omie e use "Já recebida no Omie?"'

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2" id x
  PASS=0; FAIL=0; FALHAS=""
  base_db
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"
  if PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(tr '\n' ' ' < "$WORK/a00.log" | cut -c1-300)"; fi
  if PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(tr '\n' ' ' < "$WORK/a01.log" | cut -c1-300)"; fi
  eq "S1 fixture: conversão real decidida pelo importador" \
     "$(Pq -c "SELECT string_agg(conversao_status || '/' || quantidade_esperada, ',' ORDER BY sequencia) FROM nfe_recebimento_itens WHERE nfe_recebimento_id = $A1")" "conhecida/4,mesma_unidade/3"

  # ── E: época ──
  eq "E1 reserva devolve a época 1; com o lock vivo, nada" "$(res "$A2"),$(res "$A2")" "1,"
  eq "E2 o claim legado também sobe a época" \
     "$(Pq -c "SELECT count(*) FROM claim_nfe_efetivacao_lock($A3, now(), now())"):$(Pq -c "SELECT efetivacao_epoca FROM nfe_recebimentos WHERE id = $A3")" "1:1"
  solta "$A3"
  espera_sqlstate "E3 incremento com época velha → RCB01" RCB01 "PERFORM incrementar_tentativa_efetivacao_nfe($A2, $(LK "$A2"), 0)"
  eq "E3b incremento com lock e época → 1" "$(S "SELECT incrementar_tentativa_efetivacao_nfe($A2, $(LK "$A2"), $(EP "$A2"))->>'tentativa'")" "1"
  espera_sqlstate "E4 service_role não mexe na época → RCB06" RCB06 "SET LOCAL ROLE service_role; UPDATE nfe_recebimentos SET efetivacao_epoca = efetivacao_epoca + 1 WHERE id = $A2"
  espera_sqlstate "E5 nem o dono pula época → RCB06" RCB06 "UPDATE nfe_recebimentos SET efetivacao_epoca = efetivacao_epoca + 2 WHERE id = $A2"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_epoca = efetivacao_epoca + 1 WHERE id = $A2" >/dev/null
  eq "E7 mesmo lock, época velha (outra execução no mesmo ms) → posse perdida" \
     "$(S "SELECT coalesce(($(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)" "" 1))::text, 'NULL')")" "NULL"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() - interval '8 minutes' WHERE id = $A2" >/dev/null
  eq "I19 lock com menos de 3 min de folga → posse perdida" \
     "$(S "SELECT coalesce(($(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)"))::text, 'NULL')")" "NULL"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() WHERE id = $A2" >/dev/null

  # ── I: prova quantitativa (A2, época 2) ──
  espera_sqlstate "I3 item 1 repetido no lugar do 2 (contagem bate) → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "jsonb_set($(ITS "$A2"), '{1}', ($(ITS "$A2"))->0)")")"
  espera_sqlstate "I4 quantidade ≠ esperada (12 × 4) → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "jsonb_set($(ITS "$A2"), '{0,nQtdeRecebida}', '12')")")"
  P -q -c "UPDATE nfe_recebimento_itens SET status_item = 'pendente' WHERE nfe_recebimento_id = $A2 AND sequencia = 2" >/dev/null
  espera_sqlstate "I5 item não conferido → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)")"
  P -q -c "UPDATE nfe_recebimento_itens SET status_item = 'conferido' WHERE nfe_recebimento_id = $A2 AND sequencia = 2" >/dev/null
  espera_sqlstate "I6 falta um item da NF → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "($(ITS "$A2") - 1)")")"
  espera_sqlstate "I7 chave a mais no item → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "jsonb_set($(ITS "$A2"), '{0,extra}', '1')")")"
  espera_sqlstate "I8 quantidade NULL → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "jsonb_set($(ITS "$A2"), '{0,nQtdeRecebida}', 'null')")")"
  P -q -c "UPDATE nfe_recebimento_itens SET unidade_nfe = 'PC' WHERE nfe_recebimento_id = $A2 AND sequencia = 2" >/dev/null
  espera_sqlstate "I9 unidade da NF ≠ a da evidência da conversão → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)")"
  P -q -c "UPDATE nfe_recebimento_itens SET unidade_nfe = 'UN' WHERE nfe_recebimento_id = $A2 AND sequencia = 2" >/dev/null
  espera_sqlstate "I10 local 0 → RCB15" RCB15 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "$(ITS "$A2" 0)")")"
  espera_sqlstate "I11 conta de outro armazém → RCB17" RCB17 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "" CC)")"
  espera_sqlstate "I11b recebimento de outra NF → RCB17" RCB17 "PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR "" OB 9999)")"
  res "$A5" >/dev/null
  espera_sqlstate "I12 NF pendente não escreve → RCB16" RCB16 "PERFORM $(INT 5 "$(ex 5)" alterar_recebimento "$(DET 5 $AR "'[]'::jsonb")")"
  espera_sqlstate "I20 a RPC antiga recusa → RCB24" RCB24 "PERFORM registrar_intencao_efetivacao_nfe($A2, $(LK "$A2"), 1, 'alterar_recebimento', '{}'::jsonb, '$(ex 2)'::uuid, NULL, 'x')"
  espera_sqlstate "G1 anon não executa a intenção" 42501 "SET LOCAL ROLE anon; PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)")"
  espera_sqlstate "G2 authenticated não executa a intenção" 42501 "SET LOCAL ROLE authenticated; PERFORM $(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)")"
  espera_sqlstate "G3 sandbox_exec (default ACL) não executa a autorização" 42501 "SET LOCAL ROLE sandbox_exec_fzvklzpomgnyikkfkzai; PERFORM $(AUT 2 "$(ex 2)" "$(ex 2)")"
  eq "G4 service_role executa a reserva (NF inexistente → NULL)" "$(S "SELECT coalesce(reservar_efetivacao_nfe(gen_random_uuid(), now(), now())::text, 'NULL')")" "NULL"
  eq "I1b Alterar com prova (A2) grava" "$(S "SELECT ($(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)"))->>'status'")" "efetivacao_parcial"

  # ── L: ledger ──
  espera_sqlstate "L1 intenção direta pelo service_role → RCB05" RCB05 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, fase, detalhe, execucao_id, epoca) VALUES ($A2, 'alterar_recebimento', 'intencao', jsonb_build_object('execucao', '$(ex 2)', 'epoca', 2), '$(ex 2)', 2)"
  espera_sqlstate "L3 resolvida sem a pendência da execução → RCB05" RCB05 "SET LOCAL ROLE service_role; $(resol "$A2" "$(ex 9)")"
  pend "$A2" "$(ex 8)"
  eq "L4a resolvida com a pendência da execução grava" "$(S "$(resol "$A2" "$(ex 8)") RETURNING 'gravou'")" "gravou"
  espera_sqlstate "L4 segunda resolvida da mesma execução → 23505" 23505 "SET LOCAL ROLE service_role; $(resol "$A2" "$(ex 8)")"
  espera_sqlstate "L11 pendência sem a execução no detalhe → RCB05" RCB05 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id) VALUES ($A2, 'consulta_pendente', true, 'resultado', '{}'::jsonb, '$(ex 7)')"
  espera_sqlstate "L5 linha com época sem a execução no JSON → 23514" 23514 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A2, 'consultar', true, 'resultado', jsonb_build_object('epoca', 2), '$(ex 2)', 2)"
  espera_sqlstate "L6 execução em MAIÚSCULAS no JSON → 23514" 23514 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A2, 'consultar', true, 'resultado', jsonb_build_object('execucao', upper('$(ex 2)'), 'epoca', 2), '$(ex 2)', 2)"
  espera_sqlstate "L7 pendência não muda → REC27" REC27 "SET LOCAL ROLE service_role; UPDATE nfe_efetivacao_tentativas SET erro = 'x' WHERE nfe_recebimento_id = $A2 AND operacao = 'consulta_pendente'"
  espera_sqlstate "L7b pendência não some → REC27" REC27 "SET LOCAL ROLE service_role; DELETE FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A2 AND operacao = 'consulta_pendente'"
  espera_sqlstate "L8 TRUNCATE do ledger (nem o dono, nem em cascata) → RCB04" RCB04 "TRUNCATE nfe_efetivacao_tentativas CASCADE"
  pend "$A7" "$(ex 9)"
  eq "L9 NF sem intenção apagada leva o ledger (cascata)" \
     "$(Pq -c "DELETE FROM nfe_recebimentos WHERE id = $A7 RETURNING 'apagou'" 2>&1 | head -1),$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE execucao_id = '$(ex 9)'")" "apagou,0"

  # ── I/D: fluxo A1 (marca vista antes; execução e1, época 1) ──
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_erro = '$MARCA visto' WHERE id = $A1" >/dev/null
  res "$A1" >/dev/null; pend "$A1" "$(ex 1)"
  espera_sqlstate "I16 Concluir sem Alterar → RCB22" RCB22 "PERFORM $(INT 1 "$(ex 1)" concluir_recebimento "$(DET 1 $CR)")"
  id="$(S "SELECT ($(INT 1 "$(ex 1)" alterar_recebimento "$(DET 1 $AR)"))->>'intencao_id'")"
  eq "I1 Alterar devolve o uuid da intenção gravada" "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE id = '$id' AND fase = 'intencao'" 2>/dev/null || echo erro)" "1"
  eq "I1c status e motivo de retomada atômicos, marca preservada" \
     "$(Pq -c "SELECT status || '|' || efetivacao_erro FROM nfe_recebimentos WHERE id = $A1")" "efetivacao_parcial|$MARCA $MSG_ALT"
  eq "I1d intenção com época e execução na coluna e no JSON" \
     "$(Pq -c "SELECT epoca || ':' || (detalhe->>'execucao') || ':' || (detalhe->>'epoca') FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A1 AND fase = 'intencao'")" "1:$(ex 1):1"
  espera_sqlstate "I16b Concluir com local diferente do Alterar → RCB22" RCB22 "PERFORM $(INT 1 "$(ex 1)" concluir_recebimento "$(DET 1 $CR "$(ITS "$A1" 888)")")"
  local CON1; CON1="$(S "SELECT ($(INT 1 "$(ex 1)" concluir_recebimento "$(DET 1 $CR)"))->>'intencao_id'")"
  eq "I17 Concluir: status e orientação neutra atômicos" \
     "$(Pq -c "SELECT status || '|' || efetivacao_erro FROM nfe_recebimentos WHERE id = $A1")" "efetivacao_parcial|$MARCA $MSG_CON"
  espera_sqlstate "I15 SET depois de intenção de Concluir → RCB19" RCB19 "PERFORM $(INT 1 "$(ex 1)" alterar_recebimento "$(DET 1 $AR)")"
  espera_sqlstate "I18 segundo Concluir sem prova de não envio → RCB20" RCB20 "PERFORM $(INT 1 "$(ex 3)" concluir_recebimento "$(DET 1 $CR)")"
  espera_sqlstate "M1 a marca não sai do motivo pelo service_role → RCB07" RCB07 "SET LOCAL ROLE service_role; UPDATE nfe_recebimentos SET efetivacao_erro = 'outro' WHERE id = $A1"
  espera_sqlstate "D7 autorizar com execução alheia → RCB23" RCB23 "PERFORM $(AUT 1 "$(ex 3)" "$CON1")"
  eq "D1 autorização: true só para quem fez a transição; repetição false" "$(S "SELECT $(AUT 1 "$(ex 1)" "$CON1")"),$(S "SELECT $(AUT 1 "$(ex 1)" "$CON1")")" "t,f"
  espera_sqlstate "D3 não envio depois de autorizado → RCB20" RCB20 "PERFORM $(NAO 1 "$(ex 1)" "$CON1")"
  espera_sqlstate "L2 prova de não envio direta → RCB05" RCB05 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A1, 'concluir_recebimento', false, 'resultado', jsonb_build_object('intencao_id', '$CON1', 'execucao', '$(ex 1)', 'epoca', 1, 'nao_enviado', true), '$(ex 1)', 1)"
  espera_sqlstate "L10 resultado de Concluir de outra execução → RCB05" RCB05 "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A1, 'concluir_recebimento', true, 'resultado', jsonb_build_object('intencao_id', '$CON1', 'execucao', '$(ex 3)', 'epoca', 1), '$(ex 3)', 1)"
  eq "L10b resultado de Concluir vinculado grava" "$(S "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, epoca) VALUES ($A1, 'concluir_recebimento', true, 'resultado', jsonb_build_object('intencao_id', '$CON1', 'execucao', '$(ex 1)', 'epoca', 1), '$(ex 1)', 1) RETURNING 'gravou'")" "gravou"
  espera_sqlstate "D6 decisão não muda → RCB10" RCB10 "UPDATE nfe_concluir_decisao SET decisao = 'nao_enviado' WHERE intencao_id = '$CON1'"
  espera_sqlstate "D6b decisão não some → RCB10" RCB10 "DELETE FROM nfe_concluir_decisao WHERE intencao_id = '$CON1'"
  espera_sqlstate "D6c decisão não é truncada → RCB04" RCB04 "TRUNCATE nfe_concluir_decisao"

  # ── K: conversão em 2 sessões ──
  res "$A6" >/dev/null
  # Ordem 1: a intenção segura o SHARE até ver a escrita na tabela de regras esperando; a escrita só passa depois.
  ( PGAPPNAME=k1_a P -qtA -c "BEGIN" -c "SELECT ($(INT 6 "$(ex 6)" alterar_recebimento "$(DET 6 $AR)"))->>'status'" \
      -c "$(pgh_segura_sql k1_b 1 5)" -c "SELECT 'VIU=' || n FROM pg_temp.pgh_espera" -c "COMMIT" >"$WORK/k1a.out" 2>&1 ) &
  x=$!
  pgh_espera_segurar k1_a "$x" P -tA -q
  PGAPPNAME=k1_b P -qtA -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 699, '12345678000190', 'CX', 'UN', 0.5, '2026-01-01', 'manual') RETURNING 'inseriu'" >"$WORK/k1b.out" 2>&1 || true
  wait "$x" || true
  eq "K1 intenção primeiro: a regra nova espera o COMMIT da intenção" \
     "$(grep -x 'efetivacao_parcial' "$WORK/k1a.out" | head -1),$(grep -xE 'VIU=[0-9]+' "$WORK/k1a.out" | head -1),$(grep -x 'inseriu' "$WORK/k1b.out" | head -1)" "efetivacao_parcial,VIU=1,inseriu"
  # Ordem 2: a suspensão (A2/601) segura a escrita até ver a intenção esperando; a intenção relê e recusa.
  ( PGAPPNAME=k2_b P -qtA -c "BEGIN" -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, suspensa, vigente_desde, origem) VALUES ('OB', 601, '12345678000190', 'CX', true, '2026-06-01', 'manual')" \
      -c "$(pgh_segura_sql k2_a 1 5)" -c "SELECT 'VIU=' || n FROM pg_temp.pgh_espera" -c "COMMIT" >"$WORK/k2b.out" 2>&1 ) &
  x=$!
  pgh_espera_segurar k2_b "$x" P -tA -q
  PGAPPNAME=k2_a P -v VERBOSITY=verbose -qtA -c "SELECT ($(INT 2 "$(ex 2)" alterar_recebimento "$(DET 2 $AR)"))->>'status'" >"$WORK/k2a.out" 2>&1 || true
  wait "$x" || true
  eq "K2 suspensão primeiro: a intenção espera, relê a regra e recusa (RCB14)" \
     "$(grep -c 'RCB14' "$WORK/k2a.out"),$(grep -xE 'VIU=[0-9]+' "$WORK/k2b.out" | head -1)" "1,VIU=1"

  # ── D: não envio primeiro (A6, e6) e retomada numa época nova ──
  pend "$A6" "$(ex 6)"
  local CON6; CON6="$(S "SELECT ($(INT 6 "$(ex 6)" concluir_recebimento "$(DET 6 $CR)"))->>'intencao_id'")"
  eq "D4 não envio primeiro grava e fecha a pendência desta execução" "$(S "SELECT ($(NAO 6 "$(ex 6)" "$CON6"))->>'pendencia_fechada'")" "true"
  eq "D5 resolvida da execução + motivo de não envio" \
     "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A6 AND operacao = 'consulta_resolvida' AND execucao_id = '$(ex 6)'")|$(Pq -c "SELECT efetivacao_erro FROM nfe_recebimentos WHERE id = $A6")" "1|$MSG_NAO"
  eq "D4b autorizar depois do não envio → false" "$(S "SELECT $(AUT 6 "$(ex 6)" "$CON6")")" "f"
  solta "$A6"; res "$A6" >/dev/null
  eq "D4c Concluir retomável numa época nova" "$(S "SELECT ($(INT 6 "$(ex 7)" concluir_recebimento "$(DET 6 $CR)"))->>'status'")" "efetivacao_parcial"

  # ── N: encerramento manual (A3) ──
  res "$A3" >/dev/null; pend "$A3" "$(ex 4)"
  S "SELECT ($(INT 3 "$(ex 4)" alterar_recebimento "$(DET 3 $AR)"))->>'status'" >/dev/null
  solta "$A3"
  espera_sqlstate "N1b última intenção há menos de 30 min → RCB09" RCB09 "PERFORM $(ENC 3)"
  P -q -c "$SEM_TRG" -c "UPDATE nfe_efetivacao_tentativas SET created_at = now() - interval '31 minutes'" -c "$COM_TRG" >/dev/null
  # Lock vivo com a intenção já velha: só a camada do lock responde.
  res "$A3" >/dev/null
  espera_sqlstate "N1a lock vivo (intenção velha) → RCB09" RCB09 "PERFORM $(ENC 3)"
  solta "$A3"
  espera_sqlstate "N1f justificativa curta → 22023" 22023 "PERFORM $(ENC 3 curta)"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_erro = '$MARCA x' WHERE id = $A3" >/dev/null
  espera_sqlstate "N1c marca de recebida → RCB09" RCB09 "PERFORM $(ENC 3)"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_erro = '$MSG_ALT' WHERE id = $A3" >/dev/null
  solta "$A2"
  S "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($A2, 'omie_recebida_vista', true, 'resultado')" >/dev/null
  espera_sqlstate "N1d o Omie já mostrou recebida → RCB09" RCB09 "PERFORM $(ENC 2)"
  solta "$A1"; P -q -c "UPDATE nfe_recebimentos SET efetivacao_erro = '$MSG_CON' WHERE id = $A1" >/dev/null
  espera_sqlstate "N1e Concluir com sucesso → RCB09" RCB09 "PERFORM $(ENC 1)"
  espera_sqlstate "N4a anon não encerra" 42501 "SET LOCAL ROLE anon; PERFORM $(ENC 3)"
  espera_sqlstate "N4b authenticated não encerra" 42501 "SET LOCAL ROLE authenticated; PERFORM $(ENC 3)"
  espera_sqlstate "N4c service_role não encerra (só o dono)" 42501 "SET LOCAL ROLE service_role; PERFORM $(ENC 3)"
  # N6 (revisão Fable): a edge pré-conserto rebaixava a NF para falha_efetivacao depois da intenção (o Omie
  # rejeitou o Alterar) — a NF ficava em retomada sem saída. O encerramento tem de aceitá-la; o rebaixamento é
  # feito como a edge faz (service_role) e desfeito no fim, para o N2 seguir provando o caminho em parcial.
  eq "N6 NF rebaixada para falha_efetivacao depois da intenção ainda sai pelo encerramento" \
    "$(Pq -c "BEGIN" -c "SET LOCAL ROLE service_role" -c "UPDATE nfe_recebimentos SET status = 'falha_efetivacao' WHERE id = $A3" -c "RESET ROLE" \
          -c "SELECT ($(ENC 3))->>'encerrada'" -c "ROLLBACK" 2>&1 | grep -vxE 'BEGIN|ROLLBACK|SET|RESET|UPDATE [0-9]+')" "true"
  espera_sqlstate "N6b controle: NF em outro status (conferido) continua recusada → RCB09" RCB09 \
    "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = $A3; PERFORM $(ENC 3)"
  eq "N6c sem p_por, o autor é quem executa (session_user) — runbook sem dado pessoal" \
    "$(Pq -c "BEGIN" -c "SELECT recebimento_encerrar_retomada_nfe($A3, 'Omie sem recebimento depois de 2 dias, conferido')->>'encerrada'" \
          -c "SELECT detalhe->>'por' FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A3 AND operacao = 'retomada_encerrada'" -c "ROLLBACK" 2>&1 | grep -vxE 'BEGIN|ROLLBACK' | tr '\n' ',')" "true,postgres,"
  local cnt_ro
  cnt_ro="SELECT (SELECT count(*) FROM nfe_concluir_decisao) || '/' || (SELECT count(*) FROM omie_tregua_parametro)"
  eq "N7 claude_ro (psql-ro do diagnóstico) LÊ decisão e trégua, as mesmas linhas do dono" \
    "$(Pq -c "BEGIN" -c "SET LOCAL ROLE claude_ro" -c "$cnt_ro" -c "ROLLBACK" 2>&1 | grep -vxE 'BEGIN|ROLLBACK|SET')" "$(Pq -c "$cnt_ro")"
  local antes hist total
  antes="$(Pq -c "SELECT status || ':' || alterar_recebimento_ok || alterar_etapa_ok || concluir_recebimento_ok || ':' || efetivacao_tentativas || ':' || efetivacao_epoca FROM nfe_recebimentos WHERE id = $A3")"
  hist="$(Pq -c "SELECT md5(string_agg(id::text || operacao || fase || coalesce(detalhe::text, ''), ',' ORDER BY id)) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A3")"
  total="$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A3")"
  eq "N2 o dono encerra" "$(Pq -c "SELECT ($(ENC 3))->>'encerrada'")" "true"
  eq "N2b não fabrica estado: status, flags, tentativas e época intactos" \
     "$(Pq -c "SELECT status || ':' || alterar_recebimento_ok || alterar_etapa_ok || concluir_recebimento_ok || ':' || efetivacao_tentativas || ':' || efetivacao_epoca FROM nfe_recebimentos WHERE id = $A3")" "$antes"
  eq "N2c não apaga evidência: o ledger anterior intacto, +1 linha" \
     "$(Pq -c "SELECT md5(string_agg(id::text || operacao || fase || coalesce(detalhe::text, ''), ',' ORDER BY id)) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A3 AND operacao <> 'retomada_encerrada'"):$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A3")" "$hist:$((total + 1))"
  eq "N2d motivo de encerramento" "$(Pq -c "SELECT efetivacao_erro FROM nfe_recebimentos WHERE id = $A3")" "$MSG_ENC"
  espera_sqlstate "N3 encerrar de novo → RCB09" RCB09 "PERFORM $(ENC 3)"
  res "$A3" >/dev/null
  espera_sqlstate "N5 depois de encerrada, nenhuma intenção → RCB21" RCB21 "PERFORM $(INT 3 "$(ex 5)" alterar_recebimento "$(DET 3 $AR)")"
  pend "$A3" "$(ex 5)"
  eq "C1 a leitura decisória vê o encerramento" \
     "$(S "SELECT (ler_estado_efetivacao_nfe($A3, $(LK "$A3"), '$(ex 5)'::uuid)->'historico') @> '[{\"operacao\": \"retomada_encerrada\"}]'")" "t"

  # ── T: trégua ──
  local P1 P2 P3 P4
  P1="jsonb_build_object('nIdReceb', 9001)"; P2="jsonb_build_object('cChaveNfe', '${CHP}01')"
  P3="jsonb_build_object('nIdReceb', 9003)"; P4="jsonb_build_object('nIdReceb', 9004)"
  eq "T1 reserva livre" "$(S "SELECT ($(TR "" "$P1" "$(ex 1)" "$(ex a)"))->>'ok'")" "true"
  eq "T3 a mesma chamada de novo: idempotente" "$(S "SELECT ($(TR "" "$P1" "$(ex 1)" "$(ex a)"))->>'ok'")" "true"
  eq "T2 outra chamada em voo: espera > 61 s" "$(tr_r "$(TR "" "$P1" "$(ex 2)" "$(ex b)")" 61000 999999)" "false:true"
  eq "T4 outra chamada não libera" "$(S "SELECT $(TL "$P1" "$(ex 2)" "$(ex b)" true false)")" "f"
  eq "T5 a dona libera; a próxima espera a trégua (~61 s)" "$(S "SELECT $(TL "$P1" "$(ex 1)" "$(ex a)" true false)")|$(tr_r "$(TR "" "$P1" "$(ex 2)" "$(ex c)")" 59000 61001)" "t|false:true"
  S "SELECT $(TR "" "$P2" "$(ex 1)" "$(ex d)")" >/dev/null
  eq "T7 REDUNDANT sem chamada bloqueia 61 s" "$(S "SELECT $(TL "$P2" "$(ex 1)" "$(ex d)" false true)")|$(tr_r "$(TR "" "$P2" "$(ex 2)" "$(ex e)")" 59000 61001)" "t|false:true"
  S "SELECT $(TR "" "$P3" "$(ex 1)" "$(ex f)")" >/dev/null
  P -q -c "UPDATE omie_tregua_parametro SET em_voo_ate = clock_timestamp() - interval '1 second' WHERE parametro = $P3" >/dev/null
  eq "T6 posse vencida conta como fim: a próxima espera a trégua" "$(tr_r "$(TR "" "$P3" "$(ex 2)" "$(ex 0)")" 55000 61001)" "false:true"
  espera_sqlstate "T8a conta minúscula → RCB08" RCB08 "PERFORM $(TR "" "$P1" "$(ex 1)" "$(ex 0)" ob)"
  espera_sqlstate "T8b chave a mais → RCB08" RCB08 "PERFORM $(TR "" "jsonb_build_object('nIdReceb', 1, 'x', 1)" "$(ex 1)" "$(ex 0)")"
  espera_sqlstate "T8c recebimento em texto → RCB08" RCB08 "PERFORM $(TR "" "jsonb_build_object('nIdReceb', '1')" "$(ex 1)" "$(ex 0)")"
  espera_sqlstate "T8d método sem trégua → RCB08" RCB08 "PERFORM $(TR AlterarRecebimento "$P1" "$(ex 1)" "$(ex 0)")"
  eq "T8e canônico: 9001.0 = 9001 e a ordem das chaves não importa" \
     "$(Pq -c "SELECT omie_tregua_canonizar('OB', 'ConsultarRecebimento', '{\"nIdReceb\": 9001.0, \"cChaveNfe\": \"${CHP}01\"}') = omie_tregua_canonizar('OB', 'ConsultarRecebimento', jsonb_build_object('cChaveNfe', '${CHP}01', 'nIdReceb', 9001))")" "t"
  eq "T8f ConsultarProduto canônico" "$(S "SELECT ($(TR ConsultarProduto "jsonb_build_object('codigo_produto', 501)" "$(ex 1)" "$(ex 0)"))->>'ok'")" "true"
  S "SELECT $(TR "" "$P4" "$(ex 1)" "$(ex 0)")" >/dev/null; S "SELECT $(TL "$P4" "$(ex 1)" "$(ex 0)" false false)" >/dev/null
  ( PGAPPNAME=t9_a P -qtA -c "BEGIN" -c "SELECT ($(TR "" "$P4" "$(ex 1)" "$(ex a)"))->>'ok'" \
      -c "$(pgh_segura_sql t9_b 1 5)" -c "SELECT 'VIU=' || n FROM pg_temp.pgh_espera" -c "COMMIT" >"$WORK/t9a.out" 2>&1 ) &
  x=$!
  pgh_espera_segurar t9_a "$x" P -tA -q
  PGAPPNAME=t9_b P -qtA -c "SELECT ($(TR "" "$P4" "$(ex 2)" "$(ex b)"))->>'ok'" >"$WORK/t9b.out" 2>&1 || true
  wait "$x" || true
  eq "T9 duas sessões: a segunda espera a primeira e vê a reserva" \
     "$(grep -xE 'true|false' "$WORK/t9a.out" | head -1),$(grep -xE 'VIU=[0-9]+' "$WORK/t9a.out" | head -1),$(grep -xE 'true|false' "$WORK/t9b.out" | head -1)" "true,VIU=1,false"
  espera_sqlstate "T10a anon não reserva" 42501 "SET LOCAL ROLE anon; PERFORM $(TR "" "$P1" "$(ex 1)" "$(ex 0)")"
  espera_sqlstate "T10b service_role não lê a tabela da trégua" 42501 "SET LOCAL ROLE service_role; PERFORM count(*) FROM omie_tregua_parametro"
  espera_sqlstate "T10c service_role não lê a decisão" 42501 "SET LOCAL ROLE service_role; PERFORM count(*) FROM nfe_concluir_decisao"

  # ── F: premissa fiscal e reparo ──
  espera_sqlstate "F1 emissão não muda pelo service_role → RCB18" RCB18 "SET LOCAL ROLE service_role; UPDATE nfe_recebimentos SET data_emissao = '2026-12-02' WHERE id = $A1"
  espera_sqlstate "F1b CNPJ não muda pelo service_role → RCB18" RCB18 "SET LOCAL ROLE service_role; UPDATE nfe_recebimentos SET cnpj_emitente = '99999999000199' WHERE id = $A1"
  espera_sqlstate "F3 reparo com outro CNPJ → NFE05" NFE05 "SET LOCAL ROLE service_role; PERFORM importar_nfe_recebimento($(cabec 8 "$OB" 9008 99.999.999/0001-99), jsonb_build_array($(item 1 502 UN 1 1)), 'sync')"
  espera_sqlstate "F5 reparo com outra emissão → NFE05" NFE05 "SET LOCAL ROLE service_role; PERFORM importar_nfe_recebimento($(cabec 8 "$OB" 9008 12345678000190 2026-12-02), jsonb_build_array($(item 1 502 UN 1 1)), 'sync')"
  eq "F4 reparo legítimo (CNPJ só dígitos, mesma emissão) segue" \
     "$(S "SELECT importar_nfe_recebimento($(cabec 8 "$OB" 9008 12345678000190), jsonb_build_array($(item 1 502 UN 1 1)), 'sync')->>'resultado'")" "reparada"

  # ── R: RLS do ledger por armazém ──
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($A1, 'consultar', true, 'resultado'), ($A4, 'consultar', true, 'resultado')" >/dev/null
  # ids lidos como dono: sob authenticated a subconsulta em nfe_recebimentos passaria pelo RLS DELA.
  local I1 I4 VER; I1="'$(Pq -c "SELECT $A1")'::uuid"; I4="'$(Pq -c "SELECT $A4")'::uuid"
  VER="SELECT coalesce(string_agg(DISTINCT CASE WHEN nfe_recebimento_id = $I1 THEN 'A1' ELSE 'A4' END, ','), '-') FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id IN ($I1, $I4)"
  eq "R1 staff do armazém OB vê só a NF do OB" "$(Pq -c "BEGIN" -c "SET LOCAL ROLE authenticated" -c "SET LOCAL teste.armazens = '$OB'" -c "$VER" -c "COMMIT" | grep -vxE 'BEGIN|COMMIT|SET')" "A1"
  eq "R2 master vê os dois armazéns" "$(Pq -c "BEGIN" -c "SET LOCAL ROLE authenticated" -c "SET LOCAL teste.armazens = 'master'" -c "$VER" -c "COMMIT" | grep -vxE 'BEGIN|COMMIT|SET')" "A1,A4"
  eq "R3 sem vínculo não vê nada" "$(Pq -c "BEGIN" -c "SET LOCAL ROLE authenticated" -c "SET LOCAL teste.armazens = ''" -c "$VER" -c "COMMIT" | grep -vxE 'BEGIN|COMMIT|SET')" "-"
  espera_sqlstate "R4 authenticated não grava no ledger" 42501 "SET LOCAL ROLE authenticated; SET LOCAL teste.armazens = 'master'; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($I1, 'consultar', true, 'resultado')"

  # ── P: PRE (bancos novos) ──
  base_db
  P -q -c "CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz) RETURNS TABLE(id uuid) LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT p_nfe_id \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre claim de corpo desconhecido"
  elif grep -q "PRE FALHOU: public.claim_nfe_efetivacao_lock" "$WORK/p1.log"; then ok "P1 PRE aborta com claim de outro corpo"
  else bad "P1" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p1.log" | cut -c1-200)"; fi
  base_db
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, fase, detalhe) VALUES ($A1, 'alterar_recebimento', 'intencao', '{}')" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p2.log" 2>&1; then bad "P2" "aplicou com intenção legada sem época"
  elif grep -q "PRE FALHOU: 1 intenção" "$WORK/p2.log"; then ok "P2 PRE aborta legível com intenção legada"
  else bad "P2" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p2.log" | cut -c1-200)"; fi
  base_db
  P -q -c "CREATE POLICY alheia ON nfe_efetivacao_tentativas FOR SELECT TO anon USING (true)" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p3.log" 2>&1; then bad "P3" "aplicou com policy alheia no ledger"
  elif grep -q "PRE FALHOU: 1 policy" "$WORK/p3.log"; then ok "P3 PRE aborta com policy alheia"
  else bad "P3" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p3.log" | cut -c1-200)"; fi
  base_db
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, execucao_id) VALUES ($A1, 'consulta_pendente', true, 'resultado', '$(ex 1)'), ($A1, 'consulta_pendente', true, 'resultado', '$(ex 1)')" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p4.log" 2>&1; then bad "P4" "aplicou com pendência duplicada"
  elif grep -q "PRE FALHOU: 1 pendência" "$WORK/p4.log"; then ok "P4 PRE aborta legível com pendência duplicada"
  else bad "P4" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p4.log" | cut -c1-200)"; fi

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if grep -q '@MD5:' "$SQL_REAL"; then echo "INFRA: md5 por preencher no arquivo (rode --imprimir-md5)"; exit 3; fi

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE ($PASS asserts)"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }
# `nome:ASSERT` — o assert que TEM de ficar vermelho. Toda sabotagem (salvo as que miram o próprio PÓS)
# desliga o PÓS de md5 (senão ele aborta o apply antes do assert rodar); `md5_pos_pega` prova que ele pega.
SABOTAGENS="
reservar_sem_epoca:E1
claim_sem_epoca:E2
incrementar_sem_epoca:E3
guarda_epoca_off:E4
epoca_salto:E5
intencao_sem_epoca:E7
folga_off:I19
prova_seq_repetida:I3
prova_qtd:I4
prova_conferido:I5
prova_cardinalidade:I6
prova_unidade_evidencia:I9
identidade_conta:I11
status_off:I12
antiga_grava:I20
check_prova_off:L5
check_uuid_texto:L6
guarda_intencao_direta:L1
guarda_resolvida_sem_pendencia:L3
indice_resolvida:L4
imutavel_pendente:L7
truncate_off:L8
cascata_bloqueada:L9
guarda_nao_enviado:L2
guarda_concluir_vinculo:L10
concluir_sem_alterar:I16
regra_pedido:I18
rcb19_off:I15
retomada_nao_atomica:I1c
marca_off:M1
autorizar_repetida:D1
nao_enviado_apos_autorizado:D3
pendencia_nao_fecha:D4
decisao_mutavel:D6
share_lock_off:K1
conversao_off:K2
encerrar_lock_vivo:N1a
encerrar_30min:N1b
encerrar_sucesso:N1e
encerrar_acl:N4c
encerrar_fabrica:N2b
encerrar_falha_presa:N6
c1_sem_encerrada:C1
tregua_outra_chamada:T2
tregua_sem_intervalo:T5
tregua_liberar_qualquer:T4
tregua_vencido_livre:T6
tregua_redundant:T7
tregua_sem_for_update:T9
canon_conta:T8a
canon_chave_extra:T8b
premissa_off:F1
nfe05_off:F3
rls_staff:R1
pre_claim:P1
pre_intencao:P2
md5_pos_pega:A00
allowlist_pos_pega:A00
privada_papeis_extras:A00
claude_ro_sem_select:A00
claude_ro_escreve:A00
"
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: public.registrar_intencao_escrita_nfe" ;;
    allowlist_pos_pega) echo "POS FALHOU: EXECUTE de" ;;
    privada_papeis_extras) echo "tem privilégio em tabela privada nova" ;;
    claude_ro_sem_select|claude_ro_escreve) echo "claude_ro deveria só LER" ;;
    *) echo "" ;;
  esac
}
MD5_POS="    IF v_md5 IS DISTINCT FROM r.md5 THEN"
# shellcheck disable=SC2034  # ANC2/SUB2/ANC3/SUB3/ANC4/SUB4 são lidas por indireção (${!a}) no laço
ancora_de() {
  ANC2=""; SUB2=""; ANC3=""; SUB3=""; ANC4="$MD5_POS"; SUB4="    IF false THEN"
  case "$1" in
    claude_ro_sem_select) ANC="        GRANT SELECT ON public.nfe_concluir_decisao, public.omie_tregua_parametro TO claude_ro;"; SUB="        NULL;" ;;
    claude_ro_escreve) ANC="        GRANT SELECT ON public.nfe_concluir_decisao, public.omie_tregua_parametro TO claude_ro;"; SUB="        GRANT SELECT, INSERT ON public.nfe_concluir_decisao, public.omie_tregua_parametro TO claude_ro;" ;;
    privada_papeis_extras) ANC="    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN"; SUB="    IF false THEN" ;;
    reservar_sem_epoca) ANC="     SET efetivacao_lock_at = p_lock_ts,
         efetivacao_epoca   = n.efetivacao_epoca + 1
   WHERE"; SUB="     SET efetivacao_lock_at = p_lock_ts,
         efetivacao_epoca   = n.efetivacao_epoca
   WHERE" ;;
    claim_sem_epoca) ANC="         efetivacao_epoca   = n.efetivacao_epoca + 1
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;"; SUB="         efetivacao_epoca   = n.efetivacao_epoca
   WHERE n.id = p_nfe_id
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;" ;;
    incrementar_sem_epoca) ANC="   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts AND efetivacao_epoca = p_epoca
  RETURNING"; SUB="   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts
  RETURNING" ;;
    guarda_epoca_off) ANC="    IF current_user <> 'postgres' THEN
      RAISE EXCEPTION 'a época da efetivação só sobe pela reserva do lock'"; SUB="    IF false THEN
      RAISE EXCEPTION 'a época da efetivação só sobe pela reserva do lock'" ;;
    epoca_salto) ANC="    IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca + 1 THEN"; SUB="    IF false THEN" ;;
    intencao_sem_epoca) ANC="   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN NULL;"; SUB="   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN NULL;" ;;
    folga_off) ANC="  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN NULL;"; SUB="  IF false THEN
    RETURN NULL;" ;;
    prova_seq_repetida) ANC="    IF v_seq::integer = ANY (v_seqs) THEN"; SUB="    IF false THEN" ;;
    prova_qtd) ANC="         AND (v_el ->> 'nQtdeRecebida')::numeric = v_item.quantidade_esperada
"; SUB="" ;;
    prova_conferido) ANC="         v_item.status_item = 'conferido'
         AND"; SUB="         true
         AND" ;;
    prova_cardinalidade) ANC="  IF v_n_banco IS DISTINCT FROM cardinality(v_seqs) THEN"; SUB="  IF false THEN" ;;
    prova_unidade_evidencia) ANC="         AND upper(btrim(v_item.unidade_nfe)) = upper(btrim(v_item.conversao_evidencia -> 'omie' ->> 'unidade_nfe'))
"; SUB="" ;;
    identidade_conta) ANC="  IF v_code IS NULL OR p_detalhe ->> 'conta' IS DISTINCT FROM upper(v_code)
     OR"; SUB="  IF v_code IS NULL
     OR" ;;
    status_off) ANC="  IF v_nfe.status IS NULL OR v_nfe.status NOT IN ('conferido', 'falha_efetivacao', 'efetivacao_parcial') THEN"; SUB="  IF false THEN" ;;
    antiga_grava) ANC="  RAISE EXCEPTION 'registrar_intencao_efetivacao_nfe foi substituída"; SUB="  RETURN false;
  RAISE EXCEPTION 'registrar_intencao_efetivacao_nfe foi substituída" ;;
    check_prova_off) ANC="      NOT (fase = 'intencao' OR operacao = 'concluir_recebimento' OR epoca IS NOT NULL)
      OR coalesce("; SUB="      true
      OR coalesce(" ;;
    check_uuid_texto) ANC="                  AND detalhe ->> 'execucao' = execucao_id::text"; SUB="                  AND lower(detalhe ->> 'execucao') = execucao_id::text" ;;
    guarda_intencao_direta) ANC="  IF NEW.fase = 'intencao' THEN
    RAISE EXCEPTION 'intenção de escrita só pela RPC"; SUB="  IF false THEN
    RAISE EXCEPTION 'intenção de escrita só pela RPC" ;;
    guarda_resolvida_sem_pendencia) ANC="    IF NOT FOUND THEN
      RAISE EXCEPTION 'consulta_resolvida sem a pendência"; SUB="    IF false THEN
      RAISE EXCEPTION 'consulta_resolvida sem a pendência" ;;
    indice_resolvida) ANC="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_consulta_resolvida_execucao
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, execucao_id)
  WHERE operacao = 'consulta_resolvida';"; SUB="SELECT 1;"
      ANC2="            AND i.indisunique AND i.indisvalid AND i.indisready) IS DISTINCT FROM 4 THEN"; SUB2="            AND i.indisunique AND i.indisvalid AND i.indisready) < 0 THEN" ;;
    imutavel_pendente) ANC="    'leitura_regressiva', 'consulta_pendente', 'consulta_resolvida', 'retomada_encerrada'];"; SUB="    'leitura_regressiva', 'consulta_resolvida', 'retomada_encerrada'];" ;;
    truncate_off) ANC="  RAISE EXCEPTION '% não é truncada: é prova da efetivação', TG_TABLE_NAME USING ERRCODE = 'RCB04';"; SUB="  RETURN NULL;" ;;
    cascata_bloqueada) ANC="      IF NOT EXISTS (SELECT 1 FROM public.nfe_recebimentos n WHERE n.id = OLD.nfe_recebimento_id) THEN"; SUB="      IF false THEN" ;;
    guarda_nao_enviado) ANC="    IF NEW.detalhe ?| ARRAY['nao_enviado', 'decisao'] THEN"; SUB="    IF false THEN" ;;
    guarda_concluir_vinculo) ANC="    IF NOT FOUND OR v_int.execucao_id IS DISTINCT FROM NEW.execucao_id OR v_int.epoca IS DISTINCT FROM NEW.epoca THEN"; SUB="    IF NOT FOUND THEN" ;;
    concluir_sem_alterar) ANC="      RAISE EXCEPTION 'Concluir sem intenção de Alterar com os mesmos itens' USING ERRCODE = 'RCB22';"; SUB="      NULL;" ;;
    regra_pedido) ANC="      RAISE EXCEPTION 'conclusão já pedida nesta NF (sem prova de não envio)' USING ERRCODE = 'RCB20';"; SUB="      NULL;" ;;
    rcb19_off) ANC="  IF p_operacao IN ('alterar_recebimento', 'alterar_etapa') AND EXISTS ("; SUB="  IF false AND EXISTS (" ;;
    retomada_nao_atomica) ANC="  UPDATE public.nfe_recebimentos SET status = 'efetivacao_parcial', efetivacao_erro = v_erro WHERE id = p_nfe_id;"; SUB="" ;;
    marca_off) ANC="  IF current_user <> 'postgres'
     AND left(coalesce(OLD.efetivacao_erro, ''), length(c_marca)) = c_marca"; SUB="  IF false
     AND left(coalesce(OLD.efetivacao_erro, ''), length(c_marca)) = c_marca" ;;
    autorizar_repetida) ANC="  RETURN v_ok IS NOT NULL;"; SUB="  RETURN true;" ;;
    nao_enviado_apos_autorizado) ANC="  IF EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d WHERE d.intencao_id = p_intencao_id) THEN"; SUB="  IF false THEN" ;;
    pendencia_nao_fecha) ANC="  IF FOUND AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t"; SUB="  IF false AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t" ;;
    decisao_mutavel) ANC="  RAISE EXCEPTION 'decisão do Concluir é imutável (%)', TG_OP USING ERRCODE = 'RCB10';"; SUB="  RETURN OLD;" ;;
    share_lock_off) ANC="  LOCK TABLE public.produto_conversao_fornecedor IN SHARE MODE;"; SUB="" ;;
    conversao_off) ANC="    IF v_total IS DISTINCT FROM 1 OR v_iguais IS DISTINCT FROM 1 THEN"; SUB="    IF false THEN" ;;
    encerrar_lock_vivo) ANC="  IF v_nfe.efetivacao_lock_at IS NOT NULL AND v_nfe.efetivacao_lock_at >= clock_timestamp() - interval '10 minutes' THEN"; SUB="  IF false THEN" ;;
    encerrar_30min) ANC="  IF v_ultima > clock_timestamp() - interval '30 minutes' THEN"; SUB="  IF false THEN" ;;
    encerrar_sucesso) ANC="                AND (t.sucesso IS TRUE OR t.detalhe ->> 'benigno' = 'true')) THEN"; SUB="                AND false) THEN" ;;
    encerrar_acl) ANC="      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', false),
      ('public.omie_tregua_canonizar(text,text,jsonb)', false)
    ) AS t(assinatura, service_role)
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC'"; SUB="      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', true),
      ('public.omie_tregua_canonizar(text,text,jsonb)', false)
    ) AS t(assinatura, service_role)
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC'"
      ANC2="    IF has_function_privilege('service_role', to_regprocedure(r.assinatura), 'EXECUTE') IS DISTINCT FROM r.service_role THEN"; SUB2="    IF false THEN"
      ANC3="    IF v_fora IS NOT NULL THEN"; SUB3="    IF false THEN" ;;
    encerrar_falha_presa) ANC="  IF v_nfe.status IS DISTINCT FROM 'efetivacao_parcial' AND v_nfe.status IS DISTINCT FROM 'falha_efetivacao' THEN"; SUB="  IF v_nfe.status IS DISTINCT FROM 'efetivacao_parcial' THEN" ;;
    encerrar_fabrica) ANC="  UPDATE public.nfe_recebimentos SET efetivacao_erro = c_msg WHERE id = p_nfe_id;"; SUB="  UPDATE public.nfe_recebimentos SET efetivacao_erro = c_msg, alterar_recebimento_ok = true WHERE id = p_nfe_id;" ;;
    c1_sem_encerrada) ANC="                          'retomada_encerrada')"; SUB="                          'reconciliado')" ;;
    tregua_outra_chamada) ANC="      RETURN jsonb_build_object('ok', false,
        'espera_ms', ceil(extract(epoch FROM (r.em_voo_ate - v_agora + c_tregua)) * 1000)::bigint);"; SUB="      RETURN jsonb_build_object('ok', true, 'espera_ms', 0);" ;;
    tregua_sem_intervalo) ANC="  c_tregua constant interval := interval '61 seconds';"; SUB="  c_tregua constant interval := interval '0 seconds';" ;;
    tregua_liberar_qualquer) ANC="  IF NOT FOUND OR r.em_voo_chamada IS DISTINCT FROM p_chamada OR r.em_voo_execucao IS DISTINCT FROM p_execucao THEN"; SUB="  IF NOT FOUND THEN" ;;
    tregua_vencido_livre) ANC="    r.ultima_fim := greatest(coalesce(r.ultima_fim, r.em_voo_ate), r.em_voo_ate);"; SUB="    r.ultima_fim := r.ultima_fim;" ;;
    tregua_redundant) ANC="         bloqueado_ate = CASE WHEN p_redundant THEN"; SUB="         bloqueado_ate = CASE WHEN false THEN" ;;
    tregua_sem_for_update) ANC="   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash
   FOR UPDATE;
  IF NOT FOUND THEN"; SUB="   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash;
  IF NOT FOUND THEN" ;;
    canon_conta) ANC="  IF p_conta IS NULL OR p_conta !~ '^[A-Z]{2,10}\$' THEN"; SUB="  IF p_conta IS NULL OR p_conta !~ '^[A-Za-z]{2,10}\$' THEN" ;;
    canon_chave_extra) ANC="    IF cardinality(v_chaves) = 0 OR NOT (v_chaves <@ ARRAY['cChaveNfe', 'nIdReceb']) THEN"; SUB="    IF cardinality(v_chaves) = 0 THEN" ;;
    premissa_off) ANC="  IF current_user <> 'postgres'
     AND (NEW.cnpj_emitente IS DISTINCT FROM OLD.cnpj_emitente"; SUB="  IF false
     AND (NEW.cnpj_emitente IS DISTINCT FROM OLD.cnpj_emitente" ;;
    nfe05_off) ANC="        RAISE EXCEPTION 'importar_nfe_recebimento: reparo com CNPJ do emitente"; SUB="        RAISE NOTICE 'importar_nfe_recebimento: reparo com CNPJ do emitente" ;;
    rls_staff) ANC="DROP POLICY IF EXISTS staff_select_nfe_efetivacao_tentativas ON public.nfe_efetivacao_tentativas;"; SUB="SELECT 1;"
      ANC2="          WHERE polrelid = 'public.nfe_efetivacao_tentativas'::regclass) IS DISTINCT FROM 'select_nfe_efetivacao_por_armazem:r' THEN"
      SUB2="          WHERE polrelid = 'public.nfe_efetivacao_tentativas'::regclass) IS NULL THEN" ;;
    pre_claim) ANC="      RAISE EXCEPTION 'PRE FALHOU: % vivo"; SUB="      RAISE NOTICE 'PRE ignorado: % vivo" ;;
    pre_intencao) ANC="      RAISE EXCEPTION 'PRE FALHOU: % intenção(ões)"; SUB="      RAISE NOTICE 'PRE ignorado: % intenção(ões)" ;;
    md5_pos_pega) ANC="    RAISE EXCEPTION 'intenção sem itens pretendidos' USING ERRCODE = 'RCB15';"; SUB="    RAISE EXCEPTION 'intencao sem itens pretendidos' USING ERRCODE = 'RCB15';"; ANC4="" ;;
    allowlist_pos_pega) ANC="      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', to_regprocedure(r.assinatura), g.grantee::regrole::text);"; SUB="      NULL;"; ANC4="" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  # SO="a b": roda só essas sabotagens (diagnóstico local; o CI roda todas).
  if [ -n "${SO:-}" ]; then case " $SO " in *" $s "*) ;; *) continue ;; esac; fi
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  [ "$(ANC="$ANC" perl -0ne 'my $n = () = /\Q$ENV{ANC}\E/g; print $n' "$esp")" = 1 ] || { echo "INFRA: âncora da sabotagem '$s' não é única no arquivo"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  for k in 2 3 4; do
    a="ANC$k"; b="SUB$k"
    [ -n "${!a}" ] || continue
    grep -qF -- "$(printf '%s' "${!a}" | head -1)" "$esp" || { echo "INFRA: âncora $k da sabotagem '$s' não existe"; exit 3; }
    cp "$esp" "$esp.antes"
    ANC="${!a}" SUB="${!b}" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/g' "$esp"
    ! cmp -s "$esp" "$esp.antes" || { echo "INFRA: âncora $k da sabotagem '$s' não mudou nada"; exit 3; }
  done
  suite "$esp" "SABOTAGEM $s" >"$log" 2>&1 || true
  grep -E "^  ── " "$log" | cut -c1-200 || { echo "  → INFRA: a suíte de '$s' não terminou"; tail -c 400 "$log"; exit 3; }
  msg="$(msg_a00 "$s")"
  if [ "$alvo" = A00 ] && [ -z "$msg" ]; then echo "INFRA: sabotagem '$s' mira A00 sem mensagem esperada"; exit 3; fi
  if [ "$alvo" != A00 ] && ! grep -q "^  OK   A00 aplica" "$log"; then
    echo "  → INFRA: o mutante '$s' não aplicou — vermelho não conta"; grep "^  FAIL A00" "$log" | cut -c1-300; exit 3
  fi
  if grep -q "^  FAIL ${alvo} " "$log" && { [ -z "$msg" ] || grep "^  FAIL A00 " "$log" | grep -qF -- "$msg"; }; then
    VERM=$((VERM+1)); echo "  → vermelho em $alvo, como exigido"
  else
    FALS=$((FALS+1)); echo "  → FALSIFICAÇÃO FALHOU: $alvo seguiu verde em $s"
    [ "$alvo" != A00 ] || grep "^  FAIL A00 " "$log" | cut -c1-400
  fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] && { echo "RESULTADO: FALSIFICAÇÃO OK"; exit 0; }
echo "RESULTADO: FALSIFICAÇÃO VERMELHA"; exit 1
