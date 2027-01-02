#!/usr/bin/env bash
# Prova PG17 da migration 20270101200200_seg_lote12_auditoria_tarefa_e_execucoes.sql (scanner Lovable, lote 12, F3 + F4).
# F3: auditar_tarefa para com P0002 quando o UPDATE não pega linha — sem evento fantasma em tarefa_eventos.
# F4: acoes_execucoes, no gatilho private.carimba_autoria, para quem escreve logado: datas do servidor, fechamento único
#     e linha terminal imutável; escrita sem usuário (cron, service_role) intacta.
# Ponto de partida = os corpos VIVOS em produção, extraídos das migrations que os criaram (20261226030200 e
# 20260601103000) — a PRE da migration confere o md5 de cada um.
#
#   bash db/test-seg-lote12-execucoes-tarefas.sh > log 2>&1; rc=$?       (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-seg-lote12-execucoes-tarefas.sh (o 2º idioma)
#   bash db/test-seg-lote12-execucoes-tarefas.sh --falsificar             (controle verde + 1 camada por vez)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_CARIMBA="$REPO_ROOT/supabase/migrations/20261226030200_seg_historico_so_insercao_e_datas_do_servidor.sql"
MIG_TAREFAS="$REPO_ROOT/supabase/migrations/20260601103000_tarefas_fase2_bloco_d.sql"
MIG="$REPO_ROOT/supabase/migrations/20270101200200_seg_lote12_auditoria_tarefa_e_execucoes.sql"
NOME=seg-lote12-execucoes-tarefas

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<VERMELHOS> — todos os IDs (unidos por ",") têm de aparecer como "FAIL <id> " no log sabotado.
  SABOTAGENS="aprovar_sem_parada:x_migration_aplica
    aprovar_sem_parada_sem_pos:x3_aprovar_repetida,x3_aprovar_inexistente
    reprovar_sem_parada_sem_pos:x3_reprovar_repetida,x3_segunda_auditoria
    insert_inicio_informado_sem_pos:x4_insert_datas_do_servidor
    insert_fim_informado_sem_pos:x4_insert_terminal_direto,x4_rpc_terminal
    update_sem_imutavel:x_migration_aplica
    update_sem_imutavel_sem_pos:x4_fechamento_unico,x4_reabrir
    update_fim_informado_sem_pos:x4_fecha
    update_acao_livre_sem_pos:x4_fecha_congela_acao_e_autor
    update_fim_em_executando_sem_pos:x4_executando_sem_fim"
  LOGDIR="$(mktemp -d "${TMPDIR:-/tmp}/falsifica-$NOME.XXXXXX")"
  echo "== CONTROLE (locale=${LOCALE_TESTE:-C}) =="
  if ! SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    echo "controle VERMELHO — falsificacao abortada (log: $LOGDIR/controle.log)"; tail -15 "$LOGDIR/controle.log"; exit 1
  fi
  grep -q "^FIM-OK $NOME" "$LOGDIR/controle.log" || { echo "controle sem marcador de fim"; exit 1; }
  echo "OK controle verde ($(grep -c '^PASS ' "$LOGDIR/controle.log") asserts)"
  falhas=0; n_sab=0
  for par in $SABOTAGENS; do
    s="${par%%:*}"; verm="${par#*:}"; n_sab=$((n_sab+1))
    if SABOTAGEM="$s" bash "$0" > "$LOGDIR/$s.log" 2>&1; then
      echo "FALHA $s: suite ficou VERDE"; falhas=$((falhas+1)); continue
    fi
    if ! grep -q "SABOTAGEM ATIVA: $s" "$LOGDIR/$s.log"; then
      echo "FALHA $s: sabotagem NAO aplicou"; falhas=$((falhas+1)); continue
    fi
    faltou=""
    for a in ${verm//,/ }; do
      grep -qF -- "FAIL $a " "$LOGDIR/$s.log" || faltou="$faltou $a"
    done
    if [ -z "$faltou" ]; then
      echo "OK $s: vermelha em [${verm//,/, }]"
    else
      echo "FALHA $s: vermelha, mas NAO em [$faltou ] (log: $LOGDIR/$s.log)"; falhas=$((falhas+1))
    fi
  done
  echo "SABOTAGENS: $((n_sab - falhas)) vermelhas / $falhas falhas"
  [ "$falhas" -eq 0 ] && exit 0 || exit 1
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5833}"
LOC="${LOCALE_TESTE:-C}"
export LC_ALL="$LOC" LANG="$LOC"
RODADA="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-$NOME.XXXXXX")"; DATA="$RODADA/data"
MIG_USADA="$RODADA/mig.sql"
# shellcheck disable=SC2329  # invocada via trap
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT

for f in "$MIG" "$MIG_CARIMBA" "$MIG_TAREFAS"; do
  [ -f "$f" ] || { echo "FAIL x_migration_aplica — arquivo ausente: $f"; echo "PASS=0 FAIL=1"; exit 1; }
done
cp "$MIG" "$MIG_USADA"
sabotar() { # $1 = de, $2 = para (literal; padrao ausente = erro)
  python3 -I - "$MIG_USADA" "$1" "$2" <<'PY' || exit 2
import sys
p, de, para = sys.argv[1:]
s = open(p, encoding="utf-8").read()
if de not in s:
    sys.exit("padrao ausente: " + de)
open(p, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
# desarma a PÓS (RAISE vira NOTICE): prova a camada do TESTE sozinha
sem_pos() { sabotar "RAISE EXCEPTION 'POS FALHOU" "RAISE NOTICE 'POS FALHOU"; }
tira_parada_aprovar() { sabotar "    if not found then
      raise exception 'auditar_tarefa: tarefa inexistente ou sem auditoria pendente' using errcode = 'P0002';
    end if;
    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_aprovada'" "    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_aprovada'"; }
tira_imutavel() { sabotar "IF OLD.status IS DISTINCT FROM 'executando' THEN" "IF false THEN"; }
case "${SABOTAGEM:-}" in
  "") ;;
  aprovar_sem_parada)         tira_parada_aprovar ;;
  aprovar_sem_parada_sem_pos) tira_parada_aprovar; sem_pos ;;
  reprovar_sem_parada_sem_pos) sabotar "    if not found then
      raise exception 'auditar_tarefa: tarefa inexistente ou sem auditoria pendente' using errcode = 'P0002';
    end if;
    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_reprovada'" "    insert into public.tarefa_eventos (tarefa_id,tipo_evento,ator,payload)
    values (p_tarefa_id,'auditoria_reprovada'"; sem_pos ;;
  insert_inicio_informado_sem_pos) sabotar "      NEW.iniciado_em := now();" ""; sem_pos ;;
  insert_fim_informado_sem_pos)    sabotar "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE clock_timestamp() END;" \
                                           "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE NEW.finalizado_em END;"; sem_pos ;;
  update_sem_imutavel)         tira_imutavel ;;
  update_sem_imutavel_sem_pos) tira_imutavel; sem_pos ;;
  update_fim_informado_sem_pos) sabotar "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE now() END;" \
                                        "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE NEW.finalizado_em END;"; sem_pos ;;
  update_acao_livre_sem_pos)   sabotar "      NEW.acao := OLD.acao;
" ""; sem_pos ;;
  update_fim_em_executando_sem_pos) sabotar "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NULL ELSE now() END;" \
                                            "      NEW.finalizado_em := CASE WHEN NEW.status = 'executando' THEN NEW.finalizado_em ELSE now() END;"; sem_pos ;;
  *) echo "sabotagem desconhecida: $SABOTAGEM"; exit 2 ;;
esac
[ -n "${SABOTAGEM:-}" ] && echo "SABOTAGEM ATIVA: $SABOTAGEM"

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null || { echo "initdb falhou"; exit 1; }
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null || { echo "pg_ctl falhou"; exit 1; }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove || { echo "createdb falhou"; exit 1; }
P()  { "$PGBIN/psql" -X -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U postgres -d prove "$@"; }
Pq() { P -qAt "$@"; }

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS $1"; PASS=$((PASS+1)); else echo "FAIL $1 — obtido [$2] esperado [$3]"; FAIL=$((FAIL+1)); fi; }

# estado <uid|''> <role> <sql> -> SQLSTATE do comando (00000 = executou). O sub-bloco desfaz a escrita que falhou.
estado() {
  local out
  out=$(Pq 2>&1 <<SQL
SET test.uid = '$1';
SET ROLE $2;
DO \$t\$ BEGIN
  EXECUTE \$q\$$3\$q\$;
  RAISE NOTICE 'ESTADO=00000';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'ESTADO=%', SQLSTATE;
END \$t\$;
SQL
)
  printf '%s\n' "$out" | grep -oE 'ESTADO=[0-9A-Z]{5}' | tail -1 | cut -d= -f2
}

U=00000000-0000-0000-0000-0000000000a1   # funcionária logada (employee)
G=00000000-0000-0000-0000-0000000000a2   # gestora (audita tarefas)
C=00000000-0000-0000-0000-0000000000a4   # cliente (customer)

echo "=== setup PG17 :$PORT locale=$LOC ==="
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null || { echo "stubs falharam"; exit 1; }
P -q <<SQL || { echo "fixture de esquema falhou"; exit 1; }
ALTER DATABASE prove SET timezone = 'UTC';
SET timezone = 'UTC';
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.uid',  true), '')::uuid \$f\$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.role', true), '') \$f\$;
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
  AS \$f\$ SELECT (_user_id IN ('$U', '$G') AND _role = 'employee') OR (_user_id = '$C' AND _role = 'customer') \$f\$;
CREATE FUNCTION public.pode_ver_carteira_completa(_uid uuid) RETURNS boolean LANGUAGE sql STABLE AS \$f\$ SELECT _uid = '$G' \$f\$;
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text);
INSERT INTO public.profiles VALUES ('$U', 'Bia'), ('$G', 'Gil');

-- acoes_execucoes como em prod (colunas, defaults, CHECKs e policies: pg_attribute/pg_constraint/pg_policy, psql-ro, 2027-01-01)
CREATE TABLE public.acoes_execucoes (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), acao text NOT NULL, origem text NOT NULL DEFAULT 'manual'
    CHECK (origem = ANY (ARRAY['manual', 'automatica'])), executado_por uuid, executado_por_nome text,
  iniciado_em timestamptz NOT NULL DEFAULT now(), finalizado_em timestamptz,
  status text NOT NULL DEFAULT 'executando' CHECK (status = ANY (ARRAY['executando', 'sucesso', 'erro'])), detalhes jsonb);
ALTER TABLE public.acoes_execucoes ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE ON public.acoes_execucoes TO authenticated;
GRANT ALL ON public.acoes_execucoes TO service_role;
CREATE POLICY "Staff le execucoes" ON public.acoes_execucoes FOR SELECT
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Staff registra execucao propria" ON public.acoes_execucoes FOR INSERT
  WITH CHECK (((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) AND executado_por = auth.uid() AND origem = 'manual');
CREATE POLICY "Staff fecha execucao propria" ON public.acoes_execucoes FOR UPDATE
  USING (((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) AND executado_por = auth.uid())
  WITH CHECK (((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) AND executado_por = auth.uid());
-- outra tabela do mesmo gatilho (controle: o ramo dela não muda)
CREATE TABLE public.cockpit_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(), user_id uuid,
  action text NOT NULL, result text NOT NULL);
GRANT ALL ON public.cockpit_audit_log TO authenticated, service_role;

-- tarefas: só as colunas que auditar_tarefa toca
CREATE TABLE public.tarefas (id uuid PRIMARY KEY, status text NOT NULL DEFAULT 'concluida', auditoria_status text, auditada_por uuid,
  auditada_em timestamptz, comprovacao_em timestamptz, escalado_em timestamptz, auditoria_motivo text, updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.tarefa_eventos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tarefa_id uuid, tipo_evento text NOT NULL, ator uuid,
  payload jsonb, created_at timestamptz NOT NULL DEFAULT now());
SQL

# Os dois corpos VIVOS, extraídos das migrations reais (nunca redigitados); o md5 de cada um é o medido em produção.
awk '/^CREATE OR REPLACE FUNCTION private.carimba_autoria\(\)/{f=1} f{print} f&&/^\$function\$;$/{exit}' "$MIG_CARIMBA" > "$RODADA/carimba.sql"
awk '/^create or replace function public.auditar_tarefa\(/{f=1} f{print} f&&/^end \$\$;$/{exit}' "$MIG_TAREFAS" > "$RODADA/auditar.sql"
P -q -f "$RODADA/carimba.sql" -f "$RODADA/auditar.sql" > "$RODADA/partida.log" 2>&1 || { echo "FAIL x_partida — corpos vivos nao aplicaram: $(head -c 400 "$RODADA/partida.log")"; echo "PASS=0 FAIL=1"; exit 1; }
eq x_partida_e_producao "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.carimba_autoria()'::regprocedure")/$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.auditar_tarefa(uuid,boolean,text)'::regprocedure")" \
   "23525d41c3d994197bf032bde1d1db9e/0fe0cd296cb399c9781ddfc0932a3480"
P -q <<SQL || { echo "fixture de gatilho falhou"; exit 1; }
REVOKE ALL ON FUNCTION private.carimba_autoria() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.auditar_tarefa(uuid,boolean,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.auditar_tarefa(uuid,boolean,text) TO authenticated, service_role;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.acoes_execucoes FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cockpit_audit_log FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
-- como as 4 RPCs de produção que registram o desfecho numa escrita só, com usuário logado (molde: sayerlack_aceitar_portal)
CREATE FUNCTION public.t_rpc_terminal() RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
DECLARE v uuid; BEGIN
  INSERT INTO public.acoes_execucoes (acao, origem, executado_por, iniciado_em, finalizado_em, status, detalhes)
  VALUES ('rpc.terminal', 'manual', auth.uid(), '2020-01-01 00:00+00', '2020-01-02 00:00+00', 'sucesso', '{}') RETURNING id INTO v;
  RETURN v;
END \$f\$;
GRANT EXECUTE ON FUNCTION public.t_rpc_terminal() TO authenticated;
-- a data é do servidor (desta rodada), nula, ou a que quem escreveu mandou?
CREATE FUNCTION public.t_data(d timestamptz) RETURNS text LANGUAGE sql AS \$f\$
  SELECT CASE WHEN d IS NULL THEN 'nula' WHEN d IN ('2020-01-01 00:00+00', '2020-01-02 00:00+00', '2099-01-01 00:00+00') THEN 'FORJADA'
              WHEN d BETWEEN clock_timestamp() - interval '10 minutes' AND clock_timestamp() THEN 'servidor' ELSE d::text END \$f\$;
INSERT INTO public.tarefas (id, auditoria_status) VALUES
  ('00000000-0000-0000-0000-0000000000b1', 'pendente'), ('00000000-0000-0000-0000-0000000000b2', 'pendente'),
  ('00000000-0000-0000-0000-0000000000b3', 'pendente'), ('00000000-0000-0000-0000-0000000000b9', 'pendente');
SQL
tar() { echo "00000000-0000-0000-0000-0000000000$1"; }
ev()  { Pq -c "SELECT count(*) FROM public.tarefa_eventos WHERE tarefa_id = '$(tar "$1")'"; }
ts()  { Pq -c "SELECT concat_ws('|', status, auditoria_status, coalesce(auditoria_motivo, '-')) FROM public.tarefas WHERE id = '$(tar "$1")'"; }
# retrato da execução pela acao (por cima da RLS)
ex()  { Pq -c "SELECT concat_ws('|', status, t_data(iniciado_em), t_data(finalizado_em), coalesce(executado_por_nome, '-'), origem, coalesce(detalhes->>'n', '-')) FROM public.acoes_execucoes WHERE acao = '$1'"; }

echo "=== controle ANTES da migration: os dois furos existem ==="
estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b9)', true, NULL)" >/dev/null
eq x3_antes_evento_fantasma "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b9)', true, NULL)")/$(ev b9)" "00000/2"
eq x4_antes_datas_forjaveis "$(estado "$U" authenticated "INSERT INTO public.acoes_execucoes (acao, executado_por, iniciado_em, finalizado_em, status) VALUES ('antes.forjada', '$U', '2020-01-01 00:00+00', '2020-01-02 00:00+00', 'sucesso')")/$(ex antes.forjada)" \
   "00000/sucesso|FORJADA|FORJADA|Bia|manual|-"

echo "=== aplica a migration (2x) ==="
if P -q -1 -f "$MIG_USADA" > "$RODADA/mig1.log" 2>&1; then
  echo "PASS x_migration_aplica"; PASS=$((PASS+1))
else
  echo "FAIL x_migration_aplica — $(head -c 600 "$RODADA/mig1.log")"; FAIL=$((FAIL+1))
fi
if P -q -1 -f "$MIG_USADA" > "$RODADA/mig2.log" 2>&1; then
  echo "PASS x_idempotente"; PASS=$((PASS+1))
else
  echo "FAIL x_idempotente — $(head -c 400 "$RODADA/mig2.log")"; FAIL=$((FAIL+1))
fi

echo "=== F3: auditoria sem evento fantasma ==="
eq x3_aprovar            "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b1)', true, NULL)")/$(ts b1)/$(ev b1)" "00000/concluida|aprovada|-/1"
eq x3_aprovar_repetida   "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b1)', true, NULL)")/$(ev b1)" "P0002/1"
eq x3_segunda_auditoria  "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b1)', false, 'mudei de ideia')")/$(ts b1)/$(ev b1)" "P0002/concluida|aprovada|-/1"
eq x3_aprovar_inexistente "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar ff)', true, NULL)")/$(ev ff)" "P0002/0"
eq x3_reprovar           "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b2)', false, 'foto errada')")/$(ts b2)/$(Pq -c "SELECT tipo_evento || '|' || (payload->>'motivo') FROM public.tarefa_eventos WHERE tarefa_id = '$(tar b2)'")" \
   "00000/aberta|reprovada|foto errada/auditoria_reprovada|foto errada"
eq x3_reprovar_repetida  "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar b2)', false, 'de novo')")/$(ts b2)/$(ev b2)" "P0002/aberta|reprovada|foto errada/1"
eq x3_reprovar_inexistente "$(estado "$G" authenticated "SELECT public.auditar_tarefa('$(tar ff)', false, 'x')")/$(ev ff)" "P0002/0"
# quem não audita continua barrado antes de tudo (a recusa original, sem SQLSTATE própria = P0001), e nada muda
eq x3_sem_permissao      "$(estado "$U" authenticated "SELECT public.auditar_tarefa('$(tar b3)', true, NULL)")/$(ts b3)/$(ev b3)" "P0001/concluida|pendente|-/0"

echo "=== F4: execucao de quem esta logado ==="
INS="INSERT INTO public.acoes_execucoes (acao, executado_por, executado_por_nome, iniciado_em, finalizado_em"
eq x4_insert_datas_do_servidor "$(estado "$U" authenticated "$INS) VALUES ('a.abre', '$U', 'Nome Falso', '2020-01-01 00:00+00', '2020-01-02 00:00+00')")/$(ex a.abre)" \
   "00000/executando|servidor|nula|Bia|manual|-"
eq x4_insert_inicio_futuro   "$(estado "$U" authenticated "$INS) VALUES ('a.futuro', '$U', NULL, '2099-01-01 00:00+00', NULL)")/$(ex a.futuro)" \
   "00000/executando|servidor|nula|Bia|manual|-"
eq x4_insert_terminal_direto "$(estado "$U" authenticated "$INS, status) VALUES ('a.terminal', '$U', NULL, '2020-01-01 00:00+00', '2020-01-02 00:00+00', 'erro')")/$(ex a.terminal)" \
   "00000/erro|servidor|servidor|Bia|manual|-"
eq x4_insert_terminal_sem_fim "$(estado "$U" authenticated "$INS, status) VALUES ('a.terminal2', '$U', NULL, NULL, NULL, 'sucesso')")/$(ex a.terminal2)" \
   "00000/sucesso|servidor|servidor|Bia|manual|-"
eq x4_rpc_terminal           "$(estado "$U" authenticated "SELECT public.t_rpc_terminal()")/$(ex rpc.terminal)" "00000/sucesso|servidor|servidor|Bia|manual|-"
eq x4_executando_sem_fim     "$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET finalizado_em = '2020-01-02 00:00+00', detalhes = '{\"n\":1}' WHERE acao = 'a.abre'")/$(ex a.abre)" \
   "00000/executando|servidor|nula|Bia|manual|1"
eq x4_fecha                  "$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET status = 'sucesso', finalizado_em = '2020-01-02 00:00+00', iniciado_em = '2020-01-01 00:00+00', acao = 'a.abre', origem = 'automatica', executado_por_nome = 'Outro', detalhes = '{\"n\":2}' WHERE acao = 'a.abre'")/$(ex a.abre)" \
   "00000/sucesso|servidor|servidor|Bia|manual|2"
# fechar trocando a acao e o autor: os dois ficam como nasceram (a linha segue achavel por 'a.troca', de Bia)
eq x4_fecha_congela_acao_e_autor "$(estado "$U" authenticated "$INS) VALUES ('a.troca', '$U', NULL, NULL, NULL)")$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET status = 'sucesso', acao = 'a.outra', executado_por = '$G' WHERE acao = 'a.troca'")/$(Pq -c "SELECT concat_ws('|', count(*) FILTER (WHERE acao = 'a.troca' AND executado_por = '$U' AND status = 'sucesso'), count(*) FILTER (WHERE acao = 'a.outra')) FROM public.acoes_execucoes WHERE acao IN ('a.troca', 'a.outra')")" "0000000000/1|0"
eq x4_fechamento_unico       "$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET status = 'erro', detalhes = '{\"n\":3}' WHERE acao = 'a.abre'")/$(ex a.abre)" \
   "42501/sucesso|servidor|servidor|Bia|manual|2"
eq x4_terminal_nao_muda_detalhe "$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET detalhes = '{\"n\":4}' WHERE acao = 'a.abre'")/$(ex a.abre)" \
   "42501/sucesso|servidor|servidor|Bia|manual|2"
eq x4_reabrir                "$(estado "$U" authenticated "UPDATE public.acoes_execucoes SET status = 'executando' WHERE acao = 'a.terminal'")/$(ex a.terminal)" \
   "42501/erro|servidor|servidor|Bia|manual|-"
# a RLS de antes continua: execução alheia não fecha (0 linha), cliente não registra
eq x4_alheia_nao_fecha       "$(Pq -c "SET test.uid = '$G'; SET ROLE authenticated; WITH u AS (UPDATE public.acoes_execucoes SET status = 'erro' WHERE acao = 'a.futuro' RETURNING 1) SELECT count(*) FROM u")/$(ex a.futuro)" \
   "0/executando|servidor|nula|Bia|manual|-"
eq x4_cliente_nao_registra   "$(estado "$C" authenticated "INSERT INTO public.acoes_execucoes (acao, executado_por) VALUES ('a.cliente', '$C')")" "42501"

echo "=== F4: escrita do servidor (sem usuario) intacta ==="
eq x4_servidor_insert_como_mandou "$(estado '' service_role "INSERT INTO public.acoes_execucoes (acao, origem, iniciado_em, finalizado_em, status) VALUES ('s.cron', 'automatica', '2020-01-01 00:00+00', '2020-01-02 00:00+00', 'sucesso')")/$(ex s.cron)" \
   "00000/sucesso|FORJADA|FORJADA|-|automatica|-"
eq x4_servidor_altera_terminal "$(estado '' service_role "UPDATE public.acoes_execucoes SET detalhes = '{\"n\":9}', status = 'erro' WHERE acao = 's.cron'")/$(ex s.cron)" \
   "00000/erro|FORJADA|FORJADA|-|automatica|9"
eq x4_outra_tabela_do_gatilho "$(estado "$U" authenticated "INSERT INTO public.cockpit_audit_log (user_id, action, result, created_at) VALUES ('$C', 'sync', 'ok', '2020-01-01 00:00+00')")/$(Pq -c "SELECT concat_ws('|', user_id = '$U', t_data(created_at)) FROM public.cockpit_audit_log")" \
   "00000/t|servidor"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "FIM-OK $NOME"
