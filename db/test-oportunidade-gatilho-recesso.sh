#!/usr/bin/env bash
# PROVA — o gatilho do ciclo de oportunidade respeita o recesso da empresa, usa o fornecedor do SKU e só roda por evento que
# compra algo (20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql).
#
# ANTES mostra os três defeitos na versão de 20261223210000; DEPOIS, a correção e a regressão do gerador, recriado inteiro;
# por fim, sabotagens INLINE, uma por vez, cada uma com o resultado errado que declara.
#
# Rodar: bash db/test-oportunidade-gatilho-recesso.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
export PORT="${PGPORT_TEST:-5647}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG_ANT="$REPO_ROOT/supabase/migrations/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG="$REPO_ROOT/supabase/migrations/20261224130000_oportunidade_gatilho_recesso_e_evento_com_sku.sql"
TOTAL_ESPERADO=54

# shellcheck disable=SC1091  # schema, semente e leituras comuns
. "$REPO_ROOT/db/lib/oportunidade-base.sh"

# o calendário da EMPRESA, que a base não carrega
python3 - "$MIG_CAL" "$TMPD/empresa.sql" <<'PY'
import sys
c = open(sys.argv[1], encoding="utf-8").read()
i = c.index("CREATE TABLE IF NOT EXISTS public.calendario_operacao_empresa ("); t = c[i:c.index("\n);", i) + 3]
f = c.index("CREATE OR REPLACE FUNCTION public.calendario_proximo_dia_recebimento("); a = c.index("$$", f)
r = c[c.index("ALTER TABLE public.calendario_operacao_empresa    ENABLE"):c.index("DROP POLICY IF EXISTS calendario_operacao_log_sel")]
r = ";\n".join(x for x in r.split(";\n") if "_log" not in x)   # RLS e grants reais dos dois calendários
open(sys.argv[2], "w", encoding="utf-8").write(t + "\n" + c[f:c.index("$$", a + 2) + 2] + ";\n" + r)
PY
PGOPTIONS="$CAMINHO -c test.agora=2025-03-01T15:00:00Z" P -q -f "$TMPD/empresa.sql" >/dev/null
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_ANT" >/dev/null
# a view e as dependências dela são legíveis por authenticated na prod (2026-12-24); o snapshot da bancada não traz todos os grants
P -q -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO authenticated; GRANT USAGE ON SCHEMA auth TO authenticated;"

# ── leituras ──
EVENTOS() { printf "SELECT campanhas || '/' || aumentos FROM public.ciclo_oportunidade_eventos('OBEN', DATE '%s')" "$1"; }
FECHA_EMP() { printf "INSERT INTO public.calendario_operacao_empresa (data, empresa, status, peso, origem) SELECT d, '%s', '%s', %s, 'manual' FROM generate_series(DATE '%s', DATE '%s', '1 day') d" "${3:-OBEN}" "${4:-fechado}" "${5:-0}" "$1" "$2"; }
FECHA_FORN() { printf "INSERT INTO public.calendario_operacao_fornecedor (data, empresa, fornecedor_nome, origem) SELECT d, 'OBEN', 'FORN F', 'manual' FROM generate_series(DATE '%s', DATE '%s', '1 day') d" "$1" "$2"; }
# só a campanha 8301, com prazo em <corte>, vista em <dia> [+ calendário]
corte() { local c="$1" d="$2"; shift 2; Ler "${d}T15:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "DELETE FROM public.promocao_campanha WHERE id <> 8301" "UPDATE public.promocao_campanha SET data_corte_pedido = '$c'" "$@" "$(EVENTOS "$d")"; }
# Oben fechada de 10 a 21/03 e o fornecedor só em 20 e 21; prazo em 21/03 (sexta). O último dia comum é a sexta 07/03.
recesso() { local d; for d in 06 07 08 10 19 21 22; do printf '%s ' "$(corte 2025-03-21 "2025-03-$d" "$(FECHA_EMP 2025-03-10 2025-03-21)" "$(FECHA_FORN 2025-03-20 2025-03-21)")"; done; }
# empresa e fornecedor alternam: fechada em 13 e 17/03, fornecedor em 14/03; prazo 17/03 -> o último dia comum é 12/03
alterna() { local d; for d in 11 12; do printf '%s ' "$(corte 2025-03-17 "2025-03-$d" "$(FECHA_EMP 2025-03-13 2025-03-13)" "$(FECHA_EMP 2025-03-17 2025-03-17)" "$(FECHA_FORN 2025-03-14 2025-03-14)")"; done; }
# prazo no domingo 16/03, visto na quinta 13 e na sexta 14: meia equipe na sexta conta como aberta; sábado aberto só na empresa não
# conta; recesso da OUTRA empresa não conta
bordas() { printf '%s ' "$(corte 2025-03-16 2025-03-13 "$(FECHA_EMP 2025-03-14 2025-03-14 OBEN meia_equipe 0.5)")" "$(corte 2025-03-16 2025-03-14 "$(FECHA_EMP 2025-03-15 2025-03-15 OBEN aberto 1)")" \
  "$(corte 2025-03-16 2025-03-13 "$(FECHA_EMP 2025-03-14 2025-03-14 COLACOR)")"; }
# sem fechamento nenhum: prazo na sexta 14/03. Na quinta o próximo dia comum É o prazo, e ainda não dispara
fronteira() { printf '%s ' "$(corte 2025-03-14 2025-03-13)" "$(corte 2025-03-14 2025-03-14)"; }
# o nome na CAMPANHA também é trocado; o fornecedor fecha na sexta 14/03, que é o prazo
nome_campanha() { corte 2025-03-14 2025-03-13 "UPDATE public.promocao_campanha SET fornecedor_nome = 'FORN F LTDA'" "$(FECHA_FORN 2025-03-14 2025-03-14)"; }
# a tela: logado como <papel>, sob RLS, em 07/03 com o recesso de 10 a 21/03
logado() { Ler "2025-03-07T15:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "DELETE FROM public.promocao_campanha WHERE id <> 8301" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-03-21'" "$(FECHA_EMP 2025-03-10 2025-03-21)" \
  "INSERT INTO public.user_roles (user_id, role) VALUES ('00000000-0000-0000-0000-000000000009', '$1')" "CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT '00000000-0000-0000-0000-000000000009'::uuid \$f\$" \
  "$ORIGEM" "SET LOCAL ROLE authenticated" "$(EVENTOS 2025-03-07)"; }
# empresa sem dia aberto em 60 dias: não inventa data, só o próprio prazo
sem_resposta() { local d; for d in 07 21; do printf '%s ' "$(corte 2025-03-21 "2025-03-$d" "$(FECHA_EMP 2025-03-08 2025-07-31)")"; done; }
# <hoje> <nome no aumento> <vigência> <mapeamento: lista de famílias ou nada> [mais sql...] — só o aumento 7301, sem campanha
aum() { local d="$1" n="$2" v="$3" m="$4"; shift 4; Ler "${d}T15:00:00Z" "$REPLICA" "DELETE FROM public.promocao_campanha" "UPDATE public.fornecedor_aumento_anunciado SET data_vigencia = '$v', fornecedor_nome = '$n'" \
  "DELETE FROM public.categoria_aumento_familia_mapeamento WHERE familia_omie <> ALL (string_to_array('$m', ','))" "$@" "$(EVENTOS "$d")"; }
# o fornecedor fecha na sexta 14/03 e a vigência é o sábado 15/03: a quinta 13/03 é a última chance. Nome do cadastro trocado;
# e SKU sem fornecedor, que cai no do evento
nome() { printf '%s ' "$(aum 2025-03-13 'FORN F LTDA' 2025-03-15 FAM-7601 "$(FECHA_FORN 2025-03-14 2025-03-14)")" "$(aum 2025-03-13 'FORN F' 2025-03-15 FAM-7606 "$(FECHA_FORN 2025-03-14 2025-03-14)")" "$(aum 2025-03-12 'FORN F LTDA' 2025-03-15 FAM-7601 "$(FECHA_FORN 2025-03-14 2025-03-14)")"; }
# na véspera (24/03): sem mapeamento · só SKU de demanda zero · categoria a 0% · só SKU segurado · dois SKUs = um evento
sem_sku() { printf '%s ' "$(aum 2025-03-24 'FORN F' 2025-03-25 '')" "$(aum 2025-03-24 'FORN F' 2025-03-25 '' "INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) VALUES (7311, 'FAM-7634')")" \
  "$(aum 2025-03-24 'FORN F' 2025-03-25 FAM-7601 "UPDATE public.fornecedor_aumento_item SET aumento_perc = 0")" "$(aum 2025-03-24 'FORN F' 2025-03-25 FAM-7602)" "$(aum 2025-03-24 'FORN F' 2025-03-25 FAM-7601,FAM-7603)"; }
# categoria a 0% num SKU que também está em campanha permitida: a oferta existe pela campanha, e o aumento de 0% não é evento
zero_com_promo() { Ler "2025-03-24T15:00:00Z" "$REPLICA" "UPDATE public.fornecedor_aumento_item SET aumento_perc = 0" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-03-31'" "$(EVENTOS 2025-03-24)"; }
# filtros: campanha proibida · item da campanha não confirmado · aumento em rascunho · vigência própria do item (véspera em 13/03)
filtros() { printf '%s ' "$(corte 2025-03-13 2025-03-13 "UPDATE public.promocao_campanha SET permite_pedido_oportunidade = false")" "$(corte 2025-03-13 2025-03-13 "UPDATE public.promocao_item SET confirmado = false")" \
  "$(aum 2025-03-24 'FORN F' 2025-03-25 FAM-7601 "UPDATE public.fornecedor_aumento_anunciado SET estado = 'rascunho'")" "$(aum 2025-03-13 'FORN F' 2025-04-01 FAM-7601 "UPDATE public.fornecedor_aumento_item SET data_vigencia_especifica = '2025-03-14'")"; }
# o gatilho inteiro. Aumento sem SKU na véspera, com a campanha 8301 a 7 dias do prazo: nada roda e nada é comprado
ciclo_sem_sku() { Ler "2025-03-24T11:05:00Z" "$REPLICA" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-03-31'" "DELETE FROM public.categoria_aumento_familia_mapeamento" "$ORIGEM" \
  "CREATE TEMP TABLE r ON COMMIT DROP AS SELECT * FROM public.ciclo_oportunidade_do_dia('OBEN', DATE '2025-03-24')" "SELECT executou || ' ' || motivo || ' pedidos=' || (SELECT count(*) FROM public.pedido_compra_sugerido p WHERE $NOVOS) FROM r"; }
# só SKU segurado: o ciclo roda para o alerta dizer quem ficou fora
ciclo_segurado() { Ler "2025-03-24T11:05:00Z" "$REPLICA" "DELETE FROM public.promocao_campanha" "DELETE FROM public.categoria_aumento_familia_mapeamento WHERE familia_omie <> 'FAM-7602'" "$ORIGEM" \
  "DO \$\$ BEGIN PERFORM public.ciclo_oportunidade_do_dia('OBEN', DATE '2025-03-24'); END \$\$" "SELECT substring(mensagem FROM 'SKUs fora.*') FROM public.fornecedor_alerta WHERE tipo = 'oportunidade_calculada'"; }
# a sexta 07/03 compra, quem aprova corta 7601 para 20, e o ciclo roda de novo em 10/03 (ou em $2). $1 = o calendário da empresa
volta() { local de="${2:-2025-03-10}"; Ler "2025-03-07T11:05:00Z" "$REPLICA" "UPDATE public.fornecedor_aumento_anunciado SET data_vigencia = '2025-03-22'" "DELETE FROM public.promocao_campanha" "$1" "$ORIGEM" "$(gera 2025-03-07)" "$REPLICA" \
  "UPDATE public.pedido_compra_item i SET qtde_final = 20 FROM public.pedido_compra_sugerido p WHERE p.id = i.pedido_id AND $NOVOS AND i.sku_codigo_omie = '7601'" "UPDATE public.pedido_compra_sugerido p SET status = 'disparado' WHERE $NOVOS" "$ORIGEM" \
  "SET LOCAL test.agora = '${de}T11:05:00Z'" "$(gera "$de")" "SELECT coalesce(string_agg(i.sku_codigo_omie, ' ' ORDER BY i.sku_codigo_omie), 'nenhum') FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS AND p.data_ciclo = '$de' AND i.sku_codigo_omie = '7601'"; }
volta_recesso() { volta "$(FECHA_EMP 2025-03-10 2025-03-21)"; }
# empresa sem dia aberto em 60 dias: vale o dia do fornecedor, e o cortado na sexta não volta no sábado
volta_sem_resposta() { volta "$(FECHA_EMP 2025-03-08 2025-07-31)" 2025-03-08; }
volta_aberta()  { volta "SELECT 1 WHERE false"; }
relogio() { Ler "2025-03-14T01:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-03-13' WHERE id = 8301" "SELECT campanhas FROM public.ciclo_oportunidade_eventos('OBEN')"; }

tenta() {
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=${CORTE}T15:00:00Z -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU"*) echo PRE ;; *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;; *"POS4 FALHOU"*) echo POS4 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <saida> [objetos] — trecho que ocorre 1x, trocado; `objetos` = só os CREATE, sem PRÉ/PÓS
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, out = sys.argv[2:5]
if len(sys.argv) > 5: s = s[s.index("CREATE OR REPLACE FUNCTION public.oportunidade_proximo_dia_util("):s.index("DO $post$")]
if s.count(de) != 1: sys.exit("troca não aplicável: %d ocorrência(s) de %r" % (s.count(de), de))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}

echo "── a PRÉ e a PÓS"
eq G0 "controle: a migration íntegra passa sobre a predecessora da prod" "$(tenta "$MIG")" PASSOU
troca "NOT IN ('c0661f6d84e6a51a543d6ea151041e0f'" "NOT IN ('00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "gerador vivo que não é o revisado: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca "NOT IN ('3682e32e2e36c3f424d57b5ac8105858'" "NOT IN ('00000000000000000000000000000000'" "$TMPD/g2.sql"
eq G2 "gatilho vivo que não é o revisado: aborta na PRÉ" "$(tenta "$TMPD/g2.sql")" PRE
troca "v.economia_bruta_estimada > 0" "v.economia_bruta_estimada > 1" "$TMPD/g3.sql"
eq G3 "corpo adulterado: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS1
troca "REVOKE ALL ON FUNCTION public.oportunidade_proximo_dia_util(text, text, date) FROM PUBLIC, anon;" "" "$TMPD/g4.sql"
eq G4 "função nova aberta a anon: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS4

caminho_teste
echo "── ANTES (a versão da prod): os defeitos aparecem"
eq A1 "recesso: só dispara quando o fornecedor fecha, com a empresa já fechada" "$(recesso)" "0/0 0/0 0/0 0/0 1/0 1/0 0/0 "
eq A2 "nome do aumento diferente do cadastro perde o último dia" "$(nome)" "0/0 0/1 0/0 "
eq A3 "aumento sem SKU dispara o ciclo e compra a promoção a 7 dias do prazo" "$(ciclo_sem_sku)" "true vespera_aumento pedidos=3"

caminho_prod
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU
caminho_teste

echo "── DEPOIS"
C_REC="0/0 1/0 1/0 1/0 1/0 1/0 0/0 "; C_ALT="0/0 1/0 "; C_BOR="0/0 1/0 0/0 "; C_RESP="0/0 1/0 "
C_NOME="0/1 0/1 0/0 "; C_SKU="0/0 0/0 0/0 0/1 0/1 "; C_FIL="0/0 0/0 0/0 0/1 "
eq D1 "recesso: do último dia comum até o prazo" "$(recesso)" "$C_REC"
eq D2 "empresa e fornecedor fecham em dias alternados" "$(alterna)" "$C_ALT"
eq D3 "meia equipe abre; sábado aberto só na empresa e recesso da outra empresa não mudam nada" "$(bordas)" "$C_BOR"
eq D4 "empresa sem dia aberto: só no próprio prazo" "$(sem_resposta)" "$C_RESP"
eq D5 "o fornecedor é o do SKU; sem fornecedor no SKU, o do evento" "$(nome)" "$C_NOME"
eq D6 "evento só conta com SKU que tem economia; o segurado conta; dois SKUs são um evento" "$(sem_sku)" "$C_SKU"
eq D7 "aumento de 0% não vira evento por carona da campanha" "$(zero_com_promo)" 0/0
eq D8 "aumento sem SKU: nada roda, nada é comprado" "$(ciclo_sem_sku)" "false sem_eventos_hoje pedidos=0"
eq D9 "só SKU segurado: o alerta avisa" "$(ciclo_segurado)" "SKUs fora por trava de compra (compra segurada: 1)."
eq D10 "campanha proibida, item não confirmado, rascunho e vigência do item" "$(filtros)" "$C_FIL"
eq D11 "o que foi cortado em 07/03 não volta no recesso" "$(volta_recesso)" nenhum
eq D12 "controle: com a empresa aberta em 10/03, volta" "$(volta_aberta)" 7601
eq D13 "sem data, às 22h de 13/03 em Brasília vale o dia 13" "$(relogio)" 1
eq D14 "o próximo dia comum é o próprio prazo: ainda não dispara" "$(fronteira)" "0/0 1/0 "
eq D15 "nome trocado na campanha" "$(nome_campanha)" 1/0
eq D16 "empresa sem dia aberto: o cortado na sexta não volta no sábado" "$(volta_sem_resposta)" nenhum
eq D17 "a tela, com funcionário logado sob RLS" "$(logado employee)" 1/0
eq D18 "cliente logado não vê evento" "$(logado customer)" 0/0
echo "── regressão do gerador, com os valores da prova de 20261223210000"
eq R1 "travas, embalagem e falha_envio" "$(aumento)" "7601x74 7603x74 7610x74 7612x75~0.2 7613x35~0.2 7614x74 7617x38 7618x38 7619x38 7620x16 7621x74"
eq R2 "promoção" "$(promo)" "8301:7630#1x30@10 8302:7631#2x30@12 8301:7633#4x30@10 8304:7636#7x35@10~0.2"
eq R3 "piloto WP" "$(piloto)" "7640x38 7641x38"
eq R4 "retorno = tabelas" "$(retorno)" "true normal=1"
eq R5 "preço, desconto, economia, linha e total" "$(valores)" "7630x30=0.9|10|0.1|true 7636x35=0.9|10|0.1|true 7637x98=0.9|10|0.18|true 7638x98=1|-|0.08|true 7639x12=1|-|0.08|true difere=0"
eq R6 "o que a sexta cortou não volta no sábado" "$(sabado)" nenhum
DIF="$(python3 - "$MIG_ANT" "$MIG" <<'PY'
import sys, re
def corpo(a):
    s = open(a, encoding="utf-8").read(); i = s.index("CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo(")
    return [l for l in s[i:s.index("$function$;", i)].split("\n") if not re.match(r"\s*--", l)]
a, b = map(corpo, sys.argv[1:3])
import difflib
print(*[sum(l.startswith(c) for l in difflib.ndiff(a, b)) for c in "-+"])
PY
)"
eq R7 "fora de comentário, o gerador troca UMA linha por duas: as provas de 20261223210000 seguem valendo para o resto" "$DIF" "1 2"

echo "── sabotagens (uma por vez, nos objetos instalados)"
sabota() { troca "$1" "$2" "$TMPD/sab.sql" objetos; PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null; caminho_teste; }
sabota "IF v_aberto IS NULL OR v_aberto = v_d THEN" "IF true THEN v_aberto := v_d;"
eq S1 "ignorar a empresa: volta o defeito do recesso" "$(recesso)" "0/0 0/0 0/0 0/0 1/0 1/0 0/0 "
eq S2 "ignorar a empresa: o cortado volta em 10/03" "$(volta_recesso)" 7601
sabota "IF v_aberto IS NULL OR v_aberto = v_d THEN" "IF true THEN"
eq S3 "não reconferir o fornecedor no dia em que a empresa abre: 14/03 passa por dia comum" "$(alterna)" "0/0 0/0 "
sabota "public.oportunidade_proximo_dia_util(p_empresa, voeh.fornecedor_nome, p_data_ciclo - ca.dias) > p_data_ciclo," ""
eq S4 "gerador pelo dia do fornecedor: o cortado volta no recesso" "$(volta_recesso)" 7601
sabota "COALESCE(o.fornecedor_nome, fa.fornecedor_nome)" "fa.fornecedor_nome"
eq S5 "fornecedor do cadastro: o nome trocado perde o dia" "$(nome)" "0/0 0/1 0/0 "
sabota "COALESCE(o.fornecedor_nome, fa.fornecedor_nome)" "o.fornecedor_nome"
eq S6 "sem o fornecedor do evento: SKU sem fornecedor perde o dia" "$(nome)" "0/1 0/0 0/0 "
sabota "AND v.economia_bruta_estimada > 0" ""
eq S7 "sem exigir economia: demanda zero conta" "$(sem_sku)" "0/0 0/1 0/0 0/1 0/1 "
sabota "WHERE (a.item ->> 'perc')::numeric > 0" ""
eq S8 "aumento de 0% vira evento" "$(zero_com_promo)" 0/1
sabota " AND pc.permite_pedido_oportunidade = true
    UNION" "
    UNION"
eq S9 "campanha proibida conta" "$(filtros)" "1/0 ${C_FIL#* }"
sabota "(a.item ->> 'vigencia')::date - 1" "(a.item ->> 'vigencia')::date"
eq S10 "sem a véspera: perde o prazo" "$(filtros)" "0/0 0/0 0/0 0/0 "
sabota "SELECT DISTINCT e.tipo, e.id
" "SELECT e.tipo, e.id
"
eq S11 "campanha e aumento de vários fornecedores contam uma vez por fornecedor" "$(Ler "2025-03-24T15:00:00Z" "$REPLICA" "DELETE FROM public.promocao_campanha" "$(EVENTOS 2025-03-24)")" 0/2
sabota "p.dia > e.prazo" "COALESCE(p.dia > e.prazo, true)"
eq S12 "calendário sem resposta dispara antes do prazo" "$(sem_resposta)" "1/0 1/0 "
sabota "p.dia > e.prazo" "p.dia >= e.prazo"
eq S13 "dispara um dia útil antes do prazo" "$(fronteira)" "1/0 1/0 "
sabota "COALESCE(o.fornecedor_nome, pc.fornecedor_nome)" "pc.fornecedor_nome"
eq S15 "fornecedor do cadastro da campanha: o nome trocado perde o dia" "$(nome_campanha)" 0/0
sabota ",
                                    public.calendario_somar_dias_uteis_fornecedor(p_empresa, voeh.fornecedor_nome, p_data_ciclo - ca.dias, 1) > p_data_ciclo, false)" ", false)"
eq S16 "sem o dia do fornecedor como reserva: o cortado volta no sábado" "$(volta_sem_resposta)" 7601
sabota "c.estado = 'ativa')" "false)"
eq S17 "sem reconhecer campanha ativa a view nem é lida: o evento some" "$(fronteira)" "0/0 0/0 "
sabota "a.estado IN ('ativo', 'vigente')" "false"
eq S18 "sem reconhecer aumento ativo: o evento some" "$(nome)" "0/0 0/0 0/0 "
sabota "e.prazo = p_data_ciclo OR" "false OR"
eq S14 "sem o próprio prazo: perde o último dia" "$(sem_sku)" "0/0 0/0 0/0 0/0 0/0 "

sabota "    v_d := public.calendario" "    v_d := public.calendario"
eq Z1 "estado real de volta" "$(recesso)$(alterna)$(bordas)$(sem_resposta)$(nome)$(sem_sku)$(filtros)$(zero_com_promo) $(volta_recesso) $(fronteira)$(nome_campanha) $(volta_sem_resposta)" "$C_REC$C_ALT$C_BOR$C_RESP$C_NOME$C_SKU$C_FIL""0/0 nenhum 0/0 1/0 1/0 nenhum"
eq Z2 "aumento com dois fornecedores conta uma vez" "$(Ler "2025-03-24T15:00:00Z" "$REPLICA" "DELETE FROM public.promocao_campanha" "$(EVENTOS 2025-03-24)")" 0/1

echo "──────── PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
