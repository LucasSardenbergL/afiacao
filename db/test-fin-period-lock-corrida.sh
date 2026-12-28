#!/usr/bin/env bash
# Prova PG17 da migration 20261228140000_fin_period_lock_espera_o_fechamento.sql: lançamento × aprovação do mês em DUAS
# conexões, com commit de verdade.
#   bash db/test-fin-period-lock-corrida.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5493 bash db/test-fin-period-lock-corrida.sh
#
# Roteiro: corpos de PRODUÇÃO → a corrida mostra a brecha → migration 2x → corrida fechada nas 6 tabelas → recusas da
# migration → sabotagens, cada uma com o conjunto exato de casos que devia mudar → restaura e reconfere.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/fin-lock-corrida.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5492}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261228140000_fin_period_lock_espera_o_fechamento.sql"
ANTES="$REPO_ROOT/supabase/migrations/20261226200000_fin_mes_fechado_resultado_so_muda_se_reabrir.sql"
export PGOPTIONS='-c client_min_messages=warning'
U=00000000-0000-0000-0000-0000000000a1
PASS=0; FAIL=0
vermelho() { echo "HARNESS VERMELHO: $1" >&2; exit 1; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
-- Colunas que as funções leem ou gravam, com o tipo de prod (o mesmo recorte de db/test-fin-mes-fechado-resultado.sh).
CREATE TABLE public.fin_dre_snapshots (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  regime text NOT NULL DEFAULT 'caixa', resultado_liquido numeric DEFAULT 0, UNIQUE (company, ano, mes, regime));
CREATE TABLE public.fin_fechamentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, ano int NOT NULL, mes int NOT NULL,
  status text NOT NULL DEFAULT 'aberto', versao int NOT NULL DEFAULT 1, aprovado_por uuid, aprovado_em timestamptz, reaberto_em timestamptz,
  snapshot_dre_caixa_id uuid REFERENCES public.fin_dre_snapshots(id), snapshot_dre_competencia_id uuid REFERENCES public.fin_dre_snapshots(id),
  UNIQUE (company, ano, mes, versao));
CREATE TABLE public.fin_period_overrides (id serial PRIMARY KEY, company text, ano int, mes int, opened_by uuid, expires_at timestamptz, closed_at timestamptz);
CREATE TABLE public.fin_contas_receber (id int PRIMARY KEY, company text, data_emissao date, valor_documento numeric);
CREATE TABLE public.fin_contas_pagar (LIKE public.fin_contas_receber INCLUDING ALL);
CREATE TABLE public.fin_movimentacoes (id int PRIMARY KEY, company text, data_movimento date, valor numeric);
CREATE TABLE public.fin_orcamento (id int PRIMARY KEY, company text, ano int, mes int, valor_orcado numeric);
CREATE TABLE public.fin_eventos_eventuais (id int PRIMARY KEY, company text NOT NULL, data_prevista date NOT NULL, valor numeric NOT NULL);
CREATE TABLE public.fin_estoque_valor (id int PRIMARY KEY, company text NOT NULL, valor numeric NOT NULL, data_ref date NOT NULL);
SQL
# Os três corpos vivos em prod, recortados da migration que os criou e conferidos contra o md5 lido por psql-ro (2026-12-28).
# shellcheck disable=SC2016  # o $function$ é texto do SQL, não variável do shell
for f in fin_mes_travado_por fin_period_lock_trigger fin_fechamento_congela_dre; do
  sed -n "/^CREATE OR REPLACE FUNCTION public.$f(/,/^\(END \)\{0,1\}\\\$function\\\$;/p" "$ANTES"
done > "$RODADA/prod.sql"
cat >> "$RODADA/prod.sql" <<'SQL'
REVOKE ALL ON FUNCTION public.fin_period_lock_trigger() FROM PUBLIC, anon, authenticated;
SQL
P -q -f "$RODADA/prod.sql" >/dev/null
MD5="$(P -qtA -c "SELECT string_agg(proname || ' ' || md5(prosrc), ',' ORDER BY proname) FROM pg_proc WHERE proname IN ('fin_mes_travado_por','fin_period_lock_trigger','fin_fechamento_congela_dre')")"
[ "$MD5" = "fin_fechamento_congela_dre a5685fa6036585b057cc2335a54c2c4e,fin_mes_travado_por 79dfe95b6817da14a4df29e235235995,fin_period_lock_trigger 43e97c5baaf10110888c9afcffa75a86" ] \
  || vermelho "o ponto de partida não é o de produção ($MD5)"

TABELAS="fin_contas_receber fin_contas_pagar fin_movimentacoes fin_orcamento fin_eventos_eventuais fin_estoque_valor"
{ for t in $TABELAS; do
    echo "CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.$t FOR EACH ROW EXECUTE FUNCTION public.fin_period_lock_trigger();"
  done
  echo "CREATE TRIGGER trg_fechamento_congela_dre BEFORE INSERT OR DELETE OR UPDATE ON public.fin_fechamentos FOR EACH ROW EXECUTE FUNCTION public.fin_fechamento_congela_dre();"
} | P -q >/dev/null
P -q >/dev/null <<'SQL'
-- N: jan/2026 pronto para aprovar. B: sem fechamento nenhum.
INSERT INTO public.fin_dre_snapshots (company, ano, mes, regime, resultado_liquido) VALUES ('N',2026,1,'caixa',100), ('N',2026,1,'competencia',100);
CREATE TABLE public.t_sinal (x int); CREATE TABLE public.t_espera (esperou boolean);
-- A 1ª conexão segura a transação até a 2ª ficar esperando trava, ou terminar. Espera por ESTADO, não por tempo; se nem uma
-- coisa nem outra acontecer, falha: rodada muda não vale como prova.
CREATE FUNCTION public.t_segura() RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_advisory_lock(424242);
  FOR i IN 1..2400 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name = 'segunda' AND wait_event_type = 'Lock' AND wait_event = 'advisory') THEN
      INSERT INTO public.t_espera VALUES (true); RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM public.t_sinal) THEN INSERT INTO public.t_espera VALUES (false); RETURN; END IF;
    PERFORM pg_sleep(0.02);
  END LOOP;
  RAISE EXCEPTION 'a segunda conexao nem esperou nem terminou';
END $f$;
-- Só reconhece a recusa DESTA regra (SQLSTATE + prefixo ASCII); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM LIKE 'PERIOD\_LOCKED: %' THEN RETURN 'recusou'; END IF;
  RAISE;
END $f$;
SQL

zera() { { echo "SET session_replication_role = replica; TRUNCATE public.t_sinal, public.t_espera;"
  for t in $TABELAS; do echo "DELETE FROM public.$t;"; done
  echo "DELETE FROM public.fin_fechamentos; INSERT INTO public.fin_fechamentos (company,ano,mes,status) VALUES ('N',2026,1,'fechado');
        INSERT INTO public.fin_contas_pagar VALUES (50,'B','2026-01-10',1);"; } | P -q >/dev/null; }
APROVA="UPDATE public.fin_fechamentos SET status='fechado', aprovado_por='$U', aprovado_em='2026-05-01' WHERE company='N' AND mes=1"
# corrida <papel da 1ª> <sql da 1ª> <papel da 2ª> <sql da 2ª> → "<o que a 2ª obteve> esperou:<t|f>"
corrida() {
  local pid segura=0 obtido
  zera
  echo "SET test.role='$1'; SET test.uid='$U'; BEGIN; $2; SELECT public.t_segura(); COMMIT;" | P -q >"$RODADA/c1.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 600); do
    segura="$(P -qtA -c "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=424242 AND granted")"
    [ "$segura" = 1 ] && break
    sleep 0.02
  done
  [ "$segura" = 1 ] || vermelho "a primeira conexão não chegou a segurar a transação: $(cat "$RODADA/c1.log")"
  obtido="$(P -qtA -c "SET application_name='segunda'" -c "SET test.role='$3'" -c "SET test.uid='$U'" -c "SELECT public.t_tenta(\$q\$$4\$q\$)" -c "INSERT INTO public.t_sinal VALUES (1)")"
  wait "$pid" || vermelho "a primeira conexão falhou: $(cat "$RODADA/c1.log")"
  echo "$obtido esperou:$(P -qtA -c "SELECT string_agg(esperou::text, ',') FROM public.t_espera")"
}
insere() { case "$1" in
  fin_contas_receber|fin_contas_pagar) echo "INSERT INTO public.$1 VALUES (1,'$2','2026-01-15',10)";;
  fin_movimentacoes)     echo "INSERT INTO public.$1 VALUES (1,'$2','2026-01-15',10)";;
  fin_orcamento)         echo "INSERT INTO public.$1 VALUES (1,'$2',2026,1,10)";;
  fin_eventos_eventuais) echo "INSERT INTO public.$1 VALUES (1,'$2','2026-01-15',10)";;
  fin_estoque_valor)     echo "INSERT INTO public.$1 VALUES (1,'$2',10,'2026-01-31')";;
esac; }
# Linhas gravadas em mês fechado e aprovado DEPOIS que as duas conexões commitaram: é o dano, medido no dado.
dano() { P -qtA -c "SELECT count(*) FROM public.fin_contas_pagar p JOIN public.fin_fechamentos f ON f.company=p.company AND f.aprovado_em IS NOT NULL AND date_trunc('month', p.data_emissao) = make_date(f.ano,f.mes,1)"; }
# bateria <arquivo>: uma linha "caso|obtido" por corrida.
# shellcheck disable=SC2129  # uma corrida por linha, com o comentário dela
bateria() {
  : > "$1"
  for t in $TABELAS; do echo "aprovando_$t|$(corrida service_role "$APROVA" authenticated "$(insere "$t" N)")" >> "$1"; done
  # O dano, lido da tabela, na mesma corrida de contas a pagar.
  corrida service_role "$APROVA" authenticated "$(insere fin_contas_pagar N)" >/dev/null; echo "linhas_em_mes_fechado|$(dano)" >> "$1"
  # O lançamento entra primeiro: a aprovação espera por ele e passa.
  echo "lancando_aprova|$(corrida authenticated "$(insere fin_contas_pagar N)" service_role "$APROVA")" >> "$1"
  # Mudar a linha de empresa confere as duas versões: sai da B (aberta) e cai na N (aprovando).
  echo "aprovando_muda_empresa|$(corrida service_role "$APROVA" authenticated "UPDATE public.fin_contas_pagar SET company='N' WHERE id=50")" >> "$1"
  # Quem não tem relação com a aprovação não espera.
  echo "aprovando_outra_empresa|$(corrida service_role "$APROVA" authenticated "$(insere fin_contas_pagar B)")" >> "$1"
  echo "aprovando_servidor|$(corrida service_role "$APROVA" service_role "$(insere fin_contas_pagar N)")" >> "$1"
  # Dois lançamentos da mesma empresa ao mesmo tempo não esperam um pelo outro.
  echo "lancando_lancando|$(corrida authenticated "$(insere fin_contas_pagar N)" authenticated "$(insere fin_contas_receber N)")" >> "$1"
}
{ for t in $TABELAS; do echo "aprovando_$t|recusou esperou:true"; done
  echo "linhas_em_mes_fechado|0"
  echo "lancando_aprova|gravou:1 esperou:true"
  echo "aprovando_muda_empresa|recusou esperou:true"
  echo "aprovando_outra_empresa|gravou:1 esperou:false"
  echo "aprovando_servidor|gravou:1 esperou:false"
  echo "lancando_lancando|gravou:1 esperou:false"
} > "$RODADA/esperado.txt"
# confere <rótulo> <arquivo> <casos que DEVEM divergir, em ordem>
confere() {
  local div; div="$(diff "$RODADA/esperado.txt" "$2" | sed -n 's/^> \([a-z_]*\)|.*/\1/p' | tr '\n' ' ' | sed 's/ $//')" || true
  [ "$(wc -l < "$2")" -eq "$(wc -l < "$RODADA/esperado.txt")" ] || vermelho "a bateria não rodou inteira ($1)"
  if [ "$div" = "$3" ]; then echo "  ✅ $1 — divergem: [${div:-nenhum}]"; PASS=$((PASS+1))
  else echo "  ❌ $1 — deviam divergir [$3], divergiram [$div]"; diff "$RODADA/esperado.txt" "$2" | sed 's/^/      /' || true; FAIL=$((FAIL+1)); fi
}
APROVANDO="$(for t in $TABELAS; do printf 'aprovando_%s ' "$t"; done)linhas_em_mes_fechado"

echo "── ANTES: a brecha com os corpos de produção ──"
bateria "$RODADA/antes.txt"; sed 's/^/     /' "$RODADA/antes.txt"
confere "corpo de producao" "$RODADA/antes.txt" "$APROVANDO lancando_aprova aprovando_muda_empresa"
grep -q '^aprovando_fin_contas_pagar|gravou:1 esperou:false$' "$RODADA/antes.txt" || vermelho "a brecha não se reproduziu como descrita"
grep -q '^linhas_em_mes_fechado|1$' "$RODADA/antes.txt" || vermelho "o lançamento não ficou no mês fechado"

echo "── DEPOIS: migration aplicada 2x ──"
P -q --single-transaction -f "$MIG" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

echo "── A migration recusa estado errado ──"
# recusa <rótulo> <SQL que estraga> <trecho ASCII esperado> <SQL que desfaz>
recusa() {
  P -q -c "$2" >/dev/null
  if P -q --single-transaction -f "$MIG" > "$RODADA/rec.log" 2>&1; then echo "  ❌ $1 — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$3" "$RODADA/rec.log"; then echo "  ✅ $1 — recusou"; PASS=$((PASS+1))
  else echo "  ❌ $1 — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1)); fi
  P -q -c "$4" >/dev/null
}
recusa "POS: gatilho desligado" "ALTER TABLE public.fin_orcamento DISABLE TRIGGER trg_period_lock" \
  "POS: sem a trava de mes fechado em: fin_orcamento" "ALTER TABLE public.fin_orcamento ENABLE TRIGGER trg_period_lock"
recusa "POS: aprovacao sem gatilho" "ALTER TABLE public.fin_fechamentos DISABLE TRIGGER trg_fechamento_congela_dre" \
  "POS: fin_fechamentos sem o gatilho que congela o DRE" "ALTER TABLE public.fin_fechamentos ENABLE TRIGGER trg_fechamento_congela_dre"
recusa "POS: funcao aberta" "GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO authenticated" \
  "POS: anon/authenticated executam fin_period_lock_trigger" "REVOKE EXECUTE ON FUNCTION public.fin_period_lock_trigger() FROM authenticated"
recusa "PRE: corpo desconhecido" \
  "CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS 'BEGIN RETURN COALESCE(NEW, OLD); END'" \
  "PRE: fin_period_lock_trigger viva nao e a revisada" "SELECT 1"

echo "── SABOTAGENS (uma camada por vez) ──"
# shellcheck disable=SC2016  # o $function$ é texto do SQL
sed -n '/^CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger/,/^END \$function\$;/p' "$MIG" > "$RODADA/nova.sql"
[ -s "$RODADA/nova.sql" ] || vermelho "não recortei a função da migration"
# sabota <rótulo> <arquivo de partida> <sed> <casos vermelhos>
sabota() {
  sed "$3" "$2" > "$RODADA/sab.sql"; ! cmp -s "$2" "$RODADA/sab.sql" || vermelho "sed sem efeito ($1)"
  P -q -f "$RODADA/prod.sql" >/dev/null; P -q -f "$RODADA/nova.sql" >/dev/null; P -q -f "$RODADA/sab.sql" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$1" "$RODADA/sab.txt" "$4"
}
LOCK="PERFORM pg_advisory_xact_lock_shared(hashtext('fin_fechamentos'), hashtext(v_target_company));"
sabota "S1 sem a trava consultiva" "$RODADA/nova.sql" "s/$LOCK//" "$APROVANDO lancando_aprova aprovando_muda_empresa"
sabota "S2 chave diferente da aprovacao" "$RODADA/nova.sql" "s/_shared(hashtext('fin_fechamentos')/_shared(hashtext('outra')/" "$APROVANDO lancando_aprova aprovando_muda_empresa"
sabota "S3 trava exclusiva" "$RODADA/nova.sql" "s/pg_advisory_xact_lock_shared/pg_advisory_xact_lock/" "lancando_lancando"
sabota "S4 uma trava para todas as empresas" "$RODADA/nova.sql" "s/hashtext(v_target_company))/0)/; s/^BEGIN\$/BEGIN PERFORM pg_advisory_xact_lock_shared(hashtext('fin_fechamentos'), hashtext('N'));/" "aprovando_outra_empresa aprovando_servidor"
sabota "S5 aprovacao sem a trava exclusiva" "$RODADA/prod.sql" "/FUNCTION public.fin_period_lock_trigger/,/^END/d; s/PERFORM pg_advisory_xact_lock(hashtext.*//" "$APROVANDO lancando_aprova aprovando_muda_empresa"

echo "── restaura e reconfere ──"
P -q -f "$RODADA/prod.sql" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""
echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = 0 ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
