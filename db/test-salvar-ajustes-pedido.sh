#!/usr/bin/env bash
# Prova PG17 de salvar_ajustes_pedido_sugerido (migration 20261220230000) — com falsificação.
# Invariante central: o Salvar ajustes é TUDO-OU-NADA. Antes eram N UPDATEs de item + 1 do
# cabeçalho, e uma falha no meio deixava o pedido meio alterado.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5461}"
SLUG="salvar-ajustes"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C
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
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

# ── ZONA 1: pré-requisitos (só as colunas que a RPC usa) + RLS "staff" ──
STAFF='11111111-1111-1111-1111-111111111111'
FORA='22222222-2222-2222-2222-222222222222'
P -q <<SQL
CREATE TABLE public.pedido_compra_sugerido (
  id bigint PRIMARY KEY, status text NOT NULL, valor_total numeric NOT NULL DEFAULT 0,
  atualizado_em timestamptz);
CREATE TABLE public.pedido_compra_item (
  id bigint PRIMARY KEY, pedido_id bigint NOT NULL REFERENCES public.pedido_compra_sugerido(id),
  sku_codigo_omie text, qtde_sugerida numeric NOT NULL, qtde_final numeric, preco_unitario numeric,
  valor_linha numeric, ajustado_humano boolean DEFAULT false);
ALTER TABLE public.pedido_compra_sugerido ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_compra_item     ENABLE ROW LEVEL SECURITY;
CREATE POLICY staff ON public.pedido_compra_sugerido FOR ALL TO authenticated
  USING (auth.uid() = '$STAFF'::uuid) WITH CHECK (auth.uid() = '$STAFF'::uuid);
CREATE POLICY staff ON public.pedido_compra_item FOR ALL TO authenticated
  USING (auth.uid() = '$STAFF'::uuid) WITH CHECK (auth.uid() = '$STAFF'::uuid);
GRANT SELECT, UPDATE ON public.pedido_compra_sugerido, public.pedido_compra_item TO authenticated;
SQL

# ── ZONA 2: a migration REAL ──
MIG="$REPO_ROOT/supabase/migrations/20261220230000_salvar_ajustes_pedido_sugerido.sql"
P -q -f "$MIG" 2>/dev/null
echo "migration aplicada: $(basename "$MIG")"

# ── ZONA 3: seeds (resetáveis) ──
reset() {
  P -q <<'SQL'
TRUNCATE public.pedido_compra_item, public.pedido_compra_sugerido;
INSERT INTO public.pedido_compra_sugerido (id, status, valor_total) VALUES
  (1, 'pendente_aprovacao', 999), (2, 'falha_envio', 999), (3, 'disparado', 999), (4, 'pendente_aprovacao', 999),
  (5, 'bloqueado_guardrail', 999);
INSERT INTO public.pedido_compra_item (id, pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES
  (11, 1, 'A', 10, 10, 5), (12, 1, 'B', 4, NULL, NULL), (13, 1, 'C', 3, 3, 2),
  (21, 2, 'D', 2, 2, NULL),
  (31, 3, 'E', 1, 1, 1),
  (41, 4, 'F', 1, 1, 1),
  (51, 5, 'G', 2, 2, 3);
SQL
}
# Chama como staff (RLS ativa) e devolve o campo `codigo` (ou 'ok').
chama() { # $1 pedido  $2 ajustes-json  [$3 uid]
  Pq -c "SET test.uid='${3:-$STAFF}'; SET ROLE authenticated;
         SELECT COALESCE(r->>'codigo', CASE WHEN (r->>'ok')::boolean THEN 'ok' END)
           FROM public.salvar_ajustes_pedido_sugerido($1, '$2'::jsonb) r;"
}
itens() { # retrato normalizado dos itens de um pedido
  Pq -c "SELECT string_agg(id||':'||coalesce(round(qtde_final,2)::text,'N')||':'||coalesce(round(preco_unitario,2)::text,'N')
           ||':'||coalesce(round(valor_linha,2)::text,'N')||':'||ajustado_humano, ' ' ORDER BY id)
           FROM public.pedido_compra_item WHERE pedido_id=$1;"
}
total() { Pq -c "SELECT round(valor_total,2) FROM public.pedido_compra_sugerido WHERE id=$1;"; }

# ── ZONA 4: asserts (funções, para a falsificação re-rodar) ──
A1_feliz() {
  reset
  local r; r=$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":20},{"item_id":12,"qtde_esperada":null,"qtde_final":4,"preco_unitario":2.5}]')
  eq "A1 caminho feliz responde ok" "$r" "ok"
  eq "A1 itens: qtd/preço/valor_linha gravados, item não editado intacto" "$(itens 1)" \
     "11:20.00:5.00:100.00:true 12:4.00:2.50:10.00:true 13:3.00:2.00:N:false"
  eq "A1 total recomputado no servidor (20×5 + 4×2,5 + 3×2)" "$(total 1)" "116.00"
}
A2_custo_desconhecido() {
  reset
  chama 1 '[{"item_id":12,"qtde_esperada":null,"qtde_final":6}]' >/dev/null
  eq "A2 sem custo: valor_linha NULL (ausente ≠ zero)" "$(itens 1)" \
     "11:10.00:5.00:N:false 12:6.00:N:N:true 13:3.00:2.00:N:false"
}
A3_conflito_nada_gravado() {
  reset
  local r; r=$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":20},{"item_id":13,"qtde_esperada":7,"qtde_final":9}]')
  eq "A3 CAS perdido no 2º item → conflito" "$r" "conflito"
  eq "A3 NENHUM item gravado (nem o 1º, que passaria sozinho)" "$(itens 1)" \
     "11:10.00:5.00:N:false 12:N:N:N:false 13:3.00:2.00:N:false"
  eq "A3 total intacto" "$(total 1)" "999.00"
}
A4_cabecalho_falha_desfaz_itens() {
  # O bug original: itens gravam, cabeçalho falha. Um trigger que ENGOLE o UPDATE do cabeçalho
  # (BEFORE → NULL) faz ROW_COUNT=0; a RPC tem de abortar e os itens têm de voltar.
  reset
  P -q -c "CREATE FUNCTION public._engole() RETURNS trigger LANGUAGE plpgsql AS \$f\$ BEGIN RETURN NULL; END \$f\$;
           CREATE TRIGGER engole BEFORE UPDATE ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION public._engole();"
  local saida
  if saida=$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":20}]' 2>&1); then
    bad "A4 cabeçalho não gravou e a RPC devolveu sucesso ($saida)"
  else
    case "$saida" in
      *"não gravou — abortado sem gravar nada"*) ok "A4 cabeçalho não gravou → a RPC abortou com o RAISE do cabeçalho";;
      *) bad "A4 abortou por OUTRO motivo: $saida";;
    esac
  fi
  P -q -c "DROP TRIGGER engole ON public.pedido_compra_sugerido; DROP FUNCTION public._engole();"
  eq "A4 item 11 voltou (nada meio-gravado)" "$(itens 1)" \
     "11:10.00:5.00:N:false 12:N:N:N:false 13:3.00:2.00:N:false"
}
A5_status() {
  reset
  eq "A5 pedido disparado não aceita ajuste" "$(chama 3 '[{"item_id":31,"qtde_esperada":1,"qtde_final":5}]')" "status_nao_editavel"
  eq "A5 disparado intacto" "$(itens 3)" "31:1.00:1.00:N:false"
  eq "A5 falha_envio recusa ajuste só de quantidade" "$(chama 2 '[{"item_id":21,"qtde_esperada":2,"qtde_final":5}]')" "status_nao_editavel"
  eq "A5 falha_envio recusa ajuste SEM custo mesmo com a quantidade igual" "$(chama 2 '[{"item_id":21,"qtde_esperada":2,"qtde_final":2}]')" "status_nao_editavel"
  eq "A5 falha_envio aceita custo" "$(chama 2 '[{"item_id":21,"qtde_esperada":2,"qtde_final":2,"preco_unitario":3}]')" "ok"
  eq "A5 falha_envio gravou o custo" "$(itens 2)" "21:2.00:3.00:6.00:true"
}
A5b_falha_envio_qtd() {
  reset
  eq "A5b falha_envio: custo + quantidade nova é recusado (a compra aprovada não muda)" \
     "$(chama 2 '[{"item_id":21,"qtde_esperada":2,"qtde_final":100,"preco_unitario":3}]')" "status_nao_editavel"
  eq "A5b nada gravado" "$(itens 2)" "21:2.00:N:N:false"
}
A5c_guardrail() {
  reset
  eq "A5c bloqueado_guardrail aceita ajuste de quantidade" "$(chama 5 '[{"item_id":51,"qtde_esperada":2,"qtde_final":4}]')" "ok"
  eq "A5c gravou" "$(itens 5)" "51:4.00:3.00:12.00:true"
}
A8_preco_conhecido() {
  reset
  eq "A8 custo já definido no banco: recusa sobrescrever (conflito)" \
     "$(chama 1 '[{"item_id":12,"qtde_esperada":null,"qtde_final":4,"preco_unitario":2},{"item_id":11,"qtde_esperada":10,"qtde_final":10,"preco_unitario":9}]')" "conflito"
  eq "A8 nada gravado (nem o item 12, de custo desconhecido)" "$(itens 1)" "11:10.00:5.00:N:false 12:N:N:N:false 13:3.00:2.00:N:false"
}
A6_validacao() {
  reset
  eq "A6 item de OUTRO pedido" "$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":2},{"item_id":41,"qtde_esperada":1,"qtde_final":2}]')" "item_ausente"
  eq "A6 item repetido" "$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":2},{"item_id":11,"qtde_esperada":10,"qtde_final":3}]')" "ajuste_invalido"
  eq "A6 custo zero" "$(chama 1 '[{"item_id":12,"qtde_esperada":null,"qtde_final":2,"preco_unitario":0}]')" "ajuste_invalido"
  eq "A6 quantidade negativa" "$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":-1}]')" "ajuste_invalido"
  eq "A6 sem qtde_esperada (CAS que não compara nada)" "$(chama 1 '[{"item_id":11,"qtde_final":2}]')" "ajuste_invalido"
  eq "A6 lista vazia" "$(chama 1 '[]')" "sem_ajustes"
  eq "A6 item_id fracionário" "$(chama 1 '[{"item_id":11.5,"qtde_esperada":10,"qtde_final":2}]')" "ajuste_invalido"
  eq "A6 quantidade >= 1e9" "$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":1000000000}]')" "ajuste_invalido"
  eq "A6 nada gravado em nenhuma recusa" "$(itens 1)" "11:10.00:5.00:N:false 12:N:N:N:false 13:3.00:2.00:N:false"
  eq "A6 nem no pedido 4" "$(itens 4)" "41:1.00:1.00:N:false"
}
A7_rls_e_acl() {
  reset
  eq "A7 authenticated sem papel: RLS esconde o pedido" "$(chama 1 '[{"item_id":11,"qtde_esperada":10,"qtde_final":20}]' "$FORA")" "pedido_nao_encontrado"
  eq "A7 e nada gravou" "$(itens 1)" "11:10.00:5.00:N:false 12:N:N:N:false 13:3.00:2.00:N:false"
  local v
  v=$(Pq -c "DO \$t\$ BEGIN
         SET LOCAL ROLE anon;
         PERFORM public.salvar_ajustes_pedido_sugerido(1, '[]'::jsonb);
         RAISE NOTICE 'sentinela-anon-executou';
       EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'sentinela-anon-barrado'; WHEN OTHERS THEN RAISE; END \$t\$;" 2>&1 || true)
  case "$v" in *sentinela-anon-barrado*) ok "A7 anon: permission denied (42501)";; *) bad "A7 anon executou ou erro inesperado: $v";; esac
}

todos() { A1_feliz; A2_custo_desconhecido; A3_conflito_nada_gravado; A4_cabecalho_falha_desfaz_itens; A5_status; A5b_falha_envio_qtd; A5c_guardrail; A6_validacao; A7_rls_e_acl; A8_preco_conhecido; }

echo "── asserts (migration real) ──"
todos

# ── Falsificação: sabota UMA camada, exige vermelho no assert dela, restaura. ──
SAB="$(dirname "$DATA")/sabotada.sql"
sabota() { # $1 rótulo  $2 python-replace(old)  $3 new  $4 função-assert
  python3 - "$MIG" "$SAB" "$2" "$3" <<'PY'
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
if s.count(old) < 1:
    sys.exit("sabotagem nao encontrou o trecho: " + old)
open(dst, 'w').write(s.replace(old, new))
PY
  P -q -f "$SAB" >/dev/null 2>&1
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
sabota "CAS" "AND i.qtde_final IS DISTINCT FROM a.qtde_esperada" "AND false" A3_conflito_nada_gravado
sabota "ALLOWLIST" "v_status NOT IN ('pendente_aprovacao', 'bloqueado_guardrail', 'falha_envio')" \
       "v_status NOT IN ('pendente_aprovacao', 'bloqueado_guardrail', 'falha_envio', 'disparado')" A5_status
sabota "CABECALHO" "RAISE EXCEPTION 'salvar_ajustes_pedido_sugerido: cabeçalho do pedido % não gravou — abortado sem gravar nada', p_pedido_id;" \
       "RETURN jsonb_build_object('ok', true);" A4_cabecalho_falha_desfaz_itens
sabota "PERTENCE" "IF v_achados <> v_n THEN" "IF false THEN" A6_validacao
sabota "FALHA-ENVIO-PRECO" "WHERE a.preco_unitario IS NULL OR a.qtde_final IS DISTINCT FROM a.qtde_esperada" \
       "WHERE a.qtde_final IS DISTINCT FROM a.qtde_esperada" A5_status
sabota "FALHA-ENVIO-QTD" "WHERE a.preco_unitario IS NULL OR a.qtde_final IS DISTINCT FROM a.qtde_esperada" \
       "WHERE a.preco_unitario IS NULL" A5b_falha_envio_qtd
sabota "PRECO-CONHECIDO" "AND i.preco_unitario > 0;" "AND false;" A8_preco_conhecido
sabota "ITEM-ID-INTEIRO" "OR (e->>'item_id') !~ '^[1-9][0-9]{0,17}\$'" "" A6_validacao
sabota "TETO-QTD" "OR a.qtde_final >= 1e9" "" A6_validacao
sabota "VALOR-NULL" "ELSE NULL" "ELSE 0" A2_custo_desconhecido

# A pós-condição tem de RECUSAR a migration com a RPC em DEFINER (bypassaria a RLS).
python3 -c "import sys; s=open(sys.argv[1]).read(); open(sys.argv[2],'w').write(s.replace('SECURITY INVOKER\nSET search_path','SECURITY DEFINER\nSET search_path',1))" "$MIG" "$SAB"
if SAIDA_DEF=$(P -q -f "$SAB" 2>&1); then
  bad "FALSIFICAÇÃO DEFINER: a pós-condição aceitou SECURITY DEFINER"
else
  case "$SAIDA_DEF" in
    *"POST FALHOU [DEFINER]"*) ok "FALSIFICAÇÃO DEFINER: a pós-condição [DEFINER] recusou (ROLLBACK)";;
    *) bad "FALSIFICAÇÃO DEFINER: falhou por OUTRO motivo: $SAIDA_DEF";;
  esac
fi
eq "CONTROLE DEFINER: a função em vigor segue INVOKER" \
   "$(Pq -c "SELECT prosecdef FROM pg_proc WHERE oid='public.salvar_ajustes_pedido_sugerido(bigint,jsonb)'::regprocedure")" "f"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
