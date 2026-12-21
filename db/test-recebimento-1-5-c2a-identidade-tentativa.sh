#!/usr/bin/env bash
# test-recebimento-1-5-c2a-identidade-tentativa.sh — prova EXECUTADA do PR 1.5-C2a do Recebimento
# (db/2026-12-20-recebimento-1-5-c2a-identidade-tentativa.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com nfe_recebimentos/itens/falhas como na PROD (psql-ro 2026-12-20), a trigger de
# guarda do 1.3 e a `importar_nfe_recebimento` VIVAS (db/fixtures/*-prod-20261220.sql) e o DEFAULT ACL
# da prod. Aplica o arquivo REAL 2× e prova:
#   · I — o índice único (warehouse_id, omie_id_receb) parcial existe com a definição esperada;
#   · N — NF gêmea vira NFE04 no INSERT e no reparo, sem deixar linha nem item; outro armazém, recebimento
#     nulo e chave nova seguem; OUTRA unicidade relança o 23505 (não vira NFE04);
#   · C — o contador sobe +1 sobre a LINHA, só para o dono do lock (RCB01), e duas sessões concorrentes
#     somam 2 (nenhuma regride);
#   · G — allowlist: anon/authenticated/sandbox_exec não executam (42501); service_role EXECUTA sob a guarda;
#   · P — PRE aborta com import de corpo desconhecido, índice de outra definição e duplicata pré-existente.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no assert
# específico, com a suíte tendo TERMINADO (vermelho por infra não conta).
# Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-20-recebimento-1-5-c2a-identidade-tentativa.sql"
FIX_IMPORTAR="$REPO_ROOT/db/fixtures/importar-nfe-recebimento-prod-20261220.sql"
FIX_GUARDA="$REPO_ROOT/db/fixtures/nfe-conferencia-guarda-nf-prod-20261220.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5497}"
SLUG="recebimento-1-5-c2a"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
for f in "$SQL_REAL" "$FIX_IMPORTAR" "$FIX_GUARDA"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-20) ──
cat > "$WORK/prereq.sql" <<'SQL'
DO $$ BEGIN CREATE ROLE sandbox_exec_fzvklzpomgnyikkfkzai; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- DEFAULT ACL da prod para funções do postgres em public (pg_default_acl, psql-ro 2026-12-20).
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role, sandbox_exec_fzvklzpomgnyikkfkzai;
-- Na prod o service_role tem BYPASSRLS (as edges leem e gravam sob RLS ligada).
ALTER ROLE service_role BYPASSRLS;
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
CREATE TABLE public.nfe_efetivacao_tentativas (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nfe_recebimento_id uuid, fase text);
ALTER TABLE public.nfe_recebimentos ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.nfe_recebimentos, public.nfe_recebimento_itens, public.nfe_importacao_falhas TO service_role;
GRANT SELECT ON public.warehouses TO service_role;
-- O resolvedor de conversão (1.1) fica fora do escopo: stub com a assinatura da prod.
CREATE FUNCTION public.recebimento_resolver_conversao(p_conta text, p_produto_omie_id bigint, p_cnpj text, p_quantidade_nfe numeric, p_data_emissao date, p_evidencia jsonb)
  RETURNS TABLE(r_status text, r_unidade_estoque text, r_quantidade_convertida numeric, r_quantidade_esperada integer, r_conversao_id uuid, r_evidencia jsonb)
  LANGUAGE sql AS $f$ SELECT 'mesma_unidade', 'UN', p_quantidade_nfe, p_quantidade_nfe::integer, NULL::uuid, p_evidencia $f$;
CREATE FUNCTION public.nfe_conferencia_desfecho(uuid) RETURNS text LANGUAGE sql AS $f$ SELECT 'conferido' $f$;
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN NEW.updated_at := now(); RETURN NEW; END $f$;
-- Unicidade SÓ DE TESTE, para provar que o handler do import relança o 23505 que não é o do índice novo.
CREATE UNIQUE INDEX uq_teste_numero_por_armazem ON public.nfe_recebimentos (warehouse_id, numero_nfe);
INSERT INTO public.warehouses (id, code) VALUES
  ('00000000-0000-0000-0000-0000000000b1', 'OB'), ('00000000-0000-0000-0000-0000000000b2', 'CC');
SQL
cat > "$WORK/prereq2.sql" <<'SQL'
CREATE TRIGGER trg_nfe_conferencia_guarda_nf BEFORE INSERT OR DELETE OR UPDATE ON public.nfe_recebimentos FOR EACH ROW EXECUTE FUNCTION nfe_conferencia_guarda_nf();
CREATE TRIGGER update_nfe_recebimentos_updated_at BEFORE UPDATE ON public.nfe_recebimentos FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
-- NF existente: OB, recebimento 9001, com item; e uma NF SEM itens e sem recebimento (reparável).
INSERT INTO public.nfe_recebimentos (id, warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, omie_id_receb, efetivacao_erro, efetivacao_lock_at) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000b1', '101', '11111111111111111111111111111111111111111101', '1', 9001, 'motivo velho', '2026-12-20 10:00:00+00'),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000b1', '102', '11111111111111111111111111111111111111111102', '1', NULL, NULL, NULL);
INSERT INTO public.nfe_recebimento_itens (nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe)
  VALUES ('00000000-0000-0000-0000-0000000000a1', 1, 'x', 'UN', 1);
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
# Negativo: passa só com a SQLSTATE ESPERADA (outra qualquer, ou nenhuma, = vermelho). Grava a mensagem.
espera_sqlstate() { # <id> <sqlstate> <sql>
  local out
  out="$(P -tA -c "DO \$t\$ BEGIN $3; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'pegou-o-esperado: %', SQLERRM; END \$t\$" 2>&1 || true)"
  printf '%s' "$out" > "$WORK/ultimo-erro.txt"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $2)";; *) bad "$1" "esperava SQLSTATE $2: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
}
A1="'00000000-0000-0000-0000-0000000000a1'::uuid"; A2="'00000000-0000-0000-0000-0000000000a2'::uuid"
LK="'2026-12-20 10:00:00+00'::timestamptz"
OB="00000000-0000-0000-0000-0000000000b1"; CC="00000000-0000-0000-0000-0000000000b2"
ITENS="'[{\"sequencia\":1,\"descricao\":\"x\",\"unidade_nfe\":\"UN\",\"quantidade_nfe\":1}]'::jsonb"
cab() { # <chave 2 dígitos finais> <armazém> <receb|null> [numero]
  echo "jsonb_build_object('chave_acesso', '111111111111111111111111111111111111111111$1', 'warehouse_id', '$2', 'numero_nfe', '${4:-9$1}', 'cnpj_emitente', '1', 'omie_id_receb', $3)"
}
imp() { echo "SET LOCAL ROLE service_role; PERFORM importar_nfe_recebimento($(cab "$@"), $ITENS, 'webhook')"; }
conta_chave() { Pq -c "SELECT (SELECT count(*) FROM nfe_recebimentos WHERE chave_acesso = '111111111111111111111111111111111111111111$1') || ':' || (SELECT count(*) FROM nfe_recebimento_itens i JOIN nfe_recebimentos n ON n.id = i.nfe_recebimento_id WHERE n.chave_acesso = '111111111111111111111111111111111111111111$1')"; }
INDEXDEF='CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos USING btree (warehouse_id, omie_id_receb) WHERE (omie_id_receb IS NOT NULL)'

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2"
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -f "$FIX_IMPORTAR" >/dev/null
  P -q -f "$FIX_GUARDA" >/dev/null
  P -q -f "$WORK/prereq2.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"

  if P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(tr '\n' ' ' < "$WORK/a00.log" | cut -c1-300)"; fi
  if P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(tr '\n' ' ' < "$WORK/a01.log" | cut -c1-300)"; fi

  # ── I: índice ──
  eq "I1 índice único parcial com a definição esperada" \
     "$(Pq -c "SELECT pg_get_indexdef(to_regclass('public.uq_nfe_recebimentos_armazem_receb'))")" "$INDEXDEF"

  # ── N: NF gêmea no import ──
  espera_sqlstate "N1 chave nova com o recebimento de outra NF do mesmo armazém → NFE04" NFE04 "$(imp 03 "$OB" 9001)"
  case "$(cat "$WORK/ultimo-erro.txt")" in
    *"recebimento 9001 do Omie ja esta na NF 101 (chave 11111111111111111111111111111111111111111101)"*) ok "N2 mensagem nomeia o recebimento e a NF que já o tem";;
    *) bad "N2" "mensagem sem a NF gêmea: $(tr '\n' ' ' < "$WORK/ultimo-erro.txt" | cut -c1-200)";;
  esac
  eq "N3 a gêmea não deixa cabeçalho nem item" "$(conta_chave 03)" "0:0"
  espera_sqlstate "N4 reparo (NF sem itens) com o recebimento de outra NF → NFE04" NFE04 "$(imp 02 "$OB" 9001 102)"
  eq "N5 o reparo recusado não grava o recebimento nem itens" \
     "$(Pq -c "SELECT coalesce(omie_id_receb::text, 'null') || ':' || coalesce(reparada_origem, 'null') || ':' || (SELECT count(*) FROM nfe_recebimento_itens WHERE nfe_recebimento_id = $A2) FROM nfe_recebimentos WHERE id = $A2")" "null:null:0"
  eq "N6 mesmo recebimento em OUTRO armazém (outra conta) importa" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT importar_nfe_recebimento($(cab 04 "$CC" 9001), $ITENS, 'webhook')->>'resultado'; COMMIT;" | grep -vx 'BEGIN\|COMMIT\|SET')" "importada"
  eq "N7 recebimento nulo em duas NFs do mesmo armazém importa" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT (importar_nfe_recebimento($(cab 05 "$OB" NULL), $ITENS, 'sync')->>'resultado') || ',' || (importar_nfe_recebimento($(cab 06 "$OB" NULL), $ITENS, 'sync')->>'resultado'); COMMIT;" | grep -vx 'BEGIN\|COMMIT\|SET')" "importada,importada"
  eq "N8 recebimento novo importa (regressão)" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT importar_nfe_recebimento($(cab 07 "$OB" 9007), $ITENS, 'sync')->>'resultado'; COMMIT;" | grep -vx 'BEGIN\|COMMIT\|SET')" "importada"
  espera_sqlstate "N9 OUTRA unicidade (número repetido no armazém) relança 23505, não vira NFE04" 23505 "$(imp 08 "$OB" 9008 101)"
  eq "N10 o reparo legítimo (recebimento livre) segue" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT importar_nfe_recebimento($(cab 02 "$OB" 9002 102), $ITENS, 'sync')->>'resultado'; COMMIT;" | grep -vx 'BEGIN\|COMMIT\|SET')" "reparada"

  # ── C: contador no primário ──
  eq "C1 dono do lock: 0 → 1, devolve o motivo persistido" \
     "$(Pq -c "SELECT incrementar_tentativa_efetivacao_nfe($A1, $LK)::text")" '{"tentativa": 1, "efetivacao_erro": "motivo velho"}'
  P -q -c "ALTER TABLE nfe_recebimentos DISABLE TRIGGER trg_nfe_conferencia_guarda_nf; UPDATE nfe_recebimentos SET efetivacao_tentativas = 7 WHERE id = $A1; ALTER TABLE nfe_recebimentos ENABLE TRIGGER trg_nfe_conferencia_guarda_nf;" >/dev/null
  eq "C2 soma sobre a LINHA (7 → 8), não sobre o que o chamador leu" \
     "$(Pq -c "SELECT incrementar_tentativa_efetivacao_nfe($A1, $LK)->>'tentativa'")" "8"
  espera_sqlstate "C3 lock de OUTRO → RCB01" RCB01 "PERFORM incrementar_tentativa_efetivacao_nfe($A1, $LK + interval '1 second')"
  eq "C4 o lock alheio não mexe no contador" "$(Pq -c "SELECT efetivacao_tentativas FROM nfe_recebimentos WHERE id = $A1")" "8"
  espera_sqlstate "C5 NF sem lock → RCB01" RCB01 "PERFORM incrementar_tentativa_efetivacao_nfe($A2, $LK)"
  espera_sqlstate "C6 argumento nulo → 22023" 22023 "PERFORM incrementar_tentativa_efetivacao_nfe($A1, NULL)"
  # Duas sessões DISPUTANDO a linha (Codex C2a P2.3): A incrementa e segura a transação até VER a B esperando
  # Lock (pgh_segura_sql); só então solta. B soma sobre o valor CONFIRMADO por A. `VIU=1` prova a disputa —
  # sem ele, B poderia ter rodado depois do commit de A e o 9,10,10 sairia em série.
  ( PGAPPNAME=c7_a P -qtA -c "BEGIN" -c "SELECT incrementar_tentativa_efetivacao_nfe($A1, $LK)->>'tentativa'" \
      -c "$(pgh_segura_sql c7_b 1 5)" -c "SELECT 'VIU=' || n FROM pg_temp.pgh_espera" -c "COMMIT" >"$WORK/s1.out" 2>&1 ) &
  local pid1=$!
  pgh_espera_segurar c7_a "$pid1" P -tA -q
  PGAPPNAME=c7_b P -qtA -c "SELECT incrementar_tentativa_efetivacao_nfe($A1, $LK)->>'tentativa'" >"$WORK/s2.out" 2>&1 || true
  wait "$pid1" || true
  eq "C7 concorrência: A vê 9 e viu B esperando o lock; B vê 10; o banco fica em 10" \
     "$(grep -xE '[0-9]+' "$WORK/s1.out" | head -1),$(grep -xE 'VIU=[0-9]+' "$WORK/s1.out" | head -1),$(grep -xE '[0-9]+' "$WORK/s2.out" | head -1),$(Pq -c "SELECT efetivacao_tentativas FROM nfe_recebimentos WHERE id = $A1")" "9,VIU=1,10,10"

  # ── G: allowlist ──
  espera_sqlstate "G1 anon não executa" 42501 "SET LOCAL ROLE anon; PERFORM incrementar_tentativa_efetivacao_nfe($A1, $LK)"
  espera_sqlstate "G2 authenticated não executa" 42501 "SET LOCAL ROLE authenticated; PERFORM incrementar_tentativa_efetivacao_nfe($A1, $LK)"
  espera_sqlstate "G3 sandbox_exec (default ACL) não executa" 42501 "SET LOCAL ROLE sandbox_exec_fzvklzpomgnyikkfkzai; PERFORM incrementar_tentativa_efetivacao_nfe($A1, $LK)"
  eq "G4 service_role EXECUTA de fato, com a guarda do 1.3 ativa" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT incrementar_tentativa_efetivacao_nfe($A1, $LK)->>'tentativa'; COMMIT;" | grep -xE '[0-9]+')" "11"

  # ── P: PRE ──
  P -q -c "CREATE OR REPLACE FUNCTION public.incrementar_tentativa_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT '{}'::jsonb \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p0.log" 2>&1; then bad "P0" "aplicou sobre incrementar de corpo desconhecido"
  elif grep -q "PRE FALHOU: incrementar_tentativa_efetivacao_nfe já existe com outro corpo" "$WORK/p0.log"; then ok "P0 PRE aborta com incrementar de outro corpo"
  else bad "P0" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p0.log" | cut -c1-200)"; fi
  P -q -c "DROP FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz)" >/dev/null
  P -q -c "CREATE OR REPLACE FUNCTION public.importar_nfe_recebimento(p_cabecalho jsonb, p_itens jsonb, p_origem text) RETURNS jsonb LANGUAGE sql AS \$f\$ SELECT '{}'::jsonb \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre import de corpo desconhecido"
  elif grep -q "PRE FALHOU: importar_nfe_recebimento vivo" "$WORK/p1.log"; then ok "P1 PRE aborta com import de outro corpo"
  else bad "P1" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p1.log" | cut -c1-200)"; fi
  P -q -f "$FIX_IMPORTAR" >/dev/null
  P -q -c "DROP INDEX public.uq_nfe_recebimentos_armazem_receb; CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos (warehouse_id, omie_id_receb)" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p2.log" 2>&1; then bad "P2" "aplicou sobre índice de outra definição"
  elif grep -q "PRE FALHOU: uq_nfe_recebimentos_armazem_receb existe com outra definição" "$WORK/p2.log"; then ok "P2 PRE aborta com índice de outra definição"
  else bad "P2" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p2.log" | cut -c1-200)"; fi
  P -q -c "DROP INDEX public.uq_nfe_recebimentos_armazem_receb" >/dev/null
  P -q -c "ALTER TABLE nfe_recebimentos DISABLE TRIGGER trg_nfe_conferencia_guarda_nf; UPDATE nfe_recebimentos SET omie_id_receb = 9001 WHERE id = $A2; ALTER TABLE nfe_recebimentos ENABLE TRIGGER trg_nfe_conferencia_guarda_nf;" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p3.log" 2>&1; then bad "P3" "aplicou com duplicata pré-existente"
  elif grep -q "PRE FALHOU: 1 recebimento(s) do Omie em mais de uma NF do mesmo armazém" "$WORK/p3.log"; then ok "P3 PRE aborta legível com duplicata (sem 23505 cru)"
  else bad "P3" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p3.log" | cut -c1-200)"; fi

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE ($PASS asserts)"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }
# `nome:ASSERT` — o assert que TEM de ficar vermelho. Sabotagem no corpo de uma função desliga o PÓS de
# md5 dela (senão o PÓS aborta o apply antes do assert rodar); `md5_pos_pega_*` provam que o PÓS pega.
SABOTAGENS="
sem_indice:N1
indice_sem_parcial:I1
indice_so_receb:N6
insert_sem_handler:N1
reparo_sem_handler:N4
handler_engole_tudo:N9
mensagem_sem_gemea:N2
incremento_do_chamador:C2
posse_ignorada:C3
incremento_sem_lock_de_linha:C7
md5_pos_pega_import:A00
md5_pos_pega_incrementar:A00
indice_pos_pega:A00
allowlist_pos_pega:A00
allowlist_e_pos_desligados:G3
pre_aceita_import:P1
pre_aceita_indice:P2
pre_sem_duplicata:P3
"
msg_a00() {
  case "$1" in
    md5_pos_pega_import) echo "POS FALHOU: importar_nfe_recebimento com corpo inesperado" ;;
    md5_pos_pega_incrementar) echo "POS FALHOU: incrementar_tentativa_efetivacao_nfe com corpo inesperado" ;;
    indice_pos_pega) echo "POS FALHOU: uq_nfe_recebimentos_armazem_receb ausente" ;;
    allowlist_pos_pega) echo "POS FALHOU: EXECUTE de incrementar_tentativa_efetivacao_nfe fora da allowlist" ;;
    *) echo "" ;;
  esac
}
MD5_IMP="$(grep -m1 -F "  IF v_md5 IS DISTINCT FROM '" "$SQL_REAL" | sed 's/^ *//')"
MD5_INC="$(grep -F "  IF v_md5 IS DISTINCT FROM '" "$SQL_REAL" | sed -n 2p | sed 's/^ *//')"
IDX_CREATE="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_recebimentos_armazem_receb
  ON public.nfe_recebimentos (warehouse_id, omie_id_receb)
  WHERE omie_id_receb IS NOT NULL;"
IDX_POS="       AND i.indisunique AND i.indisvalid AND i.indisready
       AND pg_catalog.pg_get_indexdef(i.indexrelid) = 'CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos USING btree (warehouse_id, omie_id_receb) WHERE (omie_id_receb IS NOT NULL)'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU"
IDX_PRE="       AND pg_catalog.pg_get_indexdef(i.indexrelid) = 'CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos USING btree (warehouse_id, omie_id_receb) WHERE (omie_id_receb IS NOT NULL)'
  ) THEN
    RAISE EXCEPTION 'PRE FALHOU"
ACL_LOOP="    EXECUTE format('REVOKE ALL ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) FROM %I', r.grantee::regrole::text);"
HANDLER_INS="    EXCEPTION WHEN unique_violation THEN"
HANDLER_REP="      EXCEPTION WHEN unique_violation THEN"
# shellcheck disable=SC2034  # ANC2/SUB2/ANC3/SUB3 são lidas por indireção (${!a}) no laço das sabotagens
ancora_de() {
  ANC2=""; SUB2=""; ANC3=""; SUB3=""
  case "$1" in
    sem_indice) ANC="$IDX_CREATE"; SUB="SELECT 1;"; ANC2="$IDX_POS"; SUB2="       AND false
  ) AND false THEN
    RAISE EXCEPTION 'POS FALHOU" ;;
    indice_sem_parcial) ANC="$IDX_CREATE"; SUB="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_recebimentos_armazem_receb
  ON public.nfe_recebimentos (warehouse_id, omie_id_receb);"; ANC2="$IDX_POS"; SUB2="       AND false
  ) AND false THEN
    RAISE EXCEPTION 'POS FALHOU" ;;
    indice_so_receb) ANC="$IDX_CREATE"; SUB="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_recebimentos_armazem_receb
  ON public.nfe_recebimentos (omie_id_receb)
  WHERE omie_id_receb IS NOT NULL;"; ANC2="$IDX_POS"; SUB2="       AND false
  ) AND false THEN
    RAISE EXCEPTION 'POS FALHOU" ;;
    insert_sem_handler) ANC="$HANDLER_INS"; SUB="    EXCEPTION WHEN SQLSTATE 'ZZ998' THEN" ;;
    reparo_sem_handler) ANC="$HANDLER_REP"; SUB="      EXCEPTION WHEN SQLSTATE 'ZZ998' THEN" ;;
    handler_engole_tudo) ANC="      IF v_restricao IS DISTINCT FROM 'uq_nfe_recebimentos_armazem_receb' THEN
        RAISE;"; SUB="      IF false THEN
        RAISE;" ;;
    mensagem_sem_gemea) ANC="         AND n.chave_acesso <> v_chave
       LIMIT 1;
      RAISE EXCEPTION"; SUB="         AND false
       LIMIT 1;
      RAISE EXCEPTION" ;;
    incremento_do_chamador) ANC="     SET efetivacao_tentativas = efetivacao_tentativas + 1"; SUB="     SET efetivacao_tentativas = 1" ;;
    posse_ignorada) ANC="   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts
  RETURNING"; SUB="   WHERE id = p_nfe_id
  RETURNING" ;;
    incremento_sem_lock_de_linha) ANC="  UPDATE public.nfe_recebimentos
     SET efetivacao_tentativas = efetivacao_tentativas + 1
   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts
  RETURNING efetivacao_tentativas, efetivacao_erro INTO v_tentativa, v_erro;"; SUB="  SELECT efetivacao_tentativas + 1, efetivacao_erro INTO v_tentativa, v_erro
    FROM public.nfe_recebimentos WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts;
  PERFORM pg_sleep(0.3);
  UPDATE public.nfe_recebimentos SET efetivacao_tentativas = v_tentativa
   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts;" ;;
    md5_pos_pega_import) ANC="      RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % deste armazem"; SUB="      RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % neste armazem" ;;
    md5_pos_pega_incrementar) ANC="    RAISE EXCEPTION 'lock da NF não é desta execução' USING ERRCODE = 'RCB01';"; SUB="    RAISE EXCEPTION 'lock da NF nao e desta execucao' USING ERRCODE = 'RCB01';" ;;
    indice_pos_pega) ANC="$IDX_CREATE"; SUB="SELECT 1;" ;;
    allowlist_pos_pega) ANC="$ACL_LOOP"; SUB="    NULL;" ;;
    allowlist_e_pos_desligados) ANC="$ACL_LOOP"; SUB="    NULL;"; ANC2="  IF v_fora IS NOT NULL THEN"; SUB2="  IF false THEN"
                                ANC3="    IF has_function_privilege(v_md5, "; SUB3="    IF false AND has_function_privilege(v_md5, " ;;
    pre_aceita_import) ANC="RAISE EXCEPTION 'PRE FALHOU: importar_nfe_recebimento vivo"; SUB="RAISE NOTICE 'x" ;;
    pre_aceita_indice) ANC="$IDX_PRE"; SUB="       AND true
  ) AND false THEN
    RAISE EXCEPTION 'PRE FALHOU" ;;
    pre_sem_duplicata) ANC="  IF v_dup > 0 THEN"; SUB="  IF false THEN" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
  # Sabotagem no CORPO de uma função: o PÓS de md5 dela pegaria primeiro — desliga-o.
  case "$1" in
    insert_sem_handler|reparo_sem_handler|handler_engole_tudo|mensagem_sem_gemea) ANC3="$MD5_IMP"; SUB3="IF false THEN" ;;
    incremento_do_chamador|posse_ignorada|incremento_sem_lock_de_linha) ANC3="$MD5_INC"; SUB3="IF false THEN" ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  grep -qF -- "$(printf '%s' "$ANC" | head -1)" "$esp" || { echo "INFRA: âncora da sabotagem '$s' não existe no arquivo"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  for k in 2 3; do
    a="ANC$k"; b="SUB$k"
    [ -n "${!a}" ] || continue
    grep -qF -- "$(printf '%s' "${!a}" | head -1)" "$esp" || { echo "INFRA: âncora $k da sabotagem '$s' não existe"; exit 3; }
    cp "$esp" "$esp.antes"
    ANC="${!a}" SUB="${!b}" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/g' "$esp"
    ! cmp -s "$esp" "$esp.antes" || { echo "INFRA: âncora $k da sabotagem '$s' não mudou nada"; exit 3; }
  done
  suite "$esp" "SABOTAGEM $s" >"$log" 2>&1 || true
  # Vermelho só conta se a suíte TERMINOU (linha de resumo): morte por infra ≠ mutação pega.
  grep -E "^  ── " "$log" | cut -c1-200 || { echo "  → INFRA: a suíte de '$s' não terminou"; tail -c 400 "$log"; exit 3; }
  msg="$(msg_a00 "$s")"
  if [ "$alvo" = A00 ] && [ -z "$msg" ]; then echo "INFRA: sabotagem '$s' mira A00 sem mensagem esperada"; exit 3; fi
  # Mutante de COMPORTAMENTO só conta se aplicou (A00 OK): o vermelho tem de ser do assert, não de infra.
  if [ "$alvo" != A00 ] && ! grep -q "^  OK   A00 aplica" "$log"; then
    echo "  → INFRA: o mutante '$s' não aplicou — vermelho não conta"; grep "^  FAIL A00" "$log" | cut -c1-300; exit 3
  fi
  if grep -q "^  FAIL ${alvo} " "$log" && { [ -z "$msg" ] || grep "^  FAIL A00 " "$log" | grep -qF -- "$msg"; }; then
    VERM=$((VERM+1)); echo "  → vermelho em $alvo, como exigido"
  else
    FALS=$((FALS+1)); echo "  → FALSIFICAÇÃO FALHOU: $alvo seguiu verde em $s"
  fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] && { echo "RESULTADO: FALSIFICAÇÃO OK"; exit 0; }
echo "RESULTADO: FALSIFICAÇÃO VERMELHA"; exit 1
