#!/usr/bin/env bash
# configurar-publicador.sh — prepara, UMA vez, o publicador automático do sayersync. Quem roda é o
# FOUNDER, no terminal dele (cria configuração do repo e uma credencial — não é tarefa de sessão).
#
#   bash connector/sayersync/configurar-publicador.sh <email-do-robo>
#   ex.: bash connector/sayersync/configurar-publicador.sh voce+sayersync-robo@gmail.com
#
# Use um e-mail que VOCÊ controla (alias com "+"): o reset de senha do robô chega nele — é o caminho
# de takeover, então não pode ser de terceiro.
#
# O que faz:
#   1. Environment `sayersync-release` no GitHub: você como aprovador obrigatório; só a branch main.
#   2. Variáveis do Environment: SAYERSYNC_SUPABASE_ANON (anon key pública do app, lida do .env) e
#      SAYERSYNC_ROBO_EMAIL.
#   3. Cria o usuário-robô no Supabase Auth (signup normal) com senha ALEATÓRIA gerada aqui. O trigger
#      de signup dá a ele profile e papel `customer` com is_approved=false: no app ele cai na tela
#      "Cadastro Pendente" e não enxerga nada. NUNCA aprove o robô na fila de aprovação.
#   4. Grava a senha como secret SAYERSYNC_ROBO_SENHA do Environment, direto pelo stdin do `gh` —
#      ela nunca aparece na tela, no chat nem em arquivo.
#   5. Imprime o UUID do robô (não é segredo): mande-o para a sessão, que cria as policies do robô
#      (escrita só em releases/sayersync/) e as aplica.
# Depois: confirme o e-mail do robô (link que chega no seu e-mail), se o projeto exigir confirmação.
#   Atenção: clicar no link de confirmação LOGA o navegador como o robô (tela "Cadastro Pendente").
#   Clique em Sair e entre de novo com a sua conta.
#
# Para TROCAR a senha (rotação/vazamento): reset de senha pelo e-mail do robô e grave a nova com
#   gh secret set SAYERSYNC_ROBO_SENHA --env sayersync-release
# Para CORTAR o robô na hora: a sessão remove as policies dele (o UUID deixa de poder escrever).
set -euo pipefail

EMAIL="${1:-}"
ENV_NOME="sayersync-release"
SUPA_URL="https://fzvklzpomgnyikkfkzai.supabase.co"
RAIZ="$(cd "$(dirname "$0")/../.." && pwd)"

die() { echo "ERRO: $*" >&2; exit 1; }
[[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "uso: $0 <email-do-robo>"
for c in gh curl python3 openssl; do command -v "$c" >/dev/null || die "$c ausente"; done
gh auth status >/dev/null 2>&1 || die "gh não autenticado (gh auth login)"

REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
EU_ID="$(gh api user --jq .id)"
EU_LOGIN="$(gh api user --jq .login)"
ANON="$(sed -n 's/^VITE_SUPABASE_PUBLISHABLE_KEY="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$RAIZ/.env" | head -1)"
[[ -n "$ANON" ]] || die "não achei VITE_SUPABASE_PUBLISHABLE_KEY no .env"

echo "→ 1/5 Environment ${ENV_NOME} em ${REPO} (aprovador: ${EU_LOGIN}; só main)"
printf '{"reviewers":[{"type":"User","id":%s}],"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' "$EU_ID" \
  | gh api -X PUT "repos/${REPO}/environments/${ENV_NOME}" --input - >/dev/null
if ! gh api "repos/${REPO}/environments/${ENV_NOME}/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main; then
  gh api -X POST "repos/${REPO}/environments/${ENV_NOME}/deployment-branch-policies" -f name=main -f type=branch >/dev/null
fi

echo "→ 2/5 Variáveis do Environment"
gh variable set SAYERSYNC_SUPABASE_ANON --env "$ENV_NOME" --body "$ANON" >/dev/null
gh variable set SAYERSYNC_ROBO_EMAIL --env "$ENV_NOME" --body "$EMAIL" >/dev/null

echo "→ 3/5 Usuário-robô no Supabase Auth (${EMAIL})"
SENHA="$(openssl rand -base64 48 | tr -d '/+=\n' | cut -c1-48)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
SAYERSYNC_EMAIL="$EMAIL" SAYERSYNC_SENHA="$SENHA" python3 -I -c \
  'import json,os; print(json.dumps({"email":os.environ["SAYERSYNC_EMAIL"],"password":os.environ["SAYERSYNC_SENHA"]}))' > "$TMP/corpo.json"
CODE="$(curl -sS --max-time 30 -o "$TMP/resp.json" -w '%{http_code}' -X POST "${SUPA_URL}/auth/v1/signup" \
  -H "apikey: ${ANON}" -H "content-type: application/json" --data-binary "@$TMP/corpo.json")"
rm -f "$TMP/corpo.json"
UUID="$(python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1]))
u=d.get("user") if isinstance(d.get("user"),dict) else d
print(u.get("id","") if isinstance(u,dict) else "")' "$TMP/resp.json" 2>/dev/null || true)"
if [[ "$CODE" != "200" || -z "$UUID" ]]; then
  MSG="$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("msg") or d.get("message") or d.get("error_description") or d.get("error") or "")' "$TMP/resp.json" 2>/dev/null || true)"
  die "signup falhou (HTTP ${CODE}): ${MSG} — se o robô já existe, use o reset de senha (ver cabeçalho)"
fi

echo "→ 4/5 Senha → secret SAYERSYNC_ROBO_SENHA (pelo stdin; não é exibida)"
printf '%s' "$SENHA" | gh secret set SAYERSYNC_ROBO_SENHA --env "$ENV_NOME"
SENHA=""

echo "→ 5/5 Pronto."
echo
echo "UUID do robô (não é segredo — mande para a sessão): ${UUID}"
echo
echo "Falta: (a) confirmar o e-mail do robô, se chegar um link em ${EMAIL};"
echo "       (b) a sessão criar e aplicar as policies do robô para esse UUID."
