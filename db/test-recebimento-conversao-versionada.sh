#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════════════════╗
# ║  test-recebimento-conversao-versionada.sh — prova EXECUTADA do PR 1.1 do Recebimento     ║
# ║  (db/2026-12-14-recebimento-conversao-versionada.sql). Money-path: estoque.              ║
# ║                                                                                            ║
# ║  PG17 descartável. Monta a prod como ela é (prereq do test-importar-nfe-recebimento.sh +  ║
# ║  a RPC REAL de 2026-10-18, cujo md5 = o da prod), aplica o arquivo REAL 2× numa transação ║
# ║  (idempotência) e prova pela RPC de verdade:                                              ║
# ║   · fator AUSENTE ≠ 1: sem evidência do Omie ou sem regra → esperada NULL, nunca a NF;    ║
# ║   · 'conhecida' só com regra vigente E Omie concordando (tolerância do fator de 6 casas); ║
# ║   · divergência de quantidade/unidade/fator → 'divergente' com a evidência guardada;      ║
# ║   · mesma unidade só explícita e contável; L→L, fração e item que não movimenta não contam║
# ║   · vigência (emissão antes da regra; versão suspensa) e conta por warehouse (CC ≠ OB);   ║
# ║   · catálogo append-only (UPDATE/DELETE/TRUNCATE = REC10) e RLS (staff lê, ninguém grava);║
# ║   · guarda do item: contar sem esperada = REC11; reescrever a decisão = REC12;            ║
# ║   · PRE anti-deriva: RPC viva diferente → o apply aborta;                                 ║
# ║   · semente: 100 regras, só fatores de embalagem medida.                                  ║
# ║                                                                                            ║
# ║  --falsificar: controle verde + sabotagens num ESPELHO em tmp (nunca no arquivo do repo), ║
# ║  cada uma exigindo VERMELHO no assert específico. Recibo `SABOTAGENS: <v> vermelhas / <f>`.║
# ║  Exit: 0 verde · 1 vermelho · 3 infra.                                                     ║
# ╚══════════════════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-14-recebimento-conversao-versionada.sql"
SQL_BASE="$REPO_ROOT/db/2026-10-18-importar-nfe-recebimento-rpc.sql"
PREREQ_DE="$REPO_ROOT/db/test-importar-nfe-recebimento.sh"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5493}"
SLUG="recebimento-conversao-versionada"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL=C LANG=C
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
for f in "$SQL_REAL" "$SQL_BASE" "$PREREQ_DE"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── zona 1: a prod como ela é. O DDL de nfe_recebimentos/itens vem do harness da RPC (mesma fonte, sem
# cópia que envelhece); a âncora é conferida — se o recorte vier vazio, é INFRA, não verde.
# shellcheck disable=SC2016  # o $WORK é LITERAL: é a âncora do texto do outro harness
sed -n '/^cat > "\$WORK\/prereq.sql" <<.SQL.$/,/^SQL$/p' "$PREREQ_DE" | sed '1d;$d' > "$WORK/prereq.sql"
grep -q "CREATE TABLE public.nfe_recebimento_itens" "$WORK/prereq.sql" || { echo "INFRA: âncora do prereq podre"; exit 3; }
cat > "$WORK/fixture.sql" <<'SQL'
-- Construtores do harness. Emitente Sayerlack; produto 8689717662 tem regra semeada fator 3,6
-- (vigente desde 2026-02-25); 8689722134 tem 3,24. Emissão default 2026-12-01.
CREATE FUNCTION public.t_cab(chave text, wh uuid DEFAULT '00000000-0000-0000-0000-00000000000b',
                             emissao date DEFAULT '2026-12-01', cnpj text DEFAULT '61142865000691') RETURNS jsonb LANGUAGE sql
  AS $f$ SELECT jsonb_build_object('warehouse_id', wh, 'numero_nfe', '9', 'serie_nfe', '1', 'chave_acesso', chave,
           'cnpj_emitente', cnpj, 'razao_social_emitente', 'RENNER SAYERLACK S/A', 'data_emissao', emissao,
           'status', 'pendente', 'omie_id_receb', 1) $f$;
-- Um item; `ev` = evidencia_omie (NULL = edge antiga/webhook). O payload ainda traz o smartRound
-- legado em quantidade_esperada e lixo em unidade_estoque/quantidade_convertida: a RPC tem de IGNORAR.
CREATE FUNCTION public.t_item(produto bigint, un text, qtd numeric, ev jsonb) RETURNS jsonb LANGUAGE sql
  AS $f$ SELECT jsonb_build_array(jsonb_build_object('sequencia', 1, 'codigo_produto', 'PRD', 'descricao', 'Item',
           'unidade_nfe', un, 'quantidade_nfe', qtd, 'produto_omie_id', produto,
           'unidade_estoque', 'XX', 'quantidade_convertida', 777, 'quantidade_esperada', ceil(qtd),
           'conversao_status', 'conhecida', 'evidencia_omie', ev)) $f$;
CREATE FUNCTION public.t_ev(un_nf text, un_est text, q numeric, fator numeric DEFAULT NULL, ign text DEFAULT 'N', nmov text DEFAULT 'N')
  RETURNS jsonb LANGUAGE sql
  AS $f$ SELECT jsonb_strip_nulls(jsonb_build_object('unidade_nfe', un_nf, 'unidade_estoque', un_est, 'quantidade_recebida', q,
           'fator', fator)) || jsonb_build_object('ignorar_item', ign, 'nao_movimenta', nmov) $f$;
-- Importa e devolve "status|esperada|convertida|unidade_estoque|motivo|regra?" do item.
CREATE FUNCTION public.t_imp(n int, item jsonb, wh uuid DEFAULT '00000000-0000-0000-0000-00000000000b',
                             emissao date DEFAULT '2026-12-01') RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v_ch text := lpad(n::text, 44, '0'); v_r jsonb; v_out text;
BEGIN
  v_r := public.importar_nfe_recebimento(public.t_cab(v_ch, wh, emissao), item, 'sync');
  SELECT concat_ws('|', coalesce(i.conversao_status, '∅'), coalesce(i.quantidade_esperada::text, '∅'),
                   coalesce(trim_scale(i.quantidade_convertida)::text, '∅'), coalesce(i.unidade_estoque, '∅'),
                   coalesce(i.conversao_evidencia ->> 'motivo', '∅'), (i.conversao_id IS NOT NULL)::text)
    INTO v_out
    FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos r ON r.id = i.nfe_recebimento_id
   WHERE r.chave_acesso = v_ch;
  RETURN coalesce(v_out, 'SEM_ITEM:' || v_r::text);
END $f$;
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

suite() { # <arquivo sql a aplicar> <rótulo>
  local SQL="$1" ROT="$2" v
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
SQL
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -1 -f "$SQL_BASE" >/dev/null 2>&1 || { echo "INFRA: base 2026-10-18 não aplicou"; exit 3; }
  v="$(Pq -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.importar_nfe_recebimento(jsonb,jsonb,text)'::regprocedure")"
  [ "$v" = "53fcbfcdbc0c65d3bccdd4fce37b07d5" ] || { echo "INFRA: RPC base ≠ prod (md5 $v)"; exit 3; }
  P -q -f "$WORK/fixture.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"

  # A00/A01: o arquivo REAL numa transação (como o db:aplicar), duas vezes (PRE aceita o próprio md5).
  if P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(tr '\n' ' ' < "$WORK/a00.log" | cut -c1-300)"; return; fi
  if P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(tr '\n' ' ' < "$WORK/a01.log" | cut -c1-300)"; fi
  eq "A02 semente = 100 regras (sem duplicar na reaplicação)" "$(Pq -c "SELECT count(*) FROM produto_conversao_fornecedor")" "100"

  # ── B: fator AUSENTE ≠ 1 ─────────────────────────────────────────────────────────────────────
  # Edge antiga (sem evidência) com produto QUE TEM regra: nem a regra sozinha autoriza (Codex P0.2).
  eq "B1 sem evidência do Omie → desconhecida, esperada NULL (payload ignorado)" \
     "$(Pq -c "SELECT t_imp(1, t_item(8689717662, 'L', 36, NULL))")" "desconhecida|∅|∅|∅|sem_evidencia_omie|false"
  # Omie converteu sozinho, sem regra nossa: nem fator 1, nem o número do Omie viram expectativa.
  eq "B2 sem regra, Omie converteu → desconhecida (sugestão, não expectativa)" \
     "$(Pq -c "SELECT t_imp(2, t_item(555, 'L', 54, t_ev('L','UN',3)))")" "desconhecida|∅|∅|∅|sem_regra_para_conversao|false"
  eq "B3 sem regra, Omie com resíduo L→UN 20=20 → desconhecida" \
     "$(Pq -c "SELECT t_imp(3, t_item(556, 'L', 20, t_ev('L','UN',20)))")" "desconhecida|∅|∅|∅|sem_regra_para_conversao|false"
  eq "B4 unidade da NF não informada pelo Omie → desconhecida" \
     "$(Pq -c "SELECT t_imp(4, t_item(8689717662, 'UN', 36, t_ev(NULL,'UN',10)))")" "desconhecida|∅|∅|∅|evidencia_omie_incompleta|false"

  # ── C: conhecida só com regra E Omie concordando ─────────────────────────────────────────────
  eq "C1 36 L ÷ 3,6 = 10 UN e Omie diz 10 → conhecida, esperada 10" \
     "$(Pq -c "SELECT t_imp(10, t_item(8689717662, 'L', 36, t_ev('L','UN',10)))")" "conhecida|10|10|UN|regra_concorda_com_omie|true"
  eq "C2 Omie diz 9 → divergente (regra e Omie se contradizem)" \
     "$(Pq -c "SELECT t_imp(11, t_item(8689717662, 'L', 36, t_ev('L','UN',9)))")" "divergente|∅|∅|∅|quantidade_omie_diverge_da_regra|true"
  eq "C3 Omie com outra unidade de estoque → divergente" \
     "$(Pq -c "SELECT t_imp(12, t_item(8689717662, 'L', 36, t_ev('L','CX',10)))")" "divergente|∅|∅|∅|unidade_estoque_diverge_da_regra|true"
  eq "C4 nFatorConversao 0,277778 (1/3,6, sentido do Omie) concorda → conhecida" \
     "$(Pq -c "SELECT t_imp(13, t_item(8689717662, 'L', 36, t_ev('L','UN',10,0.277778)))")" "conhecida|10|10|UN|regra_concorda_com_omie|true"
  eq "C5 nFatorConversao 1 com regra 3,6 → divergente" \
     "$(Pq -c "SELECT t_imp(14, t_item(8689717662, 'L', 36, t_ev('L','UN',10,1)))")" "divergente|∅|∅|∅|fator_omie_diverge_da_regra|true"
  # Tolerância: 54 L × 0,055556 = 3,000024 (representação do Omie) passa; 3 × 2,99 não.
  P -q -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem)
           VALUES ('OB', 900, '61142865000691', 'L', 'UN', 18, '2026-01-01', 'manual')"
  eq "C6 54 L com Omie 3,000024 (fator de 6 casas) → conhecida 3" \
     "$(Pq -c "SELECT t_imp(15, t_item(900, 'L', 54, t_ev('L','UN',3.000024)))")" "conhecida|3|3|UN|regra_concorda_com_omie|true"
  eq "C7 54 L com Omie 2,99 → divergente (falta não vira concordância)" \
     "$(Pq -c "SELECT t_imp(16, t_item(900, 'L', 54, t_ev('L','UN',2.99)))")" "divergente|∅|∅|∅|quantidade_omie_diverge_da_regra|true"
  eq "C8 10 L ÷ 3,6 = 2,78 → fracionada, esperada NULL" \
     "$(Pq -c "SELECT t_imp(17, t_item(8689717662, 'L', 10, t_ev('L','UN',2.777778)))")" "fracionada|∅|∅|∅|conversao_nao_inteira|true"

  # ── D: mesma unidade, não contável, não movimenta ────────────────────────────────────────────
  eq "D1 UN→UN explícito, Omie igual → mesma_unidade, esperada 5" \
     "$(Pq -c "SELECT t_imp(20, t_item(777, 'UN', 5, t_ev('UN','UN',5)))")" "mesma_unidade|5|5|UN|mesma_unidade_explicita_no_omie|false"
  eq "D2 UN→UN com Omie 4 → divergente" \
     "$(Pq -c "SELECT t_imp(21, t_item(777, 'UN', 5, t_ev('UN','UN',4)))")" "divergente|∅|∅|∅|mesma_unidade_quantidade_omie_diverge|false"
  eq "D3 L→L (litro não é objeto) → desconhecida" \
     "$(Pq -c "SELECT t_imp(22, t_item(778, 'L', 54, t_ev('L','L',54)))")" "desconhecida|∅|∅|∅|unidade_estoque_nao_contavel|false"
  eq "D4 cNaoGerarMovEstoque=S → nao_movimenta" \
     "$(Pq -c "SELECT t_imp(23, t_item(8689717662, 'L', 36, t_ev('L','UN',10,NULL,'N','S')))")" "nao_movimenta|∅|∅|∅|omie_ignora_ou_nao_movimenta|false"
  eq "D5 flag ilegível → desconhecida" \
     "$(Pq -c "SELECT t_imp(24, t_item(8689717662, 'L', 36, t_ev('L','UN',10,NULL,'?','N')))")" "desconhecida|∅|∅|∅|flags_omie_ilegiveis|false"

  # ── E: vigência e conta ──────────────────────────────────────────────────────────────────────
  eq "E1 emissão ANTES da vigência (2026-02-25) → sem regra" \
     "$(Pq -c "SELECT t_imp(30, t_item(8689717662, 'L', 36, t_ev('L','UN',10)), emissao => '2026-01-10')")" "desconhecida|∅|∅|∅|sem_regra_para_conversao|false"
  eq "E2 conta CC não herda regra da OB" \
     "$(Pq -c "SELECT t_imp(31, t_item(8689717662, 'L', 36, t_ev('L','UN',10)), wh => '00000000-0000-0000-0000-00000000000c')")" "desconhecida|∅|∅|∅|sem_regra_para_conversao|false"
  P -q -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, vigente_desde, origem, suspensa)
           VALUES ('OB', 8689717662, '61142865000691', 'L', '2026-11-01', 'manual', true)"
  eq "E3 versão suspensa posterior revoga a regra → desconhecida" \
     "$(Pq -c "SELECT t_imp(32, t_item(8689717662, 'L', 36, t_ev('L','UN',10)))")" "desconhecida|∅|∅|∅|regra_suspensa|true"
  eq "E4 NF emitida antes da suspensão segue a versão antiga → conhecida" \
     "$(Pq -c "SELECT t_imp(33, t_item(8689717662, 'L', 36, t_ev('L','UN',10)), emissao => '2026-10-01')")" "conhecida|10|10|UN|regra_concorda_com_omie|true"

  # ── F: catálogo append-only e RLS ────────────────────────────────────────────────────────────
  espera_sqlstate "F1 UPDATE no catálogo" REC10 "UPDATE public.produto_conversao_fornecedor SET fator = 1 WHERE produto_omie_id = 900"
  espera_sqlstate "F2 DELETE no catálogo" REC10 "DELETE FROM public.produto_conversao_fornecedor WHERE produto_omie_id = 900"
  espera_sqlstate "F3 TRUNCATE no catálogo" REC10 "TRUNCATE public.produto_conversao_fornecedor CASCADE"
  espera_sqlstate "F4 regra histórica com fator 1 entre unidades diferentes" 23514 \
    "INSERT INTO public.produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 901, '61142865000691', 'L', 'UN', 1, '2026-01-01', 'historico_omie')"
  espera_sqlstate "F5 fator NaN" 23514 \
    "INSERT INTO public.produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 902, '61142865000691', 'L', 'UN', 'NaN', '2026-01-01', 'manual')"
  eq "F6 staff lê o catálogo" "$(Pq -c "SET test.papel='employee'; SET ROLE authenticated; SELECT count(*) > 0 FROM produto_conversao_fornecedor")" "t"
  eq "F7 customer não lê nada" "$(Pq -c "SET test.papel='customer'; SET ROLE authenticated; SELECT count(*) FROM produto_conversao_fornecedor")" "0"
  espera_sqlstate "F8 staff não grava no catálogo" 42501 \
    "SET LOCAL test.papel = 'master'; SET LOCAL ROLE authenticated; INSERT INTO public.produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 903, '61142865000691', 'L', 'UN', 2, '2026-01-01', 'manual')"
  espera_sqlstate "F9 authenticated não executa o resolvedor" 42501 \
    "SET LOCAL ROLE authenticated; PERFORM public.recebimento_resolver_conversao('OB', 1, '61142865000691', 1, '2026-01-01', NULL)"

  # ── G: guarda do item na fronteira de escrita ────────────────────────────────────────────────
  local ch_desc ch_conh
  ch_desc="$(printf '%044d' 1)"; ch_conh="$(printf '%044d' 10)"
  espera_sqlstate "G1 contar item sem esperada" REC11 \
    "UPDATE public.nfe_recebimento_itens i SET quantidade_conferida = 1, status_item = 'em_conferencia' FROM public.nfe_recebimentos r WHERE r.id = i.nfe_recebimento_id AND r.chave_acesso = '$ch_desc'"
  espera_sqlstate "G2 marcar conferido item sem esperada" REC11 \
    "UPDATE public.nfe_recebimento_itens i SET status_item = 'conferido' FROM public.nfe_recebimentos r WHERE r.id = i.nfe_recebimento_id AND r.chave_acesso = '$ch_desc'"
  eq "G3 contar item conhecido segue normal" \
     "$(Pq -c "UPDATE nfe_recebimento_itens i SET quantidade_conferida = 3, status_item = 'em_conferencia' FROM nfe_recebimentos r WHERE r.id = i.nfe_recebimento_id AND r.chave_acesso = '$ch_conh' RETURNING i.quantidade_conferida")" "3"
  espera_sqlstate "G4 reescrever a esperada depois do import" REC12 \
    "UPDATE public.nfe_recebimento_itens i SET quantidade_esperada = 36 FROM public.nfe_recebimentos r WHERE r.id = i.nfe_recebimento_id AND r.chave_acesso = '$ch_conh'"
  espera_sqlstate "G5 promover desconhecida a conhecida na mão" REC12 \
    "UPDATE public.nfe_recebimento_itens i SET conversao_status = 'mesma_unidade', quantidade_esperada = 36, quantidade_convertida = 36, unidade_estoque = 'UN' FROM public.nfe_recebimentos r WHERE r.id = i.nfe_recebimento_id AND r.chave_acesso = '$ch_desc'"
  # Item legado (pré-1.1, conversao_status NULL) segue editável como antes.
  P -q -c "INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, quantidade_esperada)
           SELECT id, 2, 'legado', 'UN', 4, 4 FROM nfe_recebimentos WHERE chave_acesso = '$ch_conh'"
  eq "G6 item legado segue contável" \
     "$(Pq -c "UPDATE nfe_recebimento_itens SET quantidade_conferida = 4, status_item = 'conferido' WHERE descricao = 'legado' RETURNING quantidade_conferida")" "4"
  espera_sqlstate "G7 constraint: estado resolvido sem esperada" 23514 \
    "INSERT INTO public.nfe_recebimento_itens (nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, conversao_status) SELECT id, 3, 'x', 'UN', 1, 'conhecida' FROM public.nfe_recebimentos WHERE chave_acesso = '$ch_conh'"

  # ── H: a semente só traz embalagens medidas (a reprodução in-sample roda contra a PROD, no PR) ──
  eq "H2 nenhuma regra semeada com fator fora das embalagens medidas" \
     "$(Pq -c "SELECT count(*) FROM produto_conversao_fornecedor WHERE origem = 'historico_omie' AND fator NOT IN (18, 3.6, 0.9, 0.81, 5, 3.24, 20)")" "0"

  # ── Z: PRE anti-deriva — RPC viva diferente aborta o apply e nada muda ───────────────────────
  P -q -c "CREATE OR REPLACE FUNCTION public.importar_nfe_recebimento(p_cabecalho jsonb, p_itens jsonb, p_origem text) RETURNS jsonb LANGUAGE sql SET search_path TO 'public', 'pg_temp' AS \$f\$ SELECT '{}'::jsonb \$f\$"
  if P -q -1 -f "$SQL" >"$WORK/z1.log" 2>&1; then bad "Z1 PRE" "aplicou sobre RPC derivada"; else
    if grep -q "PRE FALHOU" "$WORK/z1.log"; then ok "Z1 PRE aborta sobre RPC derivada"; else bad "Z1 PRE" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/z1.log" | cut -c1-200)"; fi
  fi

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
# Cada entrada `nome:ASSERT` — o assert que TEM de ficar vermelho com aquela sabotagem (idioma do
# scripts/falsificar-exige-assert-gate.ts: a declaração chega ao grep do log da suíte sabotada).
SABOTAGENS="
fator_ausente_vira_1:B2
sem_concordancia_com_omie:C2
tolerancia_larga:C7
regra_sozinha_autoriza:B1
litro_contavel:D3
ignora_vigencia:E1
ignora_suspensao:E3
catalogo_mutavel:F1
conta_sem_guarda:G1
decisao_reescrevivel:G4
"
# A sabotagem de cada nome: <âncora literal do arquivo REAL> e <substituto>, aplicados num ESPELHO.
ancora_de() {
  case "$1" in
    fator_ausente_vira_1) ANC="v_status := 'desconhecida'; v_motivo := 'sem_regra_para_conversao';"
      SUB="v_qc := p_quantidade_nfe; v_status := 'conhecida'; v_motivo := 'sem_regra_para_conversao';" ;;
    sem_concordancia_com_omie) ANC="ELSIF abs(v_qc - v_q_omie) > v_tol THEN"; SUB="ELSIF false THEN" ;;
    tolerancia_larga) ANC="v_tol := 1e-6 * greatest"; SUB="v_tol := 1e-2 * greatest" ;;
    regra_sozinha_autoriza) ANC="v_status := 'desconhecida'; v_motivo := 'sem_evidencia_omie';"
      SUB="v_un_nf := 'L'; v_un_est := 'UN'; v_ign := 'N'; v_nmov := 'N'; v_q_omie := p_quantidade_nfe / 3.6; v_status := 'conhecida'; v_qc := p_quantidade_nfe / 3.6; SELECT * INTO v_regra FROM public.produto_conversao_fornecedor WHERE produto_omie_id = p_produto_omie_id LIMIT 1; v_achou := FOUND;" ;;
    litro_contavel) ANC="ARRAY['UN', 'UNID'"; SUB="ARRAY['L', 'UN', 'UNID'" ;;
    ignora_vigencia) ANC="AND c.vigente_desde <= p_data_emissao"; SUB="" ;;
    ignora_suspensao) ANC="IF v_achou AND v_regra.suspensa THEN"; SUB="IF false THEN" ;;
    catalogo_mutavel) ANC="  RAISE EXCEPTION 'produto_conversao_fornecedor e append-only: % recusado (publique versao nova ou suspensa)', TG_OP"
      SUB="  RETURN NULL; RAISE EXCEPTION 'x %', TG_OP" ;;
    conta_sem_guarda) ANC="  IF NEW.quantidade_esperada IS NULL"; SUB="  IF false AND NEW.quantidade_esperada IS NULL" ;;
    decisao_reescrevivel) ANC="     OR NEW.quantidade_esperada IS DISTINCT FROM OLD.quantidade_esperada"; SUB="" ;;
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
