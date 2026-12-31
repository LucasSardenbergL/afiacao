#!/usr/bin/env bash
# PROVA — as duas saídas da trava da falha recomprada (20261224235500_reposicao_falha_recomprada_saidas.sql):
#   E · disparo sem desfecho + recomprado + Omie nega o PO: a pendência é encerrada e só então o cancelamento passa;
#   R · o retry da Sayerlack pula o recomprado em vez de deixá-lo segurar a fila.
# Schema da prod (snapshot) com os triggers ligados e o cancelamento pela RPC real; por fim sabotagens, uma por vez, com controle.
#
# Rodar: bash db/test-falha-recomprada-saidas.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5674}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG_V1="$REPO_ROOT/supabase/migrations/20261224190000_reposicao_falha_recomprada.sql"
MIG_V2="$REPO_ROOT/supabase/migrations/20261224230000_reposicao_falha_recomprada_codigo_substituido.sql"
MIG_V3="$REPO_ROOT/supabase/migrations/20261224233000_reposicao_falha_recomprada_disparo_sem_desfecho.sql"
MIG="$REPO_ROOT/supabase/migrations/20261224235500_reposicao_falha_recomprada_saidas.sql"
TOTAL_ESPERADO=32

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-saidas.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d postgres -q -c "ALTER DATABASE prove SET lc_messages='$HARNESS_LC';"
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
PASS=0; FAIL=0
eq() {
  if [ "$3" = "$4" ]; then PASS=$((PASS+1)); echo "  ✅ $1 OK — $2"
  else FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — $2: esperado [$4], veio [$(printf '%s' "$3" | tr '\n' ' ' | head -c 300)]"; fi
}

sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$TMPD/snap.sql" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
P -q >/dev/null <<'SQL'
CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente', UNIQUE (empresa, sku_codigo_antigo, status));
CREATE SCHEMA IF NOT EXISTS net; CREATE SCHEMA IF NOT EXISTS vault;
CREATE TABLE IF NOT EXISTS vault.decrypted_secrets (name text, decrypted_secret text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
SQL
# ACL da prod (o snapshot não traz grants; service_role fura a RLS)
P -q -c "REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated; GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role; ALTER ROLE service_role BYPASSRLS;"
aplica_so() { P -q --single-transaction -f "$1" >/dev/null; }
aplica_so "$MIG_V1"; aplica_so "$MIG_V2"; aplica_so "$MIG_V3"

# ── leituras: tudo numa transação que volta atrás; o erro vira o VALOR lido ──
Ler() { local a=() s; for s in "$@"; do a+=(-c "$s"); done
  PGOPTIONS="-c client_min_messages=warning" P -tAq -v VERBOSITY=terse -c BEGIN "${a[@]}" -c ROLLBACK 2>&1 || true; }
R="SET LOCAL session_replication_role = replica"; O="SET LOCAL session_replication_role = origin"
# PED <id> <status> <sku> <há quanto tempo> [col=valor, ...]: id, criação e última gravação sob controle
PED() { printf "INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, criado_em, atualizado_em, aprovado_em) VALUES (%s, 'OBEN', 'RENNER SAYERLACK S/A', current_date, '%s', 'normal', now() - interval '%s', now() - interval '%s', now() - interval '%s'); INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha) VALUES (%s, '%s', 5, 5, 50, 250)" "$1" "$2" "$4" "$4" "$4" "$1" "$3"; [ -z "${5:-}" ] || printf "; UPDATE public.pedido_compra_sugerido SET %s WHERE id = %s" "$5" "$1"; }
CL() { printf "disparo_claim_em = now() - interval '%s', disparo_claim_por = 'producao@x'" "$1"; }
ENC() { printf "SELECT public.reposicao_encerrar_disparo_sem_po(100, (SELECT disparo_claim_em FROM public.pedido_compra_sugerido WHERE id = 100)%s, 'Pedido nao cadastrado para o Codigo de Integracao [AFI-100]')" "${1:-}"; }
CANCELA="SELECT public.cancelar_pedido_sugerido(100, 'u', 'j')->>'status'"
ESTADO="SELECT status || '|' || (disparo_claim_em IS NULL) || '|' || (disparo_claim_por IS NULL) FROM public.pedido_compra_sugerido WHERE id = 100"
# encerra <mais nada> com o antigo e o novo dados
encerra() { Ler "$R" "$1" "$2" "$O" "$(ENC)" "$ESTADO" | tr '\n' ' ' | sed 's/ $//'; }
VELHO="$(PED 100 falha_envio A '2 days' "$(CL '2 days')")"; NOVO="$(PED 200 pendente_aprovacao A '1 hour')"
GRAVADA="$(PED 100 falha_envio A '2 days' "$(CL '2 days'), atualizado_em = now() - interval '5 minutes'")"
RECENTE="$(PED 100 falha_envio A '2 days' "$(CL '5 minutes')")"; NASCIDO="$(PED 200 pendente_aprovacao A '5 minutes')"
outra() { Ler "$R" "$VELHO" "$NOVO" "$O" "$(ENC " - interval '1 second'")" "$ESTADO" | tr '\n' ' ' | sed 's/ $//'; }
FICA="f falha_envio|false|false"; SAI="t falha_envio|true|true"
RETRY="SELECT coalesce(public.sayerlack_retry_orfaos()->>'disparado', 'ninguem')"
PORTAL="status_envio_portal = 'pendente_envio_portal'"
fila() { Ler "$R" "$@" "$O" "$RETRY"; }
A1="$(PED 100 falha_envio A '2 days' "$PORTAL")"; B1="$(PED 150 falha_envio B '1 day' "$PORTAL")"

echo "── antes"
eq A1 "o cancelamento é vetado enquanto o disparo está sem desfecho" "$(Ler "$R" "$VELHO" "$NOVO" "$O" "$CANCELA" | grep -c 'CANCEL-COM-DISPARO-PENDENTE')" 1
eq A2 "ANTES: o recomprado é o escolhido e o #150 nunca sai" "$(fila "$A1" "$B1" "$NOVO")" 100
aplica_so "$MIG"

echo "── E · encerrar a pendência"
eq E1 "recomprado, Omie negou, tudo parado há mais de 15 min: encerra e só mexe no disparo" "$(encerra "$VELHO" "$NOVO")" "$SAI"
eq E2 "e o cancelamento passa pela RPC real, com os triggers" "$(Ler "$R" "$VELHO" "$NOVO" "$O" "$(ENC)" "$CANCELA" "$ESTADO" | tr '\n' ' ')" "t ok cancelado_humano|true|true "
eq E3 "sem pedido mais novo: a recuperação é reenviar, não encerra" "$(encerra "$VELHO" "SELECT 1 WHERE false")" "$FICA"
eq E4 "o pedido novo nasceu há 5 min: pode haver execução anterior a ele" "$(encerra "$VELHO" "$NASCIDO")" "$FICA"
eq E5 "a falha foi gravada há 5 min: pode haver outra execução em voo" "$(encerra "$GRAVADA" "$NOVO")" "$FICA"
eq E6 "o disparo começou há 5 min" "$(encerra "$RECENTE" "$NOVO")" "$FICA"
eq E7 "a pendência consultada não é a que está aberta" "$(outra)" "$FICA"
eq E8 "com PO registrado" "$(encerra "$(PED 100 falha_envio A '2 days' "$(CL '2 days'), omie_pedido_compra_id = '9'")" "$NOVO")" "$FICA"
eq E9 "com protocolo do portal" "$(encerra "$(PED 100 falha_envio A '2 days' "$(CL '2 days'), portal_protocolo = 'PR9'")" "$NOVO")" "$FICA"
eq E10 "com o portal em curso" "$(encerra "$(PED 100 falha_envio A '2 days' "$(CL '2 days'), status_envio_portal = 'enviando_portal'")" "$NOVO")" "$FICA"
eq E11 "pedido aprovado, ainda em disparo" "$(encerra "$(PED 100 aprovado_aguardando_disparo A '2 days' "$(CL '2 days')")" "$NOVO")" "f aprovado_aguardando_disparo|false|false"
eq E12 "sem a negativa do Omie: recusa" "$(Ler "$R" "$VELHO" "$NOVO" "$O" "SELECT public.reposicao_encerrar_disparo_sem_po(100, now(), '  ')" | grep -c 'falta a negativa')" 1
eq E13 "a trilha guarda a negativa, quem abriu e o que já havia" "$(Ler "$R" "$(PED 100 falha_envio A '2 days' "$(CL '2 days'), resposta_canal = '{\"erro\":\"x\"}'")" "$NOVO" "$O" "$(ENC)" "SELECT (resposta_canal->>'erro') || '|' || (resposta_canal->'disparo_encerrado_sem_po'->>'por') || '|' || (resposta_canal->'disparo_encerrado_sem_po'->>'fault' LIKE '%[AFI-100]') || '|' || (resposta_canal->'disparo_encerrado_sem_po'->>'pendente_desde' IS NOT NULL) FROM public.pedido_compra_sugerido WHERE id = 100" | tail -1)" "x|producao@x|true|true"
eq E14 "logado não executa" "$(PGOPTIONS="" P -tAq -v VERBOSITY=sqlstate -c BEGIN -c "SET LOCAL ROLE authenticated" -c "SELECT public.reposicao_encerrar_disparo_sem_po(1, '2025-01-01Z', 'x')" 2>&1 | grep -c ' 42501$' || true)" 1
eq E15 "service_role encerra (é como a edge chama)" "$(Ler "$R" "$VELHO" "$NOVO" "$O" "SET LOCAL ROLE service_role" "$(ENC)" | tail -1)" t

echo "── R · fila do retry"
eq R1 "DEPOIS: pula o recomprado e atende o próximo" "$(fila "$A1" "$B1" "$NOVO")" 150
eq R2 "o que não foi recomprado segue sendo o mais antigo" "$(fila "$A1" "$B1")" 100
eq R3 "só o recomprado na fila: ninguém" "$(fila "$A1" "$NOVO")" ninguem
eq R4 "o pedido novo foi cancelado: volta para a fila" "$(fila "$A1" "$B1" "$(PED 200 cancelado_humano A '1 hour')")" 100
eq R5 "aprovado, mesmo com pedido mais novo: segue na fila" "$(fila "$(PED 100 aprovado_aguardando_disparo A '2 days' "$PORTAL")" "$NOVO")" 100

echo "── sabotagens"
# só as funções: a PRE e a POS barrariam a sabotagem antes de ela ser medida
sabota() {   # <id> <texto> <novo> <comando> <resultado errado> — com o controle na mesma invocação
  python3 - "$MIG" "$TMPD/sab.sql" "$2" "$3" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
s = re.sub(r"DO \$(pre|post)\$.*?\$\1\$;", "", s, flags=re.S)
assert s.count(sys.argv[3]) == 1, "sabotagem nao casou 1x: " + sys.argv[3]
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(sys.argv[3], sys.argv[4]))
PY
  local ctl; ctl="$(encerra "$VELHO" "$NOVO")/$(fila "$A1" "$B1")"
  aplica_so "$TMPD/sab.sql"
  eq "$1" "sabotado: ${2:0:70}" "$(eval "$4")/$ctl" "$5/$SAI/100"
  aplica_restaura
}
aplica_restaura() { python3 -c "
import re,sys; s=open(sys.argv[1],encoding='utf-8').read(); open(sys.argv[2],'w',encoding='utf-8').write(re.sub(r'DO \\\$pre\\\$.*?\\\$pre\\\$;','',s,flags=re.S))" "$MIG" "$TMPD/rest.sql"; aplica_so "$TMPD/rest.sql"; }
# shellcheck disable=SC2016  # o comando é TEXTO: expande no eval, depois de sabotar
{
sabota S1 "     AND p.atualizado_em < now() - interval '15 minutes'" "" 'encerra "$GRAVADA" "$NOVO"' "$SAI"
sabota S2 "     AND p.disparo_claim_em < now() - interval '15 minutes'" "" 'encerra "$RECENTE" "$NOVO"' "$SAI"
sabota S3 " AND n.criado_em < now() - interval '15 minutes'" "" 'encerra "$VELHO" "$NASCIDO"' "$SAI"
sabota S4 "p.disparo_claim_em = p_pendente_desde" "p.disparo_claim_em IS NOT NULL" outra "$SAI"
sabota S5 "    AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[pedido_compra_sugerido.id]) r WHERE r.bloqueado)" "" 'fila "$A1" "$B1" "$NOVO"' 100
}
post() { sed "$1" "$MIG" > "$TMPD/post.sql"; if cmp -s "$MIG" "$TMPD/post.sql"; then echo "sed nao casou"; return; fi
  P -q --single-transaction -f "$TMPD/post.sql" 2>&1 | grep -c "$2" || true; }
eq P1 "postcondição: aberta ao logado" "$(P -q -c "GRANT EXECUTE ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) TO authenticated"; post 's/ FROM PUBLIC, anon, authenticated;/ FROM anon;/' 'POS: reposicao_encerrar_disparo_sem_po e so do service_role')" 1
eq P2 "postcondição: sem o salto do recomprado" "$(post '/AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada/d' 'POS: sayerlack_retry_orfaos nao e')" 1
eq P3 "pré-condição: retry vivo que não é o revisado" "$(P -q -c "CREATE OR REPLACE FUNCTION public.sayerlack_retry_orfaos() RETURNS jsonb LANGUAGE sql SECURITY DEFINER AS 'SELECT NULL::jsonb'"; P -q --single-transaction -f "$MIG" 2>&1 | grep -c 'PRE: sayerlack_retry_orfaos viva' || true)" 1
aplica_restaura; aplica_so "$MIG"
eq Z1 "reaplicada: encerra" "$(encerra "$VELHO" "$NOVO")" "$SAI"
eq Z2 "reaplicada: pula o recomprado" "$(fila "$A1" "$B1" "$NOVO")" 150

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$TOTAL_ESPERADO" ]; then echo "PROVA VERMELHA"; exit 1; fi
echo "PROVA VERDE"
