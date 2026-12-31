#!/usr/bin/env bash
# Prova PG17 das migrations 20261225140000_seg_p2_revisao_lotes_8_a_11.sql e
# 20261225140100_seg_storage_promocoes_aumentos_so_master_grava.sql (P2 da revisão dos lotes 8 a 11).
#   bash db/test-seg-p2-revisao-lotes-8-a-11.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5495 bash db/test-seg-p2-revisao-lotes-8-a-11.sh
#
# Roteiro: estado de PRODUÇÃO (snapshot + fixture das policies vivas) → a bateria mostra os furos →
# migrations 2x → bateria toda no esperado → sabotagens, uma camada por vez, cada uma num clone.
# Cada rodada compara o CONJUNTO de casos que divergem do esperado com o conjunto que DEVIA divergir:
# o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/seg-p2-lotes.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5494}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres base
PD() { local d="$1"; shift; "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$d" -v ON_ERROR_STOP=1 "$@"; }
P() { PD base "$@"; }
MIG1="$REPO_ROOT/supabase/migrations/20261225140000_seg_p2_revisao_lotes_8_a_11.sql"
MIG2="$REPO_ROOT/supabase/migrations/20261225140100_seg_storage_promocoes_aumentos_so_master_grava.sql"
FIX="$REPO_ROOT/db/fixtures/seg-p2-revisao-lotes-prod-antes.sql"

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null

M=00000000-0000-0000-0000-0000000000a1   # master
F=00000000-0000-0000-0000-0000000000f1   # funcionário comum
D=00000000-0000-0000-0000-0000000000d1   # ex-funcionário: sem papel, dono de linhas antigas
E=00000000-0000-0000-0000-0000000000e1   # sem papel de equipe, mas com papel comercial gerencial que sobrou
C=00000000-0000-0000-0000-0000000000c1   # cliente

P -q <<SQL
-- O que o snapshot não traz: telefonia_prospects (colunas lidas em prod por psql-ro, 2026-12-25) e o schema storage.
CREATE TABLE public.telefonia_prospects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), criado_por uuid NOT NULL, nome text,
  empresa text, telefone_normalizado text, created_at timestamptz NOT NULL DEFAULT now(), anonimizado_em timestamptz);
ALTER TABLE public.telefonia_prospects ENABLE ROW LEVEL SECURITY;
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE storage.objects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
SET search_path = public;
\i $FIX
RESET search_path;
CREATE POLICY outro_bucket_staff ON storage.objects FOR ALL TO authenticated USING (bucket_id = 'outro') WITH CHECK (bucket_id = 'outro');

-- Grants como em produção (lidos por psql-ro): as 4 de tarefa e fin_alertas com tudo para anon e authenticated;
-- telefonia_prospects e farmer_geracao_* só SELECT para authenticated.
GRANT USAGE ON SCHEMA public, private, auth, storage TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON storage.objects TO authenticated, service_role;
GRANT ALL ON public.tarefas, public.tarefa_eventos, public.tarefa_satisfacao_candidatos, public.tarefa_templates, public.fin_alertas TO anon, authenticated;
GRANT SELECT ON public.telefonia_prospects, public.farmer_geracao_execucoes, public.farmer_geracao_vigente TO authenticated;
GRANT SELECT ON public.user_roles, public.commercial_roles, public.carteira_coverage TO anon, authenticated;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA private TO authenticated;
ALTER ROLE service_role BYPASSRLS;

-- Semeadura sem FK, trigger nem vocabulário: o objeto da prova é a permissão, não o conteúdo.
SET session_replication_role = replica;
DO \$\$ DECLARE c record; BEGIN
  FOR c IN SELECT conrelid::regclass t, conname FROM pg_constraint WHERE contype = 'c' AND conrelid::regclass::text = ANY (ARRAY[
    'tarefas','tarefa_eventos','tarefa_satisfacao_candidatos','tarefa_templates','farmer_geracao_execucoes','farmer_geracao_vigente','fin_alertas','commercial_roles']) LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', c.t, c.conname);
  END LOOP;
  FOR c IN SELECT a.attrelid::regclass t, a.attname FROM pg_attribute a
            WHERE a.attrelid::regclass::text = ANY (ARRAY['tarefas','tarefa_eventos','tarefa_satisfacao_candidatos','tarefa_templates',
                    'farmer_geracao_execucoes','farmer_geracao_vigente','fin_alertas'])
              AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull AND NOT a.atthasdef AND a.attgenerated = ''
              AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY (i.indkey)) LOOP
    EXECUTE format('ALTER TABLE %s ALTER COLUMN %I DROP NOT NULL', c.t, c.attname);
  END LOOP; END \$\$;
INSERT INTO auth.users(id) VALUES ('$M'),('$F'),('$D'),('$E'),('$C');
INSERT INTO public.user_roles(user_id, role) VALUES ('$M','master'),('$F','employee'),('$C','customer');
INSERT INTO public.commercial_roles(user_id, commercial_role) VALUES ('$E','gerencial');
INSERT INTO public.tarefas(id, assigned_to) VALUES ('00000000-0000-0000-0000-00000000aa01','$D'),('00000000-0000-0000-0000-00000000aa02','$F');
INSERT INTO public.tarefa_eventos(tarefa_id) VALUES ('00000000-0000-0000-0000-00000000aa01'),('00000000-0000-0000-0000-00000000aa02');
INSERT INTO public.tarefa_satisfacao_candidatos(tarefa_id) VALUES ('00000000-0000-0000-0000-00000000aa01'),('00000000-0000-0000-0000-00000000aa02');
INSERT INTO public.tarefa_templates(assigned_to) VALUES ('$D'),('$F');
INSERT INTO public.telefonia_prospects(criado_por) VALUES ('$D'),('$F');
INSERT INTO public.farmer_geracao_execucoes(farmer_id) VALUES ('$D'),('$F');
INSERT INTO public.farmer_geracao_vigente(farmer_id) VALUES ('$D'),('$F');
INSERT INTO public.fin_alertas(company, tipo, severidade, mensagem, valor) VALUES ('oben','caixa_baixo','aviso','original',10);
INSERT INTO storage.objects(bucket_id, name) VALUES ('promocoes','p.pdf'),('aumentos','a.pdf'),('outro','o.pdf');
SQL

# como <db> <uid|''> <role> <sql> → última linha da saída, ou ERR:<sqlstate>. Sempre desfaz.
como() {
  local saida
  if saida="$(PD "$1" -qAt -v VERBOSITY=sqlstate 2>&1 <<SQL
BEGIN;
SELECT pg_catalog.set_config('request.jwt.claims', CASE WHEN '$2' = '' THEN '' ELSE '{"sub":"$2"}' END, true) \g /dev/null
SET LOCAL ROLE $3;
$4;
ROLLBACK;
SQL
)"; then printf '%s\n' "$saida" | tail -1
  else printf '%s\n' "$saida" | grep -oE '(ERROR|ERRO):  [0-9A-Z]{5}' | head -1 | sed -E 's/^[A-Z]+:  /ERR:/'; fi
}
le()     { como "$1" "$2" authenticated "SELECT count(*) FROM $3"; }
altera() { como "$1" "$2" "$3" "WITH x AS (UPDATE $4 RETURNING 1) SELECT count(*) FROM x"; }
grava()  { como "$1" "$2" "$3" "WITH x AS ($4 RETURNING 1) SELECT count(*) FROM x"; }

LIDAS="tarefas tarefa_eventos tarefa_satisfacao_candidatos tarefa_templates telefonia_prospects farmer_geracao_execucoes farmer_geracao_vigente"
CONTEUDO="mensagem:'x' severidade:'critico' valor:1 company:'colacor' tipo:'outro' resolvido_em:now() email_enfileirado_em:now() threshold:1 contexto:'{}'::jsonb criado_em:now()"
BOTOES="dismissed_at:now() dismissed_by:auth.uid() dismissed_until:now() acknowledged_at:now() acknowledged_by:auth.uid()"

# bateria <db> → uma linha "caso=resultado" por caso
bateria() {
  local d="$1" t par col val b
  for t in $LIDAS; do
    echo "le.$t.ex_funcionario=$(le "$d" $D "public.$t")"
    echo "le.$t.funcionario=$(le "$d" $F "public.$t")"
    echo "le.$t.master=$(le "$d" $M "public.$t")"
    echo "le.$t.cliente=$(le "$d" $C "public.$t")"
  done
  echo "le.telefonia_prospects.comercial_sem_papel=$(le "$d" $E public.telefonia_prospects)"
  echo "altera.tarefas.ex_funcionario=$(altera "$d" $D authenticated "public.tarefas SET assigned_to = assigned_to")"
  echo "altera.tarefas.funcionario=$(altera "$d" $F authenticated "public.tarefas SET assigned_to = assigned_to")"
  for par in $CONTEUDO; do col="${par%%:*}"; val="${par#*:}"
    echo "alerta.$col.funcionario=$(altera "$d" $F authenticated "public.fin_alertas SET $col = $val")"
  done
  echo "alerta.mensagem.master=$(altera "$d" $M authenticated "public.fin_alertas SET mensagem = 'x'")"
  echo "alerta.mensagem.service_role=$(altera "$d" '' service_role "public.fin_alertas SET mensagem = 'x'")"
  echo "alerta.dismissed_at.anon=$(altera "$d" '' anon "public.fin_alertas SET dismissed_at = now()")"
  echo "alerta.dismissed_at.cliente=$(altera "$d" $C authenticated "public.fin_alertas SET dismissed_at = now()")"
  echo "alerta.dismissed_at.ex_funcionario=$(altera "$d" $D authenticated "public.fin_alertas SET dismissed_at = now()")"
  for par in $BOTOES; do col="${par%%:*}"; val="${par#*:}"
    echo "alerta.$col.funcionario=$(altera "$d" $F authenticated "public.fin_alertas SET $col = $val")"
  done
  echo "alerta.botao_encerrar.funcionario=$(altera "$d" $F authenticated "public.fin_alertas SET dismissed_at = now(), dismissed_by = auth.uid() WHERE id IS NOT NULL")"
  echo "alerta.le.funcionario=$(le "$d" $F public.fin_alertas)"
  for b in promocoes aumentos; do
    echo "bucket.$b.insere.funcionario=$(grava "$d" $F authenticated "INSERT INTO storage.objects(bucket_id, name) VALUES ('$b','n.pdf')")"
    echo "bucket.$b.troca.funcionario=$(altera "$d" $F authenticated "storage.objects SET name = 'z.pdf' WHERE bucket_id = '$b'")"
    echo "bucket.$b.apaga.funcionario=$(grava "$d" $F authenticated "DELETE FROM storage.objects WHERE bucket_id = '$b'")"
    echo "bucket.$b.insere.master=$(grava "$d" $M authenticated "INSERT INTO storage.objects(bucket_id, name) VALUES ('$b','n.pdf')")"
    echo "bucket.$b.troca.master=$(altera "$d" $M authenticated "storage.objects SET name = 'z.pdf' WHERE bucket_id = '$b'")"
    echo "bucket.$b.apaga.master=$(grava "$d" $M authenticated "DELETE FROM storage.objects WHERE bucket_id = '$b'")"
    echo "bucket.$b.le.funcionario=$(le "$d" $F "storage.objects WHERE bucket_id = '$b'")"
    echo "bucket.$b.le.ex_funcionario=$(le "$d" $D "storage.objects WHERE bucket_id = '$b'")"
    echo "bucket.$b.insere.service_role=$(grava "$d" '' service_role "INSERT INTO storage.objects(bucket_id, name) VALUES ('$b','n.pdf')")"
  done
  echo "bucket.outro.troca.funcionario=$(altera "$d" $F authenticated "storage.objects SET name = 'z.pdf' WHERE bucket_id = 'outro'")"
}

# Esperado DEPOIS da correção. O ANTES (produção hoje) é o mesmo, trocando só os casos de FUROS.
esperado() {
  local t par col b
  for t in $LIDAS; do echo "le.$t.ex_funcionario=0"; echo "le.$t.funcionario=1"; echo "le.$t.master=2"; echo "le.$t.cliente=0"; done
  echo "le.telefonia_prospects.comercial_sem_papel=0"
  echo "altera.tarefas.ex_funcionario=0"; echo "altera.tarefas.funcionario=1"
  for par in $CONTEUDO; do col="${par%%:*}"; echo "alerta.$col.funcionario=ERR:42501"; done
  echo "alerta.mensagem.master=ERR:42501"; echo "alerta.mensagem.service_role=1"
  echo "alerta.dismissed_at.anon=ERR:42501"; echo "alerta.dismissed_at.cliente=0"; echo "alerta.dismissed_at.ex_funcionario=0"
  for par in $BOTOES; do col="${par%%:*}"; echo "alerta.$col.funcionario=1"; done
  echo "alerta.botao_encerrar.funcionario=1"; echo "alerta.le.funcionario=1"
  for b in promocoes aumentos; do
    echo "bucket.$b.insere.funcionario=ERR:42501"; echo "bucket.$b.troca.funcionario=0"; echo "bucket.$b.apaga.funcionario=0"
    echo "bucket.$b.insere.master=1"; echo "bucket.$b.troca.master=1"; echo "bucket.$b.apaga.master=1"
    echo "bucket.$b.le.funcionario=1"; echo "bucket.$b.le.ex_funcionario=0"; echo "bucket.$b.insere.service_role=1"
  done
  echo "bucket.outro.troca.funcionario=1"
}
esperado > "$RODADA/esperado.txt"
NCASOS="$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')"

F_LE=""; for t in $LIDAS; do F_LE="$F_LE le.$t.ex_funcionario"; done
F_ALERTA=""; for par in $CONTEUDO; do F_ALERTA="$F_ALERTA alerta.${par%%:*}.funcionario"; done
F_BUCKET=""; for b in promocoes aumentos; do for op in insere troca apaga; do F_BUCKET="$F_BUCKET bucket.$b.$op.funcionario"; done; done
FUROS="$F_LE le.telefonia_prospects.comercial_sem_papel altera.tarefas.ex_funcionario $F_ALERTA alerta.mensagem.master alerta.dismissed_at.anon $F_BUCKET"

PASS=0; FAIL=0
# confere <rótulo> <db> <casos que DEVEM divergir do esperado, separados por espaço>
confere() {
  local rotulo="$1" d="$2" devem divergiram
  # shellcheck disable=SC2086  # lista de casos: a divisão por espaço é o que se quer
  devem="$(printf '%s\n' $3 | sort | tr '\n' ' ' | sed 's/ *$//')"
  bateria "$d" > "$RODADA/obtido.txt"
  if [ "$(wc -l < "$RODADA/obtido.txt" | tr -d ' ')" != "$NCASOS" ]; then echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; fi
  divergiram="$({ diff "$RODADA/esperado.txt" "$RODADA/obtido.txt" || true; } | sed -n 's/^> \([^=]*\)=.*/\1/p' | sort | tr '\n' ' ' | sed 's/ *$//')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo"; echo "     deviam divergir: [$devem]"; echo "     divergiram:      [$divergiram]"
    { diff "$RODADA/esperado.txt" "$RODADA/obtido.txt" || true; } | sed 's/^/     /'; FAIL=$((FAIL+1))
  fi
}
clona() { "$PGBIN/dropdb" --if-exists -p "$PORT" -h /tmp -U postgres "$1" >/dev/null; "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T "$2" "$1"; }
aplica() { PD "$1" -q --single-transaction -f "$MIG1" >/dev/null && PD "$1" -q --single-transaction -f "$MIG2" >/dev/null; }

echo "── $NCASOS casos por rodada · locale $LOCALE_TESTE"
echo "── 1. ANTES (estado de produção): os furos existem"
confere "antes da correção" base "$FUROS"

echo "── 2. DEPOIS: migrations aplicadas duas vezes"
clona depois base
aplica depois; aplica depois
confere "depois da correção (2x)" depois ""

echo "── 3. Sabotagens, uma camada por vez (clone do DEPOIS)"
# sabota <rótulo> <sql> <casos que devem divergir>
sabota() { clona sab depois; PD sab -q -c "$2" >/dev/null; confere "sabotagem: $1" sab "$3"; }
clona sab depois; confere "controle: clone sem sabotagem" sab ""
sabota "tarefas sem a trava" "DROP POLICY so_equipe_le ON public.tarefas" "le.tarefas.ex_funcionario altera.tarefas.ex_funcionario"
# As duas filhas leem tarefas por subconsulta (que passa pela RLS de tarefas): a trava própria delas só aparece sem a da mãe.
sabota "tarefas e tarefa_eventos sem a trava" "DROP POLICY so_equipe_le ON public.tarefas; DROP POLICY so_equipe_le ON public.tarefa_eventos" \
  "le.tarefas.ex_funcionario altera.tarefas.ex_funcionario le.tarefa_eventos.ex_funcionario"
sabota "tarefas e tarefa_satisfacao_candidatos sem a trava" "DROP POLICY so_equipe_le ON public.tarefas; DROP POLICY so_equipe_le ON public.tarefa_satisfacao_candidatos" \
  "le.tarefas.ex_funcionario altera.tarefas.ex_funcionario le.tarefa_satisfacao_candidatos.ex_funcionario"
sabota "tarefa_templates sem a trava" "DROP POLICY so_equipe_le ON public.tarefa_templates" "le.tarefa_templates.ex_funcionario"
sabota "telefonia_prospects sem a trava" "DROP POLICY so_equipe_le ON public.telefonia_prospects" "le.telefonia_prospects.ex_funcionario le.telefonia_prospects.comercial_sem_papel"
sabota "farmer_geracao_execucoes sem a trava" "DROP POLICY so_equipe_le ON public.farmer_geracao_execucoes" "le.farmer_geracao_execucoes.ex_funcionario"
sabota "farmer_geracao_vigente sem a trava" "DROP POLICY so_equipe_le ON public.farmer_geracao_vigente" "le.farmer_geracao_vigente.ex_funcionario"
sabota "trava só de master em tarefa_templates" "DROP POLICY so_equipe_le ON public.tarefa_templates; CREATE POLICY so_equipe_le ON public.tarefa_templates AS RESTRICTIVE FOR SELECT TO public USING (public.has_role(auth.uid(), 'master'::public.app_role))" \
  "le.tarefa_templates.funcionario"
sabota "fin_alertas com UPDATE de tabela de volta" "GRANT UPDATE ON public.fin_alertas TO authenticated" "$F_ALERTA alerta.mensagem.master"
sabota "fin_alertas com UPDATE em mensagem" "GRANT UPDATE (mensagem) ON public.fin_alertas TO authenticated" "alerta.mensagem.funcionario alerta.mensagem.master"
sabota "fin_alertas com UPDATE para anon" "GRANT UPDATE ON public.fin_alertas TO anon" "alerta.dismissed_at.anon"
sabota "fin_alertas sem o botão de silenciar" "REVOKE UPDATE (dismissed_until) ON public.fin_alertas FROM authenticated" "alerta.dismissed_until.funcionario"
STAFF="(public.has_role(auth.uid(), 'master'::public.app_role) OR public.has_role(auth.uid(), 'employee'::public.app_role))"
sabota "promocoes: upload de staff" "ALTER POLICY \"Staff can upload promocoes\" ON storage.objects WITH CHECK (bucket_id = 'promocoes' AND $STAFF)" "bucket.promocoes.insere.funcionario"
sabota "promocoes: troca de staff" "ALTER POLICY \"Staff atualiza promocoes\" ON storage.objects USING (bucket_id = 'promocoes' AND $STAFF) WITH CHECK (bucket_id = 'promocoes' AND $STAFF)" "bucket.promocoes.troca.funcionario"
sabota "promocoes: apagar de staff" "ALTER POLICY \"Staff deleta promocoes\" ON storage.objects USING (bucket_id = 'promocoes' AND $STAFF)" "bucket.promocoes.apaga.funcionario"
sabota "aumentos: upload de staff" "ALTER POLICY \"Staff upload aumentos\" ON storage.objects WITH CHECK (bucket_id = 'aumentos' AND $STAFF)" "bucket.aumentos.insere.funcionario"
sabota "aumentos: troca de staff" "ALTER POLICY \"Staff can update aumentos\" ON storage.objects USING (bucket_id = 'aumentos' AND $STAFF) WITH CHECK (bucket_id = 'aumentos' AND $STAFF)" "bucket.aumentos.troca.funcionario"
sabota "aumentos: apagar de staff" "ALTER POLICY \"Staff can delete aumentos\" ON storage.objects USING (bucket_id = 'aumentos' AND $STAFF)" "bucket.aumentos.apaga.funcionario"

echo "── 4. A postcondição morde: migration mutilada não termina (clone do ANTES)"
# mutila <rótulo> <arquivo> <expressão sed> <marca esperada no erro>
mutila() {
  local rotulo="$1" orig="$2" marca="$4" saida
  sed -E "$3" "$orig" > "$RODADA/mutilada.sql"
  if cmp -s "$orig" "$RODADA/mutilada.sql"; then echo "  ❌ $rotulo — o sed não mudou nada"; FAIL=$((FAIL+1)); return; fi
  clona mut base
  if [ "$orig" = "$MIG2" ]; then PD mut -q --single-transaction -f "$MIG1" >/dev/null; fi
  if saida="$(PD mut -q --single-transaction -f "$RODADA/mutilada.sql" 2>&1)"; then
    echo "  ❌ $rotulo — a migration mutilada terminou sem erro"; FAIL=$((FAIL+1))
  elif printf '%s' "$saida" | grep -q "$marca"; then echo "  ✅ $rotulo — abortou com $marca"; PASS=$((PASS+1))
  else echo "  ❌ $rotulo — abortou por outro motivo:"; printf '%s\n' "$saida" | sed 's/^/     /'; FAIL=$((FAIL+1)); fi
}
mutila "sem a policy de tarefa_templates" "$MIG1" '/^CREATE POLICY so_equipe_le ON public\.tarefa_templates /,/USING/d' "P1 FALHOU"
mutila "sem o REVOKE de fin_alertas" "$MIG1" '/^REVOKE UPDATE ON public\.fin_alertas/d' "P2 FALHOU"
mutila "com uma coluna de conteúdo no GRANT" "$MIG1" 's/^GRANT UPDATE \(dismissed_at,/GRANT UPDATE (mensagem, dismissed_at,/' "P3 FALHOU"
mutila "sem um botão no GRANT" "$MIG1" 's/^(GRANT UPDATE \(.*), acknowledged_by\)/\1)/' "P3 FALHOU"
mutila "sem a policy de apagar aumentos" "$MIG2" '/^ALTER POLICY "Staff can delete aumentos"/,/USING/d' "A1 FALHOU"
mutila "sem a policy de upload de promocoes" "$MIG2" '/^ALTER POLICY "Staff can upload promocoes"/,/WITH CHECK/d' "A1 FALHOU"

echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" -eq 0 ]
