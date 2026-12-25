#!/usr/bin/env bash
# PROVA — a recompra que nascia ENQUANTO o robô digita no portal da Sayerlack
# (20261226000000_reposicao_portal_em_envio_conta_a_caminho.sql):
#   M · motor: 'falha_envio' em 'enviando_portal' conta como a caminho; os outros casos de falha seguem como antes;
#   R · reservas (claim_ids e lote): recusam o pedido já recomprado e seguem aceitando o resto;
#   C · duas sessões ao mesmo tempo, nas duas ordens: nunca sai envio E recompra do mesmo item.
# Schema da prod (snapshot), triggers ligados, motor e reservas reais; por fim sabotagens, uma por vez, com controle.
#
# Rodar: bash db/test-portal-em-envio-recompra.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5681}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
M="$REPO_ROOT/supabase/migrations"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
MIG="$M/20261226000000_reposicao_portal_em_envio_conta_a_caminho.sql"
MIG_MOTOR_ANTES="$M/20261225220000_reposicao_motor_conta_nota_a_caminho.sql"
MIG_RESERVA_ANTES="$M/20260906170000_reposicao_selo_aprovacao_m1_expandir.sql"
TOTAL_ESPERADO=47

# shellcheck disable=SC1091  # helper versionado ao lado
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-emenvio.XXXXXX")"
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
REVOKE ALL ON FUNCTION public.sayerlack_retry_orfaos() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.envio_portal_claim_ids(bigint[]), public.envio_portal_lock_candidatos(integer) FROM PUBLIC, anon, authenticated;
SQL
aplica_so() { P -q --single-transaction -f "$1" >/dev/null; }
for f in 20261224190000_reposicao_falha_recomprada 20261224230000_reposicao_falha_recomprada_codigo_substituido \
         20261224233000_reposicao_falha_recomprada_disparo_sem_desfecho 20261224235500_reposicao_falha_recomprada_saidas; do aplica_so "$M/$f.sql"; done
# Os predecessores vivos em prod (a PRE da migration confere o md5 dos três).
so_funcao() { # $1 arquivo | $2 função → o último CREATE OR REPLACE dela
  python3 - "$1" "$2" <<'PY'
import re,sys
t=open(sys.argv[1],encoding='utf-8').read()
m=re.findall(r'(?ms)^CREATE OR REPLACE FUNCTION public\.'+sys.argv[2]+r'\(.*?\n\$(?:function|\w*)\$;$',t)
if not m: sys.exit('INFRA: CREATE ausente: '+sys.argv[2])
print(m[-1])
PY
}
antes() { # o banco como está em prod antes desta migration
  { so_funcao "$MIG_RESERVA_ANTES" envio_portal_claim_ids; so_funcao "$MIG_RESERVA_ANTES" envio_portal_lock_candidatos
    sed -n '/^ALTER TABLE public.sku_embalagem_equivalencia/,$p' "$MIG_MOTOR_ANTES"; } > "$TMPD/antes.sql"   # sem a TRAVA e a PRE
  P -q -f "$TMPD/antes.sql" >/dev/null
}
antes

P -q >/dev/null <<'SQL'
SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido','id'), 1000);   -- pedido novo tem id maior, como em prod
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido) VALUES ('OBEN','RENNER SAYERLACK S/A',interval '10 hours');
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto) VALUES (810001,'P1','oben','VERNIZ','Vernizes',true,'00');
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo, habilitado_reposicao_automatica, tipo_reposicao)
 VALUES ('OBEN',810001,'VERNIZ','RENNER SAYERLACK S/A',10,14,true,'automatica');
INSERT INTO public.sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
 VALUES ('OBEN','810001',0,0,'ListarPosEstoque',now());
SQL
# Um pedido 700 de 14 un. do mesmo SKU, no estado pedido; nada mais na mesa.
cena() { # $1 status | $2 status do portal | $3 nº no Omie ('' = sem)
  P -q >/dev/null <<SQL
SET session_replication_role=replica;
DELETE FROM public.pedido_compra_item; DELETE FROM public.pedido_compra_sugerido;
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus, status_envio_portal, omie_pedido_compra_numero, portal_tentativas, aprovado_em)
 VALUES (700,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE-1,'$1','normal',140,1,'$2',NULLIF('$3',''),0,now()-interval '1 day');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (700,'810001',14,14,10);
SQL
}
MOTOR="SELECT 1 FROM public.gerar_pedidos_sugeridos_ciclo('OBEN', CURRENT_DATE);"
CLAIM="SELECT COALESCE(string_agg(id::text,','),'nenhum') FROM public.envio_portal_claim_ids(ARRAY[700]::bigint[]);"
LOTE="SELECT COALESCE(string_agg(id::text,','),'nenhum') FROM public.envio_portal_lock_candidatos(5);"
novos() { P -Atc "SELECT COALESCE(sum(i.qtde_final),0)::int FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido s ON s.id=i.pedido_id WHERE s.id<>700 AND s.status NOT LIKE 'cancelado%';"; }
estado() { P -Atc "SELECT status_envio_portal FROM public.pedido_compra_sugerido WHERE id=700;"; }
motor() { P -Atc "$MOTOR" >/dev/null 2>"$TMPD/motor.err" || { echo "ERRO $(head -c 200 "$TMPD/motor.err")"; return 0; }; novos; }
recomprado() { cena falha_envio "$1" ''; P -Atc "$MOTOR" >/dev/null; } # o motor recompra o item da falha
# Duas sessões: a 1ª faz, segura a transação e commita; a 2ª só começa depois de a 1ª ter feito.
dupla() { # $1 SQL da 1ª | $2 SQL da 2ª | $3 segundos que a 1ª segura
  local pid; rm -f "$TMPD/feito"
  { printf 'BEGIN;\n%s\n\\! touch %s\nSELECT pg_sleep(%s);\nCOMMIT;\n' "$1" "$TMPD/feito" "$3"; } | P -At >"$TMPD/a.out" 2>&1 & pid=$!
  for _ in $(seq 1 100); do [ -e "$TMPD/feito" ] && break; sleep 0.1; done
  [ -e "$TMPD/feito" ] || { echo "INFRA: a 1ª sessão não chegou ao meio: $(head -c 200 "$TMPD/a.out")"; wait "$pid" || true; return 0; }
  P -At -v VERBOSITY=sqlstate -c "$2" 2>&1 | tr '\n' ' ' | sed 's/ *$//'
  wait "$pid" || echo " A_FALHOU"
}
NOVA="INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, valor_total, num_skus) VALUES (701,'OBEN','RENNER SAYERLACK S/A',CURRENT_DATE,'pendente_aprovacao','oportunidade_promo',140,1); INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario) VALUES (701,'810001',14,14,10);"
OPORT="SELECT pg_advisory_xact_lock(hashtext('gerar_pedidos_oportunidade_ciclo:oben')); $NOVA"

# ── cada caso devolve UM valor; as sabotagens re-executam o mesmo caso ──
caso() {
  case "$1" in
    M1) cena falha_envio enviando_portal ''; motor ;;
    M2) cena falha_envio erro_retentavel ''; motor ;;
    M3) cena falha_envio enviando_portal 4321; motor ;;
    M4) cena cancelado enviando_portal ''; motor ;;
    R1) cena falha_envio erro_retentavel ''; echo "$(P -Atc "$CLAIM") $(estado)" ;;
    R2) recomprado erro_retentavel; echo "$(novos) $(P -Atc "$CLAIM") $(estado)" ;;
    R3) cena disparado pendente_envio_portal ''; echo "$(P -Atc "$CLAIM") $(estado)" ;;
    R4) recomprado erro_retentavel; P -Atc "UPDATE public.pedido_compra_sugerido SET status='cancelado' WHERE id<>700" >/dev/null 2>&1 || echo UPD_FALHOU
        P -Atc "$CLAIM" ;;
    L1) cena disparado erro_retentavel ''; echo "$(P -Atc "$LOTE") $(estado)" ;;
    L2) recomprado erro_retentavel; echo "$(novos) $(P -Atc "$LOTE") $(estado)" ;;
    L3) cena falha_envio erro_retentavel ''; P -Atc "$LOTE" ;;
    C1) cena falha_envio erro_retentavel ''; echo "$(dupla "$MOTOR" "$CLAIM" 2) $(novos) $(estado)" ;;
    C2) cena falha_envio erro_retentavel ''; echo "$(dupla "$CLAIM" "$MOTOR" 2) $(novos) $(estado)" ;;
    C3) cena falha_envio erro_retentavel ''; echo "$(dupla "$OPORT" "$CLAIM" 2) $(novos) $(estado)" ;;
    C4) cena falha_envio erro_retentavel ''; echo "$(dupla "$MOTOR" "$LOTE" 2) $(novos) $(estado)" ;;
    C5) cena falha_envio erro_retentavel ''; echo "$(dupla "$OPORT" "$LOTE" 2) $(novos) $(estado)" ;;
    C6) cena falha_envio erro_retentavel ''; echo "$(dupla "$MOTOR" "$CLAIM" 8 | grep -oE '55P03|nenhum|700' | head -1) $(estado)" ;;
  esac
}

CORPOS="SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('envio_portal_claim_ids','envio_portal_lock_candidatos','gerar_pedidos_sugeridos_ciclo');"
ACL="SELECT string_agg(has_function_privilege(r, f::regprocedure, 'EXECUTE')::text, ' ') FROM (VALUES ('anon'),('authenticated')) a(r), (VALUES ('public.envio_portal_claim_ids(bigint[])'),('public.envio_portal_lock_candidatos(integer)')) b(f);"

echo "── antes da migration: a brecha existe (senão a prova não mede nada) ──"
eq A0 "partida = corpos vivos em prod" "$(P -Atc "$CORPOS")" "ec636dbbaa607040a0d783815f082020 29a56d4fe8eae29b3f4b9d9ff344728f 51cd2fe76671dc439b6ffedfe27ead20"
eq A1 "motor recompra o que está sendo enviado" "$(caso M1)" "14"
eq A2 "motor primeiro: o envio sai mesmo assim" "$(caso C1)" "700 14 enviando_portal"

echo "── a migration real ──"
aplica_so "$MIG" 2>/dev/null; NOVO="$(P -Atc "$CORPOS")"
aplica_so "$MIG" 2>/dev/null; eq A3 "rodar de novo não muda nada" "$(P -Atc "$CORPOS")" "$NOVO"
eq A4 "reservas seguem fechadas a usuário comum" "$(P -Atc "$ACL")" "false false false false"
eq M1 "em envio no portal conta como a caminho" "$(caso M1)" "0"
eq M2 "falha parada segue sendo recomprada" "$(caso M2)" "14"
eq M3 "com nº no Omie quem conta é o pendente do Omie" "$(caso M3)" "14"
eq M4 "cancelado não conta" "$(caso M4)" "14"
eq R1 "falha não recomprada: reserva normal" "$(caso R1)" "700 enviando_portal"
eq R2 "recomprada: não reserva e o estado fica" "$(caso R2)" "14 nenhum erro_retentavel"
eq R3 "pedido normal: reserva igual a antes" "$(caso R3)" "700 enviando_portal"
eq R4 "recompra cancelada libera a reserva" "$(caso R4)" "700"
eq L1 "lote: pedido normal" "$(caso L1)" "700 enviando_portal"
eq L2 "lote: recomprada fica de fora" "$(caso L2)" "14 nenhum erro_retentavel"
eq L3 "lote: falha não recomprada" "$(caso L3)" "700"
eq C1 "motor primeiro: envio recusado" "$(caso C1)" "nenhum 14 erro_retentavel"
eq C2 "envio primeiro: motor não recompra" "$(caso C2)" "1 0 enviando_portal"
eq C3 "oportunidade primeiro: envio recusado" "$(caso C3)" "nenhum 14 erro_retentavel"
eq C4 "motor primeiro: lote recusado" "$(caso C4)" "nenhum 14 erro_retentavel"
eq C5 "oportunidade primeiro: lote recusado" "$(caso C5)" "nenhum 14 erro_retentavel"
eq C6 "gerador demorado: erro em 5 s, nada reservado" "$(caso C6)" "55P03 erro_retentavel"

echo "── sabotagens (uma por vez; o controle roda na mesma invocação) ──"
sabota() { # $1 nome | $2 função | $3 de | $4 para | $5 caso | $6 valor furado | $7 caso controle | $8 valor do controle
  so_funcao "$MIG" "$2" > "$TMPD/ok.sql"
  python3 - "$TMPD/ok.sql" "$TMPD/sab.sql" "$3" "$4" <<'PY' || { FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — sabotagem não aplicou"; return 0; }
import sys
o,d,a,b=sys.argv[1:]
t=open(o,encoding='utf-8').read()
if t.count(a)!=1: sys.exit(1)
open(d,'w',encoding='utf-8').write(t.replace(a,b))
PY
  P -q -f "$TMPD/sab.sql" >/dev/null
  eq "$1" "sabotado fura" "$(caso "$5")" "$6"
  eq "$1c" "controle segue igual" "$(caso "$7")" "$8"
  P -q -f "$TMPD/ok.sql" >/dev/null
}
FILTRO="AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[p.id]) r WHERE r.bloqueado)"
TM="PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));"
TO="PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_oportunidade_ciclo:oben'));"
RAMO="OR (pcs2.status = 'falha_envio' AND pcs2.status_envio_portal = 'enviando_portal' AND pcs2.omie_pedido_compra_numero IS NULL)"
sabota S1 gerar_pedidos_sugeridos_ciclo "$RAMO" "" C2 "1 14 enviando_portal" M2 "14"
sabota S2 gerar_pedidos_sugeridos_ciclo "AND pcs2.status_envio_portal = 'enviando_portal' AND pcs2.omie_pedido_compra_numero IS NULL)" "AND pcs2.omie_pedido_compra_numero IS NULL)" M2 "0" M1 "0"
sabota S3 gerar_pedidos_sugeridos_ciclo "'enviando_portal' AND pcs2.omie_pedido_compra_numero IS NULL)" "'enviando_portal')" M3 "0" M2 "14"
sabota S4 envio_portal_claim_ids "$FILTRO" "" R2 "14 700 enviando_portal" R1 "700 enviando_portal"
sabota S5 envio_portal_claim_ids "$TM" "" C1 "700 14 enviando_portal" C3 "nenhum 14 erro_retentavel"
sabota S6 envio_portal_claim_ids "$TO" "" C3 "700 14 enviando_portal" C1 "nenhum 14 erro_retentavel"
sabota S7 envio_portal_claim_ids " SET lock_timeout TO '5s'" "" C6 "nenhum erro_retentavel" R1 "700 enviando_portal"
sabota S8 envio_portal_lock_candidatos "$FILTRO" "" L2 "14 700 enviando_portal" L1 "700 enviando_portal"
sabota S9 envio_portal_lock_candidatos "$TM" "" C4 "700 14 enviando_portal" C5 "nenhum 14 erro_retentavel"
sabota S10 envio_portal_lock_candidatos "$TO" "" C5 "700 14 enviando_portal" C4 "nenhum 14 erro_retentavel"
eq S11 "restaurado: os três corpos são os da migration" "$(P -Atc "$CORPOS")" "$NOVO"

echo "── a migration recusa o que não conhece ──"
recusa() { P -q --single-transaction -f "$1" 2>&1 >/dev/null | grep -oE '(PRE|POS-[A-Z0-9]+) FALHOU' | head -1 || true; }
so_funcao "$MIG" envio_portal_claim_ids > "$TMPD/ok.sql"
sed 's/portal_erro = NULL,/portal_erro = NULL, /' "$TMPD/ok.sql" > "$TMPD/deriva.sql"; P -q -f "$TMPD/deriva.sql" >/dev/null
eq G1 "corpo vivo desconhecido aborta" "$(recusa "$MIG")" "PRE FALHOU"
P -q -f "$TMPD/ok.sql" >/dev/null
P -q -c "GRANT EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) TO authenticated" >/dev/null
eq G2 "reserva aberta a usuário comum aborta" "$(recusa "$MIG")" "POS-RS2 FALHOU"
P -q -c "REVOKE EXECUTE ON FUNCTION public.envio_portal_claim_ids(bigint[]) FROM authenticated" >/dev/null
python3 - "$MIG" "$TMPD/sem-ramo.sql" "$RAMO" <<'PY'
import sys
o,d,r=sys.argv[1:]; t=open(o,encoding='utf-8').read(); assert t.count(r)==2
i=t.index(r); open(d,'w',encoding='utf-8').write(t[:i]+t[i+len(r):])
PY
eq G3 "motor sem o ramo aborta" "$(recusa "$TMPD/sem-ramo.sql")" "POS-EV1 FALHOU"
eq G4 "controle: a migration real ainda aplica" "$(recusa "$MIG")$(P -Atc "$CORPOS")" "$NOVO"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO, $HARNESS_LC)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ] || { echo "REPROVADO"; exit 1; }
echo "EM_ENVIO_RECOMPRA_OK"
