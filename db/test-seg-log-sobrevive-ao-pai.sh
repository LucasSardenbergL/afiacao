#!/usr/bin/env bash
# Prova PG17 da migration 20261226210100_seg_log_sobrevive_ao_pai_apagado.sql.
#   bash db/test-seg-log-sobrevive-ao-pai.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5491 bash db/test-seg-log-sobrevive-ao-pai.sh
# Estado de produção (chaves CASCADE, RLS só-inserção e carimba_autoria da 20261226030200) → furo → migration 2x → verde →
# estados recusados → sabotagem. A exclusão do pai roda como authenticated e como service_role.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/log-pai.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5490}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261226210100_seg_log_sobrevive_ao_pai_apagado.sql"
HIST="$REPO_ROOT/supabase/migrations/20261226030200_seg_historico_so_insercao_e_datas_do_servidor.sql"
U=00000000-0000-0000-0000-0000000000a1   # logado

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<SQL
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
CREATE TABLE public.ai_decisions (id uuid PRIMARY KEY, status text NOT NULL DEFAULT 'pending');
CREATE TABLE public.user_tools (id uuid PRIMARY KEY, user_id uuid NOT NULL);
CREATE TABLE public.ai_decision_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  decision_id uuid CONSTRAINT ai_decision_audit_log_decision_id_fkey REFERENCES public.ai_decisions(id) ON DELETE CASCADE,
  action text NOT NULL, performed_by uuid, data_snapshot jsonb DEFAULT '{}', notes text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.order_price_history (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL,
  user_tool_id uuid CONSTRAINT order_price_history_user_tool_id_fkey REFERENCES public.user_tools(id) ON DELETE CASCADE,
  service_type text NOT NULL, unit_price numeric NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated, service_role;
ALTER TABLE public.ai_decisions ENABLE ROW LEVEL SECURITY; ALTER TABLE public.user_tools ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_decision_audit_log ENABLE ROW LEVEL SECURITY; ALTER TABLE public.order_price_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY pai1 ON public.ai_decisions FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY pai2 ON public.user_tools FOR ALL TO authenticated USING (true) WITH CHECK (true);
-- Só-inserção: sem policy de UPDATE nem de DELETE, como em prod depois da 20261226030200.
CREATE POLICY l1 ON public.ai_decision_audit_log FOR SELECT TO authenticated USING (true);
CREATE POLICY l2 ON public.ai_decision_audit_log FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY l3 ON public.order_price_history FOR SELECT TO authenticated USING (true);
CREATE POLICY l4 ON public.order_price_history FOR INSERT TO authenticated WITH CHECK (true);
INSERT INTO public.ai_decisions (id) VALUES ('10000000-0000-0000-0000-000000000001'), ('10000000-0000-0000-0000-000000000002');
INSERT INTO public.user_tools VALUES ('20000000-0000-0000-0000-000000000001', '$U'), ('20000000-0000-0000-0000-000000000002', '$U');
INSERT INTO public.ai_decision_audit_log (decision_id, action, created_at) VALUES ('10000000-0000-0000-0000-000000000001', 'a', '2026-06-01'), ('10000000-0000-0000-0000-000000000002', 'b', '2026-06-01');
INSERT INTO public.order_price_history (user_id, user_tool_id, service_type, unit_price, created_at) VALUES ('$U', '20000000-0000-0000-0000-000000000001', 's1', 10, '2026-06-01'), ('$U', '20000000-0000-0000-0000-000000000002', 's2', 20, '2026-06-01');
SQL
# O gatilho real das duas tabelas (dispara no UPDATE que o SET NULL faz).
# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION private.carimba_autoria/,/^\$function\$;/p' "$HIST" > "$RODADA/carimba.sql"
[ -s "$RODADA/carimba.sql" ] || { echo "HARNESS VERMELHO: não achei carimba_autoria"; exit 1; }
P -q -f "$RODADA/carimba.sql"
P -q -c "CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.ai_decision_audit_log FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
         CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.order_price_history FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria()"

# caso <nome> <uid|svc> <sql> : apaga o pai, depois retrata o log (como dono). Transação desfeita.
RET1="SELECT count(*) || ' soltas=' || count(*) FILTER (WHERE decision_id IS NULL) || ' datas=' || count(*) FILTER (WHERE created_at = '2026-06-01') FROM public.ai_decision_audit_log;"
RET2="SELECT count(*) || ' soltas=' || count(*) FILTER (WHERE user_tool_id IS NULL) || ' datas=' || count(*) FILTER (WHERE created_at = '2026-06-01') || ' soma=' || sum(unit_price) FROM public.order_price_history;"
caso() {
  local uid="$2" papel=authenticated out
  [ "$uid" = svc ] && { uid=""; papel=service_role; }
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
SELECT pg_catalog.set_config('request.jwt.claim.sub', '$uid', true) \gset x_
SET LOCAL ROLE $papel;
$3
RESET ROLE;
$4
ROLLBACK;
SQL
)"; then :; else out=QUEBROU; fi
  echo "$1|$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')" >> "$SAIDA"
}
bateria() {
  SAIDA="$1"; : > "$SAIDA"
  caso equipe_apaga_decisao  "$U" "DELETE FROM public.ai_decisions WHERE id = '10000000-0000-0000-0000-000000000001';" "$RET1"
  caso servidor_purga        svc  "DELETE FROM public.ai_decisions WHERE status = 'pending';" "$RET1"
  caso dono_apaga_ferramenta "$U" "DELETE FROM public.user_tools WHERE id = '20000000-0000-0000-0000-000000000001';" "$RET2"
  caso log_direto_nao_apaga  "$U" "DELETE FROM public.order_price_history; DELETE FROM public.ai_decision_audit_log;" "$RET1 $RET2"
  caso nada_apagado          "$U" "SELECT 1 AS um \gset z_" "$RET1 $RET2"
}
cat > "$RODADA/esperado.txt" <<EOF
equipe_apaga_decisao|2 soltas=1 datas=2
servidor_purga|2 soltas=2 datas=2
dono_apaga_ferramenta|2 soltas=1 datas=2 soma=30
log_direto_nao_apaga|2 soltas=0 datas=2 2 soltas=0 datas=2 soma=30
nada_apagado|2 soltas=0 datas=2 2 soltas=0 datas=2 soma=30
EOF
PASS=0; FAIL=0
confere() {
  local devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$2" | tr -d ' ')" = 5 ] || { echo "  ❌ $1 — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$2" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then echo "  ✅ $1 — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else echo "  ❌ $1 — deviam divergir [$devem], divergiram [$divergiram]"; { diff "$RODADA/esperado.txt" "$2" || true; } | sed 's/^/      /'; FAIL=$((FAIL+1)); fi
}
DEC="equipe_apaga_decisao servidor_purga"
bateria "$RODADA/a.txt"; confere "ANTES (producao): o log some" "$RODADA/a.txt" "$DEC dono_apaga_ferramenta"
P -q --single-transaction -f "$MIG" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/d.txt"; confere "migration 2x" "$RODADA/d.txt" ""

recusa() {
  P -q -c "$2" >/dev/null
  if P -q --single-transaction -f "$MIG" > "$RODADA/rec.log" 2>&1; then echo "  ❌ $1 — aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$3" "$RODADA/rec.log"; then echo "  ✅ $1 — recusou"; PASS=$((PASS+1))
  else echo "  ❌ $1 — outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1)); fi
  P -q -c "$4" >/dev/null
}
FK="ALTER TABLE public.order_price_history DROP CONSTRAINT order_price_history_user_tool_id_fkey"
ADD="ADD CONSTRAINT order_price_history_user_tool_id_fkey FOREIGN KEY (user_tool_id) REFERENCES public.user_tools(id)"
recusa "PRE: chave ausente" "$FK" "PRE: public.order_price_history sem a chave" "ALTER TABLE public.order_price_history $ADD ON DELETE SET NULL"
recusa "PRE: acao inesperada (RESTRICT)" "$FK, $ADD ON DELETE RESTRICT" "PRE: chave order_price_history_user_tool_id_fkey com acao" "$FK, $ADD ON DELETE SET NULL"
recusa "POS: segunda chave que apaga" "ALTER TABLE public.order_price_history ADD CONSTRAINT extra FOREIGN KEY (user_tool_id) REFERENCES public.user_tools(id) ON DELETE CASCADE" \
  "POS: public.order_price_history ainda pode sumir" "ALTER TABLE public.order_price_history DROP CONSTRAINT extra"
recusa "POS: coluna que nao aceita nulo" "ALTER TABLE public.order_price_history ALTER COLUMN user_tool_id SET NOT NULL" \
  "POS: public.order_price_history.user_tool_id nao aceita nulo" "ALTER TABLE public.order_price_history ALTER COLUMN user_tool_id DROP NOT NULL"

P -q -c "$FK, $ADD ON DELETE CASCADE" >/dev/null
bateria "$RODADA/s.txt"; confere "S1 so a ferramenta volta a CASCADE" "$RODADA/s.txt" "dono_apaga_ferramenta"
P -q -c "$FK, $ADD ON DELETE RESTRICT" >/dev/null
bateria "$RODADA/s.txt"; confere "S2 RESTRICT quebraria a exclusao legitima" "$RODADA/s.txt" "dono_apaga_ferramenta"
P -q -c "$FK, $ADD ON DELETE SET NULL" >/dev/null
bateria "$RODADA/f.txt"; confere "restaurada" "$RODADA/f.txt" ""
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
