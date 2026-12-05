#!/usr/bin/env bash
# test-destructive-bash-guard.sh — TDD do hook .claude/hooks/destructive-bash-guard.sh
#
# Regra: comando irreversível (git reset --hard, clean -f, push --force, branch -D, checkout -f,
# stash drop/clear, rm -r -f fora de /tmp) → deny. CONFIRM_DESTRUCTIVE=1 no início, comando seguro,
# dry-run, ou menção/leitura pura → allow. Cobre as variações do Codex review 2026-06-24.
#
# Uso: bash scripts/test-destructive-bash-guard.sh   (exit 0 = verde)
# shellcheck disable=SC2016  # os comandos testados são strings literais passadas ao hook; $VAR/til NÃO devem expandir
set -u

here="$(cd "$(dirname "$0")" && pwd)"
HOOK="$here/../.claude/hooks/destructive-bash-guard.sh"
command -v jq >/dev/null 2>&1 || { echo "SKIP — jq ausente"; exit 0; }

run() { # <command> → stdout do hook
  local enc
  # jq (não python3): o script já exige jq acima — uma dependência a menos no runner do CI.
  enc="$(printf '%s' "$1" | jq -Rs .)"
  printf '{"tool_name":"Bash","tool_input":{"command":%s}}' "$enc" | bash "$HOOK" 2>/dev/null
}
# Casa o CONTRATO, não o texto: sob hookEventName errado o host ignora a decisão e o comando
# destrutivo ROda — o "deny" ficaria no stdout sem bloquear nada. (mutation-check 2026-08-20)
is_deny() { jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"
  and .hookSpecificOutput.permissionDecision == "deny"
  and ((.hookSpecificOutput.permissionDecisionReason // "") | test("CONFIRM_DESTRUCTIVE"))' \
  >/dev/null 2>&1; }
fail=0
d() { if run "$1" | is_deny; then echo "  ok    deny  | $1"; else echo "  FAIL  want deny  | $1"; fail=1; fi; }
a() { if run "$1" | is_deny; then echo "  FAIL  want allow | $1"; fail=1; else echo "  ok    allow | $1"; fi; }

echo "── destrutivo → deny (inclui variantes do Codex) ──"
d 'git reset --hard'
d 'git reset --hard HEAD~3'
d 'git reset -q --hard'
d 'git -C /tmp/outro/repo reset --hard'
d 'git --git-dir=.git --work-tree=. reset --hard'
d 'git -c advice.detachedHead=false checkout -f'
d 'git clean -fd'
d 'git clean -d -f'
d 'git clean --force -d'
d 'git push --force'
d 'git push origin main -f'
d 'git push origin +main'
d 'git push -uf origin main'
d 'git branch -D feature/x'
d 'git branch --delete --force feature/x'
d 'git checkout -f'
d 'git checkout --force main'
d 'git stash drop'
d 'git stash --quiet drop stash@{0}'
d 'git stash clear'
d 'rm -rf /'
d 'rm -rf ~'
d 'rm -rf ~/Documentos'
d 'rm -rf $HOME'
d 'rm -rf $HOME/Projetos'
d 'rm -rf .'
d 'rm -rf ../..'
d 'rm -Rf *'
d 'rm -rf /tmp/foo .'
d 'echo iniciando && git reset --hard'
d 'echo CONFIRM_DESTRUCTIVE=1 && git reset --hard'
d 'cd /tmp && git clean -fdx'
# squash sobre a main NOVA reverte o que ela ganhou (incidente #4474 apagou o #4473)
d 'git reset --soft origin/main'
d 'git fetch -q origin main && git reset -q --soft origin/main && git add -A'
d 'git reset --soft upstream/main'
d 'git reset --soft @{u}'
d 'git -C /tmp/x reset --soft origin/feature-y'

echo "── seguro / dry-run / leitura → allow ──"
a 'git status'
a 'git reset --soft HEAD~1'
a 'git reset HEAD arquivo.ts'
a 'git reset --soft $(git merge-base HEAD origin/main)'
a 'git reset --soft "$(git merge-base HEAD origin/main)"'
a 'git reset --soft c3b3730a4'
a 'git reset origin/main -- arquivo.ts'
a 'git log origin/main && git reset --soft HEAD~2'
a 'git push'
a 'git push origin main'
a 'git push --force-with-lease'
a 'git checkout main'
a 'git checkout -b nova-branch'
a 'git branch -d ja-mergeada'
a 'git clean -n'
a 'git clean -fdn'
a 'git stash'
a 'git stash pop'
a 'rm -rf /tmp/ecc-analysis'
a 'rm -rf /tmp/foo /private/var/folders/x'
a 'rm -rf node_modules'
a 'rm -rf dist .next'
a 'rm -rf "$TMPVAR"'
a 'rm -rf /Users/lucas/Projetos/afiacao/dist'
a 'rm arquivo.txt'
a 'rm -r dir-sem-force'
a 'mygit reset --hard'
a 'grep "rm -rf" Makefile'
a 'rg "git reset --hard" . | head'
a 'grep -R "rm -rf" . | head'
a 'CONFIRM_DESTRUCTIVE=1 git reset --hard'

echo "── menção (string/heredoc) ≠ execução → allow ──"
a 'git commit -m "doc: git reset --hard e rm -rf no guard"'
a "$(printf 'git commit -F - <<EOF\nfecha git push --force, rm -rf e git reset --hard\nEOF\n')"

echo
if [ "$fail" -eq 0 ]; then echo "PASS — destructive-bash-guard"; else echo "FALHOU ($fail)"; fi
exit "$fail"
