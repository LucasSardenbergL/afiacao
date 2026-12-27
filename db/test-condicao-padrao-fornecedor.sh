#!/usr/bin/env bash
# Prova PG17 da CONDIÇÃO PADRÃO POR FORNECEDOR (20261227200000): o pedido que o motor cria com o literal
# 'default_a_vista' nasce com a condição do fornecedor, exceto canal portal_b2b e condição inativa.
#   bash db/test-condicao-padrao-fornecedor.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5499}"
SLUG="condicao-padrao"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL:-C}"
export LANG="$LC_ALL"
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMP="$(dirname "$DATA")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1: esperado [$3], veio [$2]"; fi; }

MIG="$REPO_ROOT/supabase/migrations/20261227200000_reposicao_condicao_padrao_e_aviso_fornecedor.sql"
aplicar() { P -q --single-transaction -f "$1" >/dev/null; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE TABLE public.omie_condicao_pagamento_catalogo(empresa text, codigo text, descricao text, num_parcelas int,
  dias_parcelas text, ativo boolean, PRIMARY KEY (empresa, codigo));
CREATE TABLE public.fornecedor_habilitado_reposicao(empresa text, fornecedor_nome text, canal_pedido text);
CREATE TABLE public.fornecedor_condicao_pagamento_padrao(empresa text NOT NULL, fornecedor_nome text NOT NULL,
  ultima_condicao_codigo text, ultima_condicao_descricao text, ultimo_num_parcelas int, ultimos_dias_parcelas text,
  ultima_atualizacao timestamptz DEFAULT now(), fonte_omie_pedido_id text, PRIMARY KEY (empresa, fornecedor_nome));
CREATE TABLE public.pedido_compra_sugerido(id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, empresa text,
  fornecedor_nome text, status text, condicao_pagamento_codigo text, condicao_pagamento_descricao text,
  num_parcelas int, dias_parcelas text, condicao_origem text, split_parent_id bigint);
-- RLS ligada e SEM policy de leitura: o pior caso para o gatilho (usuário logado não enxerga o padrão).
ALTER TABLE public.fornecedor_condicao_pagamento_padrao ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO authenticated;
INSERT INTO public.omie_condicao_pagamento_catalogo VALUES
  ('OBEN','000','A Vista',1,NULL,true), ('OBEN','S41','28/42/56',3,'28,42,56',true),
  ('OBEN','OLD','99',1,NULL,false), ('COLACOR','S41','outra empresa',9,NULL,true);
INSERT INTO public.fornecedor_habilitado_reposicao VALUES
  ('OBEN','FORN PRAZO','whatsapp'), ('OBEN','FORN SEM PADRAO','whatsapp'), ('OBEN','FORN INATIVA','whatsapp'),
  ('OBEN','FORN PORTAL','portal_b2b');
INSERT INTO public.fornecedor_condicao_pagamento_padrao(empresa, fornecedor_nome, ultima_condicao_codigo) VALUES
  ('OBEN','FORN PRAZO','S41'), ('OBEN','FORN INATIVA','OLD'), ('OBEN','FORN PORTAL','S41');
SQL

# O INSERT é o do motor (mesmos literais de gerar_pedidos_sugeridos_ciclo).
novo() { # $1 fornecedor  $2 origem  $3 codigo  $4 papel
  Pq <<SQL
SET ROLE ${4:-postgres};
WITH n AS (INSERT INTO public.pedido_compra_sugerido(empresa, fornecedor_nome, status, condicao_pagamento_codigo,
    condicao_pagamento_descricao, num_parcelas, dias_parcelas, condicao_origem, split_parent_id)
  VALUES ('${5:-OBEN}', '$1', 'pendente_aprovacao', '${3:-000}', 'À Vista', 1, NULL, '${2:-default_a_vista}', ${PAI:-NULL})
  RETURNING *)
SELECT concat_ws('|', condicao_pagamento_codigo, num_parcelas, coalesce(dias_parcelas,'-'), condicao_origem) FROM n;
SQL
}
A_VISTA='000|1|-|default_a_vista'
PRAZO='S41|3|28,42,56|padrao_fornecedor'

echo "== antes da migration (o defeito)"
eq "fornecedor com padrao nasce a vista" "$(novo 'FORN PRAZO')" "$A_VISTA"

aplicar "$MIG"; aplicar "$MIG"; ok "migration aplica duas vezes"

echo "== depois"
eq "padrao do fornecedor"                 "$(novo 'FORN PRAZO')" "$PRAZO"
eq "sem padrao fica a vista"              "$(novo 'FORN SEM PADRAO')" "$A_VISTA"
eq "condicao inativa nao entra"           "$(novo 'FORN INATIVA')" "$A_VISTA"
eq "portal nao e tocado"                  "$(novo 'FORN PORTAL')" "$A_VISTA"
eq "outra empresa nao herda"              "$(novo 'FORN PRAZO' default_a_vista 000 postgres COLACOR)" "$A_VISTA"
eq "escolha humana preservada"            "$(novo 'FORN PRAZO' manual_humano X99)" 'X99|1|-|manual_humano'
eq "a vista confirmado nao vira prazo"    "$(novo 'FORN PRAZO' manual_humano)" '000|1|-|manual_humano'
eq "usuario logado sob RLS"               "$(novo 'FORN PRAZO' default_a_vista 000 authenticated)" "$PRAZO"
eq "filho de split copia o pai"          "$(PAI=1 novo 'FORN PRAZO')" "$A_VISTA"
eq "UPDATE nao dispara" "$(Pq -c "INSERT INTO pedido_compra_sugerido(empresa,fornecedor_nome,condicao_origem) VALUES('OBEN','FORN PRAZO','x');
  UPDATE pedido_compra_sugerido SET condicao_origem='default_a_vista' WHERE condicao_origem='x' RETURNING condicao_origem" | head -1)" 'default_a_vista'

echo "== sabotagens (cada uma tem de mudar o resultado; controle verde logo depois)"
sabota() { # $1 rotulo  $2 sed  $3 fornecedor  $4 esperado-certo  $5 papel
  sed "$2" "$MIG" > "$TMP/sab.sql"
  if cmp -s "$MIG" "$TMP/sab.sql"; then bad "sabotagem [$1] nao alterou o arquivo"; return; fi
  sed -i.bak '/^DO \$post\$/,$d' "$TMP/sab.sql"
  aplicar "$TMP/sab.sql"
  local v; v="$(novo "$3" default_a_vista 000 "${5:-postgres}")"
  if [ "$v" = "$4" ]; then bad "sabotagem [$1] passou"; else ok "sabotagem [$1] pega ($v)"; fi
  aplicar "$MIG"
  eq "controle apos [$1]" "$(novo "$3" default_a_vista 000 "${5:-postgres}")" "$4"
}
sabota "sem excecao do portal" "s/AND h.canal_pedido = 'portal_b2b'/AND false/" 'FORN PORTAL' "$A_VISTA"
sabota "aceita inativa"        's/ AND c\.ativo$//'                              'FORN INATIVA' "$A_VISTA"
sabota "sem SECURITY DEFINER"  's/^ SECURITY DEFINER$//'                         'FORN PRAZO' "$PRAZO" authenticated
sabota "gatilho nunca age"     "s/WHEN (NEW.condicao_origem = .*)$/WHEN (false)/" 'FORN PRAZO' "$PRAZO"

PAI=1 sabota "split tambem muda" 's/ AND NEW.split_parent_id IS NULL//'       'FORN PRAZO' "$A_VISTA"

echo "== postcondicao aborta"
sed "s/^  BEFORE INSERT ON/  AFTER INSERT ON/; s/trg_condicao_padrao_do_fornecedor$/trg_outro_nome/" "$MIG" > "$TMP/pos.sql"
if aplicar "$TMP/pos.sql" 2>"$TMP/pos.err"; then bad "POS nao abortou"; else
  if grep -q 'POS A2 FALHOU' "$TMP/pos.err"; then ok "POS A2 aborta com gatilho errado"; else bad "abortou por outro motivo: $(head -c 200 "$TMP/pos.err")"; fi; fi

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
