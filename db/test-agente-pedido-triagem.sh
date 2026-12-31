#!/usr/bin/env bash
# PROVA PG17 — agente de pedido por WhatsApp, fatia F1.2: triagem em SQL e cron no banco.
# Migration sob prova: *_agente_pedido_triagem.sql, aplicada sobre a REAL da F1.1 (*_agente_pedido_fundacao.sql) e sobre
# os corpos REAIS das funções do canal (extraídos das migrations; só as tabelas são reduzidas às colunas lidas).
#   bash db/test-agente-pedido-triagem.sh > /tmp/t.log 2>&1; echo "exit=$?"        (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-agente-pedido-triagem.sh                 (sentinelas ASCII, caixa fixa)
#
# Casos: T1 a T15 do plano, uma sessão só de psql, sob TRÊS fusos de sessão (UTC, America/Sao_Paulo, Asia/Tokyo).
# Relógio: a função lê clock_timestamp() uma vez; a prova troca ESSA leitura pelo GUC test.agora (e confere que é uma).
# T13 (duas sessões) e T14 (sessão limpa) usam o corpo da migration sem troca nenhuma.
# Falsificação: uma camada por vez, banco clonado cada; cada sabotagem declara EXATAMENTE os casos que ficam
# vermelhos. O controle verde é da mesma invocação. O T15 (contagem de eventos) sai da comparação: ele acusa quase tudo.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGS="$REPO_ROOT/supabase/migrations"
um_arquivo() { # exatamente um arquivo com este sufixo
  local achados; achados="$(find "$MIGS" -name "*_$1.sql")"
  [ -n "$achados" ] && [ "$(printf '%s\n' "$achados" | wc -l | tr -d ' ')" = 1 ] || { echo "ERRO: esperava 1 migration *_$1.sql, achei: [$achados]" >&2; exit 1; }
  printf '%s' "$achados"; }
# FUND_SQL existe para provar contra a F1.1 ainda fora da main; no CI vale o arquivo do repositório.
FUND="${FUND_SQL:-$(um_arquivo agente_pedido_fundacao)}"
TRI="$(um_arquivo agente_pedido_triagem)"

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
CREATE TABLE public.omie_products (id uuid PRIMARY KEY, account text);
CREATE TABLE public.omie_servicos (id uuid PRIMARY KEY);
CREATE TABLE public.profiles (user_id uuid, phone text);
CREATE TABLE public.customer_contacts (customer_user_id uuid, phone text);
CREATE TABLE public.whatsapp_consentimentos (customer_user_id uuid, phone_key text);
-- as colunas e os NOT NULL de produção (psql-ro, 2026-12-26)
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text NOT NULL UNIQUE, phone_e164 text,
  contact_name text, customer_user_id uuid, status text NOT NULL DEFAULT 'aberta', legal_hold boolean NOT NULL DEFAULT false);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id), wa_message_id text UNIQUE, direction text NOT NULL,
  type text NOT NULL, body text, media_id text, media_url text, transcript text, wa_timestamp timestamptz,
  created_at timestamptz NOT NULL DEFAULT now());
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
  corpo private.expurgar_conteudo_conversas expurgo_bruto_whatsapp_por_recebimento
  echo "REVOKE ALL ON FUNCTION private.expurgar_conteudo_conversas(integer) FROM PUBLIC;"
} > "$DIR/canal.sql"
sql base -f "$DIR/canal.sql" >/dev/null
S="$(sql base -1 -f "$FUND" 2>&1 || true)"
case "$S" in *POS_AGENTE_FUNDACAO_OK*) ok "A0 a F1.1 real aplica na base";; *) nok "A0 F1.1: $S"; exit 1;; esac

# ── Aplicação ───────────────────────────────────────────────────────────────────────────────────────
FN="private.agente_pedido_triar()"
aplicar() { sql "$1" -1 -f "$2" 2>&1 || true; }   # -1 = transação única, como o db:aplicar
tem() { case "$2" in *ERROR*) nok "$1: $2";; *"$3"*) ok "$1";; *) nok "$1 sem marcador: $2";; esac; }
clona base real
tem "A1 migration aplica (marcador da POS)" "$(aplicar real "$TRI")" POS_AGENTE_TRIAGEM_OK
[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: a migration nao aplicou"; exit 1; }
tem "A2 re-aplicacao idempotente" "$(aplicar real "$TRI")" POS_AGENTE_TRIAGEM_OK
eq "A3 um job, por minuto, ativo, chamando a funcao" \
   "$(sql real -c "SELECT string_agg(concat_ws('|', jobname, schedule, command, active::text), ';') FROM cron.job")" \
   "agente-pedido-triagem|* * * * *|SELECT private.agente_pedido_triar()|true"
eq "A4 EXECUTE so do dono nas funcoes novas" \
   "$(sql real -c "SELECT count(*) || '|' || count(*) FILTER (WHERE has_function_privilege('public', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('service_role', p.oid, 'EXECUTE')) FROM pg_proc p WHERE p.oid IN ('$FN'::regprocedure, 'private.agente_pedido_dia_util_seguinte(date)'::regprocedure, 'private.agente_pedido_desistir(uuid,text,text,timestamptz)'::regprocedure)")" "3|0"
eq "A5 continua dormente e sem destino algum" \
   "$(sql real -c "SELECT (SELECT ativo FROM public.agente_pedido_config) || '|' || (SELECT count(*) FROM public.agente_pedido_mensagem_destino)")" "false|0"
S="$(sql postgres -c "CREATE DATABASE sem_f11" >/dev/null; sql sem_f11 -c "CREATE SCHEMA private" >/dev/null; aplicar sem_f11 "$TRI")"
case "$S" in *PRE_AGENTE_TRIAGEM_FALHOU*) ok "A6 sem a F1.1 a PRE aborta";; *) nok "A6 $S";; esac
clona base com_grant; clona base com_acl
sql com_grant -c "ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role" >/dev/null
sql com_acl -c "CREATE ROLE papel_extra" -c "ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT EXECUTE ON FUNCTIONS TO papel_extra" >/dev/null
S="$(aplicar com_acl "$TRI" || true)"
case "$S" in *"do dono executa private.agente_pedido"*) ok "A8 EXECUTE para um papel fora da lista derruba a POS";; *) nok "A8 $S";; esac
tem "A7 privilegio padrao do Supabase nao abre o EXECUTE" "$(aplicar com_grant "$TRI")" POS_AGENTE_TRIAGEM_OK
# a view aceita o SELECT do papel de diagnóstico (A1 já aplica com ele) e mais nada: nem outro papel, nem escrita dele
clona base view_papel; clona base view_escrita
sql view_papel -c "ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT SELECT ON TABLES TO papel_extra" >/dev/null
sql view_escrita -c "ALTER DEFAULT PRIVILEGES IN SCHEMA private GRANT UPDATE ON TABLES TO claude_ro" >/dev/null
for d in view_papel view_escrita; do S="$(aplicar "$d" "$TRI")"
  case "$S" in *"a view das pendentes"*) ok "A9 $d derruba a POS";; *) nok "A9 $d: $S";; esac; done

# ── Casos com relógio controlado ────────────────────────────────────────────────────────────────────
cat > "$DIR/apoio.sql" <<'SQL'
CREATE SCHEMA t;
CREATE TABLE t.res (n int GENERATED ALWAYS AS IDENTITY, caso text, passou boolean, veio text, esperado text);
CREATE TABLE t.acum (tipo text, n bigint);
CREATE FUNCTION t.eq(p_caso text, p_veio text, p_esperado text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.res (caso, passou, veio, esperado) VALUES (p_caso, p_veio IS NOT DISTINCT FROM p_esperado, p_veio, p_esperado) $$;
CREATE FUNCTION t.b() RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT timestamptz '2027-03-10 15:00:00-03' $$;  -- quarta
-- a configuração, sem os gatilhos (que carimbam com o relógio de verdade)
CREATE FUNCTION t.cfg(p_ativo boolean, p_ligado timestamptz, p_desligado timestamptz DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('session_replication_role', 'replica', true);
  DELETE FROM public.agente_pedido_config;
  INSERT INTO public.agente_pedido_config (ativo, telefone_da_conta, ligado_em, desligado_em, updated_at)
  VALUES (p_ativo, '37999990001', p_ligado, p_desligado, t.b());
  TRUNCATE public.agente_pedido_config_historico;
  INSERT INTO public.agente_pedido_config_historico (ativo, em)
  SELECT * FROM (VALUES (true, p_ligado), (false, p_desligado)) v(a, em) WHERE em IS NOT NULL;
  PERFORM set_config('session_replication_role', 'origin', true);
END $$;
CREATE FUNCTION t.zera() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO t.acum SELECT tipo, count(*) FROM public.agente_pedido_evento GROUP BY tipo;
  TRUNCATE public.whatsapp_messages, public.whatsapp_conversations, public.agente_pedido_mensagem_destino, public.agente_pedido_linha,
    public.agente_pedido_evento, public.agente_pedido_rascunho, public.agente_pedido_entrada, public.agente_pedido_telefone_interno,
    public.profiles, public.whatsapp_conversa_vinculos;
  PERFORM t.cfg(true, t.b() - interval '30 days');
END $$;
-- mensagem n, de p_fone, criada em p_chegou; horário de origem = p_chegou - p_atraso (nulo = sem horário)
CREATE FUNCTION t.msg(p_n int, p_fone text, p_chegou timestamptz, p_atraso interval DEFAULT '2 seconds', p_dir text DEFAULT 'in') RETURNS void
LANGUAGE sql AS $$
  INSERT INTO public.whatsapp_conversations (phone_key, contact_name) VALUES (p_fone, 'Contato ' || p_fone) ON CONFLICT DO NOTHING;
  INSERT INTO public.whatsapp_messages (id, conversation_id, direction, type, body, wa_timestamp, created_at)
  SELECT lpad(p_n::text, 32, '0')::uuid, c.id, p_dir, 'text', 'texto', p_chegou - p_atraso, p_chegou
    FROM public.whatsapp_conversations c WHERE c.phone_key = p_fone $$;
CREATE FUNCTION t.roda(p_agora timestamptz) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN PERFORM set_config('test.agora', p_agora::text, false); RETURN private.agente_pedido_triar(); END $$;
-- estado|resultado|motivo|v<versao>|s<seq>|t<tentativas>, na ordem de abertura
CREATE FUNCTION t.ent() RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(concat_ws('|', estado, COALESCE(resultado, '-'), COALESCE(motivo, '-'), 'v' || versao, 's' || mensagens_seq,
         't' || tentativas), ' ; ' ORDER BY primeira_mensagem_em, telefone_chave), 'nenhuma') FROM public.agente_pedido_entrada $$;
CREATE FUNCTION t.dest() RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(ltrim(replace(m.id::text, '-', ''), '0') || ':' || COALESCE(d.destino, 'sem'), ' ' ORDER BY m.id), 'nenhuma')
    FROM public.whatsapp_messages m LEFT JOIN public.agente_pedido_mensagem_destino d ON d.message_id = m.id $$;
CREATE FUNCTION t.ev() RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(concat_ws('', tipo, '(', COALESCE(de, '-'), '>', COALESCE(para, '-'), ')'), ' ' ORDER BY id), 'nenhum')
    FROM public.agente_pedido_evento WHERE ator = 'triagem' $$;
CREATE FUNCTION t.lendo(p_lease timestamptz) RETURNS void LANGUAGE sql AS $$
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = gen_random_uuid(), lease_ate = p_lease WHERE estado = 'coletando' $$;
-- o que a RPC da F1.6 fará ao gravar uma leitura
CREATE FUNCTION t.lida(p_resultado text, p_em timestamptz) RETURNS void LANGUAGE sql AS $$
  UPDATE public.agente_pedido_entrada SET estado = 'processada', resultado = p_resultado, motivo = NULL, versao = versao + 1, tentativas = 0,
         rodada_desde = NULL, run_id = NULL, lease_ate = NULL, processada_em = p_em WHERE estado <> 'fechada' $$;
-- rascunho pendente com uma linha, da versão 1
CREATE FUNCTION t.rascunho() RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.omie_products VALUES ('b1000000-0000-0000-0000-000000000001', 'oben') ON CONFLICT DO NOTHING;
  INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao)
  SELECT 'a1000000-0000-0000-0000-000000000001', id, 'oben', 'pendente', 1 FROM public.agente_pedido_entrada;
  INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, product_id, quantidade)
  SELECT id, 'a1000000-0000-0000-0000-000000000001', 1, 1, 'produto', 'b1000000-0000-0000-0000-000000000001', 5 FROM public.agente_pedido_entrada $$;
CREATE FUNCTION t.ras() RETURNS text LANGUAGE sql AS $$
  SELECT (SELECT string_agg(estado || '|v' || versao, ' ') FROM public.agente_pedido_rascunho) || '|' ||
         (SELECT string_agg('q' || quantidade, ' ') FROM public.agente_pedido_linha) $$;
SQL

cat > "$DIR/casos.sql" <<'SQL'
CREATE FUNCTION t.c_t1() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37999990001', b); PERFORM t.msg(2, '3799990001', b); PERFORM t.roda(b);
  PERFORM t.eq('T1', t.dest() || ' ' || t.ent() || ' ' || t.ev(), '1:eco 2:eco nenhuma mensagem_eco(->eco) mensagem_eco(->eco)');
END $$;
CREATE FUNCTION t.c_t2() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  INSERT INTO public.agente_pedido_telefone_interno (telefone_chave, papel, nome) VALUES ('37988880001', 'confirmador', 'A'), ('3788880002', 'equipe', 'B');
  PERFORM t.msg(1, '37988880001', b); PERFORM t.msg(2, '3788880001', b); PERFORM t.msg(3, '37988880002', b); PERFORM t.roda(b);
  PERFORM t.eq('T2', split_part(t.dest(), ' ', 1) || ' ' || t.ent(), '1:interno nenhuma');
  PERFORM t.eq('T2b', t.dest() || ' ' || t.ent(), '1:interno 2:interno 3:interno nenhuma');
  PERFORM t.eq('T2c', (SELECT count(DISTINCT message_id) || '|' || count(entrada_id) FROM public.agente_pedido_evento WHERE tipo = 'mensagem_interno'), '3|0');
END $$;
CREATE FUNCTION t.c_t3() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b, '721 minutes'); PERFORM t.roda(b);
  PERFORM t.eq('T3', t.ent() || ' ' || t.dest() || ' ' || t.ev(), 'fechada|antiga|-|v0|s1|t0 1:entrada entrada_antiga(->fechada)');
  PERFORM t.msg(2, '37988880001', b + interval '1 hour', '800 minutes'); PERFORM t.msg(3, '3788880001', b + interval '2 hours', '800 minutes');
  PERFORM t.roda(b + interval '3 hours');
  PERFORM t.eq('T3c', t.ent(), 'fechada|antiga|-|v0|s3|t0');
  PERFORM t.zera();
  PERFORM t.msg(1, '37988880001', b, '719 minutes'); PERFORM t.msg(2, '37988880002', b + interval '1 second', '720 minutes');
  PERFORM t.msg(3, '37988880003', b + interval '2 seconds', '720 minutes 1 second'); PERFORM t.roda(b + interval '2 seconds');
  PERFORM t.eq('T3b', t.ent(), 'coletando|-|-|v0|s1|t0 ; coletando|-|-|v0|s1|t0 ; fechada|antiga|-|v0|s1|t0');
  -- o dia é o de São Paulo: 23:59:59 e 00:00:00 são dias diferentes (em UTC seriam o mesmo)
  PERFORM t.zera();
  PERFORM t.msg(1, '37988880001', '2027-03-10 23:59:59-03', '800 minutes'); PERFORM t.msg(2, '37988880001', '2027-03-11 00:00:00-03', '800 minutes');
  PERFORM t.roda('2027-03-11 00:00:30-03');
  PERFORM t.eq('T3d', t.ent(), 'fechada|antiga|-|v0|s1|t0 ; fechada|antiga|-|v0|s1|t0');
  -- a antiga não entra na entrada aberta, nem a aberta deixa de receber a nova
  PERFORM t.zera();
  PERFORM t.msg(1, '37988880001', b); PERFORM t.msg(2, '37988880001', b + interval '1 second', '800 minutes');
  PERFORM t.msg(3, '37988880001', b + interval '2 seconds'); PERFORM t.roda(b + interval '3 seconds');
  PERFORM t.eq('T3e', t.ent(), 'coletando|-|-|v0|s2|t0 ; fechada|antiga|-|v0|s1|t0');
END $$;
CREATE FUNCTION t.c_t4() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b, NULL); PERFORM t.roda(b);
  PERFORM t.eq('T4', t.ent(), 'fechada|antiga|-|v0|s1|t0');
END $$;
CREATE FUNCTION t.c_t5() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b, '-4 seconds'); PERFORM t.msg(2, '37988880002', b + interval '1 second', '-5 minutes');
  PERFORM t.msg(3, '37988880003', b + interval '2 seconds', '-5 minutes -1 second'); PERFORM t.roda(b + interval '2 seconds');
  PERFORM t.eq('T5', t.ent(), 'coletando|-|-|v0|s1|t0 ; coletando|-|-|v0|s1|t0 ; fechada|antiga|-|v0|s1|t0');
END $$;
CREATE FUNCTION t.c_t6() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); r jsonb; BEGIN
  PERFORM t.msg(1, '37988880001', b); r := t.roda(b + interval '5 seconds');
  PERFORM t.eq('T6r', r::text, '{"fechadas": 0, "expirados": 0, "destinadas": 1, "entradas_abertas": 1, "leases_devolvidos": 0}'::jsonb::text);
  PERFORM t.msg(2, '37988880001', b + interval '1 minute'); r := t.roda(b + interval '61 seconds');
  PERFORM t.eq('T6', t.ent() || ' ' || t.ev(), 'coletando|-|-|v0|s2|t0 entrada_aberta(->coletando) mensagem_anexada(coletando>coletando)');
  PERFORM t.msg(3, '3788880001', b + interval '2 minutes'); PERFORM t.roda(b + interval '121 seconds');
  PERFORM t.eq('T6b', t.ent() || ' ' || t.dest(), 'coletando|-|-|v0|s3|t0 1:entrada 2:entrada 3:entrada');
  PERFORM t.eq('T6c', (SELECT concat_ws('|', telefone_chave, primeira_mensagem_em = b, rodada_desde = b, ultima_mensagem_em = b + interval '2 minutes')
                         FROM public.agente_pedido_entrada), '3788880001|t|t|t');
  r := t.roda(b + interval '122 seconds');
  PERFORM t.eq('T6d', (r->>'destinadas') || ' ' || t.ent(), '0 coletando|-|-|v0|s3|t0');
  -- mensagem chegando durante a leitura: segue processando, e a contagem sobe para a RPC descartar o resultado
  PERFORM t.lendo(b + interval '10 minutes'); PERFORM t.msg(4, '37988880001', b + interval '3 minutes'); PERFORM t.roda(b + interval '3 minutes');
  PERFORM t.eq('T6e', t.ent() || ' ' || (SELECT run_id IS NOT NULL AND lease_ate = b + interval '10 minutes' FROM public.agente_pedido_entrada),
                      'processando|-|-|v0|s4|t-1 true');
  -- série 6: (37) 6234-0001 pode ser o FIXO de outra pessoa, não o celular (37) 96234-0001 sem o 9
  PERFORM t.zera(); PERFORM t.msg(1, '37962340001', b); PERFORM t.msg(2, '3762340001', b + interval '1 second'); PERFORM t.roda(b + interval '2 seconds');
  PERFORM t.eq('T6f', (SELECT string_agg(telefone_chave || '|s' || mensagens_seq, ' ' ORDER BY primeira_mensagem_em) FROM public.agente_pedido_entrada), '37962340001|s1 3762340001|s1');
END $$;
-- a que chegou antes e só foi confirmada depois: a primeira mensagem da entrada é ela
CREATE FUNCTION t.c_t6g() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b + interval '1 minute'); PERFORM t.roda(b + interval '1 minute');
  PERFORM t.msg(2, '37988880001', b); PERFORM t.roda(b + interval '2 minutes');
  PERFORM t.eq('T6g', (SELECT concat_ws('|', primeira_mensagem_em = b, rodada_desde = b, ultima_mensagem_em = b + interval '1 minute') FROM public.agente_pedido_entrada), 't|t|t');
END $$;
CREATE FUNCTION t.c_t7() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); r jsonb; BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b);
  PERFORM t.lendo(b + interval '5 minutes'); r := t.roda(b + interval '4 minutes 59 seconds');
  PERFORM t.eq('T7a', (r->>'leases_devolvidos') || ' ' || t.ent(), '0 processando|-|-|v0|s1|t0');
  r := t.roda(b + interval '5 minutes');
  PERFORM t.eq('T7', (r->>'leases_devolvidos') || ' ' || t.ent() || ' ' || (SELECT run_id IS NULL AND lease_ate IS NULL FROM public.agente_pedido_entrada),
                     '1 coletando|-|-|v0|s1|t1 true');
  PERFORM t.lendo(b + interval '6 minutes'); PERFORM t.roda(b + interval '6 minutes');
  PERFORM t.lendo(b + interval '7 minutes'); PERFORM t.roda(b + interval '7 minutes');
  PERFORM t.eq('T7c', t.ent() || ' ' || t.ev(), 'processada|nao_lida|tentativas_esgotadas|v0|s1|t3 entrada_aberta(->coletando) lease_vencido(processando>coletando) lease_vencido(processando>coletando) lease_vencido(processando>coletando) nao_lida(coletando>processada)');
  -- T8, na de tentativas esgotadas: mensagem nova dá outra chance, com prazo contado de novo
  PERFORM t.msg(2, '37988880001', b + interval '8 minutes'); PERFORM t.roda(b + interval '8 minutes');
  PERFORM t.eq('T8a', t.ent() || ' ' || (SELECT rodada_desde = b + interval '8 minutes' FROM public.agente_pedido_entrada),
                      'coletando|nao_lida|tentativas_esgotadas|v0|s2|t0 true');
  -- a mensagem que espera na mesma rodada do terceiro lease vencido também ganha as três tentativas
  PERFORM t.lendo(b + interval '9 minutes'); UPDATE public.agente_pedido_entrada SET tentativas = 2;
  PERFORM t.msg(3, '37988880001', b + interval '9 minutes'); PERFORM t.roda(b + interval '9 minutes');
  PERFORM t.eq('T7d', t.ent(), 'coletando|nao_lida|tentativas_esgotadas|v0|s3|t0');
END $$;
-- a mensagem que chega durante a terceira leitura não herda as tentativas que não a incluíram
CREATE FUNCTION t.c_t7e() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); UPDATE public.agente_pedido_entrada SET tentativas = 2;
  PERFORM t.lendo(b + interval '5 minutes'); PERFORM t.msg(2, '37988880001', b + interval '4 minutes'); PERFORM t.roda(b + interval '4 minutes');
  PERFORM t.roda(b + interval '5 minutes');
  PERFORM t.eq('T7e', t.ent(), 'coletando|-|-|v0|s2|t0');
END $$;
CREATE FUNCTION t.c_t7b() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b);
  PERFORM t.roda(b + interval '119 minutes'); PERFORM t.roda(b + interval '120 minutes');
  PERFORM t.eq('T7b1', t.ent(), 'coletando|-|-|v0|s1|t0');
  -- já em silêncio há mais de 30 min: vence e fecha na mesma rodada, com o resultado à vista na fila
  PERFORM t.roda(b + interval '121 minutes');
  PERFORM t.eq('T7b', t.ent() || ' ' || t.ev(), 'fechada|nao_lida|sem_leitura_no_prazo|v0|s1|t0 entrada_aberta(->coletando) nao_lida(coletando>processada) entrada_fechada(processada>fechada)');
  -- quem escreve a cada 2 minutos não escapa do prazo
  PERFORM t.zera();
  FOR i IN 0..60 LOOP
    PERFORM t.msg(i + 1, '37988880001', b + i * interval '2 minutes'); PERFORM t.roda(b + i * interval '2 minutes');
  END LOOP;
  PERFORM t.eq('T7b2', t.ent(), 'coletando|-|-|v0|s61|t0');
  PERFORM t.roda(b + interval '120 minutes 1 second');
  PERFORM t.eq('T7b3', t.ent(), 'processada|nao_lida|sem_leitura_no_prazo|v0|s61|t0');
  -- depois de vencido, a mensagem nova abre outra rodada: não vence de novo na hora
  PERFORM t.msg(62, '37988880001', b + interval '122 minutes'); PERFORM t.roda(b + interval '122 minutes'); PERFORM t.roda(b + interval '123 minutes');
  PERFORM t.eq('T7b4', t.ent(), 'coletando|nao_lida|sem_leitura_no_prazo|v0|s62|t0');
END $$;
CREATE FUNCTION t.c_t8() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); PERFORM t.lida('nao_pedido', b + interval '4 minutes');
  PERFORM t.msg(2, '37988880001', b + interval '10 minutes'); PERFORM t.roda(b + interval '10 minutes');
  PERFORM t.eq('T8', t.ent() || ' ' || t.ev() || ' ' || (SELECT rodada_desde = b + interval '10 minutes' FROM public.agente_pedido_entrada),
                     'coletando|nao_pedido|-|v1|s2|t0 entrada_aberta(->coletando) entrada_reaberta(processada>coletando) true');
END $$;
-- T8b: falha depois de uma leitura boa mantém resultado, linhas e rascunho; grava motivo e releitura_falhou
CREATE FUNCTION t.reaberta() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.zera(); PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); PERFORM t.lida('pedido', b + interval '4 minutes'); PERFORM t.rascunho();
  PERFORM t.msg(2, '37988880001', b + interval '10 minutes'); PERFORM t.roda(b + interval '10 minutes');
END $$;
CREATE FUNCTION t.c_t8b() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.reaberta(); PERFORM t.msg(3, '37988880001', b + interval '129 minutes'); PERFORM t.roda(b + interval '131 minutes');
  PERFORM t.eq('T8b1', t.ent() || ' ' || t.ras() || ' ' || split_part(t.ev(), ' ', 4), 'processada|pedido|sem_leitura_no_prazo|v1|s3|t0 pendente|v1|q5 releitura_falhou(coletando>processada)');
  PERFORM t.reaberta(); UPDATE public.agente_pedido_entrada SET tentativas = 2; PERFORM t.lendo(b + interval '11 minutes'); PERFORM t.roda(b + interval '11 minutes');
  PERFORM t.eq('T8b2', t.ent() || ' ' || t.ras() || ' ' || split_part(t.ev(), ' ', 4), 'processada|pedido|tentativas_esgotadas|v1|s2|t3 pendente|v1|q5 releitura_falhou(coletando>processada)');
  PERFORM t.reaberta(); PERFORM t.cfg(false, b - interval '1 day', b + interval '11 minutes'); PERFORM t.roda(b + interval '42 minutes');
  PERFORM t.eq('T8b3', t.ent() || ' ' || t.ras() || ' ' || split_part(t.ev(), ' ', 3), 'fechada|pedido|agente_desligado|v1|s2|t0 pendente|v1|q5 releitura_falhou(coletando>fechada)');
  PERFORM t.eq('T8b4', (SELECT detalhe::text FROM public.agente_pedido_evento WHERE tipo = 'releitura_falhou'), '{"motivo": "agente_desligado"}');
END $$;
CREATE FUNCTION t.c_t9() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); r jsonb; BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); PERFORM t.lida('nao_pedido', b + interval '4 minutes');
  PERFORM t.roda(b + interval '29 minutes'); PERFORM t.roda(b + interval '29 minutes 59 seconds');
  PERFORM t.eq('T9a', t.ent(), 'processada|nao_pedido|-|v1|s1|t0');
  r := t.roda(b + interval '30 minutes');
  PERFORM t.eq('T9', (r->>'fechadas') || ' ' || t.ent() || ' ' || t.ev() || ' ' || (SELECT fechada_em = b + interval '30 minutes' FROM public.agente_pedido_entrada),
                     '1 fechada|nao_pedido|-|v1|s1|t0 entrada_aberta(->coletando) entrada_fechada(processada>fechada) true');
  -- fechada não reabre: a mensagem seguinte abre outra
  PERFORM t.msg(2, '37988880001', b + interval '31 minutes'); PERFORM t.roda(b + interval '31 minutes');
  PERFORM t.eq('T9b', t.ent(), 'fechada|nao_pedido|-|v1|s1|t0 ; coletando|-|-|v0|s1|t0');
  -- silêncio não fecha quem ainda não foi lido
  PERFORM t.roda(b + interval '90 minutes');
  PERFORM t.eq('T9c', t.ent(), 'fechada|nao_pedido|-|v1|s1|t0 ; coletando|-|-|v0|s1|t0');
END $$;
-- a mensagem que ficou fora do lote segura o fechamento da entrada dela
CREATE FUNCTION t.c_t9d() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); PERFORM t.lida('nao_pedido', b + interval '4 minutes');
  PERFORM t.msg(2, '37999990001', b + interval '28 minutes');  -- 1000 do próprio número da conta enchem o lote
  INSERT INTO public.whatsapp_messages (conversation_id, direction, type, wa_timestamp, created_at)
  SELECT c.id, 'in', 'text', b, b + interval '28 minutes' FROM public.whatsapp_conversations c, generate_series(1, 999) g WHERE c.phone_key = '37999990001';
  PERFORM t.msg(3, '3788880001', b + interval '29 minutes'); PERFORM t.roda(b + interval '30 minutes');
  PERFORM t.eq('T9d', t.ent(), 'processada|nao_pedido|-|v1|s1|t0');
  PERFORM t.roda(b + interval '31 minutes');
  PERFORM t.eq('T9e', t.ent(), 'coletando|nao_pedido|-|v1|s2|t0');
END $$;
CREATE FUNCTION t.c_t10() RETURNS void LANGUAGE plpgsql AS $$ DECLARE s timestamptz := '2027-03-12 22:00:00-03'; r jsonb; BEGIN
  PERFORM t.eq('T10d', (SELECT string_agg(to_char(private.agente_pedido_dia_util_seguinte(date '2027-03-08' + g), 'MM-DD'), ' ' ORDER BY g) FROM generate_series(0, 6) g),
                       '03-09 03-10 03-11 03-12 03-15 03-15 03-15');
  -- fechada na sexta: expira no fim da segunda
  PERFORM t.msg(1, '37988880001', s - interval '30 minutes'); PERFORM t.roda(s - interval '30 minutes'); PERFORM t.lida('pedido', s - interval '25 minutes');
  PERFORM t.rascunho(); PERFORM t.roda(s); PERFORM t.roda('2027-03-15 23:59:59-03');
  PERFORM t.eq('T10a', t.ras(), 'pendente|v1|q5');
  r := t.roda('2027-03-16 00:00:00-03');
  PERFORM t.eq('T10', (r->>'expirados') || ' ' || t.ras() || ' ' || split_part(t.ev(), ' ', 3) || ' ' ||
                      (SELECT rascunho_id IS NOT NULL FROM public.agente_pedido_evento WHERE tipo = 'rascunho_expirado'), '1 expirado|v1|q5 rascunho_expirado(pendente>expirado) true');
  -- fechada na quarta às 22h (quinta em UTC): expira no fim da quinta; pelo dia de UTC só expiraria na sexta (T10e)
  PERFORM t.zera(); s := '2027-03-10 22:00:00-03';
  PERFORM t.msg(1, '37988880001', s - interval '30 minutes'); PERFORM t.roda(s - interval '30 minutes'); PERFORM t.lida('pedido', s - interval '25 minutes');
  PERFORM t.rascunho(); PERFORM t.roda(s); PERFORM t.roda('2027-03-11 23:59:59-03'); PERFORM t.eq('T10b', t.ras(), 'pendente|v1|q5');
  UPDATE public.agente_pedido_rascunho SET estado = 'retirado'; PERFORM t.roda('2027-03-12 00:00:00-03'); PERFORM t.eq('T10c', t.ras(), 'retirado|v1|q5');
  -- o prazo do rascunho corre também com o agente desligado
  UPDATE public.agente_pedido_rascunho SET estado = 'pendente'; PERFORM t.cfg(false, s - interval '1 day', s); PERFORM t.roda('2027-03-12 00:00:00-03');
  PERFORM t.eq('T10e', t.ras(), 'expirado|v1|q5');
END $$;
CREATE FUNCTION t.c_t11() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.cfg(true, b); PERFORM t.msg(1, '37988880001', b - interval '1 second'); PERFORM t.msg(2, '37988880002', b);
  PERFORM t.roda(b + interval '1 minute'); PERFORM t.roda(b + interval '2 minutes');
  PERFORM t.eq('T11', t.dest(), '1:sem 2:entrada');
  PERFORM t.zera(); PERFORM t.msg(1, '37988880001', b, '2 seconds', 'out'); PERFORM t.roda(b);
  PERFORM t.eq('T11b', t.dest() || ' ' || t.ent(), '1:sem nenhuma');
END $$;
-- desligar e religar no meio do minuto: a do período ligado recebe destino, a do desligado nunca
CREATE FUNCTION t.c_t11c() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.msg(2, '37988880002', b + interval '20 seconds'); PERFORM t.msg(3, '37988880003', b + interval '40 seconds');
  PERFORM t.cfg(true, b + interval '30 seconds');
  INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (true, b - interval '1 day'), (false, b + interval '10 seconds');
  PERFORM t.roda(b + interval '1 minute');
  PERFORM t.eq('T11c', t.dest(), '1:entrada 2:sem 3:entrada');
  -- desligado sem religar: a pendente do período ligado também não some, e fecha como não lida
  PERFORM t.zera(); PERFORM t.msg(1, '37988880001', b); PERFORM t.msg(2, '37988880002', b + interval '20 seconds');
  PERFORM t.cfg(false, b - interval '1 day', b + interval '10 seconds'); PERFORM t.roda(b + interval '1 minute');
  PERFORM t.eq('T11d', t.dest() || ' ' || t.ent(), '1:entrada 2:sem coletando|-|-|v0|s1|t0');
  PERFORM t.roda(b + interval '31 minutes'); PERFORM t.eq('T11e', t.ent(), 'fechada|nao_lida|agente_desligado|v0|s1|t0');
END $$;
CREATE FUNCTION t.c_t12() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); r jsonb; BEGIN
  PERFORM t.msg(1, '37988880001', b); PERFORM t.msg(2, '37988880002', b + interval '1 second'); PERFORM t.roda(b + interval '1 second');
  UPDATE public.agente_pedido_entrada SET estado = 'processando', run_id = gen_random_uuid(), lease_ate = b + interval '10 minutes' WHERE telefone_chave = '3788880002';
  PERFORM t.msg(3, '37988880003', b + interval '2 seconds'); PERFORM t.roda(b + interval '2 seconds');
  UPDATE public.agente_pedido_entrada SET estado = 'processada', resultado = 'pedido', versao = 1, rodada_desde = NULL WHERE telefone_chave = '3788880003';
  PERFORM t.cfg(false, b - interval '1 day', b + interval '1 minute');
  PERFORM t.msg(4, '37988880004', b + interval '2 minutes'); r := t.roda(b + interval '31 minutes');
  PERFORM t.eq('T12a', t.dest() || ' ' || t.ent(), '1:entrada 2:entrada 3:entrada 4:sem coletando|-|-|v0|s1|t0 ; processando|-|-|v0|s1|t0 ; processada|pedido|-|v1|s1|t0');
  r := t.roda(b + interval '31 minutes 1 second');
  PERFORM t.eq('T12', (r->>'fechadas') || ' ' || t.dest() || ' ' || t.ent() || ' ' || (SELECT bool_and(run_id IS NULL AND lease_ate IS NULL AND fechada_em IS NOT NULL) FROM public.agente_pedido_entrada),
    '3 1:entrada 2:entrada 3:entrada 4:sem fechada|nao_lida|agente_desligado|v0|s1|t0 ; fechada|nao_lida|agente_desligado|v0|s1|t0 ; fechada|pedido|-|v1|s1|t0 true');
  DELETE FROM public.agente_pedido_config; r := t.roda(b + interval '1 hour');
  PERFORM t.eq('T12c', r::text || t.dest(), '{"fechadas": 0, "expirados": 0, "destinadas": 0, "entradas_abertas": 0, "leases_devolvidos": 0}'::jsonb::text || '1:entrada 2:entrada 3:entrada 4:sem');
  -- configuração recriada desligada (desligado_em nulo): a entrada aberta não fica presa
  PERFORM t.zera(); PERFORM t.msg(1, '37988880001', b); PERFORM t.roda(b); PERFORM t.cfg(false, NULL, NULL);
  PERFORM t.roda(b + interval '30 minutes 1 second');
  PERFORM t.eq('T12d', t.ent(), 'fechada|nao_lida|agente_desligado|v0|s1|t0');
END $$;
CREATE FUNCTION t.c_tc() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b();
  c1 uuid := 'c1000000-0000-0000-0000-000000000001'; c2 uuid := 'c2000000-0000-0000-0000-000000000002'; BEGIN
  INSERT INTO public.profiles VALUES (c1, '(37) 98888-0001'), (c1, '(37) 98888-0002'), (c2, '(37) 98888-0002');
  PERFORM t.msg(1, '3788880001', b); PERFORM t.msg(2, '37988880002', b + interval '1 second');
  PERFORM t.msg(3, '37988880003', b + interval '2 seconds'); PERFORM t.msg(4, '+33123456789', b + interval '3 seconds');
  UPDATE public.whatsapp_conversations SET customer_user_id = c2 WHERE phone_key = '37988880002';
  INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, para, candidatos, escolhido_por, escolhido_em)
  SELECT id, c2, ARRAY[c1, c2], c1, b - interval '2 days' FROM public.whatsapp_conversations WHERE phone_key = '37988880002';
  PERFORM t.roda(b + interval '4 seconds');
  PERFORM t.eq('TC', (SELECT string_agg(concat_ws('|', telefone_chave, CASE cliente_user_id WHEN c1 THEN 'c1' WHEN c2 THEN 'c2' ELSE '-' END, COALESCE(cliente_origem, '-'), cliente_escolhido_em = b - interval '2 days', contato_nome), ' ; ' ORDER BY primeira_mensagem_em)
                        FROM public.agente_pedido_entrada),
    '3788880001|c1|titular_unico|Contato 3788880001 ; 3788880002|c2|escolha_equipe|t|Contato 37988880002 ; 3788880003|-|-|Contato 37988880003 ; +33123456789|-|-|Contato +33123456789');
END $$;
CREATE FUNCTION t.c_tl() RETURNS void LANGUAGE plpgsql AS $$ DECLARE b timestamptz := t.b(); r1 jsonb; r2 jsonb; BEGIN
  PERFORM t.msg(0, '37988880001', b);
  INSERT INTO public.whatsapp_messages (conversation_id, direction, type, wa_timestamp, created_at)
  SELECT c.id, 'in', 'text', b, b + g * interval '1 millisecond' FROM public.whatsapp_conversations c, generate_series(1, 1000) g;
  r1 := t.roda(b + interval '2 seconds'); r2 := t.roda(b + interval '3 seconds');
  PERFORM t.eq('TL', (r1->>'destinadas') || '+' || (r2->>'destinadas') || ' ' || t.ent(), '1000+1 coletando|-|-|v0|s1001|t0');
END $$;

DO $$ DECLARE f text; BEGIN
  FOR f IN SELECT proname FROM pg_proc WHERE pronamespace = 't'::regnamespace AND proname LIKE 'c\_%' ORDER BY proname COLLATE "C" LOOP
    PERFORM t.zera();
    BEGIN EXECUTE format('SELECT t.%I()', f);
    EXCEPTION WHEN OTHERS THEN PERFORM t.eq(f || '!', SQLSTATE || ' ' || SQLERRM, 'sem excecao'); END;
  END LOOP;
  PERFORM t.zera();
  PERFORM t.eq('T15', (SELECT string_agg(tipo || '=' || n, ' ' ORDER BY tipo COLLATE "C") || ' total=' || sum(n) FROM (SELECT tipo, sum(n) AS n FROM t.acum GROUP BY tipo) x),
    'entrada_aberta=35 entrada_antiga=7 entrada_fechada=5 entrada_reaberta=8 lease_vencido=6 mensagem_anexada=1069 mensagem_eco=1002 mensagem_interno=3 nao_lida=8 rascunho_expirado=2 releitura_falhou=3 total=2148');
END $$;
SELECT CASE WHEN passou THEN 'PASS ' || caso ELSE 'FAIL ' || caso || ' - esperado [' || COALESCE(esperado, 'NULL') || '], veio [' || COALESCE(veio, 'NULL') || ']' END FROM t.res ORDER BY n;
SQL

RELOGIO="current_setting('test.agora')::timestamptz"
clona real casos
eq "R0 a funcao le o relogio uma unica vez" "$(sql casos -c "SELECT regexp_count(prosrc, 'clock_timestamp\(\)') || '|' || regexp_count(prosrc, '(now|statement_timestamp|transaction_timestamp)\(\)|CURRENT_') FROM pg_proc WHERE oid = '$FN'::regprocedure")" "1|0"
sql casos -f "$DIR/apoio.sql" >/dev/null
sql casos -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$FN'::regprocedure), 'clock_timestamp()', \$q\$$RELOGIO\$q\$); END \$x\$" >/dev/null

casos() { PGTZ="${2:-UTC}" sql "$1" -f "$DIR/casos.sql" 2>&1 || echo "FAIL casos_nao_terminaram"; }
ESPERADOS=59
for FUSO in UTC America/Sao_Paulo Asia/Tokyo; do
  B="c_$(printf '%s' "$FUSO" | tr 'A-Z/' 'a-z_')"; clona casos "$B"
  casos "$B" "$FUSO" > "$DIR/$B.log"
  N="$(grep -c '^PASS ' "$DIR/$B.log" || true)"
  if [ "$N" = "$ESPERADOS" ] && ! grep -qv '^PASS ' "$DIR/$B.log"; then
    ok "CASOS sob TZ=$FUSO: $N de $ESPERADOS"; [ "$FUSO" = UTC ] && sed 's/^/  /' "$DIR/$B.log"
  else nok "CASOS sob TZ=$FUSO: $N de $ESPERADOS"; grep -v '^PASS ' "$DIR/$B.log" || true; fi
done

# ── T13: duas sessões ao mesmo tempo, com o corpo da migration (relógio de verdade) ─────────────────
# A segura a transação até ver a B esperando uma trava (ou 20 s); depois confirma. Imprime o que a B viu.
corrida() {
  sql "$1" >/dev/null <<'SQL'
UPDATE public.agente_pedido_config SET telefone_da_conta = '37999990001', ativo = true;
INSERT INTO public.whatsapp_conversations (id, phone_key) VALUES ('d1000000-0000-0000-0000-000000000001', '37988880001');
INSERT INTO public.whatsapp_messages (conversation_id, direction, type, wa_timestamp) SELECT 'd1000000-0000-0000-0000-000000000001', 'in', 'text', now() FROM generate_series(1, 3);
SQL
  sql "$1" > "$DIR/a.log" 2>&1 <<SQL &
BEGIN;
SELECT 'A=' || ($FN->>'destinadas');
SELECT pg_advisory_lock(77);
DO \$x\$ BEGIN
  FOR i IN 1..400 LOOP
    PERFORM pg_stat_clear_snapshot();
    IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND application_name = 'sessao_b' AND wait_event_type = 'Lock') THEN RAISE NOTICE 'B_ESPEROU'; RETURN; END IF;
    PERFORM pg_sleep(0.05);
  END LOOP;
END \$x\$;
COMMIT;
SQL
  local pa=$!
  # B só começa depois de A ter triado (a trava 77 é tomada em seguida)
  PGAPPNAME=sessao_b sql "$1" > "$DIR/b.log" 2>&1 <<SQL || true
\\set VERBOSITY sqlstate
DO \$x\$ BEGIN FOR i IN 1..400 LOOP EXIT WHEN EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = 77 AND granted); PERFORM pg_sleep(0.05); END LOOP; END \$x\$;
SELECT 'B=' || ($FN->>'destinadas');
SQL
  wait "$pa" || true
  echo "$(grep -oE 'A=[0-9]+|B_ESPEROU' "$DIR/a.log" | tr '\n' ' ')$(grep -oE 'B=[0-9]+|23505' "$DIR/b.log" | head -1) $(sql "$1" -c "SELECT (SELECT count(*) FROM public.agente_pedido_mensagem_destino) || '|' || (SELECT count(*) FROM public.agente_pedido_entrada)")"
}
VERDE_T13="A=3 B_ESPEROU B=0 3|1"
clona real t13
eq "T13 duas triagens juntas: a segunda espera, nada em dobro" "$(corrida t13)" "$VERDE_T13"

# ── T14: sessão limpa, como o pg_cron (sem GUC de usuário), por um dono que NÃO é superusuário ──────
clona real t14
sql t14 >/dev/null <<'SQL'
CREATE ROLE dono LOGIN;
GRANT USAGE ON SCHEMA public, private, auth TO dono;
DO $x$ DECLARE r record; BEGIN
  FOR r IN SELECT c.oid::regclass AS t FROM pg_class c WHERE c.relkind = 'r' AND c.relnamespace = 'public'::regnamespace LOOP EXECUTE format('ALTER TABLE %s OWNER TO dono', r.t); END LOOP;
  FOR r IN SELECT p.oid::regprocedure AS f FROM pg_proc p WHERE p.pronamespace IN ('public'::regnamespace, 'private'::regnamespace) LOOP EXECUTE format('ALTER FUNCTION %s OWNER TO dono', r.f); END LOOP;
  ALTER VIEW private.agente_pedido_mensagem_pendente OWNER TO dono;
END $x$;
UPDATE public.agente_pedido_config SET telefone_da_conta = '37999990001', ativo = true;
INSERT INTO public.profiles VALUES ('c1000000-0000-0000-0000-000000000001', '(37) 98888-0001');
INSERT INTO public.whatsapp_conversations (phone_key) VALUES ('37988880001'), ('37988880002');
INSERT INTO public.whatsapp_messages (conversation_id, direction, type, wa_timestamp) SELECT id, 'in', 'text', now() FROM public.whatsapp_conversations;
SQL
CMD="$(sql t14 -c "SELECT command FROM cron.job WHERE jobname = 'agente-pedido-triagem'")"
R="$("$PGBIN/psql" -X -h "$DIR" -p "$PORT" -U dono -d t14 -v ON_ERROR_STOP=1 -qAt -c "$CMD" 2>&1 || true)"
eq "T14 o comando do cron roda em sessao limpa, sem superusuario" "$R|$(sql t14 -c "SELECT string_agg(COALESCE(cliente_origem, '-'), ',' ORDER BY telefone_chave) FROM public.agente_pedido_entrada")" \
   '{"fechadas": 0, "expirados": 0, "destinadas": 2, "entradas_abertas": 2, "leases_devolvidos": 0}|titular_unico,-'

# ── T16: conversa travada por outra sessão (a equipe escolhendo o cliente): a triagem não espera, e destina depois ──
# imprime: destinadas com a conversa travada | destinadas depois de solta. Com espera, o lock_timeout devolve 55P03
ocupada() {
  sql "$1" >/dev/null <<'SQL'
UPDATE public.agente_pedido_config SET telefone_da_conta = '37999990001', ativo = true;
INSERT INTO public.whatsapp_conversations (id, phone_key) VALUES ('d1000000-0000-0000-0000-000000000001', '37988880001'), ('d2000000-0000-0000-0000-000000000002', '37988880002');
INSERT INTO public.whatsapp_messages (conversation_id, direction, type, wa_timestamp) SELECT id, 'in', 'text', now() FROM public.whatsapp_conversations;
SQL
  sql "$1" > "$DIR/oc_a.log" 2>&1 <<'SQL' &
BEGIN;
SELECT 1 FROM public.whatsapp_conversations WHERE phone_key = '37988880001' FOR UPDATE;
SELECT pg_advisory_lock(78);
DO $x$ BEGIN FOR i IN 1..400 LOOP EXIT WHEN EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = 79 AND granted); PERFORM pg_sleep(0.05); END LOOP; END $x$;
COMMIT;
SQL
  local pa=$! um dois
  um="$(sql "$1" 2>&1 <<SQL || true
\\set VERBOSITY sqlstate
SET lock_timeout = '2s';
DO \$x\$ BEGIN FOR i IN 1..400 LOOP EXIT WHEN EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND objid = 78 AND granted); PERFORM pg_sleep(0.05); END LOOP; END \$x\$;
SELECT 'D=' || ($FN->>'destinadas');
SQL
)"
  # solta a outra sessão e espera ela terminar antes da segunda rodada
  sql "$1" -c "SELECT pg_advisory_lock(79)" -c "SELECT pg_sleep(0.5)" >/dev/null
  wait "$pa" || true
  dois="$(sql "$1" -c "SELECT 'D=' || ($FN->>'destinadas')" 2>&1 || true)"
  echo "$(printf '%s' "$um" | grep -oE 'D=[0-9]+|55P03' | head -1)|$dois"
}
clona real t16
eq "T16 conversa travada: a triagem segue sem esperar e destina no minuto seguinte" "$(ocupada t16)" "D=1|D=1"

CONTROLE=18
echo "CONTROLE PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -ne "$CONTROLE" ]; then echo "CONTROLE_VERMELHO: falsificacao nao roda"; exit 1; fi

# ── FALSIFICAÇÃO ────────────────────────────────────────────────────────────────────────────────────
# troca <banco> <função> <de> <para>: exatamente uma ocorrência, senão a sabotagem é outra
troca() {
  sql "$1" -v f="$2" -v de="$3" -v para="$4" > "$DIR/troca.log" 2>&1 <<'SQL' || { echo "sabotagem_nao_aplicou: $(head -c 300 "$DIR/troca.log")"; return 1; }
SELECT set_config('s.f', :'f', false), set_config('s.de', :'de', false), set_config('s.para', :'para', false);
DO $x$ DECLARE v boolean := current_setting('s.f') = 'VIEW'; de text := current_setting('s.de'); n int; d text; BEGIN
  IF v THEN d := 'CREATE OR REPLACE VIEW private.agente_pedido_mensagem_pendente WITH (security_invoker = on) AS ' || pg_get_viewdef('private.agente_pedido_mensagem_pendente'::regclass);
  ELSE d := pg_get_functiondef(current_setting('s.f')::regprocedure); END IF;
  n := (length(d) - length(replace(d, de, ''))) / length(de);
  IF n IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'trecho aparece % vezes', n; END IF;
  EXECUTE replace(d, de, current_setting('s.para'));
END $x$;
SQL
}
# sabota <nº> <nome> <casos vermelhos esperados, em ordem> <função> <de> <para>. Escreve o veredito em arquivo: rodam em faixas
sabota() {
  local b="sab_$1" v
  { clona casos "$b"
    if troca "$b" "$4" "$5" "$6"; then
      casos "$b" UTC > "$DIR/$b.log"
      v="$(grep -v '^PASS ' "$DIR/$b.log" | awk '{print $2}' | tr '\n' ' ' | sed 's/ $//' || true)"
      if [ "$v" = "$3" ]; then echo "PASS F$1 $2 -> $3"; else echo "FAIL F$1 $2 - esperado [$3], veio [$v]"; fi
    else echo "FAIL F$1 $2: a sabotagem nao aplicou"; fi
    sql postgres -c "DROP DATABASE $b" >/dev/null; } > "$DIR/veredito_$1" 2>&1
}
DES="private.agente_pedido_desistir(uuid,text,text,timestamptz)"
SP="AT TIME ZONE 'America/Sao_Paulo'"
faixa_1() {
  sabota 01 "sem o ramo eco"                "T1 T9d T9e T15"  "$FN" "WHEN r.phone_key = ANY (v_conta) THEN" "WHEN false THEN"
  sabota 02 "eco so pela chave exata"       "T1 T15"  "$FN" "r.phone_key = ANY (v_conta)" "r.phone_key = v_cfg.telefone_da_conta"
  sabota 03 "interno so pela chave exata"   "T2 T2b T2c T15" "$FN" "i.telefone_chave = ANY (private.whatsapp_consentimento_variantes(r.phone_key))" "i.telefone_chave = r.phone_key"
  sabota 04 "idade com >="                  "T3b T15" "$FN" "r.created_at - r.wa_timestamp > make" "r.created_at - r.wa_timestamp >= make"
  sabota 05 "sem horario tratado como recente" "T4 T15" "$FN" "r.wa_timestamp IS NULL" "false"
  sabota 06 "adiantado com >="              "T5 T15"  "$FN" "> c_adiantado" ">= c_adiantado"
  sabota 07 "dia da antiga em UTC"          "T3d T15" "$FN" "(e.primeira_mensagem_em $SP)::date = (r.created_at $SP)::date" "(e.primeira_mensagem_em AT TIME ZONE 'UTC')::date = (r.created_at AT TIME ZONE 'UTC')::date"
}
faixa_2() {
  sabota 09 "chave da entrada sem canonizar" "T12a T12 T3c c_t6! T9e TC T15" "$FN" "(SELECT min(k) FROM unnest(private.whatsapp_linha_provada(r.phone_key)) AS k)" "r.phone_key"
  sabota 10 "tentativas nao voltam a zero"  "T8a T7d" "$FN" "WHEN v_estado IN ('coletando', 'processada') THEN 0" "WHEN false THEN 0"
  sabota 11 "falha apaga a leitura boa"     "T8b1 T8b2 T8b3" "$DES" "CASE WHEN v_antes.versao >= 1 THEN v_antes.resultado ELSE 'nao_lida' END" "'nao_lida'"
  sabota 12 "rodada antiga sobrevive a desistencia" "T8a T7b4 T15" "$DES" "rodada_desde  = NULL," ""
  sabota 13 "prazo contado da ultima mensagem" "T6c T6g T7b3 T7b4 T8b1 T15" "$FN" "LEAST(rodada_desde" "GREATEST(rodada_desde"
  sabota 14 "silencio com >"                "T10 T10e T9 T9b T9c T15" "$FN" "e.ultima_mensagem_em >= v_fechamento" "e.ultima_mensagem_em > v_fechamento"
}
faixa_3() {
  sabota 15 "expira sem esperar o fim do dia" "T10a T10 T10b T15" "$FN" "::date) + 1)::timestamp" "::date))::timestamp"
  sabota 16 "fechamento pelo dia de UTC"    "T10e T15" "$FN" "(e.fechada_em $SP)::date" "(e.fechada_em AT TIME ZONE 'UTC')::date"
  sabota 17 "sexta sem pular o fim de semana" "T10d T10a T10" "private.agente_pedido_dia_util_seguinte(date)" "WHEN 5 THEN 3" "WHEN 5 THEN 1"
  sabota 18 "desligado devolve lease a fila"    "T12a T12 T15" "$FN" "$(printf 'IF v_cfg.ativo THEN\n    -- a)')" "$(printf 'IF true THEN\n    -- a)')"
  sabota 19 "lease vencido com <"           "T7 T7c T8a T7d T7e T8b2 T15" "$FN" "e.lease_ate <= v_agora" "e.lease_ate < v_agora"
  sabota 20 "prazo com >="                  "T7b1 T7b2" "$FN" "e.rodada_desde > make" "e.rodada_desde >= make"
  sabota 21 "mensagem na leitura derruba o lease" "T3c T6e T7e T15" "$FN" "SET estado             = CASE WHEN v_estado = 'processada'" "SET estado             = CASE WHEN v_estado <> 'coletando'"
  sabota 22 "serie 6 junta fixo e celular"  "T6f T15" "$FN" "unnest(private.whatsapp_linha_provada(r.phone_key))" "unnest(private.whatsapp_consentimento_variantes(r.phone_key))"
}
faixa_4() {
  sabota 08 "pendente sem olhar o periodo ligado" "T11c T11d T11e T12a T12 T12c T15" VIEW "( SELECT h.ativo" "( SELECT true"
  sabota 24 "pendente so desde o ultimo ligado_em" "T11c T15" VIEW "h.ativo" "h.ativo AND m.created_at >= (SELECT c2.ligado_em FROM public.agente_pedido_config c2)"
  sabota 25 "fecha com mensagem por destinar" "T9d T9e T15" "$FN" "WHERE p.phone_key = ANY (private.whatsapp_linha_provada(e.telefone_chave))" "WHERE false"
  sabota 26 "mensagem na leitura herda tentativas" "T6e T7e T15" "$FN" "WHEN v_estado = 'processando' THEN -1" ""
  sabota 27 "primeira mensagem pela ordem de commit" "T6g" "$FN" "primeira_mensagem_em = LEAST(primeira_mensagem_em, r.created_at)," ""
}
faixa_1 & faixa_2 & faixa_3 & faixa_4 & wait
for i in $(seq -w 1 22) 24 25 26 27; do
  L="$(cat "$DIR/veredito_$i" 2>/dev/null || true)"
  case "$L" in "PASS F$i "*) ok "${L#PASS }";; "FAIL F$i "*) nok "${L#FAIL }";; *) nok "F$i sem veredito: $L";; esac
done
# F23: sem a trava da configuração, a corrida do T13 colide
clona real sab_t13
troca sab_t13 "$FN" "FROM public.agente_pedido_config WHERE id FOR UPDATE" "FROM public.agente_pedido_config WHERE id" || nok "F23 nao aplicou"
eq "F23 sem FOR UPDATE na configuracao -> T13" "$(corrida sab_t13)" "A=3 B_ESPEROU 23505 3|1"
clona real sab_t16
troca sab_t16 "$FN" "FOR KEY SHARE SKIP LOCKED" "FOR KEY SHARE" || nok "F28 nao aplicou"
eq "F28 espera a conversa travada -> T16" "$(ocupada sab_t16)" "55P03|D=2"

echo "RESULTADO PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "PROVA_AGENTE_TRIAGEM_OK"
