#!/usr/bin/env bash
# Prova PG17 da migration 20261227190000_fin_fechamento_so_master.sql: só o master inicia, fecha, aprova e reabre o mês.
#   bash db/test-fin-fechamento-so-master.sh > log 2>&1; rc=$?
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5489 bash db/test-fin-fechamento-so-master.sh
# Policies de PRODUÇÃO → bateria (ninguém inicia) → migration 2x → bateria → estados recusados → sabotagens com controle.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/fin-fech-master.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5488}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261227190000_fin_fechamento_so_master.sql"
TRAVA="$REPO_ROOT/supabase/migrations/20261226200000_fin_mes_fechado_resultado_so_muda_se_reabrir.sql"
export PGOPTIONS='-c client_min_messages=warning'
MASTER=00000000-0000-0000-0000-0000000000a1; EQUIPE=00000000-0000-0000-0000-0000000000a2
MARCADO=00000000-0000-0000-0000-0000000000a3; CLIENTE=00000000-0000-0000-0000-0000000000a4
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
falha(){ FAIL=$((FAIL+1)); echo "  FAIL $1"; }

# t_tenta separa RLS de falta de GRANT (mesma SQLSTATE 42501) pelo texto, que o servidor traduz: idioma fixo, ordenação do locale.
P -q -c "ALTER DATABASE prove SET lc_messages = 'C'"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE IF NOT EXISTS public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE TABLE public.fin_permissoes (user_id uuid PRIMARY KEY, empresas text[], pode_ver_todas_empresas boolean, pode_fechar_mes boolean,
  pode_aprovar_fechamento boolean, pode_reabrir_fechamento boolean);
CREATE TABLE public.fin_dre_snapshots (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  regime text NOT NULL DEFAULT 'caixa', resultado_liquido numeric DEFAULT 0, UNIQUE (company, ano, mes, regime));
CREATE TABLE public.fin_fechamentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  status text NOT NULL DEFAULT 'aberto', versao int NOT NULL DEFAULT 1, aprovado_por uuid, aprovado_em timestamptz, reaberto_em timestamptz,
  snapshot_dre_caixa_id uuid REFERENCES public.fin_dre_snapshots(id), snapshot_dre_competencia_id uuid REFERENCES public.fin_dre_snapshots(id),
  UNIQUE (company, ano, mes, versao));
CREATE TABLE public.fin_fechamento_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), fechamento_id uuid NOT NULL
  REFERENCES public.fin_fechamentos(id) ON DELETE CASCADE, acao text NOT NULL, usuario_id uuid);
CREATE TABLE public.fin_period_overrides (id serial PRIMARY KEY, company text, ano int, mes int, opened_by uuid, expires_at timestamptz, closed_at timestamptz);
CREATE TABLE public.fin_contas_receber (id int PRIMARY KEY, company text, data_emissao date, categoria_codigo text, categoria_descricao text, valor_documento numeric);
CREATE TABLE public.fin_contas_pagar (LIKE public.fin_contas_receber INCLUDING ALL);
CREATE TABLE public.fin_movimentacoes (id int PRIMARY KEY, company text, data_movimento date, valor numeric);
CREATE TABLE public.fin_orcamento (id int PRIMARY KEY, company text, ano int, mes int, valor_orcado numeric);
CREATE TABLE public.fin_eventos_eventuais (id int PRIMARY KEY, company text NOT NULL, data_prevista date NOT NULL, valor numeric NOT NULL);
CREATE TABLE public.fin_estoque_valor (id int PRIMARY KEY, company text NOT NULL, valor numeric NOT NULL, data_ref date NOT NULL);
CREATE TABLE public.fin_eventos_recorrentes (id int PRIMARY KEY, company text NOT NULL, descricao text NOT NULL DEFAULT 'x', valor numeric NOT NULL,
  tipo text NOT NULL DEFAULT 'saida', categoria_dre text, is_folha boolean NOT NULL DEFAULT false, dia_do_mes int NOT NULL, inicio date NOT NULL,
  fim date, ativo boolean NOT NULL DEFAULT true, observacao text);
CREATE TABLE public.fin_categoria_dre_mapping (id int PRIMARY KEY, company text NOT NULL, omie_codigo text NOT NULL, dre_linha text NOT NULL);
-- Corpos de prod (pg_get_functiondef, 2026-12-27).
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $function$;
CREATE OR REPLACE FUNCTION public.fin_user_can_access(check_company text DEFAULT NULL::text) RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE v_perm RECORD;
BEGIN
  IF EXISTS (SELECT 1 FROM user_roles WHERE user_id = auth.uid() AND role IN ('master','employee')) THEN
    RETURN true;
  END IF;
  SELECT * INTO v_perm FROM fin_permissoes WHERE user_id = auth.uid();
  IF v_perm IS NULL THEN RETURN false; END IF;
  IF check_company IS NULL THEN RETURN true; END IF;
  RETURN v_perm.pode_ver_todas_empresas OR check_company = ANY(v_perm.empresas);
END;
$function$;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
SQL
P -q -f "$REPO_ROOT/db/fixtures/fin-mes-fechado-prod-antes.sql" >/dev/null
P -q <<'SQL'
REVOKE ALL ON FUNCTION public.fin_period_lock_trigger() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO service_role;
CREATE TRIGGER trg_mapping_gate BEFORE UPDATE ON public.fin_fechamentos FOR EACH ROW EXECUTE FUNCTION fin_check_mapping_complete_trigger();
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['fin_contas_receber','fin_contas_pagar','fin_movimentacoes','fin_orcamento','fin_estoque_valor','fin_eventos_eventuais',
    'fin_categoria_dre_mapping','fin_eventos_recorrentes'] LOOP
    EXECUTE format('CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger()', t);
  END LOOP;
END $$;
SQL
P -q --single-transaction -f "$TRAVA" >/dev/null   # a regra do mês fechado já está em prod: o ciclo do master passa pelos gatilhos dela
# Policies de prod (pg_policies, 2026-12-27).
cat > "$RODADA/policies-prod.sql" <<'SQL'
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT tablename, policyname FROM pg_policies WHERE tablename IN ('fin_fechamentos','fin_fechamento_log') LOOP
    EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename);
  END LOOP;
END $$;
ALTER TABLE public.fin_permissoes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Only admins can manage roles" ON public.user_roles;
CREATE POLICY "Only admins can manage roles" ON public.user_roles USING ((SELECT has_role(auth.uid(), 'master'::app_role))) WITH CHECK ((SELECT has_role(auth.uid(), 'master'::app_role)));
DROP POLICY IF EXISTS fin_perm_user ON public.fin_permissoes;
CREATE POLICY fin_perm_user ON public.fin_permissoes FOR SELECT USING (user_id = auth.uid() OR fin_user_can_access());
ALTER TABLE public.fin_fechamentos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fin_fechamento_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY fin_fech_write ON public.fin_fechamentos FOR UPDATE USING (EXISTS (SELECT 1 FROM fin_permissoes
  WHERE fin_permissoes.user_id = auth.uid() AND (fin_permissoes.pode_fechar_mes OR fin_permissoes.pode_aprovar_fechamento OR fin_permissoes.pode_reabrir_fechamento)));
CREATE POLICY fin_fechamentos_service ON public.fin_fechamentos USING (auth.role() = 'service_role');
CREATE POLICY fin_fechamentos_user ON public.fin_fechamentos FOR SELECT USING (fin_user_can_access(company));
CREATE POLICY fin_fechamento_log_service ON public.fin_fechamento_log USING (auth.role() = 'service_role');
CREATE POLICY fin_fechamento_log_user ON public.fin_fechamento_log FOR SELECT USING (EXISTS (SELECT 1 FROM fin_fechamentos f
  WHERE f.id = fin_fechamento_log.fechamento_id AND fin_user_can_access(f.company)));
SQL
P -q -f "$RODADA/policies-prod.sql"
P -q <<SQL
INSERT INTO public.user_roles VALUES ('$MASTER','master'), ('$EQUIPE','employee'), ('$MARCADO','employee'), ('$CLIENTE','customer');
INSERT INTO public.fin_permissoes VALUES ('$MARCADO','{oben}',true,true,true,true);
INSERT INTO public.fin_dre_snapshots (company, ano, mes, regime, resultado_liquido) SELECT 'oben', 2026, m, r, 100 FROM (VALUES (1),(2)) v(m), (VALUES ('caixa'),('competencia')) w(r);
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; RETURN 'linhas=' || n;
EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM LIKE '%row-level security%' THEN RETURN 'rls'; END IF; RAISE;
END \$f\$;
SQL

# Um caso = papel do banco, usuário e escrita, numa transação desfeita. Preparo roda como postgres.
FE="INSERT INTO public.fin_fechamentos (id,company,ano,mes) VALUES ('00000000-0000-0000-0000-0000000000f1','oben',2026,2)"
F1="'00000000-0000-0000-0000-0000000000f1'"
caso() { # nome | papel | uid | preparo | sql
  local r
  r=$(P -qAt 2>&1 <<SQL
BEGIN;
$4;
SET LOCAL ROLE $2; SET LOCAL test.role = '$2'; SET LOCAL test.uid = '$3';
SELECT public.t_tenta(\$q\$$5\$q\$);
ROLLBACK;
SQL
) || true
  printf '%s=%s\n' "$1" "$(printf '%s' "$r" | tr '\n' ' ')"
}
UPD="UPDATE public.fin_fechamentos SET status='em_revisao' WHERE id=$F1"
FECHADO="$FE; UPDATE public.fin_fechamentos SET status='em_revisao'; UPDATE public.fin_fechamentos SET status='fechado'"
EM_REVISAO="$FE; UPDATE public.fin_fechamentos SET status='em_revisao'"
APROVADO="$FECHADO; UPDATE public.fin_fechamentos SET aprovado_em=now()"
bateria() {
  local quem uid papel
  for quem in master equipe marcado cliente anon; do
    papel=authenticated
    case $quem in master) uid=$MASTER;; equipe) uid=$EQUIPE;; marcado) uid=$MARCADO;; cliente) uid=$CLIENTE;; anon) uid=""; papel=anon;; esac
    caso "inicia_$quem"  $papel "$uid" "SET LOCAL test.prep = 1" "$FE"
    caso "revisa_$quem"  $papel "$uid" "$FE" "$UPD"
    caso "fecha_$quem"   $papel "$uid" "$EM_REVISAO" "UPDATE public.fin_fechamentos SET status='fechado' WHERE id=$F1"
    caso "aprova_$quem"  $papel "$uid" "$FECHADO" "UPDATE public.fin_fechamentos SET status='fechado', aprovado_em=now() WHERE id=$F1"
    caso "reabre_$quem"  $papel "$uid" "$APROVADO" "UPDATE public.fin_fechamentos SET status='reaberto', reaberto_em=now() WHERE id=$F1"
    caso "apaga_$quem"   $papel "$uid" "$FE" "DELETE FROM public.fin_fechamentos WHERE id=$F1"
    [ $quem = master ] || caso "vira_master_$quem" $papel "$uid" "SET LOCAL test.prep = 1" "INSERT INTO public.user_roles VALUES (coalesce(nullif('$uid',''),'$CLIENTE')::uuid,'master')"
    caso "log_$quem"     $papel "$uid" "$FE" "INSERT INTO public.fin_fechamento_log (fechamento_id,acao,usuario_id) VALUES ($F1,'criar',nullif('$uid','')::uuid)"
  done
  caso "log_master_por_outro" authenticated "$MASTER" "$FE" "INSERT INTO public.fin_fechamento_log (fechamento_id,acao,usuario_id) VALUES ($F1,'criar','$EQUIPE')"
  caso "log_master_sem_nome"  authenticated "$MASTER" "$FE" "INSERT INTO public.fin_fechamento_log (fechamento_id,acao) VALUES ($F1,'criar')"
  caso "servidor_inicia" service_role "" "SET LOCAL test.prep = 1" "$FE"
  caso "equipe_le"  authenticated "$EQUIPE" "$FE" "SELECT 1 FROM public.fin_fechamentos"
  caso "cliente_le" authenticated "$CLIENTE" "$FE" "SELECT 1 FROM public.fin_fechamentos"
}
esperado() { # só o master escreve; todo o resto é recusado (INSERT) ou não alcança linha (UPDATE/DELETE)
  local quem v a
  for quem in master equipe marcado cliente anon; do
    if [ $quem = master ]; then v='linhas=1'; a='linhas=1'; else v='rls'; a='linhas=0'; fi
    printf 'inicia_%s=%s\nrevisa_%s=%s\nfecha_%s=%s\naprova_%s=%s\nreabre_%s=%s\napaga_%s=linhas=0\n' $quem $v $quem $a $quem $a $quem $a $quem $a $quem
    [ $quem = master ] || printf 'vira_master_%s=rls\n' $quem
    printf 'log_%s=%s\n' $quem $v
  done
  printf 'log_master_por_outro=rls\nlog_master_sem_nome=rls\nservidor_inicia=linhas=1\nequipe_le=linhas=1\ncliente_le=linhas=0\n'
}
esperado > "$RODADA/esp"
confere() { # nome | casos que DEVEM divergir
  local dif; bateria > "$RODADA/obs"
  [ "$(wc -l < "$RODADA/obs")" -eq "$(wc -l < "$RODADA/esp")" ] || { falha "$1 (bateria incompleta)"; return; }
  dif=$(diff "$RODADA/esp" "$RODADA/obs" | sed -n 's/^> \([a-z_]*\)=.*/\1/p' | tr '\n' ' ' | sed 's/ $//') || true
  if [ "$dif" = "$2" ]; then ok "$1"; else falha "$1: divergiu [$dif], devia [$2]"; diff "$RODADA/esp" "$RODADA/obs" | head -12 || true; fi
}
aplica() { P -q --single-transaction -f "$1" 2>&1; }

echo "── ANTES (produção) ──"
confere "antes: ninguem inicia, e quem tem a marca mexe" "inicia_master revisa_master fecha_master aprova_master reabre_master log_master revisa_marcado fecha_marcado aprova_marcado reabre_marcado"
aplica "$MIG" >/dev/null; confere "depois: so o master" ""
aplica "$MIG" >/dev/null; confere "aplicada 2x" ""

echo "── ciclo inteiro do master, pelos gatilhos reais ──"
CICLO=$(P -qAt 2>&1 <<SQL
BEGIN; SET LOCAL ROLE authenticated; SET LOCAL test.role='authenticated'; SET LOCAL test.uid='$MASTER';
$FE; $UPD; UPDATE public.fin_fechamentos SET status='fechado'; UPDATE public.fin_fechamentos SET aprovado_em=now(), aprovado_por='$MASTER';
RESET ROLE; SELECT 'travado=' || public.fin_mes_travado_por('oben',2026,2)::text;
SET LOCAL ROLE authenticated; UPDATE public.fin_fechamentos SET status='reaberto', reaberto_em=now();
RESET ROLE; SELECT 'reaberto=' || coalesce(public.fin_mes_travado_por('oben',2026,2)::text,'livre');
ROLLBACK;
SQL
) || true
case "$CICLO" in travado=2026-02*reaberto=livre) ok "master fecha e trava; reabre e destrava";; *) falha "ciclo do master: $CICLO";; esac

echo "── estados que a migration recusa ──"
recusa() { # nome | sql de preparo | marca
  local s; s=$(P -q --single-transaction -c "$2" -f "$MIG" 2>&1) && { falha "$1 (aplicou)"; return; }
  if [[ "$s" == *"$3"* ]]; then   # sem pipe: `grep -q` sai no 1º acerto e, com pipefail, o printf cortado (141) reprovava
    ok "$1"; else falha "$1: $s"; fi
}
recusa "PRE policy desconhecida" "CREATE POLICY outra ON public.fin_fechamentos FOR INSERT WITH CHECK (true)" "outra desconhecida"
recusa "PRE fin_fech_write mudou" "CREATE POLICY fin_fech_write ON public.fin_fechamentos FOR UPDATE USING (true)" "fin_fech_write mudou"
recusa "PRE service afrouxada" "ALTER POLICY fin_fechamentos_service ON public.fin_fechamentos USING (auth.uid() IS NOT NULL)" "fin_fechamentos_service mudou"
recusa "PRE sem leitura" "DROP POLICY fin_fechamentos_user ON public.fin_fechamentos" "fin_fechamentos_user ausente"
recusa "POS sem GRANT" "REVOKE UPDATE ON public.fin_fechamentos FROM authenticated" "POS FALHOU: falta GRANT"
recusa "POS RLS desligada" "ALTER TABLE public.fin_fechamentos DISABLE ROW LEVEL SECURITY" "POS FALHOU: RLS desligada"
recusa "POS has_role inacessivel" "REVOKE EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) FROM PUBLIC, authenticated" "POS FALHOU: authenticated"
sed 's/^DROP POLICY IF EXISTS fin_fech_write .*//' "$MIG" > "$RODADA/sab.sql"
P -q -f "$RODADA/policies-prod.sql"
if S=$(P -q --single-transaction -f "$RODADA/sab.sql" 2>&1); then falha "POS via antiga viva (aplicou)"
elif [[ "$S" == *"POS FALHOU: quem escreve"* ]]; then ok "POS via antiga viva"; else falha "POS via antiga: $S"; fi

echo "── SABOTAGENS (a PÓS sai do caminho: aqui quem acusa é a bateria) ──"
# shellcheck disable=SC2016  # o $post$ é literal do SQL
sed '/^DO \$post\$/,/^\$post\$;/d' "$MIG" > "$RODADA/sem-pos.sql"
sabota() { # nome | sed | divergências
  sed "$2" "$RODADA/sem-pos.sql" > "$RODADA/sab.sql"
  cmp -s "$RODADA/sem-pos.sql" "$RODADA/sab.sql" && { echo "HARNESS VERMELHO: sed sem efeito ($1)"; exit 1; }
  P -q -f "$RODADA/policies-prod.sql"; aplica "$RODADA/sab.sql" >/dev/null; confere "$1" "$3"
}
M="public.has_role(auth.uid(), 'master'::public.app_role)"
sabota "S0 controle: so sem a POS" 's/^-- PÓS.*//' ""
sabota "S1 INSERT aberto a qualquer logado" "/insert_master ON public.fin_fechamentos\$/,/;/ s/WITH CHECK (.*/WITH CHECK (true);/" "inicia_equipe inicia_marcado inicia_cliente"
sabota "S2 UPDATE aberto a equipe" "/update_master ON public.fin_fechamentos\$/,/;/ s/$M/public.fin_user_can_access(company)/" \
  "revisa_equipe fecha_equipe aprova_equipe reabre_equipe revisa_marcado fecha_marcado aprova_marcado reabre_marcado"
sabota "S7 equipe so na transicao de fechar" "s/^-- PÓS.*/CREATE POLICY furo ON public.fin_fechamentos FOR UPDATE USING (status = 'em_revisao' AND public.fin_user_can_access(company)) WITH CHECK (status = 'fechado');/" "fecha_equipe fecha_marcado"
sabota "S3 via antiga continua" 's/^DROP POLICY IF EXISTS fin_fech_write .*//' "revisa_marcado fecha_marcado aprova_marcado reabre_marcado"
sabota "S4 log em nome de outro" 's/ AND usuario_id = auth.uid()//' "log_master_por_outro log_master_sem_nome"
sabota "S5 log aberto a equipe" "/log_insert_master ON public.fin_fechamento_log\$/,/;/ s/$M AND //" "log_equipe log_marcado log_cliente"
sabota "S6 INSERT nao criado" "/^CREATE POLICY fin_fechamentos_insert_master/,/;/d" "inicia_master"

P -q -f "$RODADA/policies-prod.sql"; aplica "$MIG" >/dev/null; confere "restaurada" ""
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
