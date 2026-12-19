#!/usr/bin/env bash
# test-recebimento-1-3-conferencia-congelada.sh — prova EXECUTADA do PR 1.3 + P0.1 do Recebimento
# (db/2026-12-19-recebimento-1-3-conferencia-congelada.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com nfe_recebimentos/itens/lotes/ledger, RLS de staff e has_role como na PROD
# (psql-ro 2026-12-19), service_role com BYPASSRLS. Aplica o arquivo REAL 2× e prova:
#   · D — o desfecho da conferência (conferido só com contada = esperada em todo item);
#   · F — finalizar_conferencia: staff, idempotente, incompleta/lock/congelada recusam com a SQLSTATE;
#   · C — itens e lotes congelados fora da conferência e com lock vivo, para TODO papel;
#   · N — a NF pelo cliente: colunas de efetivação imutáveis, transições só da conferência, conferido
#     só completo (o front antigo segue funcionando), edge (service_role) livre;
#   · T — duas sessões: contagem × finalização se serializam (quem chega depois vê o outro);
#   · P — PRE aborta com função de outro corpo.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no
# assert específico. Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-19-recebimento-1-3-conferencia-congelada.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5496}"
SLUG="recebimento-1-3-congelada"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
[ -f "$SQL_REAL" ] || { echo "INFRA: ausente $SQL_REAL"; exit 3; }
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-19) ──
cat > "$WORK/prereq.sql" <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path TO 'public' AS $function$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $function$;
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  warehouse_id uuid,
  status varchar DEFAULT 'pendente',
  omie_nfe_id bigint,
  omie_id_receb bigint,
  chave_acesso varchar,
  conferente_id uuid,
  conferido_at timestamptz,
  efetivado_at timestamptz,
  observacoes text,
  alterar_recebimento_ok boolean DEFAULT false,
  alterar_etapa_ok boolean DEFAULT false,
  concluir_recebimento_ok boolean DEFAULT false,
  efetivacao_erro text,
  efetivacao_tentativas integer DEFAULT 0,
  efetivacao_lock_at timestamptz
);
CREATE TABLE public.nfe_recebimento_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  sequencia integer NOT NULL,
  quantidade_conferida integer NOT NULL DEFAULT 0,
  quantidade_esperada integer,
  status_item varchar NOT NULL DEFAULT 'pendente',
  observacao_divergencia text
);
CREATE TABLE public.nfe_lotes_escaneados (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_item_id uuid NOT NULL REFERENCES public.nfe_recebimento_itens(id) ON DELETE CASCADE,
  numero_lote varchar
);
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL,
  operacao text NOT NULL,
  sucesso boolean,
  erro text,
  created_at timestamptz NOT NULL DEFAULT now(),
  fase text NOT NULL DEFAULT 'resultado',
  detalhe jsonb,
  executado_por uuid,
  versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
    CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
DO $rls$
DECLARE r record;
BEGIN
  -- As policies da PROD por operação (psql-ro 2026-12-19): staff = authenticated com has_role.
  FOR r IN SELECT * FROM (VALUES
      ('nfe_recebimentos', 'SELECT'), ('nfe_recebimentos', 'INSERT'), ('nfe_recebimentos', 'UPDATE'),
      ('nfe_recebimento_itens', 'SELECT'), ('nfe_recebimento_itens', 'INSERT'), ('nfe_recebimento_itens', 'UPDATE'), ('nfe_recebimento_itens', 'DELETE'),
      ('nfe_lotes_escaneados', 'SELECT'), ('nfe_lotes_escaneados', 'INSERT'), ('nfe_lotes_escaneados', 'UPDATE'),
      ('nfe_efetivacao_tentativas', 'SELECT')) x(t, cmd) LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.t);
    EXECUTE format($p$CREATE POLICY %I ON public.%I FOR %s TO authenticated %s %s$p$,
      'staff_' || lower(r.cmd), r.t, r.cmd,
      CASE WHEN r.cmd IN ('SELECT', 'UPDATE', 'DELETE') THEN $u$USING ((SELECT has_role(auth.uid(), 'master'::app_role)) OR (SELECT has_role(auth.uid(), 'employee'::app_role)))$u$ ELSE '' END,
      CASE WHEN r.cmd IN ('INSERT', 'UPDATE') THEN $u$WITH CHECK ((SELECT has_role(auth.uid(), 'master'::app_role)) OR (SELECT has_role(auth.uid(), 'employee'::app_role)))$u$ ELSE '' END);
  END LOOP;
END
$rls$;
INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-00000000aaaa', 'employee'), ('00000000-0000-0000-0000-00000000cccc', 'customer');
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
STAFF="00000000-0000-0000-0000-00000000aaaa"; CUST="00000000-0000-0000-0000-00000000cccc"
como() { # <papel> <uid|-> <sql> — roda como o papel (o JWT do PostgREST vira o GUC do sub)
  local pre="SET ROLE $1;"
  [ "$2" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$2';"
  Pq -c "$pre $3"
}
# Negativo: passa só com a SQLSTATE ESPERADA (outra qualquer, ou nenhuma, = vermelho).
espera() { # <id> <papel> <uid|-> <sqlstate> <sql>
  local out pre="SET ROLE $2;"
  [ "$3" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$3';"
  out="$(P -tA -c "$pre DO \$t\$ BEGIN $5; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$4' THEN RAISE NOTICE 'pegou-o-esperado'; END \$t\$" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $4)";; *) bad "$1" "esperava SQLSTATE $4: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
}
nf()   { P -q -c "INSERT INTO nfe_recebimentos (id, status, efetivacao_lock_at) VALUES ('$1', '$2', ${3:-NULL})" >/dev/null; }
item() { P -q -c "INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, quantidade_esperada, quantidade_conferida, status_item) VALUES ('$1', '$2', $3, $4, $5, '$6')" >/dev/null; }
trava() { P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = $2 WHERE id = '$1'" >/dev/null; }
forca() { P -q -c "UPDATE nfe_recebimentos SET status = '$2' WHERE id = '$1'" >/dev/null; }  # como dono: o trigger da NF não se aplica
u() { printf '00000000-0000-0000-0000-%012d' "$1"; }
VIVO="now() - interval '1 minute'"; VELHO="now() - interval '11 minutes'"
# Duas sessões (re-verificação Codex código P2): A segura a trava DENTRO da transação até VER a sessão
# B esperando em Lock (pgh_segura_sql), e diz quantas viu (ESPERA=n). Sem isso, um sleep fixo deixava
# "B esperou" sem prova — uma execução serial por atraso de agendamento daria o mesmo resultado.
# segura <app> <papel> <uid> <sql> <arq saída> — lança A em background; devolve o PID em $PID_A.
segura() {
  PGAPPNAME="A_$1" P -qtA -c "BEGIN; SET ROLE $2; SET request.jwt.claim.sub = '$3'; $4; $(pgh_segura_sql "B_$1" 1 10) SELECT 'ESPERA=' || n FROM pg_temp.pgh_espera; COMMIT;" >"$5" 2>&1 &
  PID_A=$!
  pgh_espera_segurar "A_$1" "$PID_A" P -tA -q
}
espera_de() { grep -o 'ESPERA=[0-9]*' "$1" | head -1 | cut -d= -f2; }

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2" pa
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") · LC_ALL=$LC_ALL ═══"

  if P -q -1 -f "$SQL" >"$WORK/a1.log" 2>&1 && P -q -1 -f "$SQL" >"$WORK/a2.log" 2>&1; then
    ok "A00 aplica 2× (idempotente) com PRE e PÓS"
  else
    bad "A00" "apply falhou: $(cat "$WORK/a1.log" "$WORK/a2.log" | grep -v -e NOTICE -e "^CONTEXT" | tr '\n' ' ' | cut -c1-300)"
    echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"; return
  fi

  # ── D: desfecho ──
  nf "$(u 1)" em_conferencia
  eq "D1 NF sem itens" "$(Pq -c "SELECT nfe_conferencia_desfecho('$(u 1)')")" "incompleta: NF sem itens"
  item "$(u 101)" "$(u 1)" 1 2 2 conferido; item "$(u 102)" "$(u 1)" 2 3 3 conferido
  eq "D2 tudo conferido com contada = esperada" "$(Pq -c "SELECT nfe_conferencia_desfecho('$(u 1)')")" "conferido"
  nf "$(u 2)" em_conferencia; item "$(u 201)" "$(u 2)" 1 2 2 conferido; item "$(u 202)" "$(u 2)" 2 2 1 divergencia
  eq "D3 um item em divergência" "$(Pq -c "SELECT nfe_conferencia_desfecho('$(u 2)')")" "divergencia"
  nf "$(u 3)" em_conferencia; item "$(u 301)" "$(u 3)" 1 2 3 conferido
  eq "D4 conferido com contada ≠ esperada não completa" "$(Pq -c "SELECT nfe_conferencia_desfecho('$(u 3)')")" "incompleta: 0 de 1 itens conferidos com a quantidade esperada"
  nf "$(u 4)" em_conferencia; item "$(u 401)" "$(u 4)" 1 NULL 0 conferido
  eq "D5 esperada desconhecida não completa" "$(Pq -c "SELECT left(nfe_conferencia_desfecho('$(u 4)'), 10)")" "incompleta"

  # ── F: finalizar_conferencia ──
  eq "F1 completa → conferido" "$(como authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 1)', 'conferido')")" "conferido"
  eq "F1b status, conferente e trilha" "$(Pq -c "SELECT n.status || '|' || (n.conferente_id = '$STAFF') || '|' || (n.conferido_at IS NOT NULL) || '|' || (SELECT count(*) FROM nfe_efetivacao_tentativas t WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'finalizar_conferencia' AND t.detalhe->>'desfecho' = 'conferido' AND t.executado_por = '$STAFF') FROM nfe_recebimentos n WHERE n.id = '$(u 1)'")" "conferido|true|true|1"
  eq "F2 2º clique: idempotente" "$(como authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 1)', 'conferido')")|$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = '$(u 1)'")" "conferido|1"
  espera "F3 incompleta recusa" authenticated "$STAFF" REC23 "PERFORM finalizar_conferencia('$(u 3)')"
  eq "F3b status intacto" "$(Pq -c "SELECT status FROM nfe_recebimentos WHERE id = '$(u 3)'")" "em_conferencia"
  eq "F4 divergência → divergencia" "$(como authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 2)', 'divergencia')")" "divergencia"
  nf "$(u 5)" em_conferencia; item "$(u 501)" "$(u 5)" 1 1 1 conferido; trava "$(u 5)" "$VIVO"
  espera "F5 lock vivo recusa" authenticated "$STAFF" REC21 "PERFORM finalizar_conferencia('$(u 5)')"
  nf "$(u 6)" em_conferencia; item "$(u 601)" "$(u 6)" 1 1 1 conferido; forca "$(u 6)" efetivado
  espera "F6 NF efetivada recusa" authenticated "$STAFF" REC20 "PERFORM finalizar_conferencia('$(u 6)')"
  nf "$(u 7)" em_conferencia; item "$(u 701)" "$(u 7)" 1 1 1 conferido
  espera "F7 cliente (customer) recusa" authenticated "$CUST" 42501 "PERFORM finalizar_conferencia('$(u 7)')"
  espera "F7b anon sem EXECUTE" anon - 42501 "PERFORM finalizar_conferencia('$(u 7)')"
  espera "F8 NF inexistente" authenticated "$STAFF" P0002 "PERFORM finalizar_conferencia('$(u 999)')"
  nf "$(u 15)" em_conferencia; item "$(u 1501)" "$(u 15)" 1 1 1 conferido
  espera "F9 tela mostrava divergência, banco tem conferido: recusa" authenticated "$STAFF" REC24 "PERFORM finalizar_conferencia('$(u 15)', 'divergencia')"
  eq "F9b nada mudou" "$(Pq -c "SELECT status FROM nfe_recebimentos WHERE id = '$(u 15)'")" "em_conferencia"
  espera "F9c tela mostrava conferido, banco tem divergência: recusa" authenticated "$STAFF" REC24 "PERFORM finalizar_conferencia('$(u 2)', 'conferido')"
  nf "$(u 16)" em_conferencia; item "$(u 1601)" "$(u 16)" 1 2 1 em_conferencia; forca "$(u 16)" conferido
  espera "F10 NF já conferida com contagem que não fecha: idempotente revalida" authenticated "$STAFF" REC23 "PERFORM finalizar_conferencia('$(u 16)')"

  # ── C: itens e lotes congelados ──
  espera "C1 item de NF conferida congelado" authenticated "$STAFF" REC20 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 1 WHERE id = '$(u 101)'"
  eq "C2 item de NF em conferência muda" "$(como authenticated "$STAFF" "UPDATE nfe_recebimento_itens SET quantidade_conferida = 0, status_item = 'em_conferencia' WHERE id = '$(u 701)' RETURNING quantidade_conferida")" "0"
  nf "$(u 8)" em_conferencia; item "$(u 801)" "$(u 8)" 1 2 0 pendente; trava "$(u 8)" "$VIVO"
  espera "C3 lock vivo trava a contagem" authenticated "$STAFF" REC21 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 1 WHERE id = '$(u 801)'"
  espera "C4 lote em NF conferida congelado" authenticated "$STAFF" REC20 "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$(u 101)', 'L1')"
  eq "C5 lote em NF em conferência grava" "$(como authenticated "$STAFF" "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$(u 701)', 'L1') RETURNING numero_lote")" "L1"
  espera "C6 service_role também não muda item de NF conferida" service_role - REC20 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 1 WHERE id = '$(u 101)'"
  espera "C7 item de NF conferida não some" authenticated "$STAFF" REC20 "DELETE FROM nfe_recebimento_itens WHERE id = '$(u 102)'"
  nf "$(u 9)" em_conferencia "$VELHO"; item "$(u 901)" "$(u 9)" 1 2 0 pendente
  eq "C8 lock vencido (11 min) não trava" "$(como authenticated "$STAFF" "UPDATE nfe_recebimento_itens SET quantidade_conferida = 1 WHERE id = '$(u 901)' RETURNING quantidade_conferida")" "1"
  trava "$(u 7)" "$VIVO"
  espera "C9 lote com lock vivo travado" authenticated "$STAFF" REC21 "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$(u 701)', 'L2')"
  trava "$(u 7)" NULL

  # ── V: vínculos imutáveis (Codex código P0.1) ──
  espera "V1 item não troca de NF (staff)" authenticated "$STAFF" REC26 "UPDATE nfe_recebimento_itens SET nfe_recebimento_id = '$(u 9)' WHERE id = '$(u 701)'"
  espera "V1b item não troca de NF (service_role)" service_role - REC26 "UPDATE nfe_recebimento_itens SET nfe_recebimento_id = '$(u 9)' WHERE id = '$(u 701)'"
  espera "V2 lote não troca de item" authenticated "$STAFF" REC26 "UPDATE nfe_lotes_escaneados SET nfe_recebimento_item_id = '$(u 901)' WHERE numero_lote = 'L1'"
  # V3 sem sabotagem própria: a FK de nfe_recebimento_id já recusa o pai ausente (23503) — o ramo do trigger é defesa redundante, medida em 2026-12-19.
  espera "V3 item sem NF recusa" service_role - REC26 "INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia) VALUES ('$(u 998)', 1)"

  # ── N: NF pelo cliente ──
  nf "$(u 10)" em_conferencia; item "$(u 1001)" "$(u 10)" 1 1 1 conferido
  eq "N1 finalização direta completa (front antigo) passa" "$(como authenticated "$STAFF" "UPDATE nfe_recebimentos SET status = 'conferido', conferente_id = '$STAFF', conferido_at = now() WHERE id = '$(u 10)' RETURNING status")" "conferido"
  espera "N2 finalização direta incompleta recusa" authenticated "$STAFF" REC23 "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = '$(u 3)'"
  espera "N3 NF conferida não volta pela tela" authenticated "$STAFF" REC20 "UPDATE nfe_recebimentos SET status = 'em_conferencia' WHERE id = '$(u 10)'"
  espera "N4 tela não grava efetivado" authenticated "$STAFF" REC22 "UPDATE nfe_recebimentos SET status = 'efetivado' WHERE id = '$(u 3)'"
  espera "N5 tela não mexe no lock" authenticated "$STAFF" REC25 "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = '$(u 5)'"
  espera "N6 tela não liga flag de passo" authenticated "$STAFF" REC25 "UPDATE nfe_recebimentos SET alterar_recebimento_ok = true WHERE id = '$(u 3)'"
  espera "N7 status com lock vivo recusa" authenticated "$STAFF" REC21 "UPDATE nfe_recebimentos SET status = 'divergencia' WHERE id = '$(u 8)'"
  nf "$(u 11)" pendente
  eq "N8 pendente → em_conferencia → divergencia" "$(como authenticated "$STAFF" "UPDATE nfe_recebimentos SET status = 'em_conferencia' WHERE id = '$(u 11)'; UPDATE nfe_recebimentos SET status = 'divergencia' WHERE id = '$(u 11)' RETURNING status")" "divergencia"
  espera "N9 tela não cria NF já efetivada" authenticated "$STAFF" REC25 "INSERT INTO nfe_recebimentos (status) VALUES ('efetivado')"
  eq "N9b tela cria NF pendente" "$(como authenticated "$STAFF" "INSERT INTO nfe_recebimentos (status) VALUES ('pendente') RETURNING status")" "pendente"
  espera "N12 autoria de NF conferida não muda (front antigo repetindo)" authenticated "$STAFF" REC20 "UPDATE nfe_recebimentos SET status = 'conferido', conferente_id = '$CUST', conferido_at = now() WHERE id = '$(u 10)'"
  eq "N11 observação em NF congelada passa (não é dinheiro)" "$(como authenticated "$STAFF" "UPDATE nfe_recebimentos SET observacoes = 'ok' WHERE id = '$(u 1)' RETURNING observacoes")" "ok"

  # ── S: edge (service_role) ──
  espera "S1 edge não devolve NF conferida à conferência" service_role - REC20 "UPDATE nfe_recebimentos SET status = 'em_conferencia' WHERE id = '$(u 10)'"
  espera "S2 edge não se declara conferida" service_role - REC22 "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = '$(u 3)'"
  eq "N10 edge (service_role) efetiva NF conferida" "$(como service_role - "UPDATE nfe_recebimentos SET status = 'efetivado', efetivado_at = now(), concluir_recebimento_ok = true WHERE id = '$(u 10)' RETURNING status")" "efetivado"
  eq "S3 edge reconcilia NF pendente recebida fora do app" "$(como service_role - "UPDATE nfe_recebimentos SET status = 'efetivado' WHERE id = '$(u 11)' RETURNING status")" "efetivado"
  espera "S4 edge não reescreve a autoria da NF efetivada" service_role - REC20 "UPDATE nfe_recebimentos SET conferente_id = '$(u 801)', conferido_at = now() WHERE id = '$(u 11)'"

  # ── X/L: exclusão e ledger (Codex código P0.2) ──
  espera "X1 edge não apaga NF congelada" service_role - REC26 "DELETE FROM nfe_recebimentos WHERE id = '$(u 1)'"
  nf "$(u 17)" pendente
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, fase) VALUES ('$(u 17)', 1, 'concluir_recebimento', 'intencao')" >/dev/null
  espera "X2 NF com intenção de escrita não é apagada" service_role - REC26 "DELETE FROM nfe_recebimentos WHERE id = '$(u 17)'"
  nf "$(u 18)" pendente
  eq "X3 NF pendente limpa pode ser apagada" "$(como service_role - "DELETE FROM nfe_recebimentos WHERE id = '$(u 18)' RETURNING status")" "pendente"
  espera "L1 intenção não some do ledger" service_role - REC27 "DELETE FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = '$(u 17)'"
  espera "L2 intenção não muda" service_role - REC27 "UPDATE nfe_efetivacao_tentativas SET detalhe = '{}' WHERE nfe_recebimento_id = '$(u 17)'"
  espera "L3 nem o dono apaga a NF com intenção (cascata)" postgres - REC27 "DELETE FROM nfe_recebimentos WHERE id = '$(u 17)'"

  # ── T: duas sessões, com a espera PROVADA ──
  # T1: a contagem trava a NF primeiro; a finalização espera e vê a divergência que acabou de chegar.
  nf "$(u 12)" em_conferencia; item "$(u 1201)" "$(u 12)" 1 1 1 conferido
  segura t1 authenticated "$STAFF" "UPDATE nfe_recebimento_itens SET status_item = 'divergencia' WHERE id = '$(u 1201)'" "$WORK/t1a.log"; pa=$PID_A
  eq "T1 finalização espera a contagem e vê a divergência" "$(PGAPPNAME=B_t1 como authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 12)')" 2>&1)" "divergencia"
  wait "$pa" || true
  eq "T1w a finalização ESPEROU" "$(espera_de "$WORK/t1a.log")" "1"
  # T2: a finalização trava a NF primeiro; a contagem espera e encontra a NF congelada.
  nf "$(u 13)" em_conferencia; item "$(u 1301)" "$(u 13)" 1 1 1 conferido
  segura t2 authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 13)')" "$WORK/t2a.log"; pa=$PID_A
  PGAPPNAME=B_t2 espera "T2 contagem espera a finalização e encontra a NF congelada" authenticated "$STAFF" REC20 "UPDATE nfe_recebimento_itens SET status_item = 'divergencia' WHERE id = '$(u 1301)'"
  wait "$pa" || true
  eq "T2w a contagem ESPEROU" "$(espera_de "$WORK/t2a.log")" "1"
  # T3: o mesmo pela finalização DIRETA (trigger da NF), a do front antigo.
  nf "$(u 14)" em_conferencia; item "$(u 1401)" "$(u 14)" 1 1 1 conferido
  segura t3 authenticated "$STAFF" "UPDATE nfe_recebimento_itens SET status_item = 'divergencia' WHERE id = '$(u 1401)'" "$WORK/t3a.log"; pa=$PID_A
  PGAPPNAME=B_t3 espera "T3 finalização direta espera a contagem e recusa" authenticated "$STAFF" REC23 "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = '$(u 14)'"
  wait "$pa" || true
  eq "T3w a finalização direta ESPEROU" "$(espera_de "$WORK/t3a.log")" "1"
  # T4: um LOTE trava a NF; a finalização espera (Codex código P1: nenhum teste concorrente de lote).
  nf "$(u 19)" em_conferencia; item "$(u 1901)" "$(u 19)" 1 1 1 conferido
  segura t4 authenticated "$STAFF" "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$(u 1901)', 'L4')" "$WORK/t4a.log"; pa=$PID_A
  eq "T4 finalização com lote em voo termina conferida" "$(PGAPPNAME=B_t4 como authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 19)')" 2>&1)" "conferido"
  wait "$pa" || true
  eq "T4w a finalização ESPEROU o lote" "$(espera_de "$WORK/t4a.log")" "1"
  # T5: a finalização trava a NF; o lote espera e encontra a NF congelada.
  nf "$(u 20)" em_conferencia; item "$(u 2001)" "$(u 20)" 1 1 1 conferido
  segura t5 authenticated "$STAFF" "SELECT finalizar_conferencia('$(u 20)')" "$WORK/t5a.log"; pa=$PID_A
  PGAPPNAME=B_t5 espera "T5 lote espera a finalização e encontra a NF congelada" authenticated "$STAFF" REC20 "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$(u 2001)', 'L5')"
  wait "$pa" || true
  eq "T5w o lote ESPEROU" "$(espera_de "$WORK/t5a.log")" "1"

  # ── P: PRE ──
  # As provas acima deixaram NF conferida com contagem que não fecha (forca). Tira-as do caminho com os triggers
  # desligados, senão a sabotagem pre_sem_md5 fica vermelha pelo OUTRO PRE (o da contagem) e não prova nada.
  P -q -c "SET session_replication_role = replica; UPDATE public.nfe_recebimentos SET status = 'descartado' WHERE status = 'conferido'" >/dev/null
  P -q -c "CREATE OR REPLACE FUNCTION public.nfe_conferencia_desfecho(p_nfe_id uuid) RETURNS text LANGUAGE sql SET search_path TO 'public' AS \$f\$ SELECT 'conferido'::text \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre função de outro corpo"
  elif grep -q "PRE FALHOU: public.nfe_conferencia_desfecho(uuid) já existe com outro corpo" "$WORK/p1.log"; then ok "P1 PRE aborta com função de outro corpo"
  else bad "P1" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p1.log" | cut -c1-200)"; fi

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE ($PASS asserts)"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }

# `nome:ASSERT` — o assert que TEM de ficar vermelho, e pelo resultado errado ESPERADO (frag_de; re-
# verificação Codex código P2: "FAIL <alvo>" por qualquer erro incidental não conta). Toda sabotagem de
# corpo desliga os md5 do PRE e do PÓS; `md5_pos_pega` prova que o PÓS pega sozinho.
SABOTAGENS="
item_sem_for_share:T2w
lote_sem_for_share:T4w
rpc_sem_for_update:T1
item_sem_status:C1
lote_sem_status:C4
item_sem_lock:C3
item_so_cliente:C6
lote_sem_lock:C9
item_vinculo_livre:V1
lote_vinculo_livre:V2
nf_imutaveis_livres:N5
nf_sai_do_congelado:N3
nf_conferido_sem_desfecho:N2
nf_sem_lock:N7
nf_insert_livre:N9
nf_status_livre:N4
nf_autoria_livre:N12
servico_reabre:S1
servico_confere:S2
servico_autoria_livre:S4
nf_delete_livre:X1
nf_delete_com_intencao:X2
ledger_livre:L1
rpc_sem_staff:F7
rpc_sem_lock:F5
rpc_aceita_incompleta:F3
rpc_nao_idempotente:F2
rpc_ignora_esperado:F9
rpc_idempotente_sem_revalidar:F10
desfecho_sem_quantidade:D4
md5_pos_pega:A00
grants_abertos:A00
trigger_com_when:A00
pre_sem_md5:P1
"
# O resultado errado que cada sabotagem PRODUZ no seu assert.
frag_de() {
  case "$1" in
    *_for_share) echo "esperado [1], veio [0]" ;;
    rpc_sem_for_update) echo "veio [conferido]" ;;
    nf_imutaveis_livres|nf_insert_livre|nf_status_livre|nf_autoria_livre) echo "passou sem erro" ;;
    rpc_nao_idempotente) echo "veio [conferido|2]" ;;
    nf_delete_com_intencao) echo "no ledger e imutavel" ;;  # a cascata bate no REC27 do ledger, não um erro qualquer
    desfecho_sem_quantidade) echo "veio [conferido]" ;;
    pre_sem_md5) echo "aplicou sobre função de outro corpo" ;;
    rpc_idempotente_sem_revalidar) echo "passou sem erro" ;;
    *) echo "passou sem erro" ;;
  esac
}
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: public.nfe_conferencia_desfecho(uuid) com corpo inesperado" ;;
    grants_abertos) echo "POS FALHOU: EXECUTE de finalizar_conferencia para anon" ;;
    trigger_com_when) echo "POS FALHOU: trigger trg_nfe_conferencia_guarda_nf ausente, desligado, com WHEN" ;;
    *) echo "" ;;
  esac
}
MD5_PRE="    IF v_md5 IS NOT NULL AND v_md5 IS DISTINCT FROM r.md5_este THEN"
MD5_POS="    IF v_md5 IS DISTINCT FROM r.md5_este THEN"
ancora_de() {
  ANC=""; SUB=""; NEUTRO_MD5=1
  case "$1" in
    item_sem_for_share) ANC="    FROM public.nfe_recebimentos n WHERE n.id = v_nfe FOR SHARE;"; SUB="    FROM public.nfe_recebimentos n WHERE n.id = v_nfe;" ;;
    lote_sem_for_share) ANC="     FOR SHARE OF n;"; SUB="     ;" ;;
    rpc_sem_for_update) ANC="    FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;"; SUB="    FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id;" ;;
    item_sem_status) ANC="    RAISE EXCEPTION 'conferencia congelada: a NF esta em \"%\" e a contagem nao muda mais'"; SUB="    RAISE NOTICE 'conferencia congelada: a NF esta em \"%\" e a contagem nao muda mais'" ;;
    lote_sem_status) ANC="    RAISE EXCEPTION 'conferencia congelada: a NF esta em \"%\" e o lote nao muda mais'"; SUB="    RAISE NOTICE 'conferencia congelada: a NF esta em \"%\" e o lote nao muda mais'" ;;
    item_sem_lock) ANC="    RAISE EXCEPTION 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar'"; SUB="    RAISE NOTICE 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar'" ;;
    item_so_cliente) ANC="BEGIN
  IF TG_OP = 'UPDATE' AND NEW.nfe_recebimento_id IS DISTINCT FROM OLD.nfe_recebimento_id THEN"; SUB="BEGIN
  IF current_setting('role') = 'service_role' THEN RETURN coalesce(NEW, OLD); END IF;
  IF TG_OP = 'UPDATE' AND NEW.nfe_recebimento_id IS DISTINCT FROM OLD.nfe_recebimento_id THEN" ;;
    lote_sem_lock) ANC="    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o lote esta travado ate ela terminar'"; SUB="    RAISE NOTICE 'efetivacao em andamento nesta NF: o lote esta travado ate ela terminar'" ;;
    item_vinculo_livre) ANC="    RAISE EXCEPTION 'o item % pertence a uma NF e nao muda de NF'"; SUB="    RAISE NOTICE 'o item % pertence a uma NF e nao muda de NF'" ;;
    lote_vinculo_livre) ANC="    RAISE EXCEPTION 'o lote % pertence a um item e nao muda de item'"; SUB="    RAISE NOTICE 'o lote % pertence a um item e nao muda de item'" ;;
    nf_imutaveis_livres) ANC="    RAISE EXCEPTION 'estado de efetivacao e identidade da NF so mudam pela efetivacao, nunca pelo app'"; SUB="    RAISE NOTICE 'estado de efetivacao e identidade da NF so mudam pela efetivacao, nunca pelo app'" ;;
    nf_sai_do_congelado) ANC="    RAISE EXCEPTION 'conferencia congelada: a NF esta em \"%\" e nao volta pela tela'"; SUB="    RAISE NOTICE 'conferencia congelada: a NF esta em \"%\" e nao volta pela tela'" ;;
    nf_conferido_sem_desfecho) ANC="    IF v_desfecho IS DISTINCT FROM 'conferido' THEN
      RAISE EXCEPTION 'conferencia nao finalizada: %'"; SUB="    IF v_desfecho IS DISTINCT FROM 'conferido' THEN
      RAISE NOTICE 'conferencia nao finalizada: %'" ;;
    nf_sem_lock) ANC="    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o status nao muda ate ela terminar'"; SUB="    RAISE NOTICE 'efetivacao em andamento nesta NF: o status nao muda ate ela terminar'" ;;
    nf_insert_livre) ANC="      RAISE EXCEPTION 'NF nova pelo app nasce pendente e sem estado de efetivacao'"; SUB="      RAISE NOTICE 'NF nova pelo app nasce pendente e sem estado de efetivacao'" ;;
    nf_status_livre) ANC="  RAISE EXCEPTION 'status \"%\" nao e gravado pela tela', coalesce(NEW.status, '<null>')
    USING ERRCODE = 'REC22';"; SUB="  RETURN NEW;" ;;
    nf_autoria_livre) ANC="    RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda mais'
      USING ERRCODE = 'REC20';"; SUB="    NULL;" ;;
    servico_reabre) ANC="        RAISE EXCEPTION 'conferencia congelada: a NF esta em \"%\" e nao volta a conferencia'"; SUB="        RAISE NOTICE 'conferencia congelada: a NF esta em \"%\" e nao volta a conferencia'" ;;
    servico_autoria_livre) ANC="      RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda pela edge'"; SUB="      RAISE NOTICE 'conferencia congelada: a autoria da conferencia nao muda pela edge'" ;;
    servico_confere) ANC="        RAISE EXCEPTION 'conferido so pela finalizacao da conferencia' USING ERRCODE = 'REC22';"; SUB="        NULL;" ;;
    nf_delete_livre) ANC="    IF OLD.status IS NULL OR NOT (OLD.status = ANY (v_editaveis))
       OR (OLD.efetivacao_lock_at"; SUB="    IF false
       OR (OLD.efetivacao_lock_at" ;;
    nf_delete_com_intencao) ANC="       OR EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                   WHERE t.nfe_recebimento_id = OLD.id AND t.fase = 'intencao') THEN"; SUB=" THEN" ;;
    ledger_livre) ANC="    RAISE EXCEPTION 'intencao de escrita % no ledger e imutavel', OLD.id USING ERRCODE = 'REC27';"; SUB="    NULL;" ;;
    rpc_sem_staff) ANC="    RAISE EXCEPTION 'finalizar conferencia exige staff' USING ERRCODE = '42501';"; SUB="    NULL;" ;;
    rpc_sem_lock) ANC="    RAISE EXCEPTION 'efetivacao em andamento nesta NF: aguarde ela terminar' USING ERRCODE = 'REC21';"; SUB="    NULL;" ;;
    rpc_aceita_incompleta) ANC="  IF v_desfecho IS NULL OR v_desfecho NOT IN ('conferido', 'divergencia') THEN"; SUB="  IF false THEN" ;;
    rpc_nao_idempotente) ANC="  IF v_status = 'conferido' THEN
    RETURN 'conferido';"; SUB="  IF false THEN
    RETURN 'conferido';" ;;
    rpc_ignora_esperado) ANC="  IF p_desfecho_esperado IS NOT NULL AND p_desfecho_esperado <> v_desfecho THEN"; SUB="  IF false THEN" ;;
    rpc_idempotente_sem_revalidar) ANC="  IF v_status = 'conferido' AND v_desfecho IS DISTINCT FROM 'conferido' THEN"; SUB="  IF v_status = 'conferido' THEN RETURN 'conferido'; END IF;
  IF false THEN" ;;
    desfecho_sem_quantidade) ANC="WHERE i.status_item = 'conferido'
                            AND i.quantidade_esperada IS NOT NULL
                            AND i.quantidade_conferida = i.quantidade_esperada)"; SUB="WHERE i.status_item = 'conferido')" ;;
    md5_pos_pega) ANC="    RETURN 'incompleta: NF sem itens';"; SUB="    RETURN 'incompleta: NF sem itens!';"; NEUTRO_MD5=pre ;;
    grants_abertos) ANC="REVOKE ALL ON FUNCTION public.finalizar_conferencia(uuid, text) FROM anon;"; SUB="GRANT EXECUTE ON FUNCTION public.finalizar_conferencia(uuid, text) TO anon;"; NEUTRO_MD5=0 ;;
    trigger_com_when) ANC="  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE"; SUB="  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_recebimentos
  FOR EACH ROW WHEN (current_user = 'ninguem') EXECUTE"; NEUTRO_MD5=0 ;;
    pre_sem_md5) ANC="$MD5_PRE"; SUB="    IF false THEN"; NEUTRO_MD5=0 ;;
    *) echo "INFRA: sabotagem desconhecida $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  [ "$(ANC="$ANC" perl -0ne 'my $n = () = /\Q$ENV{ANC}\E/g; print $n' "$esp")" = 1 ] || { echo "INFRA: âncora da sabotagem '$s' não existe ou não é única"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  cmp -s "$esp" "$SQL_REAL" && { echo "INFRA: sabotagem '$s' não mudou o arquivo"; exit 3; }
  if [ "$NEUTRO_MD5" = 1 ] || [ "$NEUTRO_MD5" = pre ]; then
    ANC="$MD5_PRE" SUB="    IF false THEN" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  if [ "$NEUTRO_MD5" = 1 ]; then
    ANC="$MD5_POS" SUB="    IF false THEN" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  suite "$esp" "SABOTAGEM $s (alvo $alvo)" >"$log" 2>&1 || true
  if [ "$alvo" = A00 ]; then
    m="$(msg_a00 "$s")"
    if grep -q "FAIL A00" "$log" && grep -qF -- "$m" "$log"; then VERM=$((VERM+1)); echo "  vermelha  $s → A00 ($m)"
    else FALS=$((FALS+1)); echo "  FALHOU    $s — A00 não ficou vermelho pela mensagem do PÓS"; fi
  elif grep "FAIL $alvo " "$log" | grep -qF -- "$(frag_de "$s")"; then VERM=$((VERM+1)); echo "  vermelha  $s → $alvo ($(frag_de "$s"))"
  elif grep -q "FAIL $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo vermelho por OUTRA causa: $(grep "FAIL $alvo " "$log" | cut -c1-200)"
  elif grep -q "  ok   $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo seguiu verde"
  else FALS=$((FALS+1)); echo "  INFRA     $s — $alvo não rodou ($(grep -c 'FAIL A00' "$log") A00)"; fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] || exit 1
echo "RESULTADO: FALSIFICAÇÃO VERDE"
