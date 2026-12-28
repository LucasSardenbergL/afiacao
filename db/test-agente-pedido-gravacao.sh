#!/usr/bin/env bash
# PROVA PG17 — agente de pedido por WhatsApp, fatia F1.6 (parte SQL): reivindicar, ler, transcrever e gravar.
# Migration sob prova: *_agente_pedido_processamento.sql, sobre as REAIS da F1.1 e da F1.2 e os corpos REAIS do canal.
#   bash db/test-agente-pedido-gravacao.sh > /tmp/t.log 2>&1; echo "exit=$?"        (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-agente-pedido-gravacao.sh                 (sentinelas ASCII, caixa fixa)
#
# Casos: A1 a A19 do plano, chamados como service_role. A1 usa duas sessões. Falsificação: uma camada por vez, banco
# clonado cada; cada sabotagem declara EXATAMENTE os casos que ficam vermelhos. O controle verde é da mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGS="$REPO_ROOT/supabase/migrations"
um_arquivo() { # exatamente um arquivo com este sufixo
  local achados; achados="$(find "$MIGS" -name "*_$1.sql")"
  [ -n "$achados" ] && [ "$(printf '%s\n' "$achados" | wc -l | tr -d ' ')" = 1 ] || { echo "ERRO: esperava 1 migration *_$1.sql, achei: [$achados]" >&2; exit 1; }
  printf '%s' "$achados"; }
# FUND_SQL existe para provar contra a F1.1 ainda fora da main; no CI vale o arquivo do repositório.
FUND="${FUND_SQL:-$(um_arquivo agente_pedido_fundacao)}"
TRI="$(um_arquivo agente_pedido_triagem)"; MIG="$(um_arquivo agente_pedido_processamento)"

export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/apt.XXXXXX")"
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

# ── Base: papéis, cron e tabelas mínimas; corpos REAIS do canal; F0.1 (expurgo) e F1.1 ─────────────
corpo() { # corpo <função qualificada> <sufixo da migration>: o CREATE inteiro, sem cópia aqui
  awk -v n="FUNCTION $1(" '!p && index($0,n) && /^CREATE/ {p=1} p {print} p && /^\$[a-z]*\$;/ {exit}' "$(um_arquivo "$2")" > "$DIR/f.sql"
  [ -s "$DIR/f.sql" ] || { echo "ERRO: corpo de $1 nao achado em $2" >&2; exit 1; }
  cat "$DIR/f.sql"; }

sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS; CREATE ROLE claude_ro NOLOGIN;" \
             -c "CREATE DATABASE base" >/dev/null
sql base > /dev/null <<'SQL'
CREATE SCHEMA private; CREATE SCHEMA auth; CREATE SCHEMA cron;
-- como em produção: relação nova no private nasce legível pelo papel de diagnóstico (só SELECT)
ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT SELECT ON TABLES TO claude_ro;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(current_setting('test.uid', true), '')::uuid $$;
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
-- pg_cron 1.6: agendar o mesmo nome atualiza a linha, não duplica
CREATE TABLE cron.job (jobid bigint GENERATED ALWAYS AS IDENTITY, schedule text, command text, username text NOT NULL DEFAULT current_user,
  active boolean NOT NULL DEFAULT true, jobname text, UNIQUE (jobname, username));
CREATE FUNCTION cron.schedule(job_name text, schedule text, command text) RETURNS bigint LANGUAGE sql AS $$
  INSERT INTO cron.job (jobname, schedule, command) VALUES ($1, $2, $3)
  ON CONFLICT (jobname, username) DO UPDATE SET schedule = EXCLUDED.schedule, command = EXCLUDED.command RETURNING jobid $$;
CREATE TABLE public.farmer_calls (id uuid, created_at timestamptz, transcript text, legal_hold boolean);
CREATE TABLE public.farmer_copilot_sessions (id uuid, started_at timestamptz, transcript_summary text, legal_hold boolean);
CREATE TABLE public.farmer_copilot_events (id uuid, session_id uuid, created_at timestamptz, transcript_snippet text);
CREATE TABLE public.telefonia_prospects (id uuid, nome text, empresa text, telefone_normalizado text, anonimizado_em timestamptz, created_at timestamptz);
CREATE TABLE public.call_log (id uuid, display_name text, phone_raw text, phone_normalized text, source_payload jsonb, prospect_id uuid,
  started_at timestamptz, legal_hold boolean);
CREATE TABLE public.whatsapp_webhook_events (id uuid, received_at timestamptz, processed_at timestamptz);
CREATE TABLE public.omie_products (id uuid PRIMARY KEY, account text, codigo text, ativo boolean NOT NULL DEFAULT true);
CREATE TABLE public.omie_servicos (id uuid PRIMARY KEY, inativo boolean NOT NULL DEFAULT false);
CREATE TABLE public.sales_orders (id uuid);
CREATE TABLE public.profiles (user_id uuid, phone text);
CREATE TABLE public.customer_contacts (customer_user_id uuid, phone text);
CREATE TABLE public.whatsapp_consentimentos (customer_user_id uuid, phone_key text);
-- as colunas e os NOT NULL de produção (psql-ro, 2026-12-26)
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text NOT NULL UNIQUE, phone_e164 text,
  contact_name text, customer_user_id uuid, status text NOT NULL DEFAULT 'aberta', legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id), wa_message_id text UNIQUE, direction text NOT NULL,
  type text NOT NULL, body text, media_id text, media_url text, transcript text, wa_timestamp timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(), reabertura_em timestamptz);
CREATE TABLE public.whatsapp_conversa_vinculos (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id) ON DELETE CASCADE, de uuid, para uuid NOT NULL,
  candidatos uuid[] NOT NULL, escolhido_por uuid NOT NULL, escolhido_em timestamptz NOT NULL DEFAULT clock_timestamp());
SQL
{ echo "SET check_function_bodies = off;"
  corpo private.whatsapp_consentimento_chave whatsapp_consentimento_unico
  corpo private.whatsapp_consentimento_variantes whatsapp_consentimento_unico
  corpo private.whatsapp_consentimento_clientes_do_telefone whatsapp_consentimento_unico
  corpo public.whatsapp_phone_candidates whatsapp_disparo_rota
  corpo public.whatsapp_chave_telefone whatsapp_disparo_rota
  corpo public.whatsapp_vinculos_largos whatsapp_disparo_rota
  corpo private.whatsapp_linha_provada whatsapp_escolha_e_aceite_na_linha
  corpo public.whatsapp_vinculo_confirmado whatsapp_escolha_e_aceite_na_linha
  corpo public.whatsapp_cliente_do_telefone whatsapp_escolha_e_aceite_na_linha
  echo "REVOKE ALL ON FUNCTION public.whatsapp_cliente_do_telefone(text) FROM PUBLIC; GRANT EXECUTE ON FUNCTION public.whatsapp_cliente_do_telefone(text) TO service_role;"
  corpo public.whatsapp_messages_guarda_evidencia whatsapp_disparo_rota
  corpo private.expurgar_conteudo_conversas expurgo_bruto_whatsapp_por_recebimento
  echo "REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(integer) FROM PUBLIC;"
} > "$DIR/canal.sql"
sql base -f "$DIR/canal.sql" >/dev/null
S="$(sql base -1 -f "$FUND" 2>&1 || true)"
case "$S" in *POS_AGENTE_FUNDACAO_OK*) ok "A0 a F1.1 real aplica na base";; *) nok "A0 F1.1: $S"; exit 1;; esac

S="$(sql base -1 -f "$TRI" 2>&1 || true)"
case "$S" in *POS_AGENTE_TRIAGEM_OK*) ok "A0b a F1.2 real aplica na base";; *) nok "A0b F1.2: $S"; exit 1;; esac
sql base -c "CREATE TRIGGER trg_whatsapp_messages_guarda_evidencia BEFORE INSERT OR UPDATE ON public.whatsapp_messages FOR EACH ROW EXECUTE FUNCTION public.whatsapp_messages_guarda_evidencia()" \
         -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role" >/dev/null

aplicar() { sql "$1" -1 -f "$2" 2>&1 || true; }   # -1 = transação única, como o db:aplicar
clona base real
S="$(aplicar real "$MIG")"
case "$S" in *POS_AGENTE_PROCESSAMENTO_OK*) ok "A00 migration aplica (marcador da POS)";; *) nok "A00 $S"; echo "CONTROLE_VERMELHO: a migration nao aplicou"; exit 1;; esac
case "$(aplicar real "$MIG")" in *POS_AGENTE_PROCESSAMENTO_OK*) ok "A01 re-aplicacao idempotente";; *) nok "A01";; esac

cat > "$DIR/apoio.sql" <<'SQL'
CREATE SCHEMA t; GRANT USAGE ON SCHEMA t TO service_role;
CREATE TABLE t.res (n int GENERATED ALWAYS AS IDENTITY, caso text, passou boolean, veio text, esperado text);
CREATE FUNCTION t.eq(p_caso text, p_veio text, p_esperado text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.res (caso, passou, veio, esperado) VALUES (p_caso, p_veio IS NOT DISTINCT FROM p_esperado, p_veio, p_esperado) $$;
CREATE FUNCTION t.u(p_tipo text, p_n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT (p_tipo || lpad(p_n::text, 7, '0') || '-0000-0000-0000-000000000000')::uuid $$;
CREATE FUNCTION t.n(p uuid) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT ltrim(substr(p::text, 2, 7), '0') $$;
-- sentinela: qualquer DML em sales_orders derruba o caso
CREATE FUNCTION t.barra() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'escreveu em sales_orders' USING ERRCODE = 'P0099'; END $$;
CREATE TRIGGER barra BEFORE INSERT OR UPDATE OR DELETE ON public.sales_orders FOR EACH STATEMENT EXECUTE FUNCTION t.barra();
CREATE FUNCTION t.zera() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE public.agente_pedido_config, public.agente_pedido_config_historico, public.agente_pedido_evento, public.agente_pedido_linha, public.agente_pedido_rascunho,
    public.agente_pedido_mensagem_destino, public.agente_pedido_entrada, public.whatsapp_messages, public.whatsapp_conversations, public.omie_products, public.omie_servicos,
    public.profiles CASCADE;
  INSERT INTO public.agente_pedido_config (ativo, telefone_da_conta) VALUES (true, '3732221035');
  -- 3 e 4: o mesmo código ativo nas duas contas. 8 e 9: o gêmeo da colacor está inativo
  INSERT INTO public.omie_products (id, account, codigo, ativo) VALUES (t.u('b', 1), 'oben', 'P1', true), (t.u('b', 2), 'colacor', 'P2', true), (t.u('b', 3), 'oben', 'DUP', true),
    (t.u('b', 4), 'colacor', 'DUP', true), (t.u('b', 5), 'oben', 'P5', false), (t.u('b', 6), 'oben', 'P6', true), (t.u('b', 8), 'oben', 'PX', true), (t.u('b', 9), 'colacor', 'PX', false);
  INSERT INTO public.omie_servicos VALUES (t.u('5', 1), false), (t.u('5', 2), true);
END $$;
-- entrada n, última mensagem há p_ha. Com p_run, já reivindicada, lease de p_lease
CREATE FUNCTION t.ent(p_n int, p_ha interval, p_run int DEFAULT 0, p_versao int DEFAULT 0, p_lease interval DEFAULT '3 minutes') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.whatsapp_conversations (id, phone_key) VALUES (t.u('c', p_n), '3798888' || lpad(p_n::text, 4, '0'));
  INSERT INTO public.agente_pedido_entrada (id, telefone_chave, conversation_id, estado, versao, resultado, mensagens_seq, run_id, lease_ate, primeira_mensagem_em, ultima_mensagem_em, rodada_desde)
  VALUES (t.u('e', p_n), (SELECT min(k) FROM unnest(private.whatsapp_linha_provada('3798888' || lpad(p_n::text, 4, '0'))) k), t.u('c', p_n), CASE WHEN p_run > 0 THEN 'processando' ELSE 'coletando' END, p_versao,
          CASE WHEN p_versao > 0 THEN 'pedido' END, 1, CASE WHEN p_run > 0 THEN t.u('7', p_run) END, CASE WHEN p_run > 0 THEN clock_timestamp() + p_lease END,
          now() - p_ha, now() - p_ha, now() - p_ha) $$;
CREATE FUNCTION t.msg(p_n int, p_ent int, p_ha interval, p_tipo text DEFAULT 'text') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.whatsapp_messages (id, conversation_id, direction, type, body, created_at) VALUES (t.u('a', p_n), t.u('c', p_ent), 'in', p_tipo, 'm' || p_n, now() - p_ha);
  INSERT INTO public.agente_pedido_mensagem_destino (message_id, destino, entrada_id) VALUES (t.u('a', p_n), 'entrada', t.u('e', p_ent)) $$;
CREATE FUNCTION t.pega(p_run int) RETURNS text LANGUAGE plpgsql AS $$ DECLARE v text; BEGIN
  SET LOCAL ROLE service_role; SELECT string_agg(t.n(entrada_id) || '/' || mensagens_seq, ' ') INTO v FROM public.agente_pedido_reivindicar(t.u('7', p_run)); RESET ROLE; RETURN COALESCE(v, '-'); END $$;
CREATE FUNCTION t.grava(p_ent int, p_classe text, p_linhas jsonb, p_motivo text DEFAULT NULL, p_parcial boolean DEFAULT false, p_run int DEFAULT 1, p_seq int DEFAULT 1)
RETURNS text LANGUAGE plpgsql AS $$ DECLARE v text; BEGIN
  SET LOCAL ROLE service_role; v := public.agente_pedido_gravar_resultado(t.u('e', p_ent), t.u('7', p_run), p_seq, p_classe, p_motivo, p_parcial, p_linhas); RESET ROLE; RETURN v;
EXCEPTION WHEN check_violation OR invalid_parameter_value THEN RETURN SQLSTATE; END $$;
CREATE FUNCTION t.prod(VARIADIC p int[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('tipo', 'produto', 'trecho', 'tr', 'quantidade', 5, 'candidatos', (SELECT jsonb_agg(t.u('b', x)) FROM unnest(p) x)) $$;
CREATE FUNCTION t.arr(VARIADIC p jsonb[]) RETURNS jsonb LANGUAGE sql AS $$ SELECT jsonb_agg(x) FROM unnest(p) x $$;
CREATE FUNCTION t.foto(p int) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('|', estado, COALESCE(resultado, '-'), COALESCE(motivo, '-'), 'v' || versao, CASE WHEN run_id IS NULL AND lease_ate IS NULL THEN 'livre' ELSE 'presa' END)
    FROM public.agente_pedido_entrada WHERE id = t.u('e', p) $$;
CREATE FUNCTION t.linhas(p int) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(concat_ws(':', l.tipo, COALESCE(d.empresa, '-'), COALESCE(l.pendencia, 'ok'), COALESCE(t.n(COALESCE(l.product_id, l.servico_id)), '-'), COALESCE(l.quantidade::text, 'nula'),
           (SELECT string_agg(t.n(c), ',' ORDER BY c) FROM unnest(l.candidatos) c)), ' ' ORDER BY l.ordem), '-')
    FROM public.agente_pedido_linha l LEFT JOIN public.agente_pedido_rascunho d ON d.id = l.rascunho_id WHERE l.entrada_id = t.u('e', p) $$;
CREATE FUNCTION t.rasc(p int) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(empresa || '=' || estado || versao, ' ' ORDER BY empresa COLLATE "C"), '-') FROM public.agente_pedido_rascunho WHERE entrada_id = t.u('e', p) $$;
CREATE FUNCTION t.evs(p int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(tipo || '(' || COALESCE(de, '') || '>' || COALESCE(para, '') || ')', ' ' ORDER BY id) FROM public.agente_pedido_evento WHERE entrada_id = t.u('e', p) $$;
SQL
cat > "$DIR/casos.sql" <<'SQL'
CREATE FUNCTION t.c_a01() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes'); PERFORM t.ent(2, '20 minutes'); PERFORM t.ent(3, '2 minutes'); PERFORM t.ent(4, '30 minutes', 9); PERFORM t.ent(5, '1 hour');
  UPDATE public.agente_pedido_entrada SET estado = 'processada', resultado = 'pedido', rodada_desde = NULL WHERE id = t.u('e', 5);
  -- uma por vez, a mais antiga primeiro; a de silêncio curto, a presa e a processada não saem
  PERFORM t.eq('A1o', concat_ws(' ', t.pega(1), t.pega(2), t.pega(3)), '2/1 1/1 -');
  PERFORM t.eq('A1l', (SELECT string_agg(concat_ws('|', t.n(id), estado, t.n(run_id), lease_ate - clock_timestamp() BETWEEN '4 minutes 50 seconds' AND '5 minutes'), ' ' ORDER BY id)
    FROM public.agente_pedido_entrada WHERE id IN (t.u('e', 1), t.u('e', 2))) || ' ' || t.evs(2), '1|processando|2|t 2|processando|1|t reivindicada(coletando>processando)');
END $$;
CREATE FUNCTION t.c_a02() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes', 1); PERFORM t.ent(2, '10 minutes', 1, 0, '-1 second');
  PERFORM t.eq('A2', concat_ws(' ', t.grava(1, 'pedido', t.arr(t.prod(1)), p_run => 2), t.foto(1), t.linhas(1), t.rasc(1)), 'perdeu_o_lease processando|-|-|v0|presa - -');
  PERFORM t.eq('A2b', concat_ws(' ', t.grava(2, 'pedido', t.arr(t.prod(1))), t.foto(2), t.linhas(2)), 'perdeu_o_lease processando|-|-|v0|presa -');
  UPDATE public.agente_pedido_entrada SET lease_ate = NULL WHERE id = t.u('e', 1);
  PERFORM t.eq('A2c', t.grava(1, 'pedido', t.arr(t.prod(1))), 'perdeu_o_lease');
END $$;
CREATE FUNCTION t.c_a03() RETURNS void LANGUAGE plpgsql AS $$ DECLARE v text; BEGIN
  PERFORM t.ent(1, '10 minutes', 1, 1); UPDATE public.agente_pedido_entrada SET mensagens_seq = 2;
  PERFORM t.eq('A3', concat_ws(' ', t.grava(1, 'pedido', t.arr(t.prod(1))), t.foto(1), t.linhas(1), t.evs(1)),
    'reprocessar coletando|pedido|-|v1|livre - resultado_descartado(processando>coletando)');
  -- a mensagem chegou e a triagem ainda não passou: a sequência não mudou, e a leitura já é velha
  PERFORM t.ent(2, '10 minutes', 1); PERFORM t.ent(3, '10 minutes', 1);
  INSERT INTO public.whatsapp_messages (id, conversation_id, direction, type, body, created_at, wa_timestamp)
  VALUES (t.u('a', 2), t.u('c', 2), 'in', 'text', 'nova', clock_timestamp(), clock_timestamp());
  PERFORM t.eq('A3b', concat_ws(' ', t.grava(2, 'nao_pedido', '[]'), t.foto(2), t.grava(3, 'nao_pedido', '[]')), 'reprocessar coletando|-|-|v0|livre gravado');
  UPDATE public.agente_pedido_entrada SET estado = 'fechada', resultado = 'pedido', versao = 1 WHERE id = t.u('e', 1);
  PERFORM t.eq('A3c', t.pega(4), '-');  -- não se lê de novo a conversa sem a mensagem nova
  -- a triagem REAL destina no meio de uma leitura e deixa tentativas -1
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = t.u('7', 1), lease_ate = now() + interval '3 minutes' WHERE id = t.u('e', 2);
  PERFORM private.agente_pedido_triar();
  v := (SELECT concat_ws(' ', mensagens_seq, tentativas) FROM public.agente_pedido_entrada WHERE id = t.u('e', 2)); v := v || ' ' || t.grava(2, 'nao_pedido', '[]');
  PERFORM t.eq('A3d', v || ' ' ||
    (SELECT concat_ws(' ', estado, tentativas) FROM public.agente_pedido_entrada WHERE id = t.u('e', 2)), '2 -1 reprocessar coletando 0');
END $$;
CREATE FUNCTION t.c_a04() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  FOR i IN 1..5 LOOP PERFORM t.ent(i, '10 minutes', 1); END LOOP;
  PERFORM t.eq('A4', concat_ws(' ', t.grava(1, 'pedido', t.arr(t.prod(1, 2))), t.linhas(1), t.rasc(1)), 'gravado produto:-:empresa:-:5:1,2 -');
  PERFORM t.eq('A4b', concat_ws(' ', t.grava(2, 'pedido', t.arr(t.prod(3))), t.linhas(2), t.rasc(2)), 'gravado produto:-:empresa:-:5:3,4 -');
  PERFORM t.eq('A4c', concat_ws(' ', t.grava(3, 'pedido', t.arr(t.prod(1))), t.linhas(3), t.rasc(3), t.foto(3)), 'gravado produto:oben:ok:1:5 oben=pendente1 processada|pedido|-|v1|livre');
  PERFORM t.eq('A4d', concat_ws(' ', t.grava(4, 'pedido', t.arr(t.prod(8))), t.linhas(4)), 'gravado produto:oben:ok:8:5');  -- gêmeo inativo não conta
  PERFORM t.eq('A4e', concat_ws(' ', t.grava(5, 'pedido', t.arr(t.prod(1, 6))), t.linhas(5), t.rasc(5)), 'gravado produto:-:produto:-:5:1,6 -');
END $$;
CREATE FUNCTION t.c_a05() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes', 1);
  PERFORM t.eq('A5', concat_ws(' ', t.grava(1, 'pedido', t.arr(t.prod(99), t.prod(5), t.prod(5, 1, 1), '{"tipo":"produto","candidatos":["lixo", 7, null]}', '{"candidatos":"P1"}', '"solta"',
      jsonb_build_object('tipo', 'servico', 'servico_id', t.u('5', 2)), '{"tipo":"servico","servico_id":"lixo"}')), t.linhas(1)),
    'gravado produto:-:sem_candidato:-:5 produto:-:sem_candidato:-:5 produto:oben:ok:1:5 produto:-:sem_candidato:-:nula produto:-:sem_candidato:-:nula produto:-:sem_candidato:-:nula servico:-:sem_candidato:-:nula servico:-:sem_candidato:-:nula');
  PERFORM t.ent(2, '10 minutes', 1); PERFORM t.eq('A5b', t.grava(2, 'pedido', '{"a":1}') || t.foto(2), '22023processando|-|-|v0|presa');
END $$;
CREATE FUNCTION t.c_a06() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes', 1); PERFORM t.grava(1, 'pedido', t.arr(t.prod(1) || '{"empresa":"colacor","preco":123.45,"account":"colacor"}'));
  PERFORM t.eq('A6', concat_ws(' ', t.linhas(1), t.rasc(1), (SELECT bool_or(row_to_json(l)::text ~ '123.45') FROM public.agente_pedido_linha l),
    (SELECT bool_or(row_to_json(l)::text ~ '123.45') FROM public.agente_pedido_evento l)), 'produto:oben:ok:1:5 oben=pendente1 f f');
END $$;
CREATE FUNCTION t.c_a07() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes', 1);
  PERFORM t.grava(1, 'pedido', t.arr(t.prod(1) || '{"quantidade":null,"quantidade_sugerida":2}', t.prod(6) || '{"quantidade":0}', t.prod(6) || '{"quantidade":-3}', t.prod(6) || '{"quantidade":1000000}',
    t.prod(6) || '{"quantidade":"4"}', t.prod(6) - 'quantidade', t.prod(6) || '{"quantidade":2.5,"quantidade_sugerida":0}'));
  PERFORM t.eq('A7', t.linhas(1), 'produto:oben:quantidade:1:nula' || repeat(' produto:oben:quantidade:6:nula', 5) || ' produto:oben:ok:6:2.5');
  PERFORM t.eq('A7b', (SELECT string_agg(COALESCE(quantidade_sugerida::text, 'nula'), ' ' ORDER BY ordem) FROM public.agente_pedido_linha), '2 nula nula nula nula nula nula');
END $$;
CREATE FUNCTION t.c_a09() RETURNS void LANGUAGE plpgsql AS $$ DECLARE s jsonb := jsonb_build_object('tipo', 'servico', 'servico_id', t.u('5', 1), 'quantidade', 3); BEGIN
  PERFORM t.ent(1, '10 minutes', 1); PERFORM t.ent(2, '10 minutes', 1);
  PERFORM t.eq('A8', concat_ws(' ', t.grava(1, 'pedido', t.arr(s)), t.linhas(1), t.rasc(1)), 'gravado servico:colacor_sc:ok:1:3 colacor_sc=pendente1');
  PERFORM t.grava(2, 'pedido', t.arr(t.prod(1), t.prod(2), s, t.prod(6)));
  PERFORM t.eq('A9', t.linhas(2) || ' ' || t.rasc(2), 'produto:oben:ok:1:5 produto:colacor:ok:2:5 servico:colacor_sc:ok:1:3 produto:oben:ok:6:5 colacor=pendente1 colacor_sc=pendente1 oben=pendente1');
  -- a Colacor sai, a SC sai, a Oben fica; depois a Colacor volta
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = t.u('7', 1), lease_ate = now() + interval '3 minutes' WHERE id = t.u('e', 2);
  PERFORM t.grava(2, 'pedido', t.arr(t.prod(1)));
  PERFORM t.eq('A10', t.linhas(2) || ' ' || t.rasc(2) || ' ' || t.foto(2), 'produto:oben:ok:1:5 colacor=retirado2 colacor_sc=retirado2 oben=pendente2 processada|pedido|-|v2|livre');
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = t.u('7', 1), lease_ate = now() + interval '3 minutes' WHERE id = t.u('e', 2);
  PERFORM t.grava(2, 'pedido', t.arr(t.prod(2)));
  PERFORM t.eq('A10b', t.linhas(2) || ' ' || t.rasc(2), 'produto:colacor:ok:2:5 colacor=pendente3 colacor_sc=retirado2 oben=retirado3');
  PERFORM t.eq('A10e', t.evs(2), 'rascunho_criado(>pendente) rascunho_criado(>pendente) rascunho_criado(>pendente) leitura_gravada(processando>processada) rascunho_atualizado(pendente>pendente) ' ||
    'rascunho_retirado(pendente>retirado) rascunho_retirado(pendente>retirado) leitura_gravada(processando>processada) rascunho_atualizado(retirado>pendente) rascunho_retirado(pendente>retirado) leitura_gravada(processando>processada)');
END $$;
CREATE FUNCTION t.c_a11() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  FOR i IN 1..8 LOOP PERFORM t.ent(i, '10 minutes', 1); END LOOP;
  PERFORM t.grava(1, 'pedido', '[]'); PERFORM t.grava(2, 'inventada', t.arr(t.prod(1))); PERFORM t.grava(3, 'nao_pedido', t.arr(t.prod(1))); PERFORM t.grava(4, 'nao_pedido', NULL);
  PERFORM t.grava(5, 'incerto', t.arr(t.prod(1))); PERFORM t.eq('A11b', t.grava(8, 'inventada', '[]') || ' ' || t.foto(8), 'gravado processada|incerto|-|v1|livre');
  PERFORM t.eq('A11', concat_ws(' ', t.foto(1), t.foto(2), t.foto(3), t.foto(4), t.foto(5), t.rasc(5)), 'processada|incerto|-|v1|livre processada|incerto|-|v1|livre processada|incerto|-|v1|livre ' ||
    'processada|nao_pedido|-|v1|livre processada|incerto|-|v1|livre oben=pendente1');
  PERFORM t.grava(6, 'pedido', t.arr(t.prod(1)), p_parcial => true); PERFORM t.grava(7, 'nao_pedido', '[]', p_parcial => true);
  PERFORM t.eq('A17', concat_ws(' ', t.foto(6), t.linhas(6), t.rasc(6), t.foto(7)), 'processada|incerto|midia_parcial|v1|livre produto:oben:ok:1:5 oben=pendente1 processada|incerto|midia_parcial|v1|livre');
END $$;
CREATE FUNCTION t.c_a12() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, '10 minutes', 1); PERFORM t.ent(2, '10 minutes', 1);
  PERFORM t.eq('A12', t.grava(1, NULL, '[]', 'inventado') || ' ' || t.grava(1, 'pedido', t.arr(t.prod(1)), 'cota_negada') || ' ' || t.grava(1, NULL, '[]', 'midia_parcial'), '23514 23514 23514');
  PERFORM t.eq('A18', t.grava(1, NULL, '[]') || ' ' || t.foto(1), '23514 processando|-|-|v0|presa');
  PERFORM t.eq('A18b', concat_ws(' ', t.grava(2, NULL, t.arr(t.prod(1)), 'cota_negada'), t.foto(2), t.linhas(2), t.evs(2)), 'gravado processada|nao_lida|cota_negada|v0|livre - nao_lida(processando>processada)');
END $$;
CREATE FUNCTION t.c_a14() RETURNS void LANGUAGE plpgsql AS $$ DECLARE v text := ''; k int[]; BEGIN
  PERFORM t.ent(1, '10 minutes', 1); PERFORM t.ent(2, '10 minutes', 2); PERFORM t.ent(3, '10 minutes', 1, 0, '-1 second');
  PERFORM t.msg(1, 1, '9 minutes', 'audio'); PERFORM t.msg(2, 2, '9 minutes', 'audio'); PERFORM t.msg(3, 1, '10 minutes'); PERFORM t.msg(4, 3, '9 minutes', 'audio');
  FOREACH k SLICE 1 IN ARRAY ARRAY[[1, 0], [2, 0], [3, 0], [4, 0], [1, 1]] LOOP
    BEGIN SET LOCAL ROLE service_role; PERFORM public.agente_pedido_gravar_transcricao(t.u('a', k[1]), t.u('7', 1), CASE k[2] WHEN 0 THEN 'fala' ELSE ' ' END); RESET ROLE; v := v || 'ok ';
    EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN v := v || SQLSTATE || ' '; END;
  END LOOP;
  PERFORM t.eq('A14', v || (SELECT string_agg(t.n(id) || '=' || COALESCE(transcript, '-'), ' ' ORDER BY id) FROM public.whatsapp_messages), 'ok 42501 22023 42501 22023 1=fala 2=- 3=- 4=-');
  SET LOCAL ROLE service_role; v := public.agente_pedido_mensagens(t.u('e', 1), t.u('7', 1))::text; RESET ROLE;
  PERFORM t.eq('A14b', (SELECT string_agg(concat_ws('/', t.n((x->>'id')::uuid), x->>'type', x->>'body', x->>'transcript'), ' ' ORDER BY o) || ' ' || (SELECT string_agg(key, ',' ORDER BY key COLLATE "C") FROM jsonb_object_keys(v::jsonb->0) key)
    FROM jsonb_array_elements(v::jsonb) WITH ORDINALITY y(x, o)), '3/text/m3 1/audio/m1/fala body,id,media_id,transcript,type,wa_timestamp');
  v := ''; FOREACH k SLICE 1 IN ARRAY ARRAY[[2, 1], [3, 1]] LOOP
    BEGIN PERFORM public.agente_pedido_mensagens(t.u('e', k[1]), t.u('7', k[2])); v := v || 'abriu '; EXCEPTION WHEN insufficient_privilege THEN v := v || SQLSTATE || ' '; END;
  END LOOP; PERFORM t.eq('A14c', v, '42501 42501 ');
END $$;
CREATE FUNCTION t.c_a15() RETURNS void LANGUAGE plpgsql AS $$ DECLARE v text; BEGIN
  PERFORM t.ent(1, '10 minutes'); UPDATE public.agente_pedido_config SET ativo = false; v := t.pega(1);
  DELETE FROM public.agente_pedido_config; PERFORM t.eq('A15', v || t.pega(1) || t.foto(1), '--coletando|-|-|v0|livre');
END $$;
-- a releitura que falha não apaga a leitura boa; e o cliente escolhido depois da abertura entra na leitura seguinte
CREATE FUNCTION t.c_a19() RETURNS void LANGUAGE plpgsql AS $$ DECLARE a text; BEGIN
  PERFORM t.ent(1, '10 minutes', 1); INSERT INTO public.profiles VALUES (t.u('d', 1), '37988880001');
  PERFORM t.grava(1, 'pedido', t.arr(t.prod(1)));
  PERFORM t.eq('A20', (SELECT t.n(cliente_user_id) || ' ' || cliente_origem || ' ' || (rodada_desde IS NULL) || (processada_em IS NOT NULL) FROM public.agente_pedido_entrada), '1 titular_unico truetrue');
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = t.u('7', 1), lease_ate = now() + interval '3 minutes';
  a := t.grava(1, NULL, '[]', 'cota_negada');
  PERFORM t.eq('A19', concat_ws(' ', a, t.foto(1), t.linhas(1), t.rasc(1), split_part(t.evs(1), ' ', 3)), 'gravado processada|pedido|cota_negada|v1|livre produto:oben:ok:1:5 oben=pendente1 releitura_falhou(processando>processada)');
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = t.u('7', 1), lease_ate = now() + interval '3 minutes';
  DELETE FROM public.profiles; PERFORM t.grava(1, 'pedido', t.arr(t.prod(1)));
  PERFORM t.eq('A20b', t.foto(1) || (SELECT cliente_user_id IS NULL AND cliente_origem IS NULL FROM public.agente_pedido_entrada), 'processada|pedido|-|v2|livretrue');
  a := 'aceitou'; BEGIN INSERT INTO public.sales_orders VALUES (t.u('f', 1)); EXCEPTION WHEN SQLSTATE 'P0099' THEN a := 'barrou'; END;
  PERFORM t.eq('A16', a, 'barrou');  -- a sentinela morde; se uma RPC escrevesse lá, o caso dela cairia
END $$;
SET client_min_messages = warning;
DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT proname FROM pg_proc WHERE pronamespace = 't'::regnamespace AND proname LIKE 'c\_%' ORDER BY proname COLLATE "C" LOOP
    PERFORM t.zera();
    BEGIN EXECUTE format('SELECT t.%I()', f);
    EXCEPTION WHEN OTHERS THEN PERFORM t.eq(f || '!', SQLSTATE || ' ' || SQLERRM, 'sem excecao'); END;
  END LOOP;
END $$;
SELECT CASE WHEN passou THEN 'PASS ' || caso ELSE 'FAIL ' || caso || ' - esperado [' || COALESCE(esperado, 'NULL') || '], veio [' || COALESCE(veio, 'NULL') || ']' END FROM t.res ORDER BY n;
SQL
ESPERADOS=38
casos() { sql "$1" -f "$DIR/casos.sql" 2>&1 || echo "FAIL casos_nao_terminaram"; }
clona real casos; sql casos -f "$DIR/apoio.sql" >/dev/null
casos casos > "$DIR/c.log"; N="$(grep -c '^PASS ' "$DIR/c.log" || true)"
if [ "$N" = "$ESPERADOS" ] && ! grep -qv '^PASS ' "$DIR/c.log"; then ok "CASOS: $N de $ESPERADOS"; sed 's/^/  /' "$DIR/c.log"
else nok "CASOS: $N de $ESPERADOS"; grep -v '^PASS ' "$DIR/c.log" || true; fi
eq "A13 so service_role executa as quatro" \
   "$(sql real -c "SELECT string_agg(r || '=' || n, ' ' ORDER BY r) FROM (SELECT r, count(*) FILTER (WHERE has_function_privilege(r, p.oid, 'EXECUTE')) AS n FROM unnest(ARRAY['anon','authenticated','claude_ro','service_role']) r CROSS JOIN pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname ~ '^agente_pedido_(reivindicar|mensagens|gravar_transcricao|gravar_resultado)\$' GROUP BY r) x")" \
   "anon=0 authenticated=0 claude_ro=0 service_role=4"

corrida() { # duas sessões: B reivindica com a transação de A ainda aberta
  sql "$1" -f "$DIR/apoio.sql" >/dev/null; sql "$1" -c "SELECT t.zera(); SELECT t.ent(1, '20 minutes'); SELECT t.ent(2, '10 minutes');" >/dev/null
  sql "$1" > "$DIR/a.log" 2>&1 <<'SQL' &
BEGIN;
SELECT 'A=' || t.pega(1);
SELECT pg_advisory_lock(77);
DO $x$ BEGIN FOR i IN 1..100 LOOP
  IF EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = 78 AND granted) THEN RAISE NOTICE 'B_NAO_ESPEROU'; RETURN; END IF; PERFORM pg_sleep(0.05); END LOOP; END $x$;
COMMIT;
SQL
  local pa=$!
  sql "$1" > "$DIR/b.log" 2>&1 <<'SQL' || true
DO $x$ BEGIN FOR i IN 1..200 LOOP EXIT WHEN EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = 77 AND granted); PERFORM pg_sleep(0.05); END LOOP; END $x$;
SELECT 'B=' || t.pega(2);
SELECT pg_advisory_lock(78);
SELECT pg_sleep(0.3);
SQL
  wait "$pa" || true
  echo "$(grep -oE 'A=[0-9/-]+|B_NAO_ESPEROU' "$DIR/a.log" | tr '\n' ' ')$(grep -oE 'B=[0-9/-]+' "$DIR/b.log" || true)"
}
VERDE_A1="A=1/1 B_NAO_ESPEROU B=2/1"
clona real a1; eq "A1 dois reivindicar juntos: cada um a sua, sem espera" "$(corrida a1)" "$VERDE_A1"

[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: $FAIL falha(s); sem controle verde a falsificacao nao vale"; exit 1; }
CONTROLE=$PASS
SN=0
troca() { # de, para, saida
  DE="$1" PARA="$2" python3 - "$MIG" "$3" <<'PY'
import os, sys
s = open(sys.argv[1], encoding="utf-8").read(); de = os.environ["DE"]
if s.count(de) != 1: sys.exit(f"SABOTAGEM_SEM_ALVO: {s.count(de)} ocorrencias de [{de}]")
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(de, os.environ["PARA"]))
PY
}
sabota() { # nome, de, para, casos vermelhos
  SN=$((SN+1)); local b="s$SN" vermelhos
  troca "$2" "$3" "$DIR/$b.sql"; clona base "$b"
  case "$(aplicar "$b" "$DIR/$b.sql")" in *POS_AGENTE_PROCESSAMENTO_OK*) ;; *) nok "S$SN $1: a sabotada nao aplicou"; return;; esac
  sql "$b" -f "$DIR/apoio.sql" >/dev/null
  vermelhos="$(casos "$b" | { grep -v '^PASS ' || true; } | sed -nE 's/^FAIL ([^ ]+).*/\1/p' | tr '\n' ' ' | sed 's/ $//')"
  eq "S$SN $1" "$vermelhos" "$4"; sql postgres -c "DROP DATABASE $b" >/dev/null; }
sabota "aceita a empresa do payload" "v_empresa := v_contas[1];" "v_empresa := COALESCE(r.linha->>'empresa', v_contas[1]);" "A6"
sabota "candidato inativo vale" "WHERE p.ativo AND p.account = ANY (c_contas)" "WHERE p.account = ANY (c_contas)" "A5"
sabota "servico inativo vale" "AND s.inativo IS FALSE" "" "A5"
sabota "duas contas: fica o primeiro" "ELSIF cardinality(v_contas) > 1 THEN v_pend := 'empresa';" "ELSIF cardinality(v_contas) > 1 THEN v_produto := v_cand[1]; v_empresa := v_contas[1];" "A4"
sabota "dois na mesma conta: fica o primeiro" "ELSIF cardinality(v_cand) > 1 THEN v_pend := 'produto';" "" "A4e"
sabota "sem conferir o codigo na outra conta" "AND g.account <> p.account" "AND false" "A4b"
sabota "gemeo inativo trava a empresa" "AND g.ativo AND" "AND" "A4d"
sabota "a falha substitui as linhas" "  IF p_classe IS NULL THEN
    -- já lida" "  IF p_classe IS NULL THEN DELETE FROM public.agente_pedido_linha l WHERE l.entrada_id = p_entrada_id;
    -- já lida" "A19"
sabota "a falha apaga o resultado bom" "resultado = CASE WHEN v_ent.versao >= 1 THEN v_ent.resultado ELSE 'nao_lida' END" "resultado = 'nao_lida'" "A19"
sabota "sem conferir o run_id" "OR v_ent.run_id IS DISTINCT FROM p_run_id " "" "A2"
sabota "lease vencido ainda grava" " OR (v_ent.lease_ate > v_agora) IS NOT TRUE THEN" " THEN" "A2b A2c"
sabota "lease nulo passa" "(v_ent.lease_ate > v_agora) IS NOT TRUE THEN" "v_ent.lease_ate <= v_agora THEN" "A2c"
sabota "ignora a mensagem nova" "IF v_ent.mensagens_seq IS DISTINCT FROM p_mensagens_seq OR" "IF" "A3 A3d"
sabota "ignora a mensagem ainda sem destino" " OR private.agente_pedido_tem_pendente(v_ent.telefone_chave) THEN" " THEN" "A3b"
sabota "reivindica com mensagem por destinar" "AND NOT private.agente_pedido_tem_pendente(e.telefone_chave)" "" "A3c"
sabota "tentativas ficam em -1" "estado = 'coletando', tentativas = 0, run_id" "estado = 'coletando', run_id" "A3d"
sabota "midia_parcial vale como falha" "IF p_motivo = 'midia_parcial' THEN" "IF false THEN" "A12 A18"
sabota "classe fora da lista passa" "WHEN p_classe NOT IN ('pedido', 'incerto', 'nao_pedido') THEN 'incerto'" "" "A11b"
sabota "quantidade nula vira 1" "p_entrada_id, v_rasc, v_versao, r.ordem, v_tipo, NULLIF(btrim(r.linha->>'trecho'), ''), v_produto, v_servico,
            v_qtd," "p_entrada_id, v_rasc, v_versao, r.ordem, v_tipo, NULLIF(btrim(r.linha->>'trecho'), ''), v_produto, v_servico,
            COALESCE(v_qtd, 1)," "A5 A7 A7b"
sabota "quantidade fora da faixa" "IF NOT (v_qtd > 0 AND v_qtd < 1000000) THEN v_qtd := NULL; END IF;" "" "A7 A7b"
sabota "midia parcial passa por pedido" "WHEN COALESCE(p_midia_parcial, false) THEN 'incerto'" "" "A17"
sabota "nao_pedido com linha passa" "WHEN (p_classe = 'pedido') <> (jsonb_array_length(v_linhas) > 0) THEN 'incerto'" "WHEN p_classe = 'pedido' AND jsonb_array_length(v_linhas) = 0 THEN 'incerto'" "A11"
sabota "linhas antigas ficam" "  DELETE FROM public.agente_pedido_linha l WHERE l.entrada_id = p_entrada_id;" "" "A10 A10b"
sabota "rascunho sem linha segue pendente" "AND d.versao < v_versao AND d.estado = 'pendente' RETURNING" "AND false RETURNING" "A10 A10b A10e"
sabota "desligado ainda le" "WHERE c.id AND c.ativo;" "WHERE c.id;" "A15"
sabota "sem esperar o silencio" "AND e.ultima_mensagem_em <= v_agora - make_interval(secs => v_silencio)" "" "A1o"
sabota "transcreve mensagem de outro run" "v_ent.estado = 'processando' AND v_ent.run_id = p_run_id AND" "v_ent.estado = 'processando' AND" "A14"
sabota "le entrada de outro run" "e.estado = 'processando' AND e.run_id = p_run_id AND e.lease_ate > clock_timestamp()) THEN" "e.estado = 'processando' AND e.lease_ate > clock_timestamp()) THEN" "A14c"
SN=$((SN+1)); troca "LIMIT 1 FOR UPDATE SKIP LOCKED" "LIMIT 1 FOR UPDATE" "$DIR/s$SN.sql"; clona base "s$SN"; A=falhou; case "$(aplicar "s$SN" "$DIR/s$SN.sql")" in *POS_AGENTE_PROCESSAMENTO_OK*) A=aplicou;; esac
eq "S$SN sem SKIP LOCKED a segunda espera a primeira" "$A $(corrida "s$SN")" "aplicou A=1/1 B=2/1"
SN=$((SN+1)); troca "EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated, service_role', f);" "" "$DIR/s$SN.sql"; clona base "s$SN"
case "$(aplicar "s$SN" "$DIR/s$SN.sql")" in *POS_AGENTE_PROCESSAMENTO_FALHOU*) ok "S$SN a POS derruba a funcao aberta ao app";; *) nok "S$SN a POS deixou passar";; esac
SN=$((SN+1)); clona base "s$SN"; sql "s$SN" -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO claude_ro" >/dev/null
case "$(aplicar "s$SN" "$MIG")" in *POS_AGENTE_PROCESSAMENTO_FALHOU*) ok "S$SN papel a mais no default: a POS derruba";; *) nok "S$SN a POS deixou passar";; esac

echo "RESULTADO PASS=$PASS FAIL=$FAIL (controles $CONTROLE, sabotagens $SN)"
[ "$FAIL" = 0 ] && [ "$PASS" = $((CONTROLE + SN)) ]
