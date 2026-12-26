#!/usr/bin/env bash
# PROVA PG17 — 20261226020000_ia_cota_chamador_de_sistema.sql (agente de pedido, fatia F0.3)
#   bash db/test-ia-cota-sistema.sh > /tmp/t.log 2>&1; echo "exit=$?"
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-ia-cota-sistema.sh  (sentinelas ASCII, caixa fixa)
# (NÃO pipe pra tail — engole o exit≠0.)
#
# A base é a migration REAL da cota por usuário (20260803093000), com os default privileges de prod (lidos via
# psql-ro em 2026-12-26: tabela e função novas nascem abertas a anon/authenticated). Sem eles o REVOKE não teria
# o que fechar e o C4 passaria por vacuidade.
#
# FALSIFICAÇÃO (uma camada por vez, banco novo cada, CONTROLE verde na MESMA invocação): cada sabotagem diz o
# valor VERMELHO exato que espera, não só "ficou diferente".
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$REPO_ROOT/supabase/migrations/20261226020000_ia_cota_chamador_de_sistema.sql"
BASE="$REPO_ROOT/supabase/migrations/20260803093000_ia_uso_cota.sql"
MD5_ORIGINAL_PROD="9019438fa7f23ad2ee1edf62616a3f89"  # ia_consumir_cota, psql-ro 2026-12-26
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/prova-cota-sistema.XXXXXX")"
PORT=$(( 55000 + RANDOM % 4000 ))
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 — esperado [$3], veio [$2]"; fi; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS;" >/dev/null

FN="public.ia_consumir_cota_sistema"
# shellcheck disable=SC2016  # $fn$ é o delimitador literal do corpo no arquivo, não expansão
corpo() { sed -n '/^CREATE OR REPLACE FUNCTION public\.ia_consumir_cota_sistema(/,/^\$fn\$;/p' "$1"; }

montar() {
  sql postgres -c "CREATE DATABASE $1" >/dev/null
  sql "$1" >/dev/null <<'SQL'
CREATE SCHEMA auth;
CREATE TABLE auth.users (id uuid PRIMARY KEY);
CREATE SCHEMA cron;
CREATE FUNCTION cron.schedule(text, text, text) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
CREATE FUNCTION cron.unschedule(text) RETURNS boolean LANGUAGE sql AS 'SELECT true';
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
SQL
  sql "$1" -f "$BASE" >/dev/null
}
# -1 = transação única, como o `db:aplicar`.
aplicar() { sql "$1" -1 -f "$2" 2>&1; }
# Funções de teste com limites pequenos; os reais são conferidos no A2.
semear() {
  sql "$1" -c "INSERT INTO public.ia_uso_limite (funcao, limite_hora, limite_dia) VALUES
    ('t-hora', 3, 50), ('t-dia', 5, 5), ('t-24h', 2, 2), ('t-ultimo', 1, 1), ('t-purga', 9, 9), ('t-outra', 9, 9), ('t-ambas', 2, 2), ('t-ambas-h', 2, 3)" >/dev/null
}
# Consome como service_role, o papel da edge. $1 banco · $2 chamador · $3 função
usar() { sql "$1" -c "SET ROLE service_role; SELECT concat_ws('|', permitido, motivo, usado_hora, limite_hora, usado_dia, limite_dia) FROM $FN('$2', '$3')"; }
# Só imprime OK_ESTADO se o SQL ($3) levantar EXATAMENTE a SQLSTATE $2; qualquer outra é re-lançada.
estado() { sql "$1" -c "DO \$x\$ BEGIN $3; RAISE NOTICE 'PASSOU_SEM_ERRO'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'OK_ESTADO'; END \$x\$" 2>&1 | grep -o 'OK_ESTADO\|PASSOU_SEM_ERRO\|ERROR.*' || true; }

# ── Checagens reusadas na falsificação ──────────────────────────────────────
C1() { usar "$1" cron t-inexistente; }
C2() { usar "$1" a t-hora >/dev/null; usar "$1" b t-hora >/dev/null; usar "$1" a t-hora; usar "$1" c t-hora; }
C4() {
  sql "$1" -c "SELECT concat_ws(',', has_function_privilege('public', f, 'EXECUTE'), has_function_privilege('anon', f, 'EXECUTE'),
                 has_function_privilege('authenticated', f, 'EXECUTE'), has_function_privilege('service_role', f, 'EXECUTE'))
                 FROM (SELECT '$FN(text,text)'::regprocedure::oid AS f) x"
}
# A segura a transação aberta depois de consumir o ÚNICO crédito; B entra enquanto isso. A barreira é observada
# em pg_stat_activity (A em idle-in-transaction = já consumiu), não por tempo.
C6() {
  local i=0 a b
  mkfifo "$DIR/fifo_$1"
  sql "$1" < "$DIR/fifo_$1" > "$DIR/a_$1" 2>&1 &
  local pid=$!
  exec 9> "$DIR/fifo_$1"
  echo "SET application_name = 'sessao_a'; BEGIN; SELECT 'A=' || permitido FROM $FN('a', 't-ultimo');" >&9
  until [ "$(sql "$1" -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'sessao_a' AND state = 'idle in transaction'")" = 1 ] && grep -q '^A=' "$DIR/a_$1"; do
    i=$((i+1)); [ "$i" -gt 100 ] && { echo "BARREIRA_A_NAO_CHEGOU"; exec 9>&-; return; }; sleep 0.1
  done
  sql "$1" -c "SET application_name = 'sessao_b'" -c "SELECT 'B=' || permitido FROM $FN('b', 't-ultimo')" > "$DIR/b_$1" 2>&1 &
  local pidb=$!; i=0
  # B ou espera a trava (correto) ou termina sem esperar (sabotado): as duas saídas encerram o laço.
  while kill -0 "$pidb" 2>/dev/null && [ "$(sql "$1" -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'sessao_b' AND wait_event = 'advisory'")" = 0 ]; do
    i=$((i+1)); [ "$i" -gt 100 ] && break; sleep 0.1
  done
  local esperou=nao; kill -0 "$pidb" 2>/dev/null && esperou=sim
  echo "COMMIT;" >&9; exec 9>&-
  wait "$pid" "$pidb" || true
  a="$(grep -o '^A=.*' "$DIR/a_$1" || true)"; b="$(grep -o '^B=.*' "$DIR/b_$1" || true)"
  echo "$a $b esperou=$esperou"
}

# As DUAS janelas cheias. t-ambas: 2 eventos (50 e 40 min), limite 2/2 -> a hora abre em 600 s, o dia só em 83400 s.
# t-ambas-h: 23h50, 40 e 30 min, limite 2/3 -> o dia abre em 600 s, a hora só em 1200 s. Vale sempre a maior.
C11() {
  sql "$1" -c "INSERT INTO public.ia_uso_evento_sistema (chamador, funcao, criado_em) VALUES
    ('a', 't-ambas', now() - interval '50 minutes'), ('a', 't-ambas', now() - interval '40 minutes'),
    ('a', 't-ambas-h', now() - interval '1430 minutes'), ('a', 't-ambas-h', now() - interval '40 minutes'), ('a', 't-ambas-h', now() - interval '30 minutes')" >/dev/null
  sql "$1" -c "SELECT motivo || '|' || round(libera_em_segundos / 60.0) FROM $FN('a', 't-ambas')" -c "SELECT motivo || '|' || round(libera_em_segundos / 60.0) FROM $FN('a', 't-ambas-h')"
}

VERDE_C1="f|sem_limite|0|0|0|0"
VERDE_C2="t|ok|3|3|3|50
f|hora|3|3|3|50"
VERDE_C4="f,f,f,t"
VERDE_C11="dia|1390
hora|20"
VERDE_C6="A=true B=false esperou=sim"

# ── CONTROLE ─────────────────────────────────────────────────────────────────
montar ctl
eq "A0 a cota por usuario do stub e a viva em prod" "$(sql ctl -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'ia_consumir_cota'")" "$MD5_ORIGINAL_PROD"
S="$(aplicar ctl "$MIG" || true)"
case "$S" in *ERROR*) nok "A1 apply falhou: $S";; *POS_COTA_SISTEMA_OK*) ok "A1 apply em transacao unica com o marcador da POS";; *) nok "A1 sem marcador: $S";; esac
if [ "$FAIL" -ne 0 ]; then
  # Mudou o corpo? Este é o md5 a gravar na PÓS (a migration sem a PÓS, num banco que será descartado).
  sql ctl -f <(sed '/^DO \$post\$$/,$d' "$MIG") >/dev/null 2>&1 || true
  echo "MD5_DO_CORPO=$(sql ctl -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'ia_consumir_cota_sistema'")"
  echo "TOTAL PASS=$PASS FAIL=$FAIL"; exit 1
fi
eq "A2 limites do agente" "$(sql ctl -c "SELECT string_agg(funcao || '=' || limite_hora || '/' || limite_dia, ' ' ORDER BY funcao) FROM public.ia_uso_limite WHERE funcao LIKE 'agente-%'")" \
  "agente-pedido-extracao=60/400 agente-pedido-transcricao=40/200"
semear ctl

eq "C1 funcao sem limite nega com sem_limite" "$(C1 ctl)" "$VERDE_C1"
eq "C1b a negada nao gravou evento" "$(sql ctl -c "SELECT count(*) FROM public.ia_uso_evento_sistema")" "0"
eq "C2 ate o limite permite (chamadores somados), a seguinte nega" "$(C2 ctl)" "$VERDE_C2"
eq "C2b espera dentro da hora" "$(sql ctl -c "SELECT libera_em_segundos BETWEEN 3500 AND 3600 FROM $FN('a', 't-hora')")" "t"
eq "C2c so as permitidas gravaram, com o chamador" "$(sql ctl -c "SELECT string_agg(chamador, ',' ORDER BY criado_em) FROM public.ia_uso_evento_sistema WHERE funcao = 't-hora'")" "a,b,a"
for args in "NULL, 't-hora'" "'', 't-hora'" "'  ', 't-hora'" "'cron', NULL" "'cron', ' '"; do
  eq "C3 ($args) -> 22023" "$(estado ctl 22023 "PERFORM * FROM $FN($args)")" "OK_ESTADO"
done
eq "C4 EXECUTE so de service_role" "$(C4 ctl)" "$VERDE_C4"
eq "C4b authenticated chamando -> 42501" "$(estado ctl 42501 "SET LOCAL ROLE authenticated; PERFORM * FROM $FN('a', 't-hora')")" "OK_ESTADO"
eq "C4c authenticated lendo a tabela -> 42501" "$(estado ctl 42501 "SET LOCAL ROLE authenticated; PERFORM * FROM public.ia_uso_evento_sistema")" "OK_ESTADO"
eq "C5 a cota por usuario segue recusando usuario nulo" "$(estado ctl 22023 "PERFORM * FROM public.ia_consumir_cota(NULL, 't-hora')")" "OK_ESTADO"
eq "C5b e o corpo dela nao mudou" "$(sql ctl -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'ia_consumir_cota'")" "$MD5_ORIGINAL_PROD"
eq "C6 duas sessoes no ultimo credito: so uma passa, e a outra esperou" "$(C6 ctl)" "$VERDE_C6"

# Janelas: 2 h conta no dia e não na hora; 25 h não conta em nada; o dia morde com a hora limpa.
sql ctl -c "UPDATE public.ia_uso_evento_sistema SET criado_em = now() - interval '2 hours' WHERE funcao = 't-hora'" >/dev/null
eq "C7 evento de 2 h sai da hora e fica no dia" "$(usar ctl a t-hora)" "t|ok|1|3|4|50"
sql ctl -c "INSERT INTO public.ia_uso_evento_sistema (chamador, funcao, criado_em)
  SELECT 'a', 't-dia', now() - interval '3 hours' - g * interval '1 minute' FROM generate_series(1,5) g
  UNION ALL SELECT 'a', 't-24h', now() - interval '25 hours' FROM generate_series(1,5) g" >/dev/null
eq "C8 limite do dia morde com a hora limpa" "$(usar ctl a t-dia)" "f|dia|0|5|5|5"
# A vaga abre quando a 5a mais recente (3h05) sai das 24 h: 20h55 = 75300 s.
eq "C8b espera do dia" "$(sql ctl -c "SELECT libera_em_segundos BETWEEN 75200 AND 75300 FROM $FN('a', 't-dia')")" "t"
eq "C9 evento de 25 h nao conta" "$(usar ctl a t-24h)" "t|ok|1|2|1|2"
sql ctl -c "INSERT INTO public.ia_uso_evento_sistema (chamador, funcao, criado_em) VALUES
  ('v8', 't-purga', now() - interval '8 days'), ('v6', 't-purga', now() - interval '6 days'), ('o8', 't-outra', now() - interval '8 days')" >/dev/null
usar ctl novo t-purga >/dev/null
eq "C10 consumir purga > 7 dias, so da propria funcao" "$(sql ctl -c "SELECT string_agg(chamador, ',' ORDER BY chamador) FROM public.ia_uso_evento_sistema WHERE funcao IN ('t-purga','t-outra')")" "novo,o8,v6"

eq "C11 com as duas janelas cheias vale a espera maior" "$(C11 ctl)" "$VERDE_C11"

sql ctl -c "UPDATE public.ia_uso_limite SET limite_hora = 7 WHERE funcao = 'agente-pedido-extracao'" >/dev/null
S="$(aplicar ctl "$MIG" || true)"
case "$S" in *ERROR*) nok "A3 re-apply falhou: $S";; *POS_COTA_SISTEMA_OK*) ok "A3 re-apply idempotente";; *) nok "A3 sem marcador: $S";; esac
eq "A3b re-apply nao desfaz ajuste do founder" "$(sql ctl -c "SELECT limite_hora FROM public.ia_uso_limite WHERE funcao = 'agente-pedido-extracao'")" "7"

CONTROLE_ESPERADO=27
echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$CONTROLE_ESPERADO" ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO ─────────────────────────────────────────────────────────────
# O corpo sabotado entra POR CIMA da migration aplicada, para a PÓS de md5 não mascarar a camada sob teste.
# $1 rótulo · $2 expressão perl · $3 checagem · $4 valor VERMELHO exato
falsificar() {
  local db="sab_$1" r
  perl -0pe "$2" "$MIG" > "$DIR/$db.sql"
  if cmp -s "$DIR/$db.sql" "$MIG"; then nok "$1 sabotagem nao alterou o arquivo"; return; fi
  montar "$db"; aplicar "$db" "$MIG" >/dev/null; semear "$db"
  corpo "$DIR/$db.sql" > "$DIR/$db.corpo.sql"
  sql "$db" -f "$DIR/$db.corpo.sql" >/dev/null
  r="$("$3" "$db")"
  eq "$1 $3 vermelho pelo motivo certo" "$r" "$4"
}
# shellcheck disable=SC2016
falsificar f1 's/  IF NOT FOUND THEN\n.*?END IF;\n/  IF NOT FOUND THEN v_limite_hora := 999; v_limite_dia := 999; END IF;\n/s' C1 "t|ok|1|999|1|999"
falsificar f2 's/IF v_usado_hora >= v_limite_hora/IF v_usado_hora > v_limite_hora/' C2 "t|ok|3|3|3|50
t|ok|4|3|4|50"
falsificar f3 's/  PERFORM pg_advisory_xact_lock\([^\n]*\n//' C6 "A=true B=true esperou=nao"
falsificar f4 's/   WHERE e\.funcao = p_funcao\n     AND e\.criado_em > v_agora - interval .24 hours.;/   WHERE e.funcao = p_funcao AND e.chamador = p_chamador\n     AND e.criado_em > v_agora - interval \x2724 hours\x27;/' C2 "t|ok|2|3|2|50
t|ok|1|3|1|50"

falsificar f7 's/COALESCE\(v_espera_dia, 0\) > COALESCE\(v_espera_hora, 0\)/v_espera_hora IS NULL/; s/GREATEST\(v_espera_hora, v_espera_dia\);/COALESCE(v_espera_hora, v_espera_dia);/' C11 "hora|10
hora|20"

# f5 — REVOKE sem anon: a PÓS aborta; e, sem a PÓS, o C4 enxerga sozinho.
sed 's/^\(REVOKE ALL ON FUNCTION .*\) FROM PUBLIC, anon, authenticated;/\1 FROM PUBLIC, authenticated;/' "$MIG" > "$DIR/f5.sql"
if cmp -s "$DIR/f5.sql" "$MIG"; then nok "f5 sabotagem nao alterou o arquivo"; fi
montar sab_f5
S="$(aplicar sab_f5 "$DIR/f5.sql" || true)"
case "$S" in *"POS_COTA_SISTEMA_FALHOU: EXECUTE"*) ok "f5 POS aborta com EXECUTE aberto a anon";; *) nok "f5 $S";; esac
eq "f5b rollback: nada ficou" "$(sql sab_f5 -c "SELECT to_regclass('public.ia_uso_evento_sistema') IS NULL AND to_regprocedure('$FN(text,text)') IS NULL")" "t"
sed '/^DO \$post\$$/,$d' "$DIR/f5.sql" > "$DIR/f5b.sql"
aplicar sab_f5 "$DIR/f5b.sql" >/dev/null
eq "f5c C4 vermelho pelo motivo certo" "$(C4 sab_f5)" "f,t,f,t"

# f6 — tabela homônima já existente e aberta (o IF NOT EXISTS a aceitaria) com policy: a PÓS aborta.
montar sab_f6
sql sab_f6 -c "CREATE TABLE public.ia_uso_evento_sistema (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), chamador text NOT NULL, funcao text NOT NULL, criado_em timestamptz NOT NULL DEFAULT now());
  CREATE POLICY aberta ON public.ia_uso_evento_sistema FOR SELECT USING (true)" >/dev/null
S="$(aplicar sab_f6 "$MIG" || true)"
case "$S" in *"POS_COTA_SISTEMA_FALHOU: tabela"*) ok "f6 POS aborta com policy na tabela";; *) nok "f6 $S";; esac

# f8 — tabela homônima incompatível (sem `chamador`), fechada: a PÓS de colunas aborta.
montar sab_f8
sql sab_f8 -c "CREATE TABLE public.ia_uso_evento_sistema (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), funcao text NOT NULL, criado_em timestamptz NOT NULL DEFAULT now())" >/dev/null
S="$(aplicar sab_f8 "$MIG" || true)"
case "$S" in *"POS_COTA_SISTEMA_FALHOU: colunas"*) ok "f8 POS aborta com tabela incompativel";; *) nok "f8 $S";; esac

TOTAL_ESPERADO=$((CONTROLE_ESPERADO + 10))
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] && echo "PROVA_OK"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
