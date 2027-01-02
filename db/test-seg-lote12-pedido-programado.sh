#!/usr/bin/env bash
# Prova PG17 da migration 20270101200300_seg_lote12_pedido_programado_extracao.sql (scanner Lovable, lote 12, F5).
# As três RPCs que a edge pedido-programado-extrair passa a usar: reservar a tentativa (só 'extraindo'/'erro_extracao'),
# gravar itens + cabeçalho numa transação (revalidando estado e tentativa) e marcar erro só pela tentativa vigente.
# Dependência aplicada antes, INTACTA: 20260703090000_pedidos_programados.sql (as tabelas reais).
#
#   bash db/test-seg-lote12-pedido-programado.sh > log 2>&1; rc=$?       (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 bash db/test-seg-lote12-pedido-programado.sh (o 2º idioma)
#   bash db/test-seg-lote12-pedido-programado.sh --falsificar             (controle verde + 1 camada por vez)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_BASE="$REPO_ROOT/supabase/migrations/20260703090000_pedidos_programados.sql"
MIG="$REPO_ROOT/supabase/migrations/20270101200300_seg_lote12_pedido_programado_extracao.sql"
NOME=seg-lote12-pedido-programado

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<VERMELHOS> — todos os IDs (unidos por ",") têm de aparecer como "FAIL <id> " no log sabotado.
  SABOTAGENS="reservar_aceita_ativo:p5_migration_aplica
    reservar_aceita_ativo_sem_pos:p5_reservar_ativo
    gravar_sem_revalidar_sem_pos:p5_gravar_tentativa_superada,p5_gravar_depois_de_ativo,p5_gravar_pedido_cancelado
    gravar_so_confere_status_sem_pos:p5_gravar_tentativa_superada
    gravar_aceita_item_enviado_sem_pos:p5_gravar_itens_ja_enviados
    reservar_sem_prazo_sem_pos:p5_reservar_em_andamento,p5_reservar_quase_vencida
    reservar_nunca_vence_sem_pos:p5_reserva_vencida_supera
    falhar_sem_tentativa_sem_pos:p5_falhar_superada
    falhar_sem_status_sem_pos:p5_falhar_pedido_cancelado
    pre_sem_deriva:p5_pre_deriva
    acl_aberto:p5_migration_aplica
    acl_aberto_sem_pos:p5_acl,p5_funcionario_nao_executa"
  LOGDIR="$(mktemp -d "${TMPDIR:-/tmp}/falsifica-$NOME.XXXXXX")"
  echo "== CONTROLE (locale=${LOCALE_TESTE:-C}) =="
  if ! SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    echo "controle VERMELHO — falsificacao abortada (log: $LOGDIR/controle.log)"; tail -15 "$LOGDIR/controle.log"; exit 1
  fi
  grep -q "^FIM-OK $NOME" "$LOGDIR/controle.log" || { echo "controle sem marcador de fim"; exit 1; }
  echo "OK controle verde ($(grep -c '^PASS ' "$LOGDIR/controle.log") asserts)"
  falhas=0; n_sab=0
  for par in $SABOTAGENS; do
    s="${par%%:*}"; verm="${par#*:}"; n_sab=$((n_sab+1))
    if SABOTAGEM="$s" bash "$0" > "$LOGDIR/$s.log" 2>&1; then
      echo "FALHA $s: suite ficou VERDE"; falhas=$((falhas+1)); continue
    fi
    if ! grep -q "SABOTAGEM ATIVA: $s" "$LOGDIR/$s.log"; then
      echo "FALHA $s: sabotagem NAO aplicou"; falhas=$((falhas+1)); continue
    fi
    faltou=""
    for a in ${verm//,/ }; do
      grep -qF -- "FAIL $a " "$LOGDIR/$s.log" || faltou="$faltou $a"
    done
    if [ -z "$faltou" ]; then
      echo "OK $s: vermelha em [${verm//,/, }]"
    else
      echo "FALHA $s: vermelha, mas NAO em [$faltou ] (log: $LOGDIR/$s.log)"; falhas=$((falhas+1))
    fi
  done
  echo "SABOTAGENS: $((n_sab - falhas)) vermelhas / $falhas falhas"
  [ "$falhas" -eq 0 ] && exit 0 || exit 1
fi

export PGVER=17
# shellcheck disable=SC1091  # caminho resolvido em runtime a partir de REPO_ROOT
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5831}"
LOC="${LOCALE_TESTE:-C}"
export LC_ALL="$LOC" LANG="$LOC"
RODADA="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-$NOME.XXXXXX")"; DATA="$RODADA/data"
MIG_USADA="$RODADA/mig.sql"
# shellcheck disable=SC2329  # invocada via trap
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT

for f in "$MIG" "$MIG_BASE"; do
  [ -f "$f" ] || { echo "FAIL p5_migration_aplica — arquivo ausente: $f"; echo "PASS=0 FAIL=1"; exit 1; }
done
cp "$MIG" "$MIG_USADA"
sabotar() { # $1 = de, $2 = para (literal; padrao ausente = erro)
  python3 -I - "$MIG_USADA" "$1" "$2" <<'PY' || exit 2
import sys
p, de, para = sys.argv[1:]
s = open(p, encoding="utf-8").read()
if de not in s:
    sys.exit("padrao ausente: " + de)
open(p, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
# desarma a PÓS (RAISE vira NOTICE): prova a camada do TESTE sozinha
# (a PRE vai junto: na 2a aplicacao ela veria o corpo sabotado como deriva e esconderia o assert do teste)
sem_pos() { sabotar "RAISE EXCEPTION 'POS FALHOU" "RAISE NOTICE 'POS FALHOU"; sabotar "RAISE EXCEPTION 'PRE FALHOU" "RAISE NOTICE 'PRE FALHOU"; }
case "${SABOTAGEM:-}" in
  "") ;;
  reservar_aceita_ativo)         sabotar "AND (p.status = 'erro_extracao'" "AND (p.status IN ('erro_extracao', 'ativo')" ;;
  reservar_aceita_ativo_sem_pos) sabotar "AND (p.status = 'erro_extracao'" "AND (p.status IN ('erro_extracao', 'ativo')"; sem_pos ;;
  reservar_sem_prazo_sem_pos)    sabotar "OR p.extracao_reservada_em <= pg_catalog.clock_timestamp() - interval '5 minutes')))" "OR true)))"; sem_pos ;;
  reservar_nunca_vence_sem_pos)  sabotar "OR p.extracao_reservada_em <= pg_catalog.clock_timestamp() - interval '5 minutes')))" "OR false)))"; sem_pos ;;
  gravar_sem_revalidar_sem_pos)  sabotar "IF v_status <> 'extraindo' OR v_tentativa IS DISTINCT FROM p_tentativa THEN" "IF false THEN"; sem_pos ;;
  gravar_so_confere_status_sem_pos) sabotar "IF v_status <> 'extraindo' OR v_tentativa IS DISTINCT FROM p_tentativa THEN" "IF v_status <> 'extraindo' THEN"; sem_pos ;;
  gravar_aceita_item_enviado_sem_pos) sabotar "WHERE i.pedido_programado_id = p_pedido_id AND i.envio_id IS NOT NULL) THEN" "WHERE false) THEN"; sem_pos ;;
  falhar_sem_tentativa_sem_pos)  sabotar "AND p.status = 'extraindo' AND p.extracao_tentativa = p_tentativa;" "AND p.status = 'extraindo';"; sem_pos ;;
  falhar_sem_status_sem_pos)     sabotar "AND p.status = 'extraindo' AND p.extracao_tentativa = p_tentativa;" "AND p.extracao_tentativa = p_tentativa;"; sem_pos ;;
  pre_sem_deriva)                sabotar "IF f IS NOT NULL AND (SELECT md5(prosrc)" "IF false AND (SELECT md5(prosrc)" ;;
  acl_aberto)                    sabotar "REVOKE ALL ON FUNCTION public.pedido_programado_extracao_gravar(uuid, uuid, jsonb, jsonb) FROM PUBLIC, anon, authenticated;" "" ;;
  acl_aberto_sem_pos)            sabotar "REVOKE ALL ON FUNCTION public.pedido_programado_extracao_gravar(uuid, uuid, jsonb, jsonb) FROM PUBLIC, anon, authenticated;" ""; sem_pos ;;
  *) echo "sabotagem desconhecida: $SABOTAGEM"; exit 2 ;;
esac
[ -n "${SABOTAGEM:-}" ] && echo "SABOTAGEM ATIVA: $SABOTAGEM"

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null || { echo "initdb falhou"; exit 1; }
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null || { echo "pg_ctl falhou"; exit 1; }
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove || { echo "createdb falhou"; exit 1; }
P()  { "$PGBIN/psql" -X -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U postgres -d prove "$@"; }
Pq() { P -qAt "$@"; }

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS $1"; PASS=$((PASS+1)); else echo "FAIL $1 — obtido [$2] esperado [$3]"; FAIL=$((FAIL+1)); fi; }

# estado <uid|''> <role> <sql> -> SQLSTATE do comando (00000 = executou). O sub-bloco desfaz a escrita que falhou.
estado() {
  local out
  out=$(Pq 2>&1 <<SQL
SET test.uid = '$1';
SET ROLE $2;
DO \$t\$ BEGIN
  EXECUTE \$q\$$3\$q\$;
  RAISE NOTICE 'ESTADO=00000';
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'ESTADO=%', SQLSTATE;
END \$t\$;
SQL
)
  printf '%s\n' "$out" | grep -oE 'ESTADO=[0-9A-Z]{5}' | tail -1 | cut -d= -f2
}
# svc <sql> -> o resultado, rodado como a edge (service_role, sem usuario)
svc() { Pq -c "SET test.role = 'service_role'; SET ROLE service_role; $1" 2>&1 | tail -1; }

echo "=== setup PG17 :$PORT locale=$LOC ==="
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null || { echo "stubs falharam"; exit 1; }
P -q <<'SQL' || { echo "fixture de esquema falhou"; exit 1; }
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
GRANT ALL ON SCHEMA public TO authenticated, anon, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO authenticated, anon, service_role;
CREATE TYPE public.app_role AS ENUM ('master','employee','customer');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$ SELECT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_user_id AND role=_role) $f$;
CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger
  LANGUAGE plpgsql AS $f$ BEGIN NEW.updated_at = now(); RETURN NEW; END $f$;
CREATE TABLE public.omie_products (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), omie_codigo_produto bigint, codigo text,
  descricao text, ativo boolean DEFAULT true, account text DEFAULT 'oben');
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE IF NOT EXISTS storage.buckets (id text PRIMARY KEY, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
CREATE TABLE IF NOT EXISTS storage.objects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
SQL
P -q -f "$MIG_BASE" > "$RODADA/base.log" 2>&1 || { echo "FAIL p5_migration_aplica — a base nao aplicou: $(head -c 400 "$RODADA/base.log")"; echo "PASS=0 FAIL=1"; exit 1; }

echo "=== aplica a migration (2x) ==="
if P -q -1 -f "$MIG_USADA" > "$RODADA/mig1.log" 2>&1; then
  echo "PASS p5_migration_aplica"; PASS=$((PASS+1))
else
  echo "FAIL p5_migration_aplica — $(head -c 600 "$RODADA/mig1.log")"; FAIL=$((FAIL+1))
fi
if P -q -1 -f "$MIG_USADA" > "$RODADA/mig2.log" 2>&1; then
  echo "PASS p5_idempotente"; PASS=$((PASS+1))
else
  echo "FAIL p5_idempotente — $(head -c 400 "$RODADA/mig2.log")"; FAIL=$((FAIL+1))
fi

STAFF=33333333-3333-3333-3333-333333333333
# um pedido por estado; cada um com 1 item solto ("velho") — e o 08, em extração, com 1 item já preso a um envio
ped() { echo "00000000-0000-0000-0000-0000000000$1"; }
P -q <<SQL || { echo "FAIL p5_fixture — fixtures nao entraram"; echo "PASS=$PASS FAIL=$((FAIL+1))"; exit 1; }
INSERT INTO public.user_roles VALUES ('$STAFF', 'employee');
INSERT INTO public.pedidos_programados (id, arquivo_path, status, numero_pedido_compra, erro_motivo, created_by) VALUES
  ('$(ped 01)', 'a.pdf', 'extraindo',     NULL,     NULL,       '$STAFF'),
  ('$(ped 02)', 'b.pdf', 'erro_extracao', NULL,     'pdf ruim', '$STAFF'),
  ('$(ped 03)', 'c.pdf', 'ativo',         'PC-3',   NULL,       '$STAFF'),
  ('$(ped 04)', 'd.pdf', 'concluido',     'PC-4',   NULL,       '$STAFF'),
  ('$(ped 05)', 'e.pdf', 'cancelado',     'PC-5',   NULL,       '$STAFF'),
  ('$(ped 06)', 'f.pdf', 'extraindo',     NULL,     NULL,       '$STAFF'),
  ('$(ped 07)', 'g.pdf', 'extraindo',     NULL,     NULL,       '$STAFF'),
  ('$(ped 08)', 'h.pdf', 'extraindo',     NULL,     NULL,       '$STAFF');
INSERT INTO public.pedidos_programados_envios (id, pedido_programado_id, data_envio) VALUES
  ('00000000-0000-0000-0000-0000000000e1', '$(ped 08)', '2027-02-01');
INSERT INTO public.pedidos_programados_itens (pedido_programado_id, envio_id, codigo_item_cliente, descricao_cliente, quantidade)
SELECT p.id, NULL, 'VELHO', 'item antigo', 1 FROM public.pedidos_programados p;
INSERT INTO public.pedidos_programados_itens (pedido_programado_id, envio_id, codigo_item_cliente, descricao_cliente, quantidade)
VALUES ('$(ped 08)', '00000000-0000-0000-0000-0000000000e1', 'PRESO', 'item ja em envio', 2);
SQL
itens() { Pq -c "SELECT coalesce(string_agg(codigo_item_cliente, ',' ORDER BY codigo_item_cliente), '-') FROM public.pedidos_programados_itens WHERE pedido_programado_id = '$(ped "$1")'"; }
st()    { Pq -c "SELECT status || '|' || coalesce(erro_motivo, '-') || '|' || left((extracao_tentativa IS NOT NULL)::text, 1) FROM public.pedidos_programados WHERE id = '$(ped "$1")'"; }
reserva() { svc "SELECT resultado || '|' || coalesce(status_atual, '-') || '|' || left((tentativa IS NOT NULL)::text, 1) FROM public.pedido_programado_extracao_reservar('$(ped "$1")')"; }
# vence <n> <minutos>: envelhece a reserva do pedido (o prazo da tentativa viva e de 5 minutos)
vence() { P -q -c "UPDATE public.pedidos_programados SET extracao_reservada_em = clock_timestamp() - interval '$2 minutes' WHERE id = '$(ped "$1")'" >/dev/null; }
tent()  { Pq -c "SELECT extracao_tentativa FROM public.pedidos_programados WHERE id = '$(ped "$1")'"; }
CAB='{"numero_pedido_compra":"PC-100","versao":"2","data_emissao_cliente":"2027-01-01","extracao_bruta":{"fonte":"teste"}}'
IT2='[{"codigo_item_cliente":"N1","descricao_cliente":"novo 1","quantidade":3,"preco_pdf":10.5},{"codigo_item_cliente":"N2","descricao_cliente":"novo 2","quantidade":4,"data_entrega_cliente":"2027-03-01"}]'
grava() { svc "SELECT resultado || '|' || itens FROM public.pedido_programado_extracao_gravar('$(ped "$1")', '$2', '$3'::jsonb, '$4'::jsonb)"; }
ZERO=00000000-0000-0000-0000-000000000000

echo "=== reservar: so quem esta em extracao ==="
eq p5_reservar_ativo      "$(reserva 03)/$(st 03)/$(itens 03)" "estado_invalido|ativo|f/ativo|-|f/VELHO"
eq p5_reservar_concluido  "$(reserva 04)/$(st 04)/$(itens 04)" "estado_invalido|concluido|f/concluido|-|f/VELHO"
eq p5_reservar_cancelado  "$(reserva 05)/$(st 05)/$(itens 05)" "estado_invalido|cancelado|f/cancelado|-|f/VELHO"
eq p5_reservar_inexistente "$(svc "SELECT resultado || '|' || left((tentativa IS NULL)::text, 1) FROM public.pedido_programado_extracao_reservar('$ZERO')")" "inexistente|t"
eq p5_reservar_extraindo  "$(reserva 01)/$(st 01)/$(itens 01)" "reservado|extraindo|t/extraindo|-|t/VELHO"
eq p5_reservar_erro       "$(reserva 02)/$(st 02)" "reservado|extraindo|t/extraindo|-|t"

echo "=== gravar: transacao unica, so a tentativa vigente ==="
T1_VELHA="$(tent 01)"
# tentativa viva: a segunda chamada e recusada antes de gastar IA, e a tentativa nao muda
eq p5_reservar_em_andamento "$(reserva 01)/$([ "$(tent 01)" = "$T1_VELHA" ] && echo igual || echo mudou)" "em_andamento|extraindo|f/igual"
vence 01 4
eq p5_reservar_quase_vencida "$(reserva 01)/$([ "$(tent 01)" = "$T1_VELHA" ] && echo igual || echo mudou)" "em_andamento|extraindo|f/igual"
# vencido o prazo (a edge morreu no meio), a reserva nova supera a anterior
vence 01 6
eq p5_reserva_vencida_supera "$(reserva 01)/$([ "$(tent 01)" != "$T1_VELHA" ] && echo mudou || echo igual)" "reservado|extraindo|t/mudou"
eq p5_reserva_carimba_hora "$(Pq -c "SELECT left((extracao_reservada_em > clock_timestamp() - interval '1 minute')::text, 1) FROM public.pedidos_programados WHERE id = '$(ped 01)'")" "t"
eq p5_gravar_tentativa_superada "$(grava 01 "$T1_VELHA" "$CAB" "$IT2")/$(st 01)/$(itens 01)" "tentativa_superada|0/extraindo|-|t/VELHO"
eq p5_gravar_inexistente  "$(grava ff "$T1_VELHA" "$CAB" "$IT2")" "inexistente|0"
# falha no meio (2o item sem quantidade: NOT NULL) desfaz tudo — os itens antigos ficam e o pedido segue em extracao
eq p5_gravar_atomico      "$(estado '' service_role "SELECT * FROM public.pedido_programado_extracao_gravar('$(ped 01)', '$(tent 01)', '$CAB'::jsonb, '[{\"codigo_item_cliente\":\"N1\",\"descricao_cliente\":\"n\",\"quantidade\":1},{\"codigo_item_cliente\":\"N2\",\"descricao_cliente\":\"n\"}]'::jsonb)")/$(st 01)/$(itens 01)" "23502/extraindo|-|t/VELHO"
eq p5_gravar_lista_vazia  "$(estado '' service_role "SELECT * FROM public.pedido_programado_extracao_gravar('$(ped 01)', '$(tent 01)', '$CAB'::jsonb, '[]'::jsonb)")/$(itens 01)" "22023/VELHO"
eq p5_gravar_sem_numero   "$(estado '' service_role "SELECT * FROM public.pedido_programado_extracao_gravar('$(ped 01)', '$(tent 01)', '{\"numero_pedido_compra\":\" \"}'::jsonb, '$IT2'::jsonb)")/$(itens 01)" "22023/VELHO"
eq p5_gravar_sem_tentativa "$(estado '' service_role "SELECT * FROM public.pedido_programado_extracao_gravar('$(ped 01)', NULL, '$CAB'::jsonb, '$IT2'::jsonb)")" "22004"
T1="$(tent 01)"
eq p5_gravar_troca_itens  "$(grava 01 "$T1" "$CAB" "$IT2")/$(itens 01)" "gravado|2/N1,N2"
eq p5_gravar_cabecalho    "$(Pq -c "SELECT concat_ws('|', status, numero_pedido_compra, versao, data_emissao_cliente, extracao_bruta->>'fonte', coalesce(erro_motivo, '-'), extracao_tentativa IS NULL AND extracao_reservada_em IS NULL) FROM public.pedidos_programados WHERE id = '$(ped 01)'")" "ativo|PC-100|2|2027-01-01|teste|-|t"
eq p5_gravar_colunas_do_item "$(Pq -c "SELECT concat_ws('|', quantidade, preco_pdf, coalesce(data_entrega_cliente::text, '-')) FROM public.pedidos_programados_itens WHERE pedido_programado_id = '$(ped 01)' AND codigo_item_cliente = 'N1'")" "3|10.5|-"
# a mesma tentativa de novo, com o pedido ja ativo: nada muda
eq p5_gravar_depois_de_ativo "$(grava 01 "$T1" '{"numero_pedido_compra":"PC-OUTRO"}' "$IT2")/$(Pq -c "SELECT numero_pedido_compra FROM public.pedidos_programados WHERE id = '$(ped 01)'")/$(itens 01)" "tentativa_superada|0/PC-100/N1,N2"
# pedido cancelado durante a extracao (a tentativa continua gravada, o estado nao e mais 'extraindo')
reserva 06 >/dev/null; T6="$(tent 06)"
P -q -c "UPDATE public.pedidos_programados SET status = 'cancelado' WHERE id = '$(ped 06)'" >/dev/null
eq p5_gravar_pedido_cancelado "$(grava 06 "$T6" "$CAB" "$IT2")/$(Pq -c "SELECT status FROM public.pedidos_programados WHERE id = '$(ped 06)'")/$(itens 06)" "tentativa_superada|0/cancelado/VELHO"
# pedido com item ja enviado ao Omie: regravar o PDF inteiro o deixaria livre para novo envio — recusa, nada muda
reserva 08 >/dev/null
eq p5_gravar_itens_ja_enviados "$(grava 08 "$(tent 08)" "$CAB" "$IT2")/$(st 08)/$(itens 08)" "itens_ja_enviados|0/extraindo|-|t/PRESO,VELHO"

echo "=== falhar: so a tentativa vigente marca erro ==="
# pedido cancelado durante a extracao, com a tentativa ainda gravada: o erro nao o tira de 'cancelado'
eq p5_falhar_pedido_cancelado "$(svc "SELECT public.pedido_programado_extracao_falhar('$(ped 06)', '$T6', 'erro tardio')")/$(Pq -c "SELECT status || '|' || coalesce(erro_motivo, '-') FROM public.pedidos_programados WHERE id = '$(ped 06)'")" "f/cancelado|-"
eq p5_falhar_depois_de_ativo "$(svc "SELECT public.pedido_programado_extracao_falhar('$(ped 01)', '$T1', 'erro tardio')")/$(st 01)" "f/ativo|-|f"
reserva 07 >/dev/null; T7_VELHA="$(tent 07)"; vence 07 6; reserva 07 >/dev/null
eq p5_falhar_superada     "$(svc "SELECT public.pedido_programado_extracao_falhar('$(ped 07)', '$T7_VELHA', 'erro da tentativa velha')")/$(st 07)" "f/extraindo|-|t"
eq p5_falhar_vigente      "$(svc "SELECT public.pedido_programado_extracao_falhar('$(ped 07)', '$(tent 07)', 'pdf ilegivel')")/$(st 07)/$(itens 07)" "t/erro_extracao|pdf ilegivel|f/VELHO"
eq p5_falhar_limpa_reserva "$(Pq -c "SELECT left((extracao_reservada_em IS NULL)::text, 1) FROM public.pedidos_programados WHERE id = '$(ped 07)'")" "t"
eq p5_reextrai_apos_erro  "$(reserva 07)/$(st 07)" "reservado|extraindo|t/extraindo|-|t"

echo "=== ACL: so o servidor ==="
eq p5_funcionario_nao_executa "$(estado "$STAFF" authenticated "SELECT * FROM public.pedido_programado_extracao_reservar('$(ped 02)')")$(estado "$STAFF" authenticated "SELECT * FROM public.pedido_programado_extracao_gravar('$(ped 02)', '$ZERO', '$CAB'::jsonb, '$IT2'::jsonb)")$(estado "$STAFF" authenticated "SELECT public.pedido_programado_extracao_falhar('$(ped 02)', '$ZERO', 'x')")" "425014250142501"
eq p5_anon_nao_executa    "$(estado '' anon "SELECT * FROM public.pedido_programado_extracao_reservar('$(ped 02)')")" "42501"
eq p5_acl                 "$(Pq -c "SELECT string_agg(concat_ws('|', has_function_privilege('public', f, 'EXECUTE'), has_function_privilege('anon', f, 'EXECUTE'), has_function_privilege('authenticated', f, 'EXECUTE'), has_function_privilege('service_role', f, 'EXECUTE')), ' ') FROM unnest(ARRAY['public.pedido_programado_extracao_reservar(uuid)', 'public.pedido_programado_extracao_gravar(uuid,uuid,jsonb,jsonb)', 'public.pedido_programado_extracao_falhar(uuid,uuid,text)']::regprocedure[]) f")" "f|f|f|t f|f|f|t f|f|f|t"

echo "=== PRE: funcao presente com outro corpo e deriva ==="
P -q -c "CREATE OR REPLACE FUNCTION public.pedido_programado_extracao_falhar(p_pedido_id uuid, p_tentativa uuid, p_motivo text) RETURNS boolean LANGUAGE sql SET search_path TO '' AS 'SELECT false'" >/dev/null
if P -q -1 -f "$MIG_USADA" > "$RODADA/mig3.log" 2>&1; then r=aplicou
elif grep -q "PRE FALHOU: public.pedido_programado_extracao_falhar(uuid,uuid,text) ja existe com outro corpo" "$RODADA/mig3.log"; then r=recusou
else r="outro erro: $(head -c 200 "$RODADA/mig3.log")"; fi
eq p5_pre_deriva "$r" "recusou"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "FIM-OK $NOME"
