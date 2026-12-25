#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — a vendedora escolhe o cliente da conversa quando o telefone está em mais de um cadastro.
# Migration sob prova: 20261224120000_whatsapp_vinculo_escolhido.sql, sobre as REAIS do canal (o setup, a ZONA 2 e os
# utilitários são lidos de db/test-whatsapp-disparo-rota.sh até a ZONA 4, para não divergir).
# Rode: bash db/test-whatsapp-vinculo-escolhido.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-vinculo-escolhido.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOTOR="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
export PGPORT_TEST="${PGPORT_TEST:-5491}"
SETUP="$(mktemp "/tmp/setup-escolhido.XXXXXX")"
LIM=$(grep -n "^# ZONA 4 — ASSERTS" "$MOTOR" | head -1 | cut -d: -f1)
[ -n "$LIM" ] || { echo "❌ setup: marcador da ZONA 4 não encontrado em $MOTOR"; exit 1; }
sed -n "1,$((LIM - 2))p" "$MOTOR" | grep -v '^REPO_ROOT=' > "$SETUP"
# shellcheck disable=SC1090
. "$SETUP"
rm -f "$SETUP"

NOVA="$REPO_ROOT/supabase/migrations/20261224120000_whatsapp_vinculo_escolhido.sql"
for m in 20261221170000_whatsapp_vinculo_telefone_cliente 20261222130000_whatsapp_vinculo_serie6; do
  P -q -1 -f "$REPO_ROOT/supabase/migrations/$m.sql" > "$SAB/pre.log" 2>&1 || { bad "A0g $m falhou"; exit 1; }
done
# colunas de prod que a leitura dos candidatos usa (psql-ro 24/12); a carteira de verdade no lugar do stub vazio
P -q <<'SQL'
ALTER TABLE public.profiles ADD COLUMN document text, ADD COLUMN cnpj text, ADD COLUMN razao_social text;
CREATE OR REPLACE FUNCTION private.clientes_contato_visiveis(_uid uuid) RETURNS SETOF uuid
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT ca.customer_user_id FROM public.carteira_assignments ca WHERE ca.owner_user_id = _uid $f$;
GRANT USAGE ON SCHEMA public TO authenticated, anon;
GRANT SELECT, UPDATE ON public.whatsapp_conversations TO authenticated;
SQL
S2=44444444-4444-4444-4444-444444444444   # outra vendedora
P -q -c "INSERT INTO auth.users(id) VALUES ('$S2') ON CONFLICT DO NOTHING; INSERT INTO public.user_roles VALUES ('$S2','employee')"

VIN="public.whatsapp_conversa_vincular(uuid,uuid,uuid,uuid[])"
CAN="public.get_whatsapp_conversa_candidatos(uuid)"
CON="public.whatsapp_vinculo_confirmado(text,uuid,uuid[])"
LEI="public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)"
GUA="public.whatsapp_conversations_guarda_evidencia()"
corpos() { q "SELECT string_agg(md5(p.prosrc), '|' ORDER BY p.oid::regprocedure::text) FROM pg_proc p WHERE p.oid = ANY (ARRAY['$VIN','$CAN','$CON','$LEI','$GUA']::regprocedure[])"; }
alheio() { q "DO \$x\$ DECLARE d text := pg_get_functiondef('$1'::regprocedure); BEGIN
  IF (length(d) - length(replace(d, \$a\$$2\$a\$, ''))) IS DISTINCT FROM length(\$a\$$2\$a\$) THEN RAISE EXCEPTION 'ancora: precisa 1x'; END IF;
  EXECUTE replace(d, \$a\$$2\$a\$, \$b\$$3\$b\$); END \$x\$;" >/dev/null; }

echo "── ZONA A — aplicação"
alheio "$LEI" "RETURN 'legal_hold';" "RETURN 'legal_hold'; -- alheio"
if P -q -1 -f "$NOVA" > "$SAB/g.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU"; fi
eq "A1b e nada ficou para trás" "$(q "SELECT to_regclass('public.whatsapp_conversa_vinculos') IS NULL")" "t"
alheio "$LEI" "RETURN 'legal_hold'; -- alheio" "RETURN 'legal_hold';"
if P -q -1 -f "$NOVA" > "$SAB/n.log" 2>&1; then ok "A2 migration aplica (PRE + objetos + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log")"; exit 1; fi
CERTO="$(corpos)"
if P -q -1 -f "$NOVA" > "$SAB/n2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi

# a base do motor não conhece a trilha (FK para a conversa): entra no MESMO TRUNCATE
eval "$(declare -f base | sed 's/public\.whatsapp_conversations,/public.whatsapp_conversations, public.whatsapp_conversa_vinculos,/')"
# ── cenário comum: K1 está no cadastro de C1 (carteira de S) e de C2 (carteira de S); C3 é da outra vendedora
par() {
  base
  q "UPDATE public.profiles SET phone = '(37) 9999-0001', name = 'Joao', document = '123.456.789-01' WHERE user_id = '$C1';
     UPDATE public.profiles SET phone = '(37) 9999-0001', name = 'Marcenaria', razao_social = 'Marcenaria LTDA', cnpj = '12.345.678/0001-95' WHERE user_id = '$C2';
     DELETE FROM public.whatsapp_conversations WHERE phone_key <> '$K1';
     UPDATE public.whatsapp_conversations SET customer_user_id = NULL WHERE phone_key = '$K1';
     DELETE FROM public.whatsapp_disparo_rota_log;
     INSERT INTO public.carteira_assignments (customer_user_id, owner_user_id) VALUES ('$C1','$S'), ('$C2','$S'), ('$C3','$S2')" >/dev/null
  q "TRUNCATE public.whatsapp_consentimentos" >/dev/null
}
CONV() { q "SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$K1'"; }
dono() { q "SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_conversations WHERE phone_key = '$K1'"; }
nul() { if [ "$1" = NULL ]; then echo NULL; else echo "'$1'"; fi; }
# vistos: os cadastros que a tela mostraria AGORA (a lista que ela manda de volta ao confirmar)
vistos() { q "SELECT quote_literal(public.whatsapp_vinculos_largos('$K1')::text) || '::uuid[]'"; }
# vinc <uid> <cliente> <esperado|NULL> [vistos] — pela RPC, como a tela chama; devolve 'OK' ou SQLSTATE:mensagem
vinc() { como "$1" "SELECT public.whatsapp_conversa_vincular('$(CONV)', '$2', $(nul "$3"), ${4:-$(vistos)})"; }
vincval() { comoval "$1" "SELECT public.whatsapp_conversa_vincular('$(CONV)', '$2', $(nul "$3"), ${4:-$(vistos)})"; }
trilha() { q "SELECT count(*) FROM public.whatsapp_conversa_vinculos"; }
# ofertas_inbound: o cliente mandou OFERTAS quando a conversa ainda não tinha dono
ofertas_inbound() { q "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, origem, wa_message_id)
   VALUES (NULL, 'ofertas', '+55$K1', 'OFERTAS (WhatsApp)', now() - interval '2 hours', 'inbound_palavra', 'wamid.X')" >/dev/null; }
# motor no telefone K1 (o resv do setup usa a chave do cadastro antigo do cliente)
mresv() { resv "$1" "ARRAY['$K1']"; }
mfinal() { tpl "$(dk "$1")" "$K1" "+55$K1" proposta NULL; }

cenarios() {
  echo "  ── escolha"
  par
  eq "B1 a vendedora liga a conversa sem dono" "$(vincval "$S" "$C2" NULL)" "vinculado"
  eq "B2 a conversa passa a ser do escolhido, com o operador da carteira" "$(dono)|$(q "SELECT assigned_operator_id FROM public.whatsapp_conversations WHERE phone_key = '$K1'")" "$C2|$S"
  eq "B3 a trilha guarda quem, de, para e os cadastros vistos" \
     "$(q "SELECT COALESCE(de::text,'NULO') || '|' || para || '|' || escolhido_por || '|' || (candidatos @> ARRAY['$C1','$C2']::uuid[] AND cardinality(candidatos) = 2) FROM public.whatsapp_conversa_vinculos")" "NULO|$C2|$S|true"
  eq "B4 corrigir a escolha funciona" "$(vincval "$S" "$C1" "$C2")|$(dono)|$(trilha)" "vinculado|$C1|2"
  par; vinc "$S" "$C2" NULL >/dev/null
  tem "B5 tela desatualizada não sobrescreve a escolha de outra pessoa" "$(vinc "$M" "$C1" NULL)" "WV001"
  eq "B5b e a conversa fica como estava" "$(dono)|$(trilha)" "$C2|1"
  par
  tem "B6 cliente que não tem o número no cadastro é recusado" "$(vinc "$M" "$C3" NULL)" "WV003"
  eq "B6b nada muda" "$(dono)|$(trilha)" "NULO|0"
  par; q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1', opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  tem "B7 conversa em opt_out não troca de cliente (o veto iria junto)" "$(vinc "$S" "$C2" "$C1")" "WV002"
  eq "B7b segue do cliente de antes" "$(dono)" "$C1"
  tem "B8 conversa inexistente" "$(como "$S" "SELECT public.whatsapp_conversa_vincular('$X', '$C1', NULL, ARRAY['$C1']::uuid[])")" "P0002"
  par; local lista; lista="$(vistos)"; ofertas_inbound
  q "UPDATE public.profiles SET phone = '(37) 9999-0001' WHERE user_id = '$C3'" >/dev/null
  tem "B9 cadastro que entrou com a tela aberta: recusa em vez de registrar como visto" "$(vinc "$S" "$C2" NULL "$lista")" "WV004"
  eq "B9b nada muda e o motor segue barrando" "$(dono)|$(trilha)|$(mresv "$C2")" "NULO|0|telefone_sem_dono_inequivoco"
  tem "B10 sem dizer o que viu não se escolhe" "$(vinc "$S" "$C2" NULL NULL)" "WV004"

  echo "  ── quem pode"
  par
  tem "C1 cliente final não escolhe" "$(vinc "$U" "$C1" NULL)" "42501:escolher o cliente"
  tem "C2 anon não executa" "$(comorole anon "SELECT public.whatsapp_conversa_vincular('$(CONV)', '$C1', NULL, ARRAY['$C1']::uuid[])")" "42501"
  tem "C3 vendedora não liga cliente de outra carteira" "$(vinc "$S2" "$C1" NULL)" "42501:cliente fora"
  q "UPDATE public.carteira_assignments SET owner_user_id = '$S2' WHERE customer_user_id = '$C2'" >/dev/null
  vinc "$S" "$C1" NULL >/dev/null
  tem "C4 nem tira a conversa do cliente de outra carteira" "$(vinc "$S2" "$C2" "$C1")" "WV005"
  eq "C4b a conversa fica" "$(dono)" "$C1"
  eq "C5 a gestão pode" "$(vincval "$M" "$C2" "$C1")|$(dono)" "vinculado|$C2"
  tem "C6 UPDATE direto do app no cliente da conversa é recusado" "$(como "$S" "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1' WHERE phone_key = '$K1'")" "42501:o cliente da conversa só muda"
  eq "C6b outro campo segue editável (a guarda não fecha demais)" "$(como "$S" "UPDATE public.whatsapp_conversations SET status = 'fechada' WHERE phone_key = '$K1'")" "OK"
  tem "C7 a trilha não se grava pelo app" "$(como "$S" "INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, para, candidatos, escolhido_por) VALUES ('$(CONV)', '$C1', ARRAY['$C1']::uuid[], '$S')")" "42501"
  eq "C8 cliente final não lê a trilha; a equipe lê" "$(comoval "$U" "SELECT count(*) FROM public.whatsapp_conversa_vinculos")|$(comoval "$S" "SELECT count(*) FROM public.whatsapp_conversa_vinculos")" "0|2"

  echo "  ── candidatos na tela"
  par; q "UPDATE public.carteira_assignments SET owner_user_id = '$S2' WHERE customer_user_id = '$C1';
          INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi) VALUES ('$C2','faturado','2026-12-01'), ('$C2','cancelado','2026-12-20')" >/dev/null
  eq "D1 mostra o da carteira com nome, documento mascarado e última compra (cancelado não conta); o alheio sem nome nem documento" \
     "$(comoval "$S" "SELECT string_agg(concat_ws(',', cliente_id::text, atual::text, pode_escolher::text, COALESCE(nome,'-'), COALESCE(documento_tipo,'-'), COALESCE(documento_final,'-'), COALESCE(ultima_compra::text,'-')), ' ' ORDER BY cliente_id) FROM public.get_whatsapp_conversa_candidatos('$(CONV)')")" \
     "$C1,false,false,-,-,-,- $C2,false,true,Marcenaria LTDA,CNPJ,0195,2026-12-01"
  tem "D2 cliente final não lista cadastros" "$(como "$U" "SELECT * FROM public.get_whatsapp_conversa_candidatos('$(CONV)')")" "42501"

  echo "  ── o aceite de ofertas acompanha a escolha"
  par; ofertas_inbound
  eq "E1 OFERTAS recebido sem dono passa a ser do escolhido" "$(vincval "$S" "$C2" NULL)" "vinculado_com_aceite"
  eq "E2 vigente para ele e só para ele" "$(vig "$K1" "'$C2'")|$(vig "$K1" "'$C1'")" "true|false"
  eq "E3 com a data do aceite real, não a de hoje" "$(q "SELECT (n.aceito_em = v.aceito_em)::text FROM public.whatsapp_consentimentos n, public.whatsapp_consentimentos v WHERE n.revogado_em IS NULL AND v.revogado_em IS NOT NULL")" "true"
  eq "E4 corrigir a escolha NÃO leva o aceite junto" "$(vincval "$S" "$C1" "$C2")|$(vig "$K1" "'$C1'")" "vinculado|false"
  par; ofertas_inbound
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, registrado_por, motivo, customer_user_id)
     VALUES ('ofertas', '$K3', now() - interval '1 hour', 'staff', '$S', 'pediu para parar', '$C2')" >/dev/null
  eq "E5 quem pediu PARAR depois do aceite não o recebe: liga, sem aceite" "$(vincval "$S" "$C2" NULL)|$(vig "$K1" "'$C2'")" "vinculado|false"

  echo "  ── motor de rota (reserva da vaga + reserva final, funções reais)"
  par; ofertas_inbound; vinc "$S" "$C2" NULL >/dev/null
  eq "F1 cliente escolhido, com aceite ⇒ o motor reserva" "$(mresv "$C2")" "reservado"
  eq "F2 e a reserva final autoriza o envio" "$(mfinal "$C2")" "reservado"
  eq "F3 o OUTRO cadastro do número não recebe" "$(mresv "$C1")" "telefone_sem_dono_inequivoco"
  par; aceite "$C2" "$K1"; q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key = '$K1'" >/dev/null
  eq "F4 sem escolha registrada, número repetido segue barrado" "$(mresv "$C2")" "telefone_compartilhado"
  par; ofertas_inbound; vinc "$S" "$C2" NULL >/dev/null; q "UPDATE public.profiles SET phone = '(37) 9999-0001' WHERE user_id = '$C3'" >/dev/null
  eq "F5 cadastro NOVO no número depois da escolha volta a barrar" "$(mresv "$C2")" "telefone_compartilhado"
  q "TRUNCATE public.whatsapp_disparo_rota_log" >/dev/null; vinc "$S" "$C2" "$C2" >/dev/null
  eq "F6 reconfirmar vendo o cadastro novo libera" "$(mresv "$C2")" "reservado"
  par; vinc "$S" "$C2" NULL >/dev/null
  eq "F7 a escolha não dispensa o aceite de ofertas" "$(mresv "$C2")" "sem_consentimento_ofertas"
  par; ofertas_inbound; vinc "$S" "$C2" NULL >/dev/null; mresv "$C2" >/dev/null
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  tem "F8 PARAR depois da vaga reservada ⇒ a reserva final recusa" "$(mfinal "$C2")" "vaga_recusada:opt_out"
  par; ofertas_inbound; vinc "$S" "$C2" NULL >/dev/null; mresv "$C2" >/dev/null; vinc "$S" "$C1" "$C2" >/dev/null
  tem "F9 trocar o cliente depois da vaga ⇒ a proposta do cliente de antes não sai" "$(mfinal "$C2")" "vaga_recusada:conversa_divergente"
  eq "F10 e ele segue barrado numa vaga nova (a escolha antiga não vale mais)" "$(q "TRUNCATE public.whatsapp_disparo_rota_log")$(mresv "$C2")" "telefone_sem_dono_inequivoco"
  par; ofertas_inbound; vinc "$S" "$C2" NULL >/dev/null; vinc "$S" "$C1" "$C2" >/dev/null
  q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key = '$K1'" >/dev/null
  eq "F11 vale a ÚLTIMA escolha: voltar a conversa por fora não ressuscita a anterior" "$(mresv "$C2")" "telefone_compartilhado"
}
echo "── ZONA B/F — cenários"
cenarios

echo "── ZONA G — corrida: um PARAR em voo termina antes da escolha"
par; q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1' WHERE phone_key = '$K1'" >/dev/null
( Pq -c "BEGIN" -c "SELECT 1 FROM public.whatsapp_inbound_registrar('wp', '55$K1', 'text', 'PARAR', NULL, now(), 'x', true)" -c "SELECT pg_sleep(2)" -c "COMMIT" >/dev/null 2>&1 ) &
PARAR_PID=$!
ate_travado
tem "G1 a escolha espera o PARAR e então recusa" "$(vinc "$S" "$C2" "$C1")" "WV002"
wait "$PARAR_PID"
eq "G2 a conversa segue do cliente que pediu PARAR" "$(dono)" "$C1"

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
for f in "$VIN" "$CAN" "$CON" "$LEI" "$GUA"; do q "SELECT pg_get_functiondef('$f'::regprocedure) || ';'"; done > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), definidos no setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# exige EXATAMENTE os vermelhos declarados: a menos = não discrimina; a mais = caiu por outro motivo
sabota() { roda_quieto
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi; restaura "${1%% *}"; }
restaura "controle"; roda_quieto
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "H0 controle: sem sabotagem, nenhum cenário vermelho"
alheio "$VIN" 'IF v_conv.customer_user_id IS DISTINCT FROM p_cliente_esperado THEN' 'IF false THEN'
sabota "H1 sem conferir o dono esperado" "B5|B5b"
alheio "$VIN" "IF v_conv.opt_in_status = 'opt_out' THEN" 'IF false THEN'
sabota "H2 opt_out troca de cliente" "B7|B7b"
alheio "$VIN" 'IF (p_cliente = ANY (v_cands)) IS NOT TRUE THEN' 'IF false THEN'
sabota "H3 sem exigir o número no cadastro" "B6"
alheio "$VIN" 'IF private.whatsapp_consentimento_pode_operar(v_uid, p_cliente) IS NOT TRUE THEN' 'IF false THEN'
sabota "H4 sem carteira do escolhido" "C3"
alheio "$VIN" 'AND private.whatsapp_consentimento_pode_operar(v_uid, v_conv.customer_user_id) IS NOT TRUE' 'AND false'
sabota "H5 sem carteira do atual" "C4|C4b|C5"
alheio "$VIN" "AND NOT private.whatsapp_consentimento_revogado('ofertas', v_chave, p_cliente, v_aceite.aceito_em)" ''
sabota "H6 aceite revogado seria herdado" "E5"
alheio "$VIN" "AND k.customer_user_id IS NULL AND k.origem = 'inbound_palavra'" ''
sabota "H7 aceite de outro cliente seria herdado (a troca inteira falha)" "E4|F9|F10|F11"
alheio "$CON" 'AND p_largos <@ u.candidatos' ''
sabota "H8 cadastro novo não volta a barrar" "F5"
alheio "$CON" 'ORDER BY v.id DESC LIMIT 1' "ORDER BY (v.para = p_cliente) DESC, v.id DESC LIMIT 1"
sabota "H9 qualquer escolha antiga valeria" "F11"
alheio "$LEI" 'AND public.whatsapp_vinculo_confirmado(v_keys[1], p_customer_user_id, v_largos) IS NOT TRUE' ''
sabota "H10 motor ignora a escolha" "F1|F2|F6|F7|F8|F9"
alheio "$LEI" 'AND public.whatsapp_vinculo_confirmado(v_keys[1], p_customer_user_id, v_largos) IS NOT TRUE' 'AND false'
sabota "H11 motor não barra número repetido" "F4|F5|F11"
alheio "$GUA" 'IF NEW.customer_user_id IS DISTINCT FROM OLD.customer_user_id THEN' 'IF false THEN'
sabota "H12 UPDATE direto liberado" "C6"
alheio "$CAN" "CASE WHEN o.pode THEN COALESCE(NULLIF(pg_catalog.btrim(pr.razao_social), ''), pr.name) END" "COALESCE(NULLIF(pg_catalog.btrim(pr.razao_social), ''), pr.name)"
sabota "H13 nome de cliente alheio na tela" "D1"
alheio "$VIN" 'IF (v_cands <@ p_candidatos_vistos) IS NOT TRUE THEN' 'IF false THEN'
sabota "H14 cadastro não visto entraria como visto" "B9|B9b|B10"
alheio "$VIN" "RAISE EXCEPTION 'escolher o cliente da conversa exige staff' USING ERRCODE = '42501';" 'NULL;'
sabota "H15 sem exigir staff" "C1"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_VINCULO_ESCOLHIDO_OK"
[ "$FAIL" -eq 0 ]
