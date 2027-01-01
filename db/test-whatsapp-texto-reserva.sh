#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — a reserva do texto livre (whatsapp-send): uma intenção, no máximo um POST; dúvida não vence.
# Migration sob prova: 20270101180000_whatsapp_texto_reserva.sql, sobre as REAIS do canal (setup e utilitários lidos de
# db/test-whatsapp-vinculo-escolhido.sh, que lê os do motor, para não divergir).
# Rode: bash db/test-whatsapp-texto-reserva.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-texto-reserva.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5498}"
BASE_VIN="$REPO_ROOT/db/test-whatsapp-vinculo-escolhido.sh"
BASE_MOTOR="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
trecho() { # trecho <marcador inicial> <marcador final>: linhas do 1º ao anterior ao 2º, exigindo os dois
  local a b; a=$(grep -nF -- "$1" "$BASE_VIN" | head -1 | cut -d: -f1); b=$(grep -nF -- "$2" "$BASE_VIN" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { echo "❌ setup: marcador ausente em $BASE_VIN" >&2; exit 1; }
  sed -n "${a},$((b - 1))p" "$BASE_VIN" | grep -v '^REPO_ROOT='; }
T1="$(mktemp /tmp/setup-texto1.XXXXXX)"; T2="$(mktemp /tmp/setup-texto2.XXXXXX)"
trecho 'MOTOR=' 'echo "── ZONA A' > "$T1"
trecho '# a base do motor não conhece a trilha' '# ── cenário comum' > "$T2"
# wbr (webhook bruto, sem registro) e reg (a edge registrando), de um só lugar
for f in wbr reg; do
  [ "$(grep -c "^$f() {" "$BASE_MOTOR")" = 1 ] || { echo "❌ setup: $f() ausente em $BASE_MOTOR" >&2; exit 1; }
  sed -n "/^$f() {/,/}\$/p" "$BASE_MOTOR" >> "$T2"
done
# shellcheck disable=SC1090
. "$T1"
P -q -1 -f "$NOVA" > "$SAB/pre.log" 2>&1 || { bad "A0 a migration da escolha não aplicou"; exit 1; }
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261224140000_whatsapp_escolha_e_aceite_na_linha.sql" > "$SAB/pre2.log" 2>&1 \
  || { bad "A0b a migration da linha não aplicou"; exit 1; }
# shellcheck disable=SC1090
. "$T2"
rm -f "$T1" "$T2"

MIGV="$REPO_ROOT/supabase/migrations/20261231220000_whatsapp_envio_veto.sql"
MIGT="$REPO_ROOT/supabase/migrations/20270101180000_whatsapp_texto_reserva.sql"
P -q -1 -f "$MIGV" > "$SAB/veto.log" 2>&1 || { bad "A0c a migration do veto não aplicou"; exit 1; }
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261224190000_whatsapp_linha_dividida.sql" > "$SAB/linha.log" 2>&1 \
  || { bad "A0d a migration da conversa dividida não aplicou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/linha.log")"; exit 1; }
P -q -1 -f "$REPO_ROOT/supabase/migrations/20270101190000_whatsapp_voltar_parar_linha.sql" > "$SAB/voltar.log" 2>&1 \
  || { bad "A0e a migration do VOLTAR/PARAR não aplicou: $(grep -m3 -E 'ERROR|FALHOU' "$SAB/voltar.log")"; exit 1; }
RES="public.whatsapp_texto_reservar(uuid,uuid,text,uuid)"; FIN="public.whatsapp_texto_finalizar(uuid,text,text,text)"; VET="public.whatsapp_texto_veto(uuid,text)"
corpos() { q "SELECT string_agg(md5(prosrc), ',' ORDER BY proname) FROM pg_proc WHERE proname LIKE 'whatsapp\_texto\_%'"; }
UA=aaaaaaaa-0000-4000-8000-000000000001; UB=aaaaaaaa-0000-4000-8000-000000000002; UC=aaaaaaaa-0000-4000-8000-000000000003

echo "── ZONA A — aplicação"
q "CREATE FUNCTION $VET RETURNS text LANGUAGE sql AS 'SELECT ''livre''::text'" >/dev/null 2>&1 \
  || q "CREATE FUNCTION public.whatsapp_texto_veto(a uuid, b text) RETURNS text LANGUAGE sql AS 'SELECT ''livre''::text'" >/dev/null
if P -q -1 -f "$MIGT" > "$SAB/g.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: corpo alheio"; fi
q "DROP FUNCTION $VET" >/dev/null
if P -q -1 -f "$MIGT" > "$SAB/n.log" 2>&1; then ok "A2 migration aplica (PRE + tabela + funções + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log")"; exit 1; fi
CERTO="$(corpos)"
if P -q -1 -f "$MIGT" > "$SAB/n2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi

# como a edge: service_role. res <chave> <phone_key da conversa> <texto> ⇒ resultado|status existente|wa id
resql() { echo "SELECT r.resultado || '|' || COALESCE(r.status_existente, '-') || '|' || COALESCE(r.wa_message_id, '-') FROM public.whatsapp_texto_reservar('$1', '$2', '$3', NULL) r"; }
cid() { q "SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$1'"; }
res() { Pq -c "SET ROLE service_role;" -c "$(resql "$1" "$(cid "$2")" "$3")" 2>&1 | tail -1 || true; }
eid() { q "SELECT COALESCE((SELECT id FROM public.whatsapp_texto_envios WHERE chave = '$1' ORDER BY criado_em LIMIT 1), '00000000-0000-0000-0000-000000000000')"; }
fin() { Pq -c "SET ROLE service_role;" -c "SELECT public.whatsapp_texto_finalizar('$(eid "$1")', '$2', ${3:-NULL}, NULL)::text" 2>&1 | tail -1 || true; }
vet() { Pq -c "SET ROLE service_role;" -c "SELECT public.whatsapp_texto_veto('$(eid "$1")', '$2')" | tail -1; }
st()  { q "SELECT status || '|' || COALESCE(wa_message_id, '-') FROM public.whatsapp_texto_envios WHERE chave = '$1'"; }
n()   { q "SELECT count(*) FROM public.whatsapp_texto_envios WHERE status <> 'vinculado'"; }
# a base do motor não conhece esta tabela: o TRUNCATE das conversas precisa levá-la junto
case "$(declare -f base)" in *"public.whatsapp_inbound_paradas;"*) ;; *) echo "❌ setup: âncora do TRUNCATE ausente em base()" >&2; exit 1;; esac
eval "$(declare -f base | sed 's/public\.whatsapp_inbound_paradas;/public.whatsapp_inbound_paradas, public.whatsapp_texto_envios;/')"
zera() { base; }

# corrida <chave A> <chave B> [texto de B] [conversa de B]: A reserva e segura a transação até VER alguém bloqueado por ela (pg_blocking_pids, não sleep).
# Devolve: bloqueou? / resultado de A / resultado de B
corrida() {
  local c; c="$(cid "$K1")"
  P -q -tA > "$SAB/ca.txt" 2>&1 <<SQL &
SET ROLE service_role;
BEGIN;
$(resql "$1" "$c" oi);
SELECT 'x' FROM pg_advisory_lock(770101);
DO \$w\$ DECLARE b boolean := false; BEGIN
  FOR i IN 1..300 LOOP
    SELECT EXISTS (SELECT 1 FROM pg_locks l WHERE NOT l.granted AND pg_backend_pid() = ANY (pg_blocking_pids(l.pid))) INTO b;
    EXIT WHEN b; PERFORM pg_sleep(0.01);
  END LOOP;
  PERFORM set_config('t.bloqueou', b::text, false);
END \$w\$;
COMMIT;
SELECT 'bloqueou=' || current_setting('t.bloqueou');
SQL
  local pa=$!
  for _ in $(seq 1 200); do
    [ "$(q "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 770101 AND granted")" = 1 ] && break; sleep 0.05; done
  local b; b="$(Pq -c "SET ROLE service_role;" -c "$(resql "$2" "${4:-$c}" "${3:-oi}")" 2>&1 | tail -1)"
  wait "$pa" || true
  echo "$(grep -o 'bloqueou=.*' "$SAB/ca.txt") $(grep -m1 '|' "$SAB/ca.txt") $b"
}

cenarios() {
  local k
  echo "── ZONA C — uma intenção, um envio"
  zera
  eq "C1 primeira reserva" "$(res $UA "$K1" oi)" "reservado|-|-"
  eq "C2 mesma chave em voo não reserva de novo" "$(res $UA "$K1" oi)" "duplicado|em_voo|-"
  eq "C3 outra chave, mesmo texto em voo" "$(res $UB "$K1" oi)" "duplicado|em_voo|-"
  eq "C4 outro texto passa" "$(res $UC "$K1" tchau)" "reservado|-|-"
  eq "C5 mesmo texto em outra conversa passa" "$(res aaaaaaaa-0000-4000-8000-000000000005 "$K2" oi)" "reservado|-|-"
  eq "C6 mesma chave com outro texto" "$(res $UA "$K1" outro)" "conflito_payload|-|-"
  eq "C7 mesma chave em outra conversa" "$(res $UA "$K2" oi)" "conflito_payload|-|-"
  eq "C8 espaço a mais é outro texto: a chave não confunde os dois" "$(res $UA "$K1" 'oi ')" "conflito_payload|-|-"

  eq "C9 chave já usada não ouve conversa inexistente" "$(Pq -c "$(resql $UA "$X" oi)")" "conflito_payload|-|-"

  echo "  ── chave barrada pelo texto de outra"
  zera; res $UA "$K1" oi >/dev/null; res $UB "$K1" oi >/dev/null; fin $UA enviado "'w1'" >/dev/null
  eq "B1 o 1º terminou: a chave barrada responde por ele, não reserva" "$(res $UB "$K1" oi)" "duplicado|enviado|w1"
  eq "B2 a chave barrada não aceita outro texto" "$(res $UB "$K1" outro)" "conflito_payload|-|-"
  zera; res $UA "$K1" oi >/dev/null; res $UB "$K1" oi >/dev/null; fin $UA recusado >/dev/null
  eq "B3 o 1º foi recusado: a barrada também é final" "$(res $UB "$K1" oi)/$(res $UC "$K1" oi)" "duplicado|recusado|-/reservado|-|-"
  zera; res $UA "$K1" oi >/dev/null; q "UPDATE public.whatsapp_texto_envios SET criado_em = criado_em - interval '3 minutes'" >/dev/null
  eq "B4 em voo há 3 min é edge que morreu: dúvida, e não reabre" "$(res $UA "$K1" oi)" "duplicado|incerto|-"

  eq "B5 o desfecho atrasado não desfaz a dúvida, e outra chave segue barrada" \
    "$(fin $UA enviado "'w1'")/$(st $UA)/$(res $UB "$K1" oi)" "false/incerto|-/duplicado|incerto|-"
  zera; res $UA "$K1" oi >/dev/null; res $UB "$K1" oi >/dev/null; fin $UA enviado "'w1'" >/dev/null
  res $UC "$K1" oi >/dev/null; fin $UC recusado >/dev/null
  eq "B6 a barrada responde pelo envio que a barrou, não pelo mais recente" "$(res $UB "$K1" oi)" "duplicado|enviado|w1"

  echo "  ── os índices, sem a função na frente"
  local s w
  for k in 'I1|em_voo|' 'I2|incerto|' 'I3|enviado_sem_historico|w9'; do IFS='|' read -r k s w <<<"$k"; zera
    tem "$k dois $s do mesmo texto" "$(comorole postgres "INSERT INTO public.whatsapp_texto_envios (chave, conversation_id, texto_sha256, status, wa_message_id) SELECT u, '$(cid "$K1")', 'h', '$s', NULLIF('$w', '') FROM unnest(ARRAY['$UA', '$UB']::uuid[]) u")" "23505"; done
  tem "I4 a mesma chave duas vezes" "$(comorole postgres "INSERT INTO public.whatsapp_texto_envios (chave, conversation_id, texto_sha256) SELECT '$UA', '$(cid "$K1")', h FROM unnest(ARRAY['h1', 'h2']) h")" "23505"

  echo "  ── desfecho"
  zera; res $UA "$K1" oi >/dev/null
  eq "D1 aceite gravado" "$(fin $UA enviado "'w1'")/$(st $UA)" "true/enviado|w1"
  eq "D2 desfecho é final: um atrasado não muda" "$(fin $UA incerto)/$(st $UA)" "false/enviado|w1"
  eq "D3 reenvio da mesma chave devolve o envio" "$(res $UA "$K1" oi)" "duplicado|enviado|w1"
  eq "D4 mesmo texto depois de enviado e registrado volta a ser permitido" "$(res $UB "$K1" oi)" "reservado|-|-"
  fin $UB recusado >/dev/null
  eq "D5 recusado é final para a chave" "$(res $UB "$K1" oi)" "duplicado|recusado|-"
  eq "D6 depois da recusa, outra chave pode" "$(res $UC "$K1" oi)" "reservado|-|-"
  fin $UC incerto >/dev/null
  # a dúvida não vence com o tempo: 30 dias depois continua barrando
  q "UPDATE public.whatsapp_texto_envios SET criado_em = criado_em - interval '30 days', finalizado_em = finalizado_em - interval '30 days'" >/dev/null
  eq "D7 incerto de 30 dias ainda barra o mesmo texto" "$(res aaaaaaaa-0000-4000-8000-000000000004 "$K1" oi)" "duplicado|incerto|-"
  zera; res $UA "$K1" oi >/dev/null; fin $UA enviado_sem_historico "'w2'" >/dev/null
  eq "D8 enviado sem histórico barra o mesmo texto" "$(res $UB "$K1" oi)" "duplicado|enviado_sem_historico|w2"
  zera; res $UA "$K1" oi >/dev/null
  tem "D9 enviado sem id do provedor não grava" "$(comorole service_role "SELECT public.whatsapp_texto_finalizar('$(eid $UA)', 'enviado', NULL, NULL)")" "23514"
  tem "D10 recusado com id do provedor não grava" "$(comorole service_role "SELECT public.whatsapp_texto_finalizar('$(eid $UA)', 'recusado', 'w3', NULL)")" "23514"
  tem "D11 voltar a em_voo é inválido" "$(comorole service_role "SELECT public.whatsapp_texto_finalizar('$(eid $UA)', 'em_voo', NULL, NULL)")" "22023"
  tem "D12 apagar a conversa não apaga a memória do envio" "$(comorole postgres "DELETE FROM public.whatsapp_conversations WHERE phone_key = '$K1'")" "23503"

  echo "  ── corrida em duas conexões"
  zera; eq "E1 mesma chave: a 2ª espera e não reserva" "$(corrida $UA $UA)/$(n)" "bloqueou=true reservado|-|- duplicado|em_voo|-/1"
  zera; eq "E2 mesmo texto, chaves diferentes: a 2ª espera e não reserva" "$(corrida $UA $UB)/$(n)" "bloqueou=true reservado|-|- duplicado|em_voo|-/1"
  zera; eq "E3 mesma chave, textos diferentes: a 2ª espera e é conflito" "$(corrida $UA $UA tchau)/$(n)" "bloqueou=true reservado|-|- conflito_payload|-|-/1"
  zera; eq "E4 chave ainda gravando não ouve conversa inexistente" "$(corrida $UA $UA oi "$X")/$(n)" "bloqueou=true reservado|-|- conflito_payload|-|-/1"

  echo "  ── veto"
  zera; res $UA "$K1" oi >/dev/null
  eq "V1 nada mudou ⇒ livre" "$(vet $UA "$K1")" "livre"
  eq "V2 telefone do POST diferente do da conversa" "$(vet $UA "$K2")" "telefone_mudou"
  wbr t1 553799990001 PARAR
  eq "V3 PARAR ainda não registrado ⇒ vetado" "$(vet $UA "$K1")" "parada_sem_fato"
  reg t1 553799990001 PARAR >/dev/null
  eq "V4 PARAR registrado ⇒ vetado" "$(vet $UA "$K1")" "opt_out"
  zera; res $UA "$K1" oi >/dev/null; fin $UA recusado >/dev/null
  eq "V5 envio encerrado não autoriza POST" "$(vet $UA "$K1")" "envio_encerrado"
  eq "V6 envio inexistente" "$(q "SELECT public.whatsapp_texto_veto(NULL, '$K1')")" "envio_inexistente"

  echo "  ── variantes do telefone (o que a busca da edge conferia, largo demais)"
  # alvo que recebe | telefone em opt_out | esperado
  local alvo par esp
  for k in 'V7|37999990001|3799990001|opt_out' 'V8|3799990001|37999990001|opt_out' 'V9|+33987654321|33987654321|livre' \
           'V10|33987654321|+33987654321|livre' 'V11|11932345678|1132345678|livre'; do
    IFS='|' read -r k alvo par esp <<<"$k"
    zera
    q "DELETE FROM public.whatsapp_conversations WHERE phone_key IN ('$alvo', '$par')" >/dev/null
    q "INSERT INTO public.whatsapp_conversations (phone_key, phone_e164, opt_in_status) VALUES ('$alvo', NULL, 'unknown'), ('$par', NULL, 'opt_out')" >/dev/null
    res $UA "$alvo" oi >/dev/null
    eq "$k envio a $alvo com opt-out de $par" "$(vet $UA "$alvo")" "$esp"
  done

  echo "  ── entrada e acesso"
  zera
  tem "F1 texto vazio" "$(comorole service_role "SELECT * FROM public.whatsapp_texto_reservar('$UA', '$(cid "$K1")', '  ')")" "22023"
  tem "F2 chave nula" "$(comorole service_role "SELECT * FROM public.whatsapp_texto_reservar(NULL, '$(cid "$K1")', 'oi')")" "22023"
  eq "F3 conversa inexistente" "$(Pq -c "$(resql $UA "$X" oi)")" "conversa_inexistente|-|-"
  tem "F4 o app não reserva" "$(como "$S" "SELECT * FROM public.whatsapp_texto_reservar('$UA', '$X', 'oi')")" "42501"
  tem "F5 o app não finaliza" "$(como "$S" "SELECT public.whatsapp_texto_finalizar('$X', 'incerto', NULL, NULL)")" "42501"
  tem "F6 o app não lê a tabela" "$(como "$S" "SELECT * FROM public.whatsapp_texto_envios")" "42501"
  tem "F7 nem a service_role grava direto" "$(comorole service_role "INSERT INTO public.whatsapp_texto_envios (chave) VALUES ('$UA')")" "42501"
  tem "F8 anon não confere o veto" "$(comorole anon "SELECT public.whatsapp_texto_veto('$X', 'x')")" "42501"
}
echo
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
q "SELECT string_agg(pg_get_functiondef(f::regprocedure) || ';', E'\n') FROM unnest(ARRAY['$RES', '$FIN', '$VET']) f" > "$SAB/certos.sql"
UIDX="$(q "SELECT pg_get_indexdef('public.whatsapp_texto_envios_duvida_uidx'::regclass)")"
restaura() { q "TRUNCATE public.whatsapp_texto_envios" >/dev/null; P -q -f "$SAB/certos.sql" >/dev/null
  q "DROP INDEX IF EXISTS public.whatsapp_texto_envios_duvida_uidx" >/dev/null; q "$UIDX" >/dev/null
  eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# exige EXATAMENTE os vermelhos declarados: a menos = não discrimina; a mais = caiu por outro motivo
sabota() { roda_quieto
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi; restaura "${1%% *}"; }
idx() { q "DROP INDEX public.whatsapp_texto_envios_duvida_uidx" >/dev/null
  [ -z "$1" ] || q "CREATE UNIQUE INDEX whatsapp_texto_envios_duvida_uidx ON public.whatsapp_texto_envios (conversation_id, texto_sha256) WHERE status IN ($1)" >/dev/null; }
restaura "controle"; roda_quieto
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "H0 controle: sem sabotagem, nenhum cenário vermelho"
idx ""; sabota "H1 sem o índice da dúvida" "I1|I2|I3"
idx "'incerto', 'enviado_sem_historico'"; sabota "H2 em_voo não barra outra chave" "I1"
idx "'em_voo', 'enviado_sem_historico'"; sabota "H3 incerto não barra outra chave" "I2"
idx "'em_voo', 'incerto'"; sabota "H4 enviado sem histórico não barra" "I3"
alheio "$FIN" " AND e.status = 'em_voo'" ""; sabota "H5 desfecho atrasado sobrescreve" "B5|D2|D3|D4|D5|D6"
alheio "$RES" " OR v_ja.texto_sha256 <> v_hash" ""; sabota "H6 mesma chave aceita outro texto" "C6|C8|B2|E3"
alheio "$RES" "v_ja.conversation_id <> p_conversa OR " ""; sabota "H7 mesma chave aceita outra conversa" "C7|C9|E4"
alheio "$RES" "SELECT e.* INTO v_ja FROM public.whatsapp_texto_envios e WHERE e.chave = p_chave;" "UPDATE public.whatsapp_texto_envios e SET status = 'em_voo' WHERE e.chave = p_chave AND e.status = 'recusado' RETURNING e.id INTO v_id;
  IF v_id IS NOT NULL THEN RETURN QUERY SELECT 'reservado'::text, v_id, NULL::text, NULL::text; RETURN; END IF;
  SELECT e.* INTO v_ja FROM public.whatsapp_texto_envios e WHERE e.chave = p_chave;"; sabota "H8 recusado reabre" "D5|D6"
alheio "$VET" "IF v_chave IS DISTINCT FROM p_chave_telefone THEN RETURN 'telefone_mudou'; END IF;" ""; sabota "H9 veto sem o telefone do POST" "V2"
alheio "$VET" "IF v_status <> 'em_voo' THEN RETURN 'envio_encerrado'; END IF;" ""; sabota "H10 veto autoriza envio encerrado" "V5"
alheio "$VET" "RETURN public.whatsapp_envio_veto(v_conversa);" "RETURN 'livre';"; sabota "H11 veto sem o PARAR" "V3|V4|V7|V8"
q "GRANT EXECUTE ON FUNCTION $RES, $FIN TO authenticated; GRANT SELECT ON public.whatsapp_texto_envios TO authenticated" >/dev/null
sabota "H12 o app alcança as RPCs e a tabela" "F4|F5|F6"
q "REVOKE EXECUTE ON FUNCTION $RES, $FIN FROM authenticated; REVOKE SELECT ON public.whatsapp_texto_envios FROM authenticated" >/dev/null
q "ALTER TABLE public.whatsapp_texto_envios DROP CONSTRAINT whatsapp_texto_envios_chave_key" >/dev/null
sabota "H13 a chave deixa de ser única" "I4"
q "ALTER TABLE public.whatsapp_texto_envios ADD CONSTRAINT whatsapp_texto_envios_chave_key UNIQUE (chave)" >/dev/null
alheio "$RES" "'vinculado', v_barra)" "'recusado', NULL)"; sabota "H14 a chave barrada não fica presa a ninguém" "C3|B1|B5|B6|D7|D8|E2"
alheio "$RES" "interval '2 minutes'" "interval '100 years'"; sabota "H15 em_voo abandonado nunca vira dúvida" "B4|B5"
alheio "$RES" "SET status = 'incerto'," "SET status = e.status,"; sabota "H16 a dúvida por abandono não é gravada" "B4|B5"
alheio "$RES" "AND b.status IN ('em_voo', 'incerto', 'enviado_sem_historico')" "AND false"; sabota "H17 a reserva não procura quem barra" "C3|B1|B3|B5|B6|D7|D8|E2"
alheio "$RES" "PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_texto:chave:' || p_chave::text, 0));" ""; sabota "H18 sem a trava da chave" "E1|E3|E4"
alheio "$RES" "PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_texto:texto:' || p_conversa::text || ':' || v_hash, 0));" ""; sabota "H19 sem a trava do texto" "E2"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_TEXTO_RESERVA_OK"
