#!/usr/bin/env bash
# lovable-vigia-gate.sh <dir> — hook PreToolUse do `claude -p` do deploy de edges do vigia (M5 completo).
#
# Por que existe: o vigia manda o Passo 2 do `pendencias-pacote.ts` ao agente do Lovable sem humano. O
# controle do stream (`controle()` do vigia) só enxerga DEPOIS que a ferramenta rodou — e uma mensagem ao
# agente não se desfaz (#2541/#2579/#3041: ele editou edges depois de uma colagem; #2595: deploy em dobro).
# Então a barreira de escrita fica ANTES: este hook recebe cada chamada de ferramenta e só a deixa passar se
# for a da FASE (arquivo <dir>/ferramenta), do projeto steu, e — no send_message — com a mensagem BYTE A BYTE
# igual a <dir>/colagem.txt, sem draft/arquivos/plan_mode, e uma vez só por sessão.
#
# Fail-closed: a decisão sai de `decide` numa subshell; qualquer coisa que não seja a palavra ALLOW — erro de
# jq, arquivo ausente, bash morrendo no meio — vira exit 2 (o Claude Code BLOQUEIA a ferramenta no exit 2 do
# PreToolUse). Todo veredito vai para <dir>/gate.log: o vigia exige o recibo de cada tool_use do stream (o
# canário da fase 1 prova que o hook está ativo antes de qualquer escrita).
set -u
D=${1:-}
PROJETO=8f005805-000a-42b7-88a1-9683f785fab6
ENTRADA=$(cat)

decide() {
  [ -n "$D" ] && [ -d "$D" ] || { echo "sem diretório de fase"; return; }
  local nome proj quer
  nome=$(printf '%s' "$ENTRADA" | jq -r '.tool_name // empty') || { echo "entrada ilegível"; return; }
  quer=$(head -1 "$D/ferramenta" 2>/dev/null)
  [ -n "$quer" ] || { echo "fase sem ferramenta"; return; }
  [ "$nome" = "$quer" ] || { echo "ferramenta $nome fora da fase ($quer)"; return; }
  proj=$(printf '%s' "$ENTRADA" | jq -r '.tool_input.project_id // empty')
  [ "$proj" = "$PROJETO" ] || { echo "project_id=${proj:-ausente}"; return; }
  printf '%s' "$ENTRADA" | jq -e '.tool_input.draft_id == null' >/dev/null || { echo "draft_id presente"; return; }
  case "$nome" in
    mcp__lovable__list_messages) ;;
    mcp__lovable__get_message)
      [ "$(printf '%s' "$ENTRADA" | jq -r '.tool_input.message_id // empty')" = "$(head -1 "$D/message-id" 2>/dev/null)" ] \
        || { echo "message_id ≠ o do envio"; return; } ;;
    mcp__lovable__send_message)
      grep -q ' ALLOW mcp__lovable__send_message$' "$D/gate.log" 2>/dev/null && { echo "2º send_message na sessão"; return; }
      printf '%s' "$ENTRADA" | jq -e '(.tool_input.files == null) and ((.tool_input.plan_mode // false) == false)' >/dev/null \
        || { echo "files/plan_mode presentes"; return; }
      [ -s "$D/colagem.txt" ] || { echo "colagem ausente"; return; }
      printf '%s' "$ENTRADA" | jq -j '.tool_input.message // empty' > "$D/enviada.txt" || { echo "message ilegível"; return; }
      cmp -s "$D/enviada.txt" "$D/colagem.txt" || { echo "message ≠ colagem ($(wc -c < "$D/enviada.txt" | tr -d ' ') vs $(wc -c < "$D/colagem.txt" | tr -d ' ') bytes)"; return; } ;;
    *) echo "ferramenta sem regra: $nome"; return ;;
  esac
  echo ALLOW
}

R=$(decide 2>/dev/null)
N=$(printf '%s' "$ENTRADA" | jq -r '.tool_name // "?"' 2>/dev/null)
if [ "$R" = ALLOW ]; then
  printf '%s ALLOW %s\n' "$(date +%s)" "$N" >> "$D/gate.log" && exit 0
  R="não consegui gravar o recibo"
fi
[ -n "$D" ] && [ -d "$D" ] && printf '%s DENY %s %s\n' "$(date +%s)" "${N:-?}" "${R:-sem motivo}" >> "$D/gate.log"
echo "vigia-gate: negado — ${R:-sem motivo}" >&2
exit 2
