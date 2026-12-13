#!/usr/bin/env bash
# Prova PG17 da migration 20261213201731_fispq_por_sku (Picking & Estoque, I1 — FISPQ por QR).
#
# CONTROLE (verde ANTES de qualquer sabotagem, na MESMA invocação):
#   A1  apply sobre o stub (default privileges do Supabase: ALL p/ anon+authenticated) passa
#   A2  re-apply passa (idempotente)
#   A3  employee consulta SKU sem FISPQ -> produto presente, fispq null, ledger 'sem_fispq' +1
#   A4  employee chama fispq_registrar -> 42501
#   A5  master registra FISPQ p/ 2 SKUs -> consulta devolve a FISPQ e o ledger grava 'com_fispq'
#   A6  master registra FISPQ nova p/ 1 dos SKUs -> a anterior é SUBSTITUÍDA (1 vigente, 2 linhas)
#   A7  registrar SKU inexistente -> 23503 e NADA gravado (nem o documento)
#   A8  authenticated INSERT direto em produto_fispq -> 42501
#   A9  anon EXECUTE fispq_consultar -> 42501
#   A10 customer (sem papel staff) fispq_consultar -> 42501
#   A11 arquivo fora de 'fispq/' -> 23514
#   A12 fispq_cobertura: colacor 3 ativos / 2 com FISPQ (o inativo não conta)
#   A13 desvincular: true na 1ª, false na 2ª (expected-id anti-stale)
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, cópia sabotada):
#   F1 gate master do registrar vira false        -> só A4 vermelho
#   F2 substituição da vigente não acontece        -> só A6 vermelho (índice parcial barra com 23505)
#   F3 checagem de SKU existente some              -> só A7 vermelho
#   F4 REVOKE de escrita das tabelas some          -> A1 abortado pela PÓS
#   F5 gate staff do consultar vira false          -> só A10 vermelho
#   F6 ledger não grava                            -> A3 e A5 vermelhos
#
#   LC_ALL=C bash db/test-fispq-por-sku.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261213201731_fispq_por_sku.sql"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-fispq.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;" >/dev/null

MASTER='aaaaaaaa-0000-0000-0000-000000000001'
EMPREG='bbbbbbbb-0000-0000-0000-000000000002'
CLIENTE='cccccccc-0000-0000-0000-000000000003'

stub() {
  sql "$1" <<SQL >/dev/null
CREATE SCHEMA auth;
CREATE TABLE auth.users (id uuid PRIMARY KEY);
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE
  AS \$\$ SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid \$\$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated;
GRANT USAGE ON SCHEMA public TO anon, authenticated;
-- default privileges como no Supabase: tudo novo nasce com ALL para anon/authenticated
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
  AS \$\$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) \$\$;
CREATE TABLE public.omie_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account text NOT NULL, omie_codigo_produto bigint NOT NULL,
  codigo text, descricao text, ativo boolean NOT NULL DEFAULT true
);
INSERT INTO auth.users VALUES ('$MASTER'), ('$EMPREG'), ('$CLIENTE');
INSERT INTO public.user_roles VALUES ('$MASTER', 'master'), ('$EMPREG', 'employee'), ('$CLIENTE', 'customer');
INSERT INTO public.omie_products (account, omie_codigo_produto, codigo, descricao, ativo) VALUES
  ('colacor', 101, 'FO20.6827.00GL', 'VERNIZ FO20.6827.00 GL', true),
  ('colacor', 102, 'FO20.6827.00QT', 'VERNIZ FO20.6827.00 QT', true),
  ('colacor', 103, 'FO20.9999.00GL', 'SELADORA FO20.9999.00 GL', true),
  ('colacor', 104, 'VELHO', 'ITEM INATIVO', false),
  ('oben', 201, 'X1', 'DILUENTE X1', true);
SQL
}

como() { # db uid sql
  sql "$1" -c "SET ROLE authenticated; SET request.jwt.claim.sub = '$2';" -c "$3"
}

# Negativo: captura SÓ a SQLSTATE esperada; qualquer outra propaga e o marcador não sai.
negativo() { # db rotulo papel(uid|anon) sqlstate-nome comando
  local prefixo
  if [ "$3" = "anon" ]; then prefixo="SET ROLE anon;"; else prefixo="SET ROLE authenticated; SET request.jwt.claim.sub = '$3';"; fi
  if sql "$1" -c "$prefixo" -c "DO \$\$ BEGIN
        $5;
        RAISE EXCEPTION 'ACEITOU';
      EXCEPTION WHEN $4 THEN NULL; END \$\$; SELECT '$2-MARCADOR';" 2>/dev/null | grep -qx "$2-MARCADOR"; then
    echo "$2:ok"; else echo "$2:falhou"; fi
}

REG="SELECT public.fispq_registrar('fispq/a.pdf', 'Verniz FO20', 'Sayerlack', DATE '2026-01-10', '[{\"account\":\"colacor\",\"omie_codigo_produto\":101},{\"account\":\"colacor\",\"omie_codigo_produto\":102}]'::jsonb)"

avaliar() {
  local mig="$1" db="p_$RANDOM$RANDOM" r n
  sql postgres -c "CREATE DATABASE $db" >/dev/null
  stub "$db"

  if sql "$db" -f "$mig" >"$DIR/apply.log" 2>&1; then echo "A1:ok"; else echo "A1:falhou $(grep -o 'POSTCONDICAO FALHOU' "$DIR/apply.log" | head -1)"; return; fi
  if sql "$db" -f "$mig" >/dev/null 2>&1; then echo "A2:ok"; else echo "A2:falhou"; fi

  r=$(como "$db" "$EMPREG" "SELECT (r->'produto'->>'codigo') || '|' || coalesce(r->>'fispq', 'NULL') FROM public.fispq_consultar('colacor', 103, 'qr') r;" 2>/dev/null || echo ERRO)
  n=$(sql "$db" -c "SELECT count(*) FROM public.fispq_consultas WHERE resultado = 'sem_fispq' AND omie_codigo_produto = 103;")
  [ "$r" = "FO20.9999.00GL|NULL" ] && [ "$n" = "1" ] && echo "A3:ok" || echo "A3:falhou ($r/$n)"

  negativo "$db" A4 "$EMPREG" insufficient_privilege "PERFORM public.fispq_registrar('fispq/b.pdf', 'x', null, DATE '2026-01-01', '[{\"account\":\"colacor\",\"omie_codigo_produto\":101}]'::jsonb)"

  r=$(como "$db" "$MASTER" "SELECT r->>'skus' FROM ($REG) t(r);" 2>/dev/null || echo ERRO)
  local f
  f=$(como "$db" "$EMPREG" "SELECT r->'fispq'->>'produto_nome' FROM public.fispq_consultar('colacor', 102, 'separacao') r;" 2>/dev/null || echo ERRO)
  n=$(sql "$db" -c "SELECT count(*) FROM public.fispq_consultas WHERE resultado = 'com_fispq' AND omie_codigo_produto = 102 AND fispq_documento_id IS NOT NULL;")
  [ "$r" = "2" ] && [ "$f" = "Verniz FO20" ] && [ "$n" = "1" ] && echo "A5:ok" || echo "A5:falhou ($r/$f/$n)"

  r=$(como "$db" "$MASTER" "SELECT r->>'skus' FROM public.fispq_registrar('fispq/a2.pdf', 'Verniz FO20 rev2', 'Sayerlack', DATE '2026-03-01', '[{\"account\":\"colacor\",\"omie_codigo_produto\":101}]'::jsonb) r;" 2>/dev/null || echo ERRO)
  n=$(sql "$db" -c "SELECT count(*) FILTER (WHERE substituido_em IS NULL) || '/' || count(*) FROM public.produto_fispq WHERE omie_codigo_produto = 101;")
  f=$(como "$db" "$EMPREG" "SELECT r->'fispq'->>'produto_nome' FROM public.fispq_consultar('colacor', 101, 'qr') r;" 2>/dev/null || echo ERRO)
  [ "$r" = "1" ] && [ "$n" = "1/2" ] && [ "$f" = "Verniz FO20 rev2" ] && echo "A6:ok" || echo "A6:falhou ($r/$n/$f)"

  local docs_antes docs_depois
  docs_antes=$(sql "$db" -c "SELECT count(*) FROM public.fispq_documentos;")
  negativo "$db" A7x "$MASTER" foreign_key_violation "PERFORM public.fispq_registrar('fispq/c.pdf', 'x', null, DATE '2026-01-01', '[{\"account\":\"colacor\",\"omie_codigo_produto\":999}]'::jsonb)" > "$DIR/a7"
  docs_depois=$(sql "$db" -c "SELECT count(*) FROM public.fispq_documentos;")
  grep -q "A7x:ok" "$DIR/a7" && [ "$docs_antes" = "$docs_depois" ] && echo "A7:ok" || echo "A7:falhou ($(cat "$DIR/a7") $docs_antes/$docs_depois)"

  negativo "$db" A8 "$MASTER" insufficient_privilege "INSERT INTO public.produto_fispq (account, omie_codigo_produto, fispq_documento_id) SELECT 'colacor', 103, id FROM public.fispq_documentos LIMIT 1"
  negativo "$db" A9 anon insufficient_privilege "PERFORM public.fispq_consultar('colacor', 101, 'qr')"
  negativo "$db" A10 "$CLIENTE" insufficient_privilege "PERFORM public.fispq_consultar('colacor', 101, 'qr')"
  negativo "$db" A11 "$MASTER" check_violation "PERFORM public.fispq_registrar('outro/x.pdf', 'x', null, DATE '2026-01-01', '[{\"account\":\"colacor\",\"omie_codigo_produto\":103}]'::jsonb)"

  r=$(como "$db" "$EMPREG" "SELECT skus_ativos || '/' || skus_com_fispq FROM public.fispq_cobertura() WHERE account = 'colacor';" 2>/dev/null || echo ERRO)
  [ "$r" = "3/2" ] && echo "A12:ok" || echo "A12:falhou ($r)"

  local vid
  vid=$(sql "$db" -c "SELECT id FROM public.produto_fispq WHERE omie_codigo_produto = 102 AND substituido_em IS NULL;")
  r=$(como "$db" "$MASTER" "SELECT public.fispq_desvincular('$vid');" 2>/dev/null || echo ERRO)
  r="$r/$(como "$db" "$MASTER" "SELECT public.fispq_desvincular('$vid');" 2>/dev/null || echo ERRO)"
  [ "$r" = "t/f" ] && echo "A13:ok" || echo "A13:falhou ($r)"
}

sabotar() {
  local saida="$DIR/sab_$1.sql"
  python3 - "$MIG" "$saida" "$2" "$3" <<'PY'
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
assert s.count(old) == 1, f"padrao achado {s.count(old)}x: {old!r}"
open(dst, "w").write(s.replace(old, new))
PY
  echo "$saida"
}

conferir() {
  local rotulo="$1" esperado="$2" saida="$3" falhas
  falhas=$(echo "$saida" | { grep ':falhou' || true; } | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//')
  if [ "$falhas" = "$esperado" ]; then ok "$rotulo (vermelho: ${esperado:-nenhum})"; else nok "$rotulo esperava '${esperado:-nenhum}', veio '${falhas:-nenhum}'"; echo "    ${saida//$'\n'/$'\n    '}"; fi
}

echo "== CONTROLE"
SAIDA=$(avaliar "$MIG"); echo "  ${SAIDA//$'\n'/$'\n  '}"
conferir "controle" "" "$SAIDA"

echo "== F1 gate master do registrar vira false"
S=$(sabotar f1 "IF v_uid IS NULL OR NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'fispq_registrar: apenas master'" "IF false THEN
    RAISE EXCEPTION 'fispq_registrar: apenas master'")
conferir "F1" "A4" "$(avaliar "$S")"

echo "== F2 substituição da vigente não acontece"
S=$(sabotar f2 "WHERE account = v_conta AND omie_codigo_produto = v_prod AND substituido_em IS NULL;" "WHERE false;")
conferir "F2" "A6" "$(avaliar "$S")"

echo "== F3 checagem de SKU existente some"
S=$(sabotar f3 "IF NOT EXISTS (SELECT 1 FROM public.omie_products p WHERE p.account = v_conta AND p.omie_codigo_produto = v_prod) THEN" "IF false THEN")
conferir "F3" "A7" "$(avaliar "$S")"

echo "== F4 REVOKE de escrita das tabelas some (a PÓS tem que abortar o apply)"
S=$(sabotar f4 "REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fispq_documentos, public.produto_fispq, public.fispq_consultas FROM PUBLIC, anon, authenticated;" "")
SAIDA=$(avaliar "$S")
if echo "$SAIDA" | grep -q '^A1:falhou POSTCONDICAO FALHOU'; then ok "F4 (A1 abortado pela PÓS)"; else nok "F4: $SAIDA"; fi

echo "== F5 gate staff do consultar vira false"
S=$(sabotar f5 "IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'fispq_consultar: apenas staff'" "IF false THEN
    RAISE EXCEPTION 'fispq_consultar: apenas staff'")
conferir "F5" "A10" "$(avaliar "$S")"

echo "== F6 ledger não grava"
S=$(sabotar f6 "INSERT INTO public.fispq_consultas (user_id, account, omie_codigo_produto, origem, resultado, fispq_documento_id)
  VALUES" "INSERT INTO public.fispq_consultas (user_id, account, omie_codigo_produto, origem, resultado, fispq_documento_id)
  SELECT * FROM (VALUES")
# a troca acima precisa fechar o parêntese e filtrar tudo: completa com WHERE false
python3 - "$S" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "CASE WHEN v_fispq IS NULL THEN 'sem_fispq' ELSE 'com_fispq' END, v_doc);"
assert s.count(old) == 1
s = s.replace(old, "CASE WHEN v_fispq IS NULL THEN 'sem_fispq' ELSE 'com_fispq' END, v_doc)) x WHERE false;")
open(p, "w").write(s)
PY
conferir "F6" "A3 A5" "$(avaliar "$S")"

echo "== CONTROLE FINAL"
conferir "controle final" "" "$(avaliar "$MIG")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "PROVA-FISPQ-OK"
[ "$FAIL" -eq 0 ]
