#!/usr/bin/env bash
# Prova PG17 — F2 da conciliacao bancaria: banco_conciliacao_classificar (fila de LEITURA, sem escrita no Omie).
# Migration sob prova: supabase/migrations/20261212220000_banco_conciliacao_f2.sql (aplicada 2x: idempotente).
# Dependencia (aplicada antes, INTACTA): 20261121123119_banco_extrato_f1.sql, com os stubs da prova dela
# (funcao stubs() extraida de db/test-banco-extrato-f1.sh).
#
# Fixtures anonimizadas no formato do OFX Itau (descricoes no padrao real, nomes e documentos FICTICIOS; o CPF
# do "socio" e inventado). Conta Oben (ncodcc 1001), out/2026. Uma linha por comportamento:
#   L01 R1 PIX enviado ao socio (com baixa de mesmo valor: a R1 vem ANTES)   L02 R1 PIX recebido do socio
#   L03 socio sem regra (TED) com baixa igual -> fora da busca               L04 valor+data exatos
#   L05 valor exato, data +2                 L06 grupo de 2 baixas (BOLETOS RECEBIDOS)   L07 grupo ambiguo
#   L08 tarifa com baixa igual (coincidencia) L09 desconto (credito)  L09b desconto com baixa igual
#   L10 sem candidato (e congelada por decisao humana na 2a rodada)   L11 aproximado (+5%)
#   L12/L12e DARF + estorno (L12c DARF de outro valor, isca)           L13 giro sem baixa  L13b giro com baixa
#   L14 titulo unico via apelido fornecedor  L15 titulo ambiguo (CNPJ no titulo)  L16 titulo sem referencia
#   L17 baixa de titulo CANCELADO   L18 baixa corrigida para 0 (versao velha 777 nao ressuscita)
#   L19 baixa ausente do Omie       L20a/L20b duas linhas, uma baixa (exclusividade)
#   L21 sem candidato que vira ja_registrado quando a baixa chega (2a rodada)
#   LC1 linha da colacor com o mesmo CPF (escopo: a rodada da oben nao toca)
#
# Ao FIM, por cima de tudo, o lote 12 do scanner (20270101200100_seg_lote12_financeiro_so_master.sql, 2x): ancora e
# conferido so master, e a classificacao fora do alcance de authenticated. Os asserts l12_* provam o estado VIVO;
# os f2_gate_* acima provam a F2 como nasceu (authenticated ainda executava).
#
# Rodar:  bash db/test-banco-conciliacao-f2.sh > log 2>&1; echo "exit=$?"   (NAO pipe pra tail — engole o exit)
#         LOCALE_TESTE=pt_BR.UTF-8 bash db/test-banco-conciliacao-f2.sh      (o 2o idioma — money-path.md)
#         bash db/test-banco-conciliacao-f2.sh --falsificar                  (controle verde + 1 camada por vez)
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIG_F1="$REPO_ROOT/supabase/migrations/20261121123119_banco_extrato_f1.sql"
MIG="$REPO_ROOT/supabase/migrations/20261212220000_banco_conciliacao_f2.sql"
TESTE_F1="$REPO_ROOT/db/test-banco-extrato-f1.sh"
MIG12="$REPO_ROOT/supabase/migrations/20270101200100_seg_lote12_financeiro_so_master.sql"

if [ "${1:-}" = "--falsificar" ]; then
  # <sabotagem>:<VERMELHOS> — IDs unidos por "," = E: TODOS tem de aparecer como "FAIL <id> " no log sabotado.
  SABOTAGENS="r1_desligada:f2_r1_enviado,f2_r1_recebido
    r1_e_exclusao_desligadas:f2_r1_antes_da_busca
    socio_na_busca:f2_socio_fora_da_busca
    desconto_depois:f2_desconto_antes_da_busca
    tarifa_regex:f2_tarifa
    grupo_sem_unicidade:f2_grupo_ambiguo
    grupo_so_pares:f2_grupo_triplo
    titulo_status_aberto:f2_baixa_proposta
    titulo_sem_referencia:f2_titulo_sem_referencia
    dedup_invertido:f2_versao_vencedora
    valor_antes_do_dedup:f2_versao_vencedora
    cancelado_entra:f2_baixa_titulo_cancelado
    ausente_entra:f2_baixa_ausente
    sem_marcar_usada:f2_exclusividade
    sem_unique_baixa_sem_pos:f2_baixa_unique_estrutural
    sem_unique_baixa:f2_migration_aplica
    decidida_reclassifica:f2_rodada2_executa
    decidida_sem_as_duas_camadas:f2_decidida_congelada
    gate_aberto:f2_gate_sem_acesso,f2_gate_outra_empresa
    anon_exec_sem_pos:f2_rpc_acl
    anon_exec:f2_migration_aplica
    evento_mutavel:f2_evento_append_only
    apelido_sem_master:f2_apelido_so_master
    evento_sempre:f2_reclassificar_idempotente
    doc_sem_fronteira:f2_doc_fronteira
    doc_dois_vira_um:f2_doc_dois_documentos
    par_sem_valor:f2_darf_par
    giro_antes:f2_giro_depois_da_busca
    exato_vira_3d:f2_exato
    escopo_sem_conta:f2_escopo_outra_empresa
    seed_sem_on_conflict:f2_idempotente
    socio_so_doc_unico:f2_socio_com_dois_documentos
    titulo_soma_ignorada:f2_baixa_cancelada_no_espelho
    titulo_pago_zero_ignorado:f2_titulo_vigente_pago_zero
    titulo_comprometido_ignorado:f2_titulo_comprometido_nao_sustenta_outra
    upsert_linha_a_linha:f2_troca_de_titulo
    l12_ancora_sem_master:l12_migration_aplica
    l12_ancora_sem_master_sem_pos:l12_ancora_employee,l12_ancora_permissao_avulsa
    l12_conferido_sem_master:l12_migration_aplica
    l12_conferido_sem_master_sem_pos:l12_conferido_employee
    l12_classificar_sem_revoke:l12_migration_aplica
    l12_classificar_sem_revoke_sem_pos:l12_classificar_master_logado,l12_classificar_acl
    l12_gate_depois_da_consulta_sem_pos:l12_ancora_gate_antes_da_consulta
    l12_conferido_gate_depois_da_trava_sem_pos:l12_conferido_gate_antes_da_consulta"
  LOGDIR="$(mktemp -d "${TMPDIR:-/tmp}/falsifica-banco-conciliacao-f2.XXXXXX")"
  echo "== CONTROLE (locale=${LOCALE_TESTE:-C}) =="
  if ! SABOTAGEM="" bash "$0" > "$LOGDIR/controle.log" 2>&1; then
    echo "controle VERMELHO — falsificacao abortada (log: $LOGDIR/controle.log)"; tail -15 "$LOGDIR/controle.log"; exit 1
  fi
  grep -q "^FIM-OK banco-conciliacao-f2" "$LOGDIR/controle.log" || { echo "controle sem marcador de fim"; exit 1; }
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
PORT="${PGPORT_TEST:-5827}"
LOC="${LOCALE_TESTE:-C}"
export LC_ALL="$LOC" LANG="$LOC"
DATA="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-banco-conciliacao-f2.XXXXXX")/data"
MIG_USADA="$(dirname "$DATA")/mig.sql"
# shellcheck disable=SC2329  # invocada via trap
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT

MIG12_USADA="$(dirname "$DATA")/mig12.sql"
for f in "$MIG" "$MIG_F1" "$TESTE_F1" "$MIG12"; do
  [ -f "$f" ] || { echo "FAIL f2_migration_aplica — arquivo ausente: $f"; echo "PASS=0 FAIL=1"; exit 1; }
done
cp "$MIG" "$MIG_USADA"
cp "$MIG12" "$MIG12_USADA"
sabotar12() { local guarda="$MIG_USADA"; MIG_USADA="$MIG12_USADA"; sabotar "$1" "$2"; MIG_USADA="$guarda"; }
sem_pos12() { sabotar12 "RAISE EXCEPTION 'POS FALHOU" "RAISE NOTICE 'POS FALHOU"; }
l12_tira_gate_ancora() { sabotar12 "  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: so master" "  IF false THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: so master"; }
l12_tira_gate_conferido() { sabotar12 "  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: so master" "  IF false THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: so master"; }
l12_tira_revoke() { sabotar12 "REVOKE EXECUTE ON FUNCTION public.banco_conciliacao_classificar(text,uuid,date,date) FROM PUBLIC, anon, authenticated;" ""; }
sabotar() { # $1 = de, $2 = para (literal; substitui TODAS as ocorrencias; padrao ausente = erro)
  python3 -I - "$MIG_USADA" "$1" "$2" <<'PY' || exit 2
import sys
p, de, para = sys.argv[1:]
s = open(p, encoding="utf-8").read()
if de not in s:
    sys.exit("padrao ausente: " + de)
open(p, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
# desarma a POS (RAISE vira NOTICE): prova a camada do TESTE sozinha
sem_pos() { sabotar "RAISE EXCEPTION 'POSTCONDICAO FALHOU" "RAISE NOTICE 'POSTCONDICAO FALHOU"; }
case "${SABOTAGEM:-}" in
  "") ;;
  r1_desligada)          sabotar "g.etapa = 'contraparte'" "g.etapa = 'contraparte_desligada'" ;;
  socio_na_busca)        sabotar "WHERE x.socio AND NOT EXISTS" "WHERE false AND NOT EXISTS" ;;
  # a exclusao do socio TAMBEM protege a ordem da R1: so as duas desligadas expoem a busca
  r1_e_exclusao_desligadas) sabotar "g.etapa = 'contraparte'" "g.etapa = 'contraparte_desligada'"
                         sabotar "WHERE x.socio AND NOT EXISTS" "WHERE false AND NOT EXISTS" ;;
  desconto_depois)       sabotar "'DESCONTO_DUPLICATAS', 1, 'antes_busca'" "'DESCONTO_DUPLICATAS', 1, 'depois_busca'" ;;
  tarifa_regex)          sabotar "'TARIFA', 1, 'antes_busca', 'D', '^TAR'" "'TARIFA', 1, 'antes_busca', 'D', '^TARX'" ;;
  grupo_sem_unicidade)   sabotar "IF v_n = 1 THEN" "IF v_n >= 1 THEN" ;;
  grupo_so_pares)        sabotar "JOIN _bc_cand e ON c.ncodbaixa < e.ncodbaixa AND a.v + c.v + e.v = x.v" "JOIN _bc_cand e ON false" ;;
  titulo_status_aberto)  sabotar "p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE') AND p.ausente_omie_desde IS NULL" "p.ausente_omie_desde IS NULL" ;;
  titulo_sem_referencia) sabotar "a.doc_digitos = x.doc AND a.tipo = 'fornecedor'" "a.tipo = 'fornecedor'" ;;
  dedup_invertido)       sabotar "ORDER BY (m.omie_ncodmov < 0) DESC, m.updated_at DESC" "ORDER BY (m.omie_ncodmov < 0) ASC, m.updated_at DESC" ;;
  valor_antes_do_dedup)  sabotar "       AND m.omie_ncodbaixa IS NOT NULL
  )" "       AND m.omie_ncodbaixa IS NOT NULL AND m.valor > 0
  )" ;;
  cancelado_entra)       sabotar "AND r.status_titulo NOT IN ('RECEBIDO', 'PAGTO PARCIAL')))" "AND false))" ;;
  ausente_entra)         sabotar "AND a.ausente_omie_desde IS NULL" "" ;;
  sem_marcar_usada)      sabotar "UPDATE _bc_baixa SET usada = true WHERE ncodbaixa = b.ncodbaixa;" "NULL;" ;;
  sem_unique_baixa_sem_pos) sabotar "  CONSTRAINT banco_conciliacao_baixa_exclusiva_key UNIQUE (company, omie_ncodbaixa)," ""; sem_pos ;;
  sem_unique_baixa)      sabotar "  CONSTRAINT banco_conciliacao_baixa_exclusiva_key UNIQUE (company, omie_ncodbaixa)," "" ;;
  # sem a exclusao da linha decidida a rodada ABORTA no UNIQUE por linha (falha fechada: o DELETE poupa a decidida)
  decidida_reclassifica) sabotar "WHERE c.banco_extrato_linha_id = l.id AND c.decidido_em IS NOT NULL);" "WHERE false);" ;;
  decidida_sem_as_duas_camadas) sabotar "WHERE c.banco_extrato_linha_id = l.id AND c.decidido_em IS NOT NULL);" "WHERE false);"
                         sabotar "WHERE c.banco_extrato_linha_id = r.linha_id AND c.decidido_em IS NULL;" "WHERE c.banco_extrato_linha_id = r.linha_id;" ;;
  gate_aberto)           sabotar "OR coalesce(public.fin_user_can_access(p_company), false)) THEN" "OR true) THEN" ;;
  anon_exec_sem_pos)     sabotar "REVOKE ALL ON FUNCTION public.banco_conciliacao_classificar(text, uuid, date, date) FROM PUBLIC, anon;" ""; sem_pos ;;
  anon_exec)             sabotar "REVOKE ALL ON FUNCTION public.banco_conciliacao_classificar(text, uuid, date, date) FROM PUBLIC, anon;" "" ;;
  evento_mutavel)        sabotar "RAISE EXCEPTION 'banco_conciliacao_evento e append-only (% barrado)', TG_OP USING ERRCODE = '42501';" "RETURN OLD;" ;;
  apelido_sem_master)    sabotar "USING (public.has_role(auth.uid(), 'master'::public.app_role) AND public.fin_user_can_access(company));" "USING (public.fin_user_can_access(company));" ;;
  evento_sempre)         sabotar "   WHERE c.id IS NULL
      OR (c.estado" "   WHERE true
      OR (c.estado" ;;
  doc_sem_fronteira)     sabotar "'(?<![0-9.])(" "'(" ;;
  doc_dois_vira_um)      sabotar "CASE WHEN cardinality(d) = 1 THEN d[1] END" "CASE WHEN cardinality(d) >= 1 THEN d[1] END" ;;
  par_sem_valor)         sabotar "WHERE o.sentido <> x.sentido AND o.v = x.v AND o.d ~ x.padrao_par" "WHERE o.sentido <> x.sentido AND o.d ~ x.padrao_par" ;;
  giro_antes)            sabotar "'CAPITAL_GIRO', 1, 'depois_busca'" "'CAPITAL_GIRO', 1, 'antes_busca'" ;;
  exato_vira_3d)         sabotar "AND k.v = x.v AND k.data = x.data" "AND k.v = x.v AND abs(k.data - x.data) <= 3" ;;
  escopo_sem_conta)      sabotar "WHERE l.banco_conta_id = p_banco_conta_id AND l.company = p_company" "WHERE true" ;;
  seed_sem_on_conflict)  sabotar "ON CONFLICT (codigo, versao) DO NOTHING;" ";" ;;
  socio_so_doc_unico)    sabotar "a.doc_digitos = ANY (public.banco_extrato_docs_digitos(l.descricao))) AS socio" "a.doc_digitos = public.banco_extrato_doc_digitos(l.descricao)) AS socio" ;;
  titulo_soma_ignorada)  sabotar "AND st.n >= 2 AND st.soma > tv.liquido + 0.01)" "AND false)" ;;
  titulo_pago_zero_ignorado) sabotar "                        AND tv.pago = 0)" "                        AND false)" ;;
  titulo_comprometido_ignorado) sabotar "AND c.alvo_omie_codigo_lancamento = a.omie_codigo_lancamento" "AND false" ;;
  # volta ao UPSERT linha a linha (o desenho antes do Codex): a troca de titulo viola o UNIQUE parcial no meio
  upsert_linha_a_linha)  sabotar "   WHERE c.banco_extrato_linha_id = r.linha_id AND c.decidido_em IS NULL;" "   WHERE false;"
                         sabotar "r.composicao, now()
    FROM _bc_res r;" "r.composicao, now()
    FROM _bc_res r
  ON CONFLICT (banco_extrato_linha_id) DO UPDATE SET estado = EXCLUDED.estado, regra_codigo = EXCLUDED.regra_codigo,
     regra_versao = EXCLUDED.regra_versao, motivo = EXCLUDED.motivo, alvo_tipo = EXCLUDED.alvo_tipo,
     alvo_omie_ncodbaixa = EXCLUDED.alvo_omie_ncodbaixa, alvo_omie_codigo_lancamento = EXCLUDED.alvo_omie_codigo_lancamento,
     categoria_proposta = EXCLUDED.categoria_proposta, diferenca_centavos = EXCLUDED.diferenca_centavos,
     composicao = EXCLUDED.composicao, classificado_em = EXCLUDED.classificado_em;" ;;
  l12_ancora_sem_master)             l12_tira_gate_ancora ;;
  l12_ancora_sem_master_sem_pos)     l12_tira_gate_ancora; sem_pos12 ;;
  l12_conferido_sem_master)          l12_tira_gate_conferido ;;
  l12_conferido_sem_master_sem_pos)  l12_tira_gate_conferido; sem_pos12 ;;
  l12_classificar_sem_revoke)        l12_tira_revoke ;;
  l12_classificar_sem_revoke_sem_pos) l12_tira_revoke; sem_pos12 ;;
  # o gate de master so DEPOIS da consulta da conta: o funcionario passa a distinguir conta que existe da que nao existe
  l12_gate_depois_da_consulta_sem_pos)
    sabotar12 "  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: so master registra ancora' USING ERRCODE = '42501';
  END IF;
" ""
    sabotar12 "  IF NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: sem acesso" "  IF NOT public.has_role(v_uid, 'master'::public.app_role) OR NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_conta_registrar_ancora: sem acesso"
    sem_pos12 ;;
  # o gate de master so DEPOIS da leitura com trava do arquivo: o funcionario trava a linha e distingue arquivo que existe
  l12_conferido_gate_depois_da_trava_sem_pos)
    sabotar12 "  IF NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: so master marca conferido' USING ERRCODE = '42501';
  END IF;
" ""
    sabotar12 "  IF NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: sem acesso" "  IF NOT public.has_role(v_uid, 'master'::public.app_role) OR NOT public.fin_user_can_access(v_company) THEN
    RAISE EXCEPTION 'banco_extrato_marcar_conferido: sem acesso"
    sem_pos12 ;;
  *) echo "sabotagem desconhecida: $SABOTAGEM"; exit 2 ;;
esac
[ -n "${SABOTAGEM:-}" ] && echo "SABOTAGEM ATIVA: $SABOTAGEM"

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null || { echo "initdb falhou"; exit 1; }
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$(dirname "$DATA")/pg.log" -w start >/dev/null || { echo "pg_ctl falhou"; exit 1; }
DB=prove
P()  { "$PGBIN/psql" -X -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U postgres -d "$DB" "$@"; }
Pq() { P -qAt "$@"; }
# a API real entra como `authenticator` (session_user) e troca de papel; o gate da RPC distingue isso do postgres
PA() { "$PGBIN/psql" -X -v ON_ERROR_STOP=1 -p "$PORT" -h /tmp -U authenticator -d "$DB" -qAt "$@"; }

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS $1"; PASS=$((PASS+1)); else echo "FAIL $1 — obtido [$2] esperado [$3]"; FAIL=$((FAIL+1)); fi; }

# estado <uid|''> <role> <sql> -> SQLSTATE do comando (00000 = executou), rodado como a API (authenticator)
estado() {
  local out runner=PA
  [ "$2" = postgres ] && runner=Pq
  out=$($runner 2>&1 <<SQL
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
# roda <uid|''> <inicio> <fim> -> "ok" ou "erro:<mensagem>" (o exit da chamada e o veredito, nunca ignorado)
roda() {
  local out rc
  if [ -n "$1" ]; then
    out=$(PA -c "SET test.uid = '$1'; SET ROLE authenticated; SELECT count(*) FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '$2', '$3')" 2>&1); rc=$?
  else
    out=$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '$2', '$3')" 2>&1); rc=$?
  fi
  if [ "$rc" -eq 0 ]; then echo ok; else echo "erro:$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"; fi
}
como() { PA -c "SET test.uid = '$1'; SET ROLE authenticated; $2" | tail -1; }

U_SEM=00000000-0000-0000-0000-0000000000a1     # autenticado sem permissao financeira
U_OBEN=00000000-0000-0000-0000-0000000000a2    # fin_permissoes: so oben (nao master)
U_MASTER=00000000-0000-0000-0000-0000000000a4  # master

echo "=== setup PG17 :$PORT locale=$LOC ==="
STUBS_F1="$(awk '/^stubs\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$TESTE_F1")"
case "$STUBS_F1" in
  "stubs() {"*"SQL"*"}") ;;
  *) echo "FAIL f2_migration_aplica — nao extraiu stubs() de $TESTE_F1"; echo "PASS=0 FAIL=1"; exit 1 ;;
esac
eval "$STUBS_F1"
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove || { echo "createdb falhou"; exit 1; }
stubs prove || { echo "stubs falharam"; exit 1; }

# o que a F2 LE e a F1 nao cria: tipos medidos em prod (information_schema, 2026-12-12); RLS = a de prod.
P -q <<'SQL' || { echo "fixture de esquema falhou"; exit 1; }
ALTER ROLE authenticator LOGIN;
GRANT anon, authenticated, service_role TO authenticator;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $f$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role::text) $f$;
CREATE TABLE public.fin_movimentacoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), company text NOT NULL, omie_ncodmov bigint NOT NULL, omie_ncodcc bigint,
  natureza text, valor numeric(15,2), omie_codigo_lancamento bigint, omie_ncodbaixa bigint, categoria_descricao text,
  tipo_documento text, data_credito_omie date, data_pagamento_omie date, data_movimento date, ausente_omie_desde timestamptz,
  resumo_val_pago numeric, resumo_val_liquido numeric, resumo_lido_em timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.fin_contas_receber (company text NOT NULL, omie_codigo_lancamento bigint NOT NULL, omie_codigo_cliente bigint,
  cnpj_cpf text, saldo numeric, status_titulo text, ausente_omie_desde timestamptz);
CREATE TABLE public.fin_contas_pagar (company text NOT NULL, omie_codigo_lancamento bigint NOT NULL, omie_codigo_cliente_fornecedor bigint,
  cnpj_cpf text, saldo numeric, status_titulo text, ausente_omie_desde timestamptz, excluido_omie_em timestamptz);
ALTER TABLE public.fin_movimentacoes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fin_contas_receber ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fin_contas_pagar ENABLE ROW LEVEL SECURITY;
CREATE POLICY fin_mov_select ON public.fin_movimentacoes FOR SELECT TO authenticated USING (public.fin_user_can_access(company));
CREATE POLICY fin_cr_select ON public.fin_contas_receber FOR SELECT TO authenticated USING (public.fin_user_can_access(company));
CREATE POLICY fin_cp_select ON public.fin_contas_pagar FOR SELECT TO authenticated USING (public.fin_user_can_access(company));

INSERT INTO public.fin_contas_correntes (company, omie_ncodcc, descricao, banco, agencia, numero_conta, tipo, ativo) VALUES
  ('colacor', 2001, 'Itau Colacor', '341', '0000', '00000-0', 'CC', true),
  ('oben',    1001, 'Itau Oben',    '341', '0000', '00000-1', 'CC', true);
INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-0000-0000-0000000000a4', 'master');
INSERT INTO public.fin_permissoes (user_id, empresas) VALUES
  ('00000000-0000-0000-0000-0000000000a2', '{oben}'), ('00000000-0000-0000-0000-0000000000a4', '{}');
SQL

echo "=== aplica a F1 (dependencia, intacta) ==="
P -q -f "$MIG_F1" > "$(dirname "$DATA")/f1.log" 2>&1 || { echo "FAIL f2_migration_aplica — F1 nao aplicou: $(head -c 400 "$(dirname "$DATA")/f1.log")"; echo "PASS=0 FAIL=1"; exit 1; }

echo "=== aplica a migration (1a vez) ==="
if P -q -1 -f "$MIG_USADA" > "$(dirname "$DATA")/mig1.log" 2>&1; then
  echo "PASS f2_migration_aplica"; PASS=$((PASS+1))
else
  echo "FAIL f2_migration_aplica — $(head -c 600 "$(dirname "$DATA")/mig1.log")"; FAIL=$((FAIL+1))
fi
echo "=== aplica a migration (2a vez: idempotente) ==="
if P -q -1 -f "$MIG_USADA" > "$(dirname "$DATA")/mig2.log" 2>&1; then
  eq f2_idempotente "$(Pq -c "SELECT count(*) FROM public.banco_regra")" "7"
else
  echo "FAIL f2_idempotente — $(head -c 400 "$(dirname "$DATA")/mig2.log")"; FAIL=$((FAIL+1))
fi

ID_OBEN=$(Pq -c "SELECT id FROM public.banco_conta WHERE company='oben'")
ID_COL=$(Pq -c "SELECT id FROM public.banco_conta WHERE company='colacor'")
[ -n "$ID_OBEN" ] && [ -n "$ID_COL" ] || { echo "FAIL f2_migration_aplica — seed de banco_conta da F1 ausente"; echo "PASS=$PASS FAIL=$((FAIL+1))"; exit 1; }

echo "=== fixtures ==="
P -q -v oben="$ID_OBEN" -v col="$ID_COL" <<'SQL' || { echo "FAIL f2_fixture — fixtures nao entraram"; echo "PASS=$PASS FAIL=$((FAIL+1))"; exit 1; }
INSERT INTO public.banco_extrato_arquivo (id, company, banco_conta_id, formato, storage_path, sha256, periodo_inicio, periodo_fim,
  saldo_inicial_centavos, saldo_final_centavos, saldo_abertura_centavos, qtd_linhas, qtd_linhas_novas, status, enviado_por, gerado_em)
VALUES ('00000000-0000-0000-0000-00000000f001', 'oben', :'oben', 'ofx', :'oben' || '/a.ofx', repeat('a', 64), '2026-10-01', '2026-10-31',
        0, 0, 0, 0, 0, 'aceito', '00000000-0000-0000-0000-0000000000a4', '2026-11-01 10:00-03'),
       ('00000000-0000-0000-0000-00000000f002', 'colacor', :'col', 'ofx', :'col' || '/a.ofx', repeat('b', 64), '2026-10-01', '2026-10-31',
        0, 0, 0, 0, 0, 'aceito', '00000000-0000-0000-0000-0000000000a4', '2026-11-01 10:00-03');

CREATE TEMP TABLE fx (tag text, data date, sentido char(1), v bigint, descricao text);
INSERT INTO fx VALUES
  ('L01', '2026-10-06', 'D',  229999, 'PIX ENVIADO FULANO DE TAL BELTRANO 111.222.333-96'),
  ('L02', '2026-10-02', 'C', 1102306, 'PIX RECEBIDO FULANO C02/10 FULANO DE TAL BELTRANO 111.222.333-96'),
  ('L03', '2026-10-07', 'D',   50000, 'TED ENVIADA FULANO DE TAL 111.222.333-96'),
  ('L04', '2026-10-08', 'C',  150000, 'PIX RECEBIDO CLIENTE XIS 12.345.678/0001-95'),
  ('L05', '2026-10-09', 'D',   80000, 'BOLETO PAGO FORNECEDOR YPS 98.765.432/0001-10'),
  ('L06', '2026-10-13', 'C',  300000, 'BOLETOS RECEBIDOS 13/10S'),
  ('L06t','2026-10-03', 'C',  600000, 'BOLETOS RECEBIDOS 03/10S'),
  ('L07', '2026-10-20', 'C',  100000, 'BOLETOS RECEBIDOS 20/10S'),
  ('L08', '2026-10-01', 'D',    4840, 'TAR/CUSTAS COBRANCA'),
  ('L09', '2026-10-05', 'C', 2887579, 'DESCONTO DUPLICATAS'),
  ('L09b','2026-10-01', 'C',     370, 'TIT DESC PG MAX 123456'),
  ('L10', '2026-10-21', 'D',  123456, 'PAGAMENTOS DIVERSOS'),
  ('L11', '2026-10-27', 'C',  105000, 'PIX RECEBIDO CLIENTE ZE 11.111.111/0001-91'),
  ('L12', '2026-10-14', 'D',   78800, 'DA REC FED DARF C123456'),
  ('L12c','2026-10-15', 'D',   10000, 'DA REC FED DARF C999999'),
  ('L12e','2026-10-16', 'C',   78800, 'EST REC FED DARF C123456'),
  ('L13', '2026-10-15', 'D',  411719, 'PARCIAL GIRO 01/12'),
  ('L13b','2026-10-23', 'D',  200000, 'PARCELA GIRO 02/12'),
  ('L14', '2026-10-28', 'D',  345663, 'BOLETO PAGO FORNECEDOR WE 22.222.222/0001-91'),
  ('L15', '2026-10-29', 'D',   50000, 'BOLETO PAGO FORNECEDOR VE 33.333.333/0001-91'),
  ('L16', '2026-10-30', 'D',   60000, 'PIX ENVIADO TERCEIRO QUALQUER 44.444.444/0001-91'),
  ('L17', '2026-10-03', 'C',   99900, 'PIX RECEBIDO CLIENTE CANCELADO'),
  ('L18', '2026-10-10', 'C',   77700, 'PIX RECEBIDO CLIENTE CORRIGIDO'),
  ('L19', '2026-10-17', 'C',   88800, 'PIX RECEBIDO CLIENTE SUMIDO'),
  ('L20a','2026-10-24', 'C',   25000, 'PIX RECEBIDO CLIENTE A'),
  ('L20b','2026-10-24', 'C',   25000, 'PIX RECEBIDO CLIENTE B'),
  ('L21', '2026-10-31', 'C',   12345, 'PIX RECEBIDO CLIENTE TARDIO');
INSERT INTO public.banco_extrato_linha (id, company, banco_conta_id, arquivo_id, data, sentido, valor_centavos, descricao, id_bancario, chave)
SELECT md5('linha-' || tag)::uuid, 'oben', :'oben', '00000000-0000-0000-0000-00000000f001', data, sentido, v, descricao, tag, tag FROM fx;
INSERT INTO public.banco_extrato_linha (id, company, banco_conta_id, arquivo_id, data, sentido, valor_centavos, descricao, id_bancario, chave)
VALUES (md5('linha-LC1')::uuid, 'colacor', :'col', '00000000-0000-0000-0000-00000000f002', '2026-10-06', 'D', 229999,
        'PIX ENVIADO FULANO DE TAL BELTRANO 111.222.333-96', 'LC1', 'LC1');

-- o "socio" (CPF FICTICIO) so na oben; fornecedor WE -> cadastro Omie 777
INSERT INTO public.banco_contraparte_apelido (company, doc_digitos, tipo, omie_codigo_cliente) VALUES
  ('oben', '11122233396', 'socio', 555),
  ('oben', '22222222000191', 'fornecedor', 777);

-- baixas (otica CONTA_CORRENTE_*, chave -nCodBaixa) na conta Oben 1001
INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodcc, natureza, valor, omie_codigo_lancamento, omie_ncodbaixa,
                                      categoria_descricao, tipo_documento, data_credito_omie, ausente_omie_desde, updated_at) VALUES
  ('oben', -4001, 1001, 'BAXP', 2299.99, 8001, 4001, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-06', NULL, now()),  -- isca L01
  ('oben', -4003, 1001, 'BAXP',  500.00, 8003, 4003, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-07', NULL, now()),  -- isca L03
  ('oben', -5001, 1001, 'BAXR', 1500.00, 8101, 5001, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-08', NULL, now()),  -- L04
  ('oben', -5000, 1001, 'BAXR', 1500.00, 8100, 5000, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-07', NULL, now()),  -- isca do exato (-1 dia)
  ('oben', -5002, 1001, 'BAXP',  800.00, 8102, 5002, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-11', NULL, now()),  -- L05 (+2)
  ('oben', -5003, 1001, 'BAXP',  800.00, 8103, 5003, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-14', NULL, now()),  -- fora de +-3
  ('oben', -5010, 1001, 'BAXR', 1000.00, 8110, 5010, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-13', NULL, now()),  -- L06
  ('oben', -5011, 1001, 'BAXR', 2000.00, 8111, 5011, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-12', NULL, now()),  -- L06
  ('oben', -5012, 1001, 'BAXR',  700.00, 8112, 5012, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-05', NULL, now()),  -- fora da janela
  ('oben', -5013, 1001, 'BAXR', 1000.00, 8113, 5013, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-02', NULL, now()),  -- L06t (triplo)
  ('oben', -5014, 1001, 'BAXR', 2000.00, 8114, 5014, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-02', NULL, now()),  -- L06t
  ('oben', -5015, 1001, 'BAXR', 3000.00, 8115, 5015, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-01', NULL, now()),  -- L06t
  ('oben', -5020, 1001, 'BAXR',  300.00, 8120, 5020, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-20', NULL, now()),  -- L07 ambiguo
  ('oben', -5021, 1001, 'BAXR',  700.00, 8121, 5021, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-20', NULL, now()),
  ('oben', -5022, 1001, 'BAXR',  400.00, 8122, 5022, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-19', NULL, now()),
  ('oben', -5023, 1001, 'BAXR',  600.00, 8123, 5023, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-19', NULL, now()),
  ('oben', -5030, 1001, 'BAXP',   48.40, 8130, 5030, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-01', NULL, now()),  -- isca L08
  ('oben', -5031, 1001, 'BAXR',    3.70, 8131, 5031, 'CONTA_CORRENTE_REC', 'BOL', '2026-10-01', NULL, now()),  -- isca L09b
  ('oben', -5040, 1001, 'BAXR', 1000.00, 8140, 5040, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-27', NULL, now()),  -- L11 (+5%)
  ('oben', -5050, 1001, 'BAXP', 2000.00, 8150, 5050, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-23', NULL, now()),  -- L13b
  ('oben', -5060, 1001, 'BAXR',  999.00, 8160, 5060, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-03', NULL, now()),  -- L17 (cancelado)
  ('oben', -5070, 1001, 'BAXR',    0.00, 8170, 5070, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-10', NULL, now()),  -- L18 vencedora = 0
  ('oben',  9070, 1001, 'BAXR',  777.00, 8170, 5070, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-10', NULL, now() + interval '1 hour'), -- velha
  ('oben', -5080, 1001, 'BAXR',  888.00, 8180, 5080, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-17', now(), now()), -- L19 ausente
  ('oben', -5090, 1001, 'BAXR',  250.00, 8190, 5090, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-24', NULL, now()),  -- L20 (uma so)
  -- a mesma baixa de valor na conta da COLACOR (escopo): nunca casa com linha da oben
  ('colacor', -6001, 2001, 'BAXR', 1234.56, 9001, 6001, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-21', NULL, now()),
  -- otica do TITULO (CONTA_A_RECEBER) com o mesmo valor do L10: nunca e baixa
  ('oben', 7010, 1001, 'VENR', 1234.56, 8999, NULL, 'CONTA_A_RECEBER', 'BOL', '2026-10-21', NULL, now());
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, status_titulo, saldo) VALUES ('oben', 8160, 'CANCELADO', 999.00);
-- titulos em aberto: L14 (fornecedor 777, sem CNPJ no espelho) + um PAGO gemeo; L15 dois com o CNPJ; L16 so valor
INSERT INTO public.fin_contas_pagar (company, omie_codigo_lancamento, omie_codigo_cliente_fornecedor, cnpj_cpf, saldo, status_titulo) VALUES
  ('oben', 9101, 777, '', 3456.63, 'A VENCER'),
  ('oben', 9102, 777, '', 3456.63, 'PAGO'),
  ('oben', 9201, 888, '33.333.333/0001-91', 500.00, 'ATRASADO'),
  ('oben', 9202, 888, '33.333.333/0001-91', 500.00, 'A VENCER'),
  ('oben', 9301, 777, '', 600.00, 'A VENCER');
SQL

lid() { Pq -c "SELECT md5('linha-$1')::uuid"; }
campo() { # $1 tag, $2 expressao sobre banco_conciliacao c
  Pq -c "SELECT $2 FROM public.banco_conciliacao c WHERE c.banco_extrato_linha_id = md5('linha-$1')::uuid"
}

echo "=== 1a rodada (como master, pela API) ==="
R1=$(como "$U_MASTER" "SELECT string_agg(estado || '=' || linhas, ',' ORDER BY estado) FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')" 2>&1)
echo "resumo: $R1"
eq f2_todas_classificadas "$(Pq -c "SELECT count(*) FROM public.banco_conciliacao WHERE company='oben'")" "27"

eq f2_r1_enviado        "$(campo L01 "estado||'|'||regra_codigo||'|'||categoria_proposta||'|'||(composicao ? 'apelido_id')")" "lancamento_proposto|R1_SOCIO_RETIRADA|Retirada do sócio|true"
eq f2_r1_antes_da_busca "$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 4001")" "0"
eq f2_r1_recebido       "$(campo L02 "estado||'|'||regra_codigo")" "lancamento_proposto|R1_SOCIO_ENTRADA"
eq f2_r1_sem_documento_na_composicao "$(Pq -c "SELECT count(*) FROM public.banco_conciliacao WHERE composicao::text LIKE '%11122233396%'")" "0"
eq f2_socio_fora_da_busca "$(campo L03 "estado||'|'||motivo")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 4003")" "sem_evidencia|contraparte_socio_sem_regra|0"
eq f2_exato             "$(campo L04 "estado||'|'||regra_codigo||'|'||alvo_omie_ncodbaixa||'|'||alvo_omie_codigo_lancamento")" "ja_registrado|BAIXA_EXATA|5001|8101"
eq f2_data_3d           "$(campo L05 "estado||'|'||regra_codigo||'|'||alvo_omie_ncodbaixa||'|'||(composicao->>'dias_de_diferenca')")" "ja_registrado|BAIXA_DATA_3D|5002|2"
eq f2_grupo             "$(campo L06 "estado||'|'||regra_codigo||'|'||alvo_tipo||'|'||(composicao->'baixas')::text")|$(Pq -c "SELECT string_agg(omie_ncodbaixa::text, ',' ORDER BY omie_ncodbaixa) FROM public.banco_conciliacao_baixa WHERE banco_extrato_linha_id = md5('linha-L06')::uuid")" "ja_registrado|BAIXA_GRUPO|grupo_baixas|[5010, 5011]|5010,5011"
eq f2_grupo_triplo      "$(campo L06t "estado||'|'||(composicao->'baixas')::text")" "ja_registrado|[5013, 5014, 5015]"
eq f2_grupo_ambiguo     "$(campo L07 "estado||'|'||motivo")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa BETWEEN 5020 AND 5023")" "sem_evidencia|grupo_ambiguo|0"
eq f2_tarifa            "$(campo L08 "estado||'|'||regra_codigo||'|'||categoria_proposta")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 5030")" "lancamento_proposto|TARIFA|Tarifas bancárias|0"
eq f2_desconto          "$(campo L09 "estado||'|'||regra_codigo||'|'||motivo")" "sem_evidencia|DESCONTO_DUPLICATAS|desconto_nao_modelado"
eq f2_desconto_antes_da_busca "$(campo L09b "estado||'|'||motivo")" "sem_evidencia|desconto_nao_modelado"
eq f2_sem_candidato     "$(campo L10 "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_aproximado        "$(campo L11 "estado||'|'||motivo||'|'||diferenca_centavos||'|'||(composicao->>'sugestao_baixa')")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 5040")" "sem_evidencia|aproximado_sem_composicao|5000|5040|0"
eq f2_darf_par          "$(campo L12 "estado||'|'||regra_codigo||'|'||(composicao->>'par_linha_id')")|$(campo L12e "composicao->>'par_linha_id'")" "lancamento_proposto|DARF_ESTORNO|$(lid L12e)|$(lid L12)"
eq f2_darf_sem_par      "$(campo L12c "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_giro              "$(campo L13 "estado||'|'||regra_codigo")" "lancamento_proposto|CAPITAL_GIRO"
eq f2_giro_depois_da_busca "$(campo L13b "estado||'|'||alvo_omie_ncodbaixa")" "ja_registrado|5050"
eq f2_baixa_proposta    "$(campo L14 "estado||'|'||alvo_tipo||'|'||alvo_omie_codigo_lancamento")" "baixa_proposta|titulo|9101"
eq f2_titulo_ambiguo    "$(campo L15 "estado||'|'||motivo")" "sem_evidencia|titulo_ambiguo"
eq f2_titulo_sem_referencia "$(campo L16 "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_baixa_titulo_cancelado "$(campo L17 "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_versao_vencedora  "$(campo L18 "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_baixa_ausente     "$(campo L19 "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_exclusividade     "$(Pq -c "SELECT string_agg(estado, ',' ORDER BY estado) FROM public.banco_conciliacao WHERE banco_extrato_linha_id IN (md5('linha-L20a')::uuid, md5('linha-L20b')::uuid)")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 5090")" "ja_registrado,sem_evidencia|1"
eq f2_escopo_outra_empresa "$(Pq -c "SELECT count(*) FROM public.banco_conciliacao WHERE company = 'colacor' OR banco_extrato_linha_id = md5('linha-LC1')::uuid")" "0"
eq f2_evento_por_linha  "$(Pq -c "SELECT count(*)||'|'||count(*) FILTER (WHERE de_estado IS NULL AND ator = '$U_MASTER') FROM public.banco_conciliacao_evento")" "27|27"
eq f2_resumo            "$R1" "baixa_proposta=1,ja_registrado=6,lancamento_proposto=6,sem_evidencia=14"

echo "=== 2a rodada: decisao humana congela L10; baixa nova chega para L10 e L21 ==="
P -q <<SQL
UPDATE public.banco_conciliacao SET decidido_por = '$U_MASTER', decidido_em = now(), decisao = 'rejeitada'
 WHERE banco_extrato_linha_id = md5('linha-L10')::uuid;
INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodcc, natureza, valor, omie_codigo_lancamento, omie_ncodbaixa,
                                      categoria_descricao, tipo_documento, data_credito_omie) VALUES
  ('oben', -5100, 1001, 'BAXP', 1234.56, 8200, 5100, 'CONTA_CORRENTE_PAG', 'NFE', '2026-10-21'),
  ('oben', -5101, 1001, 'BAXR',  123.45, 8201, 5101, 'CONTA_CORRENTE_REC', 'PIX', '2026-10-31');
SQL
EV_ANTES=$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_evento")
eq f2_rodada2_executa "$(roda "$U_MASTER" 2026-10-01 2026-10-31)" "ok"
eq f2_decidida_congelada "$(campo L10 "estado||'|'||decisao")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_evento WHERE banco_extrato_linha_id = md5('linha-L10')::uuid")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 5100")" "sem_evidencia|rejeitada|1|0"
eq f2_reclassifica_com_evento "$(campo L21 "estado||'|'||alvo_omie_ncodbaixa")|$(Pq -c "SELECT de_estado||'>'||para_estado FROM public.banco_conciliacao_evento WHERE banco_extrato_linha_id = md5('linha-L21')::uuid ORDER BY id DESC LIMIT 1")" "ja_registrado|5101|sem_evidencia>ja_registrado"
eq f2_eventos_so_do_que_mudou "$(( $(Pq -c "SELECT count(*) FROM public.banco_conciliacao_evento") - EV_ANTES ))" "1"

echo "=== 3a rodada sem mudanca: idempotente ==="
EV_ANTES=$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_evento")
LIG_ANTES=$(Pq -c "SELECT string_agg(banco_extrato_linha_id::text || omie_ncodbaixa, ',' ORDER BY 1) FROM public.banco_conciliacao_baixa")
RC3=$(roda '' 2026-10-01 2026-10-31)
eq f2_reclassificar_idempotente "$RC3|$(( $(Pq -c "SELECT count(*) FROM public.banco_conciliacao_evento") - EV_ANTES ))|$(Pq -c "SELECT string_agg(banco_extrato_linha_id::text || omie_ncodbaixa, ',' ORDER BY 1) FROM public.banco_conciliacao_baixa")" "ok|0|$LIG_ANTES"

echo "=== estrutura e autorizacao ==="
eq f2_baixa_unique_estrutural "$(estado '' postgres "INSERT INTO public.banco_conciliacao_baixa (banco_extrato_linha_id, company, omie_ncodbaixa) VALUES (md5('linha-L04')::uuid, 'oben', 5011)")" "23505"
eq f2_gate_sem_acesso     "$(estado "$U_SEM"  authenticated "SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')")" "42501"
eq f2_gate_outra_empresa  "$(estado "$U_OBEN" authenticated "SELECT * FROM public.banco_conciliacao_classificar('colacor', '$ID_COL', '2026-10-01', '2026-10-31')")" "42501"
eq f2_gate_com_acesso     "$(estado "$U_OBEN" authenticated "SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')")" "00000"
eq f2_conta_de_outra_empresa "$(estado "$U_OBEN" authenticated "SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_COL', '2026-10-01', '2026-10-31')")" "22023"
eq f2_periodo_invalido    "$(estado "$U_OBEN" authenticated "SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-31', '2026-10-01')")" "22023"
# o gate da RPC tambem barra anon (42501): o ACL se prova pelo catalogo, senao o gate mascara o REVOKE
eq f2_rpc_acl             "$(Pq -c "SELECT has_function_privilege('anon', 'public.banco_conciliacao_classificar(text, uuid, date, date)', 'EXECUTE') OR has_function_privilege('public', 'public.banco_conciliacao_classificar(text, uuid, date, date)', 'EXECUTE')")|$(estado '' anon "SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')")" "f|42501"
eq f2_escrita_negada      "$(estado "$U_MASTER" authenticated "UPDATE public.banco_conciliacao SET estado = 'ja_registrado'")" "42501"
eq f2_evento_append_only  "$(estado '' postgres "UPDATE public.banco_conciliacao_evento SET para_estado = 'x'")" "42501"
eq f2_rls_leitura         "$(como "$U_OBEN" "SELECT count(*) FROM public.banco_conciliacao")|$(como "$U_SEM" "SELECT count(*) FROM public.banco_conciliacao")" "27|0"
eq f2_apelido_so_master   "$(como "$U_OBEN" "SELECT count(*) FROM public.banco_contraparte_apelido")|$(como "$U_MASTER" "SELECT count(*) FROM public.banco_contraparte_apelido")" "0|2"
eq f2_regra_regex_invalida "$(estado '' postgres "INSERT INTO public.banco_regra (codigo, versao, etapa, padrao, estado_resultante, motivo, prioridade, descricao) VALUES ('X_RUIM', 1, 'antes_busca', '(', 'sem_evidencia', 'x_y', 1, 'x')")" "2201B"

echo "=== helper de documento ==="
eq f2_doc_cpf             "$(Pq -c "SELECT public.banco_extrato_doc_digitos('PIX ENVIADO FULANO 123.456.789-09')")" "12345678909"
eq f2_doc_cnpj            "$(Pq -c "SELECT public.banco_extrato_doc_digitos('BOLETO PAGO X 12.345.678/0001-95')")" "12345678000195"
eq f2_doc_fronteira       "$(Pq -c "SELECT coalesce(public.banco_extrato_doc_digitos('PIX QR 1.234.567.890-12'), 'NULO')")" "NULO"
eq f2_doc_dois_documentos "$(Pq -c "SELECT coalesce(public.banco_extrato_doc_digitos('PIX 123.456.789-09 PARA 12.345.678/0001-95'), 'NULO')")" "NULO"

echo "=== novembro: contraexemplos da revisao Codex (2026-12-13) ==="
# LN1  CPF do socio + outro documento: o socio NAO escapa da exclusao (isca: baixa igual 6101)
# LN2  titulo 8602 com 2 baixas de 500 (uma cancelada que ficou no espelho) e liquido vigente 500: nenhuma sustenta
# LN2c titulo 8604 relido com nValPago 0: a baixa 6104 contradiz o titulo
# LN3  baixa_proposta de 8605, decidida; depois a baixa 6105 desse titulo chega: LN3b (mesmo valor, sem doc) nao a pega
# LT1/LT2 titulos 8611/8612; na 2a rodada os apelidos TROCAM: a regravacao nao pode violar o UNIQUE parcial
P -q -v oben="$ID_OBEN" <<'SQL' || { echo "FAIL f2_fixture_novembro"; FAIL=$((FAIL+1)); }
INSERT INTO public.banco_extrato_linha (id, company, banco_conta_id, arquivo_id, data, sentido, valor_centavos, descricao, id_bancario, chave)
SELECT md5('linha-' || t)::uuid, 'oben', :'oben', '00000000-0000-0000-0000-00000000f001', d::date, s, v, descr, t, t FROM (VALUES
  ('LN1',  '2026-11-05', 'D', 300000, 'PIX ENVIADO FULANO DE TAL 111.222.333-96 REF 55.555.555/0001-91'),
  ('LN2',  '2026-11-06', 'C',  50000, 'PIX RECEBIDO CLIENTE REPETIDO'),
  ('LN2c', '2026-11-08', 'C',  70000, 'PIX RECEBIDO CLIENTE ESTORNADO'),
  ('LN3',  '2026-11-10', 'D', 120000, 'BOLETO PAGO FORNECEDOR KA 66.666.666/0001-91'),
  ('LN3b', '2026-11-11', 'D', 120000, 'PIX ENVIADO OUTRO SEM DOC'),
  ('LT1',  '2026-11-15', 'D',  90000, 'BOLETO PAGO FORNECEDOR AA 77.777.777/0001-91'),
  ('LT2',  '2026-11-16', 'D',  90000, 'BOLETO PAGO FORNECEDOR BB 88.888.888/0001-91')) x(t, d, s, v, descr);
INSERT INTO public.banco_contraparte_apelido (company, doc_digitos, tipo, omie_codigo_cliente) VALUES
  ('oben', '66666666000191', 'fornecedor', 903), ('oben', '77777777000191', 'fornecedor', 911),
  ('oben', '88888888000191', 'fornecedor', 912);
INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodcc, natureza, valor, omie_codigo_lancamento, omie_ncodbaixa,
                                      categoria_descricao, tipo_documento, data_credito_omie, resumo_val_pago, resumo_val_liquido, resumo_lido_em) VALUES
  ('oben', -6101, 1001, 'BAXP', 3000.00, 8601, 6101, 'CONTA_CORRENTE_PAG', 'NFE', '2026-11-05', NULL, NULL, NULL),
  ('oben', -6102, 1001, 'BAXR',  500.00, 8602, 6102, 'CONTA_CORRENTE_REC', 'PIX', '2026-11-06', NULL, NULL, NULL),
  ('oben', -6103, 1001, 'BAXR',  500.00, 8602, 6103, 'CONTA_CORRENTE_REC', 'PIX', '2026-11-20', NULL, NULL, NULL),
  ('oben', 78602, 1001, 'VENR',  500.00, 8602, NULL, 'CONTA_A_RECEBER',    'PIX', '2026-11-06', 500.00, 500.00, now()),
  ('oben', -6104, 1001, 'BAXR',  700.00, 8604, 6104, 'CONTA_CORRENTE_REC', 'PIX', '2026-11-08', NULL, NULL, NULL),
  ('oben', 78604, 1001, 'VENR',  700.00, 8604, NULL, 'CONTA_A_RECEBER',    'PIX', '2026-11-08',   0.00, 700.00, now());
INSERT INTO public.fin_contas_receber (company, omie_codigo_lancamento, status_titulo, saldo) VALUES
  ('oben', 8602, 'RECEBIDO', 0), ('oben', 8604, 'RECEBIDO', 0);
INSERT INTO public.fin_contas_pagar (company, omie_codigo_lancamento, omie_codigo_cliente_fornecedor, cnpj_cpf, saldo, status_titulo) VALUES
  ('oben', 8605, 903, '', 1200.00, 'A VENCER'), ('oben', 8611, 911, '', 900.00, 'A VENCER'), ('oben', 8612, 912, '', 900.00, 'A VENCER');
SQL
eq f2_novembro_rodada1 "$(roda "$U_MASTER" 2026-11-01 2026-11-30)" "ok"
eq f2_socio_com_dois_documentos "$(campo LN1 "estado||'|'||motivo")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 6101")" "sem_evidencia|contraparte_socio_sem_regra|0"
eq f2_baixa_cancelada_no_espelho "$(campo LN2 "estado||'|'||motivo")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa IN (6102, 6103)")" "sem_evidencia|sem_candidato|0"
eq f2_titulo_vigente_pago_zero "$(campo LN2c "estado||'|'||motivo")" "sem_evidencia|sem_candidato"
eq f2_troca_inicial "$(campo LN3 "alvo_omie_codigo_lancamento")|$(campo LT1 "alvo_omie_codigo_lancamento")|$(campo LT2 "alvo_omie_codigo_lancamento")" "8605|8611|8612"
P -q <<SQL
UPDATE public.banco_conciliacao SET decidido_por = '$U_MASTER', decidido_em = now(), decisao = 'confirmada'
 WHERE banco_extrato_linha_id = md5('linha-LN3')::uuid;
UPDATE public.fin_contas_pagar SET status_titulo = 'PAGO' WHERE omie_codigo_lancamento = 8605;
INSERT INTO public.fin_movimentacoes (company, omie_ncodmov, omie_ncodcc, natureza, valor, omie_codigo_lancamento, omie_ncodbaixa,
                                      categoria_descricao, tipo_documento, data_credito_omie)
VALUES ('oben', -6105, 1001, 'BAXP', 1200.00, 8605, 6105, 'CONTA_CORRENTE_PAG', 'NFE', '2026-11-10');
UPDATE public.banco_contraparte_apelido SET omie_codigo_cliente = CASE omie_codigo_cliente WHEN 911 THEN 912 ELSE 911 END
 WHERE company = 'oben' AND omie_codigo_cliente IN (911, 912);
SQL
eq f2_troca_de_titulo "$(roda "$U_MASTER" 2026-11-01 2026-11-30)|$(campo LT1 "alvo_omie_codigo_lancamento")|$(campo LT2 "alvo_omie_codigo_lancamento")" "ok|8612|8611"
eq f2_titulo_comprometido_nao_sustenta_outra "$(campo LN3b "estado||'|'||motivo")|$(Pq -c "SELECT count(*) FROM public.banco_conciliacao_baixa WHERE omie_ncodbaixa = 6105")" "sem_evidencia|sem_candidato|0"

# ── LOTE 12 do scanner (20270101200100): por cima do estado acima, como em producao ──────────────────────────────
echo "=== lote 12: ancora e conferido so master; classificar fora do navegador ==="
U_EMP=00000000-0000-0000-0000-0000000000a5     # employee (funcionario comum)
U_CLI=00000000-0000-0000-0000-0000000000a6     # customer
P -q -c "INSERT INTO public.user_roles (user_id, role) VALUES ('$U_EMP', 'employee'), ('$U_CLI', 'customer')" || { echo "FAIL l12_fixture"; FAIL=$((FAIL+1)); }
L12_DIA="DATE '2026-03-10'"   # dia fechado e sem arquivo aceito: nenhuma divergencia com arquivo em jogo
nanc12() { Pq -c "SELECT count(*) FROM public.banco_conta_ancora WHERE banco_conta_id = '$ID_OBEN' AND data = $L12_DIA"; }
conf12() { Pq -c "SELECT coalesce(conferido_por::text, 'nulo') FROM public.banco_extrato_arquivo WHERE id = '00000000-0000-0000-0000-00000000f001'"; }
# controle ANTES da migration: o furo existe (funcionario registra ancora) — sem isto o vermelho->verde nao prova nada
eq l12_antes_funcionario_registrava "$(estado "$U_EMP" authenticated "SELECT public.banco_conta_registrar_ancora('$ID_OBEN', DATE '2026-03-09', 111)")" "00000"
if P -q -1 -f "$MIG12_USADA" > "$(dirname "$DATA")/mig12a.log" 2>&1; then
  echo "PASS l12_migration_aplica"; PASS=$((PASS+1))
else
  echo "FAIL l12_migration_aplica — $(head -c 600 "$(dirname "$DATA")/mig12a.log")"; FAIL=$((FAIL+1))
fi
if P -q -1 -f "$MIG12_USADA" > "$(dirname "$DATA")/mig12b.log" 2>&1; then
  echo "PASS l12_idempotente"; PASS=$((PASS+1))
else
  echo "FAIL l12_idempotente — $(head -c 400 "$(dirname "$DATA")/mig12b.log")"; FAIL=$((FAIL+1))
fi
ANC="SELECT public.banco_conta_registrar_ancora('$ID_OBEN', $L12_DIA, 123456)"
eq l12_ancora_employee          "$(estado "$U_EMP"  authenticated "$ANC")/$(nanc12)" "42501/0"
eq l12_ancora_customer          "$(estado "$U_CLI"  authenticated "$ANC")/$(nanc12)" "42501/0"
eq l12_ancora_permissao_avulsa  "$(estado "$U_OBEN" authenticated "$ANC")/$(nanc12)" "42501/0"
eq l12_ancora_sem_usuario       "$(estado ''        authenticated "$ANC")/$(nanc12)" "42501/0"
# o gate de master vem ANTES da consulta da conta: conta inexistente tambem e 42501 para o funcionario (nao P0002)
eq l12_ancora_gate_antes_da_consulta "$(estado "$U_EMP" authenticated "SELECT public.banco_conta_registrar_ancora('00000000-0000-0000-0000-000000000000', $L12_DIA, 1)")" "42501"
eq l12_ancora_master            "$(estado "$U_MASTER" authenticated "$ANC")/$(nanc12)" "00000/1"
eq l12_ancora_master_repete     "$(estado "$U_MASTER" authenticated "$ANC")/$(nanc12)" "00000/1"
eq l12_ancora_master_divergente "$(estado "$U_MASTER" authenticated "SELECT public.banco_conta_registrar_ancora('$ID_OBEN', $L12_DIA, 999)")/$(Pq -c "SELECT saldo_final_dia_centavos FROM public.banco_conta_ancora WHERE banco_conta_id = '$ID_OBEN' AND data = $L12_DIA")" "23505/123456"
eq l12_ancora_master_conta_inexistente "$(estado "$U_MASTER" authenticated "SELECT public.banco_conta_registrar_ancora('00000000-0000-0000-0000-000000000000', $L12_DIA, 1)")" "P0002"
CONF="SELECT public.banco_extrato_marcar_conferido('00000000-0000-0000-0000-00000000f001')"
eq l12_conferido_employee       "$(estado "$U_EMP"  authenticated "$CONF")/$(conf12)" "42501/nulo"
eq l12_conferido_customer       "$(estado "$U_CLI"  authenticated "$CONF")/$(conf12)" "42501/nulo"
eq l12_conferido_permissao_avulsa "$(estado "$U_OBEN" authenticated "$CONF")/$(conf12)" "42501/nulo"
# o gate de master vem ANTES da leitura com trava: arquivo inexistente tambem e 42501 para o funcionario (nao P0002)
eq l12_conferido_gate_antes_da_consulta "$(estado "$U_EMP" authenticated "SELECT public.banco_extrato_marcar_conferido('00000000-0000-0000-0000-000000000000')")" "42501"
eq l12_conferido_master         "$(estado "$U_MASTER" authenticated "$CONF")/$(conf12)" "00000/$U_MASTER"
CLA="SELECT * FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')"
eq l12_classificar_master_logado "$(estado "$U_MASTER" authenticated "$CLA")" "42501"
eq l12_classificar_employee     "$(estado "$U_EMP"    authenticated "$CLA")" "42501"
eq l12_classificar_anon         "$(estado ''          anon          "$CLA")" "42501"
eq l12_classificar_servidor     "$(Pq -c "SET test.role = 'service_role'; SET ROLE service_role; SELECT count(*) > 0 FROM public.banco_conciliacao_classificar('oben', '$ID_OBEN', '2026-10-01', '2026-10-31')" 2>&1 | tail -1)" "t"
eq l12_classificar_acl          "$(Pq -c "SELECT concat_ws('|', has_function_privilege('public', f, 'EXECUTE'), has_function_privilege('anon', f, 'EXECUTE'), has_function_privilege('authenticated', f, 'EXECUTE'), has_function_privilege('service_role', f, 'EXECUTE')) FROM (SELECT 'public.banco_conciliacao_classificar(text,uuid,date,date)'::regprocedure AS f) x")" "f|f|f|t"
eq l12_rpcs_acl                 "$(Pq -c "SELECT string_agg(concat_ws('|', has_function_privilege('public', f, 'EXECUTE'), has_function_privilege('anon', f, 'EXECUTE'), has_function_privilege('authenticated', f, 'EXECUTE')), ' ') FROM unnest(ARRAY['public.banco_conta_registrar_ancora(uuid,date,bigint)', 'public.banco_extrato_marcar_conferido(uuid)']::regprocedure[]) f")" "f|f|t f|f|t"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "FIM-OK banco-conciliacao-f2"
