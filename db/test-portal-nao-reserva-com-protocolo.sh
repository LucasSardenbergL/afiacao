#!/usr/bin/env bash
# Pedido com protocolo da fábrica nunca volta a ser reservado para envio ao portal da Sayerlack.
#   bash db/test-portal-nao-reserva-com-protocolo.sh      (HARNESS_LC=C | pt_BR.UTF-8)
# Aplica a migration REAL sobre as funções de prod, com a brecha reproduzida antes, uma corrida e sabotagens com controle.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6685}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261231200000_reposicao_portal_nao_reserva_com_protocolo.sql"
MIG_RECOMPRA="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
TOTAL_ESPERADO=23

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-portal-prot.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c fsync=off -c synchronous_commit=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null || { echo "INFRA: o Postgres não subiu"; tail -5 "$TMPD/pg.log"; exit 1; }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d postgres -q -c "ALTER DATABASE prove SET lc_messages='$HARNESS_LC';"
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
PASS=0; FAIL=0
eq() {
  if [ "$3" = "$4" ]; then PASS=$((PASS+1)); echo "  ✅ $1 OK — $2"
  else FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — $2: esperado [$4], veio [$(printf '%s' "$3" | tr '\n' ' ' | head -c 300)]"; fi
}

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$TMPD/snap.sql" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
so_funcao() { # $1 arquivo | $2 função → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}
# colunas e tabelas de prod que o snapshot ainda não traz e o claim lê
P -q >/dev/null 2>&1 <<'SQL'
CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente');
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS portal_situacao_codigo text, ADD COLUMN IF NOT EXISTS portal_situacao_protocolo text,
  ADD COLUMN IF NOT EXISTS portal_situacao_em timestamptz, ADD COLUMN IF NOT EXISTS portal_divergencia_aberta_id bigint,
  ADD COLUMN IF NOT EXISTS importado_portal_em timestamptz, ADD COLUMN IF NOT EXISTS importado_portal_lido_de timestamptz,
  ADD COLUMN IF NOT EXISTS disparo_claim_ultimo_em timestamptz;
CREATE TABLE IF NOT EXISTS public.sayerlack_portal_evidencia (id bigserial PRIMARY KEY, protocolo text, situacao_codigo text, lido_de timestamptz, lido_ate timestamptz);
SQL
{ so_funcao "$MIG_RECOMPRA" reposicao_falha_recomprada
  so_funcao "$MIG_RECOMPRA" envio_portal_claim_ids; so_funcao "$MIG_RECOMPRA" envio_portal_lock_candidatos; } > "$TMPD/antes.sql"
P -q -f "$TMPD/antes.sql" >/dev/null
P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.envio_portal_claim_ids(bigint[]), public.envio_portal_lock_candidatos(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]), public.envio_portal_lock_candidatos(integer) TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role; ALTER ROLE service_role BYPASSRLS;
SQL

# Pedido 700, aprovado, na fila do portal. $1 = colunas a mais
cena() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, aprovado_em)
 VALUES (700,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','aprovado_aguardando_disparo','normal',50,1,'pendente_envio_portal',now());
UPDATE public.pedido_compra_sugerido SET ${1:-num_skus=1} WHERE id=700;
SQL
}
ids()  { P -qAtc "SET ROLE service_role; SELECT count(*) FROM public.envio_portal_claim_ids(ARRAY[700])" 2>&1 | head -1; }
fila() { P -qAtc "SET ROLE service_role; SELECT count(*) FROM public.envio_portal_lock_candidatos(5)" 2>&1 | head -1; }
estado() { P -Atc "SELECT status_envio_portal FROM public.pedido_compra_sugerido WHERE id=700"; }
PROT="portal_protocolo='55501'"
caso() { # $1 cena | $2 função
  case "$1" in
    livre)   cena ;;
    prot)    cena "$PROT" ;;
    branco)  cena "portal_protocolo='  '" ;;
    retry)   cena "$PROT, status_envio_portal='erro_retentavel'" ;;
    disp)    cena "$PROT, status='disparado'" ;;
    corrida) # a conciliação grava o protocolo e ainda não commitou; a reserva chega no meio
      cena; rm -f "$TMPD/feito"
      printf "BEGIN;\nUPDATE public.pedido_compra_sugerido SET portal_protocolo='55501' WHERE id=700;\n\\\\! touch %s\nSELECT pg_sleep(1);\nCOMMIT;\n" "$TMPD/feito" | P -At >/dev/null 2>&1 & local seg=$!
      for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
      [ -e "$TMPD/feito" ] || { echo "INFRA: a primeira sessão não chegou"; return; }
      local r; r="$("$2")"; wait "$seg"; echo "$r $(estado)"; return ;;
  esac
  local n; n="$("$2")"; echo "$n $(estado)"
}
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[0-9]) FALHOU' "$TMPD/ap.out" | head -1 || echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; fi; }
VAI="1 enviando_portal"

echo "── antes: a brecha existe ──"
eq A1 "com protocolo, a reserva por id mandava de novo" "$(caso prot ids)" "$VAI"
eq A2 "com protocolo, a fila mandava de novo" "$(caso prot fila)" "$VAI"
echo "── a migration ──"
eq G0 "aplica, duas vezes" "$(aplica "$MIG") $(aplica "$MIG")" "APLICOU APLICOU"
for f in ids fila; do
  eq "N1-$f" "protocolo e pendente: não reserva" "$(caso prot $f)" "0 pendente_envio_portal"
  eq "N2-$f" "protocolo e erro retentável: não reserva" "$(caso retry $f)" "0 erro_retentavel"
  eq "N3-$f" "protocolo e já disparado: não reserva" "$(caso disp $f)" "0 pendente_envio_portal"
  eq "P1-$f" "sem protocolo: reserva como sempre" "$(caso livre $f)" "$VAI"
  eq "P2-$f" "protocolo em branco é sem protocolo" "$(caso branco $f)" "$VAI"
done
eq C1 "protocolo gravado no meio: a reserva por id espera e recusa" "$(caso corrida ids)" "0 pendente_envio_portal"
eq C2 "protocolo gravado no meio: a fila pula a linha presa" "$(caso corrida fila)" "0 pendente_envio_portal"

echo "── sabotagens (uma função por vez; a outra é o controle) ──"
GUARDA="AND NULLIF(btrim(p.portal_protocolo), '') IS NULL"
sabota() { # $1 nome | $2 função SQL | $3 atalho | $4 atalho do controle
  so_funcao "$MIG" "$2" > "$TMPD/ok.sql"
  [ "$(grep -cF "$GUARDA" "$TMPD/ok.sql")" = 1 ] || { FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — sabotagem não casou 1x"; return 0; }
  grep -vF "$GUARDA" "$TMPD/ok.sql" > "$TMPD/sab.sql"; P -q -f "$TMPD/sab.sql" >/dev/null
  eq "$1" "sabotado fura" "$(caso prot "$3")" "$VAI"
  eq "$1c" "a outra segue firme" "$(caso prot "$4")" "0 pendente_envio_portal"
  eq "$1g" "corpo sem a condição não passa pela PRE" "$(aplica "$MIG")" "PRE FALHOU"
  P -q -f "$TMPD/ok.sql" >/dev/null
}
sabota S1 envio_portal_claim_ids ids fila
sabota S2 envio_portal_lock_candidatos fila ids
P -q -c "GRANT EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) TO authenticated" >/dev/null
eq G1 "aberta ao usuário aborta" "$(aplica "$MIG")" "POS-3 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) FROM authenticated" >/dev/null
eq G2 "controle: a migration real aplica" "$(aplica "$MIG") $(caso prot ids)" "APLICOU 0 pendente_envio_portal"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO, $HARNESS_LC)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || { echo "REPROVADO"; exit 1; }
echo "PORTAL_PROTOCOLO_OK"
