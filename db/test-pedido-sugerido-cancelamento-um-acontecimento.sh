#!/usr/bin/env bash
# Prova PG17 da migration 20261226205000_pedido_sugerido_cancelamento_um_acontecimento.sql (P1 1 e 2 do Codex retroativo de 26/12).
#   bash db/test-pedido-sugerido-cancelamento-um-acontecimento.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5632 bash db/test-pedido-sugerido-cancelamento-um-acontecimento.sh
#
# Roteiro: estado de PRODUÇÃO de hoje (fixture dos corpos vivos + a migration 20261226030100 do gatilho de carimbo) → a
# bateria mostra os dois defeitos → migration 2x → bateria verde → estados que a PRE e a PÓS recusam → sabotagens, uma
# camada por vez. Cada rodada compara a saída INTEIRA com a esperada: quem devia divergir tem a saída exata declarada,
# o resto tem de ficar igual (o controle). Nenhuma rodada espera QUEBROU: erro fora das recusas conhecidas reprova.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/cancel-um-acont.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5631}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261226205000_pedido_sugerido_cancelamento_um_acontecimento.sql"
MIG_GATILHO="$REPO_ROOT/supabase/migrations/20261226030100_pedido_sugerido_carimbo_do_cancelamento.sql"
ANTES="$REPO_ROOT/db/fixtures/pedido-sugerido-cancelamento-prod-antes.sql"

U=00000000-0000-0000-0000-0000000000a1   # compradora logada (bia@empresa.test)
M=00000000-0000-0000-0000-0000000000a2   # master (master@empresa.test)
K=00000000-0000-0000-0000-0000000000a5   # master sem e-mail em auth.users

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<SQL
ALTER DATABASE prove SET timezone = 'UTC';
SET timezone = 'UTC';
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('request.jwt.claim.role', true), '') \$f\$;
CREATE SCHEMA IF NOT EXISTS private;
-- Em prod authenticated tem USAGE em auth e em private, e NÃO lê auth.users.
GRANT USAGE ON SCHEMA auth, private TO authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
INSERT INTO auth.users (id, email) VALUES ('$U', 'bia@empresa.test'), ('$M', 'master@empresa.test'), ('$K', NULL);

CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
  AS \$f\$ SELECT (_user_id IN ('$M', '$K') AND _role = 'master') OR (_user_id = '$U' AND _role = 'employee') \$f\$;
CREATE FUNCTION private.cap_compras_escrever(p_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT p_uid IN ('$U', '$M', '$K') \$f\$;
CREATE FUNCTION private.cap_compras_ler(p_uid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
  AS \$f\$ SELECT p_uid IN ('$U', '$M', '$K') \$f\$;

-- Mesmo recorte de colunas da prova do gatilho (db/test-pedido-sugerido-carimbo-cancelamento.sh); tipos e defaults como em prod.
CREATE TABLE public.pedido_compra_sugerido (
  id bigint PRIMARY KEY, empresa text NOT NULL DEFAULT 'OBEN', status text NOT NULL DEFAULT 'pendente_aprovacao',
  valor_total numeric NOT NULL DEFAULT 0, num_skus integer NOT NULL DEFAULT 0,
  cancelado_por text, cancelado_em timestamptz, justificativa_cancelamento text,
  status_envio_portal text DEFAULT 'nao_aplicavel', portal_proximo_retry_em timestamptz, portal_erro text, portal_protocolo text,
  portal_resposta jsonb, portal_recusa_definitiva_em timestamptz,
  horario_disparo_real timestamptz, omie_pedido_compra_id text, omie_pedido_compra_numero text,
  disparo_claim_em timestamptz, disparo_claim_por text,
  cancelamento_pos_disparo_motivo text, cancelamento_pos_disparo_evidencia text, cancelamento_pos_disparo_por text,
  cancelamento_pos_disparo_em timestamptz, criado_em timestamptz DEFAULT now(), atualizado_em timestamptz DEFAULT now());
CREATE TABLE public.pedido_compra_item (id bigint PRIMARY KEY, pedido_id bigint NOT NULL, sku_codigo_omie text, sku_descricao text,
  qtde_sugerida numeric, qtde_final numeric, preco_unitario numeric);
CREATE TABLE public.reposicao_cancelamento_pos_disparo_audit (id bigserial PRIMARY KEY, pedido_id bigint NOT NULL, status_anterior text NOT NULL,
  status_novo text NOT NULL, motivo text NOT NULL, evidencia text NOT NULL, justificativa text, omie_pedido_compra_id text, valor_total numeric,
  executado_por text NOT NULL, executado_por_uid uuid, executado_em timestamptz NOT NULL DEFAULT now());
CREATE FUNCTION private.registrar_evento_pedido_sugerido(p_pedido_id bigint, p_evento text, p_usuario text, p_detalhe jsonb) RETURNS void
  LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS \$f\$ SELECT \$f\$;

GRANT ALL ON public.pedido_compra_sugerido, public.pedido_compra_item TO authenticated, service_role;
ALTER TABLE public.pedido_compra_sugerido ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_compra_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reposicao_cancelamento_pos_disparo_audit ENABLE ROW LEVEL SECURITY;   -- sem policy: só a RPC DEFINER grava
-- Policies de prod (pg_policies, 2026-12-26).
CREATE POLICY staff_pedido_compra_sugerido_select ON public.pedido_compra_sugerido FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master')) OR (SELECT public.has_role(auth.uid(), 'employee')));
CREATE POLICY staff_pedido_compra_sugerido_update ON public.pedido_compra_sugerido FOR UPDATE TO authenticated
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid())))) WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
SQL
P -q -f "$ANTES" >/dev/null
P -q <<SQL
SET timezone = 'UTC';
-- ACL de prod (has_function_privilege por psql-ro, 2026-12-26): as duas RPCs são de authenticated e service_role; anon não.
REVOKE ALL ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text), public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text), public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) TO authenticated, service_role;
CREATE TRIGGER trg_valida_cancelamento_pos_disparo BEFORE UPDATE ON public.pedido_compra_sugerido
  FOR EACH ROW EXECUTE FUNCTION public.reposicao__valida_cancelamento_pos_disparo();
CREATE TRIGGER trg_veta_cancelamento_com_disparo_pendente BEFORE UPDATE ON public.pedido_compra_sugerido
  FOR EACH ROW EXECUTE FUNCTION public.reposicao__veta_cancelamento_com_disparo_pendente();

-- Semeadura sem usuário (escrita do servidor).
INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em, justificativa_cancelamento) VALUES
  (1, 'pendente_aprovacao', NULL, NULL, NULL),
  (2, 'cancelado_humano', 'ana@empresa.test', '2026-06-01 00:00+00', 'duplicado'),
  (3, 'disparado', NULL, NULL, NULL),
  (4, 'cancelado', 'sistema:dedup', '2026-06-01 00:00+00', 'legado'),
  (6, 'expirado_sem_aprovacao', NULL, NULL, NULL),
  (7, 'split_em_filhos', NULL, NULL, NULL),
  (8, 'pendente_aprovacao', NULL, NULL, NULL),
  (9, 'falha_envio', NULL, NULL, NULL),
  (10, 'cancelada_teste', 'sistema:teste', '2026-06-01 00:00+00', 'futuro');   -- status que só o prefixo cancelad% reconhece
UPDATE public.pedido_compra_sugerido SET omie_pedido_compra_id = 'PO-3', horario_disparo_real = '2026-05-01 00:00+00' WHERE id = 3;
UPDATE public.pedido_compra_sugerido SET status_envio_portal = 'enviado_portal' WHERE id = 8;

-- Retrato do pedido: status, os dois autores, a data, a justificativa, a trilha (nome/uid) da correção pós-disparo e se
-- as três datas (cancelado_em, cancelamento_pos_disparo_em e a da trilha) são a mesma.
CREATE FUNCTION public.t_ped(p_id bigint) RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
  SELECT COALESCE((SELECT status || ' por=' || COALESCE(cancelado_por, 'nulo') || ' em=' ||
    CASE WHEN cancelado_em IS NULL THEN 'nula' WHEN cancelado_em = now() THEN 'agora' WHEN cancelado_em = '2026-06-01 00:00+00' THEN 'semeada'
         ELSE cancelado_em::text END ||
    ' just=' || COALESCE(justificativa_cancelamento, 'nulo') || ' pos=' || COALESCE(cancelamento_pos_disparo_por, 'nulo') ||
    ' trilha=' || COALESCE((SELECT string_agg(a.executado_por || '/' || COALESCE(a.executado_por_uid::text, 'sem-uid'), ',' ORDER BY a.id)
                              FROM reposicao_cancelamento_pos_disparo_audit a WHERE a.pedido_id = p_id), 'nenhuma') ||
    ' datas=' || CASE
      WHEN cancelamento_pos_disparo_em IS NULL AND NOT EXISTS (SELECT 1 FROM reposicao_cancelamento_pos_disparo_audit a WHERE a.pedido_id = p_id) THEN 'sem'
      WHEN cancelamento_pos_disparo_em = cancelado_em
           AND NOT EXISTS (SELECT 1 FROM reposicao_cancelamento_pos_disparo_audit a WHERE a.pedido_id = p_id AND a.executado_em IS DISTINCT FROM cancelado_em) THEN 'iguais'
      ELSE 'DIFEREM' END
    FROM pedido_compra_sugerido WHERE id = p_id), 'sem-linha') \$f\$;
-- Cancela pela RPC e diz o que ela respondeu: ok, ou QUAL recusa (pelo trecho da mensagem), com o autor e a data que ela citou.
CREATE FUNCTION public.t_cancela(p_id bigint, p_usuario text, p_just text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE antes jsonb; depois jsonb; r jsonb; e text; l text;
BEGIN
  -- A linha INTEIRA antes e depois: recusa que regrava qualquer coluna (atualizado_em, portal) aparece como linha=mudou.
  SELECT to_jsonb(p) INTO antes FROM public.pedido_compra_sugerido p WHERE p.id = p_id;
  r := public.cancelar_pedido_sugerido(p_id, p_usuario, p_just); e := r->>'error';
  SELECT to_jsonb(p) INTO depois FROM public.pedido_compra_sugerido p WHERE p.id = p_id;
  l := ' linha=' || CASE WHEN antes IS NOT DISTINCT FROM depois THEN 'igual' ELSE 'mudou' END;
  IF NOT r ? 'error' THEN RETURN 'rpc=' || COALESCE(r->>'status', '?') || l; END IF;
  RETURN 'rpc=erro:' || CASE
    WHEN e LIKE '%estava cancelado%nada foi alterado' THEN 'ja-cancelado quem=' || COALESCE(substring(e from 'cancelado por (.*) em [0-9]'), 'nulo')
                                                        || ' quando=' || COALESCE(substring(e from ' em ([0-9/]+ [0-9:]+) '), 'nulo')
    WHEN e LIKE '%mudou de estado%' THEN 'mudou-de-estado'
    WHEN e LIKE '%foi disparado em%' THEN 'disparado'
    WHEN e LIKE 'envio ao portal em%' THEN 'portal'
    WHEN e LIKE '%encontrado' THEN 'ausente'
    ELSE 'OUTRA' END || l;
END \$f\$;
-- Corrige pela RPC. Só reconhece as recusas ESPERADAS (SQLSTATE + marca ASCII do ramo); o resto relança.
CREATE FUNCTION public.t_corrige(p_id bigint, p_usuario text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE r jsonb;
BEGIN
  r := public.corrigir_cancelamento_pos_disparo(p_id, p_usuario, 'po_excluido_no_omie', 'PO-3 excluido', 'j');
  RETURN 'rpc=' || COALESCE(r->>'status', '?');
EXCEPTION WHEN SQLSTATE 'P0001' OR SQLSTATE '42501' OR SQLSTATE '40001' THEN
  IF SQLSTATE = '40001' AND SQLERRM LIKE '[CANCEL-POS-DISPARO-AUTOR]%' THEN RETURN 'recusou:AUTOR'; END IF;
  IF SQLSTATE = '42501' AND SQLERRM LIKE '[CANCEL-POS-DISPARO-FORBIDDEN]%' THEN RETURN 'recusou:FORBIDDEN'; END IF;
  IF SQLSTATE = 'P0001' AND SQLERRM LIKE '[CANCEL-POS-DISPARO-USUARIO]%' THEN RETURN 'recusou:USUARIO'; END IF;
  IF SQLSTATE = 'P0001' AND SQLERRM LIKE '[CANCEL-POS-DISPARO-ESTADO]%' THEN RETURN 'recusou:ESTADO'; END IF;
  IF SQLSTATE = 'P0001' AND SQLERRM LIKE '[CANCEL-POS-DISPARO-SEM-EVIDENCIA]%' THEN RETURN 'recusou:SEM-EVIDENCIA'; END IF;
  RAISE;
END \$f\$;
SQL
# O estado de produção de HOJE inclui o gatilho de carimbo (migration 20261226030100, aplicada em 26/12).
P -q --single-transaction -f "$MIG_GATILHO" >/dev/null

# caso <nome> <uid|svc> <sql; a ÚLTIMA instrução devolve o retrato>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
caso() {
  local nome="$1" uid="$2" sql="$3" out papel=authenticated
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
SET LOCAL timezone = 'UTC';
SELECT pg_catalog.set_config('request.jwt.claim.sub', '$uid', true), pg_catalog.set_config('request.jwt.claim.role', '$papel', true) \gset x_
SET LOCAL ROLE $papel;
$sql
ROLLBACK;
SQL
)"; then :; else out="QUEBROU"; fi
  echo "$nome|$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')" >> "$SAIDA"
}
can() { echo "SELECT public.t_cancela($1, '$2', '$3'); SELECT public.t_ped($1);"; }
cor() { echo "SELECT public.t_corrige($1, '$2'); SELECT public.t_ped($1);"; }

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── P1-1: pedido já cancelado (automático ou humano) não é regravado por ninguém ──
  caso automatico_recancelado_logado   "$U" "$(can 4 chefe@empresa.test 'de novo')"
  caso automatico_recancelado_servidor svc  "$(can 4 robo 'de novo')"
  caso humano_recancelado              "$U" "$(can 2 chefe@empresa.test 'de novo')"
  caso prefixo_recancelado             "$U" "$(can 10 chefe@empresa.test 'de novo')"
  # ── controles do cancelamento: o que era cancelável segue cancelável, o que era recusado segue recusado ──
  caso pendente_cancela                "$U" "$(can 1 chefe@empresa.test motivo)"
  caso expirado_cancela                "$U" "$(can 6 chefe@empresa.test motivo)"
  caso split_cancela                   "$U" "$(can 7 chefe@empresa.test motivo)"
  caso falha_envio_cancela             "$U" "$(can 9 chefe@empresa.test motivo)"
  caso servidor_cancela_pendente       svc  "$(can 1 robo motivo)"
  caso disparado_recusa                "$U" "$(can 3 chefe@empresa.test motivo)"
  caso portal_recusa                   "$U" "$(can 8 chefe@empresa.test motivo)"
  caso inexistente_recusa              "$U" "$(can 999 chefe@empresa.test motivo)"
  # ── P1-2: a correção pós-disparo grava UM autor nos três lugares ──
  caso master_corrige_nome_falso       "$M" "$(cor 3 chefe@empresa.test)"
  caso master_sem_email_corrige        "$K" "$(cor 3 chefe@empresa.test)"
  # ── controles da correção ──
  caso master_corrige_nome_verdadeiro  "$M" "$(cor 3 master@empresa.test)"
  caso servidor_corrige_rotulado       svc  "$(cor 3 sistema:varredura_portal)"
  caso master_usuario_vazio            "$M" "$(cor 3 '')"
  caso compradora_nao_corrige          "$U" "$(cor 3 chefe@empresa.test)"
  caso master_corrige_pendente         "$M" "$(cor 1 chefe@empresa.test)"
}

SEM=" pos=nulo trilha=nenhuma datas=sem"
JA="rpc=erro:ja-cancelado"
cat > "$RODADA/esperado.txt" <<EOF
automatico_recancelado_logado|$JA quem=sistema:dedup quando=31/05/2026 21:00 linha=igual cancelado por=sistema:dedup em=semeada just=legado$SEM
automatico_recancelado_servidor|$JA quem=sistema:dedup quando=31/05/2026 21:00 linha=igual cancelado por=sistema:dedup em=semeada just=legado$SEM
humano_recancelado|$JA quem=ana@empresa.test quando=31/05/2026 21:00 linha=igual cancelado_humano por=ana@empresa.test em=semeada just=duplicado$SEM
prefixo_recancelado|$JA quem=sistema:teste quando=31/05/2026 21:00 linha=igual cancelada_teste por=sistema:teste em=semeada just=futuro$SEM
pendente_cancela|rpc=ok linha=mudou cancelado_humano por=bia@empresa.test em=agora just=motivo$SEM
expirado_cancela|rpc=ok linha=mudou cancelado_humano por=bia@empresa.test em=agora just=motivo$SEM
split_cancela|rpc=ok linha=mudou cancelado_humano por=bia@empresa.test em=agora just=motivo$SEM
falha_envio_cancela|rpc=ok linha=mudou cancelado_humano por=bia@empresa.test em=agora just=motivo$SEM
servidor_cancela_pendente|rpc=ok linha=mudou cancelado_humano por=robo em=agora just=motivo$SEM
disparado_recusa|rpc=erro:disparado linha=igual disparado por=nulo em=nula just=nulo$SEM
portal_recusa|rpc=erro:portal linha=igual pendente_aprovacao por=nulo em=nula just=nulo$SEM
inexistente_recusa|rpc=erro:ausente linha=igual sem-linha
master_corrige_nome_falso|rpc=ok cancelado_humano por=master@empresa.test em=agora just=j pos=master@empresa.test trilha=master@empresa.test/$M datas=iguais
master_sem_email_corrige|rpc=ok cancelado_humano por=$K em=agora just=j pos=$K trilha=$K/$K datas=iguais
master_corrige_nome_verdadeiro|rpc=ok cancelado_humano por=master@empresa.test em=agora just=j pos=master@empresa.test trilha=master@empresa.test/$M datas=iguais
servidor_corrige_rotulado|rpc=ok cancelado_humano por=sistema:varredura_portal em=agora just=j pos=sistema:varredura_portal trilha=sistema:varredura_portal/sem-uid datas=iguais
master_usuario_vazio|recusou:USUARIO disparado por=nulo em=nula just=nulo$SEM
compradora_nao_corrige|recusou:FORBIDDEN disparado por=nulo em=nula just=nulo$SEM
master_corrige_pendente|recusou:ESTADO pendente_aprovacao por=nulo em=nula just=nulo$SEM
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <linhas "caso|saída exata" dos casos que DEVEM divergir (vazio = nenhum)>
# Monta a saída esperada desta rodada (a verde com essas linhas trocadas) e exige igualdade INTEIRA.
confere() {
  local rotulo="$1" arq="$2" trocas="$3" n
  printf '%s\n' "$trocas" | sed '/^$/d' > "$RODADA/trocas.txt"
  n="$(wc -l < "$RODADA/trocas.txt" | tr -d ' ')"
  # (FILENAME, não NR == FNR: com a lista de trocas vazia o NR == FNR valeria também para o segundo arquivo)
  awk -F'|' 'FILENAME == ARGV[1] { t[$1] = $0; nt++; next } ($1 in t) { print t[$1]; usados++; next } { print }
             END { if (usados + 0 != nt + 0) { print "TROCA-SEM-CASO" } }' "$RODADA/trocas.txt" "$RODADA/esperado.txt" > "$RODADA/esperado-rodada.txt"
  if [ "$n" != "0" ] && cmp -s "$RODADA/esperado.txt" "$RODADA/esperado-rodada.txt"; then
    echo "  ❌ $rotulo — as saídas declaradas são iguais às verdes (a rodada não provaria nada)"; FAIL=$((FAIL+1)); return
  fi
  if cmp -s "$RODADA/esperado-rodada.txt" "$arq"; then
    echo "  ✅ $rotulo — $n caso(s) com a saída declarada, os outros $(( $(wc -l < "$RODADA/esperado.txt") - n )) iguais ao verde"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — saída diferente da declarada:"
    { diff "$RODADA/esperado-rodada.txt" "$arq" || true; } | sed 's/^/      /'
    FAIL=$((FAIL+1))
  fi
}

MISTURA="automatico_recancelado_logado|rpc=ok linha=mudou cancelado_humano por=sistema:dedup em=semeada just=de novo$SEM"
REGRAVA="automatico_recancelado_servidor|rpc=ok linha=mudou cancelado_humano por=robo em=agora just=de novo$SEM"
PREFIXO="prefixo_recancelado|rpc=ok linha=mudou cancelado_humano por=sistema:teste em=semeada just=de novo$SEM"

echo "── ANTES: produção de hoje (os dois P1) ──"
bateria "$RODADA/antes.txt"; confere "estado de producao" "$RODADA/antes.txt" "$MISTURA
$REGRAVA
$PREFIXO
master_corrige_nome_falso|rpc=ok cancelado_humano por=master@empresa.test em=agora just=j pos=chefe@empresa.test trilha=chefe@empresa.test/$M datas=iguais
master_sem_email_corrige|rpc=ok cancelado_humano por=$K em=agora just=j pos=chefe@empresa.test trilha=chefe@empresa.test/$K datas=iguais"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 dos corpos: $(P -qtA -c "SELECT string_agg(proname || '=' || md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('cancelar_pedido_sugerido', 'corrigir_cancelamento_pos_disparo')")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION public.cancelar_pedido_sugerido/,/^\$function\$;/p' "$MIG" > "$RODADA/orig-can.sql"
# shellcheck disable=SC2016
sed -n '/^CREATE OR REPLACE FUNCTION public.corrigir_cancelamento_pos_disparo/,/^\$function\$;/p' "$MIG" > "$RODADA/orig-cor.sql"
[ -s "$RODADA/orig-can.sql" ] && [ -s "$RODADA/orig-cor.sql" ] || { echo "HARNESS VERMELHO: não achei os corpos das funções na migration"; exit 1; }

# recusa <rótulo> <arquivo de migration> <SQL que estraga o estado> <trecho ASCII esperado na recusa> <SQL que desfaz>
recusa() {
  local rotulo="$1" mig="$2" estraga="$3" trecho="$4" desfaz="$5"
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$mig" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
echo "── PRE e PÓS (a migration recusa estado que não é o revisado) ──"
recusa "PRE: cancelar viva com outro corpo" "$MIG" \
  "$(sed "s/-- 0 linhas\./-- zero linhas./" "$RODADA/orig-can.sql")" \
  "PRE: cancelar_pedido_sugerido viva nao e a revisada" "$(cat "$RODADA/orig-can.sql")"
recusa "PRE: corrigir viva com outro corpo" "$MIG" \
  "$(sed "s/-- GATE\./-- PORTAO./" "$RODADA/orig-cor.sql")" \
  "PRE: corrigir_cancelamento_pos_disparo viva nao e a revisada" "$(cat "$RODADA/orig-cor.sql")"
recusa "PRE: sem a funcao do gatilho de carimbo" "$MIG" \
  "ALTER FUNCTION private.pedido_sugerido_carimba_cancelamento() RENAME TO carimba_sumiu" \
  "PRE: private.pedido_sugerido_carimba_cancelamento nao existe" \
  "ALTER FUNCTION private.carimba_sumiu() RENAME TO pedido_sugerido_carimba_cancelamento"
recusa "POS: anon executa o cancelamento" "$MIG" \
  "GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) TO anon" \
  "POS: anon/PUBLIC executam cancelar_pedido_sugerido" \
  "REVOKE EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) FROM anon"
recusa "POS: PUBLIC executa a correcao" "$MIG" \
  "GRANT EXECUTE ON FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) TO PUBLIC" \
  "POS: anon/PUBLIC executam corrigir_cancelamento_pos_disparo" \
  "REVOKE EXECUTE ON FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) FROM PUBLIC"
recusa "POS: gatilho de carimbo desligado" "$MIG" \
  "ALTER TABLE public.pedido_compra_sugerido DISABLE TRIGGER trg_carimba_cancelamento" \
  "POS: public.pedido_compra_sugerido sem o gatilho de carimbo do cancelamento" \
  "ALTER TABLE public.pedido_compra_sugerido ENABLE TRIGGER trg_carimba_cancelamento"
GAT_BOM="CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento()"
recusa "POS: gatilho de carimbo com WHEN (pularia o cancelamento humano)" "$MIG" \
  "CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE ON public.pedido_compra_sugerido FOR EACH ROW WHEN (NEW.status <> 'cancelado_humano') EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento()" \
  "POS: public.pedido_compra_sugerido sem o gatilho de carimbo do cancelamento" "$GAT_BOM"
recusa "POS: gatilho de carimbo so em UPDATE OF de uma coluna" "$MIG" \
  "CREATE OR REPLACE TRIGGER trg_carimba_cancelamento BEFORE INSERT OR UPDATE OF valor_total ON public.pedido_compra_sugerido FOR EACH ROW EXECUTE FUNCTION private.pedido_sugerido_carimba_cancelamento()" \
  "POS: public.pedido_compra_sugerido sem o gatilho de carimbo do cancelamento" "$GAT_BOM"
recusa "PRE: corrigir virou SECURITY INVOKER (a TRAVA nao conserta por baixo)" "$MIG" \
  "ALTER FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) SECURITY INVOKER" \
  "PRE: SECURITY DEFINER fora do revisado" \
  "ALTER FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) SECURITY DEFINER"
sed "s/     v_omie, v_valor, v_quem, v_uid, v_agora);/     v_omie, v_valor, p_usuario, v_uid, v_agora);/" "$MIG" > "$RODADA/mig-outro-corpo.sql"
cmp -s "$MIG" "$RODADA/mig-outro-corpo.sql" && { echo "HARNESS VERMELHO: o sed do corpo diferente não alterou a migration"; exit 1; }
recusa "POS: corpo diferente do provado" "$RODADA/mig-outro-corpo.sql" "SELECT 1" \
  "POS: corrigir_cancelamento_pos_disparo com corpo diferente do provado" "SELECT 1"
P -q --single-transaction -f "$MIG" >/dev/null

# sabota <rótulo> <can|cor|gat> <expressão sed sobre o corpo> <linhas "caso|saída exata" que devem divergir>
sabota() {
  local rotulo="$1" orig="$RODADA/orig-$2.sql" expr="$3" trocas="$4" arq="$RODADA/sab.sql"
  sed "$expr" "$orig" > "$arq"
  if cmp -s "$orig" "$arq"; then
    echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return
  fi
  P -q -f "$arq" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$trocas"
  P -q -f "$orig" >/dev/null
}
echo "── SABOTAGENS (uma camada por vez; cada uma com a saída exata dos casos dela) ──"
sabota "S1 o UPDATE volta a aceitar pedido em 'cancelado' (o P1-1)" can \
  "s/    AND status NOT LIKE 'cancelad%'/    AND status <> 'cancelado_humano'/" "$MISTURA
$REGRAVA
$PREFIXO"
sabota "S1b lista fechada em vez do prefixo (um cancelad% novo escaparia)" can \
  "s/    AND status NOT LIKE 'cancelad%'/    AND status NOT IN ('cancelado', 'cancelado_humano')/" "$PREFIXO"
sabota "S2 a mensagem so reconhece cancelado_humano (o automatico ganharia motivo falso)" can \
  "s/  IF v_status LIKE 'cancelad%' THEN/  IF v_status = 'cancelado_humano' THEN/" \
  "automatico_recancelado_logado|rpc=erro:mudou-de-estado linha=igual cancelado por=sistema:dedup em=semeada just=legado$SEM
automatico_recancelado_servidor|rpc=erro:mudou-de-estado linha=igual cancelado por=sistema:dedup em=semeada just=legado$SEM
prefixo_recancelado|rpc=erro:mudou-de-estado linha=igual cancelada_teste por=sistema:teste em=semeada just=futuro$SEM"
# (a conferência do autor gravado pega a divergência e desfaz tudo: a camada de baixo falha FECHADA)
sabota "S3 o autor pos-disparo volta a ser o texto do navegador" cor \
  "s/cancelamento_pos_disparo_por       = v_quem,/cancelamento_pos_disparo_por       = p_usuario,/" \
  "master_corrige_nome_falso|recusou:AUTOR disparado por=nulo em=nula just=nulo$SEM
master_sem_email_corrige|recusou:AUTOR disparado por=nulo em=nula just=nulo$SEM"
sabota "S4 a trilha volta a gravar o texto do navegador ao lado do uid real" cor \
  "s/     v_omie, v_valor, v_quem, v_uid, v_agora);/     v_omie, v_valor, p_usuario, v_uid, v_agora);/" \
  "master_corrige_nome_falso|rpc=ok cancelado_humano por=master@empresa.test em=agora just=j pos=master@empresa.test trilha=chefe@empresa.test/$M datas=iguais
master_sem_email_corrige|rpc=ok cancelado_humano por=$K em=agora just=j pos=$K trilha=chefe@empresa.test/$K datas=iguais"
# Para quem está logado o gatilho de carimbo já decide cancelado_por; sem usuário, v_quem É p_usuario. Nada muda.
sabota "S5 cancelado_por volta a p_usuario (camada redundante com o gatilho: nada muda)" cor \
  "s/cancelado_por                      = v_quem,/cancelado_por                      = p_usuario,/" ""
sabota "S6 sem o ramo do servidor (o rotulo do sistema se perderia)" cor \
  "s/WHEN v_uid IS NULL THEN p_usuario/WHEN false THEN p_usuario/" \
  "servidor_corrige_rotulado|recusou:SEM-EVIDENCIA disparado por=nulo em=nula just=nulo$SEM"
sabota "S7 sem o id como reserva do e-mail" cor \
  "s/, v_uid::text) END;/, NULL) END;/" \
  "master_sem_email_corrige|recusou:SEM-EVIDENCIA disparado por=nulo em=nula just=nulo$SEM"
# Outra camada: sem o gatilho, o cancelamento comum volta a gravar o texto do navegador; a correção pós-disparo não depende dele.
P -q -c "ALTER TABLE public.pedido_compra_sugerido DISABLE TRIGGER trg_carimba_cancelamento" >/dev/null
bateria "$RODADA/sab.txt"; confere "S8 gatilho de carimbo desligado (so o cancelamento comum depende dele)" "$RODADA/sab.txt" \
  "pendente_cancela|rpc=ok linha=mudou cancelado_humano por=chefe@empresa.test em=agora just=motivo$SEM
expirado_cancela|rpc=ok linha=mudou cancelado_humano por=chefe@empresa.test em=agora just=motivo$SEM
split_cancela|rpc=ok linha=mudou cancelado_humano por=chefe@empresa.test em=agora just=motivo$SEM
falha_envio_cancela|rpc=ok linha=mudou cancelado_humano por=chefe@empresa.test em=agora just=motivo$SEM"
P -q -c "ALTER TABLE public.pedido_compra_sugerido ENABLE TRIGGER trg_carimba_cancelamento" >/dev/null
# O P1 residual do Codex (o gatilho lê o e-mail numa leitura posterior à da RPC): simulado com um gatilho que carimba OUTRO
# autor. A correção logada tem de abortar inteira; o cancelamento comum só mostra o que o gatilho gravou.
# shellcheck disable=SC2016
sed -n '/^CREATE OR REPLACE FUNCTION private.pedido_sugerido_carimba_cancelamento/,/^\$function\$;/p' "$MIG_GATILHO" > "$RODADA/orig-gat.sql"
[ -s "$RODADA/orig-gat.sql" ] || { echo "HARNESS VERMELHO: não achei o corpo do gatilho"; exit 1; }
OUTRO="rpc=ok linha=mudou cancelado_humano por=outro:bia@empresa.test em=agora just=motivo$SEM"
ABORTA="recusou:AUTOR disparado por=nulo em=nula just=nulo$SEM"
sabota "S9 o gatilho carimba um autor diferente do da RPC (a correcao aborta inteira)" gat \
  "s/    NEW.cancelado_por := COALESCE(/    NEW.cancelado_por := 'outro:' || COALESCE(/" \
  "pendente_cancela|$OUTRO
expirado_cancela|$OUTRO
split_cancela|$OUTRO
falha_envio_cancela|$OUTRO
master_corrige_nome_falso|$ABORTA
master_sem_email_corrige|$ABORTA
master_corrige_nome_verdadeiro|$ABORTA"
# Com gatilho e RPC de acordo a conferência não tem o que pegar: sozinha, a falta dela não muda nada (o dente é o S3 e o S9).
sabota "S10 sem a conferencia do autor gravado (camada que so age na divergencia: nada muda)" cor \
  "s/  IF v_gravado IS DISTINCT FROM v_quem OR v_pos IS DISTINCT FROM v_quem THEN/  IF false THEN/" ""

echo "── restaura a migration verdadeira e reconfere ──"
P -q --single-transaction -f "$MIG" >/dev/null
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
