#!/usr/bin/env bash
# Prova PG17 da migration 20261226220000_seg_historicos_gravados_so_pelo_servidor.sql
#   bash db/test-seg-historicos-so-servidor.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5593 bash db/test-seg-historicos-so-servidor.sh
#
# Roteiro: policies de PRODUÇÃO de hoje → a bateria mostra que a equipe escreve → migration 2x → só o servidor escreve e
# quem lia continua lendo → PRE e PÓS recusam → sabotagens, uma por vez. Cada rodada compara o CONJUNTO de casos que
# divergem do esperado com o que DEVIA divergir (dente e controle na mesma rodada).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/hist-servidor.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5592}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261226220000_seg_historicos_gravados_so_pelo_servidor.sql"

E=00000000-0000-0000-0000-0000000000b1   # employee sem compras
C=00000000-0000-0000-0000-0000000000b2   # employee com compras
K=00000000-0000-0000-0000-0000000000b3   # customer
Q=00000000-0000-0000-0000-0000000000b4   # tem compras sem ser employee/master: so a policy _select_compras lhe da leitura
TABS="sync_reprocess_log sku_leadtime_history health_score_history priority_score_log omie_webhook_events"

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
# Só o que a migration toca: as cinco tabelas (colunas mínimas) e as policies de produção, copiadas de pg_policies.
{
cat <<SQL
SET client_min_messages = warning;
DO \$\$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master'); EXCEPTION WHEN duplicate_object THEN NULL; END \$\$;
CREATE TABLE IF NOT EXISTS public.user_roles (user_id uuid, role public.app_role);
INSERT INTO public.user_roles (user_id, role) VALUES ('$E', 'employee'), ('$C', 'employee'), ('$K', 'customer');
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) \$f\$;
CREATE SCHEMA IF NOT EXISTS private; GRANT USAGE ON SCHEMA private TO authenticated, service_role;
CREATE OR REPLACE FUNCTION private.cap_compras_escrever(p uuid) RETURNS boolean LANGUAGE sql STABLE AS \$f\$ SELECT COALESCE(p IN ('$C', '$Q'), false) \$f\$;
GRANT EXECUTE ON FUNCTION private.cap_compras_escrever(uuid) TO authenticated;
ALTER ROLE service_role BYPASSRLS;
SQL
for t in $TABS; do cat <<SQL
CREATE TABLE public.$t (id int PRIMARY KEY, v text);
INSERT INTO public.$t VALUES (1, 'original');
ALTER TABLE public.$t ENABLE ROW LEVEL SECURITY;
GRANT ALL ON public.$t TO anon, authenticated, service_role;
SQL
done
} | P -q >/dev/null
EQUIPE="((SELECT public.has_role(auth.uid(), 'master')) OR (SELECT public.has_role(auth.uid(), 'employee')))"
COMPRAS="((SELECT private.cap_compras_escrever((SELECT auth.uid()))))"
cat > "$RODADA/hoje.sql" <<SQL
CREATE POLICY "Staff can manage reprocess logs" ON public.sync_reprocess_log FOR ALL USING $EQUIPE WITH CHECK $EQUIPE;
CREATE POLICY staff_sku_leadtime_history_all ON public.sku_leadtime_history FOR ALL TO authenticated USING $COMPRAS WITH CHECK $COMPRAS;
CREATE POLICY staff_sku_leadtime_history_select ON public.sku_leadtime_history FOR SELECT TO authenticated USING $EQUIPE;
CREATE POLICY service_all_sku_leadtime_history ON public.sku_leadtime_history FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY "Staff can manage health history" ON public.health_score_history FOR ALL TO authenticated USING $EQUIPE WITH CHECK $EQUIPE;
CREATE POLICY "Staff can manage priority log" ON public.priority_score_log FOR ALL TO authenticated USING $EQUIPE WITH CHECK $EQUIPE;
CREATE POLICY service_all_omie_webhook_events ON public.omie_webhook_events FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY staff_omie_webhook_events_select ON public.omie_webhook_events FOR SELECT TO authenticated USING $EQUIPE;
CREATE POLICY staff_omie_webhook_events_insert ON public.omie_webhook_events FOR INSERT TO authenticated WITH CHECK $EQUIPE;
CREATE POLICY staff_omie_webhook_events_update ON public.omie_webhook_events FOR UPDATE TO authenticated USING $EQUIPE WITH CHECK $EQUIPE;
CREATE POLICY staff_omie_webhook_events_delete ON public.omie_webhook_events FOR DELETE TO authenticated USING $EQUIPE;
SQL
P -q -f "$RODADA/hoje.sql"

# Cada caso é uma transação desfeita. INSERT recusado pela RLS (42501) vira "nega"; qualquer outro erro derruba a bateria.
bateria() {
  local t quem uid papel f="$RODADA/fila.sql"
  cat > "$f" <<'SQL'
CREATE OR REPLACE FUNCTION public.t_ins(t text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN EXECUTE format('INSERT INTO public.%I VALUES (2, ''forjada'')', t); RETURN 'grava';
EXCEPTION WHEN insufficient_privilege THEN RETURN 'nega'; END $f$;
CREATE OR REPLACE FUNCTION public.t_dml(q text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int; BEGIN EXECUTE q; GET DIAGNOSTICS n = ROW_COUNT; RETURN n::text; END $f$;
SQL
  for t in $TABS; do
    for quem in "equipe:$E:authenticated" "compras:$C:authenticated" "cliente:$K:authenticated" "socompras:$Q:authenticated" "anonimo::anon" "servidor::service_role"; do
      IFS=: read -r nome uid papel <<< "$quem"
      cat >> "$f" <<SQL
BEGIN;
SELECT set_config('request.jwt.claim.sub', '$uid', true) \gset x_
SET LOCAL ROLE $papel;
SELECT '$t.$nome.le|' || count(*) FROM public.$t;
SELECT '$t.$nome.insere|' || public.t_ins('$t');
SELECT '$t.$nome.altera|' || public.t_dml('UPDATE public.$t SET v = ''x'' WHERE id = 1');
SELECT '$t.$nome.apaga|' || public.t_dml('DELETE FROM public.$t WHERE id = 1');
ROLLBACK;
SQL
    done
  done
  P -qtA -f "$f" > "$1"
}

for t in $TABS; do for quem in equipe compras cliente socompras anonimo servidor; do
  le=0; ins=nega; dml=0
  case "$quem" in equipe|compras) le=1;; socompras) [ "$t" != sku_leadtime_history ] || le=1;; servidor) le=1; ins=grava; dml=1;; esac
  printf '%s\n' "$t.$quem.le|$le" "$t.$quem.insere|$ins" "$t.$quem.altera|$dml" "$t.$quem.apaga|$dml"
done; done > "$RODADA/esperado.txt"

PASS=0; FAIL=0
confere() { # <rótulo> <arquivo> <casos que DEVEM divergir>
  local devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  if [ "$(wc -l < "$2" | tr -d ' ')" != "120" ]; then echo "  ❌ $1 — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; fi
  divergiram="$({ diff "$RODADA/esperado.txt" "$2" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then echo "  ✅ $1 — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else echo "  ❌ $1 — deviam [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"; FAIL=$((FAIL+1)); fi
}
escreve() { echo "$1.$2.insere $1.$2.altera $1.$2.apaga"; }   # <tabela> <quem>
aplica() { P -q --single-transaction -f "${1:-$MIG}" >/dev/null 2>"$RODADA/err.log"; }

FURO="$(escreve sku_leadtime_history compras) $(escreve sku_leadtime_history socompras)"
for t in sync_reprocess_log health_score_history priority_score_log omie_webhook_events; do FURO="$FURO $(escreve $t equipe) $(escreve $t compras)"; done

echo "── ANTES: produção de hoje ──"
bateria "$RODADA/o.txt"; confere "a equipe escreve" "$RODADA/o.txt" "$FURO"
echo "── migration real, duas vezes ──"
aplica; aplica
bateria "$RODADA/o.txt"; confere "só o servidor escreve, leitura intacta" "$RODADA/o.txt" ""

# recusa <rótulo> <SQL que estraga, na mesma transação> <trecho ASCII> [arquivo]
recusa() {
  { echo "$2"; cat "${4:-$MIG}"; } > "$RODADA/rec.sql"
  if aplica "$RODADA/rec.sql"; then echo "  ❌ $1 — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$3" "$RODADA/err.log"; then echo "  ✅ $1 — recusou"; PASS=$((PASS+1))
  else echo "  ❌ $1 — falhou por outro motivo: $(head -c 300 "$RODADA/err.log")"; FAIL=$((FAIL+1)); fi
}
sem() { # <sed> → migration sem um trecho; falha se o sed não alterou nada
  sed "$1" "$MIG" > "$RODADA/sem.sql"; ! cmp -s "$MIG" "$RODADA/sem.sql" || { echo "HARNESS VERMELHO: sed sem efeito: $1"; exit 1; }
}
echo "── PRE e PÓS ──"
recusa "PRE: policy de outra entrega" "CREATE POLICY outra ON public.sync_reprocess_log FOR UPDATE TO authenticated USING (true);" "PRE: policy desconhecida nos historicos: sync_reprocess_log.outra"
recusa "POS: RLS desligada" "ALTER TABLE public.priority_score_log DISABLE ROW LEVEL SECURITY;" "POS: priority_score_log sem RLS ligada"
recusa "POS: servidor sem BYPASSRLS" "ALTER ROLE service_role NOBYPASSRLS;" "POS: service_role sem BYPASSRLS"
ANTIGA='CREATE POLICY "Staff can manage health history" ON public.health_score_history FOR ALL TO authenticated USING (true);'
sem '/^DROP POLICY IF EXISTS "Staff can manage health history"/d'
recusa "POS: policy antiga ficou" "$ANTIGA" "POS: health_score_history ainda gravavel por logado via Staff can manage health history" "$RODADA/sem.sql"
sem '/^CREATE POLICY sync_reprocess_log_select_staff/,/;$/d'
recusa "POS: leitura sumiu" "" "POS: sync_reprocess_log sem a policy de leitura" "$RODADA/sem.sql"

echo "── SABOTAGENS (cada uma deixa vermelhos só os casos dela) ──"
sabota() { P -q -c "$2" >/dev/null; bateria "$RODADA/o.txt"; confere "$1" "$RODADA/o.txt" "$4"; P -q -c "$3" >/dev/null; }
sabota "S1 policy ALL de volta em sync_reprocess_log" "CREATE POLICY s ON public.sync_reprocess_log FOR ALL TO authenticated USING $EQUIPE" \
  "DROP POLICY s ON public.sync_reprocess_log" "$(escreve sync_reprocess_log equipe) $(escreve sync_reprocess_log compras)"
sabota "S2 policy ALL de volta em sku_leadtime_history" "CREATE POLICY s ON public.sku_leadtime_history FOR ALL TO authenticated USING $COMPRAS" \
  "DROP POLICY s ON public.sku_leadtime_history" "$(escreve sku_leadtime_history compras) $(escreve sku_leadtime_history socompras)"
sabota "S3 so o DELETE reaberto em health_score_history" "CREATE POLICY s ON public.health_score_history FOR DELETE TO authenticated USING $EQUIPE" \
  "DROP POLICY s ON public.health_score_history" "health_score_history.equipe.apaga health_score_history.compras.apaga"
sabota "S4 so o INSERT reaberto em priority_score_log" "CREATE POLICY s ON public.priority_score_log FOR INSERT TO authenticated WITH CHECK $EQUIPE" \
  "DROP POLICY s ON public.priority_score_log" "priority_score_log.equipe.insere priority_score_log.compras.insere"
sabota "S5 leitura aberta a todo logado" "CREATE POLICY s ON public.sync_reprocess_log FOR SELECT TO authenticated USING (true)" \
  "DROP POLICY s ON public.sync_reprocess_log" "sync_reprocess_log.cliente.le sync_reprocess_log.socompras.le"
sabota "S6 leitura da equipe removida" "ALTER POLICY priority_score_log_select_staff ON public.priority_score_log USING (false)" \
  "ALTER POLICY priority_score_log_select_staff ON public.priority_score_log USING $EQUIPE" "priority_score_log.equipe.le priority_score_log.compras.le"
sabota "S7 so o UPDATE reaberto em omie_webhook_events" "CREATE POLICY s ON public.omie_webhook_events FOR UPDATE TO authenticated USING $EQUIPE" \
  "DROP POLICY s ON public.omie_webhook_events" "omie_webhook_events.equipe.altera omie_webhook_events.compras.altera"
sabota "S8 leitura de quem tem compras removida" "ALTER POLICY sku_leadtime_history_select_compras ON public.sku_leadtime_history USING (false)" \
  "ALTER POLICY sku_leadtime_history_select_compras ON public.sku_leadtime_history USING $COMPRAS" "sku_leadtime_history.socompras.le"
bateria "$RODADA/o.txt"; confere "restaurada" "$RODADA/o.txt" ""

echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
