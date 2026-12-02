#!/usr/bin/env bash
# PROVA PG17 — db/2026-12-02-fin-movimentos-ausencia-confirmada.sql (RPC v2: só marca o CONFIRMADO)
#   bash db/test-fin-movimentos-ausencia-confirmada.sh > /tmp/t.log 2>&1; echo $?
#   LC_ALL=pt_BR.UTF-8 bash db/test-fin-movimentos-ausencia-confirmada.sh
# Banco com a RPC original (2026-11-29) + a suspensão (#1683, md5 cfb4bf…), depois este arquivo.
#   viva     não vista na varredura e NÃO confirmada pela releitura ⇒ fica sem marca (o P0 do Codex)
#   conf     não vista e confirmada ⇒ ganha a 1ª falta
#   velha    marcada num ciclo anterior, confirmada de novo ⇒ fica (remoção suspensa), pendentes=1
#   grande   chave bigint > 2^53 confirmada pelo TEXTO exato ⇒ marcada (o vizinho arredondado não)
#   v1       a RPC de 4 argumentos sumiu; ACL service_role-only; NULL em p_confirmadas ⇒ 22004
#   pre      re-aplicar passa; estado vivo desconhecido ⇒ 'PRE FALHOU'
# CONTROLE na mesma invocação: o mesmo cenário com a RPC SUSPENSA (v1) marca a viva (o cenário tem dente).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5476}"
TMP="$(mktemp -d "/tmp/pgtest-confirmada.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

ORIG="$REPO_ROOT/db/2026-11-29-fin-movimentos-ausentes-omie.sql"
SUSP="$REPO_ROOT/db/aplicar-ausencia-suspender-remocao.sql"
REAL="$REPO_ROOT/db/2026-12-02-fin-movimentos-ausencia-confirmada.sql"
for f in "$ORIG" "$SUSP" "$REAL"; do [ -f "$f" ] || { echo "script ausente: $f"; exit 2; }; done

DB=""
N=0
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

GRANDE='9007199254740993'   # 2^53 + 1: em number vira 9007199254740992 (o vizinho)
VIZINHO='9007199254740992'

novo_banco() {
  N=$((N+1)); DB="t$N"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
  P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
CREATE FUNCTION public.fin_user_can_access(check_company text DEFAULT NULL::text) RETURNS boolean
  LANGUAGE sql STABLE AS $f$ SELECT false $f$;
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY, company text NOT NULL, omie_ncodmov bigint NOT NULL, omie_ncodcc bigint,
  data_movimento date NOT NULL, valor numeric, natureza text, categoria_descricao text,
  created_at timestamptz DEFAULT now(), updated_at timestamptz,
  UNIQUE (company, omie_ncodmov));
CREATE TABLE public.fin_conciliacao (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  mov_id uuid REFERENCES public.fin_movimentacoes(id));
CREATE TABLE public.fin_sync_cursor (company text, resource text, next_page int, updated_at timestamptz NOT NULL DEFAULT now(),
  backfill_desde date, PRIMARY KEY (company, resource));
CREATE TABLE public.fin_fechamentos (company text, ano int, mes int, status text, aprovado_em timestamptz);
SQL
  P -q --single-transaction -f "$ORIG" > "$TMP/orig.log" 2>&1 || { echo "RPC original nao aplicou: $(head -c 400 "$TMP/orig.log")"; exit 2; }
  P -q --single-transaction -f "$SUSP" > "$TMP/susp.log" 2>&1 || { echo "suspensao nao aplicou: $(head -c 400 "$TMP/susp.log")"; exit 2; }
  # ciclo C = 2026-12-02 10:00. viva/conf/grande/vizinho sem marca e não vistas; velha e velha_viva (-104) marcadas
  # em 12-01; 6 vistas de 12 (o guarda de 50% passa no limite).
  P -q -v grande="$GRANDE" -v vizinho="$VIZINHO" <<'SQL'
INSERT INTO public.fin_movimentacoes (id, company, omie_ncodmov, data_movimento, valor, updated_at, ausente_omie_desde) VALUES
 ('00000000-0000-0000-0000-0000000000e1','oben',-101,'2026-10-15',100,'2026-11-20 10:00+00',NULL),
 ('00000000-0000-0000-0000-0000000000e2','oben',-102,'2026-10-16',50,'2026-11-20 10:00+00',NULL),
 ('00000000-0000-0000-0000-0000000000e3','oben',-103,'2026-10-16',70,'2026-11-20 10:00+00','2026-12-01 16:00+00'),
 ('00000000-0000-0000-0000-0000000000e4','oben',:grande,'2026-10-20',10,'2026-11-20 10:00+00',NULL),
 ('00000000-0000-0000-0000-0000000000e5','oben',:vizinho,'2026-10-20',10,'2026-11-20 10:00+00',NULL),
 ('00000000-0000-0000-0000-0000000000a1','oben',-1,'2026-10-17',1,'2026-12-02 10:05+00',NULL),
 ('00000000-0000-0000-0000-0000000000a2','oben',-2,'2026-10-18',1,'2026-12-02 10:05+00',NULL),
 ('00000000-0000-0000-0000-0000000000a3','oben',-3,'2026-10-19',1,'2026-12-02 10:05+00',NULL),
 ('00000000-0000-0000-0000-0000000000a4','oben',-4,'2026-10-19',1,'2026-12-02 10:05+00',NULL),
 ('00000000-0000-0000-0000-0000000000e6','oben',-104,'2026-10-16',70,'2026-11-20 10:00+00','2026-12-01 16:00+00'),
 ('00000000-0000-0000-0000-0000000000a5','oben',-5,'2026-10-19',1,'2026-12-02 10:05+00',NULL),
 ('00000000-0000-0000-0000-0000000000a6','oben',-6,'2026-10-19',1,'2026-12-02 10:05+00',NULL);
SQL
}

FALHAS=0
ok()  { echo "ok   $1"; }
nok() { echo "FALHOU $1"; FALHAS=$((FALHAS+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 (esperado [$3], veio [$2])"; fi; }
marcada() { Pq -c "SELECT coalesce((SELECT (ausente_omie_desde IS NOT NULL)::text FROM fin_movimentacoes WHERE omie_ncodmov=$1),'sumiu')"; }

echo "== CONTROLE (RPC v1 suspensa marca a viva)"
novo_banco
eq "controle: v1 suspensa viva (md5 do recibo #1683)" "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='fin_movimentacoes_marcar_ausencia'")" "cfb4bf11d32c5685bb8e3f899f39e6ca"
Pq -c "SELECT public.fin_movimentacoes_marcar_ausencia('oben','2026-12-02 10:00+00','2026-09-02','2026-12-02')" > /dev/null
eq "controle: a viva (-101) ganhou a falta na v1" "$(marcada -101)" "true"
[ "$FALHAS" -eq 0 ] || { echo "CONTROLE VERMELHO — a prova não vale"; exit 1; }
echo "CONTROLE_VERDE"

suite() {
  local S="$1"
  FALHAS=0
  novo_banco
  if P -q --single-transaction -f "$S" > "$TMP/apl.log" 2>&1; then ok "aplicou"; else nok "aplicar ($(head -c 400 "$TMP/apl.log"))"; return "$FALHAS"; fi
  local R
  R="$(Pq -c "SELECT (r->>'contrato')||'/'||(r->>'primeira_falta')||'/'||(r->>'removidas')||'/'||(r->>'pendentes_remocao')||'/'||(r->>'confirmadas_recebidas') FROM (SELECT public.fin_movimentacoes_marcar_ausencia('oben','2026-12-02 10:00+00','2026-09-02','2026-12-02', ARRAY['-102','-103','$GRANDE','-999']) r) s")"
  eq "rpc: contrato/1a falta/removidas/pendentes/recebidas" "$R" "ausencia-v2/2/0/1/4"
  eq "viva (-101, não confirmada) SEM marca" "$(marcada -101)" "false"
  eq "conf (-102) ganhou a 1a falta" "$(marcada -102)" "true"
  eq "velha (-103) fica marcada (remoção suspensa)" "$(marcada -103)" "true"
  eq "velha_viva (-104, marcada antes, não confirmada) segue marcada, fora de pendentes" "$(marcada -104)" "true"
  eq "grande (2^53+1) marcada pelo texto exato" "$(marcada "$GRANDE")" "true"
  eq "vizinho (2^53) NÃO marcado" "$(marcada "$VIZINHO")" "false"
  eq "arquivo vazio" "$(Pq -c "SELECT count(*) FROM fin_movimentacoes_ausentes")" "0"
  eq "v1 (4 argumentos) removida" "$(Pq -c "SELECT (to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)') IS NULL)::text")" "true"
  local F="public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[])"
  eq "acl anon/authenticated/service_role" "$(Pq -c "SELECT has_function_privilege('anon','$F','EXECUTE')::text||'/'||has_function_privilege('authenticated','$F','EXECUTE')::text||'/'||has_function_privilege('service_role','$F','EXECUTE')::text")" "false/false/true"
  local E
  E="$(Pq -c "DO \$x\$ BEGIN PERFORM public.fin_movimentacoes_marcar_ausencia('oben','2026-12-02 10:00+00','2026-09-02','2026-12-02', NULL); RAISE EXCEPTION 'SEM_ERRO'; EXCEPTION WHEN SQLSTATE '22004' THEN RAISE NOTICE 'NULO_22004'; END \$x\$" 2>&1 || true)"
  case "$E" in *NULO_22004*) ok "p_confirmadas NULL ⇒ 22004";; *) nok "p_confirmadas NULL ($E)";; esac
  if P -q --single-transaction -f "$S" > "$TMP/apl2.log" 2>&1; then ok "re-aplicar (PRE aceita este corpo)"; else nok "re-aplicar ($(head -c 300 "$TMP/apl2.log"))"; fi
  # v1 e v2 AUSENTES ⇒ PRE aborta (com NOT a expressão seria NULL e o RAISE pulado — Codex P2)
  P -q -c "ALTER FUNCTION public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[]) RENAME TO fin_mov_marcar_ausencia_guardada" > /dev/null
  if P -q --single-transaction -f "$S" > "$TMP/apl4.log" 2>&1; then nok "pre: v1 e v2 ausentes deveria abortar"; else
    if grep -q "PRE FALHOU" "$TMP/apl4.log"; then ok "pre aborta com v1 e v2 ausentes"; else nok "pre ausentes: abortou sem a marca ($(head -c 200 "$TMP/apl4.log"))"; fi
  fi
  P -q -c "ALTER FUNCTION public.fin_mov_marcar_ausencia_guardada(text,timestamptz,date,date,text[]) RENAME TO fin_movimentacoes_marcar_ausencia" > /dev/null
  P -q -c "CREATE OR REPLACE FUNCTION public.fin_movimentacoes_marcar_ausencia(p_company text, p_ciclo_iniciado_em timestamptz, p_desde date, p_ate date, p_confirmadas text[]) RETURNS jsonb LANGUAGE sql AS \$x\$ SELECT jsonb_build_object(1,2) \$x\$" > "$TMP/fake.log" 2>&1 || nok "pre: nao consegui trocar o corpo"
  if P -q --single-transaction -f "$S" > "$TMP/apl3.log" 2>&1; then nok "pre: corpo desconhecido deveria abortar"; else
    if grep -q "PRE FALHOU" "$TMP/apl3.log"; then ok "pre aborta corpo desconhecido"; else nok "pre: abortou sem a marca ($(head -c 200 "$TMP/apl3.log"))"; fi
  fi
  return "$FALHAS"
}

echo "== SCRIPT REAL"
if suite "$REAL"; then echo "REAL_VERDE"; else echo "REAL VERMELHO"; exit 1; fi

sabotar() { # $1 nome, $2 expressão sed — a sabotagem tem de deixar a suíte VERMELHA
  local C="$TMP/sab-$1.sql"
  sed "$2" "$REAL" > "$C"
  if cmp -s "$C" "$REAL"; then echo "SABOTAGEM $1 NAO ALTEROU O SCRIPT"; exit 1; fi
  # o md5 do corpo muda com a sabotagem: recalcula para a PRE/POS não mascararem o efeito
  local H
# shellcheck disable=SC2016  # a expressão do sed é LITERAL de propósito (o $ é do PL/pgSQL)
  H="$(python3 -c 'import hashlib,sys;s=open(sys.argv[1]).read();a=s.index("AS $fn$")+7;b=s.index("$fn$;",a);print(hashlib.md5(s[a:b].encode()).hexdigest())' "$C")"
  sed -i.bak "s/1cdd70d7f10feac9058c5bcddf991879/$H/g" "$C"
  if suite "$C" > "$TMP/sab-$1.log" 2>&1; then echo "SABOTAGEM $1 PASSOU — a suíte não pega isso"; exit 1; fi
  echo "sabotagem $1 vermelha: $(grep -m1 FALHOU "$TMP/sab-$1.log" | head -c 160)"
}
sabotar "sem-filtro-1a-falta" '/1ª falta: só/,/GET DIAGNOSTICS v_novas/{/omie_ncodmov::text = ANY (p_confirmadas)/d;}'
sabotar "cast-number"         's/     AND omie_ncodmov::text = ANY (p_confirmadas)/     AND omie_ncodmov::float8::numeric::bigint::text = ANY (p_confirmadas)/'
sabotar "mantem-v1"           's/^DROP FUNCTION IF EXISTS.*$/SELECT 1;/'
sabotar "pendentes-sem-filtro" '/SELECT count(\*) INTO v_pendentes/,/NOT EXISTS/{/ANY (p_confirmadas)/d;}'
sabotar "pre-not-nulo"        's/      OR (v_v1 IS NULL AND v_v2 = \(.*\))) IS NOT TRUE THEN/      OR (v_v1 IS NULL AND v_v2 = \1)) = false THEN/'
echo "TODAS_AS_SABOTAGENS_VERMELHAS"
