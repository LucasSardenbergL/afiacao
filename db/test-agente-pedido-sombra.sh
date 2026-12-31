#!/usr/bin/env bash
# PROVA PG17 — agente de pedido por WhatsApp, fatia F1.9: a medição da Sombra.
# Migrations sob prova: *_agente_pedido_sombra.sql e, por cima, *_agente_pedido_sombra_releitura.sql (a função viva), sobre as tabelas REAIS da F1.1 (extraídas da migration dela), e os
# relatórios REAIS db/consultas/agente-pedido-{sombra,saude}.sql.
#   bash db/test-agente-pedido-sombra.sh > /tmp/t.log 2>&1; echo "exit=$?"        (NÃO pipe pra tail)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-agente-pedido-sombra.sh                 (sentinelas ASCII, caixa fixa)
#
# Casos: M1 a M19 do plano e os que a medição em produção acrescentou (pedido sem itens, gêmea cancelada, produto
# repetido no pedido). Falsificação: uma camada por vez, banco clonado cada; cada sabotagem declara EXATAMENTE os casos
# que ficam vermelhos. O controle verde é da mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
um_arquivo() { # exatamente um arquivo com este sufixo
  local achados; achados="$(find "$REPO_ROOT/supabase/migrations" -name "*_$1.sql")"
  [ -n "$achados" ] && [ "$(printf '%s\n' "$achados" | wc -l | tr -d ' ')" = 1 ] || { echo "ERRO: esperava 1 migration *_$1.sql, achei: [$achados]" >&2; exit 1; }
  printf '%s' "$achados"; }
FUND="$(um_arquivo agente_pedido_fundacao)"
MIG="$(um_arquivo agente_pedido_sombra)"
REL="$(um_arquivo agente_pedido_sombra_releitura)"

export LC_ALL="${LOCALE_TESTE:-C}" LANG="${LOCALE_TESTE:-C}"
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"

DIR="$(mktemp -d "${TMPDIR:-/tmp}/aps.XXXXXX")"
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

# ── Base: papéis, tabelas do pedido reduzidas às colunas lidas, tabelas do agente REAIS ─────────────
sql postgres -c "CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN BYPASSRLS; CREATE ROLE claude_ro NOLOGIN BYPASSRLS;" \
             -c "CREATE DATABASE base" >/dev/null
sql base >/dev/null <<'SQL'
CREATE SCHEMA private;
-- como em produção (pg_default_acl, psql-ro 2026-12-27): relação e função novas no public nascem ABERTAS ao app
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO claude_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA private TO claude_ro;
CREATE TABLE public.omie_products (id uuid PRIMARY KEY, account text, codigo text, ativo boolean DEFAULT true);
CREATE TABLE public.omie_servicos (id uuid PRIMARY KEY);
CREATE TABLE public.whatsapp_conversations (id uuid PRIMARY KEY);
CREATE TABLE public.whatsapp_messages (id uuid PRIMARY KEY);
CREATE TABLE public.customer_canonical_alias (alias_user_id uuid PRIMARY KEY, canonical_user_id uuid NOT NULL, status text NOT NULL);
CREATE TABLE public.sales_orders (id uuid PRIMARY KEY, customer_user_id uuid NOT NULL, account text NOT NULL, status text NOT NULL,
  omie_pedido_id bigint, hash_payload text, order_date_kpi date, deleted_at timestamptz, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.order_items (id uuid PRIMARY KEY, sales_order_id uuid NOT NULL REFERENCES public.sales_orders(id),
  product_id uuid REFERENCES public.omie_products(id), quantity numeric NOT NULL);
CREATE TABLE public.fin_sync_log (id uuid DEFAULT gen_random_uuid(), action text, companies text[], status text, results jsonb, started_at timestamptz, triggered_by text);
CREATE TABLE public.ia_uso_limite (funcao text PRIMARY KEY, limite_hora int, limite_dia int);
CREATE TABLE public.ia_uso_evento_sistema (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), chamador text, funcao text, criado_em timestamptz DEFAULT now());
CREATE VIEW private.agente_pedido_mensagem_pendente AS SELECT id FROM public.whatsapp_messages;
GRANT SELECT ON private.agente_pedido_mensagem_pendente TO claude_ro;
SQL
# as tabelas do agente, do arquivo da F1.1 (CREATE TABLE inteiro, com os CHECKs)
for T in config config_historico entrada rascunho linha; do
  awk -v n="CREATE TABLE IF NOT EXISTS public.agente_pedido_$T (" 'index($0,n)==1 {p=1} p {print} p && /^\);/ {exit}' "$FUND" > "$DIR/t.sql"
  [ -s "$DIR/t.sql" ] || { echo "ERRO: agente_pedido_$T nao achada na F1.1" >&2; exit 1; }
  sql base -f "$DIR/t.sql" >/dev/null
done

clona base real
S="$(aplicar real "$MIG")"
case "$S" in *ERROR*) nok "A1 $S";; *POS_AGENTE_SOMBRA_OK*) ok "A1 migration aplica (marcador da POS)";; *) nok "A1 sem marcador: $S";; esac
[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: a migration nao aplicou"; exit 1; }
S="$(aplicar real "$MIG")"
case "$S" in *ERROR*) nok "A2 $S";; *POS_AGENTE_SOMBRA_OK*) ok "A2 re-aplicacao idempotente";; *) nok "A2 sem marcador: $S";; esac
for A in "A3 a releitura aplica por cima" "A4 a releitura re-aplica"; do
  S="$(aplicar real "$REL")"; case "$S" in *ERROR*) nok "$A $S";; *POS_SOMBRA_RELEITURA_OK*) ok "$A";; *) nok "$A sem marcador: $S";; esac
done
[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: a releitura nao aplicou"; exit 1; }
# a PRE recusa a função que ninguém revisou, a que mudou só de volatilidade, e a ausente
pre() { clona real "$1"; sql "$1" -c "$2" >/dev/null; S="$(aplicar "$1" "$REL")"; case "$S" in *PRE_SOMBRA_RELEITURA_FALHOU*) ok "A5 a PRE recusa: $1";; *) nok "A5 a PRE deixou passar: $1";; esac; }
pre corpo_outro "CREATE OR REPLACE FUNCTION public.agente_pedido_sombra_linhas(p_de date, p_ate date) RETURNS TABLE (entrada_id uuid, cliente_canonico uuid, situacao text, origem_da_linha text, linha_id uuid, order_item_id uuid, veredito text, pendencia text) LANGUAGE plpgsql STABLE AS 'BEGIN RETURN; END'"
pre volatil "ALTER FUNCTION public.agente_pedido_sombra_linhas(date, date) VOLATILE"
pre ausente "DROP FUNCTION public.agente_pedido_sombra_linhas(date, date)"

# ── Apoio: ids curtos, dias relativos a D0 = 2027-03-10 ─────────────────────────────────────────────
cat > "$DIR/apoio.sql" <<'SQL'
CREATE SCHEMA t;
CREATE TABLE t.res (n int GENERATED ALWAYS AS IDENTITY, caso text, passou boolean, veio text, esperado text);
CREATE FUNCTION t.eq(p_caso text, p_veio text, p_esperado text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t.res (caso, passou, veio, esperado) VALUES (p_caso, p_veio IS NOT DISTINCT FROM p_esperado, p_veio, p_esperado) $$;
CREATE FUNCTION t.u(p_tipo text, p_n int) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT (p_tipo || lpad(p_n::text, 7, '0') || '-0000-0000-0000-000000000000')::uuid $$;
CREATE FUNCTION t.zera() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE public.order_items, public.sales_orders, public.agente_pedido_linha, public.agente_pedido_rascunho, public.agente_pedido_entrada,
    public.customer_canonical_alias, public.omie_products, public.omie_servicos, public.whatsapp_conversations, public.whatsapp_messages CASCADE;
  INSERT INTO public.whatsapp_conversations VALUES (t.u('c', 1));
  -- produtos 1 a 9 na oben (codigo P1..P9); 11 a 19 na colacor, com os MESMOS codigos P1..P9
  INSERT INTO public.omie_products (id, account, codigo) SELECT t.u('b', g), 'oben', 'P' || g FROM generate_series(1, 9) g
    UNION ALL SELECT t.u('b', 10 + g), 'colacor', 'P' || g FROM generate_series(1, 9) g;
  INSERT INTO public.omie_servicos VALUES (t.u('5', 1));
END $$;
-- entrada n, do cliente p_cli, no dia D0 + p_dia ao meio-dia de Sao Paulo
CREATE FUNCTION t.ent(p_n int, p_cli int, p_dia int DEFAULT 0, p_res text DEFAULT 'pedido', p_motivo text DEFAULT NULL, p_hora text DEFAULT '12:00',
                      p_estado text DEFAULT 'fechada') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.agente_pedido_entrada (id, telefone_chave, conversation_id, cliente_user_id, cliente_origem, estado, resultado, motivo, versao,
                                            primeira_mensagem_em, ultima_mensagem_em, fechada_em, criada_em)
  SELECT t.u('e', p_n), '3799999' || lpad(p_n::text, 4, '0'), t.u('c', 1), CASE WHEN p_cli > 0 THEN t.u('d', p_cli) END,
         CASE WHEN p_cli > 0 THEN 'titular_unico' END, p_estado, p_res, p_motivo, 1, m, m, m, m
    FROM (SELECT ((date '2027-03-10' + p_dia) || ' ' || p_hora)::timestamp AT TIME ZONE 'America/Sao_Paulo' AS m) x $$;
-- linha do agente: produto resolvido (p_prod > 0), pendente com candidatos, ou serviço
CREATE FUNCTION t.lin(p_ent int, p_ordem int, p_prod int, p_qtd numeric DEFAULT 1, p_versao int DEFAULT 1) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_emp text := (SELECT account FROM public.omie_products WHERE id = t.u('b', p_prod)); v_r uuid := gen_random_uuid(); BEGIN
  INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES (v_r, t.u('e', p_ent), v_emp, 'pendente', 1)
    ON CONFLICT (entrada_id, empresa) DO NOTHING;
  SELECT id INTO v_r FROM public.agente_pedido_rascunho WHERE entrada_id = t.u('e', p_ent) AND empresa = v_emp;
  INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, product_id, quantidade, pendencia)
  VALUES (t.u('e', p_ent), v_r, p_versao, p_ordem, 'produto', t.u('b', p_prod), p_qtd, CASE WHEN p_qtd IS NULL THEN 'quantidade' END);
END $$;
CREATE FUNCTION t.pend(p_ent int, p_ordem int, p_pend text, p_cands int[]) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.agente_pedido_linha (entrada_id, versao, ordem, tipo, pendencia, candidatos)
  SELECT t.u('e', p_ent), 1, p_ordem, 'produto', p_pend, COALESCE(array_agg(t.u('b', c)), '{}') FROM unnest(p_cands) c $$;
-- pedido n sincronizado; p_itens = {produto, quantidade, ...}
CREATE FUNCTION t.ped(p_n int, p_cli int, p_dia int, p_itens numeric[], p_status text DEFAULT 'faturado', p_conta text DEFAULT 'oben', p_omie bigint DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.sales_orders (id, customer_user_id, account, status, omie_pedido_id, hash_payload, order_date_kpi, created_at)
  VALUES (t.u('a', p_n), t.u('d', p_cli), p_conta, p_status, COALESCE(p_omie, p_n), 'omie_' || p_conta || '_' || COALESCE(p_omie, p_n),
          date '2027-03-10' + p_dia, timestamptz '2027-03-20 12:00-03');
  INSERT INTO public.order_items SELECT t.u('f', p_n * 100 + g), t.u('a', p_n), t.u('b', p_itens[2 * g - 1]::int), p_itens[2 * g]
    FROM generate_series(1, cardinality(p_itens) / 2) g $$;
-- a linha que o app grava ao enviar: sem itens, sem data de KPI, sem hash da sincronização
CREATE FUNCTION t.envio(p_n int, p_cli int, p_dia int, p_omie bigint) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.sales_orders (id, customer_user_id, account, status, omie_pedido_id, created_at)
  VALUES (t.u('a', p_n), t.u('d', p_cli), 'oben', 'enviado', p_omie, ((date '2027-03-10' + p_dia) || ' 23:30')::timestamp AT TIME ZONE 'America/Sao_Paulo') $$;
-- e<n>:<situacao>[ <veredito>x<quantos> ...], por entrada
CREATE FUNCTION t.ver(p_de int DEFAULT -30, p_ate int DEFAULT 30) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(e || ':' || s || v, ' ; ' ORDER BY e), 'nada') FROM (
    SELECT e, s, COALESCE(string_agg(' ' || ver || 'x' || n, '' ORDER BY ver COLLATE "C"), '') AS v FROM (
      SELECT 'e' || substr(entrada_id::text, 8, 1) AS e, situacao AS s, veredito AS ver, count(*) AS n
        FROM public.agente_pedido_sombra_linhas(date '2027-03-10' + p_de, date '2027-03-10' + p_ate) GROUP BY 1, 2, 3) x
     GROUP BY e, s) y $$;
SQL
cat > "$DIR/casos.sql" <<'SQL'
CREATE FUNCTION t.c_m01() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 5); PERFORM t.envio(1, 1, 0, 777); PERFORM t.ped(2, 1, 0, '{1,5}', p_omie => 777);
  PERFORM t.eq('M1', t.ver(), 'e1:pareado certox1');
  -- a do envio segue 'enviado' quando a gêmea é cancelada: o pedido não existe mais
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 5); PERFORM t.envio(1, 1, 0, 777); PERFORM t.ped(2, 1, 0, '{1,5}', 'cancelado', p_omie => 777);
  PERFORM t.eq('M1b', t.ver(), 'e1:sem_pedido_na_janela');
  -- sem a gêmea ainda não há itens: fora da conta, nunca erro do agente. 23h30 de Sao Paulo é D0, não D+1
  PERFORM t.zera(); PERFORM t.ent(1, 1, -2); PERFORM t.lin(1, 1, 1, 5); PERFORM t.envio(1, 1, 0, 777);
  PERFORM t.eq('M1c', t.ver(), 'e1:pedido_sem_itens');
  -- mesmo número de pedido nas duas contas são dois pedidos
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 5); PERFORM t.lin(1, 2, 12, 3);
  PERFORM t.ped(1, 1, 0, '{1,5}', p_omie => 9); PERFORM t.ped(2, 1, 0, '{12,3}', p_conta => 'colacor', p_omie => 9);
  PERFORM t.eq('M1d', t.ver(), 'e1:pareado certox2');
END $$;
CREATE FUNCTION t.c_m02() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO public.customer_canonical_alias VALUES (t.u('d', 2), t.u('d', 1), 'active'), (t.u('d', 4), t.u('d', 3), 'reverted');
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 2, 0, '{1,1}');
  PERFORM t.ent(2, 3); PERFORM t.lin(2, 1, 1); PERFORM t.ped(2, 4, 0, '{1,1}');
  PERFORM t.eq('M2', t.ver(), 'e1:pareado certox1 ; e2:sem_pedido_na_janela');
  PERFORM t.zera(); INSERT INTO public.customer_canonical_alias VALUES (t.u('d', 2), t.u('d', 1), 'active');
  PERFORM t.ent(1, 2); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M2b', t.ver() || (SELECT ' ' || bool_and(cliente_canonico = t.u('d', 1)) FROM public.agente_pedido_sombra_linhas('2027-03-01', '2027-03-30')), 'e1:pareado certox1 true');
END $$;
CREATE FUNCTION t.c_m03() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1, 0); PERFORM t.ent(2, 1, 2); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 2, '{1,1}');
  PERFORM t.eq('M3', t.ver(), 'e1:ambiguo ; e2:ambiguo');
  -- o recorte do período não desfaz a ambiguidade
  PERFORM t.eq('M3b', t.ver(1, 30), 'e2:ambiguo');
  PERFORM t.zera(); PERFORM t.ent(1, 1, 0); PERFORM t.ent(2, 1, 3); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M3c', t.ver(), 'e1:pareado certox1 ; e2:sem_pedido_na_janela');
END $$;
CREATE FUNCTION t.c_m04() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 3, '{1,1}');
  PERFORM t.ent(2, 2); PERFORM t.lin(2, 1, 1); PERFORM t.ped(2, 2, 2, '{1,1}');
  PERFORM t.ent(3, 3); PERFORM t.lin(3, 1, 1); PERFORM t.ped(3, 3, -1, '{1,1}');
  PERFORM t.eq('M4', t.ver(), 'e1:sem_pedido_na_janela ; e2:pareado certox1 ; e3:sem_pedido_na_janela');
  -- 23h30 de Sao Paulo já é outro dia em UTC: a janela é a do dia de Sao Paulo
  PERFORM t.zera(); PERFORM t.ent(1, 1, 0, p_hora => '23:30'); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M4b', t.ver(0, 0), 'e1:pareado certox1');
END $$;
CREATE FUNCTION t.c_m05() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'produto', '{1,2}'); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M5', t.ver(), 'e1:pareado pendentex1');
  -- M15: 'empresa' com o item entre os candidatos é UMA linha, sem faltou
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'empresa', '{1,11}'); PERFORM t.ped(1, 1, 0, '{11,4}', p_conta => 'colacor');
  PERFORM t.eq('M15', t.ver(), 'e1:pareado pendentex1');
  -- sem candidato, ou com candidatos que não estão no pedido
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'sem_candidato', '{}'); PERFORM t.pend(1, 2, 'produto', '{3,4}'); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M5b', t.ver(), 'e1:pareado faltoux1 nao_estava_no_pedidox2');
  -- 'sem_candidato' com candidato residual não consome o item
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'sem_candidato', '{1}'); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M5d', t.ver(), 'e1:pareado faltoux1 nao_estava_no_pedidox1');
  -- a primeira fica com o item que a outra não disputa
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'produto', '{1,2}'); PERFORM t.pend(1, 2, 'produto', '{1,4}'); PERFORM t.ped(1, 1, 0, '{1,1,2,1}');
  PERFORM t.eq('M5e', t.ver(), 'e1:pareado pendentex2');
  -- a de menos candidatos escolhe primeiro: as três casam
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.pend(1, 1, 'produto', '{1,2}'); PERFORM t.pend(1, 2, 'produto', '{1}'); PERFORM t.pend(1, 3, 'produto', '{2,3}'); PERFORM t.ped(1, 1, 0, '{1,1,2,1,3,1}');
  PERFORM t.eq('M5c', t.ver(), 'e1:pareado pendentex3');
END $$;
CREATE FUNCTION t.c_m06() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{11,1}', p_conta => 'colacor');
  PERFORM t.eq('M6', t.ver(), 'e1:pareado empresa_erradax1');
  -- a linha certa tem prioridade sobre o mesmo código da outra conta, em qualquer ordem
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.lin(1, 2, 11); PERFORM t.ped(1, 1, 0, '{11,1}', p_conta => 'colacor');
  PERFORM t.eq('M6b', t.ver(), 'e1:pareado certox1 nao_estava_no_pedidox1');
END $$;
CREATE FUNCTION t.c_m07() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 0); PERFORM t.lin(1, 1, 1); PERFORM t.ent(2, 0); PERFORM t.eq('M7', t.ver(), 'e1:sem_cliente ; e2:sem_cliente');
END $$;
CREATE FUNCTION t.c_m08() RETURNS void LANGUAGE plpgsql AS $$ DECLARE s text; i int := 0; BEGIN
  FOREACH s IN ARRAY ARRAY['cancelado', 'orcamento', 'rascunho', 'pendente'] LOOP
    i := i + 1; PERFORM t.ent(i, i); PERFORM t.lin(i, 1, 1); PERFORM t.ped(i, i, 0, '{1,1}', s); END LOOP;
  PERFORM t.ent(5, 5); PERFORM t.lin(5, 1, 1); PERFORM t.ped(5, 5, 0, '{1,1}'); UPDATE public.sales_orders SET deleted_at = now() WHERE id = t.u('a', 5);
  PERFORM t.eq('M8', t.ver(), 'e1:sem_pedido_na_janela ; e2:sem_pedido_na_janela ; e3:sem_pedido_na_janela ; e4:sem_pedido_na_janela ; e5:sem_pedido_na_janela');
END $$;
CREATE FUNCTION t.c_m09() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.eq('M9', t.ver(), 'nada');
  PERFORM t.ent(1, 1, p_estado => 'processada'); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M9b', t.ver(), 'nada');
  BEGIN PERFORM * FROM public.agente_pedido_sombra_linhas('2027-03-11', '2027-03-10'); PERFORM t.eq('M9c', 'passou', '22023');
  EXCEPTION WHEN invalid_parameter_value THEN PERFORM t.eq('M9c', '22023', '22023'); END;
END $$;
CREATE FUNCTION t.c_m10() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1,2,1,3,1,4,1,5,1}');
  PERFORM t.eq('M10', t.ver(), 'e1:pareado certox1 faltoux4');
  -- quantidade: outra, e não dita (a pendência sai na coluna própria)
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 3); PERFORM t.lin(1, 2, 2, NULL); PERFORM t.ped(1, 1, 0, '{1,5,2,1}');
  PERFORM t.eq('M10b', t.ver() || (SELECT string_agg(' ' || COALESCE(pendencia, '-'), '' ORDER BY pendencia COLLATE "C" NULLS FIRST) FROM public.agente_pedido_sombra_linhas('2027-03-10', '2027-03-10')),
               'e1:pareado quantidade_diferentex2 - quantidade');
  -- o mesmo produto em dois itens do pedido: um a um, e a quantidade igual casa primeiro
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 2); PERFORM t.lin(1, 2, 1, 1); PERFORM t.ped(1, 1, 0, '{1,3,1,2}');
  PERFORM t.eq('M10c', t.ver(), 'e1:pareado certox1 quantidade_diferentex1');
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1, 2); PERFORM t.ped(1, 1, 0, '{1,2,1,2}');
  PERFORM t.eq('M10d', t.ver(), 'e1:pareado certox1 faltoux1');
  -- linha de versão antiga não conta
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 2, 1, 1); UPDATE public.agente_pedido_entrada SET versao = 2; PERFORM t.lin(1, 1, 1, 1, 2); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.eq('M10e', t.ver(), 'e1:pareado certox1');
END $$;
CREATE FUNCTION t.c_m11() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1, 0, 'nao_lida', 'cota_negada'); PERFORM t.ped(1, 1, 0, '{1,1,2,1,3,1}');
  PERFORM t.eq('M11', t.ver(), 'e1:pareado faltoux3');
  -- linha residual numa entrada não lida não vira acerto
  PERFORM t.lin(1, 1, 1); PERFORM t.eq('M11b', t.ver(), 'e1:pareado faltoux3');
END $$;
CREATE FUNCTION t.c_m12() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}'); PERFORM t.ped(2, 1, 1, '{2,1}');
  PERFORM t.ent(2, 2); PERFORM t.lin(2, 1, 1); PERFORM t.lin(2, 2, 12); PERFORM t.ped(3, 2, 0, '{1,1}'); PERFORM t.ped(4, 2, 1, '{12,1}', p_conta => 'colacor');
  PERFORM t.eq('M12', t.ver(), 'e1:varios_pedidos ; e2:pareado certox2');
END $$;
CREATE FUNCTION t.c_m16() RETURNS void LANGUAGE plpgsql AS $$ DECLARE v uuid := gen_random_uuid(); BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES (v, t.u('e', 1), 'colacor_sc', 'pendente', 1);
  INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, servico_id, quantidade) VALUES (t.u('e', 1), v, 1, 9, 'servico', t.u('5', 1), 2);
  PERFORM t.eq('M16', t.ver(), 'e1:pareado certox1 servico_nao_medidox1');
END $$;
CREATE FUNCTION t.c_m17() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 0, '{1,1}');
  PERFORM t.ent(2, 1, 0, 'antiga'); PERFORM t.eq('M17a', t.ver(), 'e1:pareado certox1');
  PERFORM t.ent(3, 1, 0, 'nao_lida', 'agente_desligado'); PERFORM t.eq('M17b', t.ver(), 'e1:pareado certox1');
  PERFORM t.ent(4, 1, 0, 'nao_pedido'); PERFORM t.eq('M17c', t.ver(), 'e1:pareado certox1');
END $$;
CREATE FUNCTION t.c_m18() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1, 0, 'incerto', 'midia_parcial'); PERFORM t.lin(1, 1, 1); PERFORM t.lin(1, 2, 2); PERFORM t.ped(1, 1, 0, '{1,1,2,1}');
  PERFORM t.eq('M18', t.ver(), 'e1:pareado certox2');
END $$;
-- 'não é pedido' cuja releitura falhou não foi lida: entra na conta, sem linha que valha
CREATE FUNCTION t.c_m20() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM t.ent(1, 1, 0, 'nao_pedido', 'modelo_falhou'); PERFORM t.ped(1, 1, 0, '{1,1,2,1}');
  PERFORM t.eq('M20', t.ver(), 'e1:pareado faltoux2');
  PERFORM t.lin(1, 1, 1); PERFORM t.eq('M20b', t.ver(), 'e1:pareado faltoux2');  -- linha residual não vira acerto
  UPDATE public.agente_pedido_entrada SET motivo = 'agente_desligado'; PERFORM t.eq('M20c', t.ver(), 'nada');
  UPDATE public.agente_pedido_entrada SET motivo = 'modelo_falhou', resultado = 'antiga'; PERFORM t.eq('M20d', t.ver(), 'nada');
  -- sem pedido na janela fica fora do denominador, como toda entrada
  PERFORM t.zera(); PERFORM t.ent(1, 1, 0, 'nao_pedido', 'sem_leitura_no_prazo'); PERFORM t.eq('M20e', t.ver(), 'e1:sem_pedido_na_janela');
  -- e disputa o pedido com a vizinha, como a não lida
  PERFORM t.zera(); PERFORM t.ent(1, 1); PERFORM t.lin(1, 1, 1); PERFORM t.ped(1, 1, 1, '{1,1}'); PERFORM t.ent(2, 1, 1, 'nao_pedido', 'cota_negada');
  PERFORM t.eq('M20f', t.ver(), 'e1:ambiguo ; e2:ambiguo');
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

ESPERADOS=43
casos() { PGTZ="${2:-UTC}" sql "$1" -f "$DIR/casos.sql" 2>&1 || echo "FAIL casos_nao_terminaram"; }
clona real casos; sql casos -f "$DIR/apoio.sql" >/dev/null
for FUSO in UTC America/Sao_Paulo Asia/Tokyo; do
  B="c_$(printf '%s' "$FUSO" | tr 'A-Z/' 'a-z_')"; clona casos "$B"
  casos "$B" "$FUSO" > "$DIR/$B.log"
  N="$(grep -c '^PASS ' "$DIR/$B.log" || true)"
  if [ "$N" = "$ESPERADOS" ] && ! grep -qv '^PASS ' "$DIR/$B.log"; then
    ok "CASOS sob TZ=$FUSO: $N de $ESPERADOS"; if [ "$FUSO" = UTC ]; then sed 's/^/  /' "$DIR/$B.log"; fi
  else nok "CASOS sob TZ=$FUSO: $N de $ESPERADOS"; grep -v '^PASS ' "$DIR/$B.log" || true; fi
done

# ── M19: quem executa. Por execução, não só pelo catálogo ───────────────────────────────────────────
papel() { sql real -v VERBOSITY=sqlstate -c "SET ROLE $1" -c "SELECT 'le=' || count(*) FROM public.agente_pedido_sombra_linhas('2027-03-10', '2027-03-10')" 2>&1 | grep -oE 'le=[0-9]+|42501' | head -1; }
sql real -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO service_role, claude_ro" >/dev/null
for P in claude_ro service_role; do eq "M19 $P executa" "$(papel $P)" "le=0"; done
for P in anon authenticated; do eq "M19 $P nao executa" "$(papel $P)" "42501"; done
eq "M19 so estes executam, pelo catalogo" "$(sql real -c "SELECT string_agg(r || '=' || has_function_privilege(r, 'public.agente_pedido_sombra_linhas(date, date)', 'EXECUTE'), ' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','claude_ro','service_role']) r")" \
   "anon=false authenticated=false claude_ro=true service_role=true"
eq "M19 a view nao abre para o app" "$(sql real -c "SELECT string_agg(r || '=' || has_table_privilege(r, 'public.agente_pedido_sombra_pedido', 'SELECT'), ' ' ORDER BY r) FROM unnest(ARRAY['anon','authenticated','claude_ro','service_role']) r")" \
   "anon=false authenticated=false claude_ro=true service_role=true"

# ── Os relatórios de verdade, como claude_ro ────────────────────────────────────────────────────────
relat() { sql "$1" -c "SET ROLE claude_ro" -f "$REPO_ROOT/db/consultas/agente-pedido-$2.sql" 2>&1 || true; }
clona casos rel; sql rel -c "SELECT t.zera()" -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO claude_ro" >/dev/null
sql rel -c "INSERT INTO public.agente_pedido_config (id) VALUES (true)" -c "INSERT INTO public.ia_uso_limite VALUES ('agente-pedido-extracao', 60, 400)" >/dev/null
relat rel sombra > "$DIR/r0.log"
eq "R1 nunca ligado: denominador 0 e acerto NULO" "$(grep -E '^(acerto por linha\||acerto por entrada|limiar|SOMBRA-FIM)' "$DIR/r0.log" | tr '\n' ';')" \
   "acerto por linha|0|0|(nulo);acerto por entrada|0|0|(nulo);limiar: 300 linhas e 85% de acerto|0|0|atingido: nao; semanas de Sombra: 0 de 6;SOMBRA-FIM;"
relat rel saude > "$DIR/r2.log"; grep -m1 ERROR "$DIR/r2.log" || true
eq "R2 saude termina sem dado nenhum" "$(relat rel saude | grep -cE '^(DESLIGADO\|sombra|agente-pedido-extracao\|60\|0\|400\|0|SAUDE-FIM)')" "3"
# datas relativas a hoje: a F1.9 lê o relógio só no relatório
sql rel >/dev/null <<'SQL'
INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (true, now() - interval '20 days');
-- duas sincronizações do cron por dia e conta (a real faz doze): hoje e os 25 dias anteriores
INSERT INTO public.fin_sync_log (action, companies, status, results, started_at, triggered_by)
SELECT 'sync_pedidos', ARRAY[c], 'complete', '{"complete": true, "totalFailed": 0, "pedidosDescontoIlegivel": 0, "pedidosQuantidadeIlegivel": 0, "pedidosSemCodigo": 0, "pedidosSemItem": 0, "pedidosItemSemCodigo": 0, "pedidosDivergentes": 0, "skippedNoClient": 0}', now() - g * interval '1 day', 'cron'
  FROM unnest(ARRAY['oben', 'colacor']) c, generate_series(0, 25) g, generate_series(1, 2);
CREATE FUNCTION t.h(d int) RETURNS int LANGUAGE sql AS $$ SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date - d - date '2027-03-10' $$;
-- e1: 9 certas de 10; e2: 1 certa e um serviço (inserido abaixo); e3 (nao_pedido) sem outra entrada: perdido; e4 (nao_pedido) coberto pela e2; e5 nao_pedido sem cliente
SELECT t.ent(1, 1, t.h(10)); SELECT t.lin(1, g, g) FROM generate_series(1, 9) g; SELECT t.ped(1, 1, t.h(10), '{1,1,2,1,3,1,4,1,5,1,6,1,7,1,8,1,9,1,1,1}');
SELECT t.ent(2, 2, t.h(10)); SELECT t.lin(2, 1, 1); SELECT t.ped(2, 2, t.h(9), '{1,1}');
SELECT t.ent(3, 3, t.h(8), 'nao_pedido'); SELECT t.ped(3, 3, t.h(8), '{1,1}');
SELECT t.ent(4, 2, t.h(9), 'nao_pedido'); SELECT t.ent(5, 0, t.h(9), 'nao_pedido');
SELECT t.ent(6, 6, t.h(7)); SELECT t.ped(6, 6, t.h(7), '{1,1}'); SELECT t.ped(7, 6, t.h(6), '{2,1}');
-- dentro dos três dias finais: a janela ainda está aberta
SELECT t.ent(7, 7, t.h(2)); SELECT t.ped(8, 7, t.h(2), '{1,1}');
-- nao_pedido no último dia medido; o pedido é da entrada do dia seguinte, que está fora do período: não é perdido
SELECT t.ent(8, 8, t.h(3), 'nao_pedido'); SELECT t.ent(9, 8, t.h(2)); SELECT t.lin(9, 1, 1); SELECT t.ped(9, 8, t.h(2), '{1,1}');
INSERT INTO public.agente_pedido_rascunho (id, entrada_id, empresa, estado, versao) VALUES (t.u('9', 1), t.u('e', 2), 'colacor_sc', 'pendente', 1);
INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, servico_id, quantidade) VALUES (t.u('e', 2), t.u('9', 1), 1, 9, 'servico', t.u('5', 1), 2);
-- saúde: uma leitura em 3 minutos e uma desistência em 121
SELECT t.ent(10, 0, t.h(1)), t.ent(11, 0, t.h(1), 'nao_lida', 'sem_leitura_no_prazo');
UPDATE public.agente_pedido_entrada SET criada_em = now(), processada_em = primeira_mensagem_em + CASE WHEN motivo IS NULL THEN interval '3 minutes' ELSE interval '121 minutes' END,
  versao = CASE WHEN motivo IS NULL THEN 1 ELSE 0 END WHERE id::text LIKE 'e000001%';
SQL
relat rel sombra > "$DIR/r1.log"
linha() { grep -F "$1" "$DIR/r1.log" | head -1; }
eq "R3 acerto por linha 10 de 11" "$(linha 'acerto por linha|')" "acerto por linha|10|11|90.9%"
eq "R4 Wilson 95% de 10 em 11 (conferido por fora)" "$(linha 'Wilson')" "acerto por linha, Wilson 95%|10|11|62.3% a 98.4%"
eq "R5 acerto por entrada 1 de 2" "$(linha 'acerto por entrada')" "acerto por entrada|1|2|50.0%"
eq "R6 pedido perdido: so o que ninguem cobre" "$(linha 'pedido perdido')" "pedido perdido (nao_pedido com pedido na janela)|1|3|1 nao_pedido sem cliente, sem como medir"
eq "R7 varios_pedidos com pedidos e clientes fora" "$(linha 'entradas: varios_pedidos')" "entradas: varios_pedidos|1|3|1 clientes, 2 pedidos"
eq "R8 semanas" "$(linha 'limiar')" "limiar: 300 linhas e 85% de acerto|10|11|atingido: nao; semanas de Sombra: 2 de 6"
eq "R10 servico fora da conta" "$(linha 'servico_nao_medido')" "servico_nao_medido (fora da conta)|1|(nulo)|(nulo)"
eq "R11 saude: desistencia nao e leitura" "$(relat rel saude | grep '^leituras')" "leituras|1|3|3"
# releitura que falhou: a entrada sai do pedido perdido e entra no acerto, uma vez só
clona rel releitura
sql releitura -c "SELECT t.ent(12, 12, t.h(8), 'nao_pedido', 'modelo_falhou'); SELECT t.ped(12, 12, t.h(8), '{1,1}')" >/dev/null
relat releitura sombra > "$DIR/r16.log"
eq "R16 releitura que falhou pesa no acerto, e so nele" "$(grep -E '^(acerto por linha\||pedido perdido|entradas fora do universo: nao_pedido|entradas: pareado)' "$DIR/r16.log" | tr '\n' ';')" \
   "acerto por linha|10|12|83.3%;entradas: pareado|3|4|3 clientes, 3 pedidos;entradas fora do universo: nao_pedido|4|(nulo)|(nulo);pedido perdido (nao_pedido com pedido na janela)|1|3|1 nao_pedido sem cliente, sem como medir;"
# a consulta nova sobre a função antiga (entre o merge e o apply): a entrada continua no pedido perdido, não some
clona releitura desencontro; aplicar desencontro "$MIG" >/dev/null; relat desencontro sombra > "$DIR/r17.log"
eq "R17 antes do apply a entrada nao some" "$(grep -E '^(acerto por linha\||pedido perdido)' "$DIR/r17.log" | cut -d'|' -f1-3 | tr '\n' ';')" \
   "acerto por linha|10|11;pedido perdido (nao_pedido com pedido na janela)|2|4;"
# o corte é o da sincronização mais atrasada, e sem prova dela não há número
corte() { clona rel "$1"; sql "$1" -c "$2" >/dev/null; relat "$1" sombra | grep -E '^(periodo\||acerto por linha\|)' | cut -d'|' -f1-3 | tr '\n' ';'; }
eq "R12 sem sincronizacao completa da colacor nada e medido" "$(corte r12 "UPDATE public.fin_sync_log SET results = results || '{\"complete\": false}' WHERE 'colacor' = ANY (companies)")" "periodo|(nulo)|(nulo);acerto por linha|0|0;"
CORTADO="periodo|(nulo)|(nulo);acerto por linha|0|0;" INTEIRO="periodo|(nulo)|(nulo);acerto por linha|10|11;"
eq "R13 sincronizacao parada ha 7 dias recua o corte" "$(corte r13 "DELETE FROM public.fin_sync_log WHERE 'colacor' = ANY (companies) AND started_at > now() - interval '7 days'")" "$INTEIRO"
eq "R14 sincronizacao parada ha 8 dias tira a entrada de dez dias" "$(corte r14 "DELETE FROM public.fin_sync_log WHERE 'colacor' = ANY (companies) AND started_at > now() - interval '8 days'")" "$CORTADO"
# nos últimos 8 dias só há execução que não prova os pedidos recentes: vale o mesmo que parada
recentes() { corte "$1" "UPDATE public.fin_sync_log SET $2 WHERE 'colacor' = ANY (companies) AND started_at > now() - interval '8 days'"; }
eq "R18 carga historica com cursor nao adianta o corte" "$(recentes r18 "results = results || '{\"use_cursor\": true}'")" "$CORTADO"
eq "R19 chamada de pessoa, com datas livres, nao adianta o corte" "$(recentes r19 "triggered_by = 'staff'")" "$CORTADO"
eq "R20 desconto ilegivel nao adianta o corte" "$(recentes r20 "results = results || '{\"pedidosDescontoIlegivel\": 1}'")" "$CORTADO"
eq "R21 quantidade ilegivel nao adianta o corte" "$(recentes r21 "results = results || '{\"pedidosQuantidadeIlegivel\": 1}'")" "$CORTADO"
eq "R22 contador ausente nao e zero" "$(recentes r22 "results = results - 'pedidosDescontoIlegivel'")" "$CORTADO"
eq "R23 pedido que falhou nao adianta o corte" "$(recentes r23 "results = results || '{\"totalFailed\": 1}'")" "$CORTADO"
eq "R30 pedido sem codigo nao adianta o corte" "$(recentes r30 "results = results || '{\"pedidosSemCodigo\": 1}'")" "$CORTADO"
eq "R31 pedido sem item valido nao adianta o corte" "$(recentes r31 "results = results || '{\"pedidosSemItem\": 1}'")" "$CORTADO"
eq "R32 sem item nao informado pela RPC (null) nao e zero" "$(recentes r32 "results = results || '{\"pedidosSemItem\": null}'")" "$CORTADO"
eq "R33 pedido gravado sem um item nao adianta o corte" "$(recentes r33 "results = results || '{\"pedidosItemSemCodigo\": 1}'")" "$CORTADO"
eq "R34 pedido divergente nao adianta o corte" "$(recentes r34 "results = results || '{\"pedidosDivergentes\": 1}'")" "$CORTADO"
# a janela é rolante: o pedido pulado sai dela em 5 dias e o contador volta a zero, mas o dia dele ficou sem prova
buraco() { corte "$1" "UPDATE public.fin_sync_log SET results = results || '{\"pedidosDescontoIlegivel\": 1}' WHERE 'colacor' = ANY (companies) AND started_at < now() - interval '$2 days' AND started_at > now() - interval '${3:-11} days'"; }
eq "R24 o buraco nao some quando o pedido sai da janela" "$(buraco r24 6)" "$CORTADO"
eq "R25 uma releitura boa dentro da janela fecha o buraco" "$(buraco r25 7)" "$INTEIRO"
uma_boa() { corte "$1" "UPDATE public.fin_sync_log SET results = results || '{\"totalFailed\": 1}' WHERE 'colacor' = ANY (companies) AND started_at < now() - interval '6 days' AND started_at > now() - interval '11 days'
  AND ctid <> (SELECT min(ctid) FROM public.fin_sync_log WHERE 'colacor' = ANY (companies) AND started_at::date = (now() - interval '10 days')::date)"; }
eq "R28 uma execucao boa sozinha, entre as que pularam, nao prova o dia" "$(uma_boa r28)" "$CORTADO"
eq "R29 buraco no comeco da Sombra segura o periodo inteiro" "$(buraco r29 14 19)" "$CORTADO"
# o relatório diz onde parou e o que foi pulado; pedido sem cliente no app só avisa
aviso() { relat "$1" sombra | grep -E '^(periodo: |sincronizacoes)' | tr '\n' ';'; }
haq() { sql rel -c "SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date - $1"; }
eq "R26 diz o primeiro dia sem prova e o que foi pulado" "$(aviso r24)" \
   "periodo: primeiro dia sem prova dos pedidos, colacor|(nulo)|(nulo)|$(haq 11);periodo: primeiro dia sem prova dos pedidos, oben|(nulo)|(nulo)|$(haq 0);sincronizacoes com pedido pulado ou sem o contador: divergente|0|84|segura o periodo;sincronizacoes com pedido pulado ou sem o contador: falhou|0|84|segura o periodo;sincronizacoes com pedido pulado ou sem o contador: ilegivel|10|84|segura o periodo;sincronizacoes com pedido pulado ou sem o contador: item sem codigo de produto|0|84|segura o periodo;sincronizacoes com pedido pulado ou sem o contador: sem cliente no app|0|84|so avisa: pode esconder um faltou;sincronizacoes com pedido pulado ou sem o contador: sem codigo de cliente ou de pedido|0|84|segura o periodo;sincronizacoes com pedido pulado ou sem o contador: sem item valido|0|84|segura o periodo;"
eq "R27 pedido sem cliente avisa e nao segura" "$(recentes r27 "results = results || '{\"skippedNoClient\": 2}'")$(aviso r27 | tr ';' '\n' | grep 'sem cliente')" \
   "${INTEIRO}sincronizacoes com pedido pulado ou sem o contador: sem cliente no app|16|84|so avisa: pode esconder um faltou"
# o limiar: 85% exato e 300 linhas, com a função trocada por uma de contagem
limiar() { clona rel "$1"; sql "$1" >/dev/null <<SQL
CREATE OR REPLACE FUNCTION public.agente_pedido_sombra_linhas(p_de date, p_ate date) RETURNS TABLE (entrada_id uuid, cliente_canonico uuid, situacao text,
  origem_da_linha text, linha_id uuid, order_item_id uuid, veredito text, pendencia text) LANGUAGE sql STABLE AS \$x\$
  SELECT t.u('e', 1), t.u('d', 1), 'pareado', 'ambos', NULL::uuid, NULL::uuid, CASE WHEN g <= $2 THEN 'certo' ELSE 'faltou' END, NULL::text FROM generate_series(1, $3) g \$x\$;
GRANT USAGE ON SCHEMA t TO claude_ro;
SQL
  relat "$1" sombra | grep '^limiar' | grep -oE 'atingido: [a-z]+'; }
eq "R15 limiar" "$(limiar l1 255 300) $(limiar l2 254 300) $(limiar l3 299 299)" "atingido: sim atingido: nao atingido: nao"
eq "R9 marcador de fim" "$(tail -1 "$DIR/r1.log")" "SOMBRA-FIM"

[ "$FAIL" = 0 ] || { echo "CONTROLE_VERMELHO: $FAIL falha(s); sem controle verde a falsificacao nao vale"; exit 1; }
CONTROLE=$PASS

# ── Falsificação: sabota(nome, de, para, casos vermelhos) ───────────────────────────────────────────
SN=0
sabota() {
  SN=$((SN+1)); local b="s$SN" f="$DIR/s$SN.sql" vermelhos
  # a função viva é a da releitura; a view, a da primeira. O md5 da PÓS acompanha o corpo sabotado: quem acusa são os casos
  DE="$2" PARA="$3" python3 - "$MIG" "$REL" "$f" <<'PY'
import hashlib, os, re, sys
mig, rel = (open(p, encoding="utf-8").read() for p in sys.argv[1:3]); de, para = os.environ["DE"], os.environ["PARA"]
corpo = lambda s: hashlib.md5(re.search(r"AS \$fn\$(.*)\$fn\$;", s, re.S).group(1).encode()).hexdigest()
if rel.count(de) == 1:
    antes = corpo(rel); rel = rel.replace(de, para); rel = rel.replace(antes, corpo(rel))
elif rel.count(de) == 0 and mig.count(de) == 1: mig = mig.replace(de, para)
else: sys.exit(f"SABOTAGEM_SEM_ALVO: {rel.count(de)} e {mig.count(de)} ocorrencias de [{de}]")
open(sys.argv[3], "w", encoding="utf-8").write(mig + "\n" + rel)
PY
  clona base "$b"
  case "$(aplicar "$b" "$f")" in *ERROR*) nok "S$SN $1: a sabotada nao aplicou"; return;; *POS_SOMBRA_RELEITURA_OK*) ;; *) nok "S$SN $1: a sabotada nao aplicou"; return;; esac
  sql "$b" -f "$DIR/apoio.sql" >/dev/null
  vermelhos="$(casos "$b" | { grep -v '^PASS ' || true; } | sed -nE 's/^FAIL ([^ ]+).*/\1/p' | tr '\n' ' ' | sed 's/ $//')"
  eq "S$SN $1" "$vermelhos" "$4"
}
sabota "sem deduplicar o envio e a gemea" "DISTINCT ON (so.account, COALESCE(so.omie_pedido_id::text, so.id::text))" "" "M1 M1b"
sabota "dedup escolhe a linha do envio" "LIKE 'omie\\_%') DESC" "LIKE 'omie\\_%') ASC" "M1 M1b"
sabota "sem canonicalizar o pedido" "COALESCE(a.canonical_user_id, u.customer_user_id)" "u.customer_user_id" "M2"
sabota "sem canonicalizar a entrada" "COALESCE(a.canonical_user_id, en.cliente_user_id)" "en.cliente_user_id" "M2b"
sabota "alias revertido vale" "a.alias_user_id = u.customer_user_id AND a.status = 'active'" "a.alias_user_id = u.customer_user_id" "M2"
sabota "D+3 na janela" "p.dia BETWEEN u.dia AND u.dia + 2" "p.dia BETWEEN u.dia AND u.dia + 3" "M4"
sabota "pendente conta como certo" "ELSE 'pendente' END" "ELSE 'certo' END" "M5 M15 M5e M5c"
sabota "sem o faltou no denominador" "      veredito := 'faltou';" "      veredito := 'faltou'; v_saiu := true; CONTINUE;" "M5b M5d M10 M10d M11 M11b M20 M20b"
sabota "universo so com resultado pedido" "AND en.resultado IS DISTINCT FROM 'antiga' " "AND en.resultado = 'pedido' " "M11 M11b M18 M20 M20b M20e M20f"
sabota "sem a regra de um pedido por conta" "WHEN j.max_por_conta > 1 THEN 'varios_pedidos'" "" "M12"
sabota "sem o nivel da outra conta" "WHEN 3 THEN pp.codigo = pa.codigo AND pp.account <> pa.account" "WHEN 3 THEN false" "M6"
sabota "sem o nivel dos candidatos" "ELSE oi.product_id = ANY (l.candidatos) END" "ELSE false END" "M5 M15 M5e M5c"
sabota "servico no denominador" "WHEN 'servico' THEN 'servico_nao_medido'" "WHEN 'servico' THEN 'nao_estava_no_pedido'" "M16"
sabota "antiga no universo" "AND en.resultado IS DISTINCT FROM 'antiga' " " " "M17a M17b M17c M20d"
sabota "desligado no universo" "AND en.motivo IS DISTINCT FROM 'agente_desligado' " " " "M17b M17c M20c"
sabota "nao_pedido no universo" "AND (en.resultado IS DISTINCT FROM 'nao_pedido' OR en.motivo IS NOT NULL)" "" "M17c"
sabota "releitura que falhou fora da conta" "AND (en.resultado IS DISTINCT FROM 'nao_pedido' OR en.motivo IS NOT NULL)" "AND en.resultado IS DISTINCT FROM 'nao_pedido'" "M20 M20b M20e M20f"
sabota "linha residual da releitura que falhou conta" "NOT IN ('nao_lida', 'nao_pedido')" "NOT IN ('nao_lida')" "M20b"
sabota "sem ambiguidade" "abs(o.dia - u.dia) <= 2" "false" "M3 M3b M20f"
sabota "ambiguidade recortada pelo periodo" "WHERE o.cli = u.cli AND" "WHERE o.dia BETWEEN p_de AND p_ate AND o.cli = u.cli AND" "M3b"
sabota "item casa mais de uma vez" "v_itens_usados := v_itens_usados || v_item.id;" "" "M1 M1d M2 M2b M3c M4 M4b M5 M15 M5e M5c M6 M6b M10 M10b M10c M10d M10e M12 M16 M17a M17b M17c M18"
sabota "quantidade igual nao tem prioridade" "WHEN 1 THEN oi.product_id = l.product_id AND oi.quantity = l.quantidade" "WHEN 1 THEN false" "M1 M1d M2 M2b M3c M4 M4b M6b M10 M10c M10d M10e M12 M16 M17a M17b M17c M18"
sabota "linha de versao antiga conta" "li.entrada_id = e.id AND li.versao = e.versao" "li.entrada_id = e.id" "M10e"
sabota "linha residual de entrada nao lida conta" "NOT IN ('nao_lida', 'nao_pedido')" "NOT IN ('nao_pedido')" "M11b"
sabota "sem_candidato consome o item" "ELSE li.pendencia IN ('empresa', 'produto') END" "ELSE li.product_id IS NULL END" "M5d"
sabota "sem preferir o item menos disputado" "ORDER BY CASE WHEN v_passo = 4 THEN" "ORDER BY CASE WHEN false THEN" "M5e"
sabota "pedido sem itens entra na conta" "WHEN j.sem_itens THEN 'pedido_sem_itens'" "" "M1c"
sabota "dia da entrada em UTC" "(en.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')" "(en.primeira_mensagem_em AT TIME ZONE 'UTC')" "M4b"
sabota "candidatos sem prioridade" "ORDER BY cardinality(li.candidatos), li.ordem" "ORDER BY li.ordem" "M5c"
# o relatório tem dente: a mutação é no SQL dele, contra o mesmo banco rel
REL_ORIG="$REPO_ROOT/db/consultas/agente-pedido-sombra.sql"
sabota_rel() { # nome, de, para, linha do relatório, valor certo (tem de mudar)
  SN=$((SN+1)); local v
  DE="$2" PARA="$3" python3 - "$REL_ORIG" "$DIR/rel$SN.sql" <<'PY'
import os, sys
s = open(sys.argv[1], encoding="utf-8").read(); de = os.environ["DE"]
if s.count(de) != 1: sys.exit(f"SABOTAGEM_SEM_ALVO: {s.count(de)} ocorrencias de [{de}]")
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(de, os.environ["PARA"]))
PY
  v="$(sql "${6:-rel}" -c "SET ROLE claude_ro" -f "$DIR/rel$SN.sql" 2>&1 | grep -F "$4" | head -1 || true)"
  if [ -n "$v" ] && [ "$v" != "$5" ]; then ok "S$SN relatorio: $1 -> $v"; else nok "S$SN relatorio: $1 nao mudou [$v]"; fi; }
sabota_rel "servico no denominador" "WHERE veredito IS NOT NULL AND veredito <> 'servico_nao_medido') AS n" "WHERE veredito IS NOT NULL) AS n" "acerto por linha|" "acerto por linha|10|11|90.9%"
sabota_rel "perdido so olha o periodo" "e.dia FROM todas s" "e.dia FROM linhas s" "pedido perdido" "$(linha 'pedido perdido')"
sabota_rel "corte por hoje, sem a sincronizacao" "c.dia - 3 AS ate" "l.hoje - 3 AS ate" "acerto por linha|" "acerto por linha|0|0|(nulo)" r14
# uma condição da prova por vez; o valor certo é o corte recuado
Z="acerto por linha|0|0|(nulo)"
sabota_rel "a carga com cursor prova" "AND f.results ->> 'use_cursor' IS NULL" "" "acerto por linha|" "$Z" r18
sabota_rel "a chamada de pessoa prova" "AND f.triggered_by = 'cron'" "" "acerto por linha|" "$Z" r19
sabota_rel "desconto ilegivel prova" "f.results ->> 'pedidosDescontoIlegivel' IS DISTINCT FROM '0' OR" "" "acerto por linha|" "$Z" r20
sabota_rel "quantidade ilegivel prova" "OR f.results ->> 'pedidosQuantidadeIlegivel' IS DISTINCT FROM '0'" "" "acerto por linha|" "$Z" r21
sabota_rel "pedido sem codigo prova" "AND NOT s.sem_codigo" "" "acerto por linha|" "$Z" r30
sabota_rel "pedido sem item prova" "AND NOT s.sem_item" "" "acerto por linha|" "$Z" r31
sabota_rel "item sem codigo prova" "AND NOT s.item_sem_codigo" "" "acerto por linha|" "$Z" r33
sabota_rel "divergente prova" "AND NOT s.divergente" "" "acerto por linha|" "$Z" r34
sabota_rel "sem item nulo vira zero" "f.results ->> 'pedidosSemItem' IS" "COALESCE(f.results ->> 'pedidosSemItem', '0') IS" "acerto por linha|" "$Z" r32
sabota_rel "contador ausente vira zero" "f.results ->> 'pedidosDescontoIlegivel' IS" "COALESCE(f.results ->> 'pedidosDescontoIlegivel', '0') IS" "acerto por linha|" "$Z" r22
sabota_rel "pedido que falhou prova" "WHERE NOT s.falhou AND" "WHERE" "acerto por linha|" "$Z" r23
sabota_rel "execucao incompleta prova" "AND f.results ->> 'complete' = 'true'" "" "acerto por linha|" "$Z" r12
sabota_rel "so a oben decide o corte" "ARRAY['oben', 'colacor']" "ARRAY['oben']" "acerto por linha|" "$Z" r14
sabota_rel "a releitura tardia fecha o buraco" "d.dia + 1 AND d.dia + 5" "d.dia + 1 AND d.dia + 30" "acerto por linha|" "$Z" r24
sabota_rel "uma execucao boa basta" "+ 5) < 2" "+ 5) < 1" "acerto por linha|" "$Z" r28
sabota_rel "so procura buraco recente" "generate_series(0, l.hoje - l.desde)" "generate_series(GREATEST(0, l.hoje - l.desde - 11), l.hoje - l.desde)" "acerto por linha|" "$Z" r29
sabota_rel "a sincronizacao do proprio dia fecha o dia" "d.dia + 1 AND d.dia + 5" "d.dia AND d.dia + 5" "periodo: primeiro dia sem prova dos pedidos, colacor" "$(relat r14 sombra | grep -F 'sem prova dos pedidos, colacor')" r14
sabota_rel "pedido sem cliente nao avisa" "f.results ->> 'skippedNoClient' IS DISTINCT FROM '0'" "false" "contador: sem cliente" "$(aviso r27 | tr ';' '\n' | grep 'sem cliente')" r27
sabota_rel "a releitura que falhou tambem no pedido perdido" " AND NOT EXISTS (SELECT 1 FROM todas s WHERE s.entrada_id = e.id)" "" "pedido perdido" "$(grep -F 'pedido perdido' "$DIR/r16.log")" releitura
# a PÓS tem dente: abrir para o app derruba a aplicação
for G in "GRANT EXECUTE ON FUNCTION public.agente_pedido_sombra_linhas(date, date) TO authenticated;" "GRANT SELECT ON public.agente_pedido_sombra_pedido TO anon;" "ALTER VIEW public.agente_pedido_sombra_pedido RESET (security_invoker);"; do
  SN=$((SN+1)); G="$G" python3 - "$MIG" "$DIR/s$SN.sql" <<'PY'
import os, sys
s = open(sys.argv[1], encoding="utf-8").read(); assert s.count("DO $pos$") == 1
open(sys.argv[2], "w", encoding="utf-8").write(s.replace("DO $pos$", os.environ["G"] + "\nDO $pos$"))
PY
  clona base "s$SN"
  case "$(aplicar "s$SN" "$DIR/s$SN.sql")" in *POS_AGENTE_SOMBRA_FALHOU*) ok "S$SN a POS derruba: ${G%% ON *}";; *) nok "S$SN a POS deixou passar: $G";; esac
done

# e a da releitura: papel a mais, inclusive o que o REVOKE nao nomeia e ja executava antes
sql postgres -c "CREATE ROLE terceiro NOLOGIN" >/dev/null
for P in authenticated terceiro; do
  SN=$((SN+1)); clona real "s$SN"
  if [ "$P" = terceiro ]; then cp "$REL" "$DIR/s$SN.sql"; sql "s$SN" -c "GRANT EXECUTE ON FUNCTION public.agente_pedido_sombra_linhas(date, date) TO terceiro" >/dev/null
  else P="$P" python3 - "$REL" "$DIR/s$SN.sql" <<'PY'
import os, sys
s = open(sys.argv[1], encoding="utf-8").read(); assert s.count("DO $pos$") == 1
open(sys.argv[2], "w", encoding="utf-8").write(s.replace("DO $pos$", "GRANT EXECUTE ON FUNCTION public.agente_pedido_sombra_linhas(date, date) TO " + os.environ["P"] + ";\nDO $pos$"))
PY
  fi
  case "$(aplicar "s$SN" "$DIR/s$SN.sql")" in *POS_SOMBRA_RELEITURA_FALHOU*acesso*) ok "S$SN a POS da releitura derruba: $P";; *) nok "S$SN a POS da releitura deixou passar: $P";; esac
done

echo "RESULTADO PASS=$PASS FAIL=$FAIL (controles $CONTROLE, sabotagens $SN)"
[ "$FAIL" = 0 ] && [ "$PASS" = $((CONTROLE + SN)) ]
