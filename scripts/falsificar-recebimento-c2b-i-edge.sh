#!/usr/bin/env bash
# Falsificação das provas Deno do Recebimento 1.5-C2b-i (edge omie-nfe-recebimento v2.5).
#
# Uma suíte verde não prova que ela PRENDE alguma coisa: prova que passou. Este script sabota UMA camada por
# vez da edge e exige VERMELHO no teste CERTO, pelo nome. Sabotagem que fica verde denuncia teste inalcançado
# ou camada redundante; vermelho só noutro teste denuncia asserção que casa por acidente.
#
# ⚠️ O CONTROLE roda na MESMA invocação, ANTES da 1ª sabotagem, e o script aborta se ele não estiver verde —
# sem isso uma suíte sempre-vermelha "aprovaria" todas as sabotagens
# (docs/historico/falsificacao-sem-linha-de-base.md). Rode nos DOIS locales:
#   LC_ALL=C bash scripts/falsificar-recebimento-c2b-i-edge.sh
#   LC_ALL=pt_BR.UTF-8 bash scripts/falsificar-recebimento-c2b-i-edge.sh
# Exige árvore limpa nas fontes (a restauração é `git checkout --`). Saída 0 = todas mordem; 1 = alguma não.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

DIR=supabase/functions/omie-nfe-recebimento
FONTES=("$DIR/fluxo.ts" "$DIR/regras.ts" "$DIR/historico.ts")

TMP="$(mktemp -d)"
restaurar() { git checkout -- "${FONTES[@]}" 2>/dev/null || true; }
trap 'restaurar; rm -rf "$TMP"' EXIT

if ! git diff --quiet -- "${FONTES[@]}"; then
  echo "ABORTADO: há edição não commitada nas fontes. Commite antes de falsificar."
  exit 2
fi

# Nomes dos testes que FALHARAM. Sem a linha de resumo do Deno = a suíte nem rodou (erro de tipo, import):
# isso NÃO é "nenhuma falha" — devolve o marcador, que nunca casa um nome esperado.
falhas_por_nome() {
  NO_COLOR=1 deno test --no-remote --allow-read=supabase/functions "$DIR/" >"$TMP/saida.txt" 2>&1
  if ! grep -Eq '^(ok|FAILED) \| [0-9]+ passed' "$TMP/saida.txt"; then
    echo "__SEM_RELATORIO__"
    return 0
  fi
  grep -E ' \.\.\. FAILED' "$TMP/saida.txt" | sed -E 's/ \.\.\. FAILED.*$//' | sort -u
}

echo "── CONTROLE (LC_ALL=${LC_ALL:-<vazio>}): a suíte tem de estar VERDE antes de qualquer sabotagem ──"
base="$(falhas_por_nome)"
if [ -n "$base" ]; then
  echo "ABORTADO: a suíte JÁ está vermelha — nenhuma sabotagem provaria nada."
  printf '%s\n' "$base" | sed 's/^/    /'
  exit 2
fi
echo "✓ linha de base verde"
echo

falhou=0
total=0
sabotar() {
  local rotulo="$1" arquivo="$2" velho="$3" novo="$4" esperado="$5"
  total=$((total + 1))
  # Aplicar é VERIFICADO: padrão que não casa deixaria a fonte intacta e a suíte verde.
  if ! python3 - "$arquivo" "$velho" "$novo" <<'PY'
import io, sys
p, velho, novo = sys.argv[1], sys.argv[2], sys.argv[3]
s = io.open(p, encoding='utf-8').read()
if s.count(velho) != 1:
    print('  padrão casou %d vez(es) — sabotagem NÃO aplicada' % s.count(velho))
    sys.exit(1)
io.open(p, 'w', encoding='utf-8').write(s.replace(velho, novo))
PY
  then
    echo "✗ $rotulo — NÃO APLICOU"
    falhou=1
    restaurar
    return
  fi
  local vermelhos
  vermelhos="$(falhas_por_nome)"
  restaurar
  if [ "$vermelhos" = "__SEM_RELATORIO__" ]; then
    echo "✗ $rotulo — a suíte NÃO RODOU com a sabotagem (erro de tipo/sintaxe): vermelho no caso errado"
    grep -E 'TS[0-9]+|error:' "$TMP/saida.txt" | head -5 | sed 's/^/    /'
    falhou=1
  elif [ -z "$vermelhos" ]; then
    echo "✗ $rotulo — VERDE com a camada sabotada (sem dente)"
    falhou=1
  elif printf '%s\n' "$vermelhos" | grep -Fq -- "$esperado"; then
    echo "✓ $rotulo — vermelho em: $esperado"
  else
    echo "✗ $rotulo — vermelho, mas NÃO no teste esperado ($esperado):"
    printf '%s\n' "$vermelhos" | sed 's/^/    /'
    falhou=1
  fi
}

F="$DIR/fluxo.ts"

sabotar "F-P01 último portão síncrono removido" "$F" \
  '      if (ultimoPortao) {' \
  '      if (ultimoPortao && ultimoPortao.length < 0) {' \
  'C2b-i D-AUT4 (F-P01)'

sabotar "retomada exclusiva desligada (§6)" "$F" \
  'const emRetomada = (): boolean => (houveIntencaoHist || intencaoNestaExecucao) && !encerrada;' \
  'const emRetomada = (): boolean => false && (houveIntencaoHist || intencaoNestaExecucao) && !encerrada;' \
  'C2b-i D-RET3'

sabotar "espelho do pedido sem o vínculo por intencao_id (§5)" "$DIR/regras.ts" \
  'if (d.nao_enviado !== true || typeof alvo !== "string" || !ids.has(alvo)) return false;' \
  'if (d.nao_enviado !== true || typeof alvo !== "string") return false;' \
  'concluirFoiPedido conta par a par'

sabotar "não envio do Concluir sem a RPC (§4)" "$F" \
  'const ne = await repo.registrarConcluirNaoEnviado(posse, tentativa, intencaoId, naoEnviar);' \
  'const ne = null as { efetivacaoErro: string | null; pendenciaFechada: boolean } | null;' \
  'C2b-i E2'

sabotar "R1: pendência fechada pela RPC ainda regravada no fim" "$F" \
  'if (ne.pendenciaFechada) ctx.pendente = false;' \
  'if (ne.pendenciaFechada) void 0;' \
  'C2b-i D-QUEDA'

sabotar "época fixa (não a reservada) na posse" "$F" \
  'const posse: Posse = { lockTs, epoca };' \
  'const posse: Posse = { lockTs, epoca: 1 };' \
  'C2b-i época em TODO'

sabotar "retomada do Concluir reenviando SET (guarda removida)" "$F" \
  '  const retomadaConcluir = historico.some((r) => r.operacao === "concluir_recebimento" && r.fase === "intencao");' \
  '  const retomadaConcluir = false && historico.some((r) => r.operacao === "concluir_recebimento" && r.fase === "intencao");' \
  'C2b-i retomada do Concluir: nenhum SET'

sabotar "trégua do banco não reservada na ConsultarRecebimento (§8)" "$F" \
  '    const negada = await reservarTregua("ConsultarRecebimento", param, chamada);' \
  '    const negada = null as string | null;' \
  'C2b-i D-TRG1'

# shellcheck disable=SC2016  # literal de código TS (crases/${}) casado verbatim; não é expansão de shell
sabotar "falha ao liberar a trégua propaga (deveria só logar)" "$F" \
  'console.error(`[omie-nfe-recebimento] trégua de ${metodo} não liberada (a posse vence em 180 s):`, msgErro(e));' \
  'if (e) throw e;' \
  'C2b-i D-TRG-LIBERAR'

sabotar "retomada encerrada ignorada (§7)" "$F" \
  '  encerrada = historico.some((r) => r.operacao === "retomada_encerrada");' \
  '  encerrada = false && historico.some((r) => r.operacao === "retomada_encerrada");' \
  'C2b-i retomada ENCERRADA'

sabotar "R2: status devolvido pela intenção não adotado" "$F" \
  '    nfe.status = gravada.status;' \
  '    void gravada.status;' \
  'C2b-i D-CAS'

sabotar "R3: Etapa sem os itens pretendidos" "$F" \
  '{ cEtapa: "40", itens: pretendidos }' \
  '{ cEtapa: "40" }' \
  'C2b-i D-PAYLOAD'

sabotar "escrita desligada em retomada mandando receber (R8)" "$F" \
  '    if (emRetomada()) {
      return await parar(flags, [{ operacao: "escrita_desligada"' \
  '    if (false && emRetomada()) {
      return await parar(flags, [{ operacao: "escrita_desligada"' \
  'C2b-i matriz de retomada'

# shellcheck disable=SC2016  # literal de código TS (crases/${}) casado verbatim; não é expansão de shell
sabotar "historico.ts sem retomada_encerrada no contrato" "$DIR/historico.ts" \
  '"consulta_pendente", "consulta_resolvida", "retomada_encerrada",' \
  '"consulta_pendente", "consulta_resolvida",' \
  '1.5-C2b-i: `retomada_encerrada`'

sabotar "Fable C2b-i: parar rebaixa a NF em retomada para falha_efetivacao" "$F" \
  'decidirStatusEfetivacao(flags, efeitoPossivel || emRetomada());' \
  'decidirStatusEfetivacao(flags, efeitoPossivel);' \
  'C2b-i D-CAS'

sabotar "Fable C2b-i: recusa da retomada encerrada grava a operação reservada ao dono" "$F" \
  'return await recusar("recusa_retomada_encerrada",' \
  'return await recusar("retomada_encerrada",' \
  'C2b-i retomada ENCERRADA'

echo
if [ "$falhou" -eq 0 ]; then
  echo "RESULTADO: VERDE — $total/$total sabotagens vermelhas no teste certo (LC_ALL=${LC_ALL:-<vazio>})"
  exit 0
fi
echo "RESULTADO: VERMELHO — alguma sabotagem não mordeu (LC_ALL=${LC_ALL:-<vazio>})"
exit 1
