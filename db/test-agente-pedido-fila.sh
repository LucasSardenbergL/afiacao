#!/usr/bin/env bash
# PROVA PG17 — agente de pedido por WhatsApp, fatia F1.8: a leitura da fila.
# Migration sob prova: *_agente_pedido_fila.sql, sobre as tabelas REAIS da F1.1 e a view REAL das pendentes (F1.2).
#   bash db/test-agente-pedido-fila.sh > /tmp/t.log 2>&1; echo "exit=$?"        (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-agente-pedido-fila.sh                 (sentinelas ASCII, caixa fixa)
#
# Casos: Q1 a Q7 do plano, e o contrato com a tela (a chave de cada objeto). As leituras rodam como `authenticated` com o
# usuário no GUC. Falsificação: uma camada por vez, banco clonado cada; cada sabotagem declara EXATAMENTE os casos que
# ficam vermelhos. O controle verde é da mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
um_arquivo() { # exatamente um arquivo com este sufixo
  local achados; achados="$(find "$REPO_ROOT/supabase/migrations" -name "*_$1.sql")"
  [ -n "$achados" ] && [ "$(printf '%s\n' "$achados" | wc -l | tr -d ' ')" = 1 ] || { echo "ERRO: esperava 1 migration *_$1.sql, achei: [$achados]" >&2; exit 1; }
  printf '%s' "$achados"; }
FUND="$(um_arquivo agente_pedido_fundacao)"; TRI="$(um_arquivo agente_pedido_triagem)"; MIG="$(um_arquivo agente_pedido_fila)"

export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/apf.XXXXXX")"
PORT="${PGPORT_TEST:-$(( 55000 + RANDOM % 4000 ))}"
"$PGBIN/initdb" -D "$DIR/data" -U postgres -E UTF8 --locale="$LC_ALL" >/dev/null
"$PGBIN/pg_ctl" -D "$DIR/data" -o "-p $PORT -k $DIR -c fsync=off -c listen_addresses=''" -l "$DIR/pg.log" -w start >/dev/null
trap '"$PGBIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
nok() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else nok "$1 - esperado [$3], veio [$2]"; fi; }
sql() { "$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt "${@:2}"; }
clona() { sql postgres -c "CREATE DATABASE $2 TEMPLATE $1" >/dev/null; }
aplicar() { sql "$1" -1 -f "$2" 2>&1 || true; }   # -1 = transação única, como o db:aplicar

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS;" -c "CREATE DATABASE base" >/dev/null
sql base >/dev/null <<'SQL'
CREATE SCHEMA private; CREATE SCHEMA auth;
GRANT USAGE ON SCHEMA public, private, auth TO anon, authenticated, service_role;
-- como em produção: função nova no public nasce aberta ao app
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(current_setting('test.uid', true), '')::uuid $$;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $$;
CREATE TABLE public.omie_products (id uuid PRIMARY KEY, account text, codigo text, descricao text, ativo boolean DEFAULT true);
CREATE TABLE public.omie_servicos (id uuid PRIMARY KEY, omie_codigo_servico bigint, descricao text);
CREATE TABLE public.profiles (user_id uuid, name text, razao_social text, phone text, document text);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text NOT NULL UNIQUE, contact_name text);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id),
  direction text NOT NULL, type text NOT NULL, body text, media_id text, media_url text, transcript text, wa_timestamp timestamptz,
  created_at timestamptz NOT NULL DEFAULT now());
SQL
for T in config config_historico entrada mensagem_destino rascunho linha evento; do
  awk -v n="CREATE TABLE IF NOT EXISTS public.agente_pedido_$T (" 'index($0,n)==1 {p=1} p {print} p && /^\);/ {exit}' "$FUND" > "$DIR/t.sql"
  [ -s "$DIR/t.sql" ] || { echo "ERRO: agente_pedido_$T nao achada na F1.1" >&2; exit 1; }
  sql base -f "$DIR/t.sql" >/dev/null
done
awk '/^CREATE OR REPLACE VIEW private.agente_pedido_mensagem_pendente/ {p=1} p {print} p && /;$/ {exit}' "$TRI" > "$DIR/v.sql"
[ -s "$DIR/v.sql" ] || { echo "ERRO: view das pendentes nao achada na F1.2" >&2; exit 1; }
sql base -f "$DIR/v.sql" >/dev/null

clona base real
S="$(aplicar real "$MIG")"
case "$S" in *POS_AGENTE_FILA_OK*) ok "A1 migration aplica (marcador da POS)";; *) nok "A1 $S"; echo "CONTROLE_VERMELHO: a migration nao aplicou"; exit 1;; esac
case "$(aplicar real "$MIG")" in *POS_AGENTE_FILA_OK*) ok "A2 re-aplicacao idempotente";; *) nok "A2";; esac

cat > "$DIR/apoio.sql" <<'SQL'
CREATE SCHEMA t; GRANT USAGE ON SCHEMA t TO authenticated;
CREATE TABLE t.res (n int GENERATED ALWAYS AS IDENTITY, caso text, passou boolean, veio text, esperado text);
CREATE FUNCTION t.eq(p_caso text, p_veio text, p_esperado text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.res (caso, passou, veio, esperado) VALUES (p_caso, p_veio IS NOT DISTINCT FROM p_esperado, p_veio, p_esperado) $$;
CREATE FUNCTION t.u(p_tipo text, p_n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT (p_tipo || lpad(p_n::text, 7, '0') || '-0000-0000-0000-000000000000')::uuid $$;
CREATE FUNCTION t.zera() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE public.agente_pedido_config, public.agente_pedido_config_historico, public.agente_pedido_evento, public.agente_pedido_linha, public.agente_pedido_rascunho,
    public.agente_pedido_mensagem_destino, public.agente_pedido_entrada, public.whatsapp_messages, public.whatsapp_conversations,
    public.omie_products, public.omie_servicos, public.profiles, public.user_roles CASCADE;
  INSERT INTO public.user_roles VALUES (t.u('1', 1), 'employee'), (t.u('1', 2), 'master'), (t.u('1', 3), 'customer');
  INSERT INTO public.agente_pedido_config (ativo, telefone_da_conta, ligado_em) VALUES (true, '37999990001', now() - interval '90 days');
  INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (true, now() - interval '90 days');
END $$;
-- mensagem n do telefone final n (ou p_fone), há p_ha; p_ent > 0 liga na entrada
CREATE FUNCTION t.msg(p_n int, p_ha interval, p_ent int DEFAULT 0, p_fone text DEFAULT NULL, p_body text DEFAULT 'texto') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.whatsapp_conversations (phone_key) VALUES (COALESCE(p_fone, '3798888' || lpad(p_n::text, 4, '0'))) ON CONFLICT DO NOTHING;
  INSERT INTO public.whatsapp_messages (id, conversation_id, direction, type, body, created_at)
  SELECT t.u('a', p_n), id, 'in', 'text', p_body, now() - p_ha FROM public.whatsapp_conversations WHERE phone_key = COALESCE(p_fone, '3798888' || lpad(p_n::text, 4, '0'));
  INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) SELECT t.u('a', p_n), 'entrada', t.u('e', p_ent) WHERE p_ent > 0 $$;
CREATE FUNCTION t.ent(p_n int, p_ha interval, p_estado text, p_res text DEFAULT NULL, p_cli int DEFAULT 0, p_fone text DEFAULT NULL, p_contato text DEFAULT NULL,
                      p_seq int DEFAULT 1) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.whatsapp_conversations (phone_key) VALUES (COALESCE(p_fone, '3798888' || lpad(p_n::text, 4, '0'))) ON CONFLICT DO NOTHING;
  INSERT INTO public.agente_pedido_entrada (id, telefone_chave, conversation_id, cliente_user_id, cliente_origem, contato_nome, estado, resultado, motivo, versao, mensagens_seq,
                                            primeira_mensagem_em, ultima_mensagem_em, rodada_desde)
  SELECT t.u('e', p_n), phone_key, id, CASE WHEN p_cli > 0 THEN t.u('d', p_cli) END, CASE WHEN p_cli > 0 THEN 'titular_unico' END, p_contato, p_estado, p_res,
         CASE WHEN p_res = 'nao_lida' THEN 'cota_negada' END, 1, p_seq, now() - p_ha, now() - p_ha, CASE WHEN p_estado IN ('coletando', 'processando') THEN now() - p_ha END
    FROM public.whatsapp_conversations WHERE phone_key = COALESCE(p_fone, '3798888' || lpad(p_n::text, 4, '0')) $$;
-- a fila, como a tela a lê: papel authenticated, usuário no GUC
CREATE FUNCTION t.fila(p_quem int DEFAULT 1, p_dias int DEFAULT 2) RETURNS jsonb LANGUAGE plpgsql AS $$ DECLARE j jsonb; BEGIN
  PERFORM set_config('test.uid', COALESCE(t.u('1', p_quem)::text, ''), true);
  SET LOCAL ROLE authenticated; j := public.agente_pedido_fila(p_dias); RESET ROLE; RETURN j; END $$;
CREATE FUNCTION t.recusa(p_quem int) RETURNS text LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.fila(p_quem); RETURN 'abriu';
EXCEPTION WHEN insufficient_privilege THEN RETURN SQLERRM; END $$;
CREATE FUNCTION t.ids(j jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(ltrim(substr(x->>'id', 2, 7), '0'), ' ' ORDER BY o), '-') FROM jsonb_array_elements(j) WITH ORDINALITY y(x, o) $$;
CREATE FUNCTION t.chaves(j jsonb) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(k, ',' ORDER BY k COLLATE "C") FROM jsonb_object_keys(j) k $$;
SQL
cat > "$DIR/casos.sql" <<'SQL'
CREATE FUNCTION t.c_q1() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.eq('Q1', concat_ws(' | ', t.recusa(3), t.recusa(9), t.recusa(NULL), t.recusa(1), t.recusa(2)),
    'agente_pedido: so a equipe | agente_pedido: so a equipe | agente_pedido: so a equipe | abriu | abriu');
  BEGIN PERFORM t.fila(1, 31); PERFORM t.eq('Q1b', 'passou', '22023'); EXCEPTION WHEN invalid_parameter_value THEN PERFORM t.eq('Q1b', '22023', '22023'); END;
END $$;
CREATE FUNCTION t.c_q1v() RETURNS void LANGUAGE plpgsql AS $$ DECLARE v text := ''; q int; BEGIN
  FOREACH q IN ARRAY ARRAY[1, 3] LOOP
    PERFORM set_config('test.uid', t.u('1', q)::text, true);
    BEGIN SET LOCAL ROLE authenticated; PERFORM public.agente_pedido_fila_vista(); RESET ROLE; v := v || 'gravou ';
    EXCEPTION WHEN insufficient_privilege THEN RESET ROLE; v := v || 'recusou '; END;
  END LOOP;
  PERFORM t.eq('Q1v', v || (SELECT string_agg(tipo || ' ' || (ator = t.u('1', 1)::text), ',') FROM public.agente_pedido_evento), 'gravou recusou fila_aberta true');
END $$;
CREATE FUNCTION t.c_q2() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j jsonb; BEGIN
  INSERT INTO public.profiles VALUES (t.u('d', 1), 'Joao', '', NULL, NULL);
  PERFORM t.ent(1, '1 hour', 'fechada', 'nao_pedido', 1); PERFORM t.msg(1, '1 hour', 1, NULL, 'obrigado');
  PERFORM t.ent(2, '1 hour', 'processada', 'nao_pedido'); PERFORM t.ent(3, '1 hour', 'processada', 'pedido', 1);
  j := t.fila();
  PERFORM t.eq('Q2', concat_ws(' | ', t.ids(j->'entradas'), t.ids(j->'nao_pedido_de_cliente'), j#>>'{nao_pedido_de_cliente,0,cliente}', j#>>'{nao_pedido_de_cliente,0,texto}'), '3 | 1 | Joao | obrigado');
  PERFORM t.eq('Q7', j->>'nao_pedido_sem_cliente', '1');
  -- recebeu mensagem nova: volta à fila enquanto não for relida
  UPDATE public.agente_pedido_entrada SET estado = 'coletando' WHERE id = t.u('e', 2); j := t.fila();
  -- a releitura falhou: o veredito velho não vale para a mensagem nova
  UPDATE public.agente_pedido_entrada SET estado = 'processada', motivo = 'modelo_falhou' WHERE id = t.u('e', 2);
  PERFORM t.eq('Q2c', t.ids(t.fila()->'entradas'), '2 3');
  PERFORM t.eq('Q2b', t.ids(j->'entradas') || ' | ' || (j->>'nao_pedido_sem_cliente'), '2 3 | 0');
END $$;
CREATE FUNCTION t.c_q3() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j jsonb; BEGIN
  FOR i IN 1..201 LOOP PERFORM t.ent(i, i * interval '1 minute', CASE WHEN i = 201 THEN 'processada' ELSE 'fechada' END, 'pedido'); END LOOP;
  j := t.fila();
  PERFORM t.eq('Q3', concat_ws('|', jsonb_array_length(j->'entradas'), j->>'total', split_part(t.ids(j->'entradas'), ' ', 1)), '200|201|201');
END $$;
CREATE FUNCTION t.c_q4() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j jsonb := t.fila(); BEGIN
  PERFORM t.eq('Q4', j::text, '{"config": {"modo": "sombra", "ativo": true}, "total": 0, "antigas": {"total": 0, "por_telefone": []}, "paradas": 0, "entradas": [], "sem_destino": 0, "nao_pedido_de_cliente": [], "nao_pedido_de_cliente_total": 0, "nao_pedido_sem_cliente": 0, "nao_lidas_enquanto_desligado": 0}'::jsonb::text);
  PERFORM t.ent(1, '5 days', 'coletando'); PERFORM t.ent(2, '5 days', 'fechada', 'pedido'); PERFORM t.ent(3, '47 hours', 'fechada', 'pedido');
  PERFORM t.eq('Q4b', t.ids(t.fila()->'entradas') || ' | ' || t.ids(t.fila(1, 6)->'entradas'), '1 3 | 1 3 2');
  DELETE FROM public.agente_pedido_config; PERFORM t.eq('Q4d', t.fila()->>'config', '{"modo": "sombra", "ativo": false}');
END $$;
CREATE FUNCTION t.c_q4c() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j jsonb; BEGIN
  PERFORM t.ent(1, '1 hour', 'fechada', 'antiga', p_seq => 150); PERFORM t.ent(2, '2 hours', 'fechada', 'antiga', p_seq => 100);
  PERFORM t.ent(3, '3 hours', 'fechada', 'antiga', p_seq => 30); PERFORM t.ent(4, '20 hours', 'fechada', 'antiga', p_fone => '37988880003', p_seq => 20); j := t.fila();
  PERFORM t.eq('Q4c', (j#>>'{antigas,total}') || ' ' || jsonb_array_length(j->'entradas') || ' ' ||
    (SELECT string_agg(x->>'telefone_final' || '=' || (x->>'mensagens'), ' ') FROM jsonb_array_elements(j#>'{antigas,por_telefone}') x), '3 0 0001=150 0002=100 0003=50');
END $$;
CREATE FUNCTION t.c_q5() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j text; BEGIN
  INSERT INTO public.profiles VALUES (t.u('d', 1), 'Joao', 'Marcenaria X 12345678901', '37912345678', '12345678000199');
  PERFORM t.ent(1, '1 hour', 'processada', 'pedido', 1, '37912345678', '+55 37 91234-5678'); PERFORM t.msg(1, '1 hour', 1, '37912345678');
  PERFORM t.ent(2, '1 hour', 'fechada', 'nao_pedido', 1, '37912345678'); PERFORM t.ent(3, '1 hour', 'fechada', 'antiga', 1, '37912345678'); j := t.fila()::text;
  PERFORM t.eq('Q5', concat_ws('|', j ~ '12345678', j ~ '91234', j ~ '00019', j ~ '"Marcenaria X"', j ~ '"5678"'), 'f|f|f|t|t');
  UPDATE public.agente_pedido_entrada SET contato_nome = 'Joao da Serra 2'; PERFORM t.eq('Q5b', t.fila()#>>'{entradas,0,contato_nome}', 'Joao da Serra 2');
END $$;
CREATE FUNCTION t.c_q6() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE public.agente_pedido_config_historico;
  INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (true, now() - interval '10 hours'), (false, now() - interval '8 hours'), (true, now() - interval '4 hours');
  PERFORM t.msg(1, '11 hours'); PERFORM t.msg(2, '9 hours');  -- antes de existir; e com ele ligado
  PERFORM t.msg(3, '7 hours'); PERFORM t.msg(4, '6 hours'); PERFORM t.msg(5, '5 hours'); PERFORM t.msg(6, '3 hours');
  PERFORM t.eq('Q6', t.fila()->>'nao_lidas_enquanto_desligado', '3');
END $$;
-- os avisos usam o prazo da sentinela
CREATE FUNCTION t.c_q8() RETURNS void LANGUAGE plpgsql AS $$ DECLARE j jsonb; BEGIN
  PERFORM t.msg(1, '14 minutes'); PERFORM t.msg(2, '16 minutes'); PERFORM t.ent(3, '17 minutes', 'coletando'); PERFORM t.ent(4, '19 minutes', 'processando');
  PERFORM t.ent(5, '1 hour', 'processada', 'pedido'); j := t.fila();
  PERFORM t.eq('Q8', (j->>'sem_destino') || '|' || (j->>'paradas'), '1|1');
END $$;
-- o contrato com src/lib/agentePedido/tipos.ts, com linhas de todo tipo
CREATE FUNCTION t.c_q9() RETURNS void LANGUAGE plpgsql AS $$ DECLARE e jsonb; BEGIN
  INSERT INTO public.profiles VALUES (t.u('d', 1), 'Joao', 'Marcenaria X', NULL, NULL), (t.u('d', 1), 'Outro', NULL, NULL, NULL), (t.u('d', 1), 'Joao', 'Zeta', NULL, NULL);
  INSERT INTO public.omie_products VALUES (t.u('b', 1), 'oben', 'P1', 'Lixa'), (t.u('b', 2), 'colacor', 'P1', 'Lixa C'), (t.u('b', 3), 'oben', 'P3', 'Cola');
  INSERT INTO public.omie_servicos VALUES (t.u('5', 1), 77, 'Afiar serra');
  PERFORM t.ent(1, '1 hour', 'processada', 'pedido', 1); PERFORM t.msg(2, '59 minutes', 1, '37988880001', 'depois'); PERFORM t.msg(1, '1 hour', 1);
  UPDATE public.agente_pedido_entrada SET versao = 2;
  INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES (t.u('9', 2), t.u('e', 1), 'colacor_sc', 'pendente', 2), (t.u('9', 1), t.u('e', 1), 'oben', 'pendente', 2);
  INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, product_id, servico_id, quantidade, quantidade_sugerida, pendencia, candidatos, trecho_original) VALUES
    (t.u('e', 1), t.u('9', 1), 1, 1, 'produto', t.u('b', 3), NULL, 9, NULL, NULL, '{}', 'velha'),
    (t.u('e', 1), t.u('9', 1), 2, 1, 'produto', t.u('b', 1), NULL, NULL, 2, 'quantidade', '{}', 'lixa'),
    (t.u('e', 1), t.u('9', 2), 2, 2, 'servico', NULL, t.u('5', 1), 3.5, NULL, NULL, '{}', NULL),
    (t.u('e', 1), NULL, 2, 3, 'produto', NULL, NULL, NULL, NULL, 'empresa', ARRAY[t.u('b', 1), t.u('b', 2)], 'P1');
  PERFORM t.eq('Q9n', jsonb_array_length(t.fila()->'entradas')::text, '1');
  e := t.fila()#>'{entradas,0}';
  PERFORM t.eq('Q9a', t.chaves(e), 'cliente,contato_nome,estado,id,mensagens,motivo,primeira_mensagem_em,rascunhos,resultado,sem_empresa,telefone_final,ultima_mensagem_em');
  PERFORM t.eq('Q9b', ((e->'cliente') - 'escolhido_em' || jsonb_build_object('n', jsonb_array_length(e->'mensagens'), 'ult', e#>'{mensagens,1,body}', 'mid', e#>'{mensagens,0,tem_midia}'))::text,
                      '{"n": 2, "mid": false, "ult": "depois", "nome": "Marcenaria X", "origem": "titular_unico"}');
  PERFORM t.eq('Q9c', (SELECT string_agg((r->>'empresa') || ':' || (SELECT string_agg(((l - 'id')::jsonb)::text, ';') FROM jsonb_array_elements(r->'linhas') l), ' ' ORDER BY o) FROM jsonb_array_elements(e->'rascunhos') WITH ORDINALITY y(r, o)),
    'oben:{"tipo": "produto", "codigo": "P1", "trecho": "lixa", "descricao": "Lixa", "pendencia": "quantidade", "quantidade": null, "quantidade_sugerida": 2} ' ||
    'colacor_sc:{"tipo": "servico", "codigo": "77", "trecho": null, "descricao": "Afiar serra", "pendencia": null, "quantidade": 3.5, "quantidade_sugerida": null}');
  PERFORM t.eq('Q9d', (SELECT string_agg((l - 'id')::text, ';') FROM jsonb_array_elements(e->'sem_empresa') l),
    '{"trecho": "P1", "pendencia": "empresa", "candidatos": [{"codigo": "P1", "empresa": "colacor", "descricao": "Lixa C"}, {"codigo": "P1", "empresa": "oben", "descricao": "Lixa"}], "quantidade": null, "quantidade_sugerida": null}');
END $$;
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT proname FROM pg_proc WHERE pronamespace = 't'::regnamespace AND proname LIKE 'c\_%' ORDER BY proname COLLATE "C" LOOP
    PERFORM t.zera();
    BEGIN EXECUTE format('SELECT t.%I()', f);
    EXCEPTION WHEN OTHERS THEN PERFORM t.eq(f || '!', SQLSTATE || ' ' || SQLERRM, 'sem excecao'); END;
  END LOOP;
END $$;
SELECT CASE WHEN passou THEN 'PASS ' || caso ELSE 'FAIL ' || caso || ' - esperado [' || COALESCE(esperado, 'NULL') || '], veio [' || COALESCE(veio, 'NULL') || ']' END FROM t.res ORDER BY n;
SQL
ESPERADOS=21
casos() { sql "$1" -f "$DIR/casos.sql" 2>&1 || echo "FAIL casos_nao_terminaram"; }
clona real casos; sql casos -f "$DIR/apoio.sql" >/dev/null
casos casos > "$DIR/c.log"; N="$(grep -c '^PASS ' "$DIR/c.log" || true)"
if [ "$N" = "$ESPERADOS" ] && ! grep -qv '^PASS ' "$DIR/c.log"; then ok "CASOS: $N de $ESPERADOS"; sed 's/^/  /' "$DIR/c.log"
else nok "CASOS: $N de $ESPERADOS"; grep -v '^PASS ' "$DIR/c.log" || true; fi
eq "A3 so authenticated executa; o portao nao e do app" \
   "$(sql real -c "SELECT string_agg(r || '=' || has_function_privilege(r, 'public.agente_pedido_fila(integer)', 'EXECUTE') || has_function_privilege(r, 'public.agente_pedido_fila_vista()', 'EXECUTE') || has_function_privilege(r, 'private.agente_pedido_exige_equipe()', 'EXECUTE'), ' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','service_role']) r")" \
   "anon=falsefalsefalse authenticated=truetruefalse service_role=falsefalsefalse"

[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: $FAIL falha(s); sem controle verde a falsificacao nao vale"; exit 1; }
CONTROLE=$PASS
SN=0
sabota() { # nome, de, para, casos vermelhos
  SN=$((SN+1)); local b="s$SN" f="$DIR/s$SN.sql" vermelhos
  DE="$2" PARA="$3" python3 - "$MIG" "$f" <<'PY'
import os, sys
s = open(sys.argv[1], encoding="utf-8").read(); de = os.environ["DE"]
if s.count(de) != 1: sys.exit(f"SABOTAGEM_SEM_ALVO: {s.count(de)} ocorrencias de [{de}]")
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(de, os.environ["PARA"]))
PY
  clona base "$b"
  case "$(aplicar "$b" "$f")" in *POS_AGENTE_FILA_OK*) ;; *) nok "S$SN $1: a sabotada nao aplicou"; return;; esac
  sql "$b" -f "$DIR/apoio.sql" >/dev/null
  vermelhos="$(casos "$b" | { grep -v '^PASS ' || true; } | sed -nE 's/^FAIL ([^ ]+).*/\1/p' | tr '\n' ' ' | sed 's/ $//')"
  eq "S$SN $1" "$vermelhos" "$4"; }
sabota "portao so exige login" "v_uid IS NULL OR NOT COALESCE(" "v_uid IS NULL OR false AND NOT COALESCE(" "Q1 Q1v"
sabota "nao_pedido na fila" "IS DISTINCT FROM 'antiga' AND NOT nao_pedido" "IS DISTINCT FROM 'antiga'" "Q2 Q2c Q2b"
sabota "antiga na fila" "WHERE resultado IS DISTINCT FROM 'antiga' AND NOT nao_pedido" "WHERE NOT nao_pedido" "Q4c"
sabota "nao_pedido em releitura some" "AND e.motivo IS NULL AND e.estado IN ('processada', 'fechada')" "AND e.motivo IS NULL" "Q2b"
sabota "sem teto" "(estado = 'fechada'), primeira_mensagem_em DESC, id LIMIT 200" "(estado = 'fechada'), primeira_mensagem_em DESC, id" "Q3"
sabota "aberta antiga some" "WHERE e.estado <> 'fechada' OR e.primeira" "WHERE e.primeira" "Q4b"
sabota "telefone inteiro" "right(regexp_replace(e.telefone_chave, '\\D', '', 'g'), 4) AS final" "e.telefone_chave AS final" "Q4c Q5"
sabota "contato que e telefone" "CASE WHEN length(regexp_replace(COALESCE(e.contato_nome, ''), '\\D', '', 'g')) < 8 THEN e.contato_nome END" "e.contato_nome" "Q5"
sabota "conta o que chegou antes de existir" "(SELECT NOT h.ativo FROM public.agente_pedido_config_historico h WHERE h.em <= m.created_at ORDER BY h.em DESC, h.id DESC LIMIT 1)" "COALESCE((SELECT NOT h.ativo FROM public.agente_pedido_config_historico h WHERE h.em <= m.created_at ORDER BY h.em DESC, h.id DESC LIMIT 1), true)" "Q6"
sabota "releitura que falhou esconde o pedido" " AND e.motivo IS NULL AND e.estado IN" " AND e.estado IN" "Q2c"
sabota "documento na razao social" ", '[0-9][0-9./-]{6,}[0-9]', '', 'g')), '') AS nome" ", 'x{99}', '', 'g')), '') AS nome" "Q5"
sabota "linha de versao antiga aparece" "WHERE l.rascunho_id = r.id AND l.versao = e.versao" "WHERE l.rascunho_id = r.id" "Q9c"
sabota "quantidade nula vira 1" "'quantidade', l.quantidade, 'quantidade_sugerida', l.quantidade_sugerida,
                                                         'pendencia'" "'quantidade', COALESCE(l.quantidade, 1), 'quantidade_sugerida', l.quantidade_sugerida,
                                                         'pendencia'" "Q9c"
sabota "aviso sem o prazo" "WHERE p.created_at < now() - make_interval(mins => COALESCE(v_cfg.sentinela_min, 15))" "" "Q8"
SN=$((SN+1)); { sed '/^DO \$pos\$/,$d' "$MIG"; echo "GRANT EXECUTE ON FUNCTION public.agente_pedido_fila(integer) TO anon;"; sed -n '/^DO \$pos\$/,$p' "$MIG"; } > "$DIR/s$SN.sql"; clona base "s$SN"
case "$(aplicar "s$SN" "$DIR/s$SN.sql")" in *POS_AGENTE_FILA_FALHOU*) ok "S$SN a POS derruba o anon";; *) nok "S$SN a POS deixou o anon";; esac

echo "RESULTADO: $PASS PASS, $FAIL FAIL (controles $CONTROLE, sabotagens $SN)"
[ "$FAIL" = 0 ] && [ "$PASS" = $((CONTROLE + SN)) ]
