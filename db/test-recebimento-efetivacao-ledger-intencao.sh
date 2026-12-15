#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════════════╗
# ║  test-recebimento-efetivacao-ledger-intencao.sh — prova EXECUTADA do PR 1.4 do Recebimento ║
# ║  (db/2026-12-15-recebimento-efetivacao-ledger-intencao.sql). Money-path: estoque/fiscal.   ║
# ║                                                                                            ║
# ║  PG17 descartável com `nfe_efetivacao_tentativas` como a prod (colunas, FK, RLS, policy de ║
# ║  leitura staff, 2 linhas antigas). Aplica o arquivo REAL 2× (idempotência) e prova:        ║
# ║   · escritor ANTIGO (edge em prod, omie-nfe-reconcile) sem `fase` continua gravando, como  ║
# ║     resultado — o deploy pode vir em qualquer ordem depois da migration;                   ║
# ║   · intenção só com `sucesso` NULL; resultado só com booleano; fase fora do domínio = 23514;║
# ║   · linhas antigas intactas; RLS segue fechada para escrita de `authenticated`;            ║
# ║   · PRE: tabela sem RLS (não é a do pré-voo) → o apply aborta.                             ║
# ║                                                                                            ║
# ║  --falsificar: controle verde + sabotagens num ESPELHO em tmp (nunca no arquivo do repo), ║
# ║  cada uma exigindo VERMELHO no assert específico. Recibo `SABOTAGENS: <v> vermelhas / <f>`.║
# ║  Exit: 0 verde · 1 vermelho · 3 infra.                                                     ║
# ╚══════════════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-15-recebimento-efetivacao-ledger-intencao.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5494}"
SLUG="recebimento-efetivacao-ledger"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL=C LANG=C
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

# ── zona 1: a tabela como na prod (psql-ro 2026-12-15: colunas, FKs, RLS, policy staff_select).
cat > "$WORK/prereq.sql" <<'SQL'
CREATE TABLE public.nfe_recebimentos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), status text);
CREATE TABLE public.nfe_recebimento_itens (id uuid PRIMARY KEY DEFAULT gen_random_uuid());
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL DEFAULT 1,
  operacao text NOT NULL,
  item_id uuid REFERENCES public.nfe_recebimento_itens(id) ON DELETE SET NULL,
  sucesso boolean NOT NULL,
  erro text,
  omie_status text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_nfe_efetivacao_tentativas_receb ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, created_at DESC);
ALTER TABLE public.nfe_efetivacao_tentativas ENABLE ROW LEVEL SECURITY;
CREATE POLICY staff_select_nfe_efetivacao_tentativas ON public.nfe_efetivacao_tentativas FOR SELECT TO authenticated USING (true);
GRANT ALL ON public.nfe_efetivacao_tentativas TO authenticated, service_role;
INSERT INTO public.nfe_recebimentos (id, status) VALUES ('00000000-0000-0000-0000-0000000000a1', 'efetivado');
INSERT INTO public.nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso)
VALUES ('00000000-0000-0000-0000-0000000000a1', 'reconciliado_auto', true),
       ('00000000-0000-0000-0000-0000000000a1', 'consultar', false);
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
# Negativo: passa só se o SQL falhar com a SQLSTATE ESPERADA (qualquer outra coisa = vermelho).
espera_sqlstate() { # <id> <sqlstate> <sql>
  local out
  out="$(P -tA -c "DO \$t\$ BEGIN $3; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'pegou-o-esperado'; WHEN OTHERS THEN RAISE; END \$t\$;" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $2)";; *) bad "$1" "esperava SQLSTATE $2: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)";; esac
}
NFE="'00000000-0000-0000-0000-0000000000a1'"

suite() { # <arquivo sql a aplicar> <rótulo>
  local SQL="$1" ROT="$2"
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"

  # A00/A01: o arquivo REAL numa transação (como o db:aplicar), duas vezes.
  if P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(tr '\n' ' ' < "$WORK/a00.log" | cut -c1-300)"; echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"; return; fi
  if P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(tr '\n' ' ' < "$WORK/a01.log" | cut -c1-300)"; fi

  # ── B: compatibilidade com quem já grava ───────────────────────────────────────────────────
  eq "B0 linhas antigas intactas e classificadas como resultado" \
     "$(Pq -c "SELECT string_agg(operacao || ':' || fase || ':' || sucesso, ',' ORDER BY operacao) FROM nfe_efetivacao_tentativas")" \
     "consultar:resultado:false,reconciliado_auto:resultado:true"
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso) VALUES ($NFE, 'consultar', true)" >/dev/null 2>"$WORK/b1.log" || true
  eq "B1 escritor antigo (sem fase) grava como resultado" \
     "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao = 'consultar' AND sucesso AND fase = 'resultado'")" "1"
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase, detalhe, execucao_id, versao)
           VALUES ($NFE, 'alterar_recebimento', NULL, 'intencao', '{\"itens\":[{\"nSequencia\":1,\"nQtdeRecebida\":3}]}', gen_random_uuid(), 'v2.0')" >/dev/null 2>"$WORK/b2.log" || true
  eq "B2 intenção com sucesso NULL e payload em detalhe" \
     "$(Pq -c "SELECT detalhe #>> '{itens,0,nQtdeRecebida}' FROM nfe_efetivacao_tentativas WHERE fase = 'intencao'")" "3"

  # ── N: a CHECK fase × sucesso morde nos dois sentidos ───────────────────────────────────────
  espera_sqlstate "N1 intenção com sucesso=true (contaminaria o funil)" 23514 \
    "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($NFE, 'alterar_recebimento', true, 'intencao')"
  espera_sqlstate "N2 resultado sem desfecho (sucesso NULL)" 23514 \
    "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($NFE, 'alterar_recebimento', NULL, 'resultado')"
  espera_sqlstate "N3 fase fora do domínio" 23514 \
    "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($NFE, 'x', true, 'talvez')"
  espera_sqlstate "N4 escritor antigo com sucesso NULL segue barrado (vira resultado sem desfecho)" 23514 \
    "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso) VALUES ($NFE, 'x', NULL)"

  # ── R: RLS segue fechada para escrita do cliente ────────────────────────────────────────────
  eq "R1 RLS ligada" "$(Pq -c "SELECT relrowsecurity FROM pg_class WHERE oid = 'public.nfe_efetivacao_tentativas'::regclass")" "t"
  espera_sqlstate "R2 authenticated não grava intenção (só a edge, service_role)" 42501 \
    "SET LOCAL ROLE authenticated; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, operacao, sucesso, fase) VALUES ($NFE, 'alterar_recebimento', NULL, 'intencao')"

  # ── P: PRE — não é a tabela do pré-voo → aborta ─────────────────────────────────────────────
  P -q -c "ALTER TABLE nfe_efetivacao_tentativas DISABLE ROW LEVEL SECURITY" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre tabela sem RLS"
  elif grep -q "PRE FALHOU" "$WORK/p1.log"; then ok "P1 PRE aborta sobre tabela sem RLS"
  else bad "P1" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p1.log" | cut -c1-200)"; fi

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE ($PASS asserts)"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

# ── --falsificar: controle verde na MESMA invocação, depois cada sabotagem num espelho ──────────
suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }
# Cada entrada `nome:ASSERT` — o assert que TEM de ficar vermelho com aquela sabotagem.
SABOTAGENS="
intencao_com_sucesso:N1
resultado_sem_desfecho:N2
fase_livre:N3
check_fraca_pos_pega:A00
sucesso_continua_obrigatorio:A00
fase_sem_default:A00
pre_sem_rls:P1
"
# As 3 primeiras enfraquecem a CHECK E desligam a conferência EXATA do PÓS (ANC2): sem isso o PÓS
# aborta o apply (A00) antes de N1-N3 rodarem. `check_fraca_pos_pega` enfraquece só a CHECK e prova
# que o PÓS exato a pega (Codex código P2.3: o LIKE antigo aceitava a CHECK unilateral).
POS_ANC="  IF v_def IS DISTINCT FROM"; POS_SUB="  IF false AND v_def IS DISTINCT FROM"
ancora_de() {
  ANC2=""; SUB2=""
  case "$1" in
    intencao_com_sucesso) ANC="((fase = 'intencao') = (sucesso IS NULL))"; SUB="((sucesso IS NULL) <= (fase = 'intencao'))"; ANC2="$POS_ANC"; SUB2="$POS_SUB" ;;
    resultado_sem_desfecho) ANC="((fase = 'intencao') = (sucesso IS NULL))"; SUB="((fase = 'intencao') <= (sucesso IS NULL))"; ANC2="$POS_ANC"; SUB2="$POS_SUB" ;;
    fase_livre) ANC="fase IN ('intencao', 'resultado') AND "; SUB="(fase IN ('intencao', 'resultado') OR fase IS NOT NULL) AND "; ANC2="$POS_ANC"; SUB2="$POS_SUB" ;;
    check_fraca_pos_pega) ANC="((fase = 'intencao') = (sucesso IS NULL))"; SUB="((sucesso IS NULL) <= (fase = 'intencao'))" ;;
    sucesso_continua_obrigatorio) ANC="ALTER TABLE public.nfe_efetivacao_tentativas ALTER COLUMN sucesso DROP NOT NULL;"; SUB="" ;;
    fase_sem_default) ANC="ADD COLUMN IF NOT EXISTS fase text NOT NULL DEFAULT 'resultado',"; SUB="ADD COLUMN IF NOT EXISTS fase text," ;;
    pre_sem_rls) ANC="RAISE EXCEPTION 'PRE FALHOU: nfe_efetivacao_tentativas sem RLS"; SUB="RAISE NOTICE 'x" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  grep -qF -- "$ANC" "$esp" || { echo "INFRA: âncora da sabotagem '$s' não existe no arquivo"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  if [ -n "$ANC2" ]; then
    grep -qF -- "$ANC2" "$esp" || { echo "INFRA: âncora 2 da sabotagem '$s' não existe"; exit 3; }
    ANC="$ANC2" SUB="$SUB2" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  suite "$esp" "SABOTAGEM $s" >"$log" 2>&1
  grep -E "^  ── " "$log" | cut -c1-160
  if grep -q "^  FAIL ${alvo} " "$log"; then
    VERM=$((VERM+1)); echo "  → vermelho em $alvo, como exigido"
  else
    FALS=$((FALS+1)); echo "  → FALSIFICAÇÃO FALHOU: $alvo seguiu verde em $s"
  fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] && { echo "RESULTADO: FALSIFICAÇÃO OK"; exit 0; }
echo "RESULTADO: FALSIFICAÇÃO VERMELHA"; exit 1
