#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — agente de pedido por WhatsApp, fatia F1.1: tabelas, configuração dormente, cliente com origem e expurgo.
# Migration sob prova: 20261226233915_agente_pedido_fundacao.sql, sobre as REAIS do canal (setup e utilitários lidos
# de db/test-whatsapp-escolha-na-linha.sh, que lê os de vinculo-escolhido e disparo-rota: uma fonte só).
# Rode: bash db/test-agente-pedido-fundacao.sh > /tmp/t.log 2>&1; echo $?      (NÃO pipe pra tail)
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-agente-pedido-fundacao.sh
#
# MODO=linha bash db/test-agente-pedido-fundacao.sh
#   o F1 do plano: roda db/test-whatsapp-escolha-na-linha.sh INTEIRA (cenários e falsificação) com esta migration
#   aplicada por cima, e exige o mesmo total de asserts que ela tem sozinha. As sabotagens do corpo do cliente miram
#   a função com origem, para onde o corpo se mudou.
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5497}"
FUND="$REPO_ROOT/supabase/migrations/20261226233915_agente_pedido_fundacao.sql"
EXPURGO_F01="$REPO_ROOT/supabase/migrations/20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql"
ESCOLHA="$REPO_ROOT/db/test-whatsapp-escolha-na-linha.sh"
TABS="agente_pedido_config agente_pedido_config_historico agente_pedido_telefone_interno agente_pedido_entrada agente_pedido_mensagem_destino agente_pedido_rascunho agente_pedido_linha agente_pedido_evento"

# O que a migration lê e o setup do canal não tem: tabelas do expurgo, produtos e serviços, e o expurgo da F0.1.
preparo_agente() {
  P -q <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER TABLE public.whatsapp_messages ADD COLUMN IF NOT EXISTS transcript text, ADD COLUMN IF NOT EXISTS media_url text;
CREATE TABLE public.farmer_calls (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(),
  transcript text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_sessions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), started_at timestamptz NOT NULL DEFAULT now(),
  transcript_summary text, legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.farmer_copilot_events (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), session_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(), transcript_snippet text);
CREATE TABLE public.telefonia_prospects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text, empresa text,
  telefone_normalizado text, anonimizado_em timestamptz, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.call_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), display_name text, phone_raw text,
  phone_normalized text, source_payload jsonb, prospect_id uuid, started_at timestamptz NOT NULL DEFAULT now(),
  legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.omie_products (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), codigo text NOT NULL, account text NOT NULL,
  ativo boolean NOT NULL DEFAULT true);
CREATE TABLE public.omie_servicos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), inativo boolean NOT NULL DEFAULT false);
SQL
  # shellcheck disable=SC2016  # $function$ é o delimitador do SQL, não variável do shell
  sed -n '/^CREATE OR REPLACE FUNCTION private\.expurgar_conteudo_conversas(/,/^\$function\$;/p' "$EXPURGO_F01" > "$SAB/expurgo-f01.sql"
  P -q -f "$SAB/expurgo-f01.sql"
  q "REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(integer) FROM PUBLIC, anon, authenticated, service_role" >/dev/null
}
# As tabelas novas têm FK para conversas e mensagens: entram no MESMO TRUNCATE da base do motor.
base_com_agente() {
  eval "$(declare -f base | sed 's/public\.whatsapp_conversations,/public.whatsapp_conversations, public.agente_pedido_mensagem_destino, public.agente_pedido_linha, public.agente_pedido_evento, public.agente_pedido_rascunho, public.agente_pedido_entrada,/')"
}

# ══════════════════════════════════════════════════════════════════
# MODO=linha — F1: a prova da escolha na linha, inteira, contra esta migration
# ══════════════════════════════════════════════════════════════════
if [ "${MODO:-}" = linha ]; then
  [ -z "${LC_ALL_TESTE:-}" ] || export LC_ALL_TESTE
  COPIA="$(mktemp /tmp/escolha-com-agente.XXXXXX)"; trap 'rm -f "$COPIA"' EXIT
  N="$(grep -c '^K9=37999990001' "$ESCOLHA" || true)"
  [ "$N" = 1 ] || { echo "❌ F1: marcador de encaixe aparece ${N}x em $ESCOLHA"; exit 1; }
  { grep -v '^REPO_ROOT=' "$ESCOLHA" | sed "/^K9=37999990001/,\$d" | sed "s|^set -euo pipefail|set -euo pipefail; REPO_ROOT='$REPO_ROOT'|"
    echo "FUND='$FUND'; EXPURGO_F01='$EXPURGO_F01'"
    declare -f preparo_agente base_com_agente
    cat <<'MEIO'
preparo_agente
P -q -1 -f "$FUND" > "$SAB/fund.log" 2>&1 || { echo "❌ F1 a migration do agente não aplicou: $(grep -m3 ERROR "$SAB/fund.log")"; exit 1; }
base_com_agente
CLI="private.whatsapp_cliente_do_telefone_com_origem(text)"
CERTO="$(corpos)"
echo "AGENTE_APLICADO=$(q "SELECT count(*) FROM public.agente_pedido_config WHERE NOT ativo")"
MEIO
    sed -n '/^K9=37999990001/,$p' "$ESCOLHA"
  } > "$COPIA"
  LOG="$(mktemp /tmp/escolha-com-agente-log.XXXXXX)"
  RC=0; bash "$COPIA" > "$LOG" 2>&1 || RC=$?
  PLACAR="$(grep -oE '^PASS=[0-9]+ FAIL=[0-9]+' "$LOG" || true)"
  MARCAS="$(grep -cE '^(AGENTE_APLICADO=1|PROVA_ESCOLHA_NA_LINHA_OK)$' "$LOG" || true)"
  # total da prova sozinha, publicado no PR dela (2026-12-24). Mudou lá? Rode-a sozinha e atualize aqui.
  if [ "$RC" = 0 ] && [ "$MARCAS" = 2 ] && [ "$PLACAR" = "PASS=103 FAIL=0" ]; then
    echo "  ✅ F1 a prova da escolha na linha fecha igual com esta migration ($PLACAR)"; rm -f "$LOG"
    echo "PASS=1 FAIL=0"; echo "PROVA_AGENTE_LINHA_OK"; exit 0
  fi
  grep -E '❌|ERROR' "$LOG" | head -20 || true
  echo "  ❌ F1 exit=$RC placar=[$PLACAR] marcas=$MARCAS (log: $LOG)"; echo "PASS=0 FAIL=1"; exit 1
fi

# ══════════════════════════════════════════════════════════════════
# SETUP
# ══════════════════════════════════════════════════════════════════
SETUP_AG="$(mktemp /tmp/setup-agente.XXXXXX)"
LIM="$(grep -n '^cenarios() {' "$ESCOLHA" | head -1 | cut -d: -f1)"
[ -n "$LIM" ] || { echo "❌ setup: marcador ausente em $ESCOLHA"; exit 1; }
sed -n "1,$((LIM - 1))p" "$ESCOLHA" | grep -v '^REPO_ROOT=' > "$SETUP_AG"
# shellcheck disable=SC1090
. "$SETUP_AG"
rm -f "$SETUP_AG"
preparo_agente
# o corpo de ANTES, com outro nome, para comparar resultado a resultado
q "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$CLI'::regprocedure), 'public.whatsapp_cliente_do_telefone(', 'public.t_cliente_antes('); END \$x\$" >/dev/null
P -q <<'SQL'
-- estado + restrição que recusou: um 23514 da restrição ERRADA não passa por certo
CREATE FUNCTION public.t_rec(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE c text; BEGIN EXECUTE p_sql; RETURN 'OK';
EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS c = CONSTRAINT_NAME; RETURN concat_ws(':', SQLSTATE, NULLIF(c, '')); END $f$;
SQL
rec() { q "SELECT public.t_rec(\$q\$$1\$q\$)"; }

# shellcheck disable=SC2034  # PSQL é lido por P()/Pq(), do setup carregado por "."
usa() { PSQL=("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$1" -v ON_ERROR_STOP=1); }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T prove antes   # foto do banco ANTES desta migration
novo() { "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres -T antes "$1"; usa "$1"; }
prod() { usa prove; }
EXPF="private.expurgar_conteudo_conversas(integer)"
ORI="private.whatsapp_cliente_do_telefone_com_origem(text)"
# só devolve o marcador da PÓS com exit 0, e só devolve erro com exit diferente de 0
aplica() { local o rc=0; o="$(P -q -1 -f "${1:-$FUND}" 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then printf '%s\n' "$o" | grep -o 'POS_AGENTE_FUNDACAO_OK' || echo "exit 0 sem marcador"
  else printf 'exit=%s %s\n' "$rc" "${o//POS_AGENTE_FUNDACAO_OK/}"; fi; }

echo "── ZONA A — aplicação"
ANTES_ACL="$(q "SELECT proacl::text FROM pg_proc WHERE oid = '$CLI'::regprocedure")"
eq "A0 corpos de partida = os vivos em produção" \
   "$(q "SELECT string_agg(md5(prosrc), '|' ORDER BY proname) FROM pg_proc WHERE oid IN ('$CLI'::regprocedure, '$EXPF'::regprocedure)")" \
   "c6e77903a41a7436863a6bb2627bf0e5|a04f269291bdba54f18e9980d9db1b43"
tem "A1 migration aplica (marcador da POS)" "$(aplica)" "POS_AGENTE_FUNDACAO_OK"
tem "A2 re-aplicação idempotente" "$(aplica)" "POS_AGENTE_FUNDACAO_OK"
eq "A3 nasce dormente: uma linha, desligada, modo sombra, sem histórico" \
   "$(q "SELECT count(*) || '|' || bool_or(ativo) || '|' || min(modo) || '|' || (SELECT count(*) FROM public.agente_pedido_config_historico) FROM public.agente_pedido_config")" "1|false|sombra|0"
eq "A4 o ACL da função pública não mudou" "$(q "SELECT proacl::text FROM pg_proc WHERE oid = '$CLI'::regprocedure")" "$ANTES_ACL"
eq "A5 nenhum cron nem gatilho fora da configuração nasce aqui" \
   "$(q "SELECT (SELECT count(*) FROM cron.job WHERE jobname LIKE 'agente%') || '|' || (SELECT string_agg(DISTINCT tgrelid::regclass::text, ',') FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid WHERE NOT t.tgisinternal AND p.proname LIKE 'agente_pedido%')")" "0|agente_pedido_config"
base_com_agente

# ══════════════════════════════════════════════════════════════════
# CENÁRIOS
# ══════════════════════════════════════════════════════════════════
E1=e1000000-0000-0000-0000-000000000001; E2=e2000000-0000-0000-0000-000000000002
R1=a1000000-0000-0000-0000-000000000001; R2=a2000000-0000-0000-0000-000000000002
PR=b1000000-0000-0000-0000-000000000001; SV=b2000000-0000-0000-0000-000000000002
q "INSERT INTO public.omie_products (id, codigo, account) VALUES ('$PR', 'X1', 'oben'); INSERT INTO public.omie_servicos (id) VALUES ('$SV')" >/dev/null

# origem <chave>: 'cliente|origem' de cada linha, 'zero' se nenhuma; e se o resultado público = nova.cliente = corpo de antes
# @true: a data devolvida é a esperada (DESC; sem ela, a da última escolha gravada)
DESC=""
origem() { q "SELECT CASE WHEN count(*) = 0 THEN 'zero' ELSE string_agg(CASE cliente WHEN '$C1' THEN 'C1' WHEN '$C2' THEN 'C2' ELSE COALESCE(cliente::text, 'NULO') END || ':' || COALESCE(origem, 'NULO') || COALESCE('@' || (escolhido_em = COALESCE($(nul "${DESC:-NULL}")::timestamptz, (SELECT max(v.escolhido_em) FROM public.whatsapp_conversa_vinculos v))), ''), ',') END FROM $1"; }
ori() { local a="'$1'"; [ "$1" != NULL ] || a=NULL
  echo "$(origem "private.whatsapp_cliente_do_telefone_com_origem($a)")|$(q "SELECT (SELECT cliente FROM private.whatsapp_cliente_do_telefone_com_origem($a)) IS NOT DISTINCT FROM public.whatsapp_cliente_do_telefone($a) AND public.whatsapp_cliente_do_telefone($a) IS NOT DISTINCT FROM public.t_cliente_antes($a)")"; }
# ent <id> <chave da conversa> [estado] [idade] [nome]
ent() { echo "INSERT INTO public.agente_pedido_entrada (id, telefone_chave, conversation_id, estado, primeira_mensagem_em, ultima_mensagem_em, criada_em, contato_nome)
  SELECT '$1', '$2', c.id, '${3:-coletando}', now(), now(), now() - interval '${4:-1 day}', '${5:-Fulano}' FROM public.whatsapp_conversations c WHERE c.phone_key = '$2'"; }
ras() { echo "INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES ('$1', '$2', '$3', 'pendente', 1)"; }
# lin <ordem> <rascunho|NULL> <tipo> <produto|NULL> <serviço|NULL> <quantidade> <pendencia|NULL> [entrada]
lin() { echo "INSERT INTO public.agente_pedido_linha (entrada_id, versao, ordem, rascunho_id, tipo, product_id, servico_id, quantidade, pendencia, trecho_original)
  VALUES ('${8:-$E1}', 1, $1, $(nul "$2"), '$3', $(nul "$4"), $(nul "$5"), $6, $(nul "$7"), 'lixa 80')"; }
faz() { q "$1" >/dev/null; }

cen_origem() {
  echo "  ── F2 cliente com origem (e igual ao corpo de antes em cada estado)"
  base
  eq "F2a titular único" "$(ori "$K2")" "C2:titular_unico|t"
  linha; chega "$K1" 'bom dia' >/dev/null
  eq "F2b telefone compartilhado sem escolha: zero linhas" "$(ori "$K1")" "zero|t"
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F2c escolha da equipe" "$(ori "$K1")" "C2:escolha_equipe@true|t"
  eq "F2d a escolha vale na outra variante do 9" "$(ori "$K9")" "C2:escolha_equipe@true|t"
  faz "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C3'"
  eq "F2e cadastro novo no número vence a escolha: zero linhas" "$(ori "$K1")" "zero|t"
  linha; faz "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C1'"; chega "$K1" 'bom dia' >/dev/null
  esc "$S" "$K1" "$C2" "$C2" >/dev/null
  eq "F2f titular único que também foi escolhido: UMA linha, titular" \
     "$(q "SELECT public.whatsapp_vinculo_confirmado('$K1', '$C2', public.whatsapp_vinculos_largos('$K1'))")|$(ori "$K1")" "t|C2:titular_unico|t"
  linha; faz "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C1'; INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 99999-0001')"
  chega "$K1" 'bom dia' >/dev/null
  eq "F2h titular único, mas o número também é contato de OUTRO cliente: zero linhas" "$(q "SELECT cardinality(public.whatsapp_vinculos_largos('$K1'))")|$(ori "$K1")" "2|zero|t"
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F2i e com a escolha da equipe: escolha, não titular" "$(ori "$K1")" "C2:escolha_equipe@true|t"
  linha; faz "UPDATE public.profiles SET phone = '(37) 96123-4567' WHERE user_id IN ('$C1','$C2')"
  chega 3761234567 'bom dia' >/dev/null; chega 37961234567 'bom dia' >/dev/null
  local v6; v6="$(q "SELECT quote_literal(public.whatsapp_vinculos_largos('3761234567')::text) || '::uuid[]'")"
  comoval "$S" "SELECT public.whatsapp_conversa_vincular('$(CONVK 3761234567)', '$C2', NULL, $v6)" >/dev/null
  comoval "$S" "SELECT public.whatsapp_conversa_vincular('$(CONVK 37961234567)', '$C1', NULL, $v6)" >/dev/null
  eq "F2j série 6: cada formato tem o seu cliente (por isso a entrada não os junta)" "$(ori 3761234567 | sed 's/@[a-z]*//') $(ori 37961234567 | sed 's/@[a-z]*//')" "C2:escolha_equipe|t C1:escolha_equipe|t"
  # duas escolhas do mesmo cliente na linha: a mais nova já não cobre os vínculos de hoje; e há outra, mais nova, em OUTRA linha
  linha; chega "$K1" 'bom dia' >/dev/null; esc "$S" "$K1" "$C2" NULL >/dev/null
  DESC="$(q "SELECT max(escolhido_em) FROM public.whatsapp_conversa_vinculos")"
  chega "$K9" 'bom dia' >/dev/null; chega "$K3" 'bom dia' >/dev/null
  faz "SET session_replication_role = replica;
    UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key IN ('$K9', '$K3');
    INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, para, candidatos, escolhido_por, escolhido_em)
      SELECT c.id, '$C2', CASE c.phone_key WHEN '$K9' THEN ARRAY['$C2']::uuid[] ELSE ARRAY['$C1', '$C2']::uuid[] END, '$S', clock_timestamp() + interval '1 hour'
        FROM public.whatsapp_conversations c WHERE c.phone_key IN ('$K9', '$K3')"
  eq "F2k a data é a da escolha que VALE nesta linha, não a mais nova do banco" "$(ori "$K1")" "C2:escolha_equipe@true|t"
  DESC=""
  eq "F2g desconhecido, malformado e nulo: zero linhas" "$(ori 37988880009) $(ori 123) $(ori NULL)" "zero|t zero|t zero|t"
}
cen_entrada() {
  echo "  ── F3 uma entrada aberta por telefone; domínios da entrada e do destino"
  base; faz "$(ent $E1 "$K1")"
  eq "F3a segunda entrada não fechada do mesmo telefone" "$(rec "$(ent $E2 "$K1" processada)")" "23505:agente_pedido_entrada_uma_aberta_idx"
  faz "UPDATE public.agente_pedido_entrada SET estado = 'fechada' WHERE id = '$E1'"
  eq "F3b com a anterior fechada, abre; outro telefone também" "$(rec "$(ent "$R2" "$K1")") $(rec "$(ent "$R1" "$K2")")" "OK OK"
  eq "F3c cliente sem origem, origem sem cliente e origem inventada" \
     "$(rec "UPDATE public.agente_pedido_entrada SET cliente_user_id = '$C1' WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET cliente_origem = 'titular_unico' WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET cliente_user_id = '$C1', cliente_origem = 'modelo' WHERE id = '$E1'")" \
     "23514:ape_cliente_com_origem 23514:ape_cliente_com_origem 23514:ape_origem_valida"
  eq "F3d motivo fora da lista; nao_lida sem motivo; com motivo passa" \
     "$(rec "UPDATE public.agente_pedido_entrada SET motivo = 'texto livre' WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET resultado = 'nao_lida' WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET resultado = 'nao_lida', motivo = 'cota_negada' WHERE id = '$E1'")" \
     "23514:ape_motivo_valido 23514:ape_nao_lida_com_motivo OK"
  eq "F3f escolha da equipe exige a data; titular não a aceita" \
     "$(rec "UPDATE public.agente_pedido_entrada SET cliente_user_id = '$C1', cliente_origem = 'escolha_equipe' WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET cliente_user_id = '$C1', cliente_origem = 'titular_unico', cliente_escolhido_em = now() WHERE id = '$E1'") $(rec "UPDATE public.agente_pedido_entrada SET cliente_user_id = '$C1', cliente_origem = 'escolha_equipe', cliente_escolhido_em = now() WHERE id = '$E1'")" \
     "23514:ape_escolha_com_data 23514:ape_escolha_com_data OK"
  chega "$K1" 'quero 5 lixas' >/dev/null; local m; m="$(q "SELECT id FROM public.whatsapp_messages ORDER BY created_at DESC LIMIT 1")"
  eq "F3e destino entrada exige entrada; eco não a aceita; um destino por mensagem" \
     "$(rec "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino) VALUES ('$m', 'entrada')") $(rec "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) VALUES ('$m', 'eco', '$E1')") $(rec "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) VALUES ('$m', 'entrada', '$E1')") $(rec "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino) VALUES ('$m', 'eco')")" \
     "23514:apmd_entrada_so_no_destino_entrada 23514:apmd_entrada_so_no_destino_entrada OK 23505:agente_pedido_mensagem_destino_pkey"
  eq "F3g evento de eco (só a mensagem) e de fila aberta entram; solto, ou com entrada E mensagem, não" \
     "$(rec "INSERT INTO public.agente_pedido_evento (message_id, tipo, ator) VALUES ('$m', 'eco', 'triagem')") $(rec "INSERT INTO public.agente_pedido_evento (tipo, ator) VALUES ('fila_aberta', '$S')") $(rec "INSERT INTO public.agente_pedido_evento (tipo, ator) VALUES ('processada', 'agente')") $(rec "INSERT INTO public.agente_pedido_evento (entrada_id, message_id, tipo, ator) VALUES ('$E1', '$m', 'processada', 'agente')")" \
     "OK OK 23514:apev_com_alvo 23514:apev_com_alvo"
}
cen_linha() {
  echo "  ── F4/F5 linha: quantidade, pendência e rascunho"
  base; faz "$(ent $E1 "$K1"); $(ent $E2 "$K2"); $(ras $R1 $E1 oben); $(ras $R2 $E2 oben)"
  eq "F4a quantidade 0, negativa, 1000000 e NaN" \
     "$(for v in 0 -1 1000000 "'NaN'"; do rec "$(lin 1 $R1 produto $PR NULL "$v" NULL)"; done | tr '\n' ' ')" \
     "$(printf '23514:apl_quantidade_valida %.0s' 1 2 3 4)"
  eq "F4b controle: 0.5 passa" "$(rec "$(lin 9 $R1 produto $PR NULL 0.5 NULL)")" "OK"
  eq "F4c quantidade nula no rascunho só como pendência, e a pendência só com quantidade nula" \
     "$(rec "$(lin 2 $R1 produto $PR NULL NULL NULL)") $(rec "$(lin 2 $R1 produto $PR NULL 3 quantidade)") $(rec "$(lin 2 $R1 produto $PR NULL NULL quantidade)")" \
     "23514:apl_sem_quantidade_e_pendencia 23514:apl_sem_quantidade_e_pendencia OK"
  eq "F4d serviço sem quantidade: no rascunho, como pendência" "$(rec "$(lin 8 $R1 servico NULL $SV NULL quantidade)")" "OK"
  eq "F5a rascunho com pendência de empresa" "$(rec "$(lin 3 $R1 produto $PR NULL 1 empresa)")" "23514:apl_sem_rascunho_so_pendente"
  eq "F5b sem rascunho e SEM pendência (o CHECK não é cego a nulo)" "$(rec "$(lin 3 NULL produto NULL NULL 1 NULL)")" "23514:apl_sem_rascunho_so_pendente"
  eq "F5c sem rascunho, com pendência de empresa: passa" "$(rec "$(lin 5 NULL produto NULL NULL 1 empresa)")" "OK"
  eq "F5d item sem decisão, rascunho sem item, dois itens, item do outro tipo" \
     "$(rec "$(lin 4 NULL produto $PR NULL 1 empresa)") $(rec "$(lin 4 $R1 produto NULL NULL 1 NULL)") $(rec "$(lin 4 $R1 produto $PR $SV 1 NULL)" | cut -d: -f1) $(rec "$(lin 4 $R1 servico $PR NULL 1 NULL)")" \
     "23514:apl_item_so_com_rascunho 23514:apl_item_so_com_rascunho 23514 23514:apl_item_do_tipo"
  eq "F5e linha não entra no rascunho de outra entrada" "$(rec "$(lin 4 $R2 produto $PR NULL 1 NULL)")" "23503:apl_rascunho_da_entrada"
  eq "F5f um rascunho por empresa; empresa fora da lista" "$(rec "$(ras $E1 $E1 oben)") $(rec "$(ras $E1 $E1 omie)")" "23505:apr_um_por_empresa 23514:apr_empresa_valida"
  eq "F5g evento não aponta o rascunho de outra entrada" "$(rec "INSERT INTO public.agente_pedido_evento (entrada_id, rascunho_id, tipo, ator) VALUES ('$E1', '$R2', 'x', 'agente')") $(rec "INSERT INTO public.agente_pedido_evento (entrada_id, rascunho_id, tipo, ator) VALUES ('$E1', '$R1', 'x', 'agente')")" "23503:apev_rascunho_da_entrada OK"
}
cen_acesso() {
  echo "  ── F6 quem lê e quem escreve"
  base; chega "$K1" oi >/dev/null; chega "$K2" oi >/dev/null
  faz "$(ent $E1 "$K1"); $(ras $R1 $E1 oben); $(lin 1 $R1 produto $PR NULL 1 NULL);
    INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) SELECT id, 'entrada', '$E1' FROM public.whatsapp_messages LIMIT 1;
    INSERT INTO public.agente_pedido_evento (entrada_id, tipo, ator) VALUES ('$E1', 'x', 'triagem');
    INSERT INTO public.agente_pedido_telefone_interno (telefone_chave, papel, nome) VALUES ('3799990000', 'equipe', 'Fulana') ON CONFLICT DO NOTHING;
    INSERT INTO public.agente_pedido_config_historico (ativo) SELECT false WHERE NOT EXISTS (SELECT 1 FROM public.agente_pedido_config_historico)"
  local t cli="" eqp="" anon="" ins="" srv=""
  for t in $TABS; do
    cli="$cli$(comoval "$U" "SELECT count(*) FROM public.$t")"; eqp="$eqp$(comoval "$S" "SELECT (count(*) > 0)::int FROM public.$t")"
    anon="$anon$(comorole anon "SELECT 1 FROM public.$t" | cut -c1-5) "; ins="$ins$(como "$M" "INSERT INTO public.$t DEFAULT VALUES" | cut -c1-5) "
    srv="$srv$(comorole service_role "INSERT INTO public.$t DEFAULT VALUES" | cut -c1-5) "
  done
  eq "F6a cliente final lê zero linhas das 8" "$cli" "00000000"
  eq "F6b equipe lê as 8" "$eqp" "11111111"
  eq "F6c anon nem consulta" "$anon" "$(printf '42501 %.0s' 1 2 3 4 5 6 7 8)"
  eq "F6d nem a gestão insere pelo app" "$ins" "$(printf '42501 %.0s' 1 2 3 4 5 6 7 8)"
  # 23502/23514 = passou do privilégio e parou no conteúdo; 42501 = sem privilégio (config, histórico, internos)
  eq "F6e service_role: configuração, histórico e internos recusados; as demais aceitam" "${srv//235??/grava}" "42501 42501 42501 grava grava grava grava grava "
  local i; for i in "$(ent $E2 "$K2")" "$(ras $R2 $E2 oben)" "$(lin 1 $R2 produto $PR NULL 1 NULL $E2)" \
    "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino) SELECT m.id, 'eco' FROM public.whatsapp_messages m WHERE NOT EXISTS (SELECT 1 FROM public.agente_pedido_mensagem_destino d WHERE d.message_id = m.id) LIMIT 1" \
    "INSERT INTO public.agente_pedido_evento (entrada_id, tipo, ator) VALUES ('$E2', 'aberta', 'triagem')"; do comorole service_role "$i" >/dev/null; done
  eq "F6h service_role grava de verdade nas cinco" "$(q "SELECT concat_ws('|', (SELECT count(*) FROM public.agente_pedido_entrada WHERE id = '$E2'), (SELECT count(*) FROM public.agente_pedido_rascunho WHERE id = '$R2'), (SELECT count(*) FROM public.agente_pedido_linha WHERE entrada_id = '$E2'), (SELECT count(*) FROM public.agente_pedido_mensagem_destino WHERE destino = 'eco'), (SELECT count(*) FROM public.agente_pedido_evento WHERE entrada_id = '$E2'))")" "1|1|1|1|1"
  eq "F6f o registro de eventos só acrescenta" "$(comorole service_role "UPDATE public.agente_pedido_evento SET tipo = 'y'" | cut -c1-5) $(comorole service_role "DELETE FROM public.agente_pedido_evento" | cut -c1-5)" "42501 42501"
  eq "F6g a função com origem é interna" "$(comorole service_role "SELECT * FROM private.whatsapp_cliente_do_telefone_com_origem('$K1')" | cut -c1-5) $(como "$S" "SELECT * FROM private.whatsapp_cliente_do_telefone_com_origem('$K1')" | cut -c1-5)" "42501 42501"
}
cfg() { rec "UPDATE public.agente_pedido_config SET $1"; }
zera_cfg() { faz "DELETE FROM public.agente_pedido_config; TRUNCATE public.agente_pedido_config_historico; INSERT INTO public.agente_pedido_config DEFAULT VALUES"; }
hist() { q "SELECT COALESCE(string_agg(ativo::int::text, '' ORDER BY id), '-') FROM public.agente_pedido_config_historico"; }
cen_config() {
  echo "  ── F7 ligar, desligar e religar"
  zera_cfg
  eq "F7a ligar sem telefone" "$(cfg "ativo = true, ligado_em = now()")" "23514:apc_ligado_completo"
  eq "F7b telefone com DDI não é chave" "$(cfg "telefone_da_conta = '553732220001'")" "23514:apc_telefone_br"
  cfg "ativo = true, telefone_da_conta = '3732220001', ligado_em = now() - interval '9 days'" >/dev/null
  cfg "silencio_inicial_seg = 200, ligado_em = now() - interval '9 days'" >/dev/null
  eq "F7c ligar carimba a hora; ligado_em à mão (ao ligar ou depois) é ignorado; outro campo não vira troca" "$(q "SELECT desligado_em IS NULL AND ligado_em > now() - interval '1 minute' FROM public.agente_pedido_config")|$(hist)" "t|1"
  cfg "ativo = false" >/dev/null; cfg "desligado_em = NULL" >/dev/null
  eq "F7d desligar carimba a hora, e ninguém a apaga por fora" "$(q "SELECT desligado_em > ligado_em FROM public.agente_pedido_config")|$(hist)" "t|10"
  local off; off="$(q "SELECT desligado_em FROM public.agente_pedido_config")"
  cfg "ativo = true, ligado_em = '$off'::timestamptz - interval '1 second'" >/dev/null
  eq "F7e religar com ligado_em retroativo vale a partir de agora (não lê o que chegou desligado)" "$(q "SELECT ligado_em > '$off' FROM public.agente_pedido_config")" "t"
  eq "F7f religado: três linhas no histórico, desligado_em anulado, e os MESMOS instantes" "$(q "SELECT c.ativo AND c.desligado_em IS NULL AND c.ligado_em = (SELECT max(h.em) FROM public.agente_pedido_config_historico h) AND EXISTS (SELECT 1 FROM public.agente_pedido_config_historico h WHERE NOT h.ativo AND h.em = '$off') FROM public.agente_pedido_config c")|$(hist)" "t|101"
  faz "DELETE FROM public.agente_pedido_config"
  eq "F7g apagar a configuração ligada conta como desligar" "$(hist)" "1010"
  faz "INSERT INTO public.agente_pedido_config (ativo, telefone_da_conta, ligado_em) VALUES (true, '3732220001', now() - interval '9 days')"
  eq "F7i recriá-la ligada também carimba agora" "$(q "SELECT ligado_em > now() - interval '1 minute' FROM public.agente_pedido_config")|$(hist)" "t|10101"
  zera_cfg
  eq "F7h só existe uma linha" "$(rec "INSERT INTO public.agente_pedido_config (id) VALUES (false)" | cut -d: -f1) $(rec "INSERT INTO public.agente_pedido_config (id) VALUES (true)")" "23514 23505:agente_pedido_config_pkey"
}
# conteúdo <entrada>: trecho e nome que sobraram, com o dado estruturado
sobrou() { q "SELECT string_agg(e.telefone_chave || ':' || COALESCE(l.trecho_original, '-') || '/' || COALESCE(e.contato_nome, '-') || '/' || l.quantidade, ' ' ORDER BY e.telefone_chave COLLATE \"C\") FROM public.agente_pedido_entrada e JOIN public.agente_pedido_linha l ON l.entrada_id = e.id"; }
cen_expurgo() {
  echo "  ── F8 expurgo dos campos novos; E1–E5 da F0.1 sob esta versão"
  base
  # K1 = 100 dias · K2 = 100 dias, conversa em retenção · K3 = 10 dias · 37988880001 = 100 dias, e só a conversa IRMÃ em retenção
  faz "INSERT INTO public.whatsapp_conversations (phone_key, legal_hold) VALUES ('3788880001', false), ('37988880001', true);
       UPDATE public.whatsapp_conversations SET legal_hold = true WHERE phone_key = '$K2';
       $(ent $E1 "$K1" fechada '100 days'); $(ent $E2 "$K2" fechada '100 days'); $(ent $R1 "$K3" fechada '10 days'); $(ent $R2 3788880001 fechada '100 days');
       INSERT INTO public.agente_pedido_rascunho (entrada_id, empresa, estado, versao) SELECT id, 'oben', 'expirado', 1 FROM public.agente_pedido_entrada;
       INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, product_id, quantidade, trecho_original)
         SELECT entrada_id, id, 1, 1, 'produto', '$PR', 5, 'lixa' FROM public.agente_pedido_rascunho;
       INSERT INTO public.whatsapp_messages (id, conversation_id, direction, body, created_at)
         SELECT CASE phone_key WHEN '$K1' THEN '$E1' WHEN '$K2' THEN '$E2' WHEN '$K3' THEN '$R1' ELSE '$R2' END::uuid, id, 'in', 'texto',
                now() - CASE phone_key WHEN '$K3' THEN interval '10 days' ELSE interval '100 days' END
           FROM public.whatsapp_conversations WHERE phone_key <> '3788880001';
       INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) SELECT id, 'entrada', id FROM public.whatsapp_messages;
       INSERT INTO public.whatsapp_webhook_events (id, payload, received_at, processed_at) VALUES
         ('$E1', '{\"k\":\"a\"}', now() - interval '100 days', NULL), ('$E2', '{\"k\":\"b\"}', now() - interval '100 days', now()),
         ('$R1', '{\"k\":\"c\"}', now() - interval '10 days', NULL), ('$R2', '{\"k\":\"d\"}', now() - interval '89 days', now());
       INSERT INTO public.whatsapp_inbound_paradas (ocorrencia, evento_id, posicao, recebido_em) VALUES ('wamid.a', '$E1', 0, now() - interval '100 days')"
  local r; r="$(q "SELECT concat_ws('|', x->>'agente_pedido_trechos', x->>'agente_pedido_contatos', x->>'whatsapp_webhook_events_apagados') FROM (SELECT private.expurgar_conteudo_conversas(90) AS x) s")"
  eq "F8a de 100 dias perde trecho e nome (a quantidade fica); a em retenção, a de irmã em retenção e a recente ficam" \
     "$(sobrou)" "3788880001:lixa/Fulano/5 $K1:-/-/5 $K2:lixa/Fulano/5 $K3:lixa/Fulano/5"
  eq "F8b o retorno conta 1 trecho e 1 nome (e E5: 2 do bruto)" "$r" "1|1|2"
  eq "E1 bruto de 100 dias sai com e sem marca; 10 e 89 dias ficam" "$(q "SELECT string_agg(payload->>'k', ',' ORDER BY payload->>'k') FROM public.whatsapp_webhook_events")" "c,d"
  eq "E2 a parada que aponta para o bruto apagado continua" "$(q "SELECT count(*) FROM public.whatsapp_inbound_paradas WHERE evento_id = '$E1'")" "1"
  eq "E3 expurgar(89) recusado" "$(rec "SELECT private.expurgar_conteudo_conversas(89)")" "22023"
  eq "E4 mensagem velha perde o conteúdo; em retenção e recente ficam" \
     "$(q "SELECT string_agg(c.phone_key || ':' || COALESCE(m.body, '-'), ' ' ORDER BY c.phone_key COLLATE \"C\") FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id")" "37988880001:texto $K1:- $K2:texto $K3:texto"
  eq "F8c repetir não muda nada" "$(q "SELECT concat_ws('|', x->>'agente_pedido_trechos', x->>'agente_pedido_contatos') FROM (SELECT private.expurgar_conteudo_conversas(90) AS x) s")" "0|0"
}
cen_corrida() {
  echo "  ── F9 conversa ocupada enquanto o expurgo roda"
  local pid r1; base; faz "$(ent $E1 "$K1" fechada '100 days')
    ; INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES ('$R1', '$E1', 'oben', 'expirado', 1); $(lin 1 $R1 produto $PR NULL 5 NULL)"
  local exp="SET lock_timeout = '1s'; SELECT private.expurgar_conteudo_conversas(90)->>'agente_pedido_trechos'"
  ( Pq -c "BEGIN" -c "UPDATE public.whatsapp_conversations SET legal_hold = true WHERE phone_key = '$K1'" -c "SELECT pg_advisory_xact_lock(4711)" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null 2>&1 ) &
  pid=$!; ate_travado; q "$exp" >/dev/null 2>&1 || true; wait "$pid"
  eq "F9a retenção em voo: o conteúdo fica" "$(sobrou)" "$K1:lixa 80/Fulano/5"
  faz "UPDATE public.whatsapp_conversations SET legal_hold = false"; chega "$K9" oi >/dev/null
  faz "INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) SELECT m.id, 'entrada', '$E1' FROM public.whatsapp_messages m JOIN public.whatsapp_conversations c ON c.id = m.conversation_id WHERE c.phone_key = '$K9'"
  ( Pq -c "BEGIN" -c "SELECT 1 FROM public.whatsapp_conversations WHERE phone_key = '$K9' FOR UPDATE" -c "SELECT pg_advisory_xact_lock(4711)" -c "SELECT pg_sleep(3)" -c "COMMIT" >/dev/null 2>&1 ) &
  pid=$!; ate_travado; r1="$(q "$exp" 2>/dev/null)" || r1=esperou; wait "$pid"
  eq "F9b conversa irmã recebendo mensagem: não espera, deixa para a próxima, e a próxima apaga" "$r1|$(q "$exp")" "0|1"
}
cenarios() { cen_origem; cen_entrada; cen_linha; cen_acesso; cen_config; cen_expurgo; cen_corrida; }
echo "── ZONA F — cenários"
cenarios
[ "$FAIL" -eq 0 ] || { echo "PASS=$PASS FAIL=$FAIL"; echo "❌ controle vermelho: a falsificação não roda"; exit 1; }

# ══════════════════════════════════════════════════════════════════
# FALSIFICAÇÃO — uma camada por vez, desfeita ao fim; controle verde na MESMA invocação (antes e depois)
# ══════════════════════════════════════════════════════════════════
echo "── ZONA H — FALSIFICAÇÃO"
# sab <rótulo> <grupo> <vermelhos EXATOS> <sql que sabota> <sql que desfaz>
sab() {
  faz "$4"
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; "$2" >/dev/null 2>&1; local v="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0; base >/dev/null; faz "$5"
  if [ "$v" = "$3" ]; then ok "$1 fica VERMELHO exatamente em $3"; else bad "$1 — vermelhos esperados [$3], vieram [${v:-nenhum}]"; fi
}
# troca <função> <trecho, 1x> <novo>: o SQL que recria a função com o trecho trocado (aborta se a âncora não for única)
troca() { cat <<SQL
DO \$x\$ DECLARE d text := pg_get_functiondef('$1'::regprocedure); BEGIN
  IF (length(d) - length(replace(d, \$a\$$2\$a\$, ''))) IS DISTINCT FROM length(\$a\$$2\$a\$) THEN RAISE EXCEPTION 'ancora: precisa 1x'; END IF;
  EXECUTE replace(d, \$a\$$2\$a\$, \$b\$$3\$b\$); END \$x\$
SQL
}
sabf() { sab "$1" "$2" "$3" "$(troca "$4" "$5" "$6")" "$(q "SELECT pg_get_functiondef('$4'::regprocedure)")"; }
# sem <tabela> <restrição>: tira uma restrição e devolve a MESMA definição
semk() { sab "$1" "$2" "$3" "ALTER TABLE public.$4 DROP CONSTRAINT $5" "ALTER TABLE public.$4 ADD CONSTRAINT $5 $(q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = '$5'")"; }
retrato() { q "SELECT md5(string_agg(x, '~' ORDER BY x COLLATE \"C\")) FROM (
  SELECT p.oid::regprocedure::text || md5(p.prosrc) AS x FROM pg_proc p WHERE p.proname ~ 'agente_pedido|cliente_do_telefone|expurgar_conteudo'
  UNION ALL SELECT conname || pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid::regclass::text LIKE 'agente_pedido%'
  UNION ALL SELECT indexrelid::regclass::text || pg_get_indexdef(indexrelid) FROM pg_index WHERE indrelid::regclass::text LIKE 'agente_pedido%'
  UNION ALL SELECT policyname || qual FROM pg_policies WHERE tablename LIKE 'agente_pedido%'
  UNION ALL SELECT relname || relacl::text || relrowsecurity FROM pg_class WHERE relkind = 'r' AND relname LIKE 'agente_pedido%') s"; }
CERTO_AG="$(retrato)"

sabf "H1 rótulo de origem do titular trocado" cen_origem "F2a|F2f" "$ORI" "'titular_unico'::text" "'escolha_equipe'::text"
sabf "H2 rótulo de origem da escolha trocado" cen_origem "F2c|F2d|F2i|F2j|F2k" "$ORI" "'escolha_equipe'::text" "'titular_unico'::text"
sabf "H3 os dois ramos ao mesmo tempo" cen_origem "F2f" "$ORI" "AND NOT EXISTS (SELECT 1 FROM unico)" ""
sab "H4 sem o índice de uma aberta por telefone" cen_entrada "F3a" "DROP INDEX public.agente_pedido_entrada_uma_aberta_idx" \
    "CREATE UNIQUE INDEX agente_pedido_entrada_uma_aberta_idx ON public.agente_pedido_entrada (telefone_chave) WHERE estado <> 'fechada'"
semk "H5 nao_lida sem motivo passaria" cen_entrada "F3d" agente_pedido_entrada ape_nao_lida_com_motivo
semk "H6 quantidade sem limite" cen_linha "F4a" agente_pedido_linha apl_quantidade_valida
sab "H7 CHECK do rascunho cego a nulo" cen_linha "F5b" \
    "ALTER TABLE public.agente_pedido_linha DROP CONSTRAINT apl_sem_rascunho_so_pendente, ADD CONSTRAINT apl_sem_rascunho_so_pendente CHECK ((rascunho_id IS NULL) = (pendencia IN ('empresa', 'produto', 'sem_candidato')))" \
    "ALTER TABLE public.agente_pedido_linha DROP CONSTRAINT apl_sem_rascunho_so_pendente, ADD CONSTRAINT apl_sem_rascunho_so_pendente $(q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'apl_sem_rascunho_so_pendente'")"
sab "H7b CHECK do rascunho só numa direção" cen_linha "F5a" \
    "ALTER TABLE public.agente_pedido_linha DROP CONSTRAINT apl_sem_rascunho_so_pendente, ADD CONSTRAINT apl_sem_rascunho_so_pendente CHECK (rascunho_id IS NOT NULL OR COALESCE(pendencia IN ('empresa', 'produto', 'sem_candidato'), false))" \
    "ALTER TABLE public.agente_pedido_linha DROP CONSTRAINT apl_sem_rascunho_so_pendente, ADD CONSTRAINT apl_sem_rascunho_so_pendente $(q "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'apl_sem_rascunho_so_pendente'")"
semk "H9b evento com rascunho alheio" cen_linha "F5g" agente_pedido_evento apev_rascunho_da_entrada
semk "H8 quantidade nula sem pendência passaria" cen_linha "F4c" agente_pedido_linha apl_sem_quantidade_e_pendencia
semk "H9 linha no rascunho de outra entrada" cen_linha "F5e" agente_pedido_linha apl_rascunho_da_entrada
sab "H10 policy aberta a qualquer autenticado" cen_acesso "F6a" "ALTER POLICY agente_pedido_linha_equipe_le ON public.agente_pedido_linha USING (true)" \
    "ALTER POLICY agente_pedido_linha_equipe_le ON public.agente_pedido_linha USING ($(q "SELECT qual FROM pg_policies WHERE policyname = 'agente_pedido_linha_equipe_le'"))"
sab "H11 service_role gravando no histórico" cen_acesso "F6e" "GRANT INSERT ON public.agente_pedido_config_historico TO service_role" "REVOKE INSERT ON public.agente_pedido_config_historico FROM service_role"
sabf "H12 religar aceita o ligado_em informado" cen_config "F7c|F7e|F7f" "private.agente_pedido_config_carimbar()" "ELSIF NEW.ativo AND NOT OLD.ativo THEN
    NEW.ligado_em := v_agora;" "ELSIF NEW.ativo AND NOT OLD.ativo THEN"
sabf "H12b recriar ligada aceita o ligado_em informado" cen_config "F7i" "private.agente_pedido_config_carimbar()" "NEW.ligado_em := CASE WHEN NEW.ativo THEN v_agora END;" ""
semk "H12c evento sem alvo" cen_entrada "F3g" agente_pedido_evento apev_com_alvo
semk "H12d escolha da equipe sem data" cen_entrada "F3f" agente_pedido_entrada ape_escolha_com_data
sabf "H12e data da escolha perdida" cen_origem "F2c|F2d|F2i|F2k" "$ORI" "SELECT max(ult.escolhido_em)" "SELECT max(ult.escolhido_em) - interval '1 day'"
sabf "H12f data de escolha que já não vale" cen_origem "F2k" "$ORI" "AND ult.para = escolhido.u AND public.whatsapp_vinculos_largos(p_chave) <@ ult.candidatos" "AND ult.para = escolhido.u"
sabf "H12g data de escolha de outra linha" cen_origem "F2k" "$ORI" "WHERE cv.phone_key = ANY (private.whatsapp_linha_provada(p_chave)) AND cv.customer_user_id" "WHERE cv.customer_user_id"
sabf "H13 trecho não expurgado" cen_expurgo "F8a|F8b" "$EXPF" "WHERE l.entrada_id = ANY (v_entradas) AND" "WHERE false AND"
sabf "H14 nome do contato não expurgado" cen_expurgo "F8a|F8b" "$EXPF" "WHERE e.id = ANY (v_entradas) AND e.contato_nome" "WHERE false AND e.contato_nome"
sabf "H15 campos novos sem retenção legal" cen_expurgo "F8a|F8b" "$EXPF" "WHERE NOT c.legal_hold AND c.id IN (" "WHERE c.id IN ("
sabf "H16 retenção só da conversa da entrada, não da irmã" cen_expurgo "F8a|F8b" "$EXPF" "m.conversation_id <> ALL (v_conversas)" "false"
sabf "H18 expurgo sem travar as conversas" cen_corrida "F9a|F9b" "$EXPF" "FOR SHARE SKIP LOCKED" ""
sabf "H19 expurgo que espera a conversa ocupada" cen_corrida "F9b" "$EXPF" "FOR SHARE SKIP LOCKED" "FOR SHARE"
eq "H17 tudo desfeito: catálogo igual ao de antes das sabotagens" "$(retrato)" "$CERTO_AG"
cenarios   # controle verde na mesma invocação

echo "── ZONA S — sabotagem do ARQUIVO: PRE e PÓS abortam, e o rollback não deixa resto"
espelha() { python3 - "$FUND" "$SAB/f.sql" "$1" "$2" <<'PY'
import sys
s, d, a, b = sys.argv[1:]
t = open(s, encoding="utf-8").read()
if t.count(a) != 1: sys.exit(f"espelho: '{a[:50]}' aparece {t.count(a)}x")
open(d, "w", encoding="utf-8").write(t.replace(a, b))
PY
}
nada() { q "SELECT count(*) FROM pg_class WHERE relname LIKE 'agente_pedido%'"; }
novo s0; tem "S0 controle: na foto de antes, o arquivo real aplica" "$(aplica)" "POS_AGENTE_FUNDACAO_OK"
novo s1; faz "$(troca "$CLI" "count(DISTINCT c.customer_user_id) = 1" "count(DISTINCT c.customer_user_id) =  1")"
tem "S1 PRE aborta com o corpo do cliente alheio" "$(aplica)" "PRE_AGENTE_FUNDACAO_FALHOU: corpo alheio ou ausente em public.whatsapp_cliente_do_telefone"
eq "S1b e nada ficou" "$(nada)" "0"
novo s2; faz "$(troca "$EXPF" "received_at < v_corte" "received_at <  v_corte")"
tem "S2 PRE aborta com o corpo do expurgo alheio" "$(aplica)" "PRE_AGENTE_FUNDACAO_FALHOU: corpo alheio ou ausente em private.expurgar"
novo s3; espelha "CREATE UNIQUE INDEX IF NOT EXISTS agente_pedido_entrada_uma_aberta_idx" "CREATE INDEX IF NOT EXISTS agente_pedido_entrada_uma_aberta_idx"
tem "S3 PÓS: índice que não é único" "$(aplica "$SAB/f.sql")" "sem o índice único de uma entrada aberta"
eq "S3b e nada ficou" "$(nada)" "0"
novo s7; espelha "ON public.agente_pedido_entrada (telefone_chave) WHERE" "ON public.agente_pedido_entrada (id) WHERE"
tem "S7 PÓS: índice único na coluna errada" "$(aplica "$SAB/f.sql")" "sem o índice único de uma entrada aberta"
novo s4; espelha "FROM PUBLIC, anon, authenticated, service_role', t);" "FROM PUBLIC, authenticated, service_role', t);"
tem "S4 PÓS: REVOKE que esquece anon (o default do Supabase o abre)" "$(aplica "$SAB/f.sql")" "POS_AGENTE_FUNDACAO_FALHOU: privilégio INSERT"
novo s5; espelha "    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);" ""
tem "S5 PÓS: tabelas sem RLS" "$(aplica "$SAB/f.sql")" "não existem todas com RLS"
novo s8; aplica >/dev/null; faz "CREATE POLICY aberta ON public.agente_pedido_linha FOR SELECT TO PUBLIC USING (true)"
tem "S8 PÓS: policy a mais que abre a leitura ao cliente" "$(aplica)" "restrições ou policies diferentes"
novo s9; aplica >/dev/null; faz "ALTER TABLE public.agente_pedido_linha DROP CONSTRAINT apl_quantidade_valida, ADD CONSTRAINT apl_quantidade_valida CHECK (true)"
tem "S9 PÓS: restrição com o nome certo e sem efeito" "$(aplica)" "restrições ou policies diferentes"
novo s10; faz "CREATE ROLE papel_da_plataforma; ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT INSERT ON TABLES TO papel_da_plataforma"
tem "S10 PÓS: papel inesperado com escrita por default" "$(aplica)" "papel inesperado escreve"
novo s6; aplica >/dev/null; faz "UPDATE public.agente_pedido_config SET ativo = true, telefone_da_conta = '3732220001', ligado_em = now()"
tem "S6 re-aplicar com o agente ligado aborta" "$(aplica)" "precisa ter uma linha e estar desligada"
eq "S6b e ele segue ligado (o rollback não desliga nada)" "$(q "SELECT ativo FROM public.agente_pedido_config")" "t"
prod

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_AGENTE_FUNDACAO_OK"
[ "$FAIL" -eq 0 ]
