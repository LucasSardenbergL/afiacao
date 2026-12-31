#!/usr/bin/env bash
# Prova PG17 da migration 20261229180000_data_health_disparo_sem_resposta_omie: o source reposicao_portal_humano do
# _data_health_compute passa a incluir o pedido cujo disparo ao Omie ficou sem desfecho gravado.
#   Montagem: stubs + a cadeia viva do trio (db/lib/data-health-vivo.sh) até o md5 EXATO de prod (A1), congelada como
#   banco-modelo; a migration real aplica numa cópia. Relógio controlado (public.now() lê test.agora).
#   C*  o que não pode mudar: sem disparo pendente, a linha nova é IGUAL à do predecessor, campo a campo;
#   N*  o alerta novo: quem entra, quem não entra, os prazos (2 h / 24 h), a mensagem e o relógio;
#   S*  sabotagens, cada uma numa cópia, exigindo que o cenário CERTO mude; o controle verde é a mesma bateria;
#   G*  a PRE recusa corpo de outra sessão.
#   Rodar: bash db/test-data-health-disparo-sem-resposta.sh   (HARNESS_LOCALE=pt_BR.UTF-8 para o 2º ambiente)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5817}"
SLUG="data-health-disparo-sem-resposta"
LOC="${HARNESS_LOCALE:-C}"
export LC_ALL=C LANG=C          # o CLIENTE fica em C (o postmaster aborta sem isso); o idioma do SERVIDOR vem de $LOC
MIG="$REPO_ROOT/supabase/migrations/20261229180000_data_health_disparo_sem_resposta_omie.sql"
MD5_PROD_COMPUTE="cfe7e1e49d8ac4e66cf0d7fb0a2003cd"   # psql-ro 2026-12-29 (= 20261117090000)

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-${SLUG}.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h "$SOCK" -U postgres base
DB=base
P()  { "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }   # -X: o ~/.psqlrc não entra
Pq() { P -tA -q "$@"; }

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS $1"; PASS=$((PASS+1)); else echo "FAIL $1 — obtido [$2] esperado [$3]"; FAIL=$((FAIL+1)); fi; }

# ── cadeia viva do trio SEM a migration desta entrega (symlinks) ─────────────────────────────────────────────
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/data-health-vivo.sh"
# shellcheck disable=SC2034  # lida por dhv_cadeia, na lib
DHV_GUARDADAS=(_data_health_compute data_health_watchdog fin_sync_heartbeat)
# shellcheck disable=SC2034  # lida por dhv_cadeia, na lib
DHV_INICIO=20260918200000
MIGDIR_ANTES="$TMP/migrations-antes"; mkdir -p "$MIGDIR_ANTES"
for f in "$REPO_ROOT"/supabase/migrations/*.sql; do
  [[ "$(basename "$f")" < "$(basename "$MIG")" ]] || continue
  ln -s "$f" "$MIGDIR_ANTES/$(basename "$f")"
done
P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$
  SELECT COALESCE(nullif(current_setting('test.uid', true), ''),
                  nullif(current_setting('request.jwt.claim.sub', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
SQL
P -q -f "$REPO_ROOT/db/stubs-data-health-trio.sql"
P -q <<'SQL'
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('master','employee','customer'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE IF NOT EXISTS public.user_roles (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER AS $f$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
CREATE OR REPLACE FUNCTION public.pode_ver_carteira_completa(_user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER AS $f$ SELECT public.has_role(_user_id, 'master') $f$;
SQL
P -q -1 -f "$REPO_ROOT/db/fixtures/get-data-health-predecessora-prod-20261005.sql" >/dev/null
# ACL MEDIDO em prod (psql-ro 2026-11-09: postgres + service_role) antes da cadeia: CREATE OR REPLACE preserva.
P -q <<'SQL'
CREATE OR REPLACE FUNCTION public._data_health_compute()
 RETURNS TABLE(source text, domain text, status text, age_seconds bigint, expected_max_age_seconds bigint,
               freshness_basis text, message text, last_error text, probable_cause text,
               how_to_fix text, severity text)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $stub$ SELECT NULL::text, NULL::text, NULL::text, NULL::bigint, NULL::bigint, NULL::text,
                 NULL::text, NULL::text, NULL::text, NULL::text, NULL::text WHERE false $stub$;
REVOKE ALL ON FUNCTION public._data_health_compute() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._data_health_compute() TO service_role;
SQL
echo "  -> cadeia viva (>= $DHV_INICIO que redefine ${DHV_GUARDADAS[*]}), SEM a migration desta entrega:"
dhv_aplicar_cadeia "$MIGDIR_ANTES" || { echo "a cadeia viva do trio NAO aplicou sobre os stubs"; echo "PASS=$PASS FAIL=1"; exit 1; }
eq "A1 o harness chega ao corpo de PROD de hoje (md5 do prosrc do compute)" \
   "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public._data_health_compute()'::regprocedure")" "$MD5_PROD_COMPUTE"

P -q <<'SQL'
CREATE OR REPLACE FUNCTION public.now() RETURNS timestamptz LANGUAGE sql STABLE AS $f$
  SELECT COALESCE(nullif(current_setting('test.agora', true), '')::timestamptz, pg_catalog.now()) $f$;
SQL
AGORA='2026-12-29 12:00-03'
copia() { "$PGBIN/createdb" -p "$PORT" -h "$SOCK" -U postgres -T base "$1"; }
relogio() { P -q -c "ALTER FUNCTION public._data_health_compute() SET search_path = public, pg_catalog, pg_temp;"; }
# $1 expressão, $2 agora
hu() { Pq -c "SET TimeZone='UTC'" -c "SET test.agora='${2:-$AGORA}'" -c "SELECT $1 FROM public._data_health_compute() d WHERE source='reposicao_portal_humano';"; }
limpa() { P -q -c "TRUNCATE public.pedido_compra_sugerido CASCADE;" 2>/dev/null; }
# $1 id, $2 status, $3 status_envio_portal, $4 claim, $5 atualizado_em, $6 número, $7 id do Omie, $8 tentativas (literais SQL)
ped() {
  P -q -c "SET session_replication_role=replica" -c "INSERT INTO public.pedido_compra_sugerido
    (id, empresa, status, status_envio_portal, disparo_claim_em, atualizado_em, omie_pedido_compra_numero, omie_pedido_compra_id, portal_tentativas)
    VALUES ($1,'OBEN','$2',$3,$4,$5,${6:-NULL},${7:-NULL},${8:-0});"
}
H3="'2026-12-29 09:00-03'"; H1="'2026-12-29 11:00-03'"; D2="'2026-12-27 12:00-03'"; M10="'2026-12-29 11:50-03'"; JA="'2026-12-29 11:59-03'"
LINHA="concat_ws('|',status,severity,message,probable_cause,how_to_fix,age_seconds,expected_max_age_seconds,freshness_basis,domain)"
ST="status||'/'||severity"

# ── cenários ────────────────────────────────────────────────────────────────────────────────────────────────
cen() { limpa; case "$1" in
  vazio) ;;
  portal_velho)  ped 1 falha_envio "'erro_nao_retentavel'" NULL "$D2" ;;
  portal_retent) ped 1 falha_envio "'erro_retentavel'" NULL "$H3" NULL NULL 3; ped 2 falha_envio "'erro_retentavel'" NULL "$H3" NULL NULL 1 ;;
  portal_dois)   ped 1 disparado "'indeterminado_requer_conciliacao'" NULL "$H3"; ped 2 cancelado "'falha_envio_portal'" NULL "$H1" ;;
  comum)         ped 1 disparado "'sucesso_portal'" "$D2" "$D2" "'123'" "'9'"; ped 2 pendente_aprovacao NULL NULL "$D2"; ped 3 aprovado_aguardando_disparo NULL NULL "$D2" ;;
  falha3h)       ped 7 falha_envio NULL "$H3" "$H3" ;;
  aprovado3h)    ped 7 aprovado_aguardando_disparo NULL "$H3" "$H3" ;;
  falha1h)       ped 7 falha_envio NULL "$H1" "$H1" ;;
  falha2d)       ped 7 falha_envio NULL "$D2" "$JA" ;;
  recente)       ped 7 falha_envio NULL "$M10" "$M10" ;;
  zero)          ped 7 falha_envio NULL "$H3" "$H3" "'0'" "' '" ;;
  tem_numero)    ped 7 falha_envio NULL "$H3" "$H3" "'555'" ;;
  tem_id)        ped 7 falha_envio NULL "$H3" "$H3" NULL "'888'" ;;
  cancelado)     ped 7 cancelado NULL "$H3" "$H3" ;;
  dois_problemas) ped 7 falha_envio "'indeterminado_requer_conciliacao'" "$H3" "$H3" ;;
  misto)         ped 7 falha_envio NULL "$H3" "$H3"; ped 8 disparado "'erro_nao_retentavel'" NULL "$H1" ;;
  sete)          for i in 11 12 13 14 15 16 17; do ped "$i" falha_envio NULL "$H3" "$H3"; done ;;
  *) echo "cenario desconhecido: $1"; exit 2 ;;
esac; }

# ── C: predecessor × nova, sem disparo pendente ─────────────────────────────────────────────────────────────
IGUAIS="vazio portal_velho portal_retent portal_dois comum tem_numero tem_id cancelado recente"
copia velha; DB=velha; relogio
for c in $IGUAIS; do cen "$c"; hu "$LINHA" > "$TMP/velha.$c"; [ -s "$TMP/velha.$c" ] || { echo "linha do predecessor vazia em $c"; exit 1; }; done
cen falha3h; eq "C0 o predecessor calava (o defeito: 3 h sem resposta e alerta ok)" "$(hu "$ST")" "ok/warning"

copia nova; DB=nova
P -q -1 -f "$MIG" >/dev/null; P -q -1 -f "$MIG" >/dev/null
eq "A2 a migration aplica e reaplica" "$(Pq -c "SELECT count(*) FROM pg_proc WHERE proname='_data_health_compute' AND md5(prosrc)<>'$MD5_PROD_COMPUTE'")" "1"
relogio
for c in $IGUAIS; do cen "$c"; eq "C1 $c: linha igual a do predecessor" "$(hu "$LINHA")" "$(cat "$TMP/velha.$c")"; done

# ── N: o alerta novo. Imprime "<caso> <valor>" para a mesma bateria servir às sabotagens ────────────────────
bateria() {
  local c
  for c in falha3h aprovado3h falha1h falha2d recente zero tem_numero tem_id cancelado; do cen "$c"; echo "$c $(hu "$ST")"; done
  cen falha2d; echo "idade2d $(hu "age_seconds")"
  cen recente; echo "texto_recente $(hu "(message LIKE '%sem resposta do Omie%')::text")"
  cen dois_problemas; echo "dois_problemas $(hu "(message LIKE '%Re-disparar%')::text||'/'||status")"
  cen misto; echo "misto $(hu "(message LIKE '%1 sem resposta do Omie (#7)%')::text||'/'||(message LIKE '%No portal Sayerlack: 1 %')::text||'/'||(message LIKE '%mais antigo 29/12 09:00%')::text")"
  cen sete; echo "sete $(hu "substring(message from '#[^)]*')")"
}
cat > "$TMP/esperado" <<'TXT'
falha3h stale/warning
aprovado3h stale/warning
falha1h ok/warning
falha2d broken/critical
recente ok/warning
zero stale/warning
tem_numero ok/warning
tem_id ok/warning
cancelado ok/warning
idade2d 172800
texto_recente false
dois_problemas false/stale
misto true/true/true
sete #11, #12, #13, #14, #15 e outros
TXT
bateria > "$TMP/controle"
while read -r caso valor; do eq "N $caso" "$(sed -n "s/^$caso //p" "$TMP/controle")" "$valor"; done < "$TMP/esperado"
cen falha3h; eq "N mensagem inteira" "$(hu message)" "Pedidos de compra (ação humana): 1 sem resposta do Omie (#7), que pode ou não ter o pedido. Abra /admin/reposicao e use Re-disparar: o Omie não duplica o mesmo pedido (mais antigo 29/12 09:00)"
eq "N mensagem não muda com o relógio (senão o e-mail repetiria)" "$(hu "md5(message)")" "$(hu "md5(message)" '2026-12-29 13:30-03')"
eq "N a causa provável cita o Omie" "$(hu "(probable_cause LIKE '%o Omie recusou ou não respondeu%')::text")" "true"

# ── S: sabotagens do corpo, cada uma numa cópia, com a bateria acima (verde) de controle ────────────────────
N_SAB=0
sab() {  # $1 nome, $2 caso que TEM de mudar, $3 de, $4 para, $5 quantas vezes o trecho ocorre (default 1)
  N_SAB=$((N_SAB+1)); copia "sab$N_SAB"; DB="sab$N_SAB"
  P -q -1 -f "$MIG" >/dev/null
  Pq -c "SELECT pg_get_functiondef('public._data_health_compute()'::regprocedure)" > "$TMP/f.sql"
  if ! python3 -I - "$TMP/f.sql" "$3" "$4" "${5:-1}" <<'PY'
import sys
p, de, para, n = sys.argv[1:5]; s = open(p, encoding="utf-8").read()
if s.count(de) != int(n): sys.exit(f"padrao ocorre {s.count(de)}x: {de[:60]!r}")
open(p, "w", encoding="utf-8").write(s.replace(de, para))
PY
  then echo "FAIL S $1 — a sabotagem nao aplicou"; FAIL=$((FAIL+1)); return 0; fi
  P -q -f "$TMP/f.sql" >/dev/null; relogio; bateria > "$TMP/s"
  local antes depois; antes="$(sed -n "s/^$2 //p" "$TMP/controle")"; depois="$(sed -n "s/^$2 //p" "$TMP/s")"
  if [ -n "$antes" ] && [ -n "$depois" ] && [ "$antes" != "$depois" ]; then echo "PASS S $1 -> $2 [$depois]"; PASS=$((PASS+1))
  else echo "FAIL S $1 — $2 nao mudou [$depois]"; FAIL=$((FAIL+1)); fi
}
sab so_falha        aprovado3h "p.status IN ('aprovado_aguardando_disparo','falha_envio')" "p.status IN ('falha_envio')"
sab qualquer_status cancelado  "p.status IN ('aprovado_aguardando_disparo','falha_envio')" "p.status IS NOT NULL"
sab ignora_numero   tem_numero "AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'" ""
sab ignora_id       tem_id     "AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'" ""
sab zero_e_numero   zero       "COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'" "p.omie_pedido_compra_numero IS NULL"
sab relogio_zerado  falha2d    "CASE WHEN q.omie THEN q.disparo_claim_em END" "CASE WHEN q.omie THEN q.atualizado_em END"
sab orienta_redisparo dois_problemas "a.omie AND NOT a.portal" "a.omie" 3
sab sem_omie        falha3h    "WHERE q.portal OR q.omie" "WHERE q.portal"
sab lista_sem_teto  sete       "[1:5]" "[1:9]"
sab portal_some     misto      "WHEN hu.pendentes_portal > 0" "WHEN false"
sab sem_folga       texto_recente "interval '15 minutes'" "interval '0 minutes'"

# ── G: a PRE recusa corpo que não é o revisado, e a recusa não troca nada ───────────────────────────────────
copia outro; DB=outro
Pq -c "SELECT pg_get_functiondef('public._data_health_compute()'::regprocedure)" | sed "s/Portal Sayerlack (ação humana): nada pendente/outra sessao/" > "$TMP/f.sql"
P -q -f "$TMP/f.sql" >/dev/null; ANTES="$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='_data_health_compute'")"
eq "G0 o corpo da outra sessao e mesmo outro" "$([ "$ANTES" != "$MD5_PROD_COMPUTE" ] && echo sim)" "sim"
if P -q -1 -f "$MIG" > "$TMP/g.log" 2>&1; then R=aplicou; else R="$(grep -o 'PRE FALHOU' "$TMP/g.log" | head -1 || true)"; fi
eq "G1 a PRE recusa corpo de outra sessao" "$R" "PRE FALHOU"
eq "G2 e o corpo da outra sessao fica" "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='_data_health_compute'")" "$ANTES"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
