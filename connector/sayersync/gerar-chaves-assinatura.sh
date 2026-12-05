#!/usr/bin/env bash
# gerar-chaves-assinatura.sh — gera, UMA vez, as chaves Ed25519 que assinam o manifest do sayersync
# (fase 3). Quem roda é o FOUNDER, no terminal dele: as chaves PRIVADAS nunca aparecem na tela, no
# chat nem no repo.
#
#   bash connector/sayersync/gerar-chaves-assinatura.sh
#
# O que faz:
#   1. Gera duas sementes num diretório temporário (0700): a do CI e a de recuperação.
#   2. Move a de recuperação para ~/sayersync-chave-recuperacao.txt (0600) e confere que ela é a
#      gerada. VOCÊ a guarda no gerenciador de senhas e apaga o arquivo. Ela só serve para assinar a
#      versão que troca a chave do CI se ela vazar ou se perder — sem ela, perder a do CI =
#      reinstalar o conector à mão em cada loja.
#   3. Só então grava a do CI como secret SAYERSYNC_ASSINATURA_CHAVE do Environment
#      `sayersync-release`, pelo stdin do `gh` (só o passo "Assinar" do job `publicar` a vê).
#   4. Imprime as DUAS chaves PÚBLICAS (não são segredo): mande-as para a sessão, que as embute no
#      conector (connector/sayersync/assinatura/chaves.go).
#
# Recusa rodar se o secret já existir (trocar chave é outro procedimento: ver o runbook).
set -euo pipefail

ENV_NOME="sayersync-release"
SECRET="SAYERSYNC_ASSINATURA_CHAVE"
DESTINO_REC="${HOME}/sayersync-chave-recuperacao.txt"
DIR_CONECTOR="$(cd "$(dirname "$0")" && pwd)"

die() { echo "ERRO: $*" >&2; exit 1; }
for c in gh go; do command -v "$c" >/dev/null || die "$c ausente"; done
gh auth status >/dev/null 2>&1 || die "gh não autenticado (gh auth login)"
REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"

# Falha da CONSULTA não pode virar "não existe" (e gerar por cima de uma chave em uso).
NOMES="$(gh secret list --env "$ENV_NOME" --json name --jq '.[].name')" \
  || die "não consegui listar os secrets do Environment ${ENV_NOME} — nada foi gerado"
if grep -qx "$SECRET" <<<"$NOMES"; then
  die "o secret ${SECRET} já existe em ${ENV_NOME} — trocar a chave é outro procedimento (docs/runbooks/sayersync-release.md)"
fi
[[ ! -e "$DESTINO_REC" ]] || die "${DESTINO_REC} já existe — guarde/apague antes de gerar outra"

umask 077
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "→ 1/3 Gerando as duas chaves (privadas ficam só no disco, 0600)"
( cd "$DIR_CONECTOR" && go run ./cmd/assinar-manifest gerar "$TMP/chaves" ) > "$TMP/publicas.txt"
PUB_CI="$(sed -n 's/^CHAVE_PUBLICA_CI=//p' "$TMP/publicas.txt")"
PUB_REC="$(sed -n 's/^CHAVE_PUBLICA_RECUPERACAO=//p' "$TMP/publicas.txt")"
[[ -n "$PUB_CI" && -n "$PUB_REC" && -s "$TMP/chaves/ci.seed" && -s "$TMP/chaves/recuperacao.seed" ]] \
  || die "a geração não produziu as duas chaves"

# A de recuperação vai para o lugar final e é CONFERIDA antes de a do CI virar secret: sem ela salva,
# a do CI não pode entrar em uso.
echo "→ 2/3 Chave de recuperação → ${DESTINO_REC} (0600)"
mv "$TMP/chaves/recuperacao.seed" "$DESTINO_REC"
chmod 600 "$DESTINO_REC"
CONF_REC="$(cd "$DIR_CONECTOR" && go run ./cmd/assinar-manifest chave-publica --chave-arquivo "$DESTINO_REC")" \
  || die "não consegui conferir ${DESTINO_REC} — o secret NÃO foi gravado"
[[ "$CONF_REC" == "$PUB_REC" ]] || die "${DESTINO_REC} não corresponde à chave gerada — o secret NÃO foi gravado"

echo "→ 3/3 Chave do CI → secret ${SECRET} do Environment ${ENV_NOME} em ${REPO} (pelo stdin; não é exibida)"
gh secret set "$SECRET" --env "$ENV_NOME" < "$TMP/chaves/ci.seed"

echo
echo "Chaves PÚBLICAS (não são segredo — mande as duas linhas para a sessão):"
echo "  CHAVE_PUBLICA_CI=${PUB_CI}"
echo "  CHAVE_PUBLICA_RECUPERACAO=${PUB_REC}"
echo
echo "Falta (VOCÊ):"
echo "  1. Abra ${DESTINO_REC}, copie o conteúdo para uma nota segura do seu gerenciador de senhas"
echo "     (título sugerido: 'sayersync — chave de recuperação da assinatura')."
echo "  2. Apague o arquivo:  rm -P ${DESTINO_REC}"
