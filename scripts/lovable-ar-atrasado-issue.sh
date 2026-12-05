#!/usr/bin/env bash
# Decisão da Issue do sensor de ar atrasado (rodada 2 do vigia, M8 — .github/workflows/lovable-ar-atrasado.yml).
# Uso: lovable-ar-atrasado-issue.sh <ATRASO_MIN> <LIMITE_MIN> <nº da Issue aberta ou vazio>
# Saída: ISSUE=abrir | ISSUE=fechar | ISSUE=manter
#   abrir  — atraso acima do limite e nenhuma Issue aberta
#   fechar — Issue aberta e o atraso caiu abaixo de 1/3 do limite (histerese: não abre/fecha em volta do limite)
#   manter — o resto
# Antes fechava só com ATRASO_MIN=0 exato; com merge a cada poucos minutos o ar quase nunca está em 0 na hora
# da medida, e a #4449 ficou aberta com o ar em dia (run de 04/12 21:57: ATRASO_MIN=2).
set -u
min=${1:-}; limite=${2:-}; aberta=${3:-}
case "$min$limite" in ''|*[!0-9]*) echo "ISSUE=manter"; echo "uso: <min> <limite> [aberta]" >&2; exit 2 ;; esac
if [ "$min" -gt "$limite" ]; then
  if [ -n "$aberta" ]; then echo "ISSUE=manter"; else echo "ISSUE=abrir"; fi
elif [ -n "$aberta" ] && [ $((min * 3)) -lt "$limite" ]; then
  echo "ISSUE=fechar"
else
  echo "ISSUE=manter"
fi
