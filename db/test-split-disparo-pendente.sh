#!/usr/bin/env bash
# PROVA — dividir pedido com disparo sem resposta do Omie é recusado (20261231190000_reposicao_split_recusa_disparo_pendente.sql):
#   A · antes: a brecha existe (o pai com marca, PO ou protocolo era dividido);
#   N · recusa por SQLSTATE exata e o pai fica intacto;  P · o que era dividido continua sendo, igual;
#   C · corrida disparo x divisão, nas duas ordens, com a RPC real de reivindicar;
#   S · sabotagens, uma por vez, com controle;  G · a migration recusa o que não conhece.
# Schema da prod (snapshot) e funções reais.
#
# Rodar: bash db/test-split-disparo-pendente.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-6683}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261231190000_reposicao_split_recusa_disparo_pendente.sql"
MIG_LOTE8="$M/20261222233000_seg_scanner_lote8.sql"
MIG_CLAIM="$M/20261229170000_reposicao_disparo_sem_desfecho_segura_compra.sql"
MIG_RECOMPRA="$M/20261226040000_reposicao_bloqueio_item_em_envio.sql"
TOTAL_ESPERADO=70

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-split-pend.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c fsync=off -c synchronous_commit=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null || { echo "INFRA: o Postgres não subiu"; tail -5 "$TMPD/pg.log"; exit 1; }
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
so_funcao() { # $1 arquivo | $2 função → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}
# colunas e tabelas de prod que o snapshot ainda não traz e o claim lê
P -q >/dev/null 2>&1 <<'SQL'
CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente');
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS portal_situacao_codigo text, ADD COLUMN IF NOT EXISTS portal_situacao_protocolo text,
  ADD COLUMN IF NOT EXISTS portal_situacao_em timestamptz, ADD COLUMN IF NOT EXISTS portal_divergencia_aberta_id bigint,
  ADD COLUMN IF NOT EXISTS importado_portal_em timestamptz, ADD COLUMN IF NOT EXISTS importado_portal_lido_de timestamptz,
  ADD COLUMN IF NOT EXISTS disparo_claim_ultimo_em timestamptz;
CREATE TABLE IF NOT EXISTS public.sayerlack_portal_evidencia (id bigserial PRIMARY KEY, protocolo text, situacao_codigo text, lido_de timestamptz, lido_ate timestamptz);
SQL
{ so_funcao "$MIG_LOTE8" pedido_compra_split; so_funcao "$MIG_RECOMPRA" reposicao_falha_recomprada
  so_funcao "$MIG_CLAIM" reposicao_claim_disparo; so_funcao "$MIG_CLAIM" reposicao_encerrar_disparo_sem_po; } > "$TMPD/antes.sql"
P -q -f "$TMPD/antes.sql" >/dev/null
P -q >/dev/null <<'SQL'
REVOKE ALL ON FUNCTION public.pedido_compra_split(bigint,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pedido_compra_split(bigint,integer) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) TO service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role; ALTER ROLE service_role BYPASSRLS;
SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido','id'), 1000);
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, ativo) SELECT 'OBEN','RENNER SAYERLACK S/A', (840000+g)::text, 'X'||g, true FROM generate_series(1,5) g;
SQL

# Pedido 700, aprovado, 5 itens. $1 = colunas a mais
cena() {
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, aprovado_em)
 VALUES (700,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','aprovado_aguardando_disparo','normal',50,5,'nao_aplicavel',now());
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) SELECT 700, (840000+g)::text, 1, 1, 10 FROM generate_series(1,5) g;
UPDATE public.pedido_compra_sugerido SET ${1:-num_skus=5} WHERE id=700;
SQL
}
# SQLSTATE da recusa, ou DIVIDIU. Só as marcas do desenho são capturadas; qualquer outro erro aparece inteiro.
divide() {
  P -qAt 2>&1 <<'SQL' | grep -oE 'SA0[0-9]+|DIVIDIU|VAZIO|ERROR:.*' | head -1
SET ROLE service_role;
DO $t$ DECLARE n int; BEGIN
  SELECT count(*) INTO n FROM public.pedido_compra_split(700, 2);
  RAISE WARNING '%', CASE WHEN n = 3 THEN 'DIVIDIU' WHEN n = 0 THEN 'VAZIO' ELSE 'n=' || n END;
EXCEPTION WHEN SQLSTATE 'SA009' OR SQLSTATE 'SA011' OR SQLSTATE 'SA012' OR SQLSTATE 'SA013' THEN RAISE WARNING '%', SQLSTATE;
END $t$;
SQL
}
# pai: status | itens que ficaram nele | filhos
foto() { P -Atc "SELECT (SELECT status FROM public.pedido_compra_sugerido WHERE id=700) || ' ' || (SELECT count(*) FROM public.pedido_compra_item WHERE pedido_id=700) || ' ' || (SELECT count(*) FROM public.pedido_compra_sugerido WHERE split_parent_id=700)"; }
CLAIM="disparo_claim_em=now()-interval '2 days', disparo_claim_por='dry_run@x'"
INTACTO="aprovado_aguardando_disparo 5 0"
DIVIDIDO="split_em_filhos 0 3"
# Pedido 800, mais novo, com o item 840001. $1 = dias entre o ciclo do 700 e o dele
NOVO_SQL="INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal)
 VALUES (800,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','pendente_aprovacao','normal',10,1,'nao_aplicavel');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (800,'840001',1,1,10);"
recomprado() { cena "data_ciclo=DATE '2026-12-29' - $1${2:+, $2}"; printf 'SET session_replication_role=replica;\n%s\n' "$NOVO_SQL" | P -q >/dev/null; }
lote() { P -q >/dev/null <<SQL
SET session_replication_role=replica;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, split_parent_id)
 SELECT 801, empresa, fornecedor_nome, data_ciclo, 'aprovado_aguardando_disparo', 'normal', 10, 1, 'nao_aplicavel', 700 FROM public.pedido_compra_sugerido WHERE id=700;
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (801,'840001',1,1,10);
UPDATE public.pedido_compra_sugerido SET ${1:-num_skus=1} WHERE id=801;
SQL
  P -qAtc "SELECT bloqueado || ' ' || array_to_string(pedidos_novos, ',') FROM public.reposicao_falha_recomprada(ARRAY[801])"; }
travado() { P -qAtc "SELECT bloqueado || ' ' || array_to_string(pedidos_novos, ',') FROM public.reposicao_falha_recomprada(ARRAY[700])"; }
# Disparo parado há 2 dias, e a negativa do Omie já consultada
PARADO="disparo_claim_em=now()-interval '2 days', atualizado_em=now()-interval '2 days'"
encerra() { P -qAtc "SET ROLE service_role; SELECT public.reposicao_encerrar_disparo_sem_po(700, (SELECT disparo_claim_em FROM public.pedido_compra_sugerido WHERE id=700), 'nao cadastrado')" 2>&1 | head -1; }
caso() {
  case "$1" in
    R1) recomprado 8; echo "$(travado) $(divide) $(foto)" ;;
    R2) recomprado 7; echo "$(travado) $(divide) $(foto)" ;;
    R3) recomprado 8 "$PARADO"; echo "$(encerra) $(divide) $(foto)" ;;
    R4) recomprado 0 "status='falha_envio'"; travado ;;
    R5) recomprado 0 "status_envio_portal='erro_nao_retentavel'"; travado ;;
    R6) recomprado 8 "portal_protocolo='55501'"; travado ;;
    # lote 801 do 700, dividido ANTES desta migration, com o 800 já comprado. L1 = 8 dias; L2 = 7; L3 = lote em falha, dentro da janela
    L1) recomprado 8; lote; ;;
    L2) recomprado 7; lote; ;;
    L3) recomprado 2; lote "status='falha_envio'" ;;
    C4) # quem concilia grava o protocolo sem pegar a trava dos geradores: só a linha presa segura
      cena; segura "UPDATE public.pedido_compra_sugerido SET portal_protocolo='55501' WHERE id=700;"
      divide > "$TMPD/d.out" & local q=$!; wait "$SEG"; wait "$q"; echo "$(cat "$TMPD/d.out") $(foto)" ;;
    C3) # o gerador ainda não commitou a recompra; a divisão chega no meio
      cena "data_ciclo=DATE '2026-12-21'"
      segura "SELECT pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben')); SET LOCAL session_replication_role=replica; $NOVO_SQL"
      divide > "$TMPD/d.out" & local g=$!; wait "$SEG"; wait "$g"; echo "$(cat "$TMPD/d.out") $(foto)" ;;
    E1) cena "$PARADO"; echo "$(encerra) $(divide) $(foto)" ;;
    E2) cena "$PARADO, disparo_claim_ultimo_em=now()-interval '5 minutes'"; echo "$(encerra) $(divide) $(foto)" ;;
    E3) cena "$PARADO, omie_pedido_compra_id='9001'"; echo "$(encerra) $(divide) $(foto)" ;;
    E4) cena "$PARADO, portal_protocolo='55501'"; echo "$(encerra) $(divide) $(foto)" ;;
    E5) cena "$PARADO, status_envio_portal='enviando_portal'"; echo "$(encerra) $(divide) $(foto)" ;;
    E6) cena "$PARADO, status='falha_envio'"; encerra ;;
    E7) cena "$PARADO, status='cancelado_humano'"; encerra ;;
    P1) cena; echo "$(divide) $(foto)" ;;
    P2) cena "omie_pedido_compra_id='0', omie_pedido_compra_numero='0'"; echo "$(divide) $(foto)" ;;
    P3) cena "omie_pedido_compra_id=' ', omie_pedido_compra_numero='', portal_protocolo=' '"; echo "$(divide) $(foto)" ;;
    N1) cena "$CLAIM"; echo "$(divide) $(foto)" ;;
    N2) cena "omie_pedido_compra_id='9'"; echo "$(divide) $(foto)" ;;
    N3) cena "omie_pedido_compra_numero='9'"; echo "$(divide) $(foto)" ;;
    N4) cena "portal_protocolo='P1'"; echo "$(divide) $(foto)" ;;
    N5) cena "$CLAIM, omie_pedido_compra_id='9'"; echo "$(divide) $(foto)" ;;
    N6) cena "status_envio_portal='enviando_portal'"; echo "$(divide) $(foto)" ;;
    C1) # a edge reivindica e ainda não commitou; a divisão chega no meio
      cena; segura "SELECT public.reposicao_claim_disparo(700,'x');"
      divide > "$TMPD/d.out" & local d=$!; sleep 0.4
      local esp; esp="$(esperando)"; wait "$SEG"; wait "$d"; echo "$esp $(cat "$TMPD/d.out") $(foto)" ;;
    C2) # a divisão ainda não commitou; a reivindicação chega no meio
      cena; segura "SELECT count(*) FROM public.pedido_compra_split(700, 2);"
      P -qAtc "SET ROLE service_role; SELECT public.reposicao_claim_disparo(700,'x')->>'claimed'" > "$TMPD/d.out" 2>&1 & local c=$!; sleep 0.4
      local esp2; esp2="$(esperando)"; wait "$SEG"; wait "$c"; echo "$esp2 $(cat "$TMPD/d.out") $(foto)" ;;
  esac
}
esperando() { P -Atc "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock'"; }
segura() { # $1 = SQL numa transação que fica 1 s aberta
  rm -f "$TMPD/feito"
  printf 'BEGIN;\n%s\n\\! touch %s\nSELECT pg_sleep(1);\nCOMMIT;\n' "$1" "$TMPD/feito" | P -At >"$TMPD/seg.out" 2>&1 & SEG=$!
  for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && return 0; sleep 0.1; done
  echo "INFRA: a primeira sessão não chegou"; exit 1
}
aplica() { if P -q --single-transaction -f "$1" >"$TMPD/ap.out" 2>&1; then echo APLICOU; else grep -oE '(PRE|POS-[0-9]) FALHOU' "$TMPD/ap.out" | head -1 || echo "OUTRO $(head -c 300 "$TMPD/ap.out")"; fi; }

echo "── antes: a brecha existe ──"
eq A1 "disparo sem resposta: era dividido" "$(caso N1)" "DIVIDIU $DIVIDIDO"
eq A2 "com PO no Omie: era dividido" "$(caso N2)" "DIVIDIU $DIVIDIDO"
eq A3 "com protocolo da fábrica: era dividido" "$(caso N4)" "DIVIDIU $DIVIDIDO"
eq A4 "disparo no meio da divisão: era dividido" "$(caso C1)" "1 DIVIDIU $DIVIDIDO"
eq A6 "aprovado com disparo parado não tinha saída" "$(caso E1 | cut -d" " -f1)" "f"
eq A5 "controle: sem nada, divide" "$(caso P1)" "DIVIDIU $DIVIDIDO"
echo "── a migration ──"
eq G0 "aplica, duas vezes" "$(aplica "$MIG") $(aplica "$MIG")" "APLICOU APLICOU"
eq P1 "sem disparo: divide como sempre" "$(caso P1)" "DIVIDIU $DIVIDIDO"
eq P2 "PO '0' é sem PO: divide" "$(caso P2)" "DIVIDIU $DIVIDIDO"
eq P3 "texto em branco é vazio: divide" "$(caso P3)" "DIVIDIU $DIVIDIDO"
eq N1 "disparo sem resposta: recusa, pai intacto" "$(caso N1)" "SA011 $INTACTO"
eq N2 "id do PO: recusa" "$(caso N2)" "SA012 $INTACTO"
eq N3 "número do PO: recusa" "$(caso N3)" "SA012 $INTACTO"
eq N4 "protocolo da fábrica: recusa" "$(caso N4)" "SA012 $INTACTO"
eq N5 "PO e marca: vale a compra provada" "$(caso N5)" "SA012 $INTACTO"
eq N6 "em envio no portal: a recusa antiga continua" "$(caso N6)" "SA009 $INTACTO"
eq C1 "disparo no meio: a divisão espera, vê a marca e recusa" "$(caso C1)" "1 SA011 $INTACTO"
eq C2 "divisão no meio: o disparo espera e é recusado" "$(caso C2)" "1 false $DIVIDIDO"

echo "── a saída do aprovado: o Omie negou o PO ──"
eq E1 "parado e sem prova de compra: encerra, e a divisão volta a valer" "$(caso E1)" "t DIVIDIU $DIVIDIDO"
eq E2 "houve tentativa há 5 min: não encerra" "$(caso E2)" "f SA011 $INTACTO"
eq E3 "já tem PO: não encerra" "$(caso E3)" "f SA012 $INTACTO"
eq E4 "já tem protocolo: não encerra" "$(caso E4)" "f SA012 $INTACTO"
eq E5 "portal em envio: não encerra" "$(caso E5)" "f SA011 $INTACTO"
eq E6 "falha de envio: encerra como antes" "$(caso E6)" t
eq E7 "cancelado: não encerra" "$(caso E7)" f

echo "── o aprovado parado que já foi recomprado ──"
eq R1 "8 dias antes do pedido novo: o motor não o contava, recusa" "$(caso R1)" "true 800 SA013 $INTACTO"
eq R2 "7 dias: o motor contava, o novo é complemento, divide" "$(caso R2)" "false  DIVIDIU $DIVIDIDO"
eq R3 "encerrar o disparo parado não libera a segunda compra" "$(caso R3)" "t SA013 $INTACTO"
eq R4 "falha de envio: trava como antes, em qualquer dia" "$(caso R4)" "true 800"
eq R5 "recusado pelo portal: trava como antes, em qualquer dia" "$(caso R5)" "true 800"
eq R6 "com protocolo a compra já existe: não trava" "$(caso R6)" "false "
eq L1 "lote já dividido, de pedido parado e recomprado: trava" "$(caso L1)" "true 800"
eq L2 "lote dentro da janela: o novo é complemento, não trava" "$(caso L2)" "false "
eq L3 "lote em falha, pedido do meio dentro da janela: não trava" "$(caso L3)" "false "
eq C4 "protocolo gravado no meio: a divisão espera a linha e recusa" "$(caso C4)" "SA012 $INTACTO"
eq C3 "recompra no meio: a divisão espera o gerador e recusa" "$(caso C3)" "SA013 $INTACTO"

echo "── sabotagens (uma por vez; o controle roda na mesma invocação) ──"
{ so_funcao "$MIG" pedido_compra_split; so_funcao "$MIG" reposicao_encerrar_disparo_sem_po; so_funcao "$MIG" reposicao_falha_recomprada; } > "$TMPD/ok.sql"
sabota() { # $1 nome | $2 de | $3 para | $4 caso | $5 valor furado | $6 caso controle | $7 valor do controle
  python3 - "$TMPD/ok.sql" "$TMPD/sab.sql" "$2" "$3" <<'PY' || { FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — sabotagem não casou 1x"; return 0; }
import sys
o,d,a,b=sys.argv[1:]
t=open(o,encoding='utf-8').read()
if t.count(a)!=1: sys.exit(1)
open(d,'w',encoding='utf-8').write(t.replace(a,b))
PY
  P -q -f "$TMPD/sab.sql" >/dev/null
  eq "$1" "sabotado fura" "$(caso "$4")" "$5"
  eq "$1c" "controle segue igual" "$(caso "$6")" "$7"
  P -q -f "$TMPD/ok.sql" >/dev/null
}
F="DIVIDIU $DIVIDIDO"
sabota S1 "IF v_claim_pai IS NOT NULL THEN" "IF false THEN" N1 "$F" N2 "SA012 $INTACTO"
sabota S2 "WHERE id = p_pedido_id FOR UPDATE;" "WHERE id = p_pedido_id;" C4 "$F" N1 "SA011 $INTACTO"
sabota S3 "IF v_po_pai IS NOT NULL OR v_proto_pai IS NOT NULL THEN" "IF v_proto_pai IS NOT NULL THEN" N2 "$F" N4 "SA012 $INTACTO"
sabota S4 "IF v_po_pai IS NOT NULL OR v_proto_pai IS NOT NULL THEN" "IF v_po_pai IS NOT NULL THEN" N4 "$F" N2 "SA012 $INTACTO"
sabota S5 "NULLIF(NULLIF(btrim(omie_pedido_compra_numero), ''), '0')" "NULL" N3 "$F" N2 "SA012 $INTACTO"
sabota S6 "NULLIF(NULLIF(btrim(omie_pedido_compra_id), ''), '0')" "NULLIF(btrim(omie_pedido_compra_id), '')" P2 "SA012 $INTACTO" P1 "$F"
sabota S7 "p.status IN ('falha_envio', 'aprovado_aguardando_disparo')" "p.status = 'falha_envio'" E1 "f SA011 $INTACTO" E6 t
sabota S8 "AND COALESCE(p.disparo_claim_ultimo_em, p.disparo_claim_em) < now() - interval '15 minutes'" "" E2 "t DIVIDIU $DIVIDIDO" E4 "f SA012 $INTACTO"
sabota S9 "p.status IN ('falha_envio', 'aprovado_aguardando_disparo')" "true" E7 t E2 "f SA011 $INTACTO"
sabota S10 "WHERE r.bloqueado) THEN" "WHERE false) THEN" R1 "true 800 $F" N1 "SA011 $INTACTO"
sabota S11 "f.data_ciclo < n.data_ciclo - 7" "f.data_ciclo <= n.data_ciclo - 7" R2 "true 800 SA013 $INTACTO" R1 "true 800 SA013 $INTACTO"
sabota S12 "f.data_ciclo < n.data_ciclo - 7" "false" R3 "t $F" R4 "true 800"
sabota S14 "COALESCE(f.split_parent_id, f.id)" "f.id" L1 "false " R1 "true 800 SA013 $INTACTO"
sabota S13 "PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(p.empresa)))" "PERFORM 1" C3 "$F" R1 "true 800 SA013 $INTACTO"

echo "── a migration recusa o que não conhece ──"
sed 's/^  v_filho_id      bigint;/  v_filho_id     bigint;/' "$TMPD/ok.sql" > "$TMPD/deriva.sql"; P -q -f "$TMPD/deriva.sql" >/dev/null
eq G1 "corpo vivo desconhecido aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -f "$TMPD/ok.sql" >/dev/null
P -q -c "GRANT EXECUTE ON FUNCTION public.pedido_compra_split(bigint,integer) TO anon" >/dev/null
eq G2 "aberta ao anônimo aborta" "$(aplica "$MIG")" "POS-3 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.pedido_compra_split(bigint,integer) FROM anon" >/dev/null
sed "s/p.status IN ('falha_envio', 'aprovado_aguardando_disparo')/p.status IN ('falha_envio','aprovado_aguardando_disparo')/" "$TMPD/ok.sql" > "$TMPD/deriva.sql"; P -q -f "$TMPD/deriva.sql" >/dev/null
eq G4 "RPC de encerrar desconhecida aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -f "$TMPD/ok.sql" >/dev/null
P -q -c "GRANT EXECUTE ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) TO authenticated" >/dev/null
eq G5 "encerrar aberta ao usuário aborta" "$(aplica "$MIG")" "POS-5 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint,timestamptz,text) FROM authenticated" >/dev/null
P -q -c "SET session_replication_role=replica; INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, split_parent_id) VALUES (790,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','aprovado_aguardando_disparo','normal',10,1,789), (789,'OBEN','RENNER SAYERLACK S/A',DATE '2026-12-29','split_em_filhos','normal',10,1,NULL); UPDATE public.pedido_compra_sugerido SET disparo_claim_em=now() WHERE id=789" >/dev/null
eq G6 "lote a disparar de pai com disparo pendente aborta" "$(aplica "$MIG")" "PRE FALHOU"
P -q -c "SET session_replication_role=replica; DELETE FROM public.pedido_compra_sugerido WHERE id IN (789,790)" >/dev/null
eq G3 "controle: a migration real aplica" "$(aplica "$MIG") $(caso N1)" "APLICOU SA011 $INTACTO"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO, $HARNESS_LC)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || { echo "REPROVADO"; exit 1; }
echo "SPLIT_DISPARO_PENDENTE_OK"
