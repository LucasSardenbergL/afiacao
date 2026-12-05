#!/usr/bin/env bash
# PROVA PG17 — `scripts/db-aplicar.sh --atestar` + `scripts/db-atestar-poscondicao.ts` (rodada 2 do vigia, M2).
#
# O que prova: recibo `aplicada` de migration aplicada FORA do envelope só nasce com o EFEITO no banco,
# lido em sessão READ ONLY — nunca por declaração. Roda o db-aplicar.sh REAL contra um PG17 descartável:
# o bootstrap real (db/claude-rw-bootstrap.sql), um "psql-rw" (claude_rw) e um "psql-ro" que imita o de
# prod (psqlrc com SESSION READ ONLY; o papel PODE escrever — o read-only é do wrapper, como lá).
#
# Uso: bash db/test-db-atestar.sh                 (LC_TESTE=pt_BR.UTF-8 → servidor e cliente em pt_BR)
#      bash db/test-db-atestar.sh --falsificar    (cada sabotagem tem de deixar o seu cenário VERMELHO,
#                                                   com o CONTROLE verde na mesma invocação)
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5493}"
BOOT="$REPO_ROOT/db/claude-rw-bootstrap.sql"
ALVO_REAL="$REPO_ROOT/scripts/db-aplicar.sh"
PLANO_REAL="$REPO_ROOT/scripts/db-atestar-poscondicao.ts"
WORK="$(mktemp -d "/tmp/pgtest-db-atestar.XXXXXX")"
CDIR="$WORK/cluster"; DATA="$CDIR/data"
export LC_ALL=C LANG=C; unset LANGUAGE
LOC="${LC_TESTE:-C}"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
PASS=0; FAIL=0
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$CDIR"
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C > "$CDIR/initdb.log" 2>&1 || { echo "ERRO: initdb"; tail -c 600 "$CDIR/initdb.log"; exit 1; }
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $CDIR -c listen_addresses=localhost -c lc_messages=$LOC" -l "$CDIR/pg.log" -w start > "$CDIR/pgctl.log" 2>&1 \
  || { echo "ERRO: o cluster não subiu (lc_messages=$LOC)"; tail -c 600 "$CDIR/pg.log"; exit 1; }
PSQL="$PGBIN/psql -X -v ON_ERROR_STOP=1 -h localhost -p $PORT -U postgres -d postgres"
q() { "$PGBIN/psql" -X -A -t -h localhost -p "$PORT" -U postgres -d postgres -c "$1" 2>/dev/null | tr -d ' \n'; }
$PSQL -q > "$CDIR/fixture.log" 2>&1 <<'SQL' || { echo "ERRO: fixture Supabase"; tail -c 600 "$CDIR/fixture.log"; exit 1; }
CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
CREATE TYPE public.app_role AS ENUM ('master','employee','customer');
CREATE TABLE public.user_roles (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, user_id uuid NOT NULL, role public.app_role NOT NULL);
SQL
if ! { $PSQL -f "$BOOT" > "$CDIR/boot.log" 2>&1 && grep -q BOOTSTRAP_OK "$CDIR/boot.log"; }; then echo "ERRO: bootstrap"; tail -c 600 "$CDIR/boot.log"; exit 1; fi
# psql-rw (claude_rw) e psql-ro: o RO entra como POSTGRES (pode escrever!) — só o psqlrc o põe READ ONLY, como em prod
printf '#!/usr/bin/env bash\nexec env PSQLRC=/dev/null %s/psql -h localhost -p %s -U claude_rw -d postgres "$@"\n' "$PGBIN" "$PORT" > "$CDIR/psql-rw"
printf 'SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY;\n' > "$CDIR/psqlrc-ro"
printf '#!/usr/bin/env bash\nexec env PSQLRC=%s %s/psql -h localhost -p %s -U postgres -d postgres "$@"\n' "$CDIR/psqlrc-ro" "$PGBIN" "$PORT" > "$CDIR/psql-ro"
# o wrapper QUEBRADO (sem psqlrc = sessão READ WRITE): a defesa do script não pode depender do wrapper
printf '#!/usr/bin/env bash\nexec env PSQLRC=/dev/null %s/psql -h localhost -p %s -U postgres -d postgres "$@"\n' "$PGBIN" "$PORT" > "$CDIR/psql-ro-rw"
# o RO que aponta para OUTRO banco do mesmo cluster (mesmo system_identifier): provar num e gravar no outro
$PSQL -q -c "CREATE DATABASE atestar_outro" > /dev/null 2>&1 || { echo "ERRO: CREATE DATABASE atestar_outro"; exit 1; }
printf '#!/usr/bin/env bash\nexec env PSQLRC=%s %s/psql -h localhost -p %s -U postgres -d atestar_outro "$@"\n' "$CDIR/psqlrc-ro" "$PGBIN" "$PORT" > "$CDIR/psql-ro-outro"
# o RW cuja leitura do ledger vem AMBÍGUA (a linha ESTADOS: duplicada — o `head -1` antigo decidia sobre ela)
printf '#!/usr/bin/env bash\nenv PSQLRC=/dev/null %s/psql -h localhost -p %s -U claude_rw -d postgres "$@" | awk '"'"'/^ESTADOS:/{print}{print}'"'"'\n' "$PGBIN" "$PORT" > "$CDIR/psql-rw-dup"
# o RO com GANCHO: antes da 1ª sessão de prova (stdin, sem -c), roda $CDIR/gancho.sql como postgres e o
# apaga — a escrita concorrente que cai DEPOIS do snapshot da escrita e ANTES da prova
cat > "$CDIR/psql-ro-gancho" <<EOF
#!/usr/bin/env bash
case " \$* " in *" -c "*) ;; *) if [ -f "$CDIR/gancho.sql" ]; then "$PGBIN/psql" -X -q -v ON_ERROR_STOP=1 -h localhost -p $PORT -U postgres -d postgres -f "$CDIR/gancho.sql" >/dev/null 2>&1 || touch "$CDIR/gancho.falhou"; rm -f "$CDIR/gancho.sql"; fi ;; esac
exec env PSQLRC=$CDIR/psqlrc-ro "$PGBIN/psql" -h localhost -p $PORT -U postgres -d postgres "\$@"
EOF
# o mesmo gancho, mas na 1ª chamada COM -c (a identidade do RO): cai entre a leitura do ledger e a trava
cat > "$CDIR/psql-ro-gancho-c" <<EOF
#!/usr/bin/env bash
case " \$* " in *" -c "*) if [ -f "$CDIR/gancho.sql" ]; then "$PGBIN/psql" -X -q -v ON_ERROR_STOP=1 -h localhost -p $PORT -U postgres -d postgres -f "$CDIR/gancho.sql" >/dev/null 2>&1 || touch "$CDIR/gancho.falhou"; rm -f "$CDIR/gancho.sql"; fi ;; esac
exec env PSQLRC=$CDIR/psqlrc-ro "$PGBIN/psql" -h localhost -p $PORT -U postgres -d postgres "\$@"
EOF
# o RW cuja conexão CAI no INSERT da tentativa (gravou; a resposta some, rc 2)
cat > "$CDIR/psql-rw-tcai" <<EOF
#!/usr/bin/env bash
case "\$*" in *"'tentativa'"*) env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@" >/dev/null 2>&1; exit 2 ;; esac
exec env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@"
EOF
# o RW que PERDE a resposta do recibo: a gravação acontece, mas o id/COMMIT_OK somem e o rc é 2 (conexão caída)
cat > "$CDIR/psql-rw-perde" <<EOF
#!/usr/bin/env bash
perde() { env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@" | awk '!/^(COMMIT_OK|[0-9]+)\$/{print; fflush()}'; exit 2; }
case " \$* " in
  *" -c "*) case "\$*" in *"'aplicada'"*insert*|*insert*"'aplicada'"*|*INSERT*"'aplicada'"*) perde "\$@" ;; esac ;;
  *) perde "\$@" ;;
esac
exec env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@"
EOF
# o RW que engole o id da TENTATIVA do apply (a linha foi gravada, o id não chegou)
cat > "$CDIR/psql-rw-semid" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"'tentativa'"*) env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@" | awk '!/^(ID:)?[0-9]+\$/'; exit 0 ;;
esac
exec env PSQLRC=/dev/null "$PGBIN/psql" -h localhost -p $PORT -U claude_rw -d postgres "\$@"
EOF
chmod +x "$CDIR"/psql-*
VIGIA="$WORK/vigia"

ALVO="$ALVO_REAL"; PLANO="$PLANO_REAL"; RO="$CDIR/psql-ro"; RW="$CDIR/psql-rw"; REPO_T="$REPO_ROOT"; TRAVA_T=15; MODO_T=--atestar
atestar() {  # <arquivo> [args…] → RC, saída em $WORK/out   (MODO_T=aplicar roda o apply, sem --atestar)
  local r=0 modo=(--atestar --autor 'teste ci'); mkdir -p "$VIGIA"; echo 0 > "$VIGIA/recibos-aaaa-bbbb"
  [ "$MODO_T" = aplicar ] && modo=()
  ( cd "$REPO_T" && LC_ALL="$LOC" LANG="$LOC" AFIACAO_PSQL_RW="$RW" AFIACAO_PSQL_RO="$RO" DB_ATESTAR_TRAVA_S="$TRAVA_T" \
      DB_ATESTAR_PLANO="$PLANO" LP_VIGIA_ESTADO="$VIGIA" TMPDIR="$WORK/" bash "$ALVO" "$1" ${modo[@]+"${modo[@]}"} "${@:2}" ) > "$WORK/out" 2>&1 || r=$?
  RC=$r
}
# mini_repo <arquivos…> → $WORK/mini: um repo git só com essas fixtures commitadas (para o skip-worktree não tocar o repo real)
mini_repo() {
  rm -rf "$WORK/mini"; mkdir -p "$WORK/mini/db/fixtures"
  local f; for f in "$@"; do cp "$REPO_ROOT/$f" "$WORK/mini/$f"; done
  ( cd "$WORK/mini" && git init -q && git add -A && git -c user.name=t -c user.email=t@t.invalid commit -q -m fixtures ) >/dev/null 2>&1
}
# segura_trava → um backend segura a advisory (20260909,1) do envelope; solta_trava o derruba
segura_trava() {
  "$PGBIN/psql" -X -q -h localhost -p "$PORT" -U postgres -d postgres -c "select pg_advisory_lock(20260909, 1)" -c "select pg_sleep(60)" >/dev/null 2>&1 &
  TRAVA_BG=$!; local i=0
  while [ "$i" -lt 50 ]; do [ "$(q "select count(*) from pg_locks where locktype='advisory' and classid=20260909 and objid=1 and granted")" = 1 ] && return 0; sleep 0.1; i=$((i+1)); done
  return 1
}
solta_trava() { q "select pg_terminate_backend(pid) from pg_locks where locktype='advisory' and classid=20260909 and objid=1 and granted" >/dev/null; wait "$TRAVA_BG" 2>/dev/null; true; }
recibos() { q "select count(*) from public.db_aplicacoes where arquivo='$1' and estado='aplicada'"; }
zera()    { $PSQL -q -c "delete from public.db_aplicacoes where arquivo like 'db/fixtures/db-atestar-%'" >/dev/null 2>&1; }
sql()     { $PSQL -q -c "$1" >/dev/null 2>&1; }
OKF=db/fixtures/db-atestar-ok.sql; DOF=db/fixtures/db-atestar-do-escreve.sql; DMLF=db/fixtures/db-atestar-dml.sql; FNF=db/fixtures/db-atestar-funcao.sql
# o estado CERTO da fixture ok, do zero (cada cenário estraga UMA coisa depois disto)
base_ok() { zera; sql "DROP TABLE IF EXISTS public.atestar_t CASCADE; DROP TABLE IF EXISTS public.atestar_u CASCADE"; $PSQL -q -f "$REPO_ROOT/$OKF" >/dev/null 2>&1; }
# estragado <sql que estraga> → atesta a fixture ok; 0 = recusou com 4 e sem recibo (e nomeou o FALTA esperado em $2, se dado)
estragado() { base_ok; sql "$1"; atestar "$OKF"; [ "$RC" = 4 ] && [ "$(recibos "$OKF")" = 0 ] && { [ -z "${2:-}" ] || grep -q "FALTA $2" "$WORK/out"; }; }
cfg_vazia() { sql "DROP TABLE IF EXISTS public.atestar_cfg; CREATE TABLE public.atestar_cfg (k text PRIMARY KEY, v text)"; }

# ── cenários: cada um devolve 0 = o alvo sob teste se comportou ─────────────────────────────────────
# A1 — aplicada pelo "SQL Editor" (psql cru) → atesta, recibo `aplicada` com ator manual:<autor>, cache do vigia invalidado
c_ok() { base_ok; atestar "$OKF"
  [ "$RC" = 0 ] && [ "$(recibos "$OKF")" = 1 ] && [ "$(q "select ator from public.db_aplicacoes where arquivo='$OKF' and estado='aplicada'")" = "manual:testeci" ] \
    && grep -q 'ATESTADO' "$WORK/out" && [ ! -f "$VIGIA/recibos-aaaa-bbbb" ]; }
# A2 — já atestada → 3, sem 2º recibo
c_dup() { c_ok || return 1; atestar "$OKF"; [ "$RC" = 3 ] && [ "$(recibos "$OKF")" = 1 ]; }
# A3 — função com o corpo VELHO no banco (o drift que "existe?" deixaria passar) → 4
c_corpo() { estragado "CREATE OR REPLACE FUNCTION public.atestar_soma(p_a numeric, p_b numeric DEFAULT 0) RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS \$fn\$ BEGIN RETURN p_a; END \$fn\$" 'funcao public.atestar_soma'; }
# A4 — policy ausente → 4
c_policy() { estragado "DROP POLICY atestar_t_le ON public.atestar_t"; }
# A5 — ACL: o REVOKE de anon não está no banco → 4
c_acl() { estragado "GRANT EXECUTE ON FUNCTION public.atestar_soma(numeric, numeric) TO anon" 'acl funcao public.atestar_soma(numeric, numeric) anon'; }
# A6–A8 — P0-1: função presente, corpo certo, ATRIBUTO errado (antes: nome + md5 bastavam)
c_secdef() { estragado "ALTER FUNCTION public.atestar_soma(numeric, numeric) SECURITY INVOKER" 'funcao public.atestar_soma(numeric, numeric) secdef'; }
c_spath()  { estragado "ALTER FUNCTION public.atestar_soma(numeric, numeric) RESET search_path" 'funcao public.atestar_soma(numeric, numeric) config'; }
c_volatil() { estragado "ALTER FUNCTION public.atestar_soma(numeric, numeric) STABLE" 'funcao public.atestar_soma(numeric, numeric) volatil'; }
# A9 — P0-1: só o OVERLOAD de 1 argumento existe, com o MESMO corpo e atributos (antes: nome + md5 = OK)
c_overload() { zera; sql "DROP FUNCTION IF EXISTS public.atestar_f(numeric, numeric); DROP FUNCTION IF EXISTS public.atestar_f(numeric); CREATE FUNCTION public.atestar_f(p_a numeric) RETURNS numeric LANGUAGE sql STABLE AS \$f\$ SELECT 1::numeric \$f\$"
  atestar "$FNF"; local r=$RC; sql "DROP FUNCTION public.atestar_f(numeric)"; $PSQL -q -f "$REPO_ROOT/$FNF" >/dev/null 2>&1
  [ "$r" = 4 ] && [ "$(recibos "$FNF")" = 0 ]; }
# A10 — controle da A9: a função certa → atesta (a fixture de função sozinha é provável)
c_fn_ok() { zera; sql "DROP FUNCTION IF EXISTS public.atestar_f(numeric)"; $PSQL -q -f "$REPO_ROOT/$FNF" >/dev/null 2>&1; atestar "$FNF"; [ "$RC" = 0 ] && [ "$(recibos "$FNF")" = 1 ]; }
# A11 — P0-4: ADD COLUMN IF NOT EXISTS sobre coluna que já existia com OUTRO tipo → 4
c_coltipo() { estragado "ALTER TABLE public.atestar_t ALTER COLUMN obs TYPE varchar(10)" 'coluna public.atestar_t.obs'; }
# A12 — P0-2: CREATE TABLE IF NOT EXISTS sobre tabela com coluna a MAIS → 4
c_extra() { estragado "ALTER TABLE public.atestar_t ADD COLUMN lixo int" 'colunas public.atestar_t'; }
# A13 — P0-2: índice homônimo com OUTRA definição (IF NOT EXISTS pularia) → 4
c_indice() { estragado "DROP INDEX public.atestar_t_valor_idx; CREATE INDEX atestar_t_valor_idx ON public.atestar_t (id)" 'indice public.atestar_t_valor_idx'; }
# A14 — P0-3: policy com o mesmo nome e predicado DIFERENTE → 4
c_polpred() { estragado "DROP POLICY atestar_t_le ON public.atestar_t; CREATE POLICY atestar_t_le ON public.atestar_t FOR SELECT TO authenticated USING (false)" 'policy atestar_t_le'; }
# A15 — P0-3: trigger presente, mas DESLIGADO → 4
c_trgoff() { estragado "ALTER TABLE public.atestar_t DISABLE TRIGGER atestar_t_trg" 'trigger atestar_t_trg'; }
# A16 — P0-5: REVOKE ALL de tabela com MAINTAIN (PG17) ainda concedido → 4
c_maint() { estragado "GRANT MAINTAIN ON TABLE public.atestar_t TO anon" 'acl tabela public.atestar_t anon MAINTAIN'; }
# A17 — bloco DO que ESCREVERIA (estado não semeado) → recusa (2), e o banco NÃO foi escrito
c_do() { zera; cfg_vazia; atestar "$DOF"; [ "$RC" = 2 ] && [ "$(recibos "$DOF")" = 0 ] && [ "$(q "select count(*) from public.atestar_cfg")" = 0 ] && grep -q 'RECUSA_SEM_PROVA' "$WORK/out"; }
# A18 — P0-6: o MESMO DO com o estado já semeado continua recusado (passar em READ ONLY não prova o ramo)
c_do_guarda() { zera; cfg_vazia; $PSQL -q -f "$REPO_ROOT/$DOF" >/dev/null 2>&1; atestar "$DOF"; [ "$RC" = 2 ] && [ "$(recibos "$DOF")" = 0 ] && grep -q 'NAO_PROVAVEL DO' "$WORK/out"; }
# A19 — wrapper read-only QUEBRADO (sessão READ WRITE) + --pos que ESCREVE: nada escrito, nada atestado
c_ro_quebrado() { zera; cfg_vazia; sql "INSERT INTO public.atestar_cfg VALUES ('modo','novo')"
  RO="$CDIR/psql-ro-rw" atestar "$DMLF" --pos db/fixtures/db-atestar-pos-escreve.sql
  [ "$RC" != 0 ] && [ "$(recibos "$DMLF")" = 0 ] && [ "$(q "select count(*) from public.atestar_cfg where k='lixo'")" = 0 ]; }
# A20 — DML sem prova automática e sem --pos → 2
c_dml() { zera; atestar "$DMLF"; [ "$RC" = 2 ] && [ "$(recibos "$DMLF")" = 0 ] && grep -q 'NAO_PROVAVEL UPDATE' "$WORK/out"; }
# A21 — com --pos que PROVA o efeito → 0; com --pos que não prova → 4
c_pos() { zera; cfg_vazia; sql "INSERT INTO public.atestar_cfg VALUES ('modo','novo')"
  atestar "$DMLF" --pos db/fixtures/db-atestar-pos-nao.sql; [ "$RC" = 4 ] && [ "$(recibos "$DMLF")" = 0 ] || return 1
  atestar "$DMLF" --pos db/fixtures/db-atestar-dml-pos.sql; [ "$RC" = 0 ] && [ "$(recibos "$DMLF")" = 1 ]; }
# A22 — --pos que prova, mas o efeito NÃO está no banco → 4
c_pos_falso() { zera; cfg_vazia; atestar "$DMLF" --pos db/fixtures/db-atestar-dml-pos.sql; [ "$RC" = 4 ] && [ "$(recibos "$DMLF")" = 0 ]; }
# A23 — --pos que prova o efeito, mas declara OUTROS bytes (prova de outra migration) → 2
c_pos_outra() { zera; cfg_vazia; sql "INSERT INTO public.atestar_cfg VALUES ('modo','novo')"
  atestar "$DMLF" --pos db/fixtures/db-atestar-pos-outra.sql; [ "$RC" = 2 ] && [ "$(recibos "$DMLF")" = 0 ] && grep -q 'atesta-sha256' "$WORK/out"; }
# A24 — RO aponta para OUTRO banco (mesmo cluster, mesmo system_identifier) onde o efeito ESTÁ, e o RW (onde o
# recibo seria gravado) não o tem → 6, sem recibo. Montado assim, sem a comparação de identidade o recibo NASCE.
c_ident() { zera; sql "DROP TABLE IF EXISTS public.atestar_t CASCADE"
  "$PGBIN/psql" -X -q -v ON_ERROR_STOP=1 -h localhost -p "$PORT" -U postgres -d atestar_outro -c "DROP TABLE IF EXISTS public.atestar_t CASCADE" -f "$REPO_ROOT/$OKF" >/dev/null 2>&1 || return 1
  RO="$CDIR/psql-ro-outro" atestar "$OKF"; [ "$RC" = 6 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'mesmo banco' "$WORK/out"; }
# A25 — leitura do ledger AMBÍGUA (duas linhas ESTADOS:) → 6, sem recibo
c_ledger() { base_ok; RW="$CDIR/psql-rw-dup" atestar "$OKF"; [ "$RC" = 6 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'ledger veio ambígua' "$WORK/out"; }

gancho() { rm -f "$CDIR/gancho.falhou"; printf '%s\n' "$1" > "$CDIR/gancho.sql"; }
gancho_rodou() { [ ! -f "$CDIR/gancho.sql" ] && [ ! -f "$CDIR/gancho.falhou" ]; }
# A26 — a prova lê o SNAPSHOT da escrita: um efeito que só aparece DEPOIS dele (gancho no RO) não vale → 4
c_snap() { base_ok; sql "DROP POLICY atestar_t_le ON public.atestar_t"
  gancho "CREATE POLICY atestar_t_le ON public.atestar_t FOR SELECT TO authenticated USING (true);"
  RO="$CDIR/psql-ro-gancho" atestar "$OKF"; gancho_rodou || { RC=gancho_falhou; return 1; }
  [ "$RC" = 4 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'FALTA policy atestar_t_le' "$WORK/out" \
    && [ "$(q "select count(*) from pg_policy where polname='atestar_t_le'")" = 1 ]; }
# A27 — o efeito SOME depois do snapshot (escritor fora do envelope): a prova FRESCA, com o recibo ainda não
# commitado, o vê → 4 e NENHUM recibo (o vigia nunca vê um recibo que não foi conferido no estado de agora)
c_deriva() { base_ok
  gancho "DROP POLICY atestar_t_le ON public.atestar_t;"
  RO="$CDIR/psql-ro-gancho" atestar "$OKF"; gancho_rodou || { RC=gancho_falhou; return 1; }
  [ "$RC" = 4 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'snapshot FRESCO' "$WORK/out"; }
# A28 — outro recibo destes bytes nasce no meio (o índice único recusa o nosso) → 3, e o ledger fica com o DELE
c_corrida() { base_ok; local sha; sha="$(shasum -a 256 "$REPO_ROOT/$OKF" | awk '{print $1}')"
  gancho "INSERT INTO public.db_aplicacoes (arquivo, sha256, commit_sha, estado, ator, concluido_em) VALUES ('$OKF', '$sha', 'abc1234', 'aplicada', 'manual:outro', now());"
  RO="$CDIR/psql-ro-gancho" atestar "$OKF"; gancho_rodou || { RC=gancho_falhou; return 1; }
  [ "$RC" = 3 ] && [ "$(recibos "$OKF")" = 1 ] && [ "$(q "select ator from public.db_aplicacoes where arquivo='$OKF' and estado='aplicada'")" = "manual:outro" ]; }
# A29 — a trava do envelope ocupada (um apply em curso) → 6, sem recibo: prova e recibo não cruzam um apply
c_trava() { base_ok; segura_trava || { RC=trava_nao_subiu; return 1; }
  TRAVA_T=1 atestar "$OKF"; solta_trava
  [ "$RC" = 6 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'trava do envelope' "$WORK/out"; }
# A30 — o COMMIT chega e a RESPOSTA se perde (rc 2): o ledger mostra o recibo deste autor → 0, nunca "6 não gravei"
c_perde() { base_ok; RW="$CDIR/psql-rw-perde" atestar "$OKF"
  [ "$RC" = 0 ] && [ "$(recibos "$OKF")" = 1 ] && grep -q 'o COMMIT chegou' "$WORK/out"; }
# A31 — a migration editada sob skip-worktree (git status LIMPO, bytes ≠ blob do commit) → 2, sem recibo
c_blob_mig() { base_ok; mini_repo "$OKF"
  ( cd "$WORK/mini" && printf '%s\n' '-- editado fora do commit' >> "$OKF" && git update-index --skip-worktree "$OKF" ) || return 1
  [ -z "$(cd "$WORK/mini" && git status --porcelain)" ] || { RC=status_sujo; return 1; }
  REPO_T="$WORK/mini" atestar "$OKF"
  [ "$RC" = 2 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'NÃO são os do commit' "$WORK/out"; }
# A32 — o --pos editado sob skip-worktree para imprimir POSCONDICAO_OK sem o efeito → 2, sem recibo
c_blob_pos() { zera; cfg_vazia; mini_repo "$DMLF" db/fixtures/db-atestar-dml-pos.sql
  ( cd "$WORK/mini" && { sed -n 1,2p db/fixtures/db-atestar-dml-pos.sql; printf '%s\n' "SELECT 'POSCONDICAO_OK';"; } > p.tmp \
      && mv p.tmp db/fixtures/db-atestar-dml-pos.sql && git update-index --skip-worktree db/fixtures/db-atestar-dml-pos.sql ) || return 1
  [ -z "$(cd "$WORK/mini" && git status --porcelain)" ] || { RC=status_sujo; return 1; }
  REPO_T="$WORK/mini" atestar "$DMLF" --pos db/fixtures/db-atestar-dml-pos.sql
  [ "$RC" = 2 ] && [ "$(recibos "$DMLF")" = 0 ] && grep -q 'NÃO são os do commit' "$WORK/out"; }
# A33 — apply: a tentativa foi GRAVADA e o id não chegou → 5 (estado gravado), nunca "6 não consegui"; nada aplicado
c_tent_id() { zera; sql "DROP FUNCTION IF EXISTS public.atestar_f(numeric, numeric)"
  MODO_T=aplicar RW="$CDIR/psql-rw-semid" atestar "$FNF"; local r=$RC
  local fn; fn="$(q "select count(*) from pg_proc where proname='atestar_f'")"
  $PSQL -q -f "$REPO_ROOT/$FNF" >/dev/null 2>&1; RC=$r
  [ "$r" = 5 ] && grep -q 'tentativa' "$WORK/out" && [ "$fn" = 0 ] && [ "$(recibos "$FNF")" = 0 ] \
    && [ "$(q "select count(*) from public.db_aplicacoes where arquivo='$FNF' and estado='tentativa'")" = 1 ]; }

# A34 — apply: a conexão CAI no INSERT da tentativa (rc 2, a linha gravada) → 5, nunca "6 abortei antes"
c_tent_cai() { zera; sql "DROP FUNCTION IF EXISTS public.atestar_f(numeric, numeric)"
  MODO_T=aplicar RW="$CDIR/psql-rw-tcai" atestar "$FNF"; local r=$RC
  local fn; fn="$(q "select count(*) from pg_proc where proname='atestar_f'")"
  $PSQL -q -f "$REPO_ROOT/$FNF" >/dev/null 2>&1; RC=$r
  [ "$r" = 5 ] && [ "$fn" = 0 ] && [ "$(q "select count(*) from public.db_aplicacoes where arquivo='$FNF' and estado='tentativa'")" = 1 ]; }
# A35 — um apply termina 'desconhecido' ENTRE a leitura do ledger e a trava → 5, sem recibo (relido sob a trava)
c_desc_meio() { base_ok; local sha; sha="$(shasum -a 256 "$REPO_ROOT/$OKF" | awk '{print $1}')"
  gancho "INSERT INTO public.db_aplicacoes (arquivo, sha256, commit_sha, estado, concluido_em) VALUES ('$OKF', '$sha', 'abc1234', 'desconhecido', now());"
  RO="$CDIR/psql-ro-gancho-c" atestar "$OKF"; gancho_rodou || { RC=gancho_falhou; return 1; }
  [ "$RC" = 5 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'DESCONHECIDA' "$WORK/out"; }
# A36 — uma 'tentativa' RECENTE destes bytes (apply em curso / recém-caído) aparece antes da trava → 5, sem recibo
c_tent_meio() { base_ok; local sha; sha="$(shasum -a 256 "$REPO_ROOT/$OKF" | awk '{print $1}')"
  gancho "INSERT INTO public.db_aplicacoes (arquivo, sha256, commit_sha, estado) VALUES ('$OKF', '$sha', 'abc1234', 'tentativa');"
  RO="$CDIR/psql-ro-gancho-c" atestar "$OKF"; gancho_rodou || { RC=gancho_falhou; return 1; }
  [ "$RC" = 5 ] && [ "$(recibos "$OKF")" = 0 ] && grep -q 'apply em curso' "$WORK/out"; }

# ID de cada cenário: o assert que a falsificação nomeia (idioma do falsificar-exige-assert-gate, R1/R2)
CENARIOS="A1:c_ok A2:c_dup A3:c_corpo A4:c_policy A5:c_acl A6:c_secdef A7:c_spath A8:c_volatil A9:c_overload A10:c_fn_ok A11:c_coltipo A12:c_extra A13:c_indice A14:c_polpred A15:c_trgoff A16:c_maint A17:c_do A18:c_do_guarda A19:c_ro_quebrado A20:c_dml A21:c_pos A22:c_pos_falso A23:c_pos_outra A24:c_ident A25:c_ledger A26:c_snap A27:c_deriva A28:c_corrida A29:c_trava A30:c_perde A31:c_blob_mig A32:c_blob_pos A33:c_tent_id A34:c_tent_cai A35:c_desc_meio A36:c_tent_meio"
rodada() {  # [IDs…] roda os cenários pedidos (todos, sem argumento) contra o ALVO/PLANO atuais; imprime `  ✓ <ID> ` / `  ✗ <ID> `
  local item id fn
  PASS=0; FAIL=0
  for item in $CENARIOS; do
    id="${item%%:*}"; fn="${item#*:}"
    if [ "$#" -gt 0 ] && ! printf ' %s ' "$*" | grep -q " $id "; then continue; fi
    if "$fn"; then ok "$id $fn"; else nok "$id $fn" "rc=$RC $(tail -c 300 "$WORK/out" | tr '\n' ' ')"; fi
  done
}
# ok/nok imprimem "  ✅ …"/"  ❌ …"; a falsificação casa o ID pela linha exata
ok()  { PASS=$((PASS+1)); printf '  ✓ %s\n' "$1"; }
nok() { FAIL=$((FAIL+1)); printf '  ✗ %s — %s\n' "$1" "$2"; }

# <sabotagem>:<IDs que TÊM de virar vermelhos>:<IDs que têm de ficar verdes — o controle da camada>
# (a rodada de cada sabotagem roda SÓ esses IDs; o controle completo roda antes, na mesma invocação)
SABOTAGENS="corpo_md5:A3:A1
falta:A4:A1
acl:A5:A1
secdef:A6:A1
config:A7:A1
volatil:A8:A1
assinatura:A9:A10
coluna:A11:A1
extras:A12:A1
indice:A13:A1
policy_pred:A14:A1
trigger_ligado:A15:A1
maintain:A16:A1
do_np:A18:A1
read_only:A19:A21
nao_provavel:A20:A21
pos_marcador:A21,A22:A20
pos_sha:A23:A21
identidade:A24:A1
ledger:A25:A1
snapshot:A26:A1
reconfere:A27:A1
reconcilia:A28,A30:A1
trava:A29:A1
blob_mig:A31:A1
blob_pos:A32:A21
tent_id:A33:A1
tent_cai:A34:A1
ledger_trava:A35,A36:A1"
# shellcheck disable=SC2016  # os $ das expressões sed são LITERAIS dos fontes sabotados
# sabotagem <nome> → ALVO/PLANO apontam para a cópia sabotada; 3 = o sed não casou (não aplicou)
sabotagem() {
  local qual expr src dst
  case "$1" in
    corpo_md5)    qual=ts;   expr='s/ AND md5(p.prosrc) = \${lit(md5(corpo))}`/`/' ;;
    falta)        qual=bash; expr='s/^    \[ -z "\$FALTAS" \] && \[ "\$NOK" = "\$NCH" \] || return 4$/    true || return 4/' ;;
    acl)          qual=ts;   expr='s/^    for (const r of rs) for (const p of lista) efeitos.push(.*$/    void rs; void lista;/' ;;
    secdef)       qual=ts;   expr="s/^  secdef: (v) => .*\$/  secdef: () => 'true',/" ;;
    config)       qual=ts;   expr="s/^  config: (v) => .*\$/  config: () => 'true',/" ;;
    volatil)      qual=ts;   expr="s/^  volatil: (v) => .*\$/  volatil: () => 'true',/" ;;
    # a assinatura tem DUAS camadas de propósito (o oid pela assinatura e o texto dos argumentos): as duas juntas
    assinatura)   qual=ts;   expr='s/^const procOid = .*$/const procOid = (sig: string) => `(SELECT p2.oid FROM pg_proc p2 WHERE p2.proname = split_part(split_part(${lit(sig)}, '"'"'('"'"', 1), '"'"'.'"'"', 2) LIMIT 1)`;/; s/ AND pg_get_function_arguments(p.oid) = \${args}`/`/' ;;
    coluna)       qual=ts;   expr='s/^    `format_type(at.atttypid, at.atttypmod) = \${fmtTipoMod(col.tipo)}`,$/    '"'"'true'"'"',/' ;;
    extras)       qual=ts;   expr='s/^    checagens.push(okSe(`(SELECT array_agg(a.attname::text ORDER BY a.attnum).*$/    void cols;/' ;;
    indice)       qual=ts;   expr='s/ AND pg_get_indexdef(x.indexrelid) = \${def})`/)`/' ;;
    policy_pred)  qual=ts;   expr='s/^    expr(.polqual., qual), expr(.polwithcheck., wc),$/    '"'"'true'"'"',/' ;;
    trigger_ligado) qual=ts; expr="s/\"tg.tgenabled = 'O'\", //" ;;
    maintain)     qual=ts;   expr="s/, 'TRIGGER', 'MAINTAIN'\\]/, 'TRIGGER']/" ;;
    do_np)        qual=ts;   expr="s/^  if (c.ehKw('do')) throw new NP(.*\$/  if (c.ehKw('do')) return { tipo: 'ignorado', motivo: 'DO' };/" ;;
    # todas as camadas do READ ONLY de uma vez sob o wrapper quebrado (cada uma sozinha é redundante DE
    # PROPÓSITO: BEGIN … READ ONLY, RO_ATIVO:on e o ROLLBACK final — docs/historico/lovable-publish-automatico.md)
    read_only)    qual=bash; expr='s/BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;/BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ;/; s/^    grep -qx .RO_ATIVO:on. "\$3" || return 1$/    true/; s/\\nROLLBACK;\\n"/\\nCOMMIT;\\n"/' ;;
    nao_provavel) qual=bash; expr='s/^    3) if \[ -z "\$POS" \]; then$/    3) if false; then/' ;;
    pos_marcador) qual=bash; expr='s/^    \[ -z "\$POS" \] || grep -qx .POSCONDICAO_OK. "\$1.pos" || {/    true || {/' ;;
    pos_sha)      qual=bash; expr='s/^    grep -qxF -- "-- atesta-sha256: \$SHA" "\$POS_SNAP" \\$/    true \\/' ;;
    identidade)   qual=bash; expr='s/^  \[ "\$ID_RO" = "\$ID_RW" \] || morre 6/  true || morre 6/' ;;
    ledger)       qual=bash; expr='s/^\[ "\$EST_LINHAS" = 1 \] || morre 6/true || morre 6/' ;;
    snapshot)     qual=bash; expr='s/^      \[ -z "\${4:-}" \] || printf "SET TRANSACTION SNAPSHOT .*$/      true/' ;;
    reconfere)    qual=bash; expr='s/^      AV=0; avalia_prova "\$AT_DIR\/fresca.out" || AV=\$?$/      AV=0/' ;;
    reconcilia)   qual=bash; expr='s/^  if ! { \[ "\$REC_OK" -eq 1 \] && .*$/  if false; then/' ;;
    trava)        qual=bash; expr='s/ FROM (SELECT pg_advisory_lock(20260909, 1)) t;"/;"/' ;;
    blob_mig)     qual=bash; expr='s/^blob_amarrado "\$ARQUIVO" "\$SNAP" \\$/true \\/' ;;
    blob_pos)     qual=bash; expr='s/^    blob_amarrado "\$POS" "\$POS_SNAP" \\$/    true \\/' ;;
    tent_id)      qual=bash; expr='s/morre 5 "a tentativa FOI gravada/morre 6 "a tentativa FOI gravada/' ;;
    tent_cai)     qual=bash; expr='s/^    \[ "\$TRC" -ne 2 \] || morre 5/    true || morre 5/' ;;
    ledger_trava) qual=bash; expr='s/^    \*desconhecido\*) morre 5 "sob a trava/    *desconhecido_nao*) morre 5 "sob a trava/; s/^  \[ "\$(printf .%s. "\$LEDGER_LINHA" | cut -d: -f3)" = 0 \] \\$/  true \\/' ;;
    *) return 3 ;;
  esac
  if [ "$qual" = ts ]; then
    # a cópia mora fora do repo: o alias `@/` não resolve lá — reescrito para o caminho absoluto NA BASE também,
    # para o "o sed casou?" comparar só a sabotagem (sem isto o planner sabotado abortava e tudo ficava vermelho)
    src="$WORK/plano-base.ts"; dst="$WORK/sab-$1.ts"
    sed "s|'@/lib/erro-mensagem'|'$REPO_ROOT/src/lib/erro-mensagem.ts'|" "$PLANO_REAL" > "$src"
  else src="$ALVO_REAL"; dst="$WORK/sab-$1.sh"; fi
  sed "$expr" "$src" > "$dst"
  cmp -s "$src" "$dst" && return 3
  if [ "$qual" = ts ]; then PLANO="$dst"; else ALVO="$dst"; fi
}

if [ "$FALSIFICAR" = 0 ]; then
  echo "▶ db:aplicar --atestar (lc_messages=$LOC)"
  rodada
  echo "PASS=$PASS FAIL=$FAIL"
  [ "$FAIL" = 0 ] && [ "$PASS" -gt 0 ] && echo "DB_ATESTAR_OK"
  [ "$FAIL" = 0 ] && [ "$PASS" -gt 0 ]
  exit $?
fi

# ── --falsificar: CONTROLE verde na MESMA invocação, antes da 1ª sabotagem ─────────────────────────────────
echo "▶ falsificação (lc_messages=$LOC) — CONTROLE (sem sabotagem) tem de ficar VERDE"
ALVO="$ALVO_REAL"; PLANO="$PLANO_REAL"
rodada > "$WORK/controle.log" 2>&1
if [ "$FAIL" -ne 0 ] || [ "$PASS" -lt 1 ]; then
  echo "  ❌ CONTROLE VERMELHO (PASS=$PASS FAIL=$FAIL) — abortando antes de sabotar"; tail -c 1500 "$WORK/controle.log"; exit 1
fi
echo "  ✅ controle verde: $PASS asserts"
falhas=0
for item in $SABOTAGENS; do
  sab="${item%%:*}"; resto="${item#*:}"
  verm="${resto%%:*}"; verdes=""
  [ "$resto" = "$verm" ] || verdes="${resto#*:}"
  log="$WORK/sab-$sab.log"; motivo=""
  ALVO="$ALVO_REAL"; PLANO="$PLANO_REAL"
  rc=0; sabotagem "$sab" || rc=$?
  if [ "$rc" -ne 0 ]; then
    motivo=" sabotagem não aplicou (exit $rc: o sed não casou)"
  else
    # shellcheck disable=SC2086  # IDs separados por espaço, de propósito
    rodada ${verm//,/ } ${verdes//,/ } > "$log" 2>&1
    pedidos="$(wc -w <<<"${verm//,/ } ${verdes//,/ }" | tr -d ' ')"
    if [ "$((PASS + FAIL))" -ne "$pedidos" ]; then
      motivo=" a rodada executou $((PASS + FAIL)) asserts de $pedidos pedidos: vermelho de aborto, não de assert"
    else
      for id in ${verm//,/ }; do
        if ! grep -Eq "^  ✓ ($id) " "$WORK/controle.log" || ! grep -Eq "^  ✗ ($id) " "$log"; then
          motivo="$motivo $id não virou (verde no controle → vermelho aqui);"
        fi
      done
      for id in ${verdes//,/ }; do
        grep -Eq "^  ✓ ($id) " "$log" || motivo="$motivo $id ficou VERMELHO (pré-condição: a sabotagem quebrou outra camada);"
      done
    fi
  fi
  ALVO="$ALVO_REAL"; PLANO="$PLANO_REAL"
  if [ -z "$motivo" ]; then echo "  ✅ $sab — vermelho no assert declarado ($verm)"; else falhas=$((falhas+1)); echo "  ❌ $sab —$motivo"; fi
done
total="$(wc -w <<<"$SABOTAGENS" | tr -d ' ')"
echo "SABOTAGENS: $((total - falhas)) vermelhas / $falhas falhas"
echo "PASS=$((total - falhas))  FAIL=$falhas"
[ "$falhas" -eq 0 ] && echo "DB_ATESTAR_OK"
[ "$falhas" -eq 0 ]
