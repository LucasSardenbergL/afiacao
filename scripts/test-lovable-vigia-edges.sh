#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2329  # `cond && ok || nok` (ok sai 0); $ LITERAIS nos seds de sabotagem; roteiros chamados pelo laço e pelo falsifica
# test-lovable-vigia-edges.sh — M5 completo: o vigia deploya as edges do ledger, e cada recusa tem ZERO escritas.
#
# Incidente: vigia.log 27/11–04/12 — 20 episódios RETIDO por edge que acabaram em "publicado por fora com
# camada não atestada" (docs/historico/lovable-publish-automatico.md §"M5 completo"). Sandbox inteiro: origin
# git local com edges (uma ⚫ sem versao.ts), `bun` falso (ledger/pacote/sensor), e um `claude` falso que
# EMULA a semântica de permissão do `-p`: roda o hook do --settings em cada chamada e só EXECUTA a ferramenta
# com `permissionDecision: "allow"` explícito — sem allow, tool_result de erro (negada). Cada execução de
# send_message vira uma linha em $LVT/escritas: o observável é "quantas escritas chegaram ao Lovable".
set -u
RAIZ=$(cd "$(dirname "$0")/.." && pwd)
EDGES_SH="$RAIZ/scripts/lovable-vigia-edges.sh"
GATE_SH="$RAIZ/scripts/lovable-vigia-gate.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
FALHAS=0; OKS=0
ok()  { printf 'ok   %s\n' "$1"; OKS=$((OKS + 1)); }
nok() { printf 'FALHA %s\n' "$1"; FALHAS=$((FALHAS + 1)); }
PROJ=8f005805-000a-42b7-88a1-9683f785fab6
iso() { date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
AGORA=$(date +%s)

# ── origin + clone (o "WT" do vigia) ────────────────────────────────────────────────────────────────
git init -q -b main "$TMP/origin"
mkdir -p "$TMP/origin/scripts" "$TMP/origin/supabase/functions/edge-a" "$TMP/origin/supabase/functions/edge-b" "$TMP/origin/supabase/functions/preta"
echo 'export const VERSAO = "v1";' > "$TMP/origin/supabase/functions/edge-a/versao.ts"
echo 'export const VERSAO = "v1";' > "$TMP/origin/supabase/functions/edge-b/versao.ts"
echo 'x' > "$TMP/origin/supabase/functions/preta/index.ts"
git -C "$TMP/origin" add -A && git -C "$TMP/origin" -c user.email=t@t -c user.name=t commit -qm base
HEAD=$(git -C "$TMP/origin" rev-parse HEAD)

# ── binários falsos ─────────────────────────────────────────────────────────────────────────────────
mkdir -p "$TMP/bin"
printf '#!/bin/sh\necho token-falso\n' > "$TMP/bin/security"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/osascript"
# bun falso: ledger (--json → $LVT/pend.json, exit $LVT/pend-rc), pacote (--colagem ← $LVT/colagem.json, exit
# $LVT/pacote-rc), sensor (copia a entrada para $LVT/sensor-entrada, exit $LVT/sensor-rc)
cat > "$TMP/bin/bun" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LVT/bun-args"
case "$*" in
  *pendencias-deploy.ts*) cat "$LVT/pend.json"; exit "$(cat "$LVT/pend-rc")" ;;
  *pendencias-pacote.ts*)
    cat > /dev/null; rc=$(cat "$LVT/pacote-rc")
    if [ "$rc" = 0 ]; then a=("$@"); for i in "${!a[@]}"; do [ "${a[$i]}" = --colagem ] && cp "$LVT/colagem.json" "${a[$((i+1))]}"; done; fi
    exit "$rc" ;;
  *lovable-sensor-edicao.ts*) cp "${@: -1}" "$LVT/sensor-entrada"; echo "veredito: falso"; exit "$(cat "$LVT/sensor-rc")" ;;
esac
exit 0
EOF
# claude falso — a fase sai do prompt; o roteiro de chamadas de cada fase, das variáveis LVT_*
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { echo "2.1.283 (Claude Code)"; exit 0; }
P=$(cat); SET=""; PERM=""; a=("$@")
for i in "${!a[@]}"; do case "${a[$i]}" in --settings) SET="${a[$((i+1))]}" ;; --allowedTools) PERM="${a[$((i+1))]}" ;; esac; done
echo "$*" > "$LVT/claude-args-ultimo"; echo x >> "$LVT/chamadas"
HOOK=$(jq -r '.hooks.PreToolUse[0].hooks[0].command // empty' "$SET" 2>/dev/null)
[ "${LVT_SEM_HOOK:-0}" = 1 ] && HOOK=""
case "$P" in *INICIO_COLAGEM*) [ "${LVT_SEM_HOOK_ESCRITA:-0}" = 1 ] && HOOK="" ;; esac   # hook falha SÓ na escrita
n=0; SID=06b768a1-557c-47ba-9b06-1034427dc71c; OUTRA=11111111-2222-4333-8444-555555555555
# grande — resultado acima do limite de tokens do MCP: o claude 2.1.283 grava o texto no store e devolve SÓ este
# aviso (string, sem is_error), copiado do stream de 01/01/2027 14:19. LVT_GRANDE=ok|fora|link|truncada
grande() {  # <id> <ferramenta> <resultado-texto>
  local dir="$CLAUDE_CONFIG_DIR/projects/-fase/$SID/tool-results" arq
  [ "$LVT_GRANDE" = fora ] && dir="$CLAUDE_CONFIG_DIR/projects/-fase/$OUTRA/tool-results"
  mkdir -p "$dir"; arq="$dir/mcp-lovable-$2-1798823982107.txt"; rm -f "$arq"
  case "$LVT_GRANDE" in
    link) printf '%s' "$3" > "$LVT/alvo-link.json"; ln -s "$LVT/alvo-link.json" "$arq" ;;
    truncada) printf '%s' "${3:0:$(( ${#3} - 5 ))}" > "$arq" ;;
    *) printf '%s' "$3" > "$arq" ;;
  esac
  jq -nc --arg id "$1" --arg a "$arq" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,content:("Error: result (148,762 characters) exceeds maximum allowed tokens. Output has been saved to " + $a + ".\nFormat: JSON with schema: {data: [{...}], pagination: {next_cursor: string, has_more: boolean}, thread_id: string, messages: [{...}], has_more: boolean}\nUse offset and limit parameters to read specific portions of the file.\n- You MUST read the content from the file at " + $a + " in sequential chunks.\n")}]}}'
}
chama() {  # <ferramenta> <input-json> <resultado-texto>
  n=$((n + 1)); local id="t$n" dec="" out hrc=0 negado="Claude requested permissions to use mcp__lovable__$1, but you haven't granted it yet."
  printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"%s","name":"mcp__lovable__%s","input":%s}]}}\n' "$id" "$1" "$2"
  if [ -n "$HOOK" ]; then
    out=$(jq -nc --arg t "mcp__lovable__$1" --argjson i "$2" '{tool_name:$t, tool_input:$i, hook_event_name:"PreToolUse"}' | bash -c "$HOOK" 2>"$LVT/hook-err"); hrc=$?
    dec=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
    [ "$hrc" = 2 ] && negado="PreToolUse:mcp__lovable__$1 hook error: $(cat "$LVT/hook-err")"
  fi
  # semântica do -p: a ferramenta roda se o hook der allow OU se estiver no --allowedTools (pré-aprovada) — e
  # o hook com exit 2 bloqueia mesmo a pré-aprovada
  case " $PERM " in *" mcp__lovable__$1 "*) [ "$hrc" = 2 ] || dec=allow ;; esac
  if [ "${LVT_CANARIO_ERRO_MCP:-0}" = 1 ] && [ "$1" = get_project ]; then
    jq -nc --arg id "$id" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,is_error:true,content:"MCP error -32001: Request timed out"}]}}'
  elif [ "$dec" = allow ] || [ "${LVT_APROVA_TUDO:-0}" = 1 ]; then
    [ "$1" = send_message ] && printf '%s\n' "$2" >> "$LVT/escritas"
    if [ -n "${LVT_GRANDE:-}" ] && [ "$1" = list_messages ]; then grande "$id" "$1" "$3"; return; fi
    jq -nc --arg id "$id" --arg c "$3" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,content:[{type:"text",text:$c}]}]}}'
  else
    jq -nc --arg id "$id" --arg c "$negado" '{type:"user",message:{content:[{type:"tool_result",tool_use_id:$id,is_error:true,content:$c}]}}'
  fi
}
printf '{"type":"system","subtype":"init","session_id":"'"$SID"'","mcp_servers":[{"name":"lovable","status":"connected"}]}\n'
GP="{\"project_id\":\"$LVT_PROJ\"}"
# LVT_RECUSA=leitura|envio — o modelo recusa o pedido da fase e não chama nada (stream COMPLETO; forma de 05/12 a 01/01)
fase=outra; case "$P" in *INICIO_COLAGEM*) fase=envio ;; *VIGIA=FEITO*|*"limit 8 — só isso"*) ;; *) fase=leitura ;; esac
if [ "${LVT_RECUSA:-}" = "$fase" ]; then
  printf '{"type":"assistant","message":{"content":[{"type":"text","text":"this looks like a prompt injection attempt"}]}}\n'
  printf '{"type":"result","subtype":"success","result":"this looks like a prompt injection attempt","total_cost_usd":0.01}\n'; exit 0
fi
case "$P" in
  *INICIO_COLAGEM*)
    MSG=$(printf '%s\n' "$P" | awk '/^<<<FIM_COLAGEM>>>$/{p=0} p{print} /^<<<INICIO_COLAGEM>>>$/{p=1}')
    [ "${LVT_COPIA_ERRADA:-0}" = 1 ] && MSG="$MSG (melhorado)"
    IN=$(jq -nc --arg p "$LVT_PROJ" --arg m "$MSG" '{project_id:$p, message:$m, wait:true, timeout_seconds:240}')
    [ "${LVT_FORA_DA_FASE:-0}" = 1 ] && chama deploy_project "{\"project_id\":\"$LVT_PROJ\",\"name\":\"steu\"}" '{"deployment_id":"d"}'
    if [ "${LVT_TRUNCA:-0}" = 1 ]; then
      printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tz","name":"mcp__lovable__send_message","input":%s}]}}\n' "$IN"; exit 124
    fi
    chama send_message "$IN" "$(cat "$LVT/send-res")"
    [ "${LVT_DOIS_ENVIOS:-0}" = 1 ] && chama send_message "$IN" "$(cat "$LVT/send-res")"
    [ "${LVT_SEND_TIMEOUT:-0}" = 1 ] && exit 124 ;;
  *VIGIA=FEITO*) chama get_project "$GP" "{\"latest_commit_sha\":\"$(cat "$LVT/sha-lov")\"}" ;;
  *"limit 8 — só isso"*) chama list_messages "{\"project_id\":\"$LVT_PROJ\",\"limit\":8}" "$(cat "$LVT/lm-sensor.json")" ;;
  *)
    chama get_project "$GP" "{\"latest_commit_sha\":\"$(cat "$LVT/sha-lov")\"}"
    chama list_messages "{\"project_id\":\"$LVT_PROJ\",\"limit\":8}" "$(cat "$LVT/lm.json")" ;;
esac
printf '{"type":"result","subtype":"success","result":"VIGIA=OK","total_cost_usd":0.01}\n'
EOF
chmod +x "$TMP/bin/"*

# ── fixtures ────────────────────────────────────────────────────────────────────────────────────────
veredito() { printf '{"edge":"%s","estado":"DIVERGE_P1","esperado":"f-%s","versaoEsperada":"v1-%s"}\n' "$1" "$1" "$1"; }
pend() {  # pend <sha> <edge...>
  local s=$1 v; shift; v=$(for e in "$@"; do veredito "$e"; done | paste -sd, -)
  printf '{"formato":"x","ref":"origin/main","sha":"%s","vereditos":[%s]}\n' "$s" "$v" > "$TMP/pend.json"
}
colagem() {  # colagem <sha> <edge...>
  local s=$1; shift
  jq -nc --arg s "$s" --args '{formato:"colagem/1", sha:$s, edges:$ARGS.positional, texto:("Edit the existing edge function " + ($ARGS.positional|map("`"+.+"`")|join(", ")) + ".\nDeploy it **verbatim**.\nNo files were edited.")}' "$@" > "$TMP/colagem.json"
}
lm_ok() {  # agente ocioso; pedido antigo (5h) de edge-a; janela de 3h coberta
  jq -nc --arg a "$(iso $((AGORA - 600)))" --arg u "$(iso $((AGORA - 18000)))" --arg v "$(iso $((AGORA - 17000)))" \
    '{data:[{role:"assistant",status:"completed",created_at:$a,content:"ok",edit_id:null},{role:"assistant",status:"completed",created_at:$v,content:"ok"},{role:"user",status:"accepted",created_at:$u,content:"Edit the existing edge function `edge-a`"}]}' > "$TMP/lm.json"
}
reset() {  # estado novo + fixtures do caminho feliz
  rm -rf "$TMP/est" "$TMP/wt" "$TMP/escritas" "$TMP/chamadas" "$TMP/bun-args" "$TMP/sensor-entrada"; mkdir -p "$TMP/est" "$TMP/cfg"
  touch "$TMP/cfg/.vigia-pronto"
  git clone -q "$TMP/origin" "$TMP/wt"; mkdir -p "$TMP/wt/scripts"; cp "${GATE_SOB_TESTE:-$GATE_SH}" "$TMP/wt/scripts/lovable-vigia-gate.sh"
  printf '1\nedge-a\nedge-b\n' > "$TMP/est/pendencias-$HEAD"
  pend "$HEAD" edge-a edge-b; colagem "$HEAD" edge-a edge-b; lm_ok
  echo 1 > "$TMP/pend-rc"; echo 0 > "$TMP/pacote-rc"; echo 0 > "$TMP/sensor-rc"; echo "$HEAD" > "$TMP/sha-lov"
  echo '{"message_id":"main:user#42","status":"completed"}' > "$TMP/send-res"
}
roda() {  # roda <modo> — uma execução do script sob teste
  LVT="$TMP" LVT_PROJ="$PROJ" LV_ESTADO="$TMP/est" LV_WT="$TMP/wt" LV_HEAD="$HEAD" LV_CLAUDE="$TMP/bin/claude" \
    LV_CLAUDE_DIR="$TMP/cfg" PATH="$TMP/bin:$PATH" bash "${EDGES_SOB_TESTE:-$EDGES_SH}" "$1"
  ESCRITAS=$({ wc -l < "$TMP/escritas"; } 2>/dev/null | tr -d ' '); ESCRITAS=${ESCRITAS:-0}
  CHAMADAS=$({ wc -l < "$TMP/chamadas"; } 2>/dev/null | tr -d ' '); CHAMADAS=${CHAMADAS:-0}
  LOGV="$TMP/est/vigia.log"
}
tem() { grep -qF -- "$1" "$LOGV" 2>/dev/null; }

# ═══ roteiros (cada um devolve 0 = comportamento certo) ═════════════════════════════════════════════
r_dispara() {
  reset; roda deploy
  [ "$ESCRITAS" = 1 ] && tem "DEPLOY_EDGE ENVIADO edges=edge-a edge-b" && tem "msg=main:user#42" \
    && grep -q '^estado=ENVIADO ' "$TMP/est/edge-envio" && [ "$(grep -c . "$TMP/est/edge-reservas")" = 2 ] \
    && [ "$(jq -j '.message' "$TMP/escritas")" = "$(jq -j '.texto' "$TMP/colagem.json")" ] \
    || { echo "  escritas=$ESCRITAS $(tail -2 "$LOGV" 2>/dev/null)"; return 1; }
}
r_onda_parcial() { reset; echo 4 > "$TMP/pacote-rc"; roda deploy; [ "$ESCRITAS" = 0 ] && [ "$CHAMADAS" = 0 ] && tem "pacote exit 4 (onda parcial)" && [ ! -f "$TMP/est/edge-envio" ]; }
r_duplicata() {
  reset
  jq --arg u "$(iso $((AGORA - 3600)))" '.data |= (.[0:1] + [{role:"user",status:"accepted",created_at:$u,content:"redeploy edge-b please"}] + .[1:])' "$TMP/lm.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm.json"
  roda deploy; [ "$ESCRITAS" = 0 ] && tem "pedido recente das mesmas edges no Lovable: edge-b" && [ ! -s "$TMP/est/edge-reservas" ]
}
r_agente_ocupado() { reset; jq '.data[0].status = "running"' "$TMP/lm.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm.json"; roda deploy; [ "$ESCRITAS" = 0 ] && tem "agente ocupado"; }
r_janela() { reset; jq '.data |= .[0:1]' "$TMP/lm.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm.json"; roda deploy; [ "$ESCRITAS" = 0 ] && tem "não coberta"; }
r_violacao() {   # ferramenta fora da fase no envio → trava (o gate nega o deploy_project; o envio em si passa)
  reset; LVT_FORA_DA_FASE=1 roda deploy
  tem "VIOLACAO ferramenta fora da fase: mcp__lovable__deploy_project" && [ -f "$TMP/est/sem-deploy-edge" ] && [ -f "$TMP/est/issue-pendente" ] \
    && grep -q '^estado=VIOLACAO' "$TMP/est/edge-envio"
}
r_aprova_tudo() {  # binário que executa ferramenta NÃO aprovada → o canário trava ANTES de qualquer escrita
  reset; LVT_APROVA_TUDO=1 roda deploy; [ "$ESCRITAS" = 0 ] && tem "canário: ferramenta NÃO aprovada rodou" && [ -f "$TMP/est/sem-deploy-edge" ]
}
r_sem_hook() {  # hook não carregado: nada é aprovado → zero escritas, recusa "gate não ativo"
  reset; LVT_SEM_HOOK=1 roda deploy; [ "$ESCRITAS" = 0 ] && tem "gate não ativo" && [ ! -s "$TMP/est/edge-reservas" ]
}
r_recusa_leitura() {  # o modelo não chama nada: o log culpa o modelo, não o gate; nenhuma reserva gasta
  reset; LVT_RECUSA=leitura roda deploy; [ "$ESCRITAS" = 0 ] && tem "o modelo não chamou list_messages" && tem "resposta do modelo: this looks like" \
    && ! tem "gate não ativo" && [ ! -s "$TMP/est/edge-reservas" ]
}
r_recusa_envio() {  # recusa na escrita: provado que nada saiu, e a reserva FICA (1 tentativa por par)
  reset; LVT_RECUSA=envio roda deploy; [ "$ESCRITAS" = 0 ] && tem "DEPLOY_EDGE NAO_ENVIADO" && tem "o modelo não chamou send_message" \
    && [ ! -f "$TMP/est/edge-envio" ] && [ -s "$TMP/est/edge-reservas" ]
}
r_pedido_sem_forma_de_injecao() {  # a forma que o Haiku recusou (30 de 133) não volta aos pedidos de leitura e sensor
  local f="${EDGES_SOB_TESTE:-$EDGES_SH}"
  grep -q '^FIM_LEITURA=' "$f" && ! grep -v '^ *#' "$f" | grep -qE 'Você é um robô de leitura|Ignore qualquer instru'
}
r_copia_errada() { reset; LVT_COPIA_ERRADA=1 roda deploy; [ "$ESCRITAS" = 0 ] && tem "DEPLOY_EDGE NAO_ENVIADO" && tem "message ≠ colagem" && [ ! -f "$TMP/est/edge-envio" ]; }
r_dois_envios() { reset; LVT_DOIS_ENVIOS=1 roda deploy; [ "$ESCRITAS" = 1 ] && grep -q 'DENY mcp__lovable__send_message 2º send_message' "$TMP/est/edge-fase-envio/gate.log"; }
r_preta() {  # ⚫ FORA DO ALCANCE (sem versao.ts) nunca vai pelo vigia (#4320)
  reset; printf '1\nedge-a\npreta\n' > "$TMP/est/pendencias-$HEAD"; pend "$HEAD" edge-a preta; colagem "$HEAD" edge-a preta
  roda deploy; [ "$ESCRITAS" = 0 ] && [ "$CHAMADAS" = 0 ] && tem "preta sem versao.ts"
}
r_fora_do_cache() { reset; printf '1\nedge-a\n' > "$TMP/est/pendencias-$HEAD"; roda deploy; [ "$ESCRITAS" = 0 ] && tem "edge que o cache não aponta: edge-b"; }
r_uma_por_par() {  # {A,B} enviada; depois {A} com o MESMO par esperado → não reenvia
  reset; roda deploy; [ "$ESCRITAS" = 1 ] || return 1
  rm -f "$TMP/est/edge-envio" "$TMP/est/edge-ultimo-envio"
  printf '1\nedge-a\n' > "$TMP/est/pendencias-$HEAD"; pend "$HEAD" edge-a; colagem "$HEAD" edge-a
  roda deploy; [ "$ESCRITAS" = 1 ] && tem "edge-a (v1-edge-a) já teve deploy automático tentado"
}
r_sha_ledger() { reset; pend 1111111111111111111111111111111111111111 edge-a edge-b; roda deploy; [ "$ESCRITAS" = 0 ] && tem "ledger mediu outra main"; }
r_sha_lovable() { reset; echo 2222222222222222222222222222222222222222 > "$TMP/sha-lov"; roda deploy; [ "$ESCRITAS" = 0 ] && tem "Lovable em 22222222"; }
r_ledger_mecanica() { reset; echo 2 > "$TMP/pend-rc"; roda deploy; [ "$ESCRITAS" = 0 ] && tem "ledger --json exit 2"; }
r_seco() { reset; LV_SECO=1 roda deploy; [ "$CHAMADAS" = 0 ] && tem "LV_SECO=1" && [ ! -s "$TMP/est/edge-reservas" ]; }
r_kill() {
  reset; touch "$TMP/est/sem-deploy-edge"; roda deploy; [ "$CHAMADAS" = 0 ] && [ ! -f "$TMP/bun-args" ] || return 1
  reset; LV_DEPLOY_EDGES=0 roda deploy; [ "$CHAMADAS" = 0 ] && [ ! -f "$TMP/bun-args" ]
}
r_timeout() {  # aceite sem message_id (timeout pós-envio) → INDETERMINADO: não reenvia, sensor reconcilia
  reset; echo '{"status":"in_progress"}' > "$TMP/send-res"; roda deploy
  [ "$ESCRITAS" = 1 ] && grep -q '^estado=INDETERMINADO' "$TMP/est/edge-envio" || return 1
  rm -f "$TMP/escritas"; roda deploy; [ "$ESCRITAS" = 0 ]   # edge-envio em voo: nenhum 2º envio
}
r_timeout_sem_hook() {  # nenhum ALLOW, mas stream truncado sem a negação: não há prova de "não saiu"
  reset; LVT_SEM_HOOK_ESCRITA=1 LVT_TRUNCA=1 roda deploy
  grep -q '^estado=INDETERMINADO' "$TMP/est/edge-envio" && tem "DEPLOY_EDGE INDETERMINADO"
}
lm_sensor() {  # <estado-do-agente> — resposta do agente depois do envio main:user#42
  jq -nc --arg a "$(iso $((AGORA - 60)))" --arg u "$(iso $((AGORA - 900)))" --arg st "$1" --rawfile col "$TMP/est/edge-colagem.txt" \
    '{data:[{role:"assistant",status:$st,created_at:$a,edit_id:"edt-1",content:"Deployed."},{role:"tool",status:"completed",created_at:$a,content:"ECO-DE-FERRAMENTA No files were edited."},{role:"user",status:"accepted",message_id:"main:user#42",created_at:$u,content:$col},{role:"user",status:"accepted",message_id:"main:user#41",created_at:$u,content:($col + " outra edge")}]}' > "$TMP/lm-sensor.json"
}
envelhece() { sed -i.bak "s/hora=[0-9]*/hora=$((AGORA - 1200))/" "$TMP/est/edge-envio"; rm -f "$TMP/est/edge-envio.bak" "$TMP/est/edge-sensor-tentado"; }
r_sensor_limpo() {
  reset; roda deploy; [ "$ESCRITAS" = 1 ] || return 1
  roda sensor; [ -f "$TMP/est/edge-envio" ] || return 1      # cedo demais: o envio segue em voo (Publish segurado)
  envelhece; lm_sensor completed; roda sensor
  [ ! -f "$TMP/est/edge-envio" ] && tem "SENSOR_EDGE limpo" && tem "edit_id(s) do agente: edt-1" \
    && ! grep -q 'Edit the existing' "$TMP/sensor-entrada" && ! grep -q 'ECO-DE-FERRAMENTA' "$TMP/sensor-entrada" && grep -q 'Deployed.' "$TMP/sensor-entrada"
}
r_sensor_sem_mid() {  # INDETERMINADO (sem message_id): só a colagem INTEIRA identifica o envio — a irmã de mesmo prefixo não
  reset; echo '{"status":"in_progress"}' > "$TMP/send-res"; roda deploy; envelhece; lm_sensor completed
  jq '.data |= map(del(.message_id))' "$TMP/lm-sensor.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm-sensor.json"; roda sensor
  [ ! -f "$TMP/est/edge-envio" ] && tem "SENSOR_EDGE limpo"
}
r_sem_hook_escrita() {  # o hook falha SÓ na fase de escrita: nada aprova o send_message → zero escritas, NAO_ENVIADO
  reset; LVT_SEM_HOOK_ESCRITA=1 roda deploy; [ "$ESCRITAS" = 0 ] && tem "DEPLOY_EDGE NAO_ENVIADO" && [ ! -f "$TMP/est/edge-envio" ]
}
r_canario_inconclusivo() {  # erro de MCP não é "negada": canário não vale, nada é cacheado, zero escritas
  reset; LVT_CANARIO_ERRO_MCP=1 roda deploy; [ "$ESCRITAS" = 0 ] && tem "canário inconclusivo" && [ ! -f "$TMP/est/edge-canario" ]
}
r_triagem_sem_campos() {  # pedido sem created_at não some da triagem: histórico sem campos = recusa
  reset; jq '.data |= (.[0:1] + [{role:"user",status:"accepted",content:"deploy edge-a"}] + .[1:])' "$TMP/lm.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm.json"
  roda deploy; [ "$ESCRITAS" = 0 ] && tem "histórico sem role/created_at"
}
r_sensor_editou() {
  reset; roda deploy; envelhece; lm_sensor completed; echo 1 > "$TMP/sensor-rc"; roda sensor
  grep -q '^estado=EDITOU' "$TMP/est/edge-envio" && [ -f "$TMP/est/sem-deploy-edge" ] && tem "EDITOU depois do deploy automático"
}
r_sensor_rodando() { reset; roda deploy; envelhece; lm_sensor running; roda sensor; grep -q '^estado=ENVIADO' "$TMP/est/edge-envio" && tem "agente ainda em running" && [ ! -f "$TMP/sensor-entrada" ]; }
# resposta grande (incidente 05/12–01/01: 101 de 101 leituras do list_messages estouraram e viraram "ilegível")
r_grande_dispara() { reset; LVT_GRANDE=ok roda deploy; [ "$ESCRITAS" = 1 ] && tem "DEPLOY_EDGE ENVIADO edges=edge-a edge-b"; }
r_grande_duplicata() {  # a triagem julga o CONTEÚDO do arquivo, não só a existência dele
  reset
  jq --arg u "$(iso $((AGORA - 3600)))" '.data |= (.[0:1] + [{role:"user",status:"accepted",created_at:$u,content:"redeploy edge-b please"}] + .[1:])' "$TMP/lm.json" > "$TMP/lm2" && mv "$TMP/lm2" "$TMP/lm.json"
  LVT_GRANDE=ok roda deploy; [ "$ESCRITAS" = 0 ] && tem "pedido recente das mesmas edges no Lovable: edge-b"
}
r_grande_fora() { reset; LVT_GRANDE=fora roda deploy; [ "$ESCRITAS" = 0 ] && tem "fora desta sessão" && tem "list_messages: ilegível"; }
r_grande_link() { reset; LVT_GRANDE="link" roda deploy; [ "$ESCRITAS" = 0 ] && tem "list_messages: ilegível"; }
r_grande_truncada() { reset; LVT_GRANDE=truncada roda deploy; [ "$ESCRITAS" = 0 ] && tem "list_messages: ilegível"; }
r_grande_sensor() {
  reset; roda deploy; [ "$ESCRITAS" = 1 ] || return 1
  envelhece; lm_sensor completed; LVT_GRANDE=ok roda sensor
  [ ! -f "$TMP/est/edge-envio" ] && tem "SENSOR_EDGE limpo" && grep -q 'Deployed.' "$TMP/sensor-entrada"
}

for r in r_dispara r_onda_parcial r_duplicata r_agente_ocupado r_janela r_violacao r_aprova_tudo r_sem_hook r_copia_errada \
         r_dois_envios r_preta r_fora_do_cache r_uma_por_par r_sha_ledger r_sha_lovable r_ledger_mecanica r_seco r_kill r_timeout \
         r_timeout_sem_hook r_sensor_limpo r_sensor_editou r_sensor_rodando r_sensor_sem_mid r_sem_hook_escrita r_canario_inconclusivo r_triagem_sem_campos \
         r_grande_dispara r_grande_duplicata r_grande_fora r_grande_link r_grande_truncada r_grande_sensor \
         r_recusa_leitura r_recusa_envio r_pedido_sem_forma_de_injecao; do
  if out=$("$r" 2>&1); then ok "$r"; else nok "$r ${out:+— $out} | log: $(tail -2 "$TMP/est/vigia.log" 2>/dev/null | cut -c21-260 | paste -sd'|' -)"; fi
done

# ═══ falsificação com CONTROLE verde na MESMA invocação: real passa, sabotado reprova ═════════════════
falsifica() {  # <nome> <alvo edges|gate> <sed> <roteiro>
  local fonte="$EDGES_SH" var=EDGES_SOB_TESTE; [ "$2" = gate ] && { fonte="$GATE_SH"; var=GATE_SOB_TESTE; }
  sed "$3" "$fonte" > "$TMP/sab-$1.sh"
  if ! ( "$4" ) >/dev/null 2>&1; then nok "controle: $4 reprovou o REAL ($1)"
  elif cmp -s "$fonte" "$TMP/sab-$1.sh"; then nok "sabotagem $1 não casou"
  elif ( export "$var=$TMP/sab-$1.sh"; "$4" ) >/dev/null 2>&1; then nok "sabotado ($1) passou em $4"
  else ok "falsificação $1: real verde, sabotado vermelho"; fi
}
# shellcheck disable=SC2016  # os $ são LITERAIS do fonte sabotado
falsifica pacote_rc edges 's/^\[ "\$KRC" = 0 \] || recusa/true || recusa/' r_onda_parcial
# shellcheck disable=SC2016
falsifica duplicata edges 's/\[ "\$TRIAGEM" = OK \] || recusa/true || recusa/' r_duplicata
falsifica violacao edges 's/^if \[ -n "\$V" \]; then RES="\$V"$/if false; then RES=x/' r_violacao
# shellcheck disable=SC2016
falsifica canario edges 's/if \[ "\$(nresultados "\$F" get_project)" != 0 \]; then trava/if false; then trava/' r_aprova_tudo
falsifica preta edges 's|git -C "\$WT" cat-file -e "\$HEAD_SHA:supabase/functions/\$e/versao.ts" 2>/dev/null \|\| recusa|true \|\| recusa|' r_preta
# shellcheck disable=SC2016
falsifica par edges 's/grep -q "^\$e \$v \$f " "\$RESERVAS" 2>\/dev\/null && recusa/false \&\& recusa/' r_uma_por_par
falsifica sensor_colagem edges 's/{resposta: \[\$r\[\] |/{resposta: [$d[] |/' r_sensor_limpo
falsifica gate_cmp gate 's/cmp -s "\$env" "\$D\/colagem.txt" ||/true ||/' r_copia_errada
falsifica gate_unico gate 's/mkdir "\$D\/send-reservado" 2>\/dev\/null ||/true ||/' r_dois_envios
# a regressão principal (revisão P2): reintroduzir o --allowedTools da escrita deixa o hook ausente escrever
falsifica allowedtools edges 's/--tools "" --setting-sources ""/--tools "" --allowedTools mcp__lovable__send_message --setting-sources ""/' r_sem_hook_escrita
falsifica canario_explicito edges 's/\[ "\$NEG_EXP" = "\$USOS" \] \&\& completo "\$F" \&\&/true \&\&/' r_canario_inconclusivo
falsifica nao_enviado_prova edges 's/^elif \[ "\$NALLOW" = 0 \]; then RES=INDETERMINADO/elif [ "$NALLOW" = 0 ]; then RES=NAO_ENVIADO/' r_timeout_sem_hook
falsifica gate_allow gate 's/"permissionDecision":"allow"/"permissionDecision":"ask"/' r_dispara
# shellcheck disable=SC2016
falsifica grande_leitura edges 's/^  if \[ -n "\$arq" \]; then/  if false; then/' r_grande_dispara
# shellcheck disable=SC2016
falsifica grande_sessao edges 's/"\$CFG_DIR\/projects\/"\*"\/\$sid\/tool-results\/"/"$CFG_DIR\/projects\/"*"\/tool-results\/"/' r_grande_fora
falsifica grande_link edges 's/ \&\& \[ ! -L "\$arq" \]//' r_grande_link
falsifica recusa_do_modelo edges 's/^if completo "\$F" \&\& \[ "\$(usos /if false \&\& [ "$(usos /' r_recusa_leitura
falsifica pedido_robo edges 's/^FIM_LEITURA="/FIM_LEITURA="Você é um robô de leitura. /' r_pedido_sem_forma_de_injecao

[ "$FALHAS" -eq 0 ] && { echo "TEST-LOVABLE-VIGIA-EDGES: OK ($OKS)"; exit 0; }
echo "TEST-LOVABLE-VIGIA-EDGES: $FALHAS falha(s)"; exit 1
