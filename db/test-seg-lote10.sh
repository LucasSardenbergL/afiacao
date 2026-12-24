#!/usr/bin/env bash
# Prova PG17 da migration 20261224150000_seg_scanner_lote10.sql (scanner Lovable, lote 10).
#   bash db/test-seg-lote10.sh > log 2>&1; echo $?          (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5499 bash db/test-seg-lote10.sh
# ANTES (o furo existe) → migration 2x → DEPOIS com controles → sabotagens, uma camada por vez.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
RODADA="$(mktemp -d /tmp/seg-lote10.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5498}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres base
DB=base
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261224150000_seg_scanner_lote10.sql"

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null

M=00000000-0000-0000-0000-0000000000a1   # master
F=00000000-0000-0000-0000-0000000000f1   # vendedor, dono da carteira de C1
G=00000000-0000-0000-0000-0000000000f2   # vendedor colega, dono da carteira de C2
C1=00000000-0000-0000-0000-0000000000c1  # cliente
C2=00000000-0000-0000-0000-0000000000c2  # outro cliente
C3=00000000-0000-0000-0000-0000000000c3  # cliente que ficou na carteira do ex-funcionário
D=00000000-0000-0000-0000-0000000000d1   # ex-funcionário: sem papel, dono de linhas antigas
P -q <<SQL
GRANT USAGE ON SCHEMA public, private, auth TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
-- Posteriores ao snapshot: corpos vivos em 2026-12-24.
CREATE OR REPLACE FUNCTION private.carteira_ve_tudo() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS
  \$f\$ SELECT (SELECT auth.uid()) IS NOT NULL AND COALESCE(public.has_role((SELECT auth.uid()), 'master'::public.app_role), false) \$f\$;
CREATE OR REPLACE FUNCTION private.carteira_clientes_visiveis() RETURNS SETOF uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS
  \$f\$ SELECT a.customer_user_id FROM public.carteira_assignments a WHERE a.owner_user_id = (SELECT auth.uid()) AND a.eligible IS TRUE
     UNION SELECT a.customer_user_id FROM public.carteira_assignments a JOIN public.carteira_coverage c ON c.covered_user_id = a.owner_user_id
      WHERE c.covering_user_id = (SELECT auth.uid()) AND a.eligible IS TRUE AND c.active AND (c.valid_until IS NULL OR c.valid_until > now()) \$f\$;
CREATE TABLE IF NOT EXISTS public.cobranca_caso (dona_user_id uuid, atualizado_em timestamptz, atualizado_por uuid, fechado_em timestamptz);
GRANT EXECUTE ON FUNCTION private.carteira_ve_tudo(), private.carteira_clientes_visiveis(), private.cap_carteira_ler(uuid) TO authenticated;
SQL
P -q --single-transaction -f "$REPO_ROOT/supabase/migrations/20261127120000_desligamento_funcionario.sql" >/dev/null
P -q <<SQL
SET session_replication_role = replica;
INSERT INTO auth.users(id) VALUES ('$M'),('$F'),('$G'),('$C1'),('$C2'),('$C3'),('$D');
INSERT INTO public.user_roles(user_id, role) VALUES ('$M','master'),('$F','employee'),('$G','employee'),('$C1','customer'),('$C2','customer');
INSERT INTO public.profiles(user_id, name, is_employee) VALUES
  ('$M','Master',true),('$F','Func',true),('$G','Colega',true),('$C1','Um',false),('$C2','Dois',false),('$D','Saiu',false);
SQL
P -q <<'SQL'
CREATE FUNCTION public.t_insert(t text, coluna_dono text, dono uuid, cliente uuid) RETURNS text LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE cols text := ''; vals text := ''; a record; v text;
BEGIN
  FOR a IN SELECT at.attname, at.atttypid, at.atttypid::regtype::text AS tipo, at.attnotnull, at.atthasdef,
                  ty.typtype, ty.typcategory, at.attgenerated
             FROM pg_attribute at JOIN pg_type ty ON ty.oid = at.atttypid
            WHERE at.attrelid = ('public.' || t)::regclass AND at.attnum > 0 AND NOT at.attisdropped LOOP
    CONTINUE WHEN a.attgenerated <> '';
    IF a.attname = coluna_dono THEN v := quote_literal(dono);
    ELSIF a.attname = 'customer_user_id' THEN v := quote_literal(cliente);
    ELSIF a.attnotnull AND NOT a.atthasdef THEN
      v := CASE WHEN a.typtype = 'e' THEN quote_literal((SELECT enumlabel FROM pg_enum WHERE enumtypid = a.atttypid ORDER BY enumsortorder LIMIT 1))
                WHEN a.tipo = 'uuid' THEN quote_literal(cliente)
                WHEN a.tipo = 'jsonb' THEN '''{}''' WHEN a.tipo = 'boolean' THEN 'false'
                WHEN a.typcategory = 'D' THEN 'now()' WHEN a.typcategory = 'N' THEN '1'
                WHEN a.typcategory = 'A' THEN '''{}''' ELSE quote_literal(gen_random_uuid()) END;
    ELSE CONTINUE; END IF;
    cols := cols || ',' || quote_ident(a.attname); vals := vals || ',' || v;
  END LOOP;
  RETURN format('INSERT INTO public.%I(%s) VALUES (%s)', t, substr(cols, 2), substr(vals, 2));
END $$;
DO $$ DECLARE c record; BEGIN   -- CHECKs de vocabulário não são objeto desta prova
  FOR c IN SELECT conrelid::regclass t, conname FROM pg_constraint WHERE contype = 'c' AND conrelid::regclass::text = ANY (ARRAY[
    'call_log','farmer_calls','farmer_mixgap_feedback','farmer_copilot_sessions','farmer_recommendations','farmer_bundle_recommendations',
    'farmer_client_scores','customer_visit_scores','route_visits','carteira_coverage','route_contact_log','standard_processes','recurring_schedules',
    'addresses','cliente_grupos','cliente_grupo_membros','pedidos_programados','acoes_execucoes','carteira_assignments','fin_permissoes']) LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', c.t, c.conname);
  END LOOP; END $$;
SQL
P -q -c "CREATE FUNCTION public.t_nada() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NULL; END'"
R() { P -q -c "SET session_replication_role = replica" "$@"; }
semeia() { R -c "$(P -qAt -c "SELECT public.t_insert('$1','$2','$3','$4')")"; }   # tabela · coluna do dono · dono · cliente
dono() { case "$1" in farmer_mixgap_feedback) echo seller_user_id ;; route_visits) echo visited_by ;; carteira_coverage) echo covered_user_id ;; *) echo farmer_id ;; esac; }
LIDAS="call_log farmer_calls farmer_mixgap_feedback farmer_copilot_sessions farmer_recommendations farmer_bundle_recommendations route_visits carteira_coverage"
for t in $LIDAS; do semeia "$t" "$(dono "$t")" $D $C2; semeia "$t" "$(dono "$t")" $F $C1; done
semeia carteira_assignments owner_user_id $F $C1; semeia carteira_assignments owner_user_id $G $C2
R -c "UPDATE public.carteira_assignments SET eligible = true"
semeia carteira_assignments owner_user_id $D $C3
R -c "UPDATE public.carteira_assignments SET eligible = true"
SCORES="farmer_client_scores customer_visit_scores"
for t in $SCORES; do semeia "$t" farmer_id $D $C3; semeia "$t" farmer_id $F $C1; done
semeia route_queue_snapshot farmer_id $F $C1; semeia route_queue_snapshot farmer_id $G $C2
semeia route_contact_log farmer_id $F $C1; semeia route_contact_log farmer_id $G $C2
A1=00000000-0000-0000-0000-00000000ad01; A2=00000000-0000-0000-0000-00000000ad02
semeia addresses user_id $C1 $C1; R -c "UPDATE public.addresses SET id = '$A1' WHERE user_id = '$C1'"
semeia addresses user_id $C2 $C2; R -c "UPDATE public.addresses SET id = '$A2' WHERE user_id = '$C2'"
for u in $D $F; do semeia standard_processes created_by "$u" $C1; R -c "UPDATE public.standard_processes SET status = 'draft' WHERE created_by = '$u'"; done
semeia recurring_schedules user_id $C1 $C1; R -c "UPDATE public.recurring_schedules SET address_id = '$A1'"
semeia cliente_grupos created_by $G $C1; semeia cliente_grupo_membros confirmed_by $G $C1
semeia pedidos_programados created_by $G $C1
R -c "UPDATE public.cliente_grupo_membros SET grupo_id = (SELECT id FROM public.cliente_grupos LIMIT 1)"
semeia acoes_execucoes executado_por $F $C1
R -c "INSERT INTO public.sync_state(entity_type, account, status, last_sync_at) VALUES ('carteira_rebuild','global','complete', now() - interval '1 day')"
R -c "UPDATE public.acoes_execucoes SET acao = 'acao.certa', executado_por_nome = 'Func', origem = 'manual'"

# como <uid> <role> <sql> → última linha da saída, ou ERR:<sqlstate>. Triggers LIGADOS. Sempre desfaz.
como() {
  local saida
  if saida="$(P -qAt -v VERBOSITY=sqlstate 2>&1 <<SQL
BEGIN;
SELECT pg_catalog.set_config('request.jwt.claims', CASE WHEN '$1' = '' THEN '' ELSE '{"sub":"$1"}' END, true) \g /dev/null
SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE $2;
$3;
ROLLBACK;
SQL
)"; then printf '%s\n' "$saida" | tail -1
  else printf '%s\n' "$saida" | grep -oE '(ERROR|ERRO):  [0-9A-Z]{5}' | head -1 | sed -E 's/^[A-Z]+:  /ERR:/'; fi
}
OKS=0; FALHAS=0; MUDO=0
eq() { # nome · obtido · esperado
  if [ "$2" = "$3" ]; then OKS=$((OKS+1)); [ "$MUDO" = 1 ] || echo "OK   $1"
  else FALHAS=$((FALHAS+1)); [ "$MUDO" = 1 ] || echo "FALHOU $1: veio [$2], esperado [$3]"; fi
}
n() { como "$1" authenticated "SELECT count(*) FROM public.$2 WHERE $3"; }

COB="INSERT INTO public.carteira_coverage(covering_user_id, covered_user_id, created_by) VALUES"
AGE() { P -qAt -c "SELECT replace(public.t_insert('recurring_schedules','user_id','$1','$1'), 'public.recurring_schedules(', 'public.recurring_schedules(address_id,')" | sed "s/VALUES (/VALUES ('$2',/"; }
PP="$(P -qAt -c "SELECT public.t_insert('pedidos_programados','created_by','$G','$C1')")"
FQ="$(P -qAt -c "SELECT public.t_insert('route_queue_snapshot','farmer_id','$F','$C2')")"
MB="INSERT INTO public.cliente_grupo_membros(grupo_id, documento, relation_type, confirmed_by) SELECT id, '11222333000181', 'filial', '$G' FROM public.cliente_grupos"
GR="INSERT INTO public.cliente_grupos(nome, created_by) VALUES ('x','$G') RETURNING created_by"
AE="INSERT INTO public.acoes_execucoes(acao, origem, executado_por, executado_por_nome, status) VALUES ('a.b','manual','$F','Outra Pessoa','ok') RETURNING executado_por_nome"

furos() { # $1 = ANTES|DEPOIS: o que o furo deixava e o que tem de passar a dar
  local a=$1 t
  for t in $LIDAS; do eq "$a $t: ex-funcionário lê linha antiga" "$(n $D "$t" "$(dono "$t") = '$D'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"; done
  eq "$a rota: vendedor vê contato do colega" "$(n $F route_contact_log "farmer_id = '$G'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"
  for t in $SCORES; do eq "$a $t: ex-funcionário lê a carteira que ficou" "$(n $D "$t" "customer_user_id = '$C3'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"; done
  eq "$a fila: vendedor vê a do colega" "$(n $F route_queue_snapshot "farmer_id = '$G'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"
  eq "$a cobertura: passa a de alguém para CLIENTE" "$(como $F authenticated "UPDATE public.carteira_coverage SET covering_user_id = '$C1', active = true WHERE covered_user_id = '$F'; SELECT 'gravou'")" "$([ "$a" = ANTES ] && echo gravou || echo ERR:42501)"
  eq "$a cobertura: regrava quem liberou" "$(como $F authenticated "RESET ROLE; SET LOCAL session_replication_role = replica; UPDATE public.carteira_coverage SET created_by = '$F', covering_user_id = '$G'; SET LOCAL session_replication_role = origin; SET LOCAL ROLE authenticated; UPDATE public.carteira_coverage SET created_by = '$M' WHERE covered_user_id = '$F' RETURNING created_by")" "$([ "$a" = ANTES ] && echo $M || echo $F)"
  eq "$a processo: ex-funcionário edita o rascunho" "$(como $D authenticated "WITH u AS (UPDATE public.standard_processes SET updated_at = now() WHERE created_by = '$D' RETURNING 1) SELECT count(*) FROM u")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"
  eq "$a grupo: inclui membro em nome do colega" "$(como $F authenticated "DELETE FROM public.cliente_grupo_membros; $MB RETURNING confirmed_by")" "$([ "$a" = ANTES ] && echo $G || echo $F)"
  eq "$a cobertura: vendedor libera para CLIENTE" "$(como $F authenticated "$COB ('$C1','$F','$F'); SELECT 'gravou'")" "$([ "$a" = ANTES ] && echo gravou || echo ERR:42501)"
  eq "$a cobertura: vendedor assina como colega" "$(como $F authenticated "$COB ('$G','$F','$G'); SELECT 'gravou'")" "$([ "$a" = ANTES ] && echo gravou || echo ERR:42501)"
  eq "$a processo: ex-funcionário lê o rascunho" "$(n $D standard_processes "created_by = '$D'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"
  eq "$a agendamento: cliente usa endereço alheio" "$(como $C1 authenticated "$(AGE $C1 $A2); SELECT 'gravou'")" "$([ "$a" = ANTES ] && echo gravou || echo ERR:42501)"
  eq "$a agendamento: cliente troca para endereço alheio" "$(como $C1 authenticated "UPDATE public.recurring_schedules SET address_id = '$A2' WHERE user_id = '$C1'; SELECT 'gravou'")" "$([ "$a" = ANTES ] && echo gravou || echo ERR:42501)"
  eq "$a pedido programado: assina como colega" "$(como $F authenticated "$PP RETURNING created_by")" "$([ "$a" = ANTES ] && echo $G || echo $F)"
  eq "$a pedido programado: troca o autor" "$(como $F authenticated "UPDATE public.pedidos_programados SET created_by = '$F' RETURNING created_by")" "$([ "$a" = ANTES ] && echo $F || echo $G)"
  eq "$a grupo: assina como colega" "$(como $F authenticated "$GR")" "$([ "$a" = ANTES ] && echo $G || echo $F)"
  eq "$a grupo: troca quem confirmou" "$(como $F authenticated "UPDATE public.cliente_grupo_membros SET confirmed_by = '$M' RETURNING confirmed_by")" "$([ "$a" = ANTES ] && echo $M || echo $G)"
  eq "$a execução: nome de outra pessoa" "$(como $F authenticated "$AE")" "$([ "$a" = ANTES ] && echo 'Outra Pessoa' || echo Func)"
  eq "$a execução: vira outra ação" "$(como $F authenticated "UPDATE public.acoes_execucoes SET acao = 'x.y', executado_por_nome = 'Z' RETURNING acao || executado_por_nome")" "$([ "$a" = ANTES ] && echo x.yZ || echo acao.certaFunc)"
  R -c "INSERT INTO public.fin_permissoes(user_id, perfil, empresas) VALUES ('$G','x','{}') ON CONFLICT DO NOTHING"
  eq "$a desligar: sobra permissão do financeiro" "$(como $M authenticated "SELECT public.desligar_funcionario('$G','$F','teste') IS NOT NULL \\g /dev/null
RESET ROLE; SELECT count(*) FROM public.fin_permissoes WHERE user_id = '$G'")" "$([ "$a" = ANTES ] && echo 1 || echo 0)"
}
controles() { # tem de valer SEMPRE depois
  local t
  for t in $LIDAS; do
    eq "ctl $t: vendedor lê a própria" "$(n $F "$t" "$(dono "$t") = '$F'")" 1
    eq "ctl $t: master lê as duas" "$(n $M "$t" "$(dono "$t") IN ('$F','$D')")" "$(master_ve "$t")"
  done
  eq "ctl rota: vendedor vê a própria" "$(n $F route_contact_log "farmer_id = '$F'")" 1
  eq "ctl rota: vendedor vê contato de outro com cliente DELE" "$(como $F authenticated "RESET ROLE; UPDATE public.route_contact_log SET farmer_id = '$G' WHERE customer_user_id = '$C1'; SET LOCAL ROLE authenticated; SELECT count(*) FROM public.route_contact_log")" 1
  for t in $SCORES; do eq "ctl $t: vendedor lê a própria" "$(n $F "$t" "customer_user_id = '$C1'")" 1; done
  eq "ctl fila: vendedor vê a própria" "$(n $F route_queue_snapshot "farmer_id = '$F'")" 1
  eq "ctl fila: master vê tudo" "$(n $M route_queue_snapshot true)" 2
  eq "ctl fila: regravar o dia (upsert da tela) não falha" "$(como $F authenticated "$FQ ON CONFLICT (data_rota,farmer_id,customer_user_id) DO NOTHING; $FQ ON CONFLICT (data_rota,farmer_id,customer_user_id) DO NOTHING; SELECT 'gravou'")" gravou
  eq "ctl rota: master vê tudo" "$(n $M route_contact_log true)" 2
  eq "ctl rota: cliente não vê" "$(n $C1 route_contact_log true)" 0
  eq "ctl cobertura: vendedor libera para colega" "$(como $F authenticated "$COB ('$G','$F','$F'); SELECT 'gravou'")" gravou
  eq "ctl cobertura: encerrar a de quem saiu" "$(como $F authenticated "RESET ROLE; UPDATE public.carteira_coverage SET covering_user_id = '$D', active = true WHERE covered_user_id = '$F'; SET LOCAL ROLE authenticated; UPDATE public.carteira_coverage SET active = false WHERE covered_user_id = '$F'; SELECT 'gravou'")" gravou
  eq "ctl processo: autor da equipe lê e edita o rascunho" "$(como $F authenticated "UPDATE public.standard_processes SET updated_at = now() WHERE created_by = '$F'; SELECT count(*) FROM public.standard_processes WHERE created_by = '$F'")" 1
  eq "ctl processo: publicado segue legível a quem tem login" "$(como $C1 authenticated "RESET ROLE; UPDATE public.standard_processes SET status = 'published' WHERE created_by = '$F'; SET LOCAL ROLE authenticated; SELECT count(*) FROM public.standard_processes")" 1
  eq "ctl agendamento: endereço próprio" "$(como $C1 authenticated "$(AGE $C1 $A1); SELECT 'gravou'")" gravou
  eq "ctl agendamento: sem endereço" "$(como $C1 authenticated "UPDATE public.recurring_schedules SET address_id = NULL WHERE user_id = '$C1'; SELECT 'gravou'")" gravou
  eq "ctl autoria: service_role grava o autor que mandar" "$(como '' service_role "$PP RETURNING created_by")" "$G"
  eq "ctl grupo: mudar o vínculo assina de novo" "$(como $F authenticated "UPDATE public.cliente_grupo_membros SET relation_type = 'outro' RETURNING confirmed_by")" "$F"
  eq "ctl execução: concluir a própria" "$(como $F authenticated "UPDATE public.acoes_execucoes SET status = 'fim' WHERE executado_por = '$F' RETURNING status")" fim
}
# O que o master via ANTES é o que tem de continuar vendo (há tabela em que a policy viva não dá tudo a ele).
master_ve() { local v="V_$1"; printf '%s' "${!v}"; }
for t in $LIDAS; do printf -v "V_$t" '%s' "$(n $M "$t" "$(dono "$t") IN ('$F','$D')")"; done

furos ANTES
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T base virgem
P -q --single-transaction -f "$MIG" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null
echo "OK   migration aplicada 2x"
furos DEPOIS; controles
[ "$FALHAS" = 0 ] || { echo "REPROVADO: $FALHAS falha(s), $OKS ok"; exit 1; }

# Sabotagens: tira UMA camada depois da migration; tem de ficar vermelho. O controle é a rodada verde acima.
SAB=0
sabota() { # nome · sql
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T virgem sab; DB=sab
  P -q --single-transaction -f "$MIG" >/dev/null; P -q -c "$2" >/dev/null
  local o=$OKS f=$FALHAS; MUDO=1; FALHAS=0; furos DEPOIS; controles; local v=$FALHAS
  MUDO=0; OKS=$o; FALHAS=$f; DB=base
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres sab
  if [ "$v" -gt 0 ]; then SAB=$((SAB+1)); echo "OK   sabotagem pega ($v): $1"; else echo "FALHOU sabotagem passou: $1"; FALHAS=$((FALHAS+1)); fi
}
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T virgem nula; DB=nula   # controle: clone sem sabotagem fica verde
P -q --single-transaction -f "$MIG" >/dev/null; ANTES_OK=$OKS; MUDO=1; furos DEPOIS; controles; MUDO=0; DB=base; OKS=$ANTES_OK
[ "$FALHAS" = 0 ] || { echo "REPROVADO: clone sem sabotagem deu $FALHAS falha(s)"; exit 1; }
for t in $LIDAS $SCORES; do sabota "$t sem so_equipe_le" "DROP POLICY so_equipe_le ON public.$t"; done
sabota "rota aberta à equipe" "CREATE POLICY volta ON public.route_contact_log FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'employee'))"
sabota "cobertura sem trava de INSERT" "DROP POLICY cobertura_so_para_equipe_insere ON public.carteira_coverage"
sabota "cobertura sem trava de UPDATE" "DROP POLICY cobertura_so_para_equipe_altera ON public.carteira_coverage"
sabota "cobertura sem carimbo" "DROP TRIGGER carimba_autoria ON public.carteira_coverage"
sabota "fila aberta à equipe" "CREATE POLICY volta ON public.route_queue_snapshot FOR SELECT TO authenticated USING (public.has_role(auth.uid(),'employee'))"
sabota "processo sem trava de edição" "DROP POLICY so_equipe_altera ON public.standard_processes; DROP POLICY so_equipe_le_rascunho ON public.standard_processes"
sabota "processo sem trava de leitura" "DROP POLICY so_equipe_le_rascunho ON public.standard_processes"
sabota "agendamento sem trava de INSERT" "DROP POLICY endereco_do_dono_insere ON public.recurring_schedules"
sabota "agendamento sem trava de UPDATE" "DROP POLICY endereco_do_dono_altera ON public.recurring_schedules"
for t in cliente_grupos cliente_grupo_membros pedidos_programados acoes_execucoes; do sabota "$t sem carimbo" "DROP TRIGGER carimba_autoria ON public.$t"; done
sabota "desligamento sem o DELETE" "CREATE TRIGGER nao BEFORE DELETE ON public.fin_permissoes FOR EACH ROW EXECUTE FUNCTION public.t_nada()"
[ "$FALHAS" = 0 ] || { echo "REPROVADO: $FALHAS falha(s)"; exit 1; }
echo "APROVADO: $OKS asserts, $SAB sabotagens pegas (LC=$LOCALE_TESTE)"
