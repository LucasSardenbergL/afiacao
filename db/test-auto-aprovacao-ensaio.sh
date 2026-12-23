#!/usr/bin/env bash
# Prova PG17 do ENSAIO da autoaprovação com teto (20261223210000). LOCALE_TESTE=pt_BR.UTF-8 roda no outro locale.
# Régua = corpo vivo de produção (db/fixtures/auto-aprovavel-prod.sql). A propriedade central: o ensaio REGISTRA e não
# altera pedido nenhum. Depois da suíte verde, uma sabotagem por guarda; cada uma exige vermelho SÓ no caso dela.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
RODADA="$(mktemp -d /tmp/ensaio-auto.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5501}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prova
P() { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prova -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261223210000_reposicao_auto_aprovacao_ensaio_teto.sql"
sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$RODADA/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
P -q --single-transaction -f "$RODADA/snap.sql" >/dev/null
P -q -f "$REPO_ROOT/db/fixtures/auto-aprovavel-prod.sql" >/dev/null
P -q >/dev/null <<'SQL'
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO authenticated;
-- o snapshot é anterior a estas colunas de produção
ALTER TABLE public.pedido_compra_item ADD COLUMN IF NOT EXISTS politica_wp_id bigint;
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS cancelamento_pos_disparo_em timestamptz;
-- cron mínimo: upsert por nome, como o pg_cron
CREATE OR REPLACE FUNCTION cron.schedule(p_nome text, p_sched text, p_cmd text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v bigint; BEGIN
  DELETE FROM cron.job WHERE jobname = p_nome;
  INSERT INTO cron.job(jobid, jobname, schedule, command, active) VALUES ((SELECT coalesce(max(jobid),0)+1 FROM cron.job), p_nome, p_sched, p_cmd, true) RETURNING jobid INTO v;
  RETURN v; END $$;
SET session_replication_role = replica;
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-0000000000a1'),('00000000-0000-0000-0000-0000000000f1');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-0000000000a1','master'),('00000000-0000-0000-0000-0000000000f1','employee');
INSERT INTO public.company_config(key, value) VALUES ('reposicao_alerta_pedido_fornecedor_ilike','%SAYERLACK%'),
 ('reposicao_auto_aprovacao_delta_max','0.30'),('reposicao_auto_aprovacao_cooldown_falha_horas','48'),
 ('reposicao_auto_aprovacao_ativa','false') ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
CREATE SCHEMA prova;
CREATE FUNCTION prova.pedido(p_grupo text, p_status text, p_ciclo date, p_valor numeric, p_quando timestamptz DEFAULT now(),
  p_sku text DEFAULT NULL, p_empresa text DEFAULT 'OBEN', p_forn text DEFAULT 'SAYERLACK SA') RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v bigint; BEGIN
  INSERT INTO public.pedido_compra_sugerido(empresa, fornecedor_nome, grupo_codigo, data_ciclo, status, valor_total, tipo_ciclo, num_skus, criado_em, aprovado_em)
  VALUES (p_empresa, p_forn, p_grupo, p_ciclo, p_status, p_valor, 'normal', 1, p_quando, CASE WHEN p_status='disparado' THEN p_quando END) RETURNING id INTO v;
  INSERT INTO public.pedido_compra_item(pedido_id, sku_codigo_omie, sku_descricao, qtde_sugerida, qtde_final, preco_unitario)
  VALUES (v, coalesce(p_sku, p_grupo), 'produto', 10, 10, p_valor/10);
  RETURN v; END $$;
CREATE FUNCTION prova.historico(p_grupo text, p_valor numeric, p_n int DEFAULT 3) RETURNS void LANGUAGE sql AS $$
  SELECT prova.pedido(p_grupo,'disparado',current_date-20-g, p_valor, now()-make_interval(days=>20+g)) FROM generate_series(1,p_n) g $$;
SQL
aplica() { P -q --single-transaction -f "$MIG" >"$RODADA/mig.out" 2>&1 || { cat "$RODADA/mig.out"; return 1; }; }
aplica; aplica

cat > "$RODADA/suite.sql" <<'SQL'
\set QUIET on
BEGIN;
SET LOCAL session_replication_role = replica;
CREATE TEMP TABLE res(caso text, veio text, quero text);
GRANT ALL ON res TO authenticated;
SELECT set_config('p.x','',true) \g /dev/null
-- pendentes de hoje, um grupo por caso
SELECT prova.historico(g, 1000) FROM unnest(ARRAY['ok','teto','caro','zumbi','wp','sempreco','aposta','recria','limite']) g \g /dev/null
SELECT prova.historico('poucos', 1000, 2) \g /dev/null
SELECT prova.historico('limite', 3000) \g /dev/null
DELETE FROM pedido_compra_sugerido WHERE grupo_codigo='limite' AND valor_total=1000;
SELECT prova.historico('teto', 9000) \g /dev/null
DELETE FROM pedido_compra_sugerido WHERE grupo_codigo='teto' AND valor_total=1000;
SELECT prova.pedido('ok','pendente_aprovacao',current_date,1100), prova.pedido('teto','pendente_aprovacao',current_date,3000.10),
 prova.pedido('limite','pendente_aprovacao',current_date,3000), prova.pedido('caro','pendente_aprovacao',current_date,1400),
 prova.pedido('poucos','pendente_aprovacao',current_date,900), prova.pedido('zumbi','pendente_aprovacao',current_date,900),
 prova.pedido('zumbi','pendente_aprovacao',current_date-1,900), prova.pedido('wp','pendente_aprovacao',current_date,900),
 prova.pedido('sempreco','pendente_aprovacao',current_date,900), prova.pedido('aposta','pendente_aprovacao',current_date,900),
 prova.pedido('recria','pendente_aprovacao',current_date,800),
 prova.pedido('ok','pendente_aprovacao',current_date,900,now(),NULL,'COLACOR'), prova.pedido('ok','pendente_aprovacao',current_date,900,now(),NULL,'OBEN','OUTRO') \g /dev/null
UPDATE pedido_compra_item SET politica_wp_id=1 WHERE pedido_id IN (SELECT id FROM pedido_compra_sugerido WHERE grupo_codigo='wp' AND status='pendente_aprovacao');
UPDATE pedido_compra_item SET preco_unitario=NULL WHERE pedido_id IN (SELECT id FROM pedido_compra_sugerido WHERE grupo_codigo='sempreco');
UPDATE pedido_compra_item SET modo_promocao='forward_buying' WHERE pedido_id IN (SELECT id FROM pedido_compra_sugerido WHERE grupo_codigo='aposta' AND status='pendente_aprovacao');
CREATE TEMP TABLE foto AS SELECT md5((SELECT string_agg(p::text,'|' ORDER BY id) FROM pedido_compra_sugerido p)||(SELECT string_agg(i::text,'|' ORDER BY id) FROM pedido_compra_item i)) h, (SELECT count(*) FROM fin_alertas) al;
INSERT INTO res SELECT 'avalia só OBEN Sayerlack', reposicao_auto_aprovacao_ensaio_tick()::text, '10';
INSERT INTO res SELECT 'nenhum pedido muda', (h = md5((SELECT string_agg(p::text,'|' ORDER BY id) FROM pedido_compra_sugerido p)||(SELECT string_agg(i::text,'|' ORDER BY id) FROM pedido_compra_item i)) AND al=(SELECT count(*) FROM fin_alertas))::text, 'true' FROM foto;
INSERT INTO res SELECT 'grupo '||g, coalesce((SELECT coalesce(ultimo_motivo,'APROVARIA') FROM reposicao_auto_aprovacao_ensaio WHERE grupo_codigo=g AND empresa='OBEN'),'sem linha'), q FROM (VALUES
 ('ok','APROVARIA'),('limite','APROVARIA'),('recria','APROVARIA'),('teto','a regra aprovaria, acima do teto'),('zumbi','mais de um pedido pendente no grupo'),('wp','item decidido pela política WP'),
 ('sempreco','item com preço/qtde inválido'),('poucos','menos de 3 compras de referência do grupo em 90d')) v(g,q);
INSERT INTO res SELECT 'grupo caro', (ultimo_motivo LIKE 'acima do típico:%')::text, 'true' FROM reposicao_auto_aprovacao_ensaio WHERE grupo_codigo='caro';
INSERT INTO res SELECT 'grupo aposta', (ultimo_motivo LIKE 'item em forward_buying%')::text, 'true' FROM reposicao_auto_aprovacao_ensaio WHERE grupo_codigo='aposta';
INSERT INTO res SELECT 'foto', concat_ws('/',round(pedido_valor),round(mediana),teto,sku,qtde,round(preco,2),dentro_do_teto), '1100/1000/3000/ok/10/110.00/t' FROM reposicao_auto_aprovacao_ensaio_item WHERE grupo_codigo='ok';
INSERT INTO res SELECT 'só o que a regra aprova vira item', string_agg(grupo_codigo||'='||dentro_do_teto, ',' ORDER BY grupo_codigo), 'limite=true,ok=true,recria=true,teto=false' FROM reposicao_auto_aprovacao_ensaio_item;
-- a geração apaga e recria o pedido, maior: recusa entra no denominador, a foto anterior fica
DELETE FROM pedido_compra_sugerido WHERE grupo_codigo='recria' AND status='pendente_aprovacao';
SELECT prova.pedido('recria','pendente_aprovacao',current_date,2900) AS rec \gset
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
INSERT INTO res SELECT 'recriado', concat_ws('/',avaliacoes,aprovaria,round(menor_valor),round(maior_valor),ultimo_motivo LIKE 'acima do típico%'), '2/1/800/2900/t' FROM reposicao_auto_aprovacao_ensaio WHERE grupo_codigo='recria';
CREATE FUNCTION pg_temp.itens(g text) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(sku||':'||dentro_do_teto, ',' ORDER BY id) FROM reposicao_auto_aprovacao_ensaio_item WHERE grupo_codigo=g $$;
UPDATE reposicao_auto_aprovacao_ensaio_item SET aprovaria_em = now()-interval '2 hours';
-- elegível outra vez no mesmo dia, com um SKU novo: só o novo entra
UPDATE pedido_compra_item SET preco_unitario=60 WHERE pedido_id=:rec;
INSERT INTO pedido_compra_item(pedido_id, sku_codigo_omie, sku_descricao, qtde_sugerida, qtde_final, preco_unitario) VALUES (:rec,'novo','produto',10,10,60);
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
INSERT INTO res VALUES ('só o SKU novo entra', pg_temp.itens('recria'), 'recria:true,novo:true');
-- compra parcial não reabre; compra que cobre a foto reabre
SELECT prova.pedido('x','disparado',current_date,100,now()-interval '1 hour','recria') AS parc \gset
UPDATE pedido_compra_item SET qtde_final=4 WHERE pedido_id=:parc;
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
INSERT INTO res VALUES ('compra parcial não reabre', pg_temp.itens('recria'), 'recria:true,novo:true');
UPDATE pedido_compra_item SET qtde_final=10 WHERE pedido_id=:parc;
SAVEPOINT s; UPDATE pedido_compra_sugerido SET cancelamento_pos_disparo_em=now() WHERE id=:parc;
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
SELECT pg_temp.itens('recria') AS canc \gset
ROLLBACK TO s; INSERT INTO res VALUES ('compra cancelada não reabre', :'canc', 'recria:true,novo:true');
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
INSERT INTO res VALUES ('compra que cobre reabre', pg_temp.itens('recria'), 'recria:true,novo:true,recria:true');
-- foto acima do teto não esconde a que cabe; e 7 dias depois o SKU volta a contar
UPDATE pedido_compra_item SET preco_unitario=290 WHERE pedido_id IN (SELECT id FROM pedido_compra_sugerido WHERE grupo_codigo='teto' AND status='pendente_aprovacao');
UPDATE reposicao_auto_aprovacao_ensaio_item SET aprovaria_em = now()-interval '8 days' WHERE grupo_codigo='ok';
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
INSERT INTO res VALUES ('dentro e fora do teto separados', pg_temp.itens('teto'), 'teto:false,teto:true'), ('reabre após 7 dias', pg_temp.itens('ok'), 'ok:true,ok:true');
-- suspensão
SAVEPOINT s; DELETE FROM reposicao_auto_aprovacao_ensaio; DELETE FROM reposicao_auto_aprovacao_ensaio_item;
INSERT INTO fin_alertas(company, tipo, severidade, mensagem) VALUES ('oben','data_health_reposicao_portal_humano','critico','m');
SELECT reposicao_auto_aprovacao_ensaio_tick() \g /dev/null
SELECT (SELECT count(*) FROM reposicao_auto_aprovacao_ensaio_item)||'/'||sum(aprovaria)||'/'||count(*) AS susp FROM reposicao_auto_aprovacao_ensaio \gset
ROLLBACK TO s;
INSERT INTO res VALUES ('suspenso pelo vigia', :'susp', '0/0/10');
-- configuração: desligado cala, inválido grita
SAVEPOINT s; UPDATE company_config SET value='false' WHERE key='reposicao_auto_aprovacao_ensaio_ativo';
SELECT reposicao_auto_aprovacao_ensaio_tick() AS off \gset
ROLLBACK TO s; INSERT INTO res VALUES ('desligado', :'off', '0');
CREATE FUNCTION pg_temp.erro(k text, v text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE e text; BEGIN
  BEGIN UPDATE company_config SET value=v WHERE key=k; PERFORM reposicao_auto_aprovacao_ensaio_tick(); RAISE EXCEPTION 'passou' USING ERRCODE='ZZ999';
  EXCEPTION WHEN SQLSTATE 'ZZ999' THEN e:='passou'; WHEN SQLSTATE '22023' THEN e:='22023'; END; RETURN e; END $$;
INSERT INTO res SELECT 'config '||k||'='||v, pg_temp.erro(k,v), '22023' FROM (VALUES ('reposicao_auto_aprovacao_ensaio_teto','abc'),('reposicao_auto_aprovacao_ensaio_teto','0'),
 ('reposicao_auto_aprovacao_delta_max','30'),('reposicao_auto_aprovacao_cooldown_falha_horas','0'),('reposicao_alerta_pedido_fornecedor_ilike',' ')) c(k,v);
-- view: quantidade comprada em 7 dias, portal à parte. Foto de 10 un. a R$ 5 há 10 dias (v4: há 2)
DELETE FROM reposicao_auto_aprovacao_ensaio_item;
INSERT INTO reposicao_auto_aprovacao_ensaio_item(empresa,fornecedor_nome,grupo_codigo,data_ciclo,aprovaria_em,pedido_id,pedido_valor,teto,sku,qtde,preco)
SELECT 'OBEN','SAYERLACK SA',g,current_date-10,now()-make_interval(days=>CASE g WHEN 'v4' THEN 2 ELSE 10 END),1,50,3000,g,10,5 FROM unnest(ARRAY['v1','v2','v3','v4','v5','v6','v7','v8','v9','v10']) g;
CREATE FUNCTION pg_temp.compra(s text, dias int, q numeric, portal boolean DEFAULT false, st text DEFAULT 'disparado', canc boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$ DECLARE v bigint; BEGIN
  v := prova.pedido('c'||s, st, current_date-dias, 50, now()-make_interval(days=>dias), s);
  UPDATE pedido_compra_sugerido SET aprovado_em=criado_em, importado_portal_em=CASE WHEN portal THEN criado_em END, cancelamento_pos_disparo_em=CASE WHEN canc THEN now() END WHERE id=v;
  UPDATE pedido_compra_item SET qtde_final=q WHERE pedido_id=v; END $$;
SELECT pg_temp.compra('v1',9,10), pg_temp.compra('v2',9,4), pg_temp.compra('v3',1,10), pg_temp.compra('v5',9,10,true), pg_temp.compra('v6',11,10),
 pg_temp.compra('v7',9,10,false,'disparado',true), pg_temp.compra('v8',9,10,false,'cancelado_humano'), pg_temp.compra('v9',9,4), pg_temp.compra('v9',8,10,true),
 pg_temp.compra('v10',9,8), pg_temp.compra('v10',8,8) \g /dev/null
INSERT INTO res SELECT 'view '||q.g, (SELECT concat_ws('/',desfecho,qtde_app,qtde_portal,valor_nao_comprado) FROM v_reposicao_auto_aprovacao_ensaio WHERE sku=q.g), q.w FROM (VALUES
 ('v1','comprou/10/0/0'),('v2','comprou em parte/4/0/30'),('v3','não comprou/0/0/50'),('v4','em aberto/0/0/50'),('v5','conferir: comprado no portal/0/10/0'),
 ('v6','não comprou/0/0/50'),('v7','não comprou/0/0/50'),('v8','não comprou/0/0/50'),('v9','conferir: comprado no portal/4/6/0'),('v10','comprou/10/0/0')) q(g,w);
-- papéis
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000f1","role":"authenticated"}',true) \g /dev/null
INSERT INTO res SELECT 'funcionário não vê', (SELECT count(*) FROM reposicao_auto_aprovacao_ensaio)||'/'||(SELECT count(*) FROM reposicao_auto_aprovacao_ensaio_item)||'/'||(SELECT count(*) FROM v_reposicao_auto_aprovacao_ensaio), '0/0/0';
SELECT set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000a1","role":"authenticated"}',true) \g /dev/null
INSERT INTO res SELECT 'master vê', (SELECT count(*) FROM reposicao_auto_aprovacao_ensaio)||'/'||(SELECT count(*) FROM reposicao_auto_aprovacao_ensaio_item)||'/'||(SELECT count(*) FROM v_reposicao_auto_aprovacao_ensaio), '10/10/10';
RESET ROLE;
\pset format unaligned
\pset tuples_only on
SELECT CASE WHEN veio IS DISTINCT FROM quero THEN 'VERMELHO|' ELSE 'verde|' END||caso||'|'||coalesce(veio,'NULL')||'|'||quero FROM res ORDER BY caso;
ROLLBACK;
SQL
# Duas sessões de verdade: o tick dentro de uma transação ABERTA não segura o pedido, e pedido preso por outro não derruba a rodada.
caso() { if [ "$2" = "$3" ]; then echo "verde|$1|$2|$3"; else echo "VERMELHO|$1|$2|$3"; fi; }
espera() { for _ in $(seq 60); do [ "$(P -qAt -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='segura' AND wait_event='PgSleep'")" = 1 ] && return; sleep 0.1; done; echo "XX sessão não chegou ao sleep" >&2; return 1; }
trava() {
  local r pid
  P -q >/dev/null -c "SET session_replication_role=replica; SELECT prova.historico('par',1000); SELECT prova.pedido('par','pendente_aprovacao',current_date,900)"
  PGAPPNAME=segura P -q -c "BEGIN; SELECT reposicao_auto_aprovacao_ensaio_tick(); SELECT pg_sleep(1.5); ROLLBACK" >/dev/null 2>&1 & pid=$!
  espera; r="$(P -qAt -c "SELECT 'livre' FROM pedido_compra_sugerido WHERE grupo_codigo='par' AND status='pendente_aprovacao' FOR UPDATE NOWAIT" 2>/dev/null || echo preso)"; wait $pid
  caso "ensaio solta o pedido" "$r" livre
  PGAPPNAME=segura P -q -c "BEGIN; SELECT 1 FROM pedido_compra_sugerido WHERE grupo_codigo='par' FOR UPDATE; SELECT pg_sleep(2.5); ROLLBACK" >/dev/null 2>&1 & pid=$!
  espera; r="$(P -qAt -c "SELECT reposicao_auto_aprovacao_ensaio_tick()" -c "SELECT ultimo_motivo FROM reposicao_auto_aprovacao_ensaio WHERE grupo_codigo='par'" 2>/dev/null | paste -sd/ - || true)"; wait $pid
  caso "pedido preso não derruba a rodada" "${r:-erro}" "1/pedido em uso por outra operação"
  P -q >/dev/null -c "SET session_replication_role=replica; DELETE FROM pedido_compra_item; DELETE FROM pedido_compra_sugerido; DELETE FROM reposicao_auto_aprovacao_ensaio; DELETE FROM reposicao_auto_aprovacao_ensaio_item"
}
roda() { P -qAt -f "$RODADA/suite.sql" 2>"$RODADA/s.err" | grep -E '^(VERMELHO|verde)\|' || { cat "$RODADA/s.err" >&2; return 1; }; [ -z "${TRAVA:-}" ] || trava; }
TRAVA=1 roda > "$RODADA/base.txt"; n="$(wc -l < "$RODADA/base.txt" | tr -d ' ')"
if grep -q '^VERMELHO' "$RODADA/base.txt" || [ "$n" -lt 42 ]; then echo "XX base ($n casos)"; grep '^VERMELHO' "$RODADA/base.txt"; cat "$RODADA/s.err"; exit 1; fi
echo "OK base $n/$n"

ok=0; tot=0
sabota() { # nome | regex dos vermelhos esperados | de | para   (sobre o corpo vivo da função ou da view)
  tot=$((tot+1)); local v fora obj="${5:-f}"
  if [ "$obj" = f ]; then P -qAt -c "SELECT pg_get_functiondef('public.reposicao_auto_aprovacao_ensaio_tick()'::regprocedure)" > "$RODADA/o.sql"
  else { echo "CREATE OR REPLACE VIEW public.v_reposicao_auto_aprovacao_ensaio WITH (security_invoker=on) AS"; P -qAt -c "SELECT pg_get_viewdef('public.v_reposicao_auto_aprovacao_ensaio'::regclass)"; } > "$RODADA/o.sql"; fi
  DE="$3" PARA="$4" perl -0pe 'BEGIN{$d=$ENV{DE};$p=$ENV{PARA}} $n=s/\Q$d\E/$p/; END{exit($n?0:9)}' "$RODADA/o.sql" > "$RODADA/m.sql" || { echo "XX $1: trecho não casou"; return; }
  P -q -f "$RODADA/m.sql" >/dev/null
  v="$(roda | grep '^VERMELHO' | cut -d'|' -f2 || true)"; fora="$(printf '%s\n' "$v" | grep -vE "$2" || true)"; aplica
  if [ -n "$v" ] && [ -z "$fora" ]; then ok=$((ok+1)); else echo "XX $1: vermelhos=[$v]"; fi
}
sabota "sem teto" '^(grupo teto)$' 'IF v_valor > v_teto' 'IF false'
sabota "teto exclui o limite" '^grupo limite$' 'IF v_valor > v_teto' 'IF v_valor >= v_teto'
sabota "sem guarda de zumbi" '^(grupo zumbi|só o que)' 'r.pendentes > 1' 'false'
sabota "sem guarda WP" '^(grupo wp|só o que)' 'w.politica_wp_id IS NOT NULL' 'false'
sabota "sem suspensão" '^suspenso' 'WHEN v_suspenso' 'WHEN false'
sabota "sem recorte de empresa" '^(avalia só|suspenso|master vê)' "AND p.empresa = 'OBEN'" ''
sabota "config inválida cala" '^config ' 'RAISE EXCEPTION' 'RETURN 0; RAISE EXCEPTION'
sabota "chave ignorada" '^desligado$' "<> 'true'" "= 'nunca'"
sabota "ensaio aprova de verdade" '^nenhum pedido muda$' 'RETURN v_n;' "UPDATE public.pedido_compra_sugerido SET aprovado_por='x' WHERE grupo_codigo='teto' AND status='pendente_aprovacao'; RETURN v_n;"
sabota "régua ignorada" '^(grupo (caro|poucos|aposta)|recriado|só o que)' "NOT COALESCE((v_elig->>'elegivel')::boolean, false)" 'false'
sabota "repete SKU em aberto" '^(só o SKU novo|compra |dentro e fora|reabre)' "a.aprovaria_em > now() - interval '7 days'" 'false'
sabota "nunca reabre após 7 dias" '^reabre após 7 dias$' "a.aprovaria_em > now() - interval '7 days'" 'true'
sabota "compra parcial reabre" '^compra (parcial|cancelada)' 'a.qtde > (' '0 >= ('
sabota "compra cancelada reabre" '^compra cancelada' 'AND c.cancelamento_pos_disparo_em IS NULL' ''
sabota "compra não reabre" '^compra que cobre' 'AND a.qtde > (' 'AND 0 <= ('
sabota "teto mistura os ensaios" '^dentro e fora' 'AND a.dentro_do_teto = (v_valor <= v_teto)' ''
TRAVA=1 sabota "ensaio segura o pedido" '^ensaio solta' "RAISE EXCEPTION 'solta a trava' USING ERRCODE = 'ZR900';" 'NULL;'
TRAVA=1 sabota "trava derruba a rodada" '^pedido preso' 'lock_not_available OR deadlock_detected' 'deadlock_detected'
sabota "view conta cancelado" '^view v7$' '(p.cancelamento_pos_disparo_em IS NULL)' 'true' v
sabota "view sem limite de 7 dias" '^view v3$' "(p.aprovado_em < (a.aprovaria_em + '7 days'::interval))" 'true' v
sabota "view conta compra anterior" '^view v6$' '(p.aprovado_em >= a.aprovaria_em)' 'true' v
sabota "view conta status cancelado" '^view v8$' "'concluido_recebido'::text" "'concluido_recebido'::text, 'cancelado_humano'::text" v
sabota "portal conta como acerto" '^view v(5|9)$' 'FILTER (WHERE (p.importado_portal_em IS NULL))' '' v
sabota "view ignora a quantidade" '^view v(2|9)$' 'LEAST(c.app, a.qtde) AS qtde_app' 'CASE WHEN c.app > 0 THEN a.qtde ELSE 0::numeric END AS qtde_app' v
[ -z "$(TRAVA=1 roda | grep '^VERMELHO' || true)" ] || { echo "XX base não voltou ao verde"; exit 1; }
echo "RESULTADO CASOS=$n SABOTAGENS=$ok/$tot LOCALE=$LOCALE_TESTE"
[ "$ok" = "$tot" ] && echo ENSAIO_AUTO_OK
