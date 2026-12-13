#!/usr/bin/env bash
# Prova PG17 do consentimento único do Canal WhatsApp (migration
# 20261212090435_whatsapp_consentimento_unico.sql, aplicada SOBRE a do PR-5 20261211140000), com
# FALSIFICAÇÃO e controle verde na mesma invocação.
#
# O que ela assevera:
#  • chave do telefone por IGUALDADE exata: sem variante do 9 (fixo 3234… × celular 93234…,
#    série 6123… × 96123…), DDI estrangeiro explícito rejeitado, 11 dígitos só como celular;
#  • registrar (staff): grava E.164, registrado_por = auth.uid(); idempotente na mesma tupla;
#    status_pedido com telefone novo SUBSTITUI (1 vigente + 1 revogado 'substituicao'); telefone
#    vigente em outro registro ⇒ 23505 e o antigo segue vigente; aceite futuro/telefone ruim ⇒ 22023;
#  • 'ofertas' por telefone: dois compradores do mesmo cliente são dois consentimentos; o leitor
#    único (whatsapp_consentimento_vigente) só autoriza o telefone que aceitou e casa o cliente;
#  • revogar: true na 1ª, false na 2ª, P0002 inexistente, motivo obrigatório;
#  • imutabilidade: vigente só muda para revogada; revogada não muda; DELETE nunca;
#  • ACL/RLS: não-staff ⇒ 42501; authenticated e service_role sem DML direto; staff lê, cliente
#    não; leitor só service_role;
#  • revogação DURÁVEL (requisitos a–e do PR-6): PARAR em B revoga as ofertas do cliente também em
#    A, inclusive sem cliente informado (inferido pelo telefone); aceite anterior à revogação é
#    recusado para qualquer escritor (OFERTAS velho não ressuscita); PARAR atrasado não derruba
#    aceite posterior; status_pedido só por telefone; dedupe por mensagem; fato imutável; o leitor
#    honra o registro mesmo sem o trigger;
#  • integração com o PR-5: após a substituição, a reivindicação devolve SÓ o telefone novo e
#    uma linha por evento.
# Migrations aplicadas com `-1` (transação única, como o `bun run db:aplicar`), 2× (idempotência).
#
# Rode:  bash db/test-whatsapp-consentimento-unico.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5527}"
SLUG="wa-consentimento-unico"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

MIG5="$REPO_ROOT/supabase/migrations/20261211140000_whatsapp_status_pedido.sql"
MIG="$REPO_ROOT/supabase/migrations/20261212090435_whatsapp_consentimento_unico.sql"
SAB_DIR="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB_DIR"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
-- Supabase: objeto novo em public nasce ABERTO (tabela e função) — o ACL da migration tem de fechar.
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS private;

-- Pré-requisitos (só o que as migrations leem; tipos/colunas iguais aos de prod, medidos via psql-ro).
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text, phone text);
-- Regra de contato da v_perfil_contato (assinaturas iguais às de prod): gestão = master; carteira por tabela.
CREATE TABLE public.carteira_teste (staff uuid, cliente uuid);
CREATE TABLE public.customer_contacts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, phone text);
CREATE FUNCTION private.pode_ver_carteira_completa(_uid uuid) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT public.has_role(_uid, 'master'::public.app_role) $f$;
CREATE FUNCTION private.clientes_contato_visiveis(_uid uuid) RETURNS SETOF uuid
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS
  $f$ SELECT cliente FROM public.carteira_teste WHERE staff = _uid $f$;
GRANT USAGE ON SCHEMA private TO authenticated;
GRANT EXECUTE ON FUNCTION private.pode_ver_carteira_completa(uuid), private.clientes_contato_visiveis(uuid) TO authenticated;
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_user_id uuid, status text, account text, omie_pedido_id bigint,
  omie_numero_pedido text, order_date_kpi date, deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
SQL

P -q -1 -f "$MIG5"
P -q -1 -f "$MIG"
# Re-aplicar é no-op (idempotência; o executor pode rodar 2×).
P -q -1 -f "$MIG"
echo "═══ PR-5 + consentimento único aplicadas (a nova 2×) (PG17 :$PORT) ═══"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }

# Clientes C1/C2 (com profiles), staff S (employee), master M, cliente-intruso X.
C1=11111111-1111-1111-1111-111111111111
C2=44444444-4444-4444-4444-444444444444
S=22222222-2222-2222-2222-222222222222
M=55555555-5555-5555-5555-555555555555
X=33333333-3333-3333-3333-333333333333
C3=66666666-6666-6666-6666-666666666666  # cliente FORA da carteira de S
P -q <<SQL
INSERT INTO auth.users (id) VALUES ('$C1'), ('$C2'), ('$S'), ('$M'), ('$X'), ('$C3');
INSERT INTO public.profiles (user_id, name, phone) VALUES ('$C1', 'Marcenaria Exemplo', NULL), ('$C2', 'Moveis Dois', NULL), ('$C3', 'Fora da Carteira', NULL);
-- X (cliente, não-staff) também aparece numa "carteira": isola o gate de STAFF do gate de carteira.
INSERT INTO public.carteira_teste VALUES ('$S', '$C1'), ('$S', '$C2'), ('$X', '$C1');
INSERT INTO public.user_roles VALUES ('$S', 'employee'), ('$M', 'master'), ('$X', 'customer'), ('$C1', 'customer'), ('$C2', 'customer'), ('$C3', 'customer');
SQL

reset() {
  P -q <<'SQL'
TRUNCATE public.whatsapp_status_pedido_eventos, public.sales_orders, public.whatsapp_consentimentos, public.whatsapp_consentimento_revogacoes;
UPDATE public.profiles SET phone = NULL;
TRUNCATE public.customer_contacts;
UPDATE public.whatsapp_status_pedido_config SET ativo = false, liberado_em = NULL WHERE id;
SQL
}

EVID="ficha de cadastro assinada no balcao 2026-12-12"
# reg <uid> <cliente> <finalidade> <telefone> [aceito_em] — devolve o uuid (o caminho da tela).
reg() {
  Pq -c "SET test.uid='$1'; SET ROLE authenticated;
SELECT public.whatsapp_consentimento_registrar('$2', '$3', '$4', '$EVID', ${5:-now()});" | tail -n 1
}
rev() { Pq -c "SET test.uid='$1'; SET ROLE authenticated; SELECT public.whatsapp_consentimento_revogar('$2', '${3:-cliente pediu para parar}');" | tail -n 1; }
# O envio sempre tem o número com DDI; a forma "(DDD) …" das checagens vira "+55 (DDD) …".
vig() { local tel="$1"; case "$tel" in \(*) tel="+55 $tel" ;; esac
  Pq -c "SET ROLE service_role; SELECT public.whatsapp_consentimento_vigente('$tel', '$2', ${3:-NULL});" | tail -n 1; }
chave() { Pq -c "SELECT coalesce(private.whatsapp_consentimento_chave('$1'), 'NULL')"; }
n_cs() { Pq -c "SELECT count(*) FROM public.whatsapp_consentimentos ${1:-}"; }

# espera <SQLSTATE> <uid|''> <role> <sql> — 'CAPTUROU' só se a SQLSTATE ESPERADA subir; qualquer
# outra relança (e o psql sai com erro); se nada subir, cai na SENTINELA (P0001 relançado).
espera() {
  Pq -c "SET test.uid='$2'; SET ROLE $3;
DO \$\$ BEGIN
  $4;
  RAISE EXCEPTION 'SENTINELA_NADA_SUBIU' USING ERRCODE = 'P0001';
EXCEPTION WHEN SQLSTATE '$1' THEN RAISE NOTICE 'ok'; END \$\$;
SELECT 'CAPTUROU';" 2>/dev/null | tail -n 1
}
REG_SQL() { echo "PERFORM public.whatsapp_consentimento_registrar('$1', '$2', '$3', '${4:-$EVID}', ${5:-now()})"; }

# ───────────────────────── checagens (cada uma: 0 = verde) ─────────────────────────

ck_chave() {
  [ "$(chave '+55 (37) 99999-1234')" = 37999991234 ] && [ "$(chave '(37) 99999-1234')" = 37999991234 ] \
    && [ "$(chave '5537999991234')" = 37999991234 ] && [ "$(chave '0037999991234')" = NULL ] \
    && [ "$(chave '005537999991234')" = 37999991234 ] && [ "$(chave '(11) 3234-5678')" = 1132345678 ] \
    && [ "$(chave '(37) 9999-1234')" = 3799991234 ] && [ "$(chave '+33 9 87 65 43 21')" = NULL ] \
    && [ "$(chave '(37) 89999-1234')" = NULL ] && [ "$(chave '(05) 99999-1234')" = NULL ] \
    && [ "$(chave '1234')" = NULL ] && [ "$(chave '')" = NULL ] && [ "$(chave '(59) 9999-1234')" = NULL ] \
    && [ "$(chave '037 99999-1234')" = 37999991234 ] && [ "$(chave '(55) 3222-1234')" = 5532221234 ] \
    && [ "$(chave 'tel:+33987654321')" = NULL ] && [ "$(chave '(+33) 9 87 65 43 21')" = NULL ] \
    && [ "$(chave '(+55) 37 99999-1234')" = NULL ] && [ "$(chave 'tel:+5537999991234')" = 37999991234 ] \
    && [ "$(chave '37 +5537999991234')" = NULL ] && [ "$(chave '+55 +33 9 87 65 43 21')" = NULL ] \
    && [ "$(chave '(55) 3298-7654 ramal 321')" = NULL ] && [ "$(chave '(55) 3199-8877 (204)')" = NULL ] \
    && [ "$(chave '(37) 9999-1234 2')" = NULL ] && [ "$(chave '37 99999.1234')" = 37999991234 ] \
    && [ "$(chave '037999991234')" = 37999991234 ] && [ "$(chave '+55 (01) 93234-5678')" = NULL ] \
    && [ "$(chave '5501932345678')" = NULL ] && [ "$(chave '+55 (05) 93234-5678')" = NULL ] \
    && [ "$(chave '0055 01 93234-5678')" = NULL ] \
    && [ "$(chave '(04) 93234-5678')" = NULL ] && [ "$(chave '04 93234-5678')" = NULL ] \
    && [ "$(chave '(01) 3234-5678')" = NULL ] && [ "$(chave '+55 (04) 93234-5678')" = NULL ] \
    && [ "$(chave '(037) 99999-1234')" = 37999991234 ] && [ "$(chave '0 37 99999-1234')" = 37999991234 ] \
    && [ "$(chave '019 3234-5678')" = 1932345678 ]
}

ck_registrar_basico() {
  reset
  local id; id="$(reg "$S" "$C1" status_pedido '(37) 99999-1234')"
  [ "$(n_cs "WHERE id='$id' AND telefone='+5537999991234' AND phone_key='37999991234' AND registrado_por='$S'
             AND origem='staff' AND revogado_em IS NULL AND evidencia='$EVID'")" = 1 ]
}

ck_idempotente() {
  reset
  local a b; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "'2026-12-01 09:00-03'")"
  b="$(reg "$M" "$C1" ofertas '+55 37 99999 1234' "'2026-12-01 09:00-03'")"
  [ -n "$a" ] && [ "$a" = "$b" ] && [ "$(n_cs)" = 1 ] && [ "$(n_cs "WHERE registrado_por='$S'")" = 1 ]
}

ck_substituicao() {
  reset
  local a b; a="$(reg "$S" "$C1" status_pedido '(37) 99999-1234')"; b="$(reg "$M" "$C1" status_pedido '(37) 98888-0000')"
  [ "$a" != "$b" ] \
    && [ "$(n_cs "WHERE id='$b' AND revogado_em IS NULL AND phone_key='37988880000'")" = 1 ] \
    && [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL AND revogacao_origem='substituicao' AND revogado_por='$M'")" = 1 ] \
    && [ "$(n_cs "WHERE finalidade='status_pedido' AND revogado_em IS NULL")" = 1 ]
}

# Telefone vigente de OUTRO cliente: 23505, e o antigo segue vigente (nada substituído na transação).
ck_conflito_telefone() {
  reset
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  local c2old; c2old="$(reg "$S" "$C2" status_pedido '(37) 97777-0000')"
  [ "$(espera 23505 "$S" authenticated "$(REG_SQL "$C2" status_pedido '(37) 99999-1234')")" = CAPTUROU ] || return 1
  [ "$(n_cs "WHERE customer_user_id='$C1' AND revogado_em IS NULL")" = 1 ] \
    && [ "$(n_cs "WHERE id='$c2old' AND revogado_em IS NULL")" = 1 ]
}

# Dois compradores da mesma empresa: dois consentimentos; o leitor só autoriza quem aceitou.
ck_ofertas_por_telefone() {
  reset
  reg "$S" "$C1" ofertas '(37) 99999-1234' >/dev/null
  reg "$S" "$C1" ofertas '(37) 96666-5555' >/dev/null
  [ "$(n_cs "WHERE finalidade='ofertas' AND revogado_em IS NULL")" = 2 ] \
    && [ "$(vig '+5537999991234' ofertas)" = t ] && [ "$(vig '5537966665555' ofertas "'$C1'")" = t ] \
    && [ "$(vig '37966665555' ofertas "'$C1'")" = f ] \
    && [ "$(vig '(37) 95555-4444' ofertas "'$C1'")" = f ] && [ "$(vig '(37) 99999-1234' status_pedido)" = f ]
}

# Sem variante: aceite do fixo não autoriza o celular, nem o contrário (nos dois pares).
ck_sem_variante() {
  reset
  reg "$S" "$C1" ofertas '(11) 3234-5678' >/dev/null
  reg "$S" "$C2" ofertas '(11) 96123-4567' >/dev/null
  [ "$(vig '(11) 93234-5678' ofertas)" = f ] && [ "$(vig '(11) 6123-4567' ofertas)" = f ] \
    && [ "$(vig '(11) 3234-5678' ofertas)" = t ] && [ "$(vig '(11) 96123-4567' ofertas)" = t ]
}

# O leitor casa o cliente quando ele vem (telefone reatribuído não libera o aviso do antigo).
ck_vigente_cliente() {
  reset
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  [ "$(vig '(37) 99999-1234' status_pedido "'$C1'")" = t ] && [ "$(vig '(37) 99999-1234' status_pedido "'$C2'")" = f ]
}

ck_aceite_futuro() {
  reset
  [ "$(espera 22023 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234' "$EVID" "now() + interval '1 hour'")")" = CAPTUROU ] \
    && [ "$(n_cs)" = 0 ]
}

ck_validacoes() {
  reset
  [ "$(espera 22023 "$S" authenticated "$(REG_SQL "$C1" ofertas '+33 9 87 65 43 21')")" = CAPTUROU ] \
    && [ "$(espera 22023 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234' 'curta')")" = CAPTUROU ] \
    && [ "$(espera 22023 "$S" authenticated "$(REG_SQL "$C1" marketing '(37) 99999-1234')")" = CAPTUROU ] \
    && [ "$(espera P0002 "$S" authenticated "$(REG_SQL "$X" ofertas '(37) 99999-1234')")" = CAPTUROU ] \
    && [ "$(espera 23514 '' postgres "INSERT INTO public.whatsapp_consentimentos (finalidade, telefone, evidencia, aceito_em, registrado_por) VALUES ('status_pedido', '+5537999991234', '$EVID', now(), '$S')")" = CAPTUROU ] \
    && [ "$(espera 23514 '' postgres "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, origem, wa_message_id) VALUES ('$C1', 'status_pedido', '+5537999991234', '$EVID', now(), 'inbound_palavra', 'wamid.X')")" = CAPTUROU ] \
    && [ "$(n_cs)" = 0 ]
}

# O inbound (via função dona, aqui simulado como postgres) aceita ofertas sem cliente; o índice
# por telefone barra o 2º vigente mesmo fora da RPC de staff.
ck_indice_telefone() {
  reset
  P -q -c "INSERT INTO public.whatsapp_consentimentos (finalidade, telefone, evidencia, aceito_em, origem, wa_message_id) VALUES ('ofertas', '+5537999991234', 'palavra OFERTAS recebida', now(), 'inbound_palavra', 'wamid.A')"
  [ "$(espera 23505 '' postgres "INSERT INTO public.whatsapp_consentimentos (finalidade, telefone, evidencia, aceito_em, origem, wa_message_id) VALUES ('ofertas', '5537999991234', 'palavra OFERTAS de novo', now(), 'inbound_palavra', 'wamid.B')")" = CAPTUROU ] \
    && [ "$(vig '(37) 99999-1234' ofertas)" = t ]
}

ck_gate() {
  reset
  [ "$(espera 42501 "$X" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234')")" = CAPTUROU ] \
    && [ "$(espera 42501 '' authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234')")" = CAPTUROU ] \
    && [ "$(espera 42501 '' anon "$(REG_SQL "$C1" ofertas '(37) 99999-1234')")" = CAPTUROU ] \
    && [ "$(n_cs)" = 0 ]
}

ck_gate_revogar() {
  reset
  local id; id="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  [ "$(espera 42501 "$X" authenticated "PERFORM public.whatsapp_consentimento_revogar('$id', 'cliente pediu para parar')")" = CAPTUROU ] \
    && [ "$(n_cs "WHERE revogado_em IS NULL")" = 1 ]
}

ck_dml_direto_negado() {
  reset
  local id; id="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  local ins="INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por) VALUES ('$C2', 'ofertas', '+5537911112222', '$EVID', now(), '$S')"
  [ "$(espera 42501 "$M" authenticated "$ins")" = CAPTUROU ] \
    && [ "$(espera 42501 '' service_role "$ins")" = CAPTUROU ] \
    && [ "$(espera 42501 "$M" authenticated "UPDATE public.whatsapp_consentimentos SET revogado_em = now() WHERE id = '$id'")" = CAPTUROU ] \
    && [ "$(espera 42501 '' service_role "DELETE FROM public.whatsapp_consentimentos WHERE id = '$id'")" = CAPTUROU ] \
    && [ "$(n_cs "WHERE revogado_em IS NULL")" = 1 ]
}

ck_revogar() {
  reset
  local id; id="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  [ "$(espera 22023 "$S" authenticated "PERFORM public.whatsapp_consentimento_revogar('$id', 'x')")" = CAPTUROU ] || return 1
  [ "$(rev "$S" "$id")" = t ] || return 1
  [ "$(rev "$M" "$id" 'outro motivo qualquer')" = f ] || return 1
  [ "$(espera P0002 "$S" authenticated "PERFORM public.whatsapp_consentimento_revogar(gen_random_uuid(), 'cliente pediu')")" = CAPTUROU ] || return 1
  # a 1ª revogação manda: autor e motivo preservados; o leitor deixa de autorizar
  [ "$(n_cs "WHERE id='$id' AND revogado_por='$S' AND revogacao_origem='staff' AND revogacao_motivo='cliente pediu para parar'")" = 1 ] \
    && [ "$(vig '(37) 99999-1234' ofertas)" = f ]
}

# Imutabilidade mesmo para o dono (postgres): vigente só vira revogada; revogada não muda; DELETE nunca.
ck_imutavel() {
  reset
  local a b; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"; b="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"
  rev "$S" "$b" >/dev/null
  [ "$(espera 42501 '' postgres "UPDATE public.whatsapp_consentimentos SET telefone = '+5537911112222' WHERE id = '$a'")" = CAPTUROU ] \
    && [ "$(espera 42501 '' postgres "UPDATE public.whatsapp_consentimentos SET evidencia = 'evidencia trocada depois' WHERE id = '$a'")" = CAPTUROU ] \
    && [ "$(espera 42501 '' postgres "UPDATE public.whatsapp_consentimentos SET revogacao_motivo = 'reescrito depois' WHERE id = '$b'")" = CAPTUROU ] \
    && [ "$(espera 42501 '' postgres "DELETE FROM public.whatsapp_consentimentos WHERE id = '$a'")" = CAPTUROU ] \
    && [ "$(n_cs)" = 2 ]
}

ck_rls_leitura() {
  reset
  reg "$S" "$C1" ofertas '(37) 99999-1234' >/dev/null
  [ "$(Pq -c "SET test.uid='$S'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimentos" | tail -n 1)" = 1 ] \
    && [ "$(Pq -c "SET test.uid='$C1'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimentos" | tail -n 1)" = 0 ] \
    && [ "$(espera 42501 '' anon "PERFORM 1 FROM public.whatsapp_consentimentos")" = CAPTUROU ]
}

ck_acl_leitor() {
  [ "$(espera 42501 "$S" authenticated "PERFORM public.whatsapp_consentimento_vigente('37999991234', 'ofertas', NULL)")" = CAPTUROU ] \
    && [ "$(espera 42501 '' anon "PERFORM public.whatsapp_consentimento_vigente('37999991234', 'ofertas', NULL)")" = CAPTUROU ]
}

# Integração com o PR-5: depois de substituir A por B, a reivindicação devolve só B, 1 linha/evento.
ck_pr5_apos_substituicao() {
  reset
  P -q -c "UPDATE public.whatsapp_status_pedido_config SET ativo = true, liberado_em = now() - interval '2 days' WHERE id"
  P -q -c "INSERT INTO public.sales_orders (customer_user_id, status, account, omie_pedido_id, omie_numero_pedido, order_date_kpi) VALUES ('$C1','faturado','oben',500,'N500',current_date)"
  P -q -c "UPDATE public.whatsapp_status_pedido_eventos SET observado_em = now() - interval '1 hour'"
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  reg "$S" "$C1" status_pedido '(37) 98888-0000' >/dev/null
  local linhas; linhas="$(Pq -c "SET ROLE service_role; SELECT string_agg(coalesce(telefone,'NULL'), ',') || '|' || count(*) FROM public.whatsapp_status_pedido_reivindicar(true, 10)" | tail -n 1)"
  [ "$linhas" = "+5537988880000|1" ] || { echo "    linhas=[$linhas]"; return 1; }
}

# O índice parcial por cliente garante <=1 status_pedido vigente (o LEFT JOIN do PR-5 depende dele),
# mesmo para quem escreve fora da RPC de staff.
ck_pr5_status_unico() {
  reset
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  [ "$(espera 23505 '' postgres "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por) VALUES ('$C1', 'status_pedido', '+5537988880000', '$EVID', now(), '$S')")" = CAPTUROU ]
}

# parar <telefone> <finalidade> <cliente|NULL> <evento_em SQL> <wa_message_id> — o inbound (via função dona).
parar() {
  P -q -c "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id) VALUES ('$2', private.whatsapp_consentimento_chave('$1'), $3, $4, 'inbound_parar', '$5')"
}
ofertas_inbound() { # <telefone> <aceito_em SQL> <wa_message_id>
  echo "INSERT INTO public.whatsapp_consentimentos (finalidade, telefone, evidencia, aceito_em, origem, wa_message_id) VALUES ('ofertas', '$1', 'palavra OFERTAS recebida no WhatsApp', $2, 'inbound_palavra', '$3')"
}

# (a) PARAR em B revoga as ofertas do CLIENTE também em A.
ck_parar_cliente() {
  reset
  local a b; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"; b="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"
  parar '(37) 96666-5555' ofertas "'$C1'" "now()" wamid.P1
  [ "$(n_cs "WHERE id IN ('$a','$b') AND revogado_em IS NOT NULL AND revogacao_origem='inbound_parar' AND revogacao_wa_message_id='wamid.P1'")" = 2 ] \
    && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ]
}

# (e) PARAR sem cliente informado ainda chega ao cliente (inferido pelo telefone).
ck_parar_infere_cliente() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"; reg "$S" "$C1" ofertas '(37) 96666-5555' >/dev/null
  parar '(37) 96666-5555' ofertas NULL "now()" wamid.P2
  [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL AND revogacao_origem='inbound_parar'")" = 1 ] \
    && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ]
}

# (a/c) OFERTAS velho (reentregue ou fora de ordem) não ressuscita — para QUALQUER escritor; um posterior reativa.
ck_aceite_velho_nao_ressuscita() {
  reset
  parar '(37) 99999-1234' ofertas NULL "now() - interval '1 hour'" wamid.P3
  [ "$(espera 23514 '' postgres "$(ofertas_inbound '+5537999991234' "now() - interval '2 hours'" wamid.O1)")" = CAPTUROU ] || return 1
  [ "$(vig '(37) 99999-1234' ofertas)" = f ] || return 1
  P -q -c "$(ofertas_inbound '+5537999991234' "now()" wamid.O2)"
  [ "$(vig '(37) 99999-1234' ofertas)" = t ]
}

# PARAR atrasado (evento ANTES do aceite) não derruba o aceite posterior.
ck_parar_ordenado() {
  reset
  P -q -c "$(ofertas_inbound '+5537999991234' "now() - interval '10 minutes'" wamid.O3)"
  parar '(37) 99999-1234' ofertas NULL "now() - interval '20 minutes'" wamid.P4
  [ "$(n_cs "WHERE revogado_em IS NULL")" = 1 ] && [ "$(vig '(37) 99999-1234' ofertas)" = t ]
}

# status_pedido é só por telefone: o PARAR de outro comprador não cala o aviso; o do próprio telefone cala.
ck_status_pedido_por_telefone() {
  reset
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  [ "$(espera 23514 '' postgres "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id) VALUES ('status_pedido', '37966665555', '$C1', now(), 'inbound_parar', 'wamid.X')")" = CAPTUROU ] || return 1
  parar '(37) 96666-5555' status_pedido NULL "now()" wamid.P5
  [ "$(vig '(37) 99999-1234' status_pedido "'$C1'")" = t ] || return 1
  parar '(37) 99999-1234' status_pedido NULL "now()" wamid.P6
  [ "$(vig '(37) 99999-1234' status_pedido "'$C1'")" = f ] && [ "$(n_cs "WHERE revogado_em IS NULL")" = 0 ]
}

# Staff: revogar é durável — registrar de novo com data ANTERIOR à revogação é recusado.
ck_staff_aceite_anterior() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  rev "$S" "$a" >/dev/null
  [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234' "$EVID" "now() - interval '1 day'")")" = CAPTUROU ] \
    && [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_consentimento_revogacoes WHERE origem='staff' AND phone_key='37999991234' AND customer_user_id IS NULL AND registrado_por='$S'")" = 1 ]
}

# Revogação de staff é de UM telefone: o outro comprador do mesmo cliente segue autorizado.
ck_staff_revoga_so_o_telefone() {
  reset
  local a b; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"; b="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"
  rev "$S" "$b" >/dev/null
  [ "$(n_cs "WHERE id='$a' AND revogado_em IS NULL")" = 1 ] && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = t ]
}

# O mesmo número em formatos diferentes (com/sem +55, com/sem o 9): autorizar exige a chave EXATA
# (aceite do celular não libera o número sem o 9); REVOGAR alcança as variantes — o PARAR que a Meta
# entrega sem o 9 (553799991234) revoga o aceite gravado como (37) 99999-1234.
ck_formatos_mesmo_numero() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "'2026-12-01 09:00-03'")"
  [ "$(reg "$S" "$C1" ofertas '+55 37 99999-1234' "'2026-12-01 09:00-03'")" = "$a" ] || return 1
  [ "$(vig '5537999991234' ofertas)" = t ] && [ "$(vig '+55 (37) 9999-1234' ofertas)" = f ] || return 1
  parar '553799991234' ofertas NULL "now()" wamid.F1
  [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL AND revogacao_wa_message_id='wamid.F1'")" = 1 ] \
    && [ "$(vig '(37) 99999-1234' ofertas)" = f ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234' "$EVID" "now() - interval '1 hour'")")" = CAPTUROU ] || return 1
  # status_pedido não tem escopo de cliente nem inferência: só a VARIANTE do telefone pode alcançar
  local sp; sp="$(reg "$S" "$C2" status_pedido '(37) 98888-7777')"
  parar '553788887777' status_pedido NULL "now()" wamid.F2
  [ "$(n_cs "WHERE id='$sp' AND revogado_em IS NOT NULL")" = 1 ]
}

# PARAR com o cliente informado pelo escritor, de um telefone SEM vínculo nenhum: só o escopo explícito alcança.
ck_parar_cliente_explicito() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  parar '(37) 95555-4444' ofertas "'$C1'" "now()" wamid.PE
  [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL")" = 1 ]
}

# Aliases (Codex P0): o telefone B é de C1 (ofertas) e de C2 (status_pedido, MAIS recente). PARAR em B
# sem cliente revoga as ofertas de TODOS os plausíveis — inclusive A de C1 —, nunca só o "mais recente".
ck_alias_ambiguo() {
  reset
  local a b e; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"; b="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"
  e="$(reg "$S" "$C2" ofertas '(37) 94444-3333')"
  reg "$S" "$C2" status_pedido '(37) 96666-5555' >/dev/null
  parar '(37) 96666-5555' ofertas NULL "now()" wamid.PA
  [ "$(n_cs "WHERE id IN ('$a','$b','$e') AND revogado_em IS NOT NULL")" = 3 ] \
    && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ] && [ "$(vig '(37) 94444-3333' ofertas "'$C2'")" = f ] \
    && [ "$(vig '(37) 96666-5555' status_pedido "'$C2'")" = t ]
}

# Aceite de inbound SEM cliente não autoriza a proposta de cliente nenhum; o vínculo pelo staff autoriza.
ck_inbound_sem_cliente() {
  reset
  P -q -c "$(ofertas_inbound '+5537999991234' "now() - interval '1 hour'" wamid.IN)"
  [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ] || return 1
  local id; id="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  [ "$(n_cs "WHERE wa_message_id='wamid.IN' AND revogacao_origem='substituicao' AND revogado_por='$S'")" = 1 ] \
    && [ "$(n_cs "WHERE id='$id' AND customer_user_id='$C1' AND revogado_em IS NULL")" = 1 ] \
    && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = t ] && [ "$(vig '(37) 99999-1234' ofertas "'$C2'")" = f ]
}

# Aceite futuro é recusado para QUALQUER escritor (não só pela RPC de staff).
ck_aceite_futuro_qualquer_escritor() {
  reset
  [ "$(espera 22023 '' postgres "$(ofertas_inbound '+5537999991234' "now() + interval '1 day'" wamid.FU)")" = CAPTUROU ]
}

# Substituição de status_pedido deixa fato durável: reapresentar o aceite antigo de A não restaura A.
ck_substituicao_duravel() {
  reset
  reg "$S" "$C1" status_pedido '(37) 99999-1234' "now() - interval '2 days'" >/dev/null
  reg "$S" "$C1" status_pedido '(37) 98888-0000' >/dev/null
  [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_consentimento_revogacoes WHERE origem='substituicao' AND phone_key='37999991234'")" = 1 ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" status_pedido '(37) 99999-1234' "$EVID" "now() - interval '2 days'")")" = CAPTUROU ] \
    && [ "$(n_cs "WHERE phone_key='37988880000' AND revogado_em IS NULL")" = 1 ]
}

# Renovação: aceite POSTERIOR do mesmo telefone vira linha nova; o PARAR atrasado entre os dois não a derruba.
ck_renovacao() {
  reset
  local a b; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "now() - interval '3 hours'")"
  b="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "now() - interval '1 hour'")"
  [ "$a" != "$b" ] && [ "$(n_cs "WHERE id='$a' AND revogacao_origem='substituicao'")" = 1 ] || return 1
  parar '(37) 99999-1234' ofertas NULL "now() - interval '2 hours'" wamid.RN
  [ "$(n_cs "WHERE id='$b' AND revogado_em IS NULL")" = 1 ] && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = t ]
}

# Vínculo de CADASTRO (Codex r3 P0): C2 tem o telefone B no perfil e aceite de ofertas só em A. PARAR em B
# sem cliente cala as ofertas de C2 também — o conjunto fica congelado no fato.
ck_parar_vinculo_cadastro() {
  reset
  P -q -c "UPDATE public.profiles SET phone = '(37) 96666-5555' WHERE user_id = '$C2'"
  local e; e="$(reg "$S" "$C2" ofertas '(37) 94444-3333')"
  parar '(37) 96666-5555' ofertas NULL "now()" wamid.PC
  [ "$(n_cs "WHERE id='$e' AND revogado_em IS NOT NULL")" = 1 ] \
    && [ "$(Pq -c "SELECT '$C2' = ANY (clientes_alcancados) FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id='wamid.PC'")" = t ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C2" ofertas '(37) 94444-3333' "$EVID" "now() - interval '1 hour'")")" = CAPTUROU ]
}

# Variantes simétricas (Codex r3 P0): (11) 9323-… sem o 9 é FIXO — outra linha, o PARAR não a alcança;
# já o celular antigo (11) 9823-… e o novo (11) 99823-… se alcançam nos DOIS sentidos.
ck_variante_simetrica() {
  reset
  local fixo; fixo="$(reg "$S" "$C1" status_pedido '(11) 3234-5678' "now() - interval '1 day'")"
  parar '(11) 93234-5678' status_pedido NULL "now()" wamid.VS1
  [ "$(n_cs "WHERE id='$fixo' AND revogado_em IS NULL")" = 1 ] || return 1
  reset
  reg "$S" "$C1" status_pedido '(11) 9823-4567' "now() - interval '1 day'" >/dev/null
  parar '(11) 99823-4567' status_pedido NULL "now()" wamid.VS2
  [ "$(n_cs "WHERE phone_key='1198234567' AND revogado_em IS NULL")" = 0 ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" status_pedido '(11) 9823-4567' "$EVID" "now() - interval '1 day'")")" = CAPTUROU ]
}

# Ficha antiga não troca o destino de status_pedido (Codex r3 P0), nem na correção do 9.
ck_substituicao_ficha_antiga() {
  reset
  reg "$S" "$C1" status_pedido '(37) 9999-1234' "now() - interval '3 days'" >/dev/null
  reg "$S" "$C1" status_pedido '(37) 99999-1234' "now() - interval '1 day'" >/dev/null
  [ "$(n_cs "WHERE phone_key='37999991234' AND revogado_em IS NULL")" = 1 ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" status_pedido '(37) 9999-1234' "$EVID" "now() - interval '3 days'")")" = CAPTUROU ] \
    && [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" status_pedido '(37) 98888-0000' "$EVID" "now() - interval '2 days'")")" = CAPTUROU ] \
    && [ "$(n_cs "WHERE phone_key='37999991234' AND revogado_em IS NULL")" = 1 ]
}

# Revogar contra renovação concorrente (Codex r3 P0): o id velho não pode dizer "já estava revogado".
ck_revogar_renovado() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "now() - interval '3 hours'")"
  reg "$S" "$C1" ofertas '(37) 99999-1234' "now() - interval '1 hour'" >/dev/null
  [ "$(rev "$S" "$a")" = t ] && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ]
}

# Leitura pela carteira (Codex r3 P1): S só vê C1 (sua carteira); gestão vê tudo, inclusive inbound sem cliente.
ck_rls_carteira() {
  reset
  reg "$S" "$C1" ofertas '(37) 99999-1234' >/dev/null
  reg "$M" "$C3" ofertas '(37) 94444-3333' >/dev/null
  P -q -c "$(ofertas_inbound '+5537988887777' "now() - interval '1 hour'" wamid.RC)"
  [ "$(Pq -c "SET test.uid='$S'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimentos" | tail -n 1)" = 1 ] \
    && [ "$(Pq -c "SET test.uid='$M'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimentos" | tail -n 1)" = 3 ]
}

# Carteira nas ESCRITAS (Codex r5 P1): staff fora da carteira não troca destino nem revoga; linha sem
# cliente (inbound) só a gestão opera. Controle: o mesmo staff opera o cliente da carteira.
ck_escrita_carteira() {
  reset
  [ "$(espera 42501 "$S" authenticated "$(REG_SQL "$C3" status_pedido '(37) 91111-2222')")" = CAPTUROU ] || return 1
  local fora; fora="$(reg "$M" "$C3" ofertas '(37) 94444-3333')"
  [ "$(espera 42501 "$S" authenticated "PERFORM public.whatsapp_consentimento_revogar('$fora', 'cliente pediu para parar')")" = CAPTUROU ] || return 1
  P -q -c "$(ofertas_inbound '+5537988887777' "now() - interval '1 hour'" wamid.EC)"
  local orfao; orfao="$(Pq -c "SELECT id FROM public.whatsapp_consentimentos WHERE wa_message_id = 'wamid.EC'" | tail -n 1)"
  [ "$(espera 42501 "$S" authenticated "PERFORM public.whatsapp_consentimento_revogar('$orfao', 'cliente pediu para parar')")" = CAPTUROU ] || return 1
  [ "$(n_cs "WHERE revogado_em IS NULL")" = 2 ] \
    && [ -n "$(reg "$S" "$C1" ofertas '(37) 99999-1234')" ] \
    && [ "$(rev "$M" "$orfao")" = t ]
}

# Pedido de parada SEM registro prévio (Codex r6 P0): a ficha de aceite das 9h lançada depois do pedido
# das 10h não reativa; aceite POSTERIOR ao pedido (controle) vale. Gate de staff e de carteira.
par_sql() { echo "PERFORM public.whatsapp_consentimento_registrar_parada('$1', '$2', '$3', 'cliente pediu no balcao')"; }
ck_parada_sem_registro() {
  reset
  [ "$(espera 42501 "$X" authenticated "$(par_sql "$C1" ofertas '(37) 99999-1234')")" = CAPTUROU ] || return 1
  [ "$(espera 42501 "$S" authenticated "$(par_sql "$C3" ofertas '(37) 99999-1234')")" = CAPTUROU ] || return 1
  [ "$(Pq -c "SET test.uid='$S'; SET ROLE authenticated; SELECT public.whatsapp_consentimento_registrar_parada('$C1', 'ofertas', '(37) 99999-1234', 'cliente pediu no balcao')" | tail -n 1)" = f ] || return 1
  [ "$(espera 23514 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 99999-1234' "$EVID" "now() - interval '1 hour'")")" = CAPTUROU ] || return 1
  # shellcheck disable=SC2333  # vig é lido ANTES e DEPOIS do reg: o estado muda entre as chamadas
  [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ] \
    && [ -n "$(reg "$S" "$C1" ofertas '(37) 99999-1234')" ] \
    && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = t ]
}

# A parada avulsa não revela consentimento fora da carteira (Codex r8 P1): S para o telefone de C3
# (invisível) ⇒ 'f', mas o envio para; a gestão, que enxerga, recebe 't'.
par_ret() { Pq -c "SET test.uid='$1'; SET ROLE authenticated; SELECT public.whatsapp_consentimento_registrar_parada('$2', 'ofertas', '$3', 'cliente pediu no balcao')" | tail -n 1; }
ck_parada_nao_revela() {
  reset
  reg "$M" "$C3" ofertas '(37) 94444-3333' >/dev/null
  [ "$(par_ret "$S" "$C1" '(37) 94444-3333')" = f ] && [ "$(vig '(37) 94444-3333' ofertas "'$C3'")" = f ] || return 1
  reg "$M" "$C3" ofertas '(37) 94444-3333' >/dev/null
  [ "$(par_ret "$M" "$C3" '(37) 94444-3333')" = t ]
}

# O conflito não revela consentimento fora da carteira (Codex r9 P1): o telefone já autorizou 'ofertas'
# em C3 (invisível a S) ⇒ S recebe 42501 genérico, sem a palavra 'consentimento' e pelo ramo certo
# (marca 'gest', ASCII); nada muda. Controle: conflito VISÍVEL (C2, na carteira de S) segue 23505.
ck_conflito_nao_revela() {
  reset
  local c3; c3="$(reg "$M" "$C3" ofertas '(37) 94444-3333')"
  [ -n "$c3" ] || return 1
  [ "$(Pq -c "SET test.uid='$S'; SET ROLE authenticated;
DO \$\$ BEGIN
  $(REG_SQL "$C1" ofertas '(37) 94444-3333');
  RAISE EXCEPTION 'SENTINELA_NADA_SUBIU' USING ERRCODE = 'P0001';
EXCEPTION WHEN SQLSTATE '42501' THEN
  IF position('consentimento' in SQLERRM) > 0 OR position('gest' in SQLERRM) = 0 THEN RAISE; END IF;
END \$\$;
SELECT 'CAPTUROU';" 2>/dev/null | tail -n 1)" = CAPTUROU ] || return 1
  [ "$(n_cs)" = 1 ] && [ "$(n_cs "WHERE id='$c3' AND revogado_em IS NULL")" = 1 ] || return 1
  reg "$S" "$C2" ofertas '(37) 95555-2222' >/dev/null
  [ "$(espera 23505 "$S" authenticated "$(REG_SQL "$C1" ofertas '(37) 95555-2222')")" = CAPTUROU ] \
    && [ "$(espera 23505 "$M" authenticated "$(REG_SQL "$C1" ofertas '(37) 94444-3333')")" = CAPTUROU ]
}

# O motivo (texto livre) não atravessa o cadastro (Codex r10 P1; regra por origem no r11): S revoga o aceite de C1 em
# (37) 99999-1234; a variante sem o 9, (37) 9999-1234, é de C3 (fora da carteira de S) e cai junto —
# mas com o motivo NEUTRO, sem o marcador. A linha de C1 e o fato (ledger) guardam o motivo integral.
ck_motivo_nao_vaza() {
  reset
  local c1 c3 neutro='revogado por pedido registrado em outro cadastro'
  c3="$(reg "$M" "$C3" ofertas '(37) 9999-1234')"; c1="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  [ -n "$c1" ] && [ -n "$c3" ] || return 1
  [ "$(rev "$S" "$c1" 'MARCADOR_PESSOAL ligou')" = t ] || return 1
  [ "$(n_cs "WHERE id='$c1' AND revogado_em IS NOT NULL AND revogacao_motivo = 'MARCADOR_PESSOAL ligou'")" = 1 ] \
    && [ "$(n_cs "WHERE id='$c3' AND revogado_em IS NOT NULL AND revogacao_motivo = '$neutro'")" = 1 ] \
    && [ "$(n_cs "WHERE revogacao_motivo LIKE '%MARCADOR_PESSOAL%'")" = 1 ] \
    && [ "$(Pq -c "SELECT count(*) FROM public.whatsapp_consentimento_revogacoes WHERE motivo = 'MARCADOR_PESSOAL ligou'")" = 1 ]
}

# A regra do motivo é por CADASTRO DE ORIGEM, não por permissão (Codex r11 P1): a gestão opera tudo, e
# mesmo assim o marcador que M escreve ao revogar o de C1 não vai para a linha de C3 (variante do 9).
# Vale igual para a parada avulsa; e a substituição (texto do sistema) segue com o motivo dela.
ck_motivo_gestao() {
  reset
  local c1 c3 neutro='revogado por pedido registrado em outro cadastro'
  c3="$(reg "$M" "$C3" ofertas '(37) 9999-1234')"; c1="$(reg "$M" "$C1" ofertas '(37) 99999-1234')"
  [ -n "$c1" ] && [ -n "$c3" ] || return 1
  [ "$(rev "$M" "$c1" 'MARCADOR_PESSOAL gestao')" = t ] || return 1
  [ "$(n_cs "WHERE id='$c1' AND revogado_em IS NOT NULL AND revogacao_motivo = 'MARCADOR_PESSOAL gestao'")" = 1 ] \
    && [ "$(n_cs "WHERE id='$c3' AND revogado_em IS NOT NULL AND revogacao_motivo = '$neutro'")" = 1 ] \
    && [ "$(n_cs "WHERE revogacao_motivo LIKE '%MARCADOR_PESSOAL%'")" = 1 ] || return 1
  reset
  c3="$(reg "$M" "$C3" ofertas '(37) 9999-1234')"; c1="$(reg "$M" "$C1" ofertas '(37) 99999-1234')"
  [ "$(Pq -c "SET test.uid='$M'; SET ROLE authenticated; SELECT public.whatsapp_consentimento_registrar_parada('$C1', 'ofertas', '(37) 99999-1234', 'MARCADOR_PESSOAL parada')" | tail -n 1)" = t ] || return 1
  [ "$(n_cs "WHERE id='$c1' AND revogado_em IS NOT NULL AND revogacao_motivo = 'MARCADOR_PESSOAL parada'")" = 1 ] \
    && [ "$(n_cs "WHERE id='$c3' AND revogado_em IS NOT NULL AND revogacao_motivo = '$neutro'")" = 1 ] \
    && [ "$(n_cs "WHERE revogacao_motivo LIKE '%MARCADOR_PESSOAL%'")" = 1 ] || return 1
  reset
  local velho; velho="$(reg "$S" "$C1" status_pedido '(37) 98888-0000' "now() - interval '1 day'")"
  reg "$S" "$C1" status_pedido '(37) 99999-1234' >/dev/null
  [ "$(n_cs "WHERE id='$velho' AND revogado_em IS NOT NULL AND revogacao_origem = 'substituicao' AND revogacao_motivo LIKE 'substitu%'")" = 1 ]
}

# Cadastro com o DDI colado sem '+' (Codex r11 P0): profiles.phone '55 (37) 99999-1234' não tem chave
# (formato recusado), mas o PARAR de (37) 99999-1234 tem de calar as ofertas do cliente no OUTRO
# telefone. Controle na mesma checagem: '55 3222-1234' segue lido como DDD 55 (fixo) — o 1º PARAR não o
# alcança, o de (55) 3222-1234 sim.
ck_parar_ddi_sem_mais() {
  reset
  P -q -c "UPDATE public.profiles SET phone = '55 (37) 99999-1234' WHERE user_id = '$C1';
           UPDATE public.profiles SET phone = '55 3222-1234' WHERE user_id = '$C2'"
  local a e; a="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"; e="$(reg "$S" "$C2" ofertas '(37) 94444-3333')"
  [ -n "$a" ] && [ -n "$e" ] || return 1
  parar '(37) 99999-1234' ofertas NULL "now()" wamid.DM1
  [ "$(Pq -c "SELECT clientes_alcancados = ARRAY['$C1']::uuid[] FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id='wamid.DM1'")" = t ] \
    && [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL AND revogacao_origem='inbound_parar'")" = 1 ] \
    && [ "$(vig '(37) 96666-5555' ofertas "'$C1'")" = f ] \
    && [ "$(n_cs "WHERE id='$e' AND revogado_em IS NULL")" = 1 ] || return 1
  parar '(55) 3222-1234' ofertas NULL "now()" wamid.DM2
  [ "$(Pq -c "SELECT phone_key = '5532221234' AND clientes_alcancados = ARRAY['$C2']::uuid[] FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id='wamid.DM2'")" = t ] \
    && [ "$(n_cs "WHERE id='$e' AND revogado_em IS NOT NULL")" = 1 ]
}

# Idem pelo comprador em customer_contacts.
ck_parar_ddi_sem_mais_contato() {
  reset
  P -q -c "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '55 (37) 97777-6666'), ('$C2', '55 3222-1234')"
  local a e; a="$(reg "$S" "$C1" ofertas '(37) 96666-5555')"; e="$(reg "$S" "$C2" ofertas '(37) 94444-3333')"
  [ -n "$a" ] && [ -n "$e" ] || return 1
  parar '(37) 97777-6666' ofertas NULL "now()" wamid.DC1
  [ "$(Pq -c "SELECT clientes_alcancados = ARRAY['$C1']::uuid[] FROM public.whatsapp_consentimento_revogacoes WHERE wa_message_id='wamid.DC1'")" = t ] \
    && [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL")" = 1 ] \
    && [ "$(n_cs "WHERE id='$e' AND revogado_em IS NULL")" = 1 ] || return 1
  parar '(55) 3222-1234' ofertas NULL "now()" wamid.DC2
  [ "$(n_cs "WHERE id='$e' AND revogado_em IS NOT NULL")" = 1 ]
}

# Destino estrangeiro (Codex r4 P0): o wa_id francês 33987654321 não usa o aceite do celular (33) 98765-4321.
ck_ddi_obrigatorio_no_envio() {
  reset
  reg "$S" "$C1" ofertas '(33) 98765-4321' >/dev/null
  [ "$(Pq -c "SET ROLE service_role; SELECT public.whatsapp_consentimento_vigente('33987654321', 'ofertas', '$C1')" | tail -n 1)" = f ] \
    && [ "$(Pq -c "SET ROLE service_role; SELECT public.whatsapp_consentimento_vigente('5533987654321', 'ofertas', '$C1')" | tail -n 1)" = t ] \
    && [ "$(espera 23514 '' postgres "$(ofertas_inbound '33987654321' "now() - interval '1 hour'" wamid.FR)")" = CAPTUROU ]
}

# Comprador em customer_contacts (Codex r4 P0): PARAR do telefone dele cala as ofertas do cliente.
ck_parar_contato_comprador() {
  reset
  P -q -c "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 97777-6666')"
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234')"
  parar '(37) 97777-6666' ofertas NULL "now()" wamid.CC
  [ "$(n_cs "WHERE id='$a' AND revogado_em IS NOT NULL")" = 1 ]
}

# Revogar sempre grava o pedido (Codex r4 P0): linha já revogada por PARAR, novo pedido no balcão, e um
# OFERTAS anterior a ele que chegue atrasado não reativa.
ck_revogar_registra_sempre() {
  reset
  local a; a="$(reg "$S" "$C1" ofertas '(37) 99999-1234' "now() - interval '3 hours'")"
  parar '(37) 99999-1234' ofertas NULL "now() - interval '2 hours'" wamid.R1
  [ "$(rev "$S" "$a")" = f ] || return 1
  [ "$(espera 23514 '' postgres "$(ofertas_inbound '+5537999991234' "now() - interval '1 hour'" wamid.R2)")" = CAPTUROU ]
}

# (b) dedupe por mensagem; fato imutável; sem escrita direta; staff lê, cliente não.
ck_revogacoes_fato() {
  reset
  parar '(37) 99999-1234' ofertas NULL "now()" wamid.P7
  local ins="INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id) VALUES ('ofertas', '37999991234', now(), 'inbound_parar', 'wamid.Z')"
  [ "$(espera 23505 '' postgres "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, wa_message_id) VALUES ('ofertas', '37999991234', now(), 'inbound_parar', 'wamid.P7')")" = CAPTUROU ] \
    && [ "$(espera 42501 '' postgres "UPDATE public.whatsapp_consentimento_revogacoes SET evento_em = now() - interval '1 year'")" = CAPTUROU ] \
    && [ "$(espera 42501 '' postgres "DELETE FROM public.whatsapp_consentimento_revogacoes")" = CAPTUROU ] \
    && [ "$(espera 42501 '' service_role "$ins")" = CAPTUROU ] \
    && [ "$(espera 42501 "$M" authenticated "$ins")" = CAPTUROU ] \
    && [ "$(Pq -c "SET test.uid='$M'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimento_revogacoes" | tail -n 1)" = 1 ] \
    && [ "$(Pq -c "SET test.uid='$S'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimento_revogacoes" | tail -n 1)" = 0 ] \
    && [ "$(Pq -c "SET test.uid='$C1'; SET ROLE authenticated; SELECT count(*) FROM public.whatsapp_consentimento_revogacoes" | tail -n 1)" = 0 ]
}

# O leitor honra o registro por conta própria (camada independente do trigger que carimba a linha).
ck_leitor_honra_registro() {
  reset
  reg "$S" "$C1" ofertas '(37) 99999-1234' >/dev/null
  P -q -c "ALTER TABLE public.whatsapp_consentimento_revogacoes DISABLE TRIGGER trg_whatsapp_consentimento_revogacao_aplicar"
  parar '(37) 96666-5555' ofertas "'$C1'" "now()" wamid.P8
  P -q -c "ALTER TABLE public.whatsapp_consentimento_revogacoes ENABLE TRIGGER trg_whatsapp_consentimento_revogacao_aplicar"
  [ "$(n_cs "WHERE revogado_em IS NULL")" = 1 ] && [ "$(vig '(37) 99999-1234' ofertas "'$C1'")" = f ]
}

CHECAGENS=(ck_chave ck_registrar_basico ck_idempotente ck_substituicao ck_conflito_telefone
  ck_ofertas_por_telefone ck_sem_variante ck_vigente_cliente ck_aceite_futuro ck_validacoes
  ck_indice_telefone ck_gate ck_gate_revogar ck_dml_direto_negado ck_revogar ck_imutavel
  ck_rls_leitura ck_acl_leitor ck_pr5_apos_substituicao ck_pr5_status_unico
  ck_parar_cliente ck_parar_infere_cliente ck_aceite_velho_nao_ressuscita ck_parar_ordenado
  ck_status_pedido_por_telefone ck_staff_aceite_anterior ck_staff_revoga_so_o_telefone ck_revogacoes_fato
  ck_leitor_honra_registro ck_formatos_mesmo_numero ck_parar_cliente_explicito ck_alias_ambiguo
  ck_inbound_sem_cliente ck_aceite_futuro_qualquer_escritor ck_substituicao_duravel ck_renovacao
  ck_parar_vinculo_cadastro ck_variante_simetrica ck_substituicao_ficha_antiga ck_revogar_renovado ck_rls_carteira
  ck_ddi_obrigatorio_no_envio ck_parar_contato_comprador ck_revogar_registra_sempre
  ck_escrita_carteira ck_parada_sem_registro ck_parada_nao_revela ck_conflito_nao_revela ck_motivo_nao_vaza ck_motivo_gestao
  ck_parar_ddi_sem_mais ck_parar_ddi_sem_mais_contato)

echo "── suíte (migrations reais) ──"
for ck in "${CHECAGENS[@]}"; do
  if "$ck"; then ok "$ck"; else bad "$ck"; fi
done

# ───────────────────────── falsificação ─────────────────────────
# Cada sabotagem troca UM trecho do .sql real (casando EXATAMENTE 1 vez), aplica com -1, exige
# VERMELHO na checagem-alvo e VERDE numa checagem de controle na MESMA invocação, e restaura.
# $6 (opcional) = SQL rodado ANTES do apply sabotado e ANTES da restauração (objeto IF NOT EXISTS
# que o re-apply não trocaria sozinho).
sabota() { # $1 rótulo  $2 trecho  $3 substituto  $4 checagem-alvo  $5 controle  [$6 pré-SQL]
  local f="$SAB_DIR/$1.sql"
  local n; n="$(TRECHO="$2" perl -0ne '$c = () = /\Q$ENV{TRECHO}\E/g; print $c' "$MIG")"
  if [ "$n" != 1 ]; then bad "sabotagem $1: trecho casa $n vez(es), esperado 1"; return; fi
  TRECHO="$2" SUBST="$3" perl -0pe 's/\Q$ENV{TRECHO}\E/$ENV{SUBST}/' "$MIG" > "$f"
  if cmp -s "$f" "$MIG"; then bad "sabotagem $1: trecho não casou"; return; fi
  [ -n "${6:-}" ] && P -q -c "$6"
  if ! P -q -1 -f "$f" >/dev/null 2>&1; then bad "sabotagem $1: versão sabotada nem aplicou"; [ -n "${6:-}" ] && P -q -c "$6"; P -q -1 -f "$MIG" >/dev/null; return; fi
  if "$4"; then bad "sabotagem $1: $4 seguiu VERDE (sem dente)"; else ok "sabotagem $1: $4 ficou VERMELHO"; fi
  if "$5"; then ok "sabotagem $1: controle $5 VERDE"; else bad "sabotagem $1: controle $5 vermelho (harness sempre-vermelho?)"; fi
  reset
  [ -n "${6:-}" ] && P -q -c "$6"
  P -q -1 -f "$MIG" >/dev/null
}

echo "── falsificação ──"
sabota sem_gate "RAISE EXCEPTION 'registrar consentimento exige staff' USING ERRCODE = '42501';" "NULL;" ck_gate ck_registrar_basico
sabota sem_gate_revogar "RAISE EXCEPTION 'revogar consentimento exige staff' USING ERRCODE = '42501';" "NULL;" ck_gate_revogar ck_revogar
sabota sem_idempotencia "    IF p_aceito_em <= v_atual.aceito_em THEN
      RETURN v_atual.id;" "    IF false THEN
      RETURN v_atual.id;" ck_idempotente ck_registrar_basico
sabota sem_renovacao "    IF p_aceito_em <= v_atual.aceito_em THEN
      RETURN v_atual.id;" "    IF true THEN
      RETURN v_atual.id;" ck_renovacao ck_idempotente
sabota sem_substituicao "  IF p_finalidade = 'status_pedido' THEN
    SELECT * INTO v_atual" "  IF false THEN
    SELECT * INTO v_atual" ck_substituicao ck_conflito_telefone
sabota substituicao_sem_fato "              THEN p_aceito_em - interval '1 microsecond' ELSE now() END," \
  "              THEN now() - interval '10 years' ELSE now() - interval '10 years' END," ck_substituicao_duravel ck_registrar_basico
sabota sem_vinculo_inbound "      IF v_atual.customer_user_id IS NULL AND v_atual.origem = 'inbound_palavra' THEN" "      IF false THEN" \
  ck_inbound_sem_cliente ck_conflito_telefone
sabota leitor_aceita_sem_cliente "       AND (p_customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
       AND NOT" "       AND (p_customer_user_id IS NULL OR c.customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
       AND NOT" ck_inbound_sem_cliente ck_vigente_cliente
sabota escopo_sem_cadastro "         AND (private.whatsapp_consentimento_chave(p.phone) = ANY" "         AND false AND (private.whatsapp_consentimento_chave(p.phone) = ANY" \
  ck_parar_vinculo_cadastro ck_alias_ambiguo
sabota variante_assimetrica "AND substr(p_phone_key, 4, 1) IN ('6', '7', '8', '9')" "AND true" ck_variante_simetrica ck_formatos_mesmo_numero
sabota substituicao_sem_ordem "      IF p_aceito_em <= v_atual.aceito_em THEN
        RAISE EXCEPTION 'aceite anterior ao do destino vigente" "      IF false THEN
        RAISE EXCEPTION 'aceite anterior ao do destino vigente" ck_substituicao_ficha_antiga ck_substituicao
sabota revogar_pula_revogada "o que de fato aconteceu).
  v_calou := EXISTS (" "o que de fato aconteceu).
  IF v_alvo.revogado_em IS NOT NULL THEN RETURN false; END IF;
  v_calou := EXISTS (" ck_revogar_registra_sempre ck_revogar
sabota leitor_sem_ddi "     WHERE c.phone_key = private.whatsapp_consentimento_chave_e164(p_telefone)" \
  "     WHERE c.phone_key = private.whatsapp_consentimento_chave(p_telefone)" ck_ddi_obrigatorio_no_envio ck_formatos_mesmo_numero
sabota escopo_sem_contato "         AND (private.whatsapp_consentimento_chave(cc.phone) = ANY" "         AND false AND (private.whatsapp_consentimento_chave(cc.phone) = ANY" \
  ck_parar_contato_comprador ck_parar_vinculo_cadastro
sabota leitura_sem_carteira "OR customer_user_id IN (SELECT private.clientes_contato_visiveis" "OR true OR customer_user_id IN (SELECT private.clientes_contato_visiveis" \
  ck_rls_carteira ck_rls_leitura
sabota registrar_sem_carteira "  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id) THEN" "  IF false THEN" \
  ck_escrita_carteira ck_registrar_basico
sabota revogar_sem_carteira "  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, v_alvo.customer_user_id) THEN" "  IF false THEN" \
  ck_escrita_carteira ck_revogar
sabota orfao_para_qualquer_staff "          OR (p_customer IS NOT NULL
              AND p_customer IN" "          OR (true OR p_customer IN" ck_escrita_carteira ck_revogar
sabota parada_no_passado "    (p_finalidade, v_chave, now(), 'staff', v_uid, btrim(p_motivo), p_customer_user_id);" \
  "    (p_finalidade, v_chave, now() - interval '2 hours', 'staff', v_uid, btrim(p_motivo), p_customer_user_id);" ck_parada_sem_registro ck_revogar
sabota parada_sem_gate "RAISE EXCEPTION 'registrar pedido de parada exige staff' USING ERRCODE = '42501';" "NULL;" ck_parada_sem_registro ck_gate
sabota parada_sem_carteira "  IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id), false) THEN" "  IF false THEN" \
  ck_parada_sem_registro ck_escrita_carteira
sabota parada_revela "
                        -- Só o que o staff enxerga (Codex r8 P1): o retorno não revela consentimento alheio.
                        AND private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id));" ");" ck_parada_nao_revela ck_parada_sem_registro
sabota conflito_revela "        IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, v_atual.customer_user_id), false) THEN" "        IF false THEN" \
  ck_conflito_nao_revela ck_conflito_telefone
sabota motivo_vaza "         revogacao_motivo = CASE WHEN NEW.registrado_por IS NOT NULL AND c.customer_user_id IS DISTINCT FROM COALESCE(NEW.cliente_origem, NEW.customer_user_id)
           THEN 'revogado por pedido registrado em outro cadastro' ELSE NEW.motivo END," "         revogacao_motivo = NEW.motivo," \
  ck_motivo_nao_vaza ck_revogar
sabota motivo_vaza_gestao "         revogacao_motivo = CASE WHEN NEW.registrado_por IS NOT NULL AND c.customer_user_id IS DISTINCT FROM COALESCE(NEW.cliente_origem, NEW.customer_user_id)
           THEN 'revogado por pedido registrado em outro cadastro' ELSE NEW.motivo END," "         revogacao_motivo = NEW.motivo," \
  ck_motivo_gestao ck_revogar
# A regra antiga (por permissão) deixa a gestão vazar; o cenário do staff é o controle (segue verde nela).
sabota motivo_por_permissao "AND c.customer_user_id IS DISTINCT FROM COALESCE(NEW.cliente_origem, NEW.customer_user_id)" \
  "AND NOT COALESCE(private.whatsapp_consentimento_pode_operar(NEW.registrado_por, c.customer_user_id), false)" ck_motivo_gestao ck_motivo_nao_vaza
# Sem a origem gravada no fato, a linha do PRÓPRIO cliente perderia o motivo integral.
sabota motivo_sem_origem "'staff', v_uid, btrim(p_motivo), v_alvo.customer_user_id);" "'staff', v_uid, btrim(p_motivo), NULL);" ck_motivo_nao_vaza ck_gate_revogar
sabota parar_sem_mais "OR (position('+' in p.phone) = 0" "OR (false AND position('+' in p.phone) = 0" ck_parar_ddi_sem_mais ck_parar_vinculo_cadastro
sabota parar_sem_mais_contato "OR (position('+' in cc.phone) = 0" "OR (false AND position('+' in cc.phone) = 0" ck_parar_ddi_sem_mais_contato ck_parar_contato_comprador
# Trocar a leitura original pela com '+' (em vez de OU) perde o DDD 55 fixo.
sabota parar_so_com_mais "         AND (private.whatsapp_consentimento_chave(p.phone) = ANY (private.whatsapp_consentimento_variantes(p_phone_key))
              OR (position" "         AND (false
              OR (position" ck_parar_ddi_sem_mais ck_parar_contato_comprador
sabota futuro_so_na_rpc "  IF NEW.aceito_em > now() THEN" "  IF false THEN" ck_aceite_futuro_qualquer_escritor ck_aceite_futuro
# (o "aceite futuro" da RPC de staff é camada redundante com o trigger comum — a sabotagem é a futuro_so_na_rpc)
sabota leitor_sem_cliente "       AND (p_customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
       AND NOT" "       AND true
       AND NOT" ck_vigente_cliente ck_ofertas_por_telefone
sabota leitor_qualquer_telefone "     WHERE c.phone_key = private.whatsapp_consentimento_chave_e164(p_telefone)
       AND c.finalidade = p_finalidade" "     WHERE c.finalidade = p_finalidade" ck_ofertas_por_telefone ck_vigente_cliente
sabota sem_imutabilidade "RAISE EXCEPTION 'whatsapp_consentimentos: só a revogação altera um consentimento'" "RAISE NOTICE 'whatsapp_consentimentos: só a revogação altera um consentimento'" ck_imutavel ck_revogar
sabota indice_telefone_frouxo "ON public.whatsapp_consentimentos (phone_key, finalidade)
  WHERE revogado_em IS NULL;" "ON public.whatsapp_consentimentos (phone_key, finalidade, id)
  WHERE revogado_em IS NULL;" ck_indice_telefone ck_registrar_basico "DROP INDEX IF EXISTS public.uq_whatsapp_consentimentos_telefone_vigente"
sabota indice_cliente_frouxo "ON public.whatsapp_consentimentos (customer_user_id)
  WHERE finalidade = 'status_pedido' AND revogado_em IS NULL;" "ON public.whatsapp_consentimentos (customer_user_id, id)
  WHERE finalidade = 'status_pedido' AND revogado_em IS NULL;" ck_pr5_status_unico ck_registrar_basico "DROP INDEX IF EXISTS public.uq_whatsapp_consentimentos_status_pedido_cliente"

sabota revogacao_sem_cliente "          OR (NEW.customer_user_id IS NOT NULL AND c.customer_user_id = NEW.customer_user_id)
          OR c.customer_user_id = ANY" "          OR (false)
          OR c.customer_user_id = ANY" ck_parar_cliente_explicito ck_parar_cliente
sabota sem_escopo_telefone_cliente "    WHEN NEW.origem = 'inbound_parar' AND NEW.finalidade = 'ofertas'
      THEN private" "    WHEN false
      THEN private" ck_alias_ambiguo ck_parar_cliente_explicito
sabota staff_alcanca_cliente "    WHEN NEW.origem = 'inbound_parar' AND NEW.finalidade = 'ofertas'
      THEN private" "    WHEN NEW.origem IN ('inbound_parar', 'staff') AND NEW.finalidade = 'ofertas'
      THEN private" ck_staff_revoga_so_o_telefone ck_parar_infere_cliente
sabota revogacao_so_chave_exata "     AND (c.phone_key = ANY (private.whatsapp_consentimento_variantes(NEW.phone_key))" \
  "     AND (c.phone_key = NEW.phone_key" ck_formatos_mesmo_numero ck_parar_cliente
sabota variantes_sem_o_9 "    WHEN length(p_phone_key) = 10 AND substr(p_phone_key, 3, 1) IN ('6', '7', '8', '9')" \
  "    WHEN false" ck_formatos_mesmo_numero ck_parar_ordenado
sabota aceite_sem_guarda "  IF private.whatsapp_consentimento_revogado(NEW.finalidade, v_chave, NEW.customer_user_id, NEW.aceito_em) THEN" \
  "  IF false THEN" ck_aceite_velho_nao_ressuscita ck_parar_ordenado
sabota revogacao_sem_ordem "     AND c.aceito_em <= NEW.evento_em" "     AND true" ck_parar_ordenado ck_parar_cliente
sabota leitor_ignora_registro "       AND NOT private.whatsapp_consentimento_revogado(
             c.finalidade, c.phone_key, COALESCE(p_customer_user_id, c.customer_user_id), c.aceito_em)" "       AND true" \
  ck_leitor_honra_registro ck_parar_ordenado

# A postcondição da própria migration tem dente: cada sabotagem aborta o apply com o marcador.
postcond() { # $1 rótulo  $2 trecho  $3 substituto  $4 marcador  [$5 pré-SQL]
  local f="$SAB_DIR/pc-$1.sql"
  TRECHO="$2" SUBST="$3" perl -0pe 's/\Q$ENV{TRECHO}\E/$ENV{SUBST}/' "$MIG" > "$f"
  if cmp -s "$f" "$MIG"; then bad "postcondição $1: trecho não casou"; return; fi
  [ -n "${5:-}" ] && P -q -c "$5"
  if P -q -1 -f "$f" > "$SAB_DIR/pc-$1.log" 2>&1; then bad "postcondição $1: apply sabotado PASSOU"
  elif grep -q "$4" "$SAB_DIR/pc-$1.log"; then ok "postcondição $1: abortou com $4"
  else bad "postcondição $1: falhou por OUTRO motivo: $(head -c 300 "$SAB_DIR/pc-$1.log")"; fi
  P -q -1 -f "$MIG" >/dev/null
}
postcond ddi_estrangeiro "  IF position('+' in s) > 0 OR left(d, 2) = '00' THEN" "  IF false THEN" "C9 FALHOU"
postcond zero_apos_ddi "  IF NOT v_tinha_ddi THEN" "  IF true THEN" "C9 FALHOU"
postcond ddd_com_zero "[[:space:]]*0?[1-9][0-9][[:space:]]*" "[[:space:]]*[0-9]{2}[[:space:]]*" "C9 FALHOU"
postcond formato_telefone "  IF s !~ '^[0-9]+$'
     AND lower(s)" "  IF false
     AND lower(s)" "C9 FALHOU"
postcond ddd_inventado "  IF length(d) NOT IN (10, 11) OR left(d, 2) NOT IN (" "  IF length(d) NOT IN (10, 11) OR left(d, 2) IN (" "C9 FALHOU"
postcond service_role_escreve "REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_consentimentos FROM PUBLIC, anon, authenticated, service_role;" \
  "REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_consentimentos FROM PUBLIC, anon, authenticated;" "C2 FALHOU" \
  "GRANT INSERT ON public.whatsapp_consentimentos TO service_role"
postcond leitor_aberto "GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) TO service_role;" \
  "GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) TO service_role, authenticated;" "C8 FALHOU"
if ck_dml_direto_negado && ck_acl_leitor; then ok "pós-postcondição: ACL real intacta (transações revertidas)"; else bad "pós-postcondição: ACL ficou aberta"; fi

echo "── controle final: suíte inteira de novo sobre a migration restaurada ──"
for ck in "${CHECAGENS[@]}"; do
  if ! "$ck"; then bad "restauração: $ck vermelho"; fi
done
ok "restauração conferida (${#CHECAGENS[@]} checagens)"

echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "FIM_OK_WHATSAPP_CONSENTIMENTO_UNICO"
[ "$FAIL" -eq 0 ]
