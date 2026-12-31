#!/usr/bin/env bash
# PROVA — pedido em falha_envio cujos SKUs já estão em pedido mais novo não pode ser reenviado
# (20261224190000_reposicao_falha_recomprada.sql + 20261224230000, código substituído + 20261224233000, disparo sem desfecho).
#
# Reproduz a compra em dobro com o gerador de oportunidade vivo (74 un novas + 98 antigas), mostra a trava, os reenvios que
# seguem livres e a RLS; por fim, sabotagens, uma por vez, cada uma com o resultado errado que declara e a função restaurada.
#
# Rodar: bash db/test-falha-recomprada.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5653}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG_ANT="$REPO_ROOT/supabase/migrations/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_V1="$REPO_ROOT/supabase/migrations/20261224190000_reposicao_falha_recomprada.sql"
MIG_V2="$REPO_ROOT/supabase/migrations/20261224230000_reposicao_falha_recomprada_codigo_substituido.sql"
MIG="$REPO_ROOT/supabase/migrations/20261224233000_reposicao_falha_recomprada_disparo_sem_desfecho.sql"
TOTAL_ESPERADO=59

# shellcheck disable=SC1091  # schema, semente e leituras comuns
. "$REPO_ROOT/db/lib/oportunidade-base.sh"
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_ANT" >/dev/null
P -q -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO authenticated; GRANT USAGE ON SCHEMA auth TO authenticated;"
# os ids da semente são altos; como na prod, o pedido gerado depois tem id maior
P -q -c "SELECT setval(pg_get_serial_sequence('public.pedido_compra_sugerido', 'id'), 10000);" >/dev/null
# colunas, tipos e UNIQUE da prod (psql-ro 2026-12-24); o guard contra cadeia não é assunto daqui
P -q -c "CREATE TABLE IF NOT EXISTS public.sku_substituicao (id bigserial PRIMARY KEY, empresa text NOT NULL, sku_codigo_antigo text NOT NULL, sku_codigo_novo text NOT NULL, acao_parametros text NOT NULL, data_substituicao date NOT NULL, status text NOT NULL DEFAULT 'pendente', UNIQUE (empresa, sku_codigo_antigo, status)); GRANT SELECT ON public.sku_substituicao TO authenticated;" >/dev/null
aplica_so() { PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$1" >/dev/null; }
# as anteriores antes: a PRE de cada uma só aceita a predecessora ou ela mesma, nunca uma sabotada
aplica() { aplica_so "$MIG_V1"; aplica_so "$MIG_V2"; aplica_so "${1:-$MIG}"; }
aplica

# ── leituras ──
DIA=2025-03-24; T="${DIA}T15:00:00Z"
# bloqueado|pedidos novos (só os da semente; os gerados viram G)|skus
TRAVA() { printf "SELECT coalesce((SELECT bloqueado || '|' || array_to_string(ARRAY(SELECT CASE WHEN n BETWEEN 9000 AND 9999 THEN n::text ELSE 'G' END FROM unnest(pedidos_novos) n), ',') || '|' || array_to_string(skus, ',') FROM public.reposicao_falha_recomprada(ARRAY[%s]::bigint[])), 'sem linha')" "$1"; }
# o que os dois pedidos do SKU comprariam se ambos fossem disparados
dobro() { Ler "$T" "$(gera $DIA)" "SELECT sum(trim_scale(i.qtde_final)) FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id WHERE i.sku_codigo_omie = '7614' AND p.status IN ('falha_envio', 'pendente_aprovacao')"; }
apos_ciclo() { Ler "$T" "$(gera $DIA)" "$(TRAVA "$1")"; }
NOVO() { printf "INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, split_parent_id) VALUES (%s, '%s', 'FORN F', '%s', '%s', 'normal', %s); INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha) VALUES (%s, '%s', %s, %s, 50, 1)" "$1" "${5:-OBEN}" "$DIA" "$2" "${6:-NULL}" "$1" "$3" "$4" "$4"; }
# <mudança no antigo 9115 ou SELECT 1> <novo...>: falha de 5 dias, SKU 7615
com() { local m="$1"; shift; Ler "$T" "$REPLICA" "$m" "$@" "$(TRAVA 9115)"; }
ANT() { printf "UPDATE public.pedido_compra_sugerido SET %s WHERE id = 9115" "$1"; }
NADA="SELECT 1 WHERE false"
status_novos() { local s; for s in pendente_aprovacao bloqueado_guardrail aprovado_aguardando_disparo falha_envio disparado disparado_simulado concluido_recebido cancelado cancelado_humano expirado_sem_aprovacao split_em_filhos; do
  com "$NADA" "$(NOVO 9901 $s 7615 5)" | cut -c1; done | tr -d '\n'; }
sinais() { local m; for m in "portal_protocolo = 'PR9'" "omie_pedido_compra_numero = '9'" "omie_pedido_compra_id = '9'" "disparo_claim_em = '2025-03-19T15:00:00Z'" \
  "status_envio_portal = 'enviando_portal'" "status_envio_portal = 'sucesso_portal'" "status_envio_portal = 'enviado_portal'" "status_envio_portal = 'aceito_portal_sem_protocolo'" "status_envio_portal = 'indeterminado_requer_conciliacao'"; do
  com "$(ANT "$m")" "$(NOVO 9901 disparado 7615 5)" | cut -c1; done | tr -d '\n'; }
sem_envio() { local m; for m in "status_envio_portal = NULL" "status_envio_portal = 'nao_aplicavel'" "status_envio_portal = 'pendente_envio_portal'" "status_envio_portal = 'erro_retentavel'" "status_envio_portal = 'erro_nao_retentavel'" \
  "status_envio_portal = 'falha_envio_portal'" "portal_protocolo = ' '"; do com "$(ANT "$m")" "$(NOVO 9901 disparado 7615 5)" | cut -c1; done | tr -d '\n'; }
EQUIV() { printf "INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base, fornecedor_nome, ativo) SELECT 'oben', '00000000-0000-0000-0000-0000000000aa', s, 'L', 1, 'FORN F', %s FROM unnest(ARRAY['7615', '7601']) s" "$1"; }
galao() { com "$(EQUIV "$1")" "$(NOVO 9901 disparado 7601 5)"; }
# <antigo> <novo> [status] [ação] [empresa]
SUBST() { printf "INSERT INTO public.sku_substituicao (empresa, sku_codigo_antigo, sku_codigo_novo, acao_parametros, data_substituicao, status) VALUES ('%s', '%s', '%s', '%s', '2025-03-01', '%s')" "${5:-OBEN}" "$1" "$2" "${4:-consolidar_demanda}" "${3:-aplicada}"; }
trocado() { com "$(SUBST "$@")" "$(NOVO 9901 pendente_aprovacao 7601 5)"; }   # o novo pedido é do 7601
# 7615 virou 7699, e o novo pedido traz o 7601, outra embalagem do 7699
troca_galao() { com "$(SUBST 7615 7699)" "$(EQUIV true | sed "s/'7615', '7601'/'7699', '7601'/")" "$(NOVO 9901 disparado 7601 5)"; }
# 9115 com disparo sem desfecho: mesmo código (novo pendente) / outra embalagem / código substituto
CLAIM="UPDATE public.pedido_compra_sugerido SET disparo_claim_em = '2025-03-19T15:00:00Z', disparo_claim_por = 'producao@x' WHERE id = 9115"
sem_desfecho() { com "$CLAIM" "$(NOVO 9901 pendente_aprovacao 7615 5)"; com "$CLAIM" "$(EQUIV true)" "$(NOVO 9901 disparado 7601 5)"; com "$CLAIM" "$(SUBST 7615 7601)" "$(NOVO 9901 pendente_aprovacao 7601 5)"; }
irmao() { com "$(ANT "split_parent_id = $1")" "$(NOVO 9901 aprovado_aguardando_disparo 7615 5 OBEN "$2")"; }
logado() { Ler "$T" "$REPLICA" "$(NOVO 9901 pendente_aprovacao 7615 5)" "INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-0000-0000-000000000009', '$1')" \
  "CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT '00000000-0000-0000-0000-000000000009'::uuid \$f\$" "SET LOCAL ROLE authenticated" "$(TRAVA 9115)"; }
# pelo SQLSTATE: o texto do erro muda com o locale
anon() { PGOPTIONS="-c test.agora=$T" P -tAq -v VERBOSITY=sqlstate -c BEGIN -c "SET LOCAL ROLE anon" -c "$(TRAVA 9115)" 2>&1 | grep -c " 42501$" || true; }

echo "── a compra em dobro e a trava"
eq A1 "o ciclo recompra o SKU do pedido que falhou há 12 dias: os dois somam" "$(dobro)" 172
eq A2 "a trava pega o antigo e aponta o novo, ainda PENDENTE" "$(apos_ciclo 9114)" "true|G|7614"
eq A3 "motor normal: falha de 5 dias, novo pendente" "$(com "$NADA" "$(NOVO 9901 pendente_aprovacao 7615 5)")" "true|9901|7615"
eq A4 "dois pedidos novos: os dois saem na mensagem" "$(com "$NADA" "$(NOVO 9901 disparado 7615 5)" "$(NOVO 9902 pendente_aprovacao 7615 5)")" "true|9901,9902|7615"
eq A5 "status do novo: os 7 ativos travam, os 4 encerrados não" "$(status_novos)" tttttttffff
eq A6 "sem envio, inclusive portal NULL e protocolo em branco: trava" "$(sem_envio)" ttttttt
eq A7 "o novo tem outra embalagem do mesmo grupo" "$(galao true)" "true|9901|7615"
eq A8 "código substituído: o novo pedido vem pelo código NOVO" "$(trocado 7615 7601)" "true|9901|7615"
eq A9 "o novo pedido traz outra embalagem do código NOVO" "$(troca_galao)" "true|9901|7615"
eq A10 "com substituição, o mesmo código continua travando" "$(com "$(SUBST 7615 7699)" "$(NOVO 9901 disparado 7615 5)")" "true|9901|7615"
aplica_so "$MIG_V1"; aplica_so "$MIG_V2"
eq A11 "ANTES: com disparo sem desfecho, os três reenvios passavam" "$(sem_desfecho)" "$(printf 'false||\nfalse||\nfalse||')"
aplica
eq A12 "DEPOIS: mesmo código, outra embalagem e código substituto travam" "$(sem_desfecho)" "$(printf 'true|9901|7615\ntrue|9901|7615\ntrue|9901|7615')"
eq A13 "a trava só lê: o claim continua aberto" "$(Ler "$T" "$REPLICA" "$CLAIM" "$(NOVO 9901 disparado 7615 5)" "$(TRAVA 9115)" "SELECT count(*) FROM public.pedido_compra_sugerido WHERE id = 9115 AND disparo_claim_em IS NOT NULL AND status = 'falha_envio'" | tail -1)" 1
echo "── reenvio que segue livre"
eq B1 "falha recente sem pedido mais novo" "$(com "$NADA")" "false||"
eq B2 "o novo é de outro SKU" "$(com "$NADA" "$(NOVO 9901 disparado 7601 5)")" "false||"
eq B3 "o outro pedido é mais ANTIGO" "$(com "$NADA" "$(NOVO 9001 disparado 7615 5)")" "false||"
eq B4 "o novo é de outra empresa" "$(com "$NADA" "$(NOVO 9901 disparado 7615 5 COLACOR)")" "false||"
eq B5 "o item do novo foi zerado" "$(com "$NADA" "$(NOVO 9901 disparado 7615 0)")" "false||"
eq B6 "com protocolo, PO ou portal em curso, segue livre; o disparo sem desfecho (4º) trava" "$(sinais)" ffftfffff
eq B16 "disparo sem desfecho e nenhum pedido mais novo: reenviar é a recuperação" "$(com "$CLAIM")" "false||"
eq B7 "grupo de embalagem desativado" "$(galao false)" "false||"
eq B8 "lote irmão do mesmo pedido dividido" "$(irmao 9000 9000)" "false||"
eq B9 "lote de OUTRO pedido dividido trava" "$(irmao 9000 9005)" "true|9901|7615"
eq B10 "pedido aprovado não é assunto desta trava" "$(com "$(ANT "status = 'aprovado_aguardando_disparo'")" "$(NOVO 9901 disparado 7615 5)")" "false||"
eq B11 "pedido inexistente: sem linha (a edge recusa)" "$(Ler "$T" "$(TRAVA 1)")" "sem linha"
eq B12 "substituição pendente, revertida ou de outra ação" "$(trocado 7615 7601 pendente; trocado 7615 7601 revertida; trocado 7615 7601 aplicada herdar)" "$(printf 'false||\nfalse||\nfalse||')"
eq B13 "substituição de outra empresa" "$(trocado 7615 7601 aplicada consolidar_demanda COLACOR)" "false||"
eq B14 "sentido inverso: falhou o código NOVO, o outro pedido é do antigo" "$(trocado 7601 7615)" "false||"
eq B15 "substituído, mas sem pedido mais novo" "$(com "$(SUBST 7615 7601)")" "false||"
echo "── acesso"
eq C1 "master logado, sob RLS" "$(logado master)" "true|9901|7615"
eq C2 "cliente logado não vê" "$(logado customer)" "sem linha"
eq C3 "anon não executa" "$(anon)" 1

echo "── sabotagens"
sabota() {   # <id> <texto> <novo texto> <comando> <resultado errado>
  python3 - "$MIG" "$TMPD/sab.sql" "$2" "$3" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
assert s.count(sys.argv[3]) == 1, "sabotagem nao casou 1x: " + sys.argv[3]
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(sys.argv[3], sys.argv[4]))
PY
  aplica "$TMPD/sab.sql"
  eq "$1" "sabotado: $2" "$(eval "$4")" "$5"
  aplica
}
# shellcheck disable=SC2016  # o último-mas-um argumento é TEXTO: expande no eval, depois de sabotar
{
sabota S1 "AND n.id > f.id" "AND n.id <> f.id" 'com "$NADA" "$(NOVO 9001 disparado 7615 5)"' "true|9001|7615"
sabota S2 "'pendente_aprovacao', 'bloqueado_guardrail', 'aprovado" "'aprovado" "apos_ciclo 9114" "false||"
sabota S3 "'aprovado_aguardando_disparo', 'falha_envio'," "'aprovado_aguardando_disparo'," status_novos tttftttffff
sabota S4 "r ON f.status = 'falha_envio'" "r ON f.status = 'falha_envio' AND f.disparo_claim_por IS NULL" sem_desfecho "$(printf 'false||\nfalse||\nfalse||')"
sabota S5 "     AND NULLIF(btrim(f.portal_protocolo), '') IS NULL" "" sinais tfftfffff
sabota S6 "COALESCE(f.status_envio_portal, 'nao_aplicavel')" "f.status_envio_portal" sem_envio ftttttf
sabota S7 "'erro_retentavel', " "" sem_envio tttfttt
sabota S8 "lower(f.empresa)" "f.empresa" "galao true" "false||"
sabota S9 "par.grupo_id = meu.grupo_id AND par.ativo" "par.grupo_id = meu.grupo_id" 'com "$(EQUIV true)" "UPDATE public.sku_embalagem_equivalencia SET ativo = false WHERE sku_codigo_omie = '"'7601'"'" "$(NOVO 9901 disparado 7601 5)"' "true|9901|7615"
sabota S10 "      AND (f.split_parent_id IS NULL OR n.split_parent_id IS DISTINCT FROM f.split_parent_id)" "" "irmao 9000 9000" "true|9901|7615"
sabota S11 "      AND COALESCE(ni.qtde_final, ni.qtde_sugerida) > 0" "" 'com "$NADA" "$(NOVO 9901 disparado 7615 0)"' "true|9901|7615"
sabota S12 "      AND n.empresa = f.empresa" "" 'com "$NADA" "$(NOVO 9901 disparado 7615 5 COLACOR)"' "true|9901|7615"
sabota S13 "r ON f.status = 'falha_envio'" "r ON true" 'com "$(ANT "status = '"'aprovado_aguardando_disparo'"'")" "$(NOVO 9901 disparado 7615 5)"' "true|9901|7615"
sabota S14 "      SELECT s.sku_codigo_novo" "      SELECT s.sku_codigo_antigo" "trocado 7615 7601" "false||"
sabota S15 "s.status = 'aplicada' AND " "" "trocado 7615 7601 revertida" "true|9901|7615"
sabota S16 " AND s.acao_parametros = 'consolidar_demanda'" "" "trocado 7615 7601 aplicada herdar" "true|9901|7615"
sabota S17 "s.empresa = f.empresa AND " "" "trocado 7615 7601 aplicada consolidar_demanda COLACOR" "true|9901|7615"
sabota S18 "meu.sku_codigo_omie = c.sku)" "meu.sku_codigo_omie = fi.sku_codigo_omie)" troca_galao "false||"
}
# (S6: o caso do protocolo em branco também tem portal NULL)
# a postcondição aborta a migration, e a função anterior segue no lugar
post() { sed "$1" "$MIG" > "$TMPD/post.sql"; if cmp -s "$MIG" "$TMPD/post.sql"; then echo "sed nao casou"; return; fi
  PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$TMPD/post.sql" 2>&1 | grep -c "POS: $2" || true; }
eq P1 "postcondição: anon com EXECUTE" "$(P -q -c "GRANT EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]) TO anon"; post "s/^REVOKE ALL ON FUNCTION.*//" "anon executa")" 1
aplica
eq P2 "postcondição: SECURITY DEFINER" "$(post "s/^ STABLE$/ STABLE SECURITY DEFINER/" "reposicao_falha_recomprada nao pode")" 1
aplica
eq P3 "pré-condição: função viva que não é a revisada" "$(P -q -c "CREATE OR REPLACE FUNCTION public.reposicao_falha_recomprada(p_pedido_ids bigint[]) RETURNS TABLE(pedido_id bigint, bloqueado boolean, pedidos_novos bigint[], skus text[]) LANGUAGE sql STABLE AS 'SELECT 1::bigint, false, NULL::bigint[], NULL::text[]'"; PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" 2>&1 | grep -c "PRE: reposicao_falha_recomprada viva" || true)" 1
aplica; aplica_so "$MIG"
eq P4 "reaplicar sobre ela mesma passa, e a trava vale" "$(trocado 7615 7601)" "true|9901|7615"
eq P5 "postcondição: a isenção do disparo sem desfecho não volta calada" "$(post "s/  ) r ON f.status = 'falha_envio'/  ) r ON f.status = 'falha_envio' AND f.disparo_claim_em IS NULL/" "reposicao_falha_recomprada ainda isenta")" 1
aplica
echo "── restaurada"
eq Z1 "a trava voltou" "$(apos_ciclo 9114)" "true|G|7614"
eq Z2 "a conciliação voltou" "$(sinais)" ffftfffff
eq Z4 "o código substituído segue travando" "$(trocado 7615 7601)" "true|9901|7615"
eq Z3 "o reenvio legítimo voltou" "$(com "$NADA")" "false||"

echo "PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$TOTAL_ESPERADO" ]; then echo "PROVA VERMELHA"; exit 1; fi
echo "PROVA VERDE"
