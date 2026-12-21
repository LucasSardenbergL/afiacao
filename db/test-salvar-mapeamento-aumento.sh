#!/usr/bin/env bash
# Prova PG17 de salvar_mapeamento_aumento (migration 20261221142219) — com falsificação.
# Invariante central: o "Salvar" do mapeamento é TUDO-OU-NADA. Antes eram DELETE e INSERT em duas
# chamadas do front; falha no INSERT deixava o item de aumento SEM mapeamento nenhum.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5462}"
SLUG="salvar-mapeamento-aumento"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -q -tA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
ALTER ROLE service_role BYPASSRLS;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

# ── ZONA 1: pré-requisitos (forma da PROD: colunas, FK cascade, UNIQUE) + RLS "master" ──
MASTER='11111111-1111-1111-1111-111111111111'
FORA='22222222-2222-2222-2222-222222222222'
# LEITOR: pode EDITAR o item (passa na trava) mas só LÊ o mapeamento — exercita a RLS do
# mapeamento sozinha e o ramo da postcondição "gravou X de Y".
LEITOR='33333333-3333-3333-3333-333333333333'
P -q <<SQL
CREATE TABLE public.fornecedor_aumento_item (id bigint PRIMARY KEY, categoria_fornecedor text);
CREATE TABLE public.categoria_aumento_familia_mapeamento (
  id bigserial PRIMARY KEY,
  aumento_item_id bigint NOT NULL REFERENCES public.fornecedor_aumento_item(id) ON DELETE CASCADE,
  familia_omie text NOT NULL,
  sku_codigo_omie_especifico bigint,
  criado_em timestamptz DEFAULT now(),
  CONSTRAINT uq_mapeamento UNIQUE (aumento_item_id, familia_omie, sku_codigo_omie_especifico));
ALTER TABLE public.fornecedor_aumento_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.categoria_aumento_familia_mapeamento ENABLE ROW LEVEL SECURITY;
CREATE POLICY master ON public.fornecedor_aumento_item FOR ALL TO authenticated
  USING (auth.uid() IN ('$MASTER'::uuid, '$LEITOR'::uuid)) WITH CHECK (auth.uid() IN ('$MASTER'::uuid, '$LEITOR'::uuid));
CREATE POLICY leitor_le ON public.categoria_aumento_familia_mapeamento FOR SELECT TO authenticated
  USING (auth.uid() = '$LEITOR'::uuid);
CREATE POLICY master ON public.categoria_aumento_familia_mapeamento FOR ALL TO authenticated
  USING (auth.uid() = '$MASTER'::uuid) WITH CHECK (auth.uid() = '$MASTER'::uuid);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.fornecedor_aumento_item, public.categoria_aumento_familia_mapeamento TO authenticated, anon;
GRANT USAGE ON SEQUENCE public.categoria_aumento_familia_mapeamento_id_seq TO authenticated;
-- Gatilho de TESTE: família 'BOOM' faz o INSERT falhar DEPOIS do DELETE (prova de atomicidade).
CREATE FUNCTION public._boom() RETURNS trigger LANGUAGE plpgsql AS \$t\$
BEGIN IF NEW.familia_omie = 'BOOM' THEN RAISE EXCEPTION 'boom de teste' USING ERRCODE = 'XX001'; END IF; RETURN NEW; END \$t\$;
CREATE TRIGGER boom BEFORE INSERT ON public.categoria_aumento_familia_mapeamento FOR EACH ROW EXECUTE FUNCTION public._boom();
SQL

# ── ZONA 2: a migration REAL ──
MIG="$REPO_ROOT/supabase/migrations/20261221142219_salvar_mapeamento_aumento.sql"
P -q -f "$MIG" 2>/dev/null
echo "migration aplicada: $(basename "$MIG")"

# ── ZONA 3: seeds (resetáveis) ──
reset() {
  P -q <<'SQL'
TRUNCATE public.categoria_aumento_familia_mapeamento, public.fornecedor_aumento_item;
INSERT INTO public.fornecedor_aumento_item (id, categoria_fornecedor) VALUES (1, 'SELADORES'), (2, 'VERNIZES');
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie, sku_codigo_omie_especifico) VALUES
  (1, 'F_ANTIGA', NULL), (1, 'F_SKU', 500), (2, 'OUTRO_ITEM', NULL);
SQL
}
# Chama como usuário (RLS ativa). Devolve `gravados` ou `ERRO:<SQLSTATE>`.
chama() { # $1 item  $2 linhas-json  [$3 uid]
  local out
  out=$("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -q -tA \
        -c "SET test.uid='${3:-$MASTER}'; SET ROLE authenticated;
            SELECT public.salvar_mapeamento_aumento($1, '$2'::jsonb)->>'gravados';" 2>&1) || true
  local estado; estado=$(printf '%s' "$out" | grep -oE 'ERROR:  [0-9A-Z]{5}' | head -1 | cut -c9-)
  if [ -n "$estado" ]; then echo "ERRO:$estado"; else echo "$out"; fi
}
mapa() { # retrato normalizado do mapeamento de um item
  Pq -c "SELECT coalesce(string_agg(familia_omie||':'||coalesce(sku_codigo_omie_especifico::text,'*'), ' '
           ORDER BY familia_omie, sku_codigo_omie_especifico NULLS FIRST), '(vazio)')
           FROM public.categoria_aumento_familia_mapeamento WHERE aumento_item_id=$1;"
}
INTACTO="F_ANTIGA:* F_SKU:500"

# ── ZONA 4: asserts (funções, para a falsificação re-rodar) ──
A1_feliz() {
  reset
  eq "A1 caminho feliz grava 3 linhas" \
     "$(chama 1 '[{"familia_omie":"F3","sku_codigo_omie_especifico":null},{"familia_omie":"F4","sku_codigo_omie_especifico":7},{"familia_omie":" F4 ","sku_codigo_omie_especifico":8}]')" "3"
  eq "A1 mapeamento SUBSTITUÍDO (antigos saem, trim aplicado)" "$(mapa 1)" "F3:* F4:7 F4:8"
  eq "A1 outro item intocado" "$(mapa 2)" "OUTRO_ITEM:*"
}
A2_atomico() {
  reset
  eq "A2 falha no INSERT (depois do DELETE) devolve o erro" \
     "$(chama 1 '[{"familia_omie":"F_OK","sku_codigo_omie_especifico":null},{"familia_omie":"BOOM","sku_codigo_omie_especifico":null}]')" "ERRO:XX001"
  eq "A2 mapeamento anterior INTACTO (o DELETE voltou junto)" "$(mapa 1)" "$INTACTO"
}
A3_mistura() {
  reset
  eq "A3 família inteira + SKU específico na mesma família é recusado" \
     "$(chama 1 '[{"familia_omie":"F","sku_codigo_omie_especifico":null},{"familia_omie":"F","sku_codigo_omie_especifico":9}]')" "ERRO:22023"
  eq "A3 nada gravado" "$(mapa 1)" "$INTACTO"
}
A4_inexistente() {
  reset
  eq "A4 item inexistente é P0002 (não 'nada a fazer')" "$(chama 999 '[]')" "ERRO:P0002"
}
A5_rls() {
  reset
  local r; r=$(chama 1 '[{"familia_omie":"INVASOR","sku_codigo_omie_especifico":null}]' "$FORA")
  eq "A5 usuário sem policy no item morre na trava (P0002)" "$r" "ERRO:P0002"
  eq "A5 nada gravado pelo usuário de fora" "$(mapa 1)" "$INTACTO"
}
A5b_rls_mapeamento() {
  reset
  eq "A5b leitor do mapeamento NÃO insere (RLS do mapeamento, 42501)" \
     "$(chama 1 '[{"familia_omie":"NOVA","sku_codigo_omie_especifico":null}]' "$LEITOR")" "ERRO:42501"
  eq "A5b nada gravado/apagado pelo leitor" "$(mapa 1)" "$INTACTO"
}
A5c_postcondicao() {
  reset
  # Lista vazia do leitor: o DELETE passa com 0 linhas (RLS filtra), o INSERT não tem o que inserir —
  # sem a postcondição isto responderia "gravados: 0" como SUCESSO com o mapeamento intacto na tela.
  eq "A5c 'remover tudo' que a RLS filtrou é ERRO (postcondição), não sucesso" "$(chama 1 '[]' "$LEITOR")" "ERRO:P0001"
  eq "A5c mapeamento intacto" "$(mapa 1)" "$INTACTO"
}
A6_vazia() {
  reset
  eq "A6 lista vazia é legítima (remove tudo)" "$(chama 1 '[]')" "0"
  eq "A6 item sem mapeamento" "$(mapa 1)" "(vazio)"
}
A7_dedup() {
  reset
  eq "A7 linhas repetidas viram uma" \
     "$(chama 1 '[{"familia_omie":"F","sku_codigo_omie_especifico":null},{"familia_omie":"F"}]')" "1"
  eq "A7 mapeamento deduplicado" "$(mapa 1)" "F:*"
}
A8_sku_invalido() {
  reset
  eq "A8 SKU zero é recusado" "$(chama 1 '[{"familia_omie":"F","sku_codigo_omie_especifico":0}]')" "ERRO:22023"
  eq "A8 SKU texto é recusado" "$(chama 1 '[{"familia_omie":"F","sku_codigo_omie_especifico":"12"}]')" "ERRO:22023"
  eq "A8 SKU fracionário é recusado" "$(chama 1 '[{"familia_omie":"F","sku_codigo_omie_especifico":1.5}]')" "ERRO:22023"
  eq "A8 família vazia é recusada" "$(chama 1 '[{"familia_omie":"  ","sku_codigo_omie_especifico":null}]')" "ERRO:22023"
  eq "A8 payload não-lista é recusado" "$(chama 1 '{"familia_omie":"F"}')" "ERRO:22023"
  eq "A8 nada gravado" "$(mapa 1)" "$INTACTO"
}
A9_acl() {
  eq "A9 INVOKER (não bypassa RLS)" \
     "$(Pq -c "SELECT prosecdef FROM pg_proc WHERE oid='public.salvar_mapeamento_aumento(bigint,jsonb)'::regprocedure")" "f"
  eq "A9 anon NÃO executa" "$(Pq -c "SELECT has_function_privilege('anon','public.salvar_mapeamento_aumento(bigint,jsonb)','EXECUTE')")" "f"
  eq "A9 PUBLIC não executa (authenticated só pelo GRANT)" \
     "$(Pq -c "SELECT count(*) FROM pg_proc p, aclexplode(p.proacl) a WHERE p.oid='public.salvar_mapeamento_aumento(bigint,jsonb)'::regprocedure AND a.grantee=0")" "0"
  eq "A9 authenticated executa" "$(Pq -c "SELECT has_function_privilege('authenticated','public.salvar_mapeamento_aumento(bigint,jsonb)','EXECUTE')")" "t"
}

echo "── asserts ──"
A1_feliz; A2_atomico; A3_mistura; A4_inexistente; A5_rls; A5b_rls_mapeamento; A5c_postcondicao; A6_vazia; A7_dedup; A8_sku_invalido; A9_acl

echo "── idempotência: re-aplicar a migration ──"
if P -q -f "$MIG" >/dev/null 2>&1; then ok "re-aplicar a migration não dá erro"; else bad "re-aplicar a migration falhou"; fi
antes_reaplicar=$FAIL; A1_feliz >/dev/null
if [ "$FAIL" -eq "$antes_reaplicar" ]; then ok "após re-aplicar, A1 segue verde"; else bad "após re-aplicar, A1 ficou vermelho"; fi

# ── Falsificação: sabota UMA camada da FUNÇÃO, exige vermelho no assert dela, restaura. ──
# O bloco DO $post$ sai da versão sabotada: ele EXECUTA a função e abortaria a sabotagem de
# NOT FOUND — o que deixaria a função boa no lugar e aprovaria tudo (falsificação sem dente).
SAB="$(dirname "$DATA")/sabotada.sql"
sabota() { # $1 rótulo  $2 trecho(old)  $3 new  $4 função-assert
  python3 - "$MIG" "$SAB" "$2" "$3" <<'PY'
import sys, re
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
if s.count(old) < 1:
    sys.exit("sabotagem nao encontrou o trecho: " + old)
s = s.replace(old, new)
s = re.sub(r"DO \$post\$.*?\$post\$;", "", s, flags=re.S)
open(dst, 'w').write(s)
PY
  P -q -f "$SAB" >/dev/null 2>&1 || { bad "FALSIFICAÇÃO $1: a versão sabotada nem aplicou"; return; }
  local antes=$FAIL
  "$4" >/dev/null
  if [ "$FAIL" -gt "$antes" ]; then
    FAIL=$antes; ok "FALSIFICAÇÃO $1: o assert ficou vermelho com a sabotagem"
  else
    bad "FALSIFICAÇÃO $1: sabotado e o assert seguiu verde — sem dente"
  fi
  P -q -f "$MIG" >/dev/null 2>&1
  local a2=$FAIL; "$4" >/dev/null
  if [ "$FAIL" -eq "$a2" ]; then ok "CONTROLE $1: restaurado, o mesmo assert volta a verde"; else bad "CONTROLE $1: restaurado e seguiu vermelho"; fi
}
echo "── falsificação ──"
sabota "MISTURA" "HAVING bool_or(sku IS NULL) AND bool_or(sku IS NOT NULL)" "HAVING false" A3_mistura
sabota "NOT-FOUND" "IF NOT FOUND THEN" "IF false THEN" A4_inexistente
sabota "SKU-POSITIVO" "OR v_sku_txt::bigint <= 0" "" A8_sku_invalido
sabota "DEDUP" "SELECT DISTINCT p_aumento_item_id" "SELECT p_aumento_item_id" A7_dedup
sabota "INVOKER" "SECURITY INVOKER" "SECURITY DEFINER" A9_acl
sabota "INVOKER-COMPORTAMENTO" "SECURITY INVOKER" "SECURITY DEFINER" A5b_rls_mapeamento
sabota "POSTCONDICAO" "     OR (SELECT count(*) FROM public.categoria_aumento_familia_mapeamento WHERE aumento_item_id = p_aumento_item_id) <> v_esperado THEN" "     THEN" A5c_postcondicao

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
