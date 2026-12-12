#!/usr/bin/env bash
# PROVA PG17 — 20261212200100_analytics_ledger_telefonia_prospect.sql (Telefonia Fase 3.5, sensor do cadastrar prospect)
#     bash db/test-analytics-ledger-telefonia-prospect.sh > /tmp/t.log 2>&1; echo "exit=$?"
# (NÃO pipe pra tail — engole o exit≠0.)  Locale: LOCALE_TESTE=pt_BR.UTF-8 roda a mesma prova no outro
# locale (as sentinelas são ASCII, caixa fixa).
#
# Gêmeo de db/test-analytics-ledger-novo-pedido.sh com a cadeia avançada um elo: base do outbox →
# corpo VIVO da prod (extraído da 20261127100100, md5 b40dc0f9… = o lido via psql-ro em 2026-12-12) →
# esta. Prova que os 3 `telefonia.*` gravam, que os antigos seguem, falsifica a PRE e a PÓS e roda a
# query do portão (db/sensor-telefonia-historico.sql) sobre dados semeados.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5497}"
SLUG="analytics-ledger-telefonia"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"
export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'app_role') THEN
    CREATE TYPE public.app_role AS ENUM ('master','employee','customer');
  END IF;
END $$;
CREATE TABLE IF NOT EXISTS public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
-- O portão lê o call_log (servidor): só as colunas que a query usa.
CREATE TABLE IF NOT EXISTS public.call_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), farmer_id uuid NOT NULL, started_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS public.pedido_compra_sugerido (
  id bigserial PRIMARY KEY, status text NOT NULL, criado_em timestamptz DEFAULT now(),
  atualizado_em timestamptz DEFAULT now(), aprovado_em timestamptz, aprovado_por text,
  cancelado_em timestamptz, condicao_origem text, origem_evento_tipo text
);
CREATE OR REPLACE FUNCTION cron.schedule(p_name text, p_sched text, p_cmd text)
RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO cron.job(jobid, jobname, schedule, command, active)
  VALUES ((SELECT coalesce(max(jobid), 0) + 1 FROM cron.job), p_name, p_sched, p_cmd, true)
  RETURNING jobid;
$f$;
CREATE OR REPLACE FUNCTION cron.unschedule(p_name text)
RETURNS boolean LANGUAGE sql AS $f$ DELETE FROM cron.job WHERE jobname = p_name RETURNING true; $f$;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon;
-- Supabase dá EXECUTE a PUBLIC por padrão: reproduz para o REVOKE ter trabalho real.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

echo "═══ setup pronto (PG17 :$PORT) ═══"

M_BASE="$REPO_ROOT/supabase/migrations/20260825214545_analytics_outbox.sql"
M_PRED="$REPO_ROOT/supabase/migrations/20261212091524_analytics_ledger_telefonia_historico.sql"
MIG="$REPO_ROOT/supabase/migrations/20261212200100_analytics_ledger_telefonia_prospect.sql"
SENSOR="${SENSOR_TESTE:-$REPO_ROOT/db/sensor-telefonia-historico.sql}"  # override só p/ falsificar a query
MD5_ESTE="d9063e96f8403cffe2f048afe8c08346"
MD5_PRED="bb41c6749d9b0a52eb3c41d5fd62e323"

P -q -f "$M_BASE"
# Predecessor = o corpo VIVO de prod (o pg_get_functiondef medido é idêntico a este trecho).
PRED=$(mktemp)
# shellcheck disable=SC2016  # o $ é literal do SQL ($function$), não expansão
sed -n '/^CREATE OR REPLACE FUNCTION public.analytics_ledger_registrar/,/^\$function\$;/p' "$M_PRED" > "$PRED"
P -q -f "$PRED"; rm -f "$PRED"
P -q -c "GRANT EXECUTE ON FUNCTION public.analytics_ledger_registrar(text,text,jsonb) TO anon;"  # o REVOKE tem de tirar
eq "A0 predecessor local = md5 da prod" "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='analytics_ledger_registrar'")" "$MD5_PRED"
P -q -1 -f "$MIG"
eq "A1 corpo novo = md5 declarado na migration" "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='analytics_ledger_registrar'")" "$MD5_ESTE"
P -q -1 -f "$MIG"
ok "A2 migration aplica 2x sem erro (a PRE aceita este)"


UID_A='11111111-1111-1111-1111-111111111111'   # master (founder testando)
UID_B='22222222-2222-2222-2222-222222222222'   # employee (vendedora do piloto)
R1='aaaaaaaa-0000-0000-0000-000000000001'
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$UID_A'), ('$UID_B') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles(user_id, role) VALUES ('$UID_A','master'), ('$UID_B','employee');
SQL

reg() { # $1 uid  $2 evento  $3 chave  $4 props
  Pq -c "SET test.uid='$1'; SET test.role='authenticated'; SELECT public.analytics_ledger_registrar('$2','$3','$4'::jsonb); SELECT count(*) FROM public.analytics_outbox WHERE evento='$2' AND user_id='$1';" | tail -1
}
linha() { printf '%s\n' "$1" | grep -qxF "$2"; }  # linha EXATA

echo "── query do portão sem dado: ausente ≠ zero ──"
OUT0=$(P -tA -F'|' -f "$SENSOR" 2>&1)
if linha "$OUT0" "portao|0|0|0|0|sem dado"; then ok "D0a janela vazia = 'sem dado' (não 'segura')"; else bad "D0a janela vazia virou outra coisa — [$OUT0]"; fi
if linha "$OUT0" "ledger|telefonia.cliente_associado|0|0"; then ok "D0b evento sem linha aparece com 0 (LEFT JOIN, não some)"; else bad "D0b evento sumiu"; fi
if linha "$OUT0" "FIM_SENSOR_TELEFONIA_OK"; then ok "D0c terminou (marcador)"; else bad "D0c sem marcador"; fi

echo "── asserts: os 3 telefonia.* gravam, os antigos seguem ──"
eq "B1 historico_servido" "$(reg $UID_B telefonia.historico_servido recentes '{"aba":"recentes","linhas":3}')" "1"
eq "B2 cliente_associado" "$(reg $UID_B telefonia.cliente_associado $R1 '{"linhas":2}')" "1"
eq "B3 religar_clicado"   "$(reg $UID_B telefonia.religar_clicado $R1 '{"direcao":"outbound","identificado":true}')" "1"
eq "B4 dedup: mesma aba no mesmo dia = 1" "$(reg $UID_B telefonia.historico_servido recentes '{"aba":"recentes","linhas":4}')" "1"
eq "B5 outra aba conta" "$(reg $UID_B telefonia.historico_servido feitas '{"aba":"feitas","linhas":1}')" "2"
eq "B6 prospect_cadastrado (3.5)" "$(reg $UID_B telefonia.prospect_cadastrado $R1 '{"novo":true,"linhas":2}')" "1"
OUTP=$(P -tA -F'|' -f "$SENSOR" 2>&1)
if linha "$OUTP" "prospect|sem dado|1"; then ok "D3 denominador sem leitura com a prop = 'sem dado' (não 0)"; else bad "D3 [$OUTP]"; fi
reg $UID_B telefonia.historico_servido perdidas '{"aba":"perdidas","linhas":5,"elegiveis_prospect":3}' >/dev/null
OUTP=$(P -tA -F'|' -f "$SENSOR" 2>&1)
if linha "$OUTP" "prospect|3|1"; then ok "D4 denominador soma elegiveis_prospect; 1 cadastro"; else bad "D4 [$OUTP]"; fi
if linha "$OUTP" "ledger|telefonia.prospect_cadastrado|1|1"; then ok "D5 prospect_cadastrado na contagem do ledger"; else bad "D5 [$OUTP]"; fi
eq "B6 novo_pedido.rascunho_descartado segue gravando" "$(reg $UID_A novo_pedido.rascunho_descartado j1:1 '{"itens":1}')" "1"
eq "B7 rota_servida segue gravando" "$(reg $UID_A navegacao.rota_servida /telefonia '{"rota":"/telefonia"}')" "1"

R=$(P -tA 2>&1 <<SQL
SET test.uid='$UID_A';
DO \$t\$ BEGIN
  PERFORM public.analytics_ledger_registrar('telefonia.qualquer_coisa','k','{}'::jsonb);
  RAISE NOTICE 'SENT_ALLOW_FURADO';
EXCEPTION
  WHEN invalid_parameter_value THEN RAISE NOTICE 'SENT_ALLOW_OK';
  WHEN OTHERS THEN RAISE;
END \$t\$;
SQL
)
case "$R" in *SENT_ALLOW_OK*) ok "B8 evento fora da allowlist rejeitado (22023)";; *) bad "B8 allowlist NAO barrou — [$R]";; esac

V=$(Pq -c "SELECT has_function_privilege('anon', to_regprocedure('public.analytics_ledger_registrar(text,text,jsonb)'), 'EXECUTE')::text || ',' || has_function_privilege('public', to_regprocedure('public.analytics_ledger_registrar(text,text,jsonb)'), 'EXECUTE')::text || ',' || has_function_privilege('authenticated', to_regprocedure('public.analytics_ledger_registrar(text,text,jsonb)'), 'EXECUTE')::text;")
eq "B9 ACL: anon e PUBLIC sem EXECUTE, authenticated com" "$V" "false,false,true"

echo "── query do portão sobre dados semeados ──"
# 9 ligações em 14 dias (3 dias distintos) + 1 de 20 dias atrás (fora da janela) → segura.
P -q <<SQL
INSERT INTO public.call_log(farmer_id, started_at)
SELECT '$UID_B', now() - (g % 3) * interval '1 day' - interval '1 hour' FROM generate_series(1, 9) g;
INSERT INTO public.call_log(farmer_id, started_at) VALUES ('$UID_B', now() - interval '20 days');
SQL
OUT=$(P -tA -F'|' -f "$SENSOR" 2>&1)
printf '    %s\n' "${OUT//$'\n'/$'\n'    }"
if linha "$OUT" "portao|9|1|3|1|segura"; then ok "D1 9 ligações (a de 20 dias fica fora): segura"; else bad "D1 portão com 9 errado"; fi
if linha "$OUT" "ledger|telefonia.historico_servido|1|3"; then ok "D2 historico_servido: 1 titular, 3 eventos (dedup; o 3º é o do D4)"; else bad "D2 contagem do ledger errada"; fi
P -q -c "INSERT INTO public.call_log(farmer_id, started_at) VALUES ('$UID_B', now() - interval '2 hours');"
OUT=$(P -tA -F'|' -f "$SENSOR" 2>&1)
if linha "$OUT" "portao|10|1|3|1|abre fase 4"; then ok "D3 a 10ª ligação + histórico servido = abre fase 4 (fronteira >=10)"; else bad "D3 fronteira do portão errada — [$OUT]"; fi
P -q -c "DELETE FROM public.analytics_outbox WHERE evento='telefonia.historico_servido';"
OUT=$(P -tA -F'|' -f "$SENSOR" 2>&1)
if linha "$OUT" "portao|10|1|3|0|segura"; then ok "D4 10 ligações SEM histórico servido = segura (as duas pernas)"; else bad "D4 portão abriu sem uso do histórico"; fi
case "$OUT" in *"FIM_SENSOR_TELEFONIA_OK"*) ok "D5 a query terminou (marcador positivo)";; *) bad "D5 query sem marcador de fim";; esac

echo "── falsificação: PRE e PÓS têm de abortar a migration sabotada ──"
FALSIF_OK=0; FALSIF_MUDO=0
fals() { # $1 descrição, $2 arquivo sabotado, $3 sentinela esperada
  if R=$(P -q -1 -f "$2" 2>&1); then FALSIF_MUDO=$((FALSIF_MUDO+1)); echo "  ❌ MUDA: $1 aplicou sem erro"
  else case "$R" in *"$3"*) FALSIF_OK=$((FALSIF_OK+1)); echo "  ✅ detectada: $1";;
                     *) FALSIF_MUDO=$((FALSIF_MUDO+1)); echo "  ❌ falhou por OUTRO motivo: $1 — [$R]";; esac
  fi
}
md5_do() { python3 -c "import sys,hashlib;s=open(sys.argv[1]).read();i=s.index('AS \$function\$')+len('AS \$function\$');j=s.index('\$function\$;',i);print(hashlib.md5(s[i:j].encode()).hexdigest())" "$1"; }

# Só a linha do CORPO (22 espaços de recuo); a do array da PÓS tem 30 e fica intacta.
SAB_CORPO="s/'telefonia.religar_clicado',\n {22}'telefonia.prospect_cadastrado'\) THEN/'telefonia.religar_clicado') THEN/"
# S1: allowlist sem prospect_cadastrado; PRE/PÓS-md5 intactas → a PÓS por md5 barra.
SAB1=$(mktemp); perl -0pe "$SAB_CORPO" "$MIG" > "$SAB1"
cmp -s "$MIG" "$SAB1" && { echo "  ❌ sabotagem 1 nao aplicou"; FALSIF_MUDO=$((FALSIF_MUDO+1)); }
fals "allowlist SEM prospect_cadastrado (PÓS por md5)" "$SAB1" "corpo vivo nao e o desta migration"
# S2: mesma sabotagem com o md5 atualizado — sobra a checagem por evento.
SAB2=$(mktemp); cp "$SAB1" "$SAB2"
M2=$(md5_do "$SAB2"); sed -i.bak "s/$MD5_ESTE/$M2/g; s/'$MD5_PRED', '$M2'/'$MD5_ESTE', '$M2'/" "$SAB2"
fals "allowlist SEM prospect_cadastrado (por evento)" "$SAB2" "allowlist sem telefonia.prospect_cadastrado"
# S3: recriação que ESQUECE um evento ANTIGO (banco.extrato_conferido), md5 atualizado.
SAB3=$(mktemp); perl -0pe "s/'banco.extrato_importado', 'banco.extrato_conferido',\n/'banco.extrato_importado',\n/" "$MIG" > "$SAB3"
cmp -s "$MIG" "$SAB3" && { echo "  ❌ sabotagem 3 nao aplicou"; FALSIF_MUDO=$((FALSIF_MUDO+1)); }
M3=$(md5_do "$SAB3"); sed -i.bak "s/$MD5_ESTE/$M3/g; s/'$MD5_PRED', '$M3'/'$MD5_ESTE', '$M3'/" "$SAB3"
fals "recriação que ESQUECE banco.extrato_conferido" "$SAB3" "allowlist sem banco.extrato_conferido"
# S4: o REVOKE de anon some → a PÓS de ACL barra.
P -q -c "GRANT EXECUTE ON FUNCTION public.analytics_ledger_registrar(text,text,jsonb) TO anon;"
SAB4=$(mktemp); grep -v "FROM anon;" "$MIG" > "$SAB4"
cmp -s "$MIG" "$SAB4" && { echo "  ❌ sabotagem 4 nao aplicou"; FALSIF_MUDO=$((FALSIF_MUDO+1)); }
fals "sem o REVOKE de anon" "$SAB4" "anon executa o ledger"
rm -f "$SAB1" "$SAB2" "$SAB2.bak" "$SAB3" "$SAB3.bak" "$SAB4"

# Controle (MESMA invocação): a função boa sobreviveu às migrations abortadas.
P -q -1 -f "$MIG"
eq "C1 após as sabotagens, religar_clicado ainda grava" "$(reg $UID_A telefonia.religar_clicado $R1 '{"direcao":"inbound","identificado":false}')" "1"
eq "C2 após as sabotagens, md5 = este" "$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE proname='analytics_ledger_registrar'")" "$MD5_ESTE"

# S5 (a PRE): outra sessão mudou a função depois do pré-voo → ABORTA em vez de apagar a mudança alheia.
P -q -c "CREATE OR REPLACE FUNCTION public.analytics_ledger_registrar(p_evento text, p_chave text, p_props jsonb DEFAULT '{}'::jsonb) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS \$x\$ BEGIN PERFORM 1; /* outra sessao */ END; \$x\$;"
fals "corpo vivo alheio (deriva) — a PRE barra" "$MIG" "PRE FALHOU"
case "$(Pq -c "SELECT prosrc FROM pg_proc WHERE proname='analytics_ledger_registrar'")" in
  *"outra sessao"*) ok "C3 a mudança alheia sobreviveu";;
  *) bad "C3 a migration apagou a mudança alheia";;
esac

echo "  falsificação: $FALSIF_OK detectadas / $FALSIF_MUDO mudas"
[ "$FALSIF_MUDO" = "0" ] && [ "$FALSIF_OK" = "5" ] || FAIL=$((FAIL+1))

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
