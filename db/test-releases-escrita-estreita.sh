#!/usr/bin/env bash
# Prova PG17 da migration db/2026-12-04-releases-escrita-estreita.sql (aplicada SOBRE a de 2026-10-11).
#
# O que prova, sob SET ROLE authenticated + GUC test.uid (a RLS filtra POR CIMA do grant amplo):
#   · master cria `sayersync/sayersync-X.Y.Z.exe` e faz upsert do manifest (o fluxo da aba/CI);
#   · master NÃO cria nome fora do contrato (zero à esquerda, "v", subpasta, outra pasta, sufixo) → 42501;
#   · master NÃO sobrescreve um .exe publicado: upsert → 42501; UPDATE direto → 0 linhas;
#   · master NÃO renomeia o manifest para outro nome (WITH CHECK) → 42501;
#   · employee/customer/anon seguem sem escrita (42501); DELETE segue 0 linhas;
#   · migration idempotente (roda 2×) e a de 2026-10-11 re-rodada depois não desfaz o estreitamento.
# FALSIFICA na mesma invocação: CONTROLE verde antes; cada sabotagem abre UMA camada preservando o
# texto que a postcondição procura (o vermelho tem de vir dos asserts, não da postcondição).
#
# Rode: bash db/test-releases-escrita-estreita.sh > /tmp/t.log 2>&1; echo $?
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
BASE="$REPO_ROOT/db/2026-10-11-bucket-releases-sayersync.sql"
MIGRATION="$REPO_ROOT/db/2026-12-04-releases-escrita-estreita.sql"
PORT="${PGPORT_TEST:-5987}"
TMP="$(mktemp -d /tmp/pgtest-releases-estreita.XXXXXX)"
DATA="$TMP/data"
export LC_ALL=C LANG=C

[ -f "$BASE" ] && [ -f "$MIGRATION" ] || { echo "migration ausente"; exit 1; }

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

suite() {
  local db="$1" mig="$2"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$db"
  local P=("$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d "$db" -v ON_ERROR_STOP=1)

  "${P[@]}" <<'SQL'
DO $$ BEGIN CREATE ROLE anon;          EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE ROLE authenticated; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid', true), '')::uuid $f$;
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee','customer','master'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL, PRIMARY KEY (user_id, role));
CREATE OR REPLACE FUNCTION public.has_role(_uid uuid, _role public.app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _uid AND role = _role);
$f$;
GRANT USAGE ON SCHEMA auth, public TO anon, authenticated;
CREATE SCHEMA storage;
CREATE TABLE storage.buckets (id text PRIMARY KEY, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
CREATE TABLE storage.objects (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text, conteudo text,
  UNIQUE (bucket_id, name)
);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA storage TO anon, authenticated;
-- Grant amplo de propósito: quem barra tem de ser a RLS, não a falta de GRANT.
GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated;
INSERT INTO public.user_roles VALUES
  ('00000000-0000-0000-0000-00000000000a', 'master'),
  ('00000000-0000-0000-0000-00000000000b', 'employee'),
  ('00000000-0000-0000-0000-00000000000c', 'customer');
SQL

  "${P[@]}" -f "$BASE" || return 1
  "${P[@]}" -f "$mig" || return 1
  "${P[@]}" -f "$mig" || return 1   # idempotente
  "${P[@]}" -f "$BASE" || return 1  # re-rodar a base não pode desfazer o estreitamento

  "${P[@]}" <<'SQL' || return 1
-- master: o fluxo legítimo (aba/CI): cria o .exe e faz upsert do manifest 2× (a 2ª é o ramo UPDATE).
BEGIN;
SET LOCAL test.uid = '00000000-0000-0000-0000-00000000000a';
SET LOCAL ROLE authenticated;
INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-0.3.1.exe', 'bin');
INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-10.0.0.exe', 'bin10');
INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/manifest.json', 'v1')
  ON CONFLICT (bucket_id, name) DO UPDATE SET conteudo = excluded.conteudo;
INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/manifest.json', 'v2')
  ON CONFLICT (bucket_id, name) DO UPDATE SET conteudo = excluded.conteudo;
COMMIT;

-- master: tentativas que TÊM de dar 42501 (e só 42501 — o resto é re-lançado).
DO $a$
DECLARE s record;
BEGIN
  FOR s IN SELECT * FROM (VALUES
      ('zero-a-esquerda', $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-01.2.3.exe', 'x')$q$),
      ('prefixo-v',       $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-v1.2.3.exe', 'x')$q$),
      ('subpasta',        $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sub/sayersync-1.2.3.exe', 'x')$q$),
      ('outra-pasta',     $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'outra/sayersync-1.2.3.exe', 'x')$q$),
      ('sufixo',          $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-1.2.3.exe.bak', 'x')$q$),
      ('manifest-copia',  $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/manifest.json.old', 'x')$q$),
      ('nome-livre',      $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/x.exe', 'x')$q$),
      ('upsert-exe',      $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-0.3.1.exe', 'pwn')
                             ON CONFLICT (bucket_id, name) DO UPDATE SET conteudo = excluded.conteudo$q$),
      ('renomeia-manifest', $q$UPDATE storage.objects SET name = 'sayersync/sayersync-9.9.9.exe' WHERE name = 'sayersync/manifest.json'$q$)
    ) v(caso, stmt)
  LOOP
    BEGIN
      PERFORM set_config('test.uid', '00000000-0000-0000-0000-00000000000a', true);
      SET LOCAL ROLE authenticated;
      EXECUTE s.stmt;
      RAISE EXCEPTION 'FALHA master (%): escrita fora do contrato PASSOU', s.caso;
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;
    END;
    RESET ROLE;
  END LOOP;
END $a$;
RESET ROLE;

-- master: UPDATE direto no .exe acha 0 linhas (USING só enxerga o manifest).
DO $a$
DECLARE n int;
BEGIN
  PERFORM set_config('test.uid', '00000000-0000-0000-0000-00000000000a', true);
  SET LOCAL ROLE authenticated;
  UPDATE storage.objects SET conteudo = 'pwn' WHERE name LIKE 'sayersync/sayersync-%';
  GET DIAGNOSTICS n = ROW_COUNT;
  RESET ROLE;
  IF n IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FALHA master: UPDATE sobrescreveu % .exe', n; END IF;
END $a$;
RESET ROLE;

-- employee / customer / anon: sem escrita alguma.
DO $a$
DECLARE r record; s record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('00000000-0000-0000-0000-00000000000b', 'authenticated', 'employee'),
      ('00000000-0000-0000-0000-00000000000c', 'authenticated', 'customer'),
      ('',                                     'anon',          'anon')) v(uid, papel, rotulo)
  LOOP
    FOR s IN SELECT * FROM (VALUES
        ('exe-novo', $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/sayersync-9.9.9.exe', 'pwn')$q$),
        ('upsert-manifest', $q$INSERT INTO storage.objects (bucket_id, name, conteudo) VALUES ('releases', 'sayersync/manifest.json', 'pwn')
                               ON CONFLICT (bucket_id, name) DO UPDATE SET conteudo = excluded.conteudo$q$)) v(caso, stmt)
    LOOP
      BEGIN
        PERFORM set_config('test.uid', r.uid, true);
        EXECUTE format('SET LOCAL ROLE %I', r.papel);
        EXECUTE s.stmt;
        RAISE EXCEPTION 'FALHA % (%): escrita no bucket releases PASSOU', r.rotulo, s.caso;
      EXCEPTION WHEN insufficient_privilege THEN
        NULL;
      END;
      RESET ROLE;
    END LOOP;
  END LOOP;
END $a$;
RESET ROLE;

-- master: DELETE segue 0 linhas.
DO $a$
DECLARE n int;
BEGIN
  PERFORM set_config('test.uid', '00000000-0000-0000-0000-00000000000a', true);
  SET LOCAL ROLE authenticated;
  DELETE FROM storage.objects WHERE bucket_id = 'releases';
  GET DIAGNOSTICS n = ROW_COUNT;
  RESET ROLE;
  IF n IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FALHA master: DELETE apagou % linha(s)', n; END IF;
END $a$;
RESET ROLE;

DO $a$ BEGIN
  IF (SELECT conteudo FROM storage.objects WHERE name = 'sayersync/manifest.json') IS DISTINCT FROM 'v2' THEN
    RAISE EXCEPTION 'FALHA: manifest nao ficou em v2';
  END IF;
  IF (SELECT conteudo FROM storage.objects WHERE name = 'sayersync/sayersync-0.3.1.exe') IS DISTINCT FROM 'bin' THEN
    RAISE EXCEPTION 'FALHA: .exe publicado foi alterado';
  END IF;
  IF (SELECT count(*) FROM storage.objects WHERE bucket_id = 'releases') IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'FALHA: esperava 3 objetos (2 exe + manifest), ha %', (SELECT count(*) FROM storage.objects);
  END IF;
END $a$;
SELECT 'SUITE_RELEASES_ESTREITA_OK';
SQL
}

echo "→ CONTROLE: migration intacta tem de passar…"
SAIDA="$(suite controle "$MIGRATION" 2>&1)" || { echo "$SAIDA"; echo "❌ CONTROLE vermelho — a suíte não prova nada"; exit 1; }
grep -q "SUITE_RELEASES_ESTREITA_OK" <<<"$SAIDA" || { echo "$SAIDA"; echo "❌ CONTROLE sem marcador"; exit 1; }
echo "  ✅ controle verde"

falsifica() {
  local nome="$1" expr="$2" alvo="$TMP/sab-$1.sql"
  perl -0pe "$expr" "$MIGRATION" >"$alvo"
  cmp -s "$MIGRATION" "$alvo" && { echo "❌ sabotagem '$nome' não alterou nada (regex não casou)"; exit 1; }
  if SAIDA="$(suite "sab_$nome" "$alvo" 2>&1)" && grep -q "SUITE_RELEASES_ESTREITA_OK" <<<"$SAIDA"; then
    echo "❌ sabotagem '$nome' ficou VERDE — a suíte não pega essa camada"; exit 1
  fi
  # O vermelho tem de vir de um ASSERT de comportamento (FALHA …), não da postcondição nem de erro de
  # sintaxe da sabotagem — senão a sabotagem prova outra coisa e o assert fica sem testemunha.
  local motivo
  motivo="$(grep -o 'FALHA [^:]*' <<<"$SAIDA" | head -1 || true)"
  [ -n "$motivo" ] || { echo "$SAIDA" | tail -5; echo "❌ sabotagem '$nome' ficou vermelha por OUTRO motivo"; exit 1; }
  echo "  ✅ sabotagem '$nome' → vermelho ($motivo)"
}
echo "→ FALSIFICAÇÃO (mesma invocação do controle)…"
# INSERT de qualquer nome (o texto que a postcondição procura continua lá).
falsifica insert-livre 's/AND \(name = .sayersync\/manifest\.json./AND (true OR name = \x27sayersync\/manifest.json\x27/'
# UPDATE em .exe: abre USING e WITH CHECK (abrir só uma fica verde — UPDATE precisa das duas).
falsifica update-exe 's/    AND name = .sayersync\/manifest\.json.\n/    AND (name = \x27sayersync\/manifest.json\x27 OR name LIKE \x27%.exe\x27)\n/g'
# Só o WITH CHECK aberto: o rename do manifest para nome de .exe tem de ser pego.
# shellcheck disable=SC2016  # \$1 é da regex do perl, não do shell
falsifica renomear 's/(WITH CHECK \(\n(?:.*\n){2})    AND name = .sayersync\/manifest\.json.\n/$1    AND (name = \x27sayersync\/manifest.json\x27 OR true)\n/'

echo "✅ TEST_RELEASES_ESTREITA_OK"
