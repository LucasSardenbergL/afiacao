#!/usr/bin/env bash
# portal-aberto.sh — é `source`-ado pelas provas do motor que usam a Sayerlack como fornecedor de teste.
# Desde a 20261227200000 o motor não sugere Sayerlack com o portal fechado (sábado 12:00 a segunda 06:00, SP), e estas provas
# rodam na hora do CI: sem isto ficariam vermelhas todo fim de semana. Quem prova a janela é db/test-sayerlack-portal-fechado.sh.
#
# portal_aberto <fixture do motor> → imprime o caminho de uma cópia em que o portal está aberto AGORA. Só o now() muda: a PÓS da
# fixture, que pergunta por datas escritas, segue valendo. A linha não casar exatamente 1 vez é erro, nunca cópia intacta.
portal_aberto() {
  local copia; copia="$(mktemp "${TMPDIR:-/tmp}/motor-portal-aberto.XXXXXX")" || return 1
  python3 - "$1" "$copia" <<'PY'
import sys
o, d = sys.argv[1:]
t = open(o, encoding='utf-8').read()
a = "  SELECT COALESCE(p_empresa = 'OBEN' AND p_fornecedor_nome ILIKE '%SAYERLACK%'"
if t.count(a) != 1:
    sys.exit('INFRA: a linha da janela do portal aparece %d vezes em %s' % (t.count(a), o))
open(d, 'w', encoding='utf-8').write(t.replace(a, a.replace('SELECT ', 'SELECT p_momento IS DISTINCT FROM now() AND ')))
PY
  [ -s "$copia" ] || return 1
  printf '%s\n' "$copia"
}
