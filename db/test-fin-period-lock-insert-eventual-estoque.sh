#!/usr/bin/env bash
# Prova PG17 da migration 20261226030000_fin_period_lock_insert_eventual_e_estoque.sql (P2-A da revisão retroativa de 25/12).
#   bash db/test-fin-period-lock-insert-eventual-estoque.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5485 bash db/test-fin-period-lock-insert-eventual-estoque.sh
#
# Roteiro: corpo de PRODUÇÃO (fixture + a migration 20261225130000, já aplicada lá) e os gatilhos como em prod → a bateria
# mostra o furo (criar em mês fechado) → migration 2x → bateria verde → estados que a migration recusa → sabotagens, uma
# camada por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o conjunto que DEVIA divergir.
# A prova irmã db/test-fin-period-lock-old-new.sh segue valendo para a migration anterior (lá o INSERT de evento não travava).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/fin-lock-insert.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5484}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="${MIG_TESTE:-$REPO_ROOT/supabase/migrations/20261226030000_fin_period_lock_insert_eventual_e_estoque.sql}"
ANTERIOR="$REPO_ROOT/supabase/migrations/20261225130000_fin_period_lock_confere_old_e_new.sql"
ANTES="$REPO_ROOT/db/fixtures/fin-period-lock-prod-antes.sql"
MD5_PROD=eabcff0d2add45c8a6157f00f81c8292   # md5(prosrc) de public.fin_period_lock_trigger em prod (psql-ro, 2026-12-26)

U=00000000-0000-0000-0000-0000000000a1   # quem escreve e abre override
V=00000000-0000-0000-0000-0000000000a2   # outro usuário (override dele não vale para U)

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;

-- Colunas que a função lê, com o tipo de prod (information_schema por psql-ro, 2026-12-26).
CREATE TABLE public.fin_fechamentos (id serial PRIMARY KEY, company text, ano int, mes int, status text, aprovado_em timestamptz);
CREATE TABLE public.fin_period_overrides (id serial PRIMARY KEY, company text, ano int, mes int, opened_by uuid,
  expires_at timestamptz, closed_at timestamptz);
CREATE TABLE public.fin_orcamento (id int PRIMARY KEY, company text, ano int, mes int, valor_orcado numeric);
CREATE TABLE public.fin_eventos_eventuais (id int PRIMARY KEY, company text NOT NULL, data_prevista date NOT NULL, valor numeric NOT NULL);
CREATE TABLE public.fin_estoque_valor (id int PRIMARY KEY, company text NOT NULL, valor numeric NOT NULL, data_ref date NOT NULL);
CREATE TABLE public.fin_eventos_recorrentes (id int PRIMARY KEY, company text NOT NULL, inicio date NOT NULL, valor numeric NOT NULL);
CREATE TABLE public.fin_categoria_dre_mapping (id int PRIMARY KEY, company text NOT NULL, omie_codigo text NOT NULL, dre_linha text NOT NULL);
GRANT ALL ON public.fin_orcamento, public.fin_eventos_eventuais, public.fin_estoque_valor, public.fin_eventos_recorrentes,
  public.fin_categoria_dre_mapping TO authenticated, service_role;
SQL
P -q -f "$ANTES" >/dev/null
P -q <<'SQL'
-- ACL de prod: {postgres, service_role}. Gatilhos como em prod (pg_get_triggerdef, 2026-12-26): INSERT só em fin_orcamento.
REVOKE ALL ON FUNCTION public.fin_period_lock_trigger() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO service_role;
CREATE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_orcamento FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_eventuais FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_estoque_valor FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_recorrentes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
CREATE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_categoria_dre_mapping FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();

-- Empresa A fechada até 03/2026 · B sem fechamento · D com fechamento NÃO aprovado (não trava).
INSERT INTO public.fin_fechamentos (company, ano, mes, status, aprovado_em) VALUES
  ('A', 2026, 2, 'fechado', now()), ('A', 2026, 3, 'fechado', now()), ('D', 2026, 6, 'fechado', NULL), ('B', 2026, 6, 'aberto', now());
SET test.role = 'service_role';
INSERT INTO public.fin_eventos_eventuais VALUES (1,'A','2026-02-10',10), (2,'A','2026-05-10',10);
INSERT INTO public.fin_estoque_valor VALUES (1,'A',100,'2026-02-28'), (2,'A',100,'2026-05-31');
INSERT INTO public.fin_eventos_recorrentes VALUES (1,'A','2024-01-01',10);
RESET test.role;

-- Tenta a escrita e devolve o que aconteceu. Só reconhece a recusa DA TRAVA (P0001 + prefixo ASCII); o resto relança.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM LIKE 'PERIOD\_LOCKED: %' THEN
    RETURN 'recusou ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[1] || ' ' || (regexp_match(SQLERRM, '(\d\d/\d{4}) da empresa (\S+)'))[2];
  END IF;
  RAISE;
END $f$;
SQL

# A migration anterior, REAL, leva a função ao corpo que está em produção. Sem isso a prova partiria de outro predecessor.
P -q --single-transaction -f "$ANTERIOR" >/dev/null
MD5_LOCAL="$(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure")"
[ "$MD5_LOCAL" = "$MD5_PROD" ] || { echo "HARNESS VERMELHO: o ponto de partida (md5 $MD5_LOCAL) nao e o corpo de producao ($MD5_PROD)"; exit 1; }

# caso <nome> <uid|-|svc> <override: "emp:mes"|-|outro|bypass> <sql>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
caso() {
  local nome="$1" uid="$2" ovr="$3" sql="$4" prep="" out papel=authenticated
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  case "$ovr" in
    -) ;;
    bypass)  prep="SET LOCAL fin.bypass_lock = 'true';" ;;
    outro)   prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('A',2026,2,'$V', now() + interval '1 hour');" ;;
    *)       prep="INSERT INTO public.fin_period_overrides (company,ano,mes,opened_by,expires_at) VALUES ('${ovr%%:*}',2026,${ovr##*:},'$U', now() + interval '1 hour');" ;;
  esac
  [ "$uid" = "-" ] && uid=""
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
$prep
SET LOCAL test.uid = '$uid';
SET LOCAL test.role = '$papel';
SET LOCAL ROLE $papel;
SELECT public.t_tenta(\$caso\$$sql\$caso\$);
ROLLBACK;
SQL
)"; then :; else out="QUEBROU"; fi
  echo "$nome|$out" >> "$SAIDA"
}

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── o furo: criar linha DENTRO de mês fechado ──
  caso evt_cria_em_fechado            "$U" -      "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-02-01',-10)"
  caso evt_cria_no_ultimo_dia_fechado "$U" -      "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-03-31',1)"
  caso est_cria_em_fechado            "$U" -      "INSERT INTO public.fin_estoque_valor VALUES (90,'A',999,'2026-03-15')"
  caso evt_cria_ovr_de_outro_mes      "$U" A:3    "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-02-01',1)"
  caso evt_cria_ovr_de_outro_usuario  "$U" outro  "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-02-01',1)"
  caso est_cria_sem_usuario           -    A:3    "INSERT INTO public.fin_estoque_valor VALUES (90,'A',999,'2026-03-15')"
  # ── controles: criação legítima continua passando ──
  caso evt_cria_no_primeiro_dia_aberto "$U" -     "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-04-01',1)"
  caso est_cria_em_aberto             "$U" -      "INSERT INTO public.fin_estoque_valor VALUES (90,'A',999,'2026-04-30')"
  caso evt_cria_empresa_sem_fechamento "$U" -     "INSERT INTO public.fin_eventos_eventuais VALUES (90,'B','2026-02-01',1)"
  caso evt_cria_fechamento_nao_aprovado "$U" -    "INSERT INTO public.fin_eventos_eventuais VALUES (90,'D','2026-02-01',1)"
  caso evt_cria_com_override          "$U" A:2    "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-02-01',1)"
  caso est_cria_com_override          "$U" A:3    "INSERT INTO public.fin_estoque_valor VALUES (90,'A',999,'2026-03-15')"
  caso evt_cria_pelo_servidor         svc  -      "INSERT INTO public.fin_eventos_eventuais VALUES (90,'A','2026-02-01',1)"
  caso est_cria_com_bypass            "$U" bypass "INSERT INTO public.fin_estoque_valor VALUES (90,'A',999,'2026-03-15')"
  # ── controles: o que fica livre de propósito ──
  caso rec_cria_com_inicio_antigo     "$U" -      "INSERT INTO public.fin_eventos_recorrentes VALUES (90,'A','2024-01-01',1)"
  caso map_cria                       "$U" -      "INSERT INTO public.fin_categoria_dre_mapping VALUES (90,'A','1.01','receita')"
  # ── controles: o que já travava segue travando ──
  caso evt_altera_em_fechado          "$U" -      "UPDATE public.fin_eventos_eventuais SET valor = 99 WHERE id = 1"
  caso evt_tira_de_fechado            "$U" -      "UPDATE public.fin_eventos_eventuais SET data_prevista = '2026-05-10' WHERE id = 1"
  caso evt_apaga_em_fechado           "$U" -      "DELETE FROM public.fin_eventos_eventuais WHERE id = 1"
  caso est_altera_em_fechado          "$U" -      "UPDATE public.fin_estoque_valor SET valor = 1 WHERE id = 1"
  caso est_apaga_em_fechado           "$U" -      "DELETE FROM public.fin_estoque_valor WHERE id = 1"
  caso est_altera_em_aberto           "$U" -      "UPDATE public.fin_estoque_valor SET valor = 1 WHERE id = 2"
  caso orc_cria_em_fechado            "$U" -      "INSERT INTO public.fin_orcamento VALUES (90,'A',2026,3,1)"
  caso rec_altera_com_inicio_antigo   "$U" -      "UPDATE public.fin_eventos_recorrentes SET valor = 99 WHERE id = 1"
}

cat > "$RODADA/esperado.txt" <<'EOF'
evt_cria_em_fechado|recusou 02/2026 A
evt_cria_no_ultimo_dia_fechado|recusou 03/2026 A
est_cria_em_fechado|recusou 03/2026 A
evt_cria_ovr_de_outro_mes|recusou 02/2026 A
evt_cria_ovr_de_outro_usuario|recusou 02/2026 A
est_cria_sem_usuario|recusou 03/2026 A
evt_cria_no_primeiro_dia_aberto|gravou:1
est_cria_em_aberto|gravou:1
evt_cria_empresa_sem_fechamento|gravou:1
evt_cria_fechamento_nao_aprovado|gravou:1
evt_cria_com_override|gravou:1
est_cria_com_override|gravou:1
evt_cria_pelo_servidor|gravou:1
est_cria_com_bypass|gravou:1
rec_cria_com_inicio_antigo|gravou:1
map_cria|gravou:1
evt_altera_em_fechado|recusou 02/2026 A
evt_tira_de_fechado|recusou 02/2026 A
evt_apaga_em_fechado|recusou 02/2026 A
est_altera_em_fechado|recusou 02/2026 A
est_apaga_em_fechado|recusou 02/2026 A
est_altera_em_aberto|gravou:1
orc_cria_em_fechado|recusou 03/2026 A
rec_altera_com_inicio_antigo|recusou 01/2024 A
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$arq" | tr -d ' ')" = "$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')" ] || { echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    { diff "$RODADA/esperado.txt" "$arq" || true; } | sed 's/^/      /'
    FAIL=$((FAIL+1))
  fi
}

FURO_EVT="evt_cria_em_fechado evt_cria_no_ultimo_dia_fechado evt_cria_ovr_de_outro_mes evt_cria_ovr_de_outro_usuario"
FURO_EST="est_cria_em_fechado est_cria_sem_usuario"

echo "── ANTES: corpo e gatilhos de produção (criar em mês fechado passa) ──"
bateria "$RODADA/antes.txt"; confere "estado de producao" "$RODADA/antes.txt" "$FURO_EVT $FURO_EST"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 novo: $(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.fin_period_lock_trigger()'::regprocedure")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# recusa <rótulo> <arquivo de migration> <SQL que estraga o estado> <trecho ASCII esperado na recusa> <SQL que desfaz>
recusa() {
  local rotulo="$1" arq="$2" estraga="$3" trecho="$4" desfaz="$5"
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$arq" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
# A migration sem um trecho, para os estados que ela mesma consertaria (o sed tem de alterar o arquivo).
sem() { sed "$1" "$MIG" > "$RODADA/mig-sem.sql"; ! cmp -s "$MIG" "$RODADA/mig-sem.sql" || { echo "HARNESS VERMELHO: sed sem efeito ($1)"; exit 1; }; }
GATILHOS_PROD="CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_eventuais FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();
  CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_estoque_valor FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();"
restaura() { P -q -f "$ANTES" >/dev/null; P -q -c "$GATILHOS_PROD" >/dev/null; P -q --single-transaction -f "$ANTERIOR" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null; }

echo "── PRE anti-deriva e PÓS (a migration recusa estado errado) ──"
recusa "PRE: corpo desconhecido" "$MIG" \
  "CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS 'BEGIN RETURN COALESCE(NEW, OLD); END'" \
  "PRE: fin_period_lock_trigger viva nao e a revisada" "SELECT 1"
restaura
recusa "POS: tabela sem a coluna de data" "$MIG" \
  "ALTER TABLE public.fin_estoque_valor RENAME COLUMN data_ref TO data_base" \
  "POS: public.fin_estoque_valor sem a coluna data_ref" \
  "ALTER TABLE public.fin_estoque_valor RENAME COLUMN data_base TO data_ref"
recusa "POS: trava desligada em outra tabela" "$MIG" \
  "ALTER TABLE public.fin_orcamento DISABLE TRIGGER trg_period_lock" \
  "POS: fin_period_lock_trigger sem trigger ativo ou com trigger desligado" \
  "ALTER TABLE public.fin_orcamento ENABLE TRIGGER trg_period_lock"
recusa "POS: authenticated executa a funcao" "$MIG" \
  "GRANT EXECUTE ON FUNCTION public.fin_period_lock_trigger() TO authenticated" \
  "POS: anon/authenticated executam fin_period_lock_trigger" \
  "REVOKE EXECUTE ON FUNCTION public.fin_period_lock_trigger() FROM authenticated"
restaura; P -q -c "$GATILHOS_PROD" >/dev/null
sem "/^CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_estoque_valor/,/EXECUTE FUNCTION/d"
recusa "POS: gatilho do estoque sem o INSERT" "$RODADA/mig-sem.sql" "SELECT 1" \
  "POS: public.fin_estoque_valor sem a trava de mes fechado no INSERT" "SELECT 1"
sem "s/'fin_categoria_dre_mapping','fin_eventos_recorrentes'\$/'fin_categoria_dre_mapping','fin_eventos_recorrentes','fin_eventos_eventuais'/"
recusa "POS: corpo diferente do provado" "$RODADA/mig-sem.sql" "SELECT 1" \
  "POS: fin_period_lock_trigger com corpo diferente do provado" "SELECT 1"
restaura

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION public.fin_period_lock_trigger/,/^END \$function\$;/p' "$MIG" > "$RODADA/orig.sql"
[ -s "$RODADA/orig.sql" ] || { echo "HARNESS VERMELHO: não achei o corpo da função na migration"; exit 1; }
GATILHOS_NOVOS="$(printf '%s' "$GATILHOS_PROD" | sed 's/BEFORE DELETE OR UPDATE/BEFORE INSERT OR DELETE OR UPDATE/g')"
GATILHO_REC_PROD="CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_recorrentes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger();"
# sabota <rótulo> <expressão sed sobre o corpo, ou -> <SQL extra que estraga, ou -> <SQL que desfaz o extra, ou -> <casos vermelhos>
sabota() {
  local rotulo="$1" expr="$2" extra="$3" desfaz="$4" devem="$5" arq="$RODADA/sab.sql"
  if [ "$expr" != "-" ]; then
    sed "$expr" "$RODADA/orig.sql" > "$arq"
    if cmp -s "$RODADA/orig.sql" "$arq"; then echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
    P -q -f "$arq" >/dev/null
  fi
  [ "$extra" = "-" ] || P -q -c "$extra" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
  [ "$desfaz" = "-" ] || P -q -c "$desfaz" >/dev/null
  P -q -f "$RODADA/orig.sql" >/dev/null
}
LISTA="'fin_categoria_dre_mapping','fin_eventos_recorrentes'\$"
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota "S1 funcao volta a liberar o INSERT de evento eventual" \
  "s/$LISTA/'fin_categoria_dre_mapping','fin_eventos_recorrentes','fin_eventos_eventuais'/" - - "$FURO_EVT"
sabota "S2 funcao volta a liberar o INSERT de valor de estoque" \
  "s/$LISTA/'fin_categoria_dre_mapping','fin_eventos_recorrentes','fin_estoque_valor'/" - - "$FURO_EST"
sabota "S3 gatilho do evento eventual sem o INSERT" - \
  "CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_eventos_eventuais FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger()" \
  "$GATILHOS_NOVOS" "$FURO_EVT"
sabota "S4 gatilho do estoque sem o INSERT" - \
  "CREATE OR REPLACE TRIGGER trg_period_lock BEFORE DELETE OR UPDATE ON public.fin_estoque_valor FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger()" \
  "$GATILHOS_NOVOS" "$FURO_EST"
sabota "S5 funcao deixa de liberar o recorrente, gatilho dele como em prod (uma camada so: nada muda)" \
  "s/$LISTA/'fin_categoria_dre_mapping'/" - - ""
sabota "S6 gatilho do recorrente ganha INSERT, funcao segue liberando (uma camada so: nada muda)" - \
  "CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_eventos_recorrentes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger()" \
  "$GATILHO_REC_PROD" ""
sabota "S7 as duas camadas: cadastrar recorrente com inicio antigo passa a ser recusado" \
  "s/$LISTA/'fin_categoria_dre_mapping'/" \
  "CREATE OR REPLACE TRIGGER trg_period_lock BEFORE INSERT OR DELETE OR UPDATE ON public.fin_eventos_recorrentes FOR EACH ROW EXECUTE FUNCTION fin_period_lock_trigger()" \
  "$GATILHO_REC_PROD" "rec_cria_com_inicio_antigo"
sabota "S8 override de qualquer usuario vale" \
  "/AND opened_by = auth.uid()/d" - - "evt_cria_ovr_de_outro_usuario est_cria_sem_usuario"
sabota "S9 override de qualquer mes vale" \
  "/AND mes = EXTRACT(MONTH FROM v_target_date)::int/d" - - "evt_cria_ovr_de_outro_mes"
sabota "S10 servidor deixa de ser isento" \
  "/IF auth.role() = 'service_role' THEN RETURN COALESCE(NEW, OLD); END IF;/d" - - "evt_cria_pelo_servidor"
sabota "S11 ultimo dia do mes fechado fica de fora" \
  "s/CONTINUE WHEN v_target_date > v_last_closed_date;/CONTINUE WHEN v_target_date >= v_last_closed_date;/" - - "evt_cria_no_ultimo_dia_fechado"

echo "── restaura a migration verdadeira e reconfere ──"
restaura
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
