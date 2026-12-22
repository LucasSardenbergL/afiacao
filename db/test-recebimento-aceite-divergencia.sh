#!/usr/bin/env bash
# Prova PG17 de db/2026-12-22-recebimento-aceite-divergencia.sql (aceite de divergência com registro).
#   bash db/test-recebimento-aceite-divergencia.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
# A fixture é a do C2b-i (corpos e default ACL da prod): reusada até o marcador `suite() {`.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG="$RAIZ/db/2026-12-22-recebimento-aceite-divergencia.sql"
LEDGER="$RAIZ/db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql"
BASE="$RAIZ/db/test-recebimento-1-5-c2b-i-coordenacao.sh"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
for f in "$MIG" "$LEDGER" "$BASE"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
grep -q '^suite() {' "$BASE" || { echo "INFRA: marcador da fixture sumiu de $BASE"; exit 3; }
export PGPORT_TEST="${PGPORT_TEST:-5516}"
PRELUDIO="$(mktemp /tmp/aceite-preludio.XXXXXX)"
sed -e '/^suite() {/,$d' -e "s|^REPO_ROOT=.*|REPO_ROOT=\"$RAIZ\"|" -e "s|^SLUG=.*|SLUG=\"aceite-$PGPORT_TEST\"|" "$BASE" > "$PRELUDIO"
set --
# shellcheck disable=SC1090  # prelúdio extraído do teste do C2b-i, acima
. "$PRELUDIO"
rm -f "$PRELUDIO"
# shellcheck disable=SC2153  # A1, A2… vêm do prelúdio
: "${A1:?INFRA: prelúdio sem A1}" "${A2:?}" "${A3:?}" "${A6:?}" "${OB:?}" "${CC:?}" "${SQL_REAL:?}" "${AR:?}" "${CR:?}" "${SEM_TRG:?}" "${COM_TRG:?}"

MASTER="00000000-0000-0000-0000-0000000000f0"; STAFF="00000000-0000-0000-0000-0000000000f1"
E1="$(ex 1)"; E5="$(ex 5)"; E6="$(ex 6)"
IMP="$(printf 'a%.0s' $(seq 64))"; IMP2="$(printf 'b%.0s' $(seq 64))"
JUST="Conferido no Omie com o fornecedor: chegou menos"

# ── banco-modelo: três NFs que o Omie mostra recebidas e diferentes, com a execução e5 dona da NF ──
base_db
aplica() { PGOPTIONS="-c client_min_messages=warning" P -q -1 -f "$1"; }
aplica "$SQL_REAL" >/dev/null
P -q <<SQL >/dev/null
CREATE TABLE IF NOT EXISTS public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.teste_nada() RETURNS trigger LANGUAGE plpgsql AS \$f\$ BEGIN RETURN NULL; END \$f\$;
INSERT INTO public.user_roles VALUES ('$MASTER', 'master'), ('$STAFF', 'employee');
-- Leitura do Omie a partir do pedido, com o que o caso muda: {"1": {"nQtdeRecebida": 1}}.
CREATE FUNCTION public.teste_lido(p_nfe uuid, p_mod jsonb) RETURNS jsonb LANGUAGE sql STABLE AS \$f\$
  SELECT jsonb_agg(jsonb_build_object('nSequencia', i -> 'nSequencia', 'nIdProduto', i -> 'nIdProduto', 'nQtdeNFe', i -> 'quantidade_nfe',
      'nQtdeRecebida', i -> 'nQtdeRecebida', 'cUnidadeNfe', i -> 'unidade_nfe', 'cUnidadeEstoque', i -> 'unidade_estoque',
      'cIgnorarItem', 'N', 'cNaoGerarMovEstoque', 'N', 'codigoLocalEstoque', i -> 'codigo_local_estoque')
      || coalesce(p_mod -> (i ->> 'nSequencia'), '{}'))
    FROM jsonb_array_elements((SELECT detalhe -> 'itens' FROM nfe_efetivacao_tentativas
      WHERE nfe_recebimento_id = p_nfe AND fase = 'intencao' ORDER BY created_at DESC, id DESC LIMIT 1)) i \$f\$;
SQL
# A1: Concluir enviado e sem resposta, sem encerramento.
res "$A1" >/dev/null
S "SELECT $(INT 1 "$E1" alterar_recebimento "$(DET 1 "$AR")")" >/dev/null
S "SELECT $(INT 1 "$E1" concluir_recebimento "$(DET 1 "$CR")")" >/dev/null
I1="$(Pq -c "SELECT id FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A1 AND operacao='concluir_recebimento' AND fase='intencao'")"
[ "$(S "SELECT $(AUT 1 "$E1" "$I1")")" = t ] || { echo "INFRA: envio do Concluir de A1 não autorizado"; exit 3; }
# A2: Concluir provadamente não enviado e retomada ENCERRADA.
res "$A2" >/dev/null
S "SELECT $(INT 2 "$E1" alterar_recebimento "$(DET 2 "$AR")")" >/dev/null
S "SELECT $(INT 2 "$E1" concluir_recebimento "$(DET 2 "$CR")")" >/dev/null
I2="$(Pq -c "SELECT id FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A2 AND operacao='concluir_recebimento' AND fase='intencao'")"
S "SELECT $(NAO 2 "$E1" "$I2")" >/dev/null
# A3: Alterar rejeitado, sem Concluir, sem encerramento.
res "$A3" >/dev/null
S "SELECT $(INT 3 "$E1" alterar_recebimento "$(DET 3 "$AR")")" >/dev/null
P -q -c "$SEM_TRG" -c "UPDATE nfe_efetivacao_tentativas SET created_at = created_at - interval '2 hours'" -c "$COM_TRG"
for a in "$A1" "$A2" "$A3"; do solta "$a"; done
[ "$(Pq -c "SELECT ($(ENC 2))->>'encerrada'")" = true ] || { echo "INFRA: A2 não encerrou"; exit 3; }
# A6: falha sem nenhum pedido do app.
P -q -c "UPDATE nfe_recebimentos SET status='falha_efetivacao' WHERE id=$A6"
P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp(), efetivacao_epoca = efetivacao_epoca + 1 WHERE id IN ($A1,$A2,$A3,$A6)"
# A edge vê as quatro recebidas nesta execução, com a impressão IMP.
VISTA="$(S "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase,detalhe,execucao_id,epoca) SELECT id,'omie_recebida_vista',true,'resultado',jsonb_build_object('impressao','$IMP','execucao','$E5','epoca',efetivacao_epoca),'$E5',efetivacao_epoca FROM nfe_recebimentos WHERE id IN ($A1,$A2,$A3,$A6)")"
[ "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='omie_recebida_vista' AND execucao_id='$E5' AND epoca IS NOT NULL")" = 4 ] || { echo "INFRA: recebida vista não entrou: $VISTA"; exit 3; }
[ "$(Pq -c "SELECT string_agg(status, ',' ORDER BY chave_acesso) FROM nfe_recebimentos WHERE id IN ($A1,$A2,$A3,$A6)")" = "efetivacao_parcial,efetivacao_parcial,efetivacao_parcial,falha_efetivacao" ] || { echo "INFRA: status da fixture"; exit 3; }
# Forma exata da prod: o INSERT do sandbox ainda está lá até a migration do ledger.
MODELO_SEM_LEDGER=modelo0; MODELO=modelo1
pg() { "$PGBIN/$1" -p "$PORT" -h /tmp -U postgres "${@:2}"; }
pg createdb -T prove $MODELO_SEM_LEDGER
aplica "$LEDGER" >/dev/null
pg createdb -T prove $MODELO

D='{"1":{"nQtdeRecebida":99}}'
AC() { # nf [mod] [autor] [impressao] [exec] [justificativa] [lock] [época] [lido]
  local n; n="$(nf "$1")"
  # shellcheck disable=SC2016  # as aspas simples são do SQL; as variáveis expandem
  echo "aceitar_divergencia_recebimento_nfe($n, ${7:-$(LK "$n")}, ${8:-$(EP "$n")}, '${5:-$E5}'::uuid, 1, '${6:-$JUST}', '${4:-$IMP}', 1, ${9:-teste_lido($n, '${2:-$D}')}, '${3:-$MASTER}'::uuid, 'teste')"
}
# Recusa como a edge: service_role. O lido é lido antes da troca de papel.
nega() { espera_sqlstate "$1" "$2" "SET LOCAL ROLE service_role; PERFORM $3"; }
desfaz() { Pq -c BEGIN "$@" -c ROLLBACK 2>&1 | grep -vxE 'BEGIN|ROLLBACK|SET|INSERT.*|UPDATE.*|ALTER TABLE' || true; }

regua() { # um caso por linha: rótulo | integro:diferenças:inconclusivos esperado | lido
  Pq <<'SQL'
WITH p AS (SELECT '[{"nSequencia":1,"nIdProduto":501,"nQtdeRecebida":4,"unidade_estoque":"UN","unidade_nfe":"CX","quantidade_nfe":2,"codigo_local_estoque":7,"conversao_status":"ok"}]'::jsonb AS ped),
b AS (SELECT '{"nSequencia":1,"nIdProduto":501,"nQtdeRecebida":4,"cUnidadeEstoque":"UN","cUnidadeNfe":"CX","nQtdeNFe":2,"codigoLocalEstoque":7,"cIgnorarItem":"N","cNaoGerarMovEstoque":"N"}'::jsonb AS i),
c(rotulo, esperado, lido) AS (
  SELECT v.* FROM b, LATERAL (VALUES
    ('igual', 'true:0:0', jsonb_build_array(i)),
    ('unidade-caixa-espaco', 'true:0:0', jsonb_build_array(i || '{"cUnidadeEstoque":" un ","cUnidadeNfe":"cx"}')),
    ('ruido-1e-10', 'true:0:0', jsonb_build_array(i || '{"nQtdeRecebida":4.0000000001}')),
    ('borda-da-tolerancia', 'true:1:0', jsonb_build_array(i || '{"nQtdeRecebida":4.000000001}')),
    ('acima-da-tolerancia', 'true:1:0', jsonb_build_array(i || '{"nQtdeRecebida":4.00000001}')),
    ('ignorado-extra', 'true:0:0', jsonb_build_array(i, i || '{"nSequencia":2,"cIgnorarItem":"S"}')),
    ('produto', 'true:1:0', jsonb_build_array(i || '{"nIdProduto":502}')),
    ('qtd-recebida', 'true:1:0', jsonb_build_array(i || '{"nQtdeRecebida":3}')),
    ('qtd-zero-e-numero', 'true:1:0', jsonb_build_array(i || '{"nQtdeRecebida":0}')),
    ('unidade-estoque', 'true:1:0', jsonb_build_array(i || '{"cUnidadeEstoque":"KG"}')),
    ('unidade-nf', 'true:1:0', jsonb_build_array(i || '{"cUnidadeNfe":"KG"}')),
    ('qtd-nf', 'true:1:0', jsonb_build_array(i || '{"nQtdeNFe":3}')),
    ('local', 'true:1:0', jsonb_build_array(i || '{"codigoLocalEstoque":8}')),
    ('nao-movimentou', 'true:1:0', jsonb_build_array(i || '{"cNaoGerarMovEstoque":"S"}')),
    ('ausente', 'true:2:0', jsonb_build_array(i || '{"nSequencia":2}')),
    ('a-mais', 'true:1:0', jsonb_build_array(i, i || '{"nSequencia":2}')),
    ('qtd-nula', 'true:0:1', jsonb_build_array(i || '{"nQtdeRecebida":null}')),
    ('qtd-texto', 'true:0:1', jsonb_build_array(i || '{"nQtdeRecebida":"4"}')),
    ('unidade-em-branco', 'true:0:1', jsonb_build_array(i || '{"cUnidadeEstoque":"  "}')),
    ('local-sem-chave', 'true:0:1', jsonb_build_array(i - 'codigoLocalEstoque')),
    ('movimento-nulo', 'true:0:1', jsonb_build_array(i || '{"cNaoGerarMovEstoque":null}')),
    ('diferenca-e-ausente', 'true:1:1', jsonb_build_array(i || '{"nQtdeRecebida":3,"codigoLocalEstoque":null}')),
    ('lista-nula', 'false:0:1', NULL::jsonb),
    ('lista-objeto', 'false:0:1', '{}'::jsonb),
    ('lista-vazia', 'false:0:1', '[]'::jsonb),
    ('so-ignorado', 'false:0:1', jsonb_build_array(i || '{"cIgnorarItem":"S"}')),
    ('ignorar-nulo', 'false:0:1', jsonb_build_array(i || '{"cIgnorarItem":null,"nQtdeRecebida":3}')),
    ('seq-nula', 'false:0:1', jsonb_build_array(i || '{"nQtdeRecebida":3}', i || '{"nSequencia":null}')),
    ('seq-fracionada', 'false:0:1', jsonb_build_array(i, i || '{"nSequencia":1.5}')),
    ('seq-repetida', 'false:0:1', jsonb_build_array(i || '{"nQtdeRecebida":3}', i))
  ) v(rotulo, esperado, lido))
SELECT c.rotulo || '|' || c.esperado || '|' || (r ->> 'integro') || ':' || jsonb_array_length(r -> 'diferencas') || ':' || jsonb_array_length(r -> 'inconclusivos')
  FROM c, p, LATERAL nfe_confrontar_itens_recebimento(p.ped, c.lido) r;
SQL
}

prova() { # <migration> <rótulo> <banco>
  local o l n r
  PASS=0; FAIL=0; DBN="$3"
  WORK="$(dirname "$DATA")/work-$3"; mkdir -p "$WORK"
  echo "═══ $2 ═══"
  pg dropdb --if-exists "$DBN"; pg createdb -T $MODELO "$DBN"
  for o in "B0 aplica" "B1 reaplica (idempotente)"; do
    if aplica "$1" > "$WORK/mig.log" 2>&1; then ok "$o"; else bad "$o" "$(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-260)"; fi
  done

  regua > "$WORK/regua.txt" 2>&1 || true
  while IFS='|' read -r l n r; do eq "R-$l" "$r" "$n"; done < "$WORK/regua.txt"
  eq "R-total de casos" "$(grep -c '|' "$WORK/regua.txt" || true)" "30"
  # Malformado = exatamente o que a gravação da intenção recusa: os MESMOS vetores nas duas funções.
  local b="(SELECT detalhe->'itens' FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id=$A3 AND fase='intencao' LIMIT 1)"
  local -a mal=("'[]'::jsonb" "'{}'::jsonb" "'[1]'::jsonb" "'[{\"nSequencia\":1}]'::jsonb" "$b || $b"
    "jsonb_set($b,'{0,nSequencia}','1.5')" "jsonb_set($b,'{0,nSequencia}','0')" "jsonb_set($b,'{0,nQtdeRecebida}','\"5\"')" "jsonb_set($b,'{0,unidade_nfe}','null')")
  for o in "${!mal[@]}"; do
    espera_sqlstate "R-malformado $o na régua" 22023 "PERFORM nfe_confrontar_itens_recebimento(${mal[$o]}, '[]')"
    espera_sqlstate "R-malformado $o na intenção" RCB15 "PERFORM $(INT 3 "$E5" alterar_recebimento "$(DET 3 "$AR" "${mal[$o]}")")"
  done
  eq "R-pedido-em-branco é inconclusivo" "$(Pq -c "SELECT (r->>'integro') || ':' || jsonb_array_length(r->'diferencas') || ':' || jsonb_array_length(r->'inconclusivos') FROM (SELECT nfe_confrontar_itens_recebimento(jsonb_set($b,'{0,unidade_nfe}','\" \"'), teste_lido($A3,'{}')) r) x")" "true:0:1"

  # Recusas, uma por portão.
  nega "N1 autor employee" RCB25 "$(AC 1 "$D" "$STAFF")"
  nega "N2 justificativa curta" 22023 "$(AC 1 "$D" "$MASTER" "$IMP" "$E5" 'ok')"
  nega "N3 sem pedido do app" RCB27 "$(AC 6 "$D" "$MASTER" "$IMP" "$E5" "$JUST" '' '' "'[]'::jsonb")"
  nega "N4 impressão de outros números" RCB28 "$(AC 1 "$D" "$MASTER" "$IMP2")"
  nega "N5 leitura de outra execução" RCB28 "$(AC 1 "$D" "$MASTER" "$IMP" "$E6")"
  nega "N6 campo ausente" RCB29 "$(AC 1 '{"1":{"codigoLocalEstoque":null}}')"
  nega "N7 diferença provada com campo ausente" RCB29 "$(AC 1 '{"1":{"nQtdeRecebida":99,"codigoLocalEstoque":null}}')"
  nega "N8 lista vazia" RCB29 "$(AC 1 "$D" "$MASTER" "$IMP" "$E5" "$JUST" '' '' "'[]'::jsonb")"
  nega "N9 bate com o pedido" RCB33 "$(AC 1 '{}')"
  espera_sqlstate "N10 pedido há menos de 30 min" RCB27 "$SEM_TRG; UPDATE nfe_efetivacao_tentativas SET created_at = clock_timestamp() - interval '29 minutes' WHERE id='$I1'; $COM_TRG; PERFORM $(AC 1)"
  espera_sqlstate "N11 pedido de outro recebimento" RCB29 "$SEM_TRG; UPDATE nfe_efetivacao_tentativas SET detalhe = detalhe || '{\"nIdReceb\":1}' WHERE id='$I1'; $COM_TRG; PERFORM $(AC 1)"
  espera_sqlstate "N12 status que não retoma" RCB26 "UPDATE nfe_recebimentos SET status='conferido' WHERE id=$A1; PERFORM $(AC 1)"
  eq "N13 lock alheio → nulo" "$(Pq -c "SELECT ($(AC 1 "$D" "$MASTER" "$IMP" "$E5" "$JUST" "now()")) IS NULL")" "t"
  eq "N14 época alheia → nulo" "$(Pq -c "SELECT ($(AC 1 "$D" "$MASTER" "$IMP" "$E5" "$JUST" '' "$(EP "$A1") + 1")) IS NULL")" "t"
  eq "N15 lock com mais de 7 min → nulo" "$(desfaz -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '8 minutes' WHERE id=$A1" -c "SELECT ($(AC 1)) IS NULL")" "t"
  eq "N16 nenhuma recusa deixou rastro" "$(Pq -c "SELECT (SELECT count(*) FROM nfe_divergencia_aceita) || ':' || (SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='divergencia_aceita')")" "0:0"

  # Aceites, um por cenário aprovado.
  eq "P1 concluída sem encerrar" "$(S "SELECT r->>'status' || ':' || (r->>'concluir_sem_desfecho') || ':' || jsonb_array_length(r->'diferencas') FROM (SELECT $(AC 1) r) s")" "efetivado:true:1"
  eq "P2 encerrada, Concluir não enviado" "$(S "SELECT r->>'status' || ':' || (r->>'concluir_sem_desfecho') FROM (SELECT $(AC 2) r) s")" "efetivado:false"
  eq "P3 Alterar sem Concluir, sem encerrar" "$(S "SELECT r->>'status' || ':' || (r->>'concluir_sem_desfecho') FROM (SELECT $(AC 3) r) s")" "efetivado:false"
  eq "P4 encerramento registrado" "$(Pq -c "SELECT string_agg(retomada_encerrada::text, ',' ORDER BY n.chave_acesso) FROM nfe_divergencia_aceita d JOIN nfe_recebimentos n ON n.id=d.nfe_recebimento_id")" "false,true,false"
  eq "P5 um relógio, erro limpo, lock mantido" "$(Pq -c "SELECT bool_and(n.status='efetivado' AND n.efetivado_at=d.aceito_em AND n.divergencia_aceita_em=d.aceito_em AND n.efetivacao_erro IS NULL AND n.efetivacao_lock_at IS NOT NULL) FROM nfe_divergencia_aceita d JOIN nfe_recebimentos n ON n.id=d.nfe_recebimento_id")" "t"
  eq "P6 quem, por quê, pedido e lido" "$(Pq -c "SELECT aceito_por || ':' || (justificativa='$JUST') || ':' || (itens->0->'lido'->>'nQtdeRecebida') || ':' || ((itens->0->'pedido'->>'nQtdeRecebida')::numeric <> 99) || ':' || (intencao_id='$I1') FROM nfe_divergencia_aceita WHERE nfe_recebimento_id=$A1")" "$MASTER:true:99:true:true"
  eq "P7 ledger: aceite, nunca reconciliado" "$(Pq -c "SELECT count(*) FILTER (WHERE operacao='divergencia_aceita' AND epoca IS NOT NULL AND execucao_id='$E5') || ':' || count(*) FILTER (WHERE operacao='reconciliado') FROM nfe_efetivacao_tentativas")" "3:0"
  pend "$A1" "$E5" >/dev/null
  eq "P8 a leitura da edge traz o aceite" "$(S "SELECT ler_estado_efetivacao_nfe($A1, $(LK "$A1"), '$E5')::text LIKE '%divergencia_aceita%'")" "t"
  nega "P9 segundo aceite" RCB26 "$(AC 1)"

  # Guardas depois do aceite.
  nega "G1 reconciliado com sucesso em NF aceita" RCB33 "1; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase) VALUES ($A1,'reconciliado',true,'resultado')"
  nega "G2 aceite direto no ledger" RCB05 "1; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase) VALUES ($A6,'divergencia_aceita',true,'resultado')"
  nega "G3 NF aceita não sai de efetivado" REC25 "1; UPDATE nfe_recebimentos SET status='efetivacao_parcial' WHERE id=$A1"
  nega "G4 data de efetivação fixa" REC25 "1; UPDATE nfe_recebimentos SET efetivado_at=now() WHERE id=$A1"
  nega "G5 marca não se apaga" REC25 "1; UPDATE nfe_recebimentos SET divergencia_aceita_em=NULL WHERE id=$A1"
  nega "G6 marca não se forja" REC25 "1; UPDATE nfe_recebimentos SET divergencia_aceita_em=now() WHERE id=$A6"
  S "UPDATE nfe_recebimentos SET efetivacao_lock_at=NULL WHERE id=$A1" >/dev/null
  eq "G7 a edge ainda solta o lock" "$(Pq -c "SELECT efetivacao_lock_at IS NULL FROM nfe_recebimentos WHERE id=$A1")" "t"
  espera_sqlstate "G8 registro imutável (UPDATE)" RCB10 "UPDATE nfe_divergencia_aceita SET justificativa = justificativa || 'x'"
  espera_sqlstate "G9 registro imutável (DELETE)" RCB10 "DELETE FROM nfe_divergencia_aceita"
  nega "G10 linha de aceite no ledger imutável" REC27 "1; UPDATE nfe_efetivacao_tentativas SET sucesso=false WHERE operacao='divergencia_aceita'"

  # Acesso.
  nega "A1 service_role não grava o registro direto" 42501 "1; INSERT INTO nfe_divergencia_aceita SELECT * FROM nfe_divergencia_aceita LIMIT 0"
  nega "A2 régua fechada para a edge" 42501 "nfe_confrontar_itens_recebimento('[]','[]')"
  espera_sqlstate "A3 tela não chama a RPC" 42501 "SET LOCAL ROLE authenticated; PERFORM aceitar_divergencia_recebimento_nfe(NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)"
  espera_sqlstate "A4 anon não lê o registro" 42501 "SET LOCAL ROLE anon; PERFORM 1 FROM nfe_divergencia_aceita"
  eq "A5 tela lê do próprio armazém" "$(desfaz -c "SET LOCAL teste.armazens='$OB'" -c "SET LOCAL ROLE authenticated" -c "SELECT count(*) FROM nfe_divergencia_aceita")" "3"
  eq "A6 e não do alheio" "$(desfaz -c "SET LOCAL teste.armazens='$CC'" -c "SET LOCAL ROLE authenticated" -c "SELECT count(*) FROM nfe_divergencia_aceita")" "0"
  eq "A7 sandbox_exec fora do registro" "$(Pq -c "SELECT has_table_privilege('sandbox_exec','nfe_divergencia_aceita','SELECT') OR has_any_column_privilege('sandbox_exec','nfe_divergencia_aceita','INSERT')")" "f"
  espera_sqlstate "A8 truncate recusado" RCB04 "TRUNCATE nfe_divergencia_aceita"

  # PRÉ: corpo que esta migration não conhece, e ordem com a do ledger.
  P -q -c "DO \$d\$ BEGIN EXECUTE replace(pg_get_functiondef('ler_estado_efetivacao_nfe'::regproc), 'divergencia_aceita', 'divergencia_aceita_c2b_ii'); END \$d\$"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M1 reaplicar sobre corpo posterior aborta" "$l:$(grep -c 'PRE FALHOU: corpo vivo de public.ler_estado' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"; pg createdb -T $MODELO_SEM_LEDGER "$DBN"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M2 antes da migration do ledger aborta" "$l:$(grep -c 'ainda insere no ledger' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"
  echo "FIM $PASS OK / $FAIL FAIL"
}

if [ "$FALSIFICAR" = 0 ]; then
  prova "$MIG" "aceite de divergência" p0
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
sabota autor        "N1" 's/ AND u\.role = .master.::public\.app_role//'
sabota posse        "N13" 's/ AND n\.efetivacao_lock_at = p_lock_ts//'
sabota epoca        "N14" 's/n\.efetivacao_lock_at = p_lock_ts AND n\.efetivacao_epoca = p_epoca/n.efetivacao_lock_at = p_lock_ts/'
sabota idade-lock   "N15" "s/ OR p_lock_ts < clock_timestamp\(\) - interval '7 minutes'//"
sabota status       "N12" "s/v_nfe\.status NOT IN \('efetivacao_parcial', 'falha_efetivacao'\)/false/"
sabota espera       "N10" "s/interval '30 minutes'/interval '5 minutes'/"
sabota identidade   "N11" "s/ AND t\.detalhe ->> 'nIdReceb' = v_nfe\.omie_id_receb::text//"
sabota impressao    "N4" "s/ AND t\.detalhe ->> 'impressao' = p_impressao//"
sabota execucao     "N5" 's/t\.execucao_id = p_execucao_id AND t\.epoca/t.epoca/'
sabota inconclusiva "N6 N7 N8" "s/IF NOT \(v_conf ->> 'integro'\)::boolean OR jsonb_array_length\(v_conf -> 'inconclusivos'\) > 0 THEN/IF false THEN/"
sabota sem-diferenca "N9" "s/IF jsonb_array_length\(v_conf -> 'diferencas'\) = 0 THEN/IF false THEN/"
sabota desfecho     "P2" "s/\n       AND NOT EXISTS \(SELECT 1 FROM public\.nfe_concluir_decisao d[^\n]*//"
sabota relogio      "P5" "s/efetivado_at = v_agora/efetivado_at = now()/"
sabota tolerancia   "R-ruido-1e-10" 's/c_eps constant double precision := 1e-9/c_eps constant double precision := 0/'
sabota borda        "R-borda-da-tolerancia" 's/abs\(v_a::double precision - v_b::double precision\) <= c_eps/abs(v_a::numeric - v_b::numeric) <= c_eps::numeric/'
sabota unidade      "R-unidade-caixa-espaco" 's/upper\(btrim\(v_a\)\) = upper\(btrim\(v_b\)\)/v_a = v_b/'
sabota repetida     "R-seq-repetida" 's/IF v_lid \? v_seq THEN/IF false THEN/'
sabota ignorar      "R-ignorar-nulo" "s/IF jsonb_typeof\(v_el -> 'cIgnorarItem'\) IS DISTINCT FROM 'string' OR v_el ->> 'cIgnorarItem' NOT IN \('S', 'N'\) THEN/IF false THEN/"
sabota em-branco    "R-pedido-em-branco" "s/ELSIF v_p IS NOT NULL AND btrim\(v_p ->> v_c\[1\]\) = '' THEN/ELSIF false THEN/"
sabota movimento    "R-nao-movimentou" "s/ELSIF v_l ->> 'cNaoGerarMovEstoque' = 'S' THEN/ELSIF false THEN/"
sabota a-mais       "R-a-mais" 's/IF v_p IS NULL THEN/IF false THEN/'
sabota reconciliado "G1" "s/IF NEW\.operacao = 'reconciliado' AND NEW\.sucesso IS TRUE/IF false/"
sabota ledger-rpc   "G2" "s/IF NEW\.operacao = 'divergencia_aceita' THEN/IF false THEN/"
sabota marca        "G5 G6" 's/OR \(TG_OP = .UPDATE. AND NEW\.divergencia_aceita_em IS DISTINCT FROM OLD\.divergencia_aceita_em\)//'
sabota final        "G3 G4" 's/OLD\.divergencia_aceita_em IS NOT NULL\n/false\n/'
sabota ledger-imut  "G10" "s/c_imutaveis constant text\[\] := ARRAY\[([^\]]*),\s*'divergencia_aceita'\]/c_imutaveis constant text[] := ARRAY[\$1]/"
sabota historico    "P8" "s/(\n +)'divergencia_aceita'\)/\$1'nenhuma')/"
sabota imutavel     "G8 G9" "s/RAISE EXCEPTION 'aceite de diverg[^;]*;/RETURN coalesce(NEW, OLD);/"
sabota truncate     "A8" 's/BEFORE TRUNCATE ON public\.nfe_divergencia_aceita\n/AFTER INSERT ON public.nfe_divergencia_aceita\n/; s/EXECUTE FUNCTION public\.nfe_efetivacao_recusa_truncate\(\)/EXECUTE FUNCTION public.teste_nada()/'
sabota policy       "A6" 's/FOR SELECT TO authenticated USING \(public\.recebimento_pode_nfe\(nfe_recebimento_id\)\)/FOR SELECT TO authenticated USING (true)/'
sabota pre-md5      "M1" 's/v_md5 NOT IN \(r\.predecessor, r\.propria\)/false/' mantem
sabota pre-ledger   "M2" "s/IF has_any_column_privilege\(v_papel, 'public\.nfe_efetivacao_tentativas', 'INSERT'\) THEN/IF false THEN/"

( prova "$MIG" "CONTROLE" ctl ) > "$RAIZW/ctl.log" 2>&1 &
i=1
while IFS='|' read -r nome _; do
  ( prova "$RAIZW/sab-$nome.sql" "SABOTAGEM $nome" "s$i" ) > "$RAIZW/sab-$nome.log" 2>&1 &
  i=$((i+1)); [ $((i % 4)) -eq 0 ] && wait
done < "$LISTA"
wait
if grep -q '^FIM [0-9]* OK / 0 FAIL' "$RAIZW/ctl.log"; then echo "CONTROLE verde: $(tail -1 "$RAIZW/ctl.log")"
else echo "CONTROLE vermelho"; grep FAIL "$RAIZW/ctl.log" || tail -5 "$RAIZW/ctl.log"; F=$((F+1)); fi
while IFS='|' read -r nome alvos; do
  log="$RAIZW/sab-$nome.log"; falta=""
  grep -q '^FIM ' "$log" && grep -q '^  OK   B0' "$log" || falta="não terminou ou não aplicou"
  for a in $alvos; do grep -qE "^  FAIL $a( |$)" "$log" || falta="$falta $a verde"; done
  if [ -z "$falta" ]; then V=$((V+1)); echo "  vermelha $nome ($alvos)"; else F=$((F+1)); echo "  SEM DENTE $nome:$falta"; grep FAIL "$log" | head -4 || true; fi
done < "$LISTA"
echo "SABOTAGENS ($LC_ALL): $V vermelhas / $F falhas (de $N)"
[ "$F" -eq 0 ] && [ "$V" -eq "$N" ]
