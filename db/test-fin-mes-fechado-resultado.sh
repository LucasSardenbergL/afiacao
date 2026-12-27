#!/usr/bin/env bash
# Prova PG17 da migration 20261226200000_fin_mes_fechado_resultado_so_muda_se_reabrir.sql.
#   bash db/test-fin-mes-fechado-resultado.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5487 bash db/test-fin-mes-fechado-resultado.sh
#
# Roteiro: corpos e gatilhos de PRODUÇÃO → a bateria mostra a brecha → migration 2x → bateria verde → corrida aprovar ×
# recalcular em duas conexões → estados que a migration recusa → sabotagens, uma camada por vez. Cada rodada compara o
# CONJUNTO de casos que divergem do esperado com o conjunto que DEVIA divergir. Nenhum caso depende do dia da máquina.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/fin-mes-fechado.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5486}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="${MIG_TESTE:-$REPO_ROOT/supabase/migrations/20261226200000_fin_mes_fechado_resultado_so_muda_se_reabrir.sql}"
ANTES="$REPO_ROOT/db/fixtures/fin-mes-fechado-prod-antes.sql"
MD5_PROD=e456f6e20345b5e7193e69a7b5c5b546   # md5(prosrc) de public.fin_period_lock_trigger em prod (psql-ro, 2026-12-26)
export PGOPTIONS='-c client_min_messages=warning'
U=00000000-0000-0000-0000-0000000000a1   # quem escreve e abre override
V=00000000-0000-0000-0000-0000000000a2   # outro usuário

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;

-- Colunas que as funções leem ou gravam, com o tipo de prod (information_schema por psql-ro, 2026-12-26).
CREATE TABLE public.fin_dre_snapshots (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  regime text NOT NULL DEFAULT 'caixa', resultado_liquido numeric DEFAULT 0, UNIQUE (company, ano, mes, regime));
CREATE TABLE public.fin_fechamentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  status text NOT NULL DEFAULT 'aberto', versao int NOT NULL DEFAULT 1, aprovado_por uuid, aprovado_em timestamptz, reaberto_em timestamptz,
  snapshot_dre_caixa_id uuid REFERENCES public.fin_dre_snapshots(id), snapshot_dre_competencia_id uuid REFERENCES public.fin_dre_snapshots(id),
  UNIQUE (company, ano, mes, versao));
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
GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;
SQL
P -q -f "$ANTES" >/dev/null
cat > "$RODADA/gatilhos-prod.sql" <<'SQL'
-- ACL e gatilhos como em prod (pg_get_triggerdef, 2026-12-26).
REVOKE ALL ON FUNCTION public.fin_period_lock_trigger() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO service_role;
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_contas_receber FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_contas_pagar FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_movimentacoes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_orcamento FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_eventos_eventuais FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_estoque_valor FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_recorrentes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_categoria_dre_mapping FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE OR REPLACE TRIGGER trg_mapping_gate BEFORE UPDATE ON public.fin_fechamentos FOR EACH ROW EXECUTE FUNCTION fin_check_mapping_complete_trigger();
SQL
P -q -f "$RODADA/gatilhos-prod.sql" >/dev/null
P -q <<SQL
-- A: fev e mar/2026 fechados · B: sem fechamento · D: fechado SEM aprovação · F: fechada até 2099 (hoje cai em mês fechado, seja qual for o dia)
-- R: mar/2026 fechado, fev/2026 REABERTO (a aprovação antiga continua na linha, como o app deixa) · N: jan/2026 pronto para aprovar, fev sem DRE
-- M: jan/2026 reaberto, com aprovação antiga e categoria sem mapa.
INSERT INTO public.fin_dre_snapshots (company, ano, mes, regime, resultado_liquido)
  SELECT c, 2026, m, r, 100 FROM (VALUES ('A',2),('A',3),('A',4),('B',2),('D',6),('F',2),('R',2),('R',3),('N',1),('M',1)) v(c,m), (VALUES ('caixa'),('competencia')) w(r);
INSERT INTO public.fin_dre_snapshots (company, ano, mes, regime, resultado_liquido) VALUES ('N', 2026, 2, 'caixa', 100);
INSERT INTO public.fin_fechamentos (company, ano, mes, status, aprovado_por, aprovado_em, reaberto_em) VALUES
  ('A',2026,2,'fechado','$V','2026-04-01',NULL), ('A',2026,3,'fechado','$V','2026-04-01',NULL), ('D',2026,6,'fechado',NULL,NULL,NULL),
  ('F',2099,12,'fechado','$V','2026-04-01',NULL), ('R',2026,3,'fechado','$V','2026-04-01',NULL), ('R',2026,2,'reaberto','$V','2026-04-01','2026-04-02'),
  ('N',2026,1,'fechado',NULL,NULL,NULL), ('N',2026,2,'fechado',NULL,NULL,NULL), ('M',2026,1,'reaberto','$V','2026-04-01','2026-04-02');
SET test.role = 'service_role';
INSERT INTO public.fin_contas_pagar VALUES (1,'M','2026-01-10','2.99','sem mapa',10);
INSERT INTO public.fin_categoria_dre_mapping VALUES (1,'F','1.01','cmv');
INSERT INTO public.fin_eventos_recorrentes (id, company, valor, dia_do_mes, inicio, fim) VALUES
  (1,'A',10,31,'2025-01-01',NULL), (2,'A',10,5,'2026-04-01',NULL), (3,'A',10,5,'2025-01-01','2025-06-30'), (4,'R',10,5,'2026-02-01','2026-02-28');
SQL
P -q <<'SQL'
-- Tenta a escrita e devolve o que aconteceu. Só reconhece as recusas DESTA regra (SQLSTATE + prefixo ASCII); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' OR SQLSTATE 'P0002' THEN
  IF SQLERRM ~ '^(PERIOD_LOCKED|DRE_MES_FECHADO|FECHAMENTO_SEM_DRE|FECHAMENTO_SO_REABRINDO|FECHAMENTO_FORA_DE_ORDEM): ' THEN
    RETURN 'recusou ' || split_part(SQLERRM, ':', 1) || ' ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[1]
      || ' ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[2] || COALESCE(' ate ' || (regexp_match(SQLERRM, ' em (\d{4}-\d\d-\d\d)\.'))[1], '');
  ELSIF SQLERRM LIKE 'MAPPING\_INCOMPLETE: %' THEN RETURN 'recusou MAPPING_INCOMPLETE';
  END IF;
  RAISE;
END $f$;
SQL
MD5_LOCAL="$(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure")"
[ "$MD5_LOCAL" = "$MD5_PROD" ] || { echo "HARNESS VERMELHO: o ponto de partida (md5 $MD5_LOCAL) nao e o corpo de producao ($MD5_PROD)"; exit 1; }

# caso <nome> <u = usuário | s = servidor> <override "emp:mes" | - | outro | bypass> <sql> <esperado>
CASOS="$RODADA/casos.sql"; : > "$CASOS"; : > "$RODADA/esperado.txt"
caso() {
  local nome="$1" quem="$2" ovr="$3" sql="$4" prep="" papel=authenticated uid="$U"
  [ "$quem" = "s" ] && { uid=""; papel=service_role; }
  case "$ovr" in
    -) ;;
    bypass) prep="SET LOCAL fin.bypass_lock = 'true';" ;;
    outro)  prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('A',2026,3,'$V', now() + interval '1 hour');" ;;
    *)      prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('${ovr%%:*}',2026,${ovr##*:},'$U', now() + interval '1 hour');" ;;
  esac
  cat >> "$CASOS" <<SQL
BEGIN;
$prep
SET LOCAL test.uid = '$uid'; SET LOCAL test.role = '$papel'; SET LOCAL ROLE $papel;
SELECT '$nome|' || public.t_tenta(\$caso\$$sql\$caso\$);
ROLLBACK;
SQL
  echo "$nome|$5" >> "$RODADA/esperado.txt"
}
upsert() { echo "INSERT INTO public.fin_dre_snapshots (company,ano,mes,regime,resultado_liquido) VALUES ('$1',2026,$2,'caixa',999) ON CONFLICT (company,ano,mes,regime) DO UPDATE SET resultado_liquido = excluded.resultado_liquido"; }
rec() { echo "INSERT INTO public.fin_eventos_recorrentes (id,company,valor,dia_do_mes,inicio,fim) VALUES (90,'$1',10,$2,'$3',$4)"; }
APROVA="UPDATE public.fin_fechamentos SET status='fechado', aprovado_por='$U', aprovado_em='2026-05-01'"
FECHA="UPDATE public.fin_fechamentos SET status='fechado'"

# ── 1. DRE ──
caso dre_fechado_servidor        s - "$(upsert A 3)" "recusou DRE_MES_FECHADO 03/2026 A"
caso dre_fechado_bypass          s bypass "$(upsert A 3)" "recusou DRE_MES_FECHADO 03/2026 A"
caso dre_anterior_sem_fechamento s - "$(upsert A 1)" "recusou DRE_MES_FECHADO 01/2026 A"
caso dre_fechado_apaga           s - "DELETE FROM public.fin_dre_snapshots WHERE company='A' AND mes=4; DELETE FROM public.fin_dre_snapshots WHERE company='F'" "recusou DRE_MES_FECHADO 02/2026 F"
caso dre_tira_de_fechado         s - "UPDATE public.fin_dre_snapshots SET mes=7 WHERE company='A' AND mes=3" "recusou DRE_MES_FECHADO 03/2026 A"
caso dre_aberto                  s - "$(upsert A 4)" "gravou:1"
caso dre_empresa_sem_fechamento  s - "$(upsert B 2)" "gravou:1"
caso dre_fechado_sem_aprovacao   s - "$(upsert D 6)" "gravou:1"
caso dre_reaberto_no_meio        s - "$(upsert R 2)" "gravou:1"
caso dre_vizinho_do_reaberto     s - "$(upsert R 3)" "recusou DRE_MES_FECHADO 03/2026 R"
caso dre_reabriu_agora           s - "UPDATE public.fin_fechamentos SET status='reaberto', reaberto_em='2026-05-01' WHERE company='A' AND mes=3; $(upsert A 3)" "gravou:1"
caso dre_reaberto_e_reaprovado   s - "$FECHA WHERE company='R' AND mes=2; $APROVA WHERE company='R' AND mes=2; $(upsert R 2)" "recusou DRE_MES_FECHADO 02/2026 R"
# ── 3. fechamento ──
caso fech_refecha_sem_aprovar    u - "$FECHA WHERE company='R' AND mes=2; SELECT 1 FROM public.fin_fechamentos WHERE company='R' AND mes=2 AND aprovado_em IS NULL AND aprovado_por IS NULL" "gravou:1"
caso fech_refecha_segue_aberto   s - "$FECHA WHERE company='R' AND mes=2; $(upsert R 2)" "gravou:1"
caso fech_aprova_amarra_dre      u - "$APROVA WHERE company='N' AND mes=1; SELECT 1 FROM public.fin_fechamentos f JOIN public.fin_dre_snapshots a ON a.id=f.snapshot_dre_caixa_id AND a.regime='caixa' AND a.mes=1 JOIN public.fin_dre_snapshots b ON b.id=f.snapshot_dre_competencia_id AND b.regime='competencia' AND b.mes=1 WHERE f.company='N' AND f.mes=1" "gravou:1"
caso fech_aprova_sem_dre         u - "$APROVA WHERE company='N' AND mes=2" "recusou FECHAMENTO_SEM_DRE 02/2026 N"
caso fech_nasce_aprovado         s - "INSERT INTO public.fin_fechamentos (company,ano,mes,status,aprovado_em) VALUES ('B',2026,2,'fechado','2026-05-01')" "recusou FECHAMENTO_FORA_DE_ORDEM 02/2026 B"
caso fech_nasce_reaberto         s - "INSERT INTO public.fin_fechamentos (company,ano,mes,status,aprovado_em,reaberto_em) VALUES ('A',2026,1,'aberto',NULL,'2026-05-01')" "recusou FECHAMENTO_FORA_DE_ORDEM 01/2026 A"
caso fech_marca_sem_reabrir      s - "INSERT INTO public.fin_fechamentos (company,ano,mes,status,aprovado_em) VALUES ('A',2026,1,'aberto',NULL); UPDATE public.fin_fechamentos SET reaberto_em='2026-05-01' WHERE company='A' AND mes=1" "recusou FECHAMENTO_FORA_DE_ORDEM 01/2026 A"
caso fech_reaberto_muda_de_mes   s - "UPDATE public.fin_fechamentos SET mes=1 WHERE company='R' AND mes=2" "recusou FECHAMENTO_FORA_DE_ORDEM 02/2026 R"
caso fech_aprovacao_atrasada     u - "$APROVA WHERE company='R' AND mes=2" "recusou FECHAMENTO_FORA_DE_ORDEM 02/2026 R"
caso fech_segunda_versao         s - "INSERT INTO public.fin_fechamentos (company,ano,mes,status,versao) VALUES ('A',2026,3,'fechado',2); $APROVA WHERE company='A' AND mes=3 AND versao=2" "recusou FECHAMENTO_FORA_DE_ORDEM 03/2026 A"
caso fech_aprova_dre_vazio       s - "UPDATE public.fin_dre_snapshots SET resultado_liquido=NULL WHERE company='N' AND mes=1 AND regime='competencia'; $APROVA WHERE company='N' AND mes=1" "recusou FECHAMENTO_SEM_DRE 01/2026 N"
caso fech_troca_o_dre_aprovado   s - "UPDATE public.fin_fechamentos SET snapshot_dre_caixa_id=(SELECT id FROM public.fin_dre_snapshots WHERE company='A' AND mes=4 AND regime='caixa') WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_reaprova_passa_pelo_mapa u - "$FECHA WHERE company='M'; $APROVA WHERE company='M'" "recusou MAPPING_INCOMPLETE"
caso fech_aprova_atras_de_fechado s - "INSERT INTO public.fin_fechamentos (company,ano,mes,status) VALUES ('A',2026,1,'fechado'); $APROVA WHERE company='A' AND mes=1" "recusou FECHAMENTO_SEM_DRE 01/2026 A"
caso fech_sai_sem_reabrir        s - "UPDATE public.fin_fechamentos SET status='em_revisao' WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_reabre_sem_data        s - "UPDATE public.fin_fechamentos SET status='reaberto' WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_apaga_aprovacao        s - "UPDATE public.fin_fechamentos SET aprovado_em=NULL WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_muda_de_mes            s - "UPDATE public.fin_fechamentos SET mes=4 WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_apaga_aprovado         s - "DELETE FROM public.fin_fechamentos WHERE company='A' AND mes=3" "recusou FECHAMENTO_SO_REABRINDO 03/2026 A"
caso fech_reabre_e_recalcula     s - "UPDATE public.fin_fechamentos SET status='reaberto', reaberto_em='2026-05-02' WHERE company='A' AND mes=3; $(upsert A 3)" "gravou:1"
caso fech_apaga_nao_aprovado     s - "DELETE FROM public.fin_fechamentos WHERE company='D'" "gravou:1"
caso fech_nota_em_aprovado       u - "UPDATE public.fin_fechamentos SET versao=2 WHERE company='F'" "gravou:1"
# ── 4. mapeamento livre ──
caso map_altera                  u - "UPDATE public.fin_categoria_dre_mapping SET dre_linha='despesas_operacionais' WHERE id=1" "gravou:1"
caso map_apaga                   u - "DELETE FROM public.fin_categoria_dre_mapping WHERE id=1" "gravou:1"
caso map_cria                    u - "INSERT INTO public.fin_categoria_dre_mapping VALUES (90,'F','1.02','cmv')" "gravou:1"
# ── 5. recorrente (evento 1: dia 31, desde jan/2025, sem fim; A fechada até 31/03/2026) ──
caso rec_cria_no_passado         u - "$(rec A 5 2025-01-01 NULL)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_cria_no_aberto          u - "$(rec A 5 2026-04-01 NULL)" "gravou:1"
caso rec_cria_inicio_fechado_sem_ocorrencia u - "$(rec A 5 2026-03-20 NULL)" "gravou:1"
caso rec_cria_clamp_ultimo_dia   u - "$(rec A 31 2026-02-20 "'2026-02-28'")" "recusou PERIOD_LOCKED 02/2026 A ate 2026-03-31"
caso rec_cria_empresa_sem_fechamento u - "$(rec B 5 2025-01-01 NULL)" "gravou:1"
caso rec_cria_no_reaberto        u - "$(rec R 5 2026-02-01 "'2026-02-28'")" "gravou:1"
caso rec_encerra_no_ultimo_fechado u - "UPDATE public.fin_eventos_recorrentes SET fim='2026-03-31' WHERE id=1" "gravou:1"
caso rec_encerra_antes           u - "UPDATE public.fin_eventos_recorrentes SET fim='2026-03-30' WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_troca_em_duas_etapas    u - "UPDATE public.fin_eventos_recorrentes SET fim='2026-03-31' WHERE id=1; INSERT INTO public.fin_eventos_recorrentes (id,company,valor,dia_do_mes,inicio) VALUES (90,'A',99,31,'2026-04-01')" "gravou:1"
caso rec_muda_valor              u - "UPDATE public.fin_eventos_recorrentes SET valor=99 WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_categoria          u - "UPDATE public.fin_eventos_recorrentes SET categoria_dre='cmv' WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_folha              u - "UPDATE public.fin_eventos_recorrentes SET is_folha=true WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_tipo               u - "UPDATE public.fin_eventos_recorrentes SET tipo='entrada' WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_dia                u - "UPDATE public.fin_eventos_recorrentes SET dia_do_mes=5 WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_desativa                u - "UPDATE public.fin_eventos_recorrentes SET ativo=false WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_empresa            u - "UPDATE public.fin_eventos_recorrentes SET company='B' WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_muda_descricao          u - "UPDATE public.fin_eventos_recorrentes SET descricao='y', observacao='z' WHERE id=1" "gravou:1"
caso rec_estende_encerrado       u - "UPDATE public.fin_eventos_recorrentes SET fim=NULL WHERE id=3" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_apaga                   u - "DELETE FROM public.fin_eventos_recorrentes WHERE id=1" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_apaga_so_aberto         u - "DELETE FROM public.fin_eventos_recorrentes WHERE id=2" "gravou:1"
caso rec_muda_no_reaberto        u - "UPDATE public.fin_eventos_recorrentes SET valor=99 WHERE id=4" "gravou:1"
caso rec_override                u A:3 "$(rec A 5 2026-03-01 NULL)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_servidor                s - "$(rec A 5 2025-01-01 NULL)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso rec_bypass                  u bypass "$(rec A 5 2025-01-01 NULL)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
# ── a trava geral, agora lendo a definição única ──
caso orc_fechado                 u - "INSERT INTO public.fin_orcamento VALUES (90,'A',2026,3,1)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso evt_ultimo_dia_fechado      u - "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-03-31',1)" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso est_fechado                 u - "INSERT INTO public.fin_estoque_valor VALUES (90,'A',1,'2026-03-15')" "recusou PERIOD_LOCKED 03/2026 A ate 2026-03-31"
caso evt_primeiro_dia_aberto     u - "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-04-01',1)" "gravou:1"
caso evt_override                u A:3 "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-03-31',1)" "gravou:1"
caso evt_servidor                s - "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-03-31',1)" "gravou:1"
caso evt_reaberto_no_meio        u - "INSERT INTO public.fin_eventos_eventuais VALUES (90,'R','2026-02-10',1)" "gravou:1"
caso evt_fechado_sem_aprovacao   u - "INSERT INTO public.fin_eventos_eventuais VALUES (90,'D','2026-06-10',1)" "gravou:1"

PASS=0; FAIL=0
bateria() { P -qtA -f "$CASOS" 2>"$1.err" | sed '/^$/d' > "$1" || true; }
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  if [ "$(cut -d'|' -f1 "$arq")" != "$(cut -d'|' -f1 "$RODADA/esperado.txt")" ]; then
    echo "  ❌ $rotulo — a bateria não rodou inteira: $(head -c 400 "$arq.err")"; FAIL=$((FAIL+1)); return
  fi
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    { diff "$RODADA/esperado.txt" "$arq" || true; } | sed 's/^/      /'; FAIL=$((FAIL+1))
  fi
}

echo "── ANTES: corpo e gatilhos de produção (a brecha) ──"
DRE_ABRE="dre_fechado_servidor dre_fechado_bypass dre_anterior_sem_fechamento dre_fechado_apaga dre_tira_de_fechado dre_vizinho_do_reaberto dre_reaberto_e_reaprovado"
REC_CRIA="rec_cria_no_passado rec_cria_clamp_ultimo_dia rec_override rec_servidor rec_bypass"
REC_INICIO="rec_encerra_no_ultimo_fechado rec_encerra_antes rec_troca_em_duas_etapas rec_muda_valor rec_muda_categoria rec_muda_folha rec_muda_tipo rec_muda_dia rec_desativa rec_muda_empresa rec_muda_descricao rec_estende_encerrado rec_apaga rec_muda_no_reaberto"
bateria "$RODADA/antes.txt"
confere "estado de producao" "$RODADA/antes.txt" "$DRE_ABRE $REC_CRIA $REC_INICIO fech_refecha_sem_aprovar fech_aprova_amarra_dre fech_aprova_sem_dre fech_nasce_aprovado fech_nasce_reaberto fech_marca_sem_reabrir fech_reaberto_muda_de_mes fech_aprovacao_atrasada fech_segunda_versao fech_aprova_dre_vazio fech_troca_o_dre_aprovado fech_aprova_atras_de_fechado fech_sai_sem_reabrir fech_reabre_sem_data fech_apaga_aprovacao fech_muda_de_mes fech_apaga_aprovado map_altera map_apaga evt_reaberto_no_meio"

echo "── migration real, duas vezes (idempotente) ──"
if [ "${MOSTRA_MD5:-}" = 1 ]; then
  # shellcheck disable=SC2016
  sed -n '/^CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger/,/^END \$function\$;/p' "$MIG" | P -q >/dev/null
  P -qtA -c "SELECT 'md5 novo: ' || md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure"; exit 0
fi
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "── DEPOIS ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# ── Corrida em duas conexões. A primeira escreve e segura a transação até a segunda ficar esperando trava, ou terminar
# (é o que acontece sabotada). Espera por ESTADO, não por tempo: com a máquina carregada um segundo fixo passava antes. ──
P -q >/dev/null <<'SQL'
CREATE TABLE public.t_sinal (x int);
CREATE FUNCTION public.t_segura() RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_advisory_lock(424242);
  FOR i IN 1..2400 LOOP
    PERFORM pg_stat_clear_snapshot();
    EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'segunda' AND wait_event_type = 'Lock')
           OR EXISTS (SELECT 1 FROM public.t_sinal);
    PERFORM pg_sleep(0.05);
  END LOOP;
END $f$;
SQL
# corrida <sql da 1ª> <sql da 2ª> → o que a 2ª obteve. As duas são desfeitas depois por limpa_corrida.
corrida() {
  P -q -c "TRUNCATE public.t_sinal" >/dev/null
  echo "SET test.role='service_role'; BEGIN; $1; SELECT public.t_segura(); COMMIT;" | P -q >"$RODADA/c1.log" 2>&1 &
  local pid=$! segura=0
  for _ in $(seq 1 600); do
    segura="$(P -qtA -c "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=424242 AND granted")"
    [ "$segura" = 1 ] && break
    sleep 0.05
  done
  [ "$segura" = 1 ] || { echo "HARNESS VERMELHO: a primeira conexão não chegou a segurar a transação: $(cat "$RODADA/c1.log")" >&2; exit 1; }
  P -qtA -c "SET application_name='segunda'" -c "SET test.role='service_role'" -c "SELECT public.t_tenta(\$q\$$2\$q\$)" -c "INSERT INTO public.t_sinal VALUES (1)"
  wait "$pid" || { echo "HARNESS VERMELHO: a primeira conexão falhou: $(cat "$RODADA/c1.log")" >&2; exit 1; }
}
limpa_corrida() { P -q -c "ALTER TABLE public.fin_dre_snapshots DISABLE TRIGGER USER; ALTER TABLE public.fin_fechamentos DISABLE TRIGGER USER;
  UPDATE public.fin_fechamentos SET status='fechado', aprovado_em=NULL, aprovado_por=NULL, snapshot_dre_caixa_id=NULL, snapshot_dre_competencia_id=NULL WHERE company='N';
  DELETE FROM public.fin_dre_snapshots WHERE company='N' AND mes=2 AND regime='competencia'; UPDATE public.fin_dre_snapshots SET resultado_liquido=100 WHERE company='N';
  DELETE FROM public.fin_eventos_recorrentes WHERE id=90;
  ALTER TABLE public.fin_dre_snapshots ENABLE TRIGGER USER; ALTER TABLE public.fin_fechamentos ENABLE TRIGGER USER;" >/dev/null; }
DRE_N2="INSERT INTO public.fin_dre_snapshots (company,ano,mes,regime,resultado_liquido) VALUES ('N',2026,2,'competencia',100)"
corridas() {
  CORRIDA_1="$(corrida "$APROVA WHERE company='N' AND mes=1" "$(upsert N 1)")"; limpa_corrida
  CORRIDA_2="$(corrida "$DRE_N2" "$APROVA WHERE company='N' AND mes=2")"; limpa_corrida
}
# confere_corrida <rótulo> <obtido> <esperado>
confere_corrida() { if [ "$2" = "$3" ]; then echo "  ✅ $1 — [$2]"; PASS=$((PASS+1)); else echo "  ❌ $1 — esperava [$3], veio [$2]"; FAIL=$((FAIL+1)); fi; }
echo "── CORRIDA aprovar × recalcular ──"
corridas
confere_corrida "recalculo em voo espera a aprovacao e e recusado" "$CORRIDA_1" "recusou DRE_MES_FECHADO 01/2026 N"
confere_corrida "aprovacao espera o recalculo em voo e enxerga o DRE dele" "$CORRIDA_2" "gravou:1"

# ── A migration recusa estado errado ──
volta_prod() { P -q -c "DROP TRIGGER IF EXISTS trg_dre_trava_mes_fechado ON public.fin_dre_snapshots; DROP TRIGGER IF EXISTS trg_fechamento_congela_dre ON public.fin_fechamentos" >/dev/null 2>&1; P -q -f "$ANTES" >/dev/null; P -q -f "$RODADA/gatilhos-prod.sql" >/dev/null; }
# recusa <rótulo> <arquivo> <SQL que estraga> <trecho ASCII esperado> <SQL que desfaz>
recusa() {
  P -q -c "$3" >/dev/null
  if P -q --single-transaction -f "$2" > "$RODADA/rec.log" 2>&1; then echo "  ❌ $1 — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$4" "$RODADA/rec.log"; then echo "  ✅ $1 — recusou"; PASS=$((PASS+1))
  else echo "  ❌ $1 — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1)); fi
  P -q -c "$5" >/dev/null
}
# A migration sem um trecho, para os estados que ela mesma consertaria (o sed tem de alterar o arquivo).
sem() { sed "$1" "$MIG" > "$RODADA/mig-sem.sql"; ! cmp -s "$MIG" "$RODADA/mig-sem.sql" || { echo "HARNESS VERMELHO: sed sem efeito ($1)"; exit 1; }; }
echo "── PRE e PÓS ──"
recusa "PRE: corpo desconhecido" "$MIG" \
  "CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS 'BEGIN RETURN COALESCE(NEW, OLD); END'" \
  "PRE: fin_period_lock_trigger viva nao e a revisada" "SELECT 1"
volta_prod; P -q --single-transaction -f "$MIG" >/dev/null
recusa "POS: trava desligada em titulos" "$MIG" "ALTER TABLE public.fin_contas_pagar DISABLE TRIGGER trg_period_lock" \
  "POS: sem a trava de mes fechado esperada em: fin_contas_pagar" "ALTER TABLE public.fin_contas_pagar ENABLE TRIGGER trg_period_lock"
volta_prod
sem "/^CREATE OR REPLACE TRIGGER trg_dre_trava_mes_fechado/,/EXECUTE FUNCTION/d"
recusa "POS: DRE sem gatilho" "$RODADA/mig-sem.sql" "SELECT 1" "POS: sem a trava de mes fechado esperada em: fin_dre_snapshots" "SELECT 1"
sem "/^DROP TRIGGER IF EXISTS trg_period_lock ON public.fin_categoria_dre_mapping/d"
recusa "POS: mapeamento ainda travado" "$RODADA/mig-sem.sql" "SELECT 1" "POS: fin_categoria_dre_mapping ainda com trava de mes" "SELECT 1"
sem "s/^REVOKE ALL ON FUNCTION public.fin_mes_travado_por.*//"
P -q -c "DROP FUNCTION IF EXISTS public.fin_mes_travado_por(text,int,int)" >/dev/null
recusa "POS: definicao executavel por qualquer um" "$RODADA/mig-sem.sql" "SELECT 1" "POS: anon/authenticated executam public.fin_mes_travado_por" "SELECT 1"
P -q --single-transaction -f "$MIG" >/dev/null

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
sed -n '/^-- ── 1\. A definição única/,/^-- ── ACL/p' "$MIG" > "$RODADA/orig.sql"
[ "$(grep -c '^CREATE OR REPLACE FUNCTION' "$RODADA/orig.sql")" = 6 ] || { echo "HARNESS VERMELHO: não recortei as 6 funções da migration"; exit 1; }
# sabota <rótulo> <expressão sed sobre o bloco de funções> <casos vermelhos>
sabota() {
  sed "$2" "$RODADA/orig.sql" > "$RODADA/sab.sql"
  if cmp -s "$RODADA/orig.sql" "$RODADA/sab.sql"; then echo "  ❌ $1 — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
  P -q -f "$RODADA/sab.sql" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$1" "$RODADA/sab.txt" "$3"
}
echo "── SABOTAGENS (cada uma deixa vermelhos só os casos dela) ──"
sabota "S1 DRE volta a isentar o servidor" \
  "/^CREATE OR REPLACE FUNCTION public.fin_dre_snapshot_trava/,/^END/ s/^BEGIN\$/BEGIN IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;/" "$DRE_ABRE"
sabota "S2 DRE passa a respeitar o bypass" \
  "/^CREATE OR REPLACE FUNCTION public.fin_dre_snapshot_trava/,/^END/ s/^BEGIN\$/BEGIN IF current_setting('fin.bypass_lock', true) = 'true' THEN RETURN COALESCE(NEW, OLD); END IF;/" "dre_fechado_bypass"
sabota "S3 DRE confere so a versao nova" "s/ELSE ARRAY\[to_jsonb(OLD), to_jsonb(NEW)\] END;/ELSE ARRAY[to_jsonb(NEW)] END;/" "dre_tira_de_fechado"
sabota "S4 fechado sem aprovacao trava" "s/(status = 'fechado' AND aprovado_em IS NOT NULL) AS travado/(status = 'fechado') AS travado/" \
  "dre_fechado_sem_aprovacao evt_fechado_sem_aprovacao fech_refecha_segue_aberto fech_aprova_dre_vazio"
sabota "S5 reabrir um mes do meio nao destrava" "/ AND reaberto) THEN NULL\$/d" \
  "dre_reaberto_no_meio fech_refecha_segue_aberto rec_cria_no_reaberto rec_muda_no_reaberto evt_reaberto_no_meio"
sabota "S6 so o proprio mes trava, o anterior nao" "s/ELSE (SELECT max(m) FROM f WHERE travado)/ELSE NULL/" \
  "dre_anterior_sem_fechamento dre_fechado_apaga"
sabota "S7 reaberto vence o proprio mes ja reaprovado" "/ AND travado)  THEN make_date/d" "dre_reaberto_e_reaprovado"
sabota "S8 refechar herda a aprovacao antiga" "/^      NEW.aprovado_em := NULL;\$/d; /^      NEW.aprovado_por := NULL;\$/d" "fech_refecha_sem_aprovar fech_refecha_segue_aberto"
sabota "S9 aprova sem DRE" "s/IF v_caixa IS NULL OR v_competencia IS NULL THEN/IF false THEN/" "fech_aprova_sem_dre fech_aprova_dre_vazio fech_aprova_atras_de_fechado"
sabota "S10 aprova com um regime so" "s/IF v_caixa IS NULL OR v_competencia IS NULL THEN/IF v_caixa IS NULL THEN/" "fech_aprova_sem_dre fech_aprova_dre_vazio"
sabota "S11 nao amarra o DRE aprovado" "/^    NEW.snapshot_dre_caixa_id := v_caixa;\$/d" "fech_aprova_amarra_dre"
sabota "S12 recorrente ignora o que some" "s/^      (SELECT \* FROM fin_recorrente_ocorrencias(v_antes.*/      (SELECT * FROM fin_recorrente_ocorrencias(NULL, v_ate))/" \
  "rec_encerra_antes rec_desativa rec_apaga rec_muda_empresa"
sabota "S13 recorrente ignora o que aparece" "s/^      (SELECT \* FROM fin_recorrente_ocorrencias(v_depois.*/      (SELECT * FROM fin_recorrente_ocorrencias(NULL, v_ate))/" \
  "rec_cria_no_passado rec_cria_clamp_ultimo_dia rec_estende_encerrado rec_override rec_servidor rec_bypass"
sabota "S14 ocorrencia sem o clamp do ultimo dia" "s/LEAST((p).dia_do_mes, EXTRACT(DAY FROM g.m + interval '1 month - 1 day')::int)/(p).dia_do_mes/" "rec_cria_clamp_ultimo_dia"
sabota "S15 ocorrencia ignora o fim" "s/ AND ((p).fim IS NULL OR o.data <= (p).fim)//" \
  "rec_encerra_antes rec_estende_encerrado rec_cria_clamp_ultimo_dia rec_cria_no_reaberto rec_muda_no_reaberto"
sabota "S16 inativo continua ocorrendo" "s/WHERE (p).ativo AND/WHERE/" "rec_desativa"
sabota "S19 valor nao conta" "s/(p).valor, (p).tipo/0::numeric, (p).tipo/" "rec_muda_valor"
sabota "S20 trava geral deixa de ler a definicao" "s/CONTINUE WHEN v_travado_por IS NULL;/CONTINUE;/" "orc_fechado evt_ultimo_dia_fechado est_fechado"
sabota "S21 trava geral deixa de isentar o servidor" "/^CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger/,/^END/ s/IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;//" "evt_servidor"

sabota "S22 aprovado sai para outro status" "s/IF TG_OP <> 'INSERT' AND OLD.status = 'fechado' AND OLD.aprovado_em IS NOT NULL THEN/IF false THEN/" \
  "fech_sai_sem_reabrir fech_reabre_sem_data fech_apaga_aprovacao fech_muda_de_mes fech_apaga_aprovado fech_troca_o_dre_aprovado"
sabota "S23 reabrir sem data" "s/(NEW.status = 'reaberto' AND NEW.reaberto_em IS NOT NULL\$/(NEW.status = 'reaberto'/; s/^                AND NEW.reaberto_em IS DISTINCT FROM OLD.reaberto_em) IS NOT TRUE/                ) IS NOT TRUE/" "fech_reabre_sem_data"
sabota "S17 recorrente isenta o servidor" "/^CREATE OR REPLACE FUNCTION public.fin_recorrente_trava/,/^END/ s/^BEGIN\$/BEGIN IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;/" "rec_servidor"
sabota "S18 recorrente respeita o bypass" "/^CREATE OR REPLACE FUNCTION public.fin_recorrente_trava/,/^END/ s/^BEGIN\$/BEGIN IF current_setting('fin.bypass_lock', true) = 'true' THEN RETURN COALESCE(NEW, OLD); END IF;/" "rec_bypass"
sabota "S24 transicao fora de ordem passa" "s/IF v_fora IS NOT NULL THEN/IF false THEN/" \
  "fech_nasce_aprovado fech_nasce_reaberto fech_marca_sem_reabrir fech_reaberto_muda_de_mes fech_aprovacao_atrasada"
sabota "S25 duas versoes aprovadas" "s/AND f.id <> NEW.id AND f.status = 'fechado'/AND false/" "fech_segunda_versao"
sabota "S26 DRE vazio vale como calculado" "s/ AND resultado_liquido IS NOT NULL//" "fech_aprova_dre_vazio"
echo "── SABOTAGENS da corrida ──"
# shellcheck disable=SC2016
sed "/^CREATE OR REPLACE FUNCTION public.fin_dre_snapshot_trava/,/^END/ s/PERFORM pg_advisory_xact_lock_shared.*//" "$RODADA/orig.sql" > "$RODADA/sab.sql"
cmp -s "$RODADA/orig.sql" "$RODADA/sab.sql" && { echo "HARNESS VERMELHO: sed sem efeito (corrida)"; exit 1; }
P -q -f "$RODADA/sab.sql" >/dev/null; corridas
confere_corrida "SC1 recalculo sem a trava consultiva grava por cima da aprovacao" "$CORRIDA_1" "gravou:1"
confere_corrida "SC2 aprovacao nao enxerga o recalculo em voo" "$CORRIDA_2" "recusou FECHAMENTO_SEM_DRE 02/2026 N"

echo "── restaura a migration verdadeira e reconfere ──"
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
