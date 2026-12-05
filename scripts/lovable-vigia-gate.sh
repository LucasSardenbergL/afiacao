#!/usr/bin/env bash
# lovable-vigia-gate.sh <dir> — hook PreToolUse do `claude -p` do deploy de edges do vigia (M5 completo).
#
# Por que existe: o vigia manda o Passo 2 do `pendencias-pacote.ts` ao agente do Lovable sem humano. O
# controle do stream (`controle()` do vigia) só enxerga DEPOIS que a ferramenta rodou — e uma mensagem ao
# agente não se desfaz (#2541/#2579/#3041: ele editou edges depois de uma colagem; #2595: deploy em dobro).
# Então a barreira de escrita fica ANTES: este hook recebe cada chamada de ferramenta e só a deixa passar se
# for uma das da FASE (arquivo <dir>/ferramentas, uma por linha), do projeto steu, e — no send_message — com a mensagem BYTE A BYTE
# igual a <dir>/colagem.txt, sem draft/arquivos/plan_mode, e uma vez só por sessão.
#
# Fail-closed em DUAS camadas (Codex, revisão do desenho M5 P1.1 — o claude 2.1.283 não tem `onFailure: block`,
# e hook que falha ao iniciar/expira deixa a chamada SEGUIR se ela estiver pré-aprovada):
#   1. as ferramentas do Lovable NÃO vão no `--allowedTools` do vigia. No `-p` sem prompt possível, ferramenta
#      não aprovada é NEGADA. Quem a libera é este hook, devolvendo `permissionDecision: "allow"` explícito —
#      hook ausente, morto ou expirado = nenhuma aprovação = a chamada não roda;
#   2. a decisão sai de `decide` numa subshell; qualquer coisa que não seja a palavra ALLOW — erro de jq,
#      arquivo ausente, bash morrendo no meio — vira exit 2 (bloqueio explícito do PreToolUse).
# Todo veredito vai para <dir>/gate.log: o vigia exige o recibo ALLOW de cada tool_use que obteve resultado.
set -u
D=${1:-}
PROJETO=8f005805-000a-42b7-88a1-9683f785fab6
ENTRADA=$(cat)

decide() {
  [ -n "$D" ] && [ -d "$D" ] || { echo "sem diretório de fase"; return; }
  local nome proj quer
  nome=$(printf '%s' "$ENTRADA" | jq -r '.tool_name // empty') || { echo "entrada ilegível"; return; }
  quer=$(paste -sd, - < "$D/ferramentas" 2>/dev/null)
  [ -n "$quer" ] || { echo "fase sem ferramentas"; return; }
  grep -qxF -- "$nome" "$D/ferramentas" || { echo "ferramenta $nome fora da fase ($quer)"; return; }
  proj=$(printf '%s' "$ENTRADA" | jq -r '.tool_input.project_id // empty')
  [ "$proj" = "$PROJETO" ] || { echo "project_id=${proj:-ausente}"; return; }
  # campos PERMITIDOS por ferramenta (lista fechada): draft_id, files, plan_mode, cursor… nunca passam
  local campos
  case "$nome" in
    mcp__lovable__list_messages) campos='["project_id","limit"]' ;;
    mcp__lovable__get_project)   campos='["project_id"]' ;;
    mcp__lovable__get_message)   campos='["project_id","message_id","thread_id","wait_seconds"]' ;;
    mcp__lovable__send_message)  campos='["project_id","message","wait","timeout_seconds"]' ;;
    *) echo "ferramenta sem regra: $nome"; return ;;
  esac
  printf '%s' "$ENTRADA" | jq -e --argjson c "$campos" '(.tool_input | type) == "object" and ((.tool_input | keys) - $c) == []' >/dev/null \
    || { echo "campo fora da lista: $(printf '%s' "$ENTRADA" | jq -c --argjson c "$campos" '(.tool_input | keys) - $c' 2>/dev/null)"; return; }
  case "$nome" in
    mcp__lovable__get_message)
      [ "$(printf '%s' "$ENTRADA" | jq -r '.tool_input.message_id // empty')" = "$(head -1 "$D/message-id" 2>/dev/null)" ] \
        || { echo "message_id ≠ o do envio"; return; } ;;
    mcp__lovable__send_message)
      printf '%s' "$ENTRADA" | jq -e '.tool_input.wait == true and .tool_input.timeout_seconds == 240' >/dev/null \
        || { echo "wait/timeout_seconds fora do roteiro"; return; }
      [ -s "$D/colagem.txt" ] || { echo "colagem ausente"; return; }
      # arquivo EXCLUSIVO desta invocação: duas chamadas paralelas não comparam os bytes uma da outra (revisão P1)
      local env; env=$(mktemp "$D/enviada.XXXXXX") || { echo "mktemp falhou"; return; }
      printf '%s' "$ENTRADA" | jq -j '.tool_input.message // empty' > "$env" || { echo "message ilegível"; return; }
      cmp -s "$env" "$D/colagem.txt" || { echo "message ≠ colagem ($(wc -c < "$env" | tr -d ' ') vs $(wc -c < "$D/colagem.txt" | tr -d ' ') bytes)"; return; }
      [ -f "$D/escrita-liberada" ] || { echo "fase sem escrita liberada"; return; }
      # reserva ATÔMICA do único envio da sessão: mkdir só vence uma vez, mesmo com duas chamadas simultâneas
      mkdir "$D/send-reservado" 2>/dev/null || { echo "2º send_message na sessão"; return; } ;;
  esac
  echo ALLOW
}

R=$(decide 2>/dev/null)
N=$(printf '%s' "$ENTRADA" | jq -r '.tool_name // "?"' 2>/dev/null)
if [ "$R" = ALLOW ]; then
  if printf '%s ALLOW %s\n' "$(date +%s)" "$N" >> "$D/gate.log"; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"vigia-gate: no roteiro"}}'
    exit 0
  fi
  R="não consegui gravar o recibo"
fi
[ -n "$D" ] && [ -d "$D" ] && printf '%s DENY %s %s\n' "$(date +%s)" "${N:-?}" "${R:-sem motivo}" >> "$D/gate.log"
echo "vigia-gate: negado — ${R:-sem motivo}" >&2
exit 2
