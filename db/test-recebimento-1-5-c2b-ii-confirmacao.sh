#!/usr/bin/env bash
# Prova PG17 de db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql (confirmação durável, juiz no banco e cron).
#   bash db/test-recebimento-1-5-c2b-ii-confirmacao.sh [--falsificar | --imprimir-md5]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
# A fixture é a do C2b-i (corpos e default ACL da prod), reusada até o marcador `suite() {`; pg_cron, pg_net e
# vault são dublês com a assinatura da prod.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql"
ACEITE="${ACEITE_DIR:-$RAIZ/db}/2026-12-22-recebimento-aceite-divergencia.sql"
LEDGER="${ACEITE_DIR:-$RAIZ/db}/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql"
BASE="$RAIZ/db/test-recebimento-1-5-c2b-i-coordenacao.sh"
VETORES="$RAIZ/supabase/functions/omie-nfe-recebimento/vetores-regua.json"
MODO_II=normal
[ "${1:-}" = "--falsificar" ] && MODO_II=falsificar
[ "${1:-}" = "--imprimir-md5" ] && MODO_II=md5
for f in "$MIG" "$ACEITE" "$LEDGER" "$BASE"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
grep -q '^suite() {' "$BASE" || { echo "INFRA: marcador da fixture sumiu de $BASE"; exit 3; }
export PGPORT_TEST="${PGPORT_TEST:-5517}"
PRELUDIO="$(mktemp /tmp/confirmacao-preludio.XXXXXX)"
sed -e '/^suite() {/,$d' -e "s|^REPO_ROOT=.*|REPO_ROOT=\"$RAIZ\"|" -e "s|^SLUG=.*|SLUG=\"confirmacao-$PGPORT_TEST\"|" "$BASE" > "$PRELUDIO"
set --
# shellcheck disable=SC1090  # prelúdio extraído do teste do C2b-i, acima
. "$PRELUDIO"
rm -f "$PRELUDIO"
# shellcheck disable=SC2153  # A1, A2… vêm do prelúdio
: "${A1:?INFRA: prelúdio sem A1}" "${A3:?}" "${A4:?}" "${A6:?}" "${SQL_REAL:?}" "${AR:?}" "${CR:?}" "${SEM_TRG:?}" "${COM_TRG:?}" "${MARCA:?}" "${CHP:?}"
E1="$(ex 1)"; E5="$(ex 5)"; E6="$(ex 6)"; DP="00000000-0000-0000-0000-0000000000d1"; DP2="00000000-0000-0000-0000-0000000000d2"
SEG="segredo-de-teste"

# ── banco-modelo: A1 e A3 (OB) e A4 (CC) prontas para autorizar o Concluir; A6 sem pedido ──
base_db
aplica() { PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$1"; }
aplica "$SQL_REAL" >/dev/null
P -q <<SQL >/dev/null
DROP SCHEMA IF EXISTS cron, net, vault CASCADE; CREATE SCHEMA cron; CREATE SCHEMA net; CREATE SCHEMA vault;
CREATE TABLE cron.job (jobid bigserial PRIMARY KEY, jobname text UNIQUE, schedule text, command text, active boolean DEFAULT true, username text DEFAULT current_user);
CREATE FUNCTION cron.schedule(job_name text, schedule text, command text) RETURNS bigint LANGUAGE sql AS \$f\$
  INSERT INTO cron.job (jobname, schedule, command) VALUES (\$1, \$2, \$3)
  ON CONFLICT (jobname) DO UPDATE SET schedule = excluded.schedule, command = excluded.command RETURNING jobid \$f\$;
CREATE TABLE net.fila (id bigserial PRIMARY KEY, url text, body jsonb, headers jsonb, ms integer);
CREATE TABLE net._http_response (id bigint, status_code integer, error_msg text);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}', params jsonb DEFAULT '{}', headers jsonb DEFAULT '{}', timeout_milliseconds integer DEFAULT 5000)
 RETURNS bigint LANGUAGE plpgsql AS \$f\$ DECLARE v bigint; BEGIN
  INSERT INTO net.fila (url, body, headers, ms) VALUES (\$1, \$2, \$4, \$5) RETURNING id INTO v;
  IF body ->> 'nfe_recebimento_id' = current_setting('teste.post_falha', true) THEN RAISE EXCEPTION 'fila fechada' USING ERRCODE = '55000'; END IF;
  RETURN v; END \$f\$;
CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);
INSERT INTO vault.decrypted_secrets VALUES ('CRON_SECRET', '$SEG');
CREATE TABLE IF NOT EXISTS public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.teste_leitura(p_nfe uuid, p_mod jsonb, p_topo jsonb) RETURNS jsonb LANGUAGE sql STABLE AS \$f\$
  SELECT jsonb_build_object('nIdReceb', n.omie_id_receb, 'cChaveNfe', n.chave_acesso, 'chaveConflitante', false, 'cRecebido', 'S', 'cCancelada', 'N', 'cEtapa', '80',
    'itensOmie', (SELECT jsonb_agg(jsonb_build_object('nSequencia', i -> 'nSequencia', 'nIdProduto', i -> 'nIdProduto', 'nQtdeNFe', i -> 'quantidade_nfe',
        'nQtdeRecebida', i -> 'nQtdeRecebida', 'cUnidadeNfe', i -> 'unidade_nfe', 'cUnidadeEstoque', i -> 'unidade_estoque',
        'cIgnorarItem', 'N', 'cNaoGerarMovEstoque', 'N', 'codigoLocalEstoque', i -> 'codigo_local_estoque') || coalesce(p_mod -> (i ->> 'nSequencia'), '{}'))
      FROM jsonb_array_elements((SELECT detalhe -> 'itens' FROM nfe_efetivacao_tentativas t
        WHERE t.nfe_recebimento_id = p_nfe AND t.fase = 'intencao' AND t.operacao = 'concluir_recebimento')) i)) || coalesce(p_topo, '{}')
    FROM nfe_recebimentos n WHERE n.id = p_nfe \$f\$;
SQL
aplica "$LEDGER" >/dev/null
for n in 1 3 4; do
  k="$(nf $n)"; conta=OB; [ $n = 4 ] && conta=CC
  res "$k" >/dev/null
  S "SELECT $(INT $n "$E1" alterar_recebimento "$(DET $n "$AR" '' $conta)")" >/dev/null
  S "SELECT $(INT $n "$E1" concluir_recebimento "$(DET $n "$CR" '' $conta)")" >/dev/null
done
IDC() { Pq -c "SELECT id FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$(nf "$1") AND operacao='concluir_recebimento' AND fase='intencao'"; }
I1="$(IDC 1)"; I3="$(IDC 3)"; I4="$(IDC 4)"
[ -n "$I1" ] && [ -n "$I3" ] && [ -n "$I4" ] || { echo "INFRA: intenções de Concluir da fixture"; exit 3; }
pg() { "$PGBIN/$1" -p "$PORT" -h /tmp -U postgres "${@:2}"; }
MODELO_SEM_ACEITE=modelo0; MODELO=modelo1
pg createdb -T prove $MODELO_SEM_ACEITE
aplica "$ACEITE" >/dev/null
pg createdb -T prove $MODELO

if [ "$MODO_II" = md5 ]; then
  perl -0pe 's/IF v_md5 IS DISTINCT FROM r\.md5 THEN/IF false THEN/; s/v_md5 NOT IN \(r\.predecessor, r\.propria\)/false/' "$MIG" > "$WORK/sem-md5.sql"
  aplica "$WORK/sem-md5.sql" >/dev/null
  Pq -c "SELECT proname || ' ' || md5(prosrc) FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname IN ('nfe_efetivacao_controle_guarda','autorizar_envio_concluir_nfe','ler_estado_efetivacao_nfe','resolver_confirmacao_nfe','reservar_confirmacao_nfe','fechar_despacho_confirmacao_nfe','liberar_efetivacao_nfe','nfe_confirmacao_contar','nfe_confirmacao_avisar_paradas','nfe_confirmacao_vigiar','recebimento_confirmacao_despachar','recebimento_confirmacao_coletar') ORDER BY 1"
  exit 0
fi

# Cenário numa transação desfeita: devolve a ÚLTIMA linha de resultado (ou o erro).
T() { local a=(); for s in "$@"; do a+=(-c "$s"); done; PGOPTIONS="-c client_min_messages=error" Pq -c BEGIN "${a[@]}" -c ROLLBACK 2>&1 | grep -vxE 'BEGIN|ROLLBACK|SET|RESET|DO|(INSERT|UPDATE|DELETE|ALTER|CREATE|DROP).*' | tail -1; }
nega() { espera_sqlstate "$1" "$2" "SET LOCAL ROLE service_role; PERFORM $3"; }
SR="SET LOCAL ROLE service_role"; PGR="RESET ROLE"
LEIT() { local m="${2:-}" t="${3:-}"; [ -n "$m" ] || m='{}'; [ -n "$t" ] || t='{}'; echo "teste_leitura($(nf "$1"), '$m', '$t')"; }
RS() { # n [mod] [topo] [exec] [despacho] [lock] [época] [intenção]
  local n; n="$(nf "$1")"; local i="I$1"
  echo "resolver_confirmacao_nfe($n, ${6:-$(LK "$n")}, ${7:-$(EP "$n")}, '${4:-$E5}'::uuid, 1, '${8:-${!i}}'::uuid, $(LEIT "$1" "${2:-}" "${3:-}"), ${5:-NULL}, NULL, 'teste')"
}
RSV() { local i="I$1"; echo "reservar_confirmacao_nfe($(nf "$1"), ${4:-clock_timestamp()}, clock_timestamp(), '${3:-${!i}}'::uuid, '${2:-$DP}'::uuid)"; }
FEC() { local i="I$1"; echo "fechar_despacho_confirmacao_nfe($(nf "$1"), '${!i}'::uuid, '${3:-$DP}'::uuid, '$2', 'erro x')"; }
VISTA() { echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase,detalhe,execucao_id,epoca) SELECT id,'omie_recebida_vista',true,'resultado',jsonb_build_object('execucao','${2:-$E5}','epoca',efetivacao_epoca),'${2:-$E5}',efetivacao_epoca FROM nfe_recebimentos WHERE id=$(nf "$1")"; }
SOLTA() { echo "UPDATE nfe_recebimentos SET efetivacao_lock_at=NULL WHERE id=$(nf "$1")"; }
VENCE() { local i="I$1"; echo "UPDATE nfe_confirmacao SET proxima_em=clock_timestamp() - interval '${2:-1 minute}' WHERE intencao_id='${!i}'"; }
VOO() { local i="I$1"; echo "UPDATE nfe_confirmacao SET despacho='$DP', request_id=77, despachado_em=clock_timestamp()-interval '${2:-1 minute}', consumido_em=${3:-NULL} WHERE intencao_id='${!i}'"; }
NOTA() { local i="I$1"; echo "SELECT estado||':'||verificacoes||':'||sem_verificacao||':'||falhas_transporte||':'||(despacho IS NULL)||':'||(parada_em IS NOT NULL) FROM nfe_confirmacao WHERE intencao_id='${!i}'"; }
STAT() { echo "SELECT status||':'||(confirmacao_intencao_id IS NOT NULL)||':'||(efetivado_at IS NOT NULL) FROM nfe_recebimentos WHERE id=$(nf "$1")"; }
ENCERRA() { echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase,detalhe) VALUES ($(nf "$1"),'retomada_encerrada',true,'resultado','{}')"; }
DESP="SELECT recebimento_confirmacao_despachar()"; COL="SELECT recebimento_confirmacao_coletar()"
BATE() { echo "UPDATE nfe_confirmacao_job SET ultimo_ciclo_em=clock_timestamp()-interval '$2', ultima_vigia_em=clock_timestamp()-interval '${3:-$2}' WHERE job='$1'"; }
ACEITA() { echo "UPDATE nfe_recebimentos SET status='efetivado', efetivado_at=now(), divergencia_aceita_em=now(), efetivacao_erro=NULL WHERE id=$(nf "$1")"; }

prova() { # <migration> <rótulo> <banco>
  local o l c m
  PASS=0; FAIL=0; DBN="$3"
  WORK="$(dirname "$DATA")/work-$3"; mkdir -p "$WORK"
  echo "═══ $2 ═══"
  pg dropdb --if-exists "$DBN"; pg createdb -T $MODELO "$DBN"
  for o in "B0 aplica" "B1 reaplica (idempotente)"; do
    if aplica "$1" > "$WORK/mig.log" 2>&1; then ok "$o"; else bad "$o" "$(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-260)"; fi
  done
  eq "B2 agenda única e defasada" "$(Pq -c "SELECT count(*)||':'||count(DISTINCT schedule) FROM cron.job")" "2:2"

  # ── armar ──
  for n in 1 3 4; do
    P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at=date_trunc('milliseconds',clock_timestamp()) WHERE id=$(nf $n)"
  done
  eq "A1 autorizar arma na mesma chamada" "$(S "SELECT $(AUT 1 "$E1" "$I1")"):$(Pq -c "$(NOTA 1)"):$(Pq -c "$(STAT 1)")" "t:aguardando:0:0:0:true:false:efetivacao_parcial:true:false"
  eq "A2 repetir não autoriza nem rearma" "$(S "SELECT $(AUT 1 "$E1" "$I1")"):$(Pq -c "SELECT count(*) FROM nfe_confirmacao")" "f:1"
  eq "A3 a 1ª conferência espera 2 min" "$(Pq -c "SELECT proxima_em - armada_em BETWEEN interval '119 seconds' AND interval '121 seconds' FROM nfe_confirmacao")" "t"
  S "SELECT $(AUT 3 "$E1" "$I3")" >/dev/null; S "SELECT $(AUT 4 "$E1" "$I4")" >/dev/null
  eq "A4 três armadas" "$(Pq -c "SELECT count(*) FROM nfe_confirmacao WHERE estado='aguardando'")" "3"
  eq "A5 a leitura decisória traz a intenção armada" "$(T "$(pend_sql 1)" "$SR" "SELECT ler_estado_efetivacao_nfe($A1, $(LK "$A1"), '$E5')->'nfe'->>'confirmacao_intencao_id'")" "$I1"

  # ── guarda ──
  nega "G1 status de NF armada" RCB31 "1; UPDATE nfe_recebimentos SET status='efetivado' WHERE id=$A1"
  nega "G2 data de efetivação de NF armada" RCB31 "1; UPDATE nfe_recebimentos SET efetivado_at=now() WHERE id=$A1"
  nega "G3 desarmar direto" RCB31 "1; UPDATE nfe_recebimentos SET confirmacao_intencao_id=NULL WHERE id=$A1"
  nega "G4 armar direto" RCB31 "1; UPDATE nfe_recebimentos SET confirmacao_intencao_id='$I1' WHERE id=$A6"
  nega "G5 nascer armada" RCB31 "1; INSERT INTO nfe_recebimentos (warehouse_id,numero_nfe,chave_acesso,cnpj_emitente,confirmacao_intencao_id) SELECT warehouse_id,'1','x','y','$I1' FROM nfe_recebimentos WHERE id=$A1"
  eq "G6 motivo e flags seguem livres" "$(T "$SR" "UPDATE nfe_recebimentos SET efetivacao_erro='m', concluir_recebimento_ok=true, status='efetivacao_parcial' WHERE id=$A1" "SELECT efetivacao_erro||concluir_recebimento_ok FROM nfe_recebimentos WHERE id=$A1")" "mtrue"
  eq "G7 NF não armada segue livre" "$(T "$SR" "UPDATE nfe_recebimentos SET status='falha_efetivacao' WHERE id=$A6" "SELECT status FROM nfe_recebimentos WHERE id=$A6")" "falha_efetivacao"

  # ── juiz ──
  S "$(VISTA 1)" >/dev/null
  eq "R1 igual → efetivado, tudo junto" "$(T "$SR" "SELECT $(RS 1)" "$PGR" "SELECT (SELECT status||':'||(confirmacao_intencao_id IS NULL)||':'||(efetivado_at IS NOT NULL)||':'||(efetivacao_erro IS NULL)||':'||(alterar_recebimento_ok AND alterar_etapa_ok AND concluir_recebimento_ok) FROM nfe_recebimentos WHERE id=$A1)||':'||(SELECT estado FROM nfe_confirmacao WHERE intencao_id='$I1')||':'||(SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='reconciliado' AND sucesso AND execucao_id='$E5' AND epoca IS NOT NULL)")" "efetivado:true:true:true:true:confirmada:1"
  for o in 'produto|{"1":{"nIdProduto":999}}' 'qtd|{"1":{"nQtdeRecebida":99}}' 'un-estoque|{"1":{"cUnidadeEstoque":"KG"}}' 'un-nf|{"1":{"cUnidadeNfe":"KG"}}' 'qtd-nf|{"2":{"nQtdeNFe":9}}' 'local|{"1":{"codigoLocalEstoque":99}}' 'movimento|{"1":{"cNaoGerarMovEstoque":"S"}}' 'ignorado|{"1":{"cIgnorarItem":"S"}}' 'seq-fora|{"2":{"nSequencia":7}}' 'dif-e-ausente|{"1":{"nQtdeRecebida":99,"codigoLocalEstoque":null}}'; do
    l="${o%%|*}"; m="${o#*|}"
    eq "R2-$l → divergente" "$(T "$SR" "SELECT $(RS 1 "$m")" "$PGR" "SELECT (SELECT status||':'||(confirmacao_intencao_id IS NOT NULL)||':'||(efetivacao_erro LIKE 'reconsulta: seq%') FROM nfe_recebimentos WHERE id=$A1)||':'||(SELECT estado FROM nfe_confirmacao WHERE intencao_id='$I1')||':'||(SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='reconciliado' AND sucesso IS FALSE AND execucao_id='$E5')")" "efetivacao_parcial:true:true:divergente:1"
  done
  for o in 'produto|{"1":{"nIdProduto":null}}' 'qtd|{"1":{"nQtdeRecebida":null}}' 'un-estoque|{"1":{"cUnidadeEstoque":" "}}' 'un-nf|{"1":{"cUnidadeNfe":null}}' 'qtd-nf|{"2":{"nQtdeNFe":"3"}}' 'local|{"1":{"codigoLocalEstoque":null}}' 'movimento|{"1":{"cNaoGerarMovEstoque":null}}' 'movimento-x|{"1":{"cNaoGerarMovEstoque":"X"}}' 'ignorar|{"1":{"cIgnorarItem":null}}' 'repetida|{"2":{"nSequencia":1}}' 'repetida-e-diferente|{"1":{"nQtdeRecebida":99},"2":{"nSequencia":1}}'; do
    l="${o%%|*}"; m="${o#*|}"
    eq "R3-$l → inconclusiva" "$(T "$SR" "SELECT $(RS 1 "$m")" "$PGR" "SELECT (SELECT status||':'||(confirmacao_intencao_id IS NOT NULL) FROM nfe_recebimentos WHERE id=$A1)||':'||(SELECT estado||':'||verificacoes FROM nfe_confirmacao WHERE intencao_id='$I1')||':'||(SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='confirmacao_inconclusiva')||':'||(SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='reconciliado')")" "efetivacao_parcial:true:aguardando:0:1:0"
  done
  for o in '[]' '{}' 'null'; do
    eq "R3-lista $o → inconclusiva" "$(T "$SR" "SELECT $(RS 1 '' "{\"itensOmie\":$o}")->>'desfecho'")" "inconclusiva"
  done
  eq "R4 divergente e corrigida no Omie → efetivado" "$(T "$SR" "SELECT $(RS 1 '{"1":{"codigoLocalEstoque":99}}')" "SELECT $(RS 1)" "$PGR" "$(STAT 1)")" "efetivado:false:true"
  eq "R5 inconclusiva e completa depois → efetivado" "$(T "$SR" "SELECT $(RS 1 '{"1":{"codigoLocalEstoque":null}}')" "SELECT $(RS 1)" "$PGR" "$(STAT 1)")" "efetivado:false:true"
  eq "R6 divergente depois inconclusiva segue divergente" "$(T "$SR" "SELECT $(RS 1 '{"1":{"codigoLocalEstoque":99}}')" "SELECT $(RS 1 '{"1":{"codigoLocalEstoque":null}}')" "$PGR" "SELECT estado FROM nfe_confirmacao WHERE intencao_id='$I1'")" "divergente"
  eq "R7 a marca de recebida fica no motivo, com o campo ausente" "$(T "UPDATE nfe_recebimentos SET efetivacao_erro='$MARCA x' WHERE id=$A1" "$SR" "SELECT $(RS 1 '{"1":{"nQtdeRecebida":99,"codigoLocalEstoque":null}}')" "SELECT (efetivacao_erro LIKE '$MARCA reconsulta: %')||':'||(efetivacao_erro LIKE '%local de estoque ausente%') FROM nfe_recebimentos WHERE id=$A1")" "true:true"
  for o in 'cRecebido":"N"' 'cRecebido":null' 'cCancelada":"S"' 'cCancelada":null' 'chaveConflitante":true' 'nIdReceb":1' 'cChaveNfe":"x"' 'extra":1'; do
    nega "R8 leitura com \"$o" RCB30 "$(RS 1 '' "{\"$o}")"
  done
  nega "R9 sem a evidência desta execução" RCB30 "$(RS 1 '' '' "$E6")"
  nega "R10 intenção de outra NF" RCB32 "$(RS 1 '' '' "$E5" NULL '' '' "$I3")"
  espera_sqlstate "R11 NF que não espera confirmação" RCB32 "UPDATE nfe_recebimentos SET confirmacao_intencao_id=NULL WHERE id=$A1; PERFORM $(RS 1)"
  eq "R12 lock alheio → nulo" "$(T "$SR" "SELECT ($(RS 1 '' '' "$E5" NULL "now()")) IS NULL")" "t"
  eq "R13 época alheia → nulo" "$(T "$SR" "SELECT ($(RS 1 '' '' "$E5" NULL '' "$(EP "$A1")+1")) IS NULL")" "t"
  eq "R14 lock vencido → nulo" "$(T "UPDATE nfe_recebimentos SET efetivacao_lock_at=clock_timestamp()-interval '11 minutes' WHERE id=$A1" "$SR" "SELECT ($(RS 1)) IS NULL")" "t"
  eq "R15 ledger forjado não promove" "$(T "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase) VALUES ($A1,'reconciliado',true,'resultado')" "$SR" "SELECT $(RS 1 '{"1":{"nQtdeRecebida":99}}')->>'desfecho'")" "divergente"
  espera_sqlstate "R16 divergência aceita nunca passa pelo juiz" RCB32 "UPDATE nfe_recebimentos SET divergencia_aceita_em=now() WHERE id=$A1; PERFORM $(RS 1)"
  espera_sqlstate "R17 intenção de outro recebimento" RCB32 "$SEM_TRG; UPDATE nfe_efetivacao_tentativas SET detalhe=detalhe||'{\"nIdReceb\":1}' WHERE id='$I1'; $COM_TRG; PERFORM $(RS 1)"
  eq "R18 despacho que não é o da vez → nulo" "$(T "$(VOO 1 '1 minute' 'clock_timestamp()')" "$SR" "SELECT ($(RS 1 '' '' "$E5" "'$DP2'::uuid")) IS NULL")" "t"
  eq "R19 inconclusiva do cron conta uma verificação" "$(T "$(VOO 1 '1 minute' 'clock_timestamp()')" "$SR" "SELECT $(RS 1 '{"1":{"codigoLocalEstoque":null}}' '' "$E5" "'$DP'::uuid")" "$PGR" "$(NOTA 1)")" "aguardando:1:0:0:true:false"
  eq "R20 repetir depois do COMMIT não regrava" "$(T "$SR" "SELECT $(RS 1)" "SAVEPOINT s" "DO \$d\$ BEGIN PERFORM $(RS 1); EXCEPTION WHEN SQLSTATE 'RCB32' THEN PERFORM set_config('teste.pego','sim',true); END \$d\$" "SELECT current_setting('teste.pego')")" "sim"

  l="$(Pq -c "SELECT (detalhe->'itens'->0->>'nQtdeRecebida')::numeric + 0.000000001 FROM nfe_efetivacao_tentativas WHERE id='$I1'")"
  eq "R22 diferença de 1e-9 ($l) → divergente, como na edge" "$(T "$SR" "SELECT $(RS 1 "{\"1\":{\"nQtdeRecebida\":$l}}")->>'desfecho'")" "divergente"
  eq "R21 unidade em branco no pedido → inconclusiva, nunca erro" "$(T "$SEM_TRG" "UPDATE nfe_efetivacao_tentativas SET detalhe=jsonb_set(detalhe,'{itens,0,unidade_nfe}','\"\"') WHERE id='$I1'" "$COM_TRG" "$SR" "SELECT $(RS 1 '{"1":{"cUnidadeNfe":"UN"}}')->>'desfecho'")" "inconclusiva"

  # As duas réguas discordam (espaço não separável no pedido): divergente no banco ainda tem saída pelo aceite (Fable P1-1).
  l="$(printf 'a%.0s' $(seq 64))"
  eq "R23 divergente só no banco → o aceite, na mesma posse, efetiva" "$(T "SET LOCAL session_replication_role=replica" \
    "UPDATE nfe_efetivacao_tentativas SET created_at=clock_timestamp()-interval '31 minutes', detalhe=jsonb_set(detalhe,'{itens,0,unidade_estoque}',to_jsonb((detalhe #>> '{itens,0,unidade_estoque}')||chr(160))) WHERE nfe_recebimento_id=$A1 AND fase='intencao'" \
    "UPDATE nfe_efetivacao_tentativas SET detalhe=detalhe||jsonb_build_object('impressao','$l') WHERE nfe_recebimento_id=$A1 AND operacao='omie_recebida_vista'" \
    "SET LOCAL session_replication_role=origin" "INSERT INTO user_roles VALUES ('$E6','master')" \
    "CREATE TEMP TABLE lido ON COMMIT DROP AS SELECT jsonb_agg(jsonb_set(i,'{cUnidadeEstoque}',to_jsonb(rtrim(i->>'cUnidadeEstoque',chr(160))))) v FROM jsonb_array_elements($(LEIT 1)->'itensOmie') i" \
    "CREATE TEMP TABLE juiz ON COMMIT DROP AS SELECT resolver_confirmacao_nfe($A1, $(LK "$A1"), $(EP "$A1"), '$E5'::uuid, 1, '$I1'::uuid, $(LEIT 1)||jsonb_build_object('itensOmie',(SELECT v FROM lido)), NULL, NULL, 'teste') r" \
    "CREATE TEMP TABLE aceite ON COMMIT DROP AS SELECT aceitar_divergencia_recebimento_nfe($A1, $(LK "$A1"), $(EP "$A1"), '$E5'::uuid, 1, 'conferido na doca com o fornecedor', '$l', 1, (SELECT v FROM lido), '$E6'::uuid, 'teste') r" \
    "SELECT (SELECT r->>'desfecho' FROM juiz)||':'||((SELECT r FROM aceite) IS NOT NULL)||':'||status||':'||(divergencia_aceita_em IS NOT NULL) FROM nfe_recebimentos WHERE id=$A1")" "divergente:true:efetivado:true"
  # Vetores da edge (confirmacao_test.ts): a mesma régua dos dois lados. Duas diferenças CONHECIDAS, as duas para o
  # lado seguro (o banco diz divergente): espaço não separável no pedido (0 de 534 itens na prod em 2026-12-22) e
  # caixa de letra acentuada, só onde upper() é ASCII (LC_ALL=C; a prod é ICU en-US).
  l="t"
  [ "$(Pq -c "SELECT upper('ç')")" = "Ç" ] || l="$l;unidade não ASCII em caixa diferente: divergente"
  l="$l;unidade com espaço não separável no pedido: divergente"
  cat > "$WORK/z1.sql" <<'Z1'
SELECT count(*) >= 25 FROM jsonb_array_elements(:'v'::jsonb);
SELECT v ->> 'nome' || ': ' || d
  FROM jsonb_array_elements(:'v'::jsonb) v,
       LATERAL (SELECT nfe_confrontar_itens_recebimento(v -> 'pedido', v -> 'lido') c) r,
       LATERAL (SELECT CASE WHEN jsonb_array_length(c -> 'diferencas') > 0 THEN 'divergente'
                            WHEN (c ->> 'integro')::boolean AND jsonb_array_length(c -> 'inconclusivos') = 0 THEN 'confirmada'
                            ELSE 'inconclusiva' END d) x
 WHERE d IS DISTINCT FROM v ->> 'desfecho';
Z1
  eq "Z1 paridade edge x banco" "$(Pq -v v="$(cat "$VETORES")" -f "$WORK/z1.sql" 2>&1 | paste -sd';' -)" "$l"

  # ── reserva e fechamento ──
  c="UPDATE nfe_recebimentos SET efetivacao_lock_at=NULL WHERE id=$A1"
  eq "V1 reserva consome, sobe a época e traz a identidade" "$(T "$c" "$(VOO 1)" "$SR" "SELECT (r->>'ok')||':'||(r->>'omie_id_receb')||':'||(r->>'armazem')||':'||(r->>'chave_acesso'='${CHP}01')||':'||((r->>'epoca')::bigint=2) FROM (SELECT $(RSV 1) r) s")" "true:9001:OB:true:true"
  eq "V2 o mesmo despacho não vale duas vezes" "$(T "$c" "$(VOO 1)" "$SR" "SELECT $(RSV 1)" "$PGR" "$c" "$SR" "SELECT $(RSV 1)->>'motivo'")" "obsoleto"
  eq "V3 despacho velho" "$(T "$c" "$(VOO 1)" "$SR" "SELECT $(RSV 1 "$DP2")->>'motivo'")" "obsoleto"
  eq "V4 lock ocupado não consome" "$(T "$(VOO 1)" "$SR" "SELECT $(RSV 1)->>'motivo'" "$PGR" "SELECT (consumido_em IS NULL)||':'||(despacho IS NOT NULL) FROM nfe_confirmacao WHERE intencao_id='$I1'")" "true:true"
  eq "V5 divergência aceita não reserva" "$(T "$c" "$(VOO 1)" "UPDATE nfe_recebimentos SET divergencia_aceita_em=now() WHERE id=$A1" "$SR" "SELECT $(RSV 1)->>'motivo'")" "obsoleto"
  eq "F1 lock ocupado conta só sem_verificacao" "$(T "$(VOO 1)" "$SR" "SELECT $(FEC 1 sem_verificacao)" "$PGR" "$(NOTA 1)")" "aguardando:0:1:0:true:false"
  nega "F2 sem consumir não prova consulta" RCB32 "1; RESET ROLE; $(VOO 1); PERFORM $(FEC 1 nao_recebida)"
  eq "F3 não recebida conta verificação e zera transporte" "$(T "$(VOO 1 '1 minute' 'clock_timestamp()')" "UPDATE nfe_confirmacao SET falhas_transporte=4 WHERE intencao_id='$I1'" "$SR" "SELECT $(FEC 1 nao_recebida)" "$PGR" "$(NOTA 1)")" "aguardando:1:0:0:true:false"
  eq "F4 fechar duas vezes conta uma" "$(T "$(VOO 1 '1 minute' 'clock_timestamp()')" "$SR" "SELECT $(FEC 1 nao_recebida)" "SELECT $(FEC 1 nao_recebida)" "$PGR" "$(NOTA 1)")" "aguardando:1:0:0:true:false"
  eq "F5 cancelada para na hora" "$(T "$c" "$(VOO 1 '1 minute' 'clock_timestamp()')" "$SR" "SELECT $(FEC 1 cancelada)" "$PGR" "$COL" "SELECT (parada_motivo)||':'||(SELECT efetivacao_erro LIKE 'concluir_recebimento: esta NF aparece cancelada%NÃO receba%' FROM nfe_recebimentos WHERE id=$A1) FROM nfe_confirmacao WHERE intencao_id='$I1'")" "cancelada no Omie:true"
  eq "F6 liberar só o próprio lock" "$(T "$SR" "SELECT liberar_efetivacao_nfe($A1, now(), 1)||':'||liberar_efetivacao_nfe($A1, $(LK "$A1"), $(EP "$A1")+1)||':'||liberar_efetivacao_nfe($A1, $(LK "$A1"), $(EP "$A1"))")" "false:false:true"
  eq "F7 doze locks ocupados não gastam verificação e param" "$(T "UPDATE nfe_confirmacao SET sem_verificacao=11 WHERE intencao_id='$I1'" "$(VOO 1)" "$SR" "SELECT $(FEC 1 sem_verificacao)" "$PGR" "$(NOTA 1)")" "aguardando:0:12:0:true:true"

  # ── despacho ──
  for n in 1 3 4; do P -q -c "$(SOLTA $n)"; done
  eq "D1 antes da hora não despacha" "$(T "$DESP" "SELECT count(*) FROM net.fila")" "0"
  eq "D2 uma por conta" "$(T "$(VENCE 1)" "$(VENCE 3 '2 minutes')" "$(VENCE 4)" "$DESP" "SELECT string_agg(f.body->>'nfe_recebimento_id', ',' ORDER BY f.id) = (SELECT $A3||','||$A4) FROM net.fila f")" "t"
  eq "D3 corpo, segredo e prazo" "$(T "$(VENCE 1)" "$DESP" "SELECT (SELECT string_agg(k, ',' ORDER BY k COLLATE \"C\") FROM jsonb_object_keys(f.body) k)||':'||(f.body->>'origem')||':'||(f.body->>'acao')||':'||(f.body->>'intencao_id'='$I1')||':'||(f.body->>'despacho'=c.despacho::text)||':'||(f.headers->>'x-cron-secret'='$SEG')||':'||f.ms||':'||(c.request_id=f.id) FROM net.fila f, nfe_confirmacao c WHERE c.intencao_id='$I1'")" "acao,despacho,intencao_id,nfe_recebimento_id,origem:cron:reconciliar:true:true:true:150000:true"
  eq "D4 em voo não despacha de novo" "$(T "$(VENCE 1)" "$DESP" "$DESP" "SELECT count(*) FROM net.fila")" "1"
  eq "D5 parada não despacha" "$(T "$(VENCE 1)" "UPDATE nfe_confirmacao SET parada_em=now(), parada_motivo='x' WHERE intencao_id='$I1'" "$DESP" "SELECT count(*) FROM net.fila")" "0"
  eq "D6 encerrada pelo dono não despacha" "$(T "$(VENCE 1)" "$(ENCERRA 1)" "$DESP" "SELECT count(*) FROM net.fila")" "0"
  eq "D7 aceita não despacha" "$(T "$(VENCE 1)" "UPDATE nfe_recebimentos SET divergencia_aceita_em=now() WHERE id=$A1" "$DESP" "SELECT count(*) FROM net.fila")" "0"
  eq "D8 NF em execução espera o ciclo" "$(T "$(VENCE 1)" "UPDATE nfe_recebimentos SET efetivacao_lock_at=clock_timestamp() WHERE id=$A1" "$DESP" "SELECT count(*) FROM net.fila")" "0"
  eq "D9 sem segredo: nada sai e não bate" "$(T "$(VENCE 1)" "$(BATE despachar '5 minutes')" "DELETE FROM vault.decrypted_secrets" "$DESP" "SELECT (SELECT count(*) FROM net.fila)||':'||(ultimo_ciclo_em < clock_timestamp()-interval '4 minutes')||':'||(ultima_vigia_em > clock_timestamp()-interval '1 minute') FROM nfe_confirmacao_job WHERE job='despachar'")" "0:true:true"
  eq "D10 uma linha com erro não derruba a outra e conta" "$(T "$(VENCE 1)" "$(VENCE 4)" "DO \$d\$ BEGIN PERFORM set_config('teste.post_falha', $A1::text, true); END \$d\$" "$DESP" "SELECT (SELECT count(*) FROM net.fila)||':'||(SELECT falhas_transporte||':'||(ultimo_erro LIKE '55000%')||':'||(despacho IS NULL)||':'||(proxima_em > clock_timestamp()) FROM nfe_confirmacao WHERE intencao_id='$I1')||':'||(SELECT despacho IS NOT NULL FROM nfe_confirmacao WHERE intencao_id='$I4')")" "1:1:true:true:true:true"
  eq "D11 erro em todo ciclo para no teto, com motivo" "$(T "$(VENCE 1)" "UPDATE nfe_confirmacao SET falhas_transporte=5 WHERE intencao_id='$I1'" "DO \$d\$ BEGIN PERFORM set_config('teste.post_falha', $A1::text, true); END \$d\$" "$DESP" "SELECT (parada_em IS NOT NULL)||':'||(parada_avisada_em IS NOT NULL)||':'||(SELECT efetivacao_erro LIKE 'concluir_recebimento: NÃO receba manualmente no Omie — a confirmação automática parou (%' FROM nfe_recebimentos WHERE id=$A1) FROM nfe_confirmacao WHERE intencao_id='$I1'")" "true:true:true"

  # ── coleta ──
  eq "C1 despacho novo não é tocado" "$(T "$(VOO 1 '9 minutes')" "$COL" "$(NOTA 1)")" "aguardando:0:0:0:false:false"
  eq "C2 nunca consumido há 11 min conta transporte" "$(T "$(VOO 1 '11 minutes')" "INSERT INTO net._http_response VALUES (77,401,NULL)" "$COL" "SELECT falhas_transporte||':'||verificacoes||':'||(despacho IS NULL)||':'||ultimo_erro FROM nfe_confirmacao WHERE intencao_id='$I1'")" "1:0:true:a edge não assumiu a conferência (HTTP 401)"
  eq "C3 consumido conta do consumo" "$(T "$(VOO 1 '14 minutes' "clock_timestamp()-interval '9 minutes'")" "$COL" "$(NOTA 1)")" "aguardando:0:0:0:false:false"
  eq "C4 consumido e morto conta transporte" "$(T "$(VOO 1 '14 minutes' "clock_timestamp()-interval '11 minutes'")" "$COL" "$(NOTA 1)")" "aguardando:0:0:1:true:false"
  eq "C5 a edge atrasada encontra o despacho obsoleto" "$(T "$(VOO 1 '11 minutes')" "$COL" "$SR" "SELECT ($(RSV 1)->>'motivo')||':'||$(FEC 1 sem_verificacao)")" "obsoleto:false"
  eq "C6 seis falhas param" "$(T "UPDATE nfe_confirmacao SET falhas_transporte=5 WHERE intencao_id='$I1'" "$(VOO 1 '11 minutes')" "$COL" "$(NOTA 1)")" "aguardando:0:0:6:true:true"
  eq "C7 a parada preserva a marca" "$(T "UPDATE nfe_recebimentos SET efetivacao_erro='$MARCA y' WHERE id=$A1" "UPDATE nfe_confirmacao SET falhas_transporte=5 WHERE intencao_id='$I1'" "$(VOO 1 '11 minutes')" "$COL" "SELECT efetivacao_erro LIKE '$MARCA concluir_recebimento: NÃO receba%' FROM nfe_recebimentos WHERE id=$A1")" "t"
  eq "C8 o motivo do dono fica" "$(T "UPDATE nfe_recebimentos SET efetivacao_erro='do dono' WHERE id=$A1" "$(ENCERRA 1)" "UPDATE nfe_confirmacao SET falhas_transporte=5 WHERE intencao_id='$I1'" "$(VOO 1 '11 minutes')" "$COL" "SELECT (SELECT efetivacao_erro FROM nfe_recebimentos WHERE id=$A1)||':'||parada_motivo FROM nfe_confirmacao WHERE intencao_id='$I1'")" "do dono:encerrada pelo dono"
  eq "C9 aceite com despacho em voo: encerra e nada muda na NF" "$(T "$(VOO 1 '11 minutes')" "$(ACEITA 1)" "$COL" "SELECT (SELECT status||':'||(efetivacao_erro IS NULL)||':'||(divergencia_aceita_em IS NOT NULL) FROM nfe_recebimentos WHERE id=$A1)||':'||estado||':'||falhas_transporte||':'||(despacho IS NULL) FROM nfe_confirmacao WHERE intencao_id='$I1'")" "efetivado:true:true:encerrada:0:true"
  eq "C10 divergente aceita também encerra" "$(T "UPDATE nfe_confirmacao SET estado='divergente' WHERE intencao_id='$I1'" "$(ACEITA 1)" "$COL" "SELECT estado FROM nfe_confirmacao WHERE intencao_id='$I1'")" "encerrada"
  eq "C11 NF em execução não recebe aviso; no ciclo seguinte recebe" "$(T "UPDATE nfe_confirmacao SET parada_em=now(), parada_motivo='x' WHERE intencao_id='$I1'" "UPDATE nfe_recebimentos SET efetivacao_lock_at=clock_timestamp(), efetivacao_erro='antes' WHERE id=$A1" "$COL" "CREATE TEMP TABLE v AS SELECT efetivacao_erro e FROM nfe_recebimentos WHERE id=$A1" "$c" "$COL" "SELECT e||':'||(SELECT efetivacao_erro LIKE '%parou (x)%' FROM nfe_recebimentos WHERE id=$A1) FROM v")" "antes:true"

  # ── vigia ──
  m="SELECT count(*) FILTER (WHERE parada_em IS NOT NULL)||':'||coalesce(max(parada_motivo),'-') FROM nfe_confirmacao"
  eq "W1 despacho parado há 1 h: a coleta para e diz" "$(T "$(BATE despachar '61 minutes' '1 minute')" "$(BATE coletar '5 minutes')" "$COL" "$m")" "3:o envio automático não está rodando"
  eq "W2 coleta parada há 1 h: o despacho para e diz, mesmo sem segredo" "$(T "$(BATE coletar '61 minutes')" "$(BATE despachar '5 minutes')" "DELETE FROM vault.decrypted_secrets" "$DESP" "$m")" "3:a coleta das respostas não está rodando"
  eq "W3 queda geral de 2 h não para ninguém" "$(T "$(BATE coletar '2 hours')" "$(BATE despachar '2 hours')" "$COL" "$DESP" "$COL" "$m")" "0:-"
  eq "W4 fila lenta não para" "$(T "$(VENCE 1 '3 hours')" "$(VENCE 3 '3 hours')" "$(BATE coletar '3 minutes')" "$(BATE despachar '5 minutes')" "$DESP" "$COL" "$m")" "0:-"
  eq "W5 encerrada pelo dono fica fora da vigia" "$(T "$(ENCERRA 1)" "$(BATE coletar '61 minutes')" "$(BATE despachar '5 minutes')" "$DESP" "SELECT parada_em IS NULL FROM nfe_confirmacao WHERE intencao_id='$I1'")" "t"

  # ── duas sessões ──
  P -q -c "$(VENCE 1)"
  ( Pq -c BEGIN -c "SELECT 1 FROM nfe_recebimentos WHERE id=$A1 FOR UPDATE" -c "SELECT pg_sleep(2)" -c COMMIT >/dev/null 2>&1 ) &
  sleep 0.7
  l="$(T "SET LOCAL lock_timeout='500ms'" "$DESP" "SELECT count(*) FROM net.fila")"; wait
  eq "K1 NF travada por outra sessão: pula sem esperar" "$l" "0"
  ( Pq -c BEGIN -c "$DESP" -c "SELECT pg_sleep(1.5)" -c COMMIT > "$WORK/k2.txt" 2>&1 ) &
  sleep 0.6; Pq -c "$DESP" > "$WORK/k2b.txt" 2>&1 || true; wait
  eq "K2 dois despachos simultâneos, uma chamada" "$(Pq -c "SELECT count(*) FROM net.fila WHERE body->>'nfe_recebimento_id'=$A1::text")" "1"
  # Coleta x juiz, nas duas ordens: sem deadlock, uma decisão só.
  P -q -c "$(SOLTA 1)" -c "UPDATE nfe_confirmacao SET despacho=NULL,request_id=NULL,despachado_em=NULL,consumido_em=NULL"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at=date_trunc('milliseconds',clock_timestamp()-interval '9 minutes 58 seconds') WHERE id=$A1" -c "$(VOO 1 '14 minutes' "clock_timestamp()-interval '11 minutes'")"
  ( Pq -c BEGIN -c "SELECT $(RS 1 '' '' "$E5" "'$DP'::uuid")" -c "SELECT pg_sleep(3)" -c COMMIT > "$WORK/k3.txt" 2>&1 ) &
  sleep 2.4; Pq -c "$COL" > "$WORK/k3b.txt" 2>&1 || true; wait
  eq "K3 juiz primeiro, coleta depois" "$(Pq -c "$(STAT 1)"):$(grep -ci deadlock "$WORK/k3.txt" "$WORK/k3b.txt" | cut -d: -f2 | paste -sd+ - | bc)" "efetivado:false:true:0"
  eq "K4 a coleta não contou falha de quem confirmou" "$(Pq -c "$(NOTA 1)")" "confirmada:0:0:0:true:false"

  # ── acesso ──
  nega "L1 service_role não lê nem grava a confirmação" 42501 "1; PERFORM 1 FROM nfe_confirmacao"
  eq "L2 EXECUTE exato por função" "$(Pq -c "SELECT string_agg(p.proname||'='||(SELECT coalesce(string_agg(CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, '+'), '-') FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a WHERE a.grantee<>p.proowner), ' ' ORDER BY p.proname COLLATE \"C\") FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND (p.proname LIKE '%confirmacao%' OR p.proname='liberar_efetivacao_nfe')")" "fechar_despacho_confirmacao_nfe=service_role liberar_efetivacao_nfe=service_role nfe_confirmacao_avisar_paradas=- nfe_confirmacao_contar=- nfe_confirmacao_vigiar=- recebimento_confirmacao_coletar=- recebimento_confirmacao_despachar=- reservar_confirmacao_nfe=service_role resolver_confirmacao_nfe=service_role"
  espera_sqlstate "L4 tela não chama o juiz" 42501 "SET LOCAL ROLE authenticated; PERFORM resolver_confirmacao_nfe(NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)"
  espera_sqlstate "L5 sandbox_exec não libera lock" 42501 "SET LOCAL ROLE sandbox_exec; PERFORM liberar_efetivacao_nfe(NULL,NULL,NULL)"
  eq "L6 allowlist exata" "$(Pq -c "SELECT string_agg(DISTINCT CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END||'='||a.privilege_type, ',') FROM pg_class c, LATERAL aclexplode(c.relacl) a WHERE c.relname IN ('nfe_confirmacao','nfe_confirmacao_job') AND a.grantee<>c.relowner")" "claude_ro=SELECT"

  # ── PÓS: dono e papel dos jobs ──
  P -q -c "ALTER TABLE cron.job ALTER username SET DEFAULT 'outro'" -c "UPDATE cron.job SET username='outro'"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M0 job que não roda como postgres aborta" "$l:$(grep -c 'POS FALHOU: job que' "$WORK/pre.log" || true)" "abortou:1"

  # ── PRÉ ──
  P -q -c "DO \$d\$ BEGIN EXECUTE replace(pg_get_functiondef('ler_estado_efetivacao_nfe'::regproc), 'confirmacao_intencao_id', 'confirmacao_intencao_id_d'); END \$d\$"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M1 corpo posterior aborta" "$l:$(grep -c 'PRE FALHOU: corpo vivo de public.ler_estado' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"; pg createdb -T $MODELO_SEM_ACEITE "$DBN"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M2 antes do aceite aborta" "$l:$(grep -c 'PRE FALHOU: aplique antes' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"; pg createdb -T $MODELO "$DBN"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at=clock_timestamp() WHERE id=$A1"
  S "SELECT $(AUT 1 "$E1" "$I1")" >/dev/null
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M3 Concluir já autorizado sem confirmação aborta" "$l:$(grep -c 'Concluir autorizado sem confirma' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"
  echo "FIM $PASS OK / $FAIL FAIL"
}
pend_sql() { echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase,detalhe,execucao_id,epoca) SELECT id,'consulta_pendente',true,'resultado',jsonb_build_object('execucao','$E5','epoca',efetivacao_epoca),'$E5',efetivacao_epoca FROM nfe_recebimentos WHERE id=$(nf "$1")"; }

if [ "$MODO_II" = normal ]; then
  prova "$MIG" "confirmação durável" p0
  echo "RESULTADO ($LC_ALL): $PASS OK / $FAIL FAIL"
  [ "$FAIL" -eq 0 ]; exit
fi

# ── falsificação: controle verde na MESMA invocação; cada sabotagem derruba os asserts nomeados ──
RAIZW="$WORK"; V=0; F=0; N=0
SEM_MD5='s/IF v_md5 IS NULL OR v_md5 NOT IN \(r\.predecessor, r\.propria\) THEN/IF v_md5 IS NULL THEN/; s/IF v_md5 IS DISTINCT FROM r\.md5 THEN/IF false THEN/;'
LISTA="$RAIZW/lista.txt"; : > "$LISTA"
sabota() { # <nome> <asserts que TÊM de cair> <perl -0> [mantém md5]
  local arq="$RAIZW/sab-$1.sql"
  N=$((N+1)); perl -0pe "$3" "$MIG" > "$arq"
  cmp -s "$arq" "$MIG" && { echo "SABOTAGEM $1 não mudou o arquivo"; F=$((F+1)); return 0; }
  [ -n "${4:-}" ] || perl -0pi -e "$SEM_MD5" "$arq"
  echo "$1|$2" >> "$LISTA"
}
sabota armar         "A1" 's/  UPDATE public\.nfe_recebimentos SET confirmacao_intencao_id = p_intencao_id WHERE id = p_nfe_id;\n//'
sabota guarda-status "G1 G2" 's/OR \(OLD\.confirmacao_intencao_id IS NOT NULL\n/OR (false\n/'
sabota guarda-coluna "G3 G4" 's/AND \(NEW\.confirmacao_intencao_id IS DISTINCT FROM OLD\.confirmacao_intencao_id\n/AND (false\n/'
sabota guarda-nascer "G5" "s/IF current_user <> 'postgres' AND NEW\.confirmacao_intencao_id IS NOT NULL THEN/IF false THEN/"
sabota ler-estado    "A5" "s/           'confirmacao_intencao_id', n\.confirmacao_intencao_id,\n//"
sabota ausente-passa "R3-local R3-qtd" 's/AND jsonb_array_length\(v_inc\) = 0, false\)/, false)/'
sabota integro       "R3-repetida R3-ignorar" "s/WHEN coalesce\(\(v_conf ->> 'integro'\)::boolean AND jsonb_array_length\(v_inc\) = 0, false\)/WHEN jsonb_array_length(v_inc) = 0 OR NOT (v_conf ->> 'integro')::boolean/"
sabota diferenca     "R2-qtd R2-local" "s/WHEN jsonb_array_length\(v_dif\) > 0 THEN 'divergente'\n//"
sabota recebido      'R8.leitura.com."cRecebido":"N"' "s/p_leitura -> 'cRecebido' = '\"S\"'::jsonb AND //"
sabota cancelada     'R8.leitura.com."cCancelada":"S"' "s/ AND p_leitura -> 'cCancelada' = '\"N\"'::jsonb//"
sabota conflitante   'R8.leitura.com."chaveConflitante":true' "s/AND p_leitura -> 'chaveConflitante' = 'false'::jsonb\n//"
sabota receb         'R8.leitura.com."nIdReceb":1' "s/AND p_leitura -> 'nIdReceb' = to_jsonb\(v_nfe\.omie_id_receb\)\n//"
sabota chave         'R8.leitura.com."cChaveNfe":"x"' "s/AND p_leitura -> 'cChaveNfe' = to_jsonb\(v_nfe\.chave_acesso::text\)//"
sabota contrato      'R8.leitura.com."extra":1' 's/IF v_chaves IS DISTINCT FROM c_chaves\n/IF false\n/'
sabota evidencia     "R9" 's/AND t\.execucao_id = p_execucao_id AND t\.epoca = p_epoca\) THEN\n    RAISE EXCEPTION .a recebida/AND t.epoca = p_epoca) THEN\n    RAISE EXCEPTION '"'"'a recebida/'
sabota intencao      "R10 R11" 's/ OR v_nfe\.confirmacao_intencao_id IS DISTINCT FROM p_intencao_id\n     OR v_nfe\.status IS DISTINCT FROM .efetivacao_parcial. THEN\n    RAISE EXCEPTION .NF em/ THEN\n    RAISE EXCEPTION '"'"'NF em/; s/AND x\.nfe_recebimento_id = p_nfe_id FOR UPDATE;\n  IF NOT FOUND OR c\.estado NOT IN/FOR UPDATE;\n  IF c.estado NOT IN/; s/WHERE t\.id = p_intencao_id AND t\.nfe_recebimento_id = p_nfe_id\n     AND t\.operacao = .concluir_recebimento. AND t\.fase = .intencao.\n     AND t\.detalhe ->> .conta. = upper\(v_code\) AND t\.detalhe ->> .chave. = v_nfe\.chave_acesso\n     AND t\.detalhe ->> .nIdReceb. = v_nfe\.omie_id_receb::text;/WHERE t.id = p_intencao_id;/'
# shellcheck disable=SC2016  # $1 é o grupo do perl, não do shell
sabota posse-lock    "R12" 's/(PERFORM 1|SELECT \* INTO v_nfe) FROM public\.nfe_recebimentos n\n   WHERE n\.id = p_nfe_id AND n\.efetivacao_lock_at = p_lock_ts AND/$1 FROM public.nfe_recebimentos n\n   WHERE n.id = p_nfe_id AND/g'
sabota posse-epoca   "R13" 's/SELECT \* INTO v_nfe FROM public\.nfe_recebimentos n\n   WHERE n\.id = p_nfe_id AND n\.efetivacao_lock_at = p_lock_ts AND n\.efetivacao_epoca = p_epoca/SELECT * INTO v_nfe FROM public.nfe_recebimentos n\n   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts/'
sabota ttl           "R14" "s/IF NOT FOUND OR p_lock_ts < clock_timestamp\(\) - interval '10 minutes' THEN/IF NOT FOUND THEN/"
sabota aceite-juiz   "R16" 's/IF v_nfe\.divergencia_aceita_em IS NOT NULL OR v_nfe\.confirmacao_intencao_id/IF v_nfe.confirmacao_intencao_id/'
sabota identidade    "R17" "s/\n     AND t\.detalhe ->> 'nIdReceb' = v_nfe\.omie_id_receb::text;/;/"
sabota despacho-juiz "R18" 's/IF p_despacho IS NOT NULL AND \(c\.despacho IS DISTINCT FROM p_despacho OR c\.consumido_em IS NULL\) THEN/IF false THEN/'
sabota marca         "R7" 's/IF left\(coalesce\(v_nfe\.efetivacao_erro, ..\), length\(c_marca\)\) = c_marca THEN v_erro/IF false THEN v_erro/'
sabota reserva-uma   "V2" 's/ AND x\.consumido_em IS NULL\n/\n/'
sabota reserva-velho "V3" 's/     AND x\.despacho = p_despacho AND x\.consumido_em IS NULL\n/     AND x.consumido_em IS NULL\n/'
sabota reserva-aceite "V5" 's/IF NOT FOUND OR v_nfe\.divergencia_aceita_em IS NOT NULL OR v_nfe\.status/IF NOT FOUND OR v_nfe.status/'
sabota classe        "F2" "s/IF NOT v_consumido AND p_desfecho <> 'sem_verificacao' THEN/IF false THEN/"
sabota contador      "F1 F7" "s/CASE p_desfecho WHEN 'nao_recebida' THEN 'verificacoes' ELSE 'sem_verificacao' END/'verificacoes'/"
sabota zera          "F3" "s/WHEN p_contador = 'falhas_transporte' THEN v_n ELSE 0 END/WHEN p_contador = 'falhas_transporte' THEN v_n ELSE x.falhas_transporte END/"
sabota teto          "F7 D11 C6" 's/v_n >= v_teto/false/g'
sabota uma-por-conta "D2" 's/SELECT DISTINCT ON \(upper\(w\.code\)\) x\.intencao_id/SELECT x.intencao_id/'
sabota em-voo        "D4" 's/ AND x\.despacho IS NULL AND x\.parada_em IS NULL AND/ AND x.parada_em IS NULL AND/g; s/x\.estado = .aguardando. AND x\.despacho IS NULL AND x\.parada_em IS NULL\n/x.estado = '"'"'aguardando'"'"' AND x.parada_em IS NULL\n/; s/\n         AND x\.proxima_em <= clock_timestamp\(\)//'
sabota encerrada     "D6" "s/t\.operacao = 'retomada_encerrada'\)\n       ORDER/t.operacao = 'x')\n       ORDER/; s/t\.operacao = 'retomada_encerrada'\)\n         FOR UPDATE/t.operacao = 'x')\n         FOR UPDATE/"
sabota aceita-desp   "D7" 's/ AND n\.divergencia_aceita_em IS NULL\n         AND \(n\.efet/\n         AND (n.efet/; s/         AND n\.divergencia_aceita_em IS NULL\n         AND NOT EXISTS \(SELECT 1 FROM public\.nfe_efetivacao_tentativas t\n                          WHERE t\.nfe_recebimento_id = n\.id AND t\.operacao = .retomada_encerrada.\)\n         FOR/         FOR/'
sabota bate-sem-seg  "D9" "s/    RAISE WARNING 'confirmação de NF: esperava/    UPDATE public.nfe_confirmacao_job SET ultimo_ciclo_em = clock_timestamp() WHERE job = 'despachar';\n    RAISE WARNING 'confirmação de NF: esperava/"
sabota erro-mudo     "D10 D11" "s/PERFORM public\.nfe_confirmacao_contar\(r\.intencao_id, NULL, 'falhas_transporte'[^;]*;/NULL;/"
sabota prazo-coleta  "C1 C3" "s/< clock_timestamp\(\) - interval '10 minutes'\)\n            OR/< clock_timestamp() - interval '1 minute')\n            OR/; s/IF coalesce\(x\.consumido_em, x\.despachado_em\) < clock_timestamp\(\) - interval '10 minutes'/IF coalesce(x.consumido_em, x.despachado_em) < clock_timestamp() - interval '1 minute'/"
sabota motivo-dono   "C8" "s/         AND n\.divergencia_aceita_em IS NULL\n         AND NOT EXISTS \(SELECT 1 FROM public\.nfe_efetivacao_tentativas t\n                          WHERE t\.nfe_recebimento_id = n\.id AND t\.operacao = 'retomada_encerrada'\);/;/; s/parada_avisada_em = clock_timestamp\(\)\n/parada_avisada_em = NULL\n/"
sabota fecha-aceite  "C9 C10" "s/IF v_nfe\.status IS DISTINCT FROM 'efetivacao_parcial' OR v_nfe\.divergencia_aceita_em IS NOT NULL THEN\n        UPDATE/IF false THEN\n        UPDATE/"
sabota aviso-lock    "C11" "s/WHERE n\.id = r\.nfe_recebimento_id\n         AND \(n\.efetivacao_lock_at IS NULL[^\n]*\n(         FOR UPDATE SKIP LOCKED;\n      CONTINUE WHEN NOT FOUND;\n      v_txt)/WHERE n.id = r.nfe_recebimento_id\n\$1/"
sabota vigia         "W1 W2" "s/v_dele < clock_timestamp\(\) - interval '1 hour'/false/"
sabota vigia-queda   "W3" "s/v_minha >= clock_timestamp\(\) - interval '15 minutes' AND //"
sabota vigia-dono    "W5" "s/WHERE t\.nfe_recebimento_id = x\.nfe_recebimento_id AND t\.operacao = 'retomada_encerrada'/WHERE false/"
sabota pula-trava    "K1" 's/         FOR UPDATE SKIP LOCKED;\n      CONTINUE WHEN NOT FOUND;\n      PERFORM 1/         FOR UPDATE;\n      CONTINUE WHEN NOT FOUND;\n      PERFORM 1/'
sabota acl-tabela    "L6" "s/EXECUTE format\('GRANT SELECT ON %s TO claude_ro', v_tab\);/EXECUTE format('GRANT SELECT ON %s TO claude_ro, authenticated', v_tab);/; s/IF v_fora IS NOT NULL THEN/IF false THEN/"
sabota acl-funcao    "L2" "s/IF r\.service_role THEN EXECUTE/IF true THEN EXECUTE/; s/IF v_fora <> \(CASE/IF false AND v_fora <> (CASE/"
sabota pos-job      "M0" "s/AND j\.username IS DISTINCT FROM 'postgres'/AND false/"
sabota pre-md5       "M1" 's/v_md5 NOT IN \(r\.predecessor, r\.propria\)/false/' mantem
sabota pre-autorizado "M3" "s/WHERE decisao = 'envio_autorizado'/WHERE false/"

LOTE="${LOTE:-12}"
( prova "$MIG" "CONTROLE" ctl ) > "$RAIZW/ctl.log" 2>&1 &
i=1
while IFS='|' read -r nome _; do
  ( prova "$RAIZW/sab-$nome.sql" "SABOTAGEM $nome" "s$i" ) > "$RAIZW/sab-$nome.log" 2>&1 &
  i=$((i+1)); [ $((i % LOTE)) -eq 0 ] && wait
done < "$LISTA"
wait
if grep -q '^FIM [0-9]* OK / 0 FAIL' "$RAIZW/ctl.log"; then echo "CONTROLE verde: $(tail -1 "$RAIZW/ctl.log")"
else echo "CONTROLE vermelho"; grep FAIL "$RAIZW/ctl.log" || tail -5 "$RAIZW/ctl.log"; F=$((F+1)); fi
while IFS='|' read -r nome alvos; do
  log="$RAIZW/sab-$nome.log"; falta=""
  grep -q '^FIM ' "$log" && grep -q '^  OK   B0' "$log" || falta="não terminou ou não aplicou"
  for a in $alvos; do grep -qE "^  FAIL $a( |$)" "$log" || falta="$falta $a verde"; done
  if [ -z "$falta" ]; then V=$((V+1)); echo "  vermelha $nome ($alvos)"; else F=$((F+1)); echo "  SEM DENTE $nome:$falta"; grep FAIL "$log" | head -4 | cut -c1-300 || true; fi
done < "$LISTA"
echo "SABOTAGENS ($LC_ALL): $V vermelhas / $F falhas (de $N)"
[ "$F" -eq 0 ] && [ "$V" -eq "$N" ]
