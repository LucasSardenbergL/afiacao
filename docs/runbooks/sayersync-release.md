# Release do conector SayerSync — publicar sem subir arquivo à mão

> Publicar no bucket `releases` = **executar código no PC da loja** (o conector se auto-atualiza
> 1×/dia, como LocalSystem). Por isso a publicação tem gatilho explícito do founder e aprovação
> dele, e nunca acontece num merge. Desenho e revisão: [sayersync-publicador-release.md](../historico/sayersync-publicador-release.md).

## Publicar uma versão (o caminho normal)

1. **Suba o `connector/sayersync/VERSION` por PR** junto com a mudança do conector (ou num PR só
   dele). Só vale o **próximo passo** da versão no ar: `X.Y.Z+1`, `X.Y+1.0` ou `X+1.0.0`.
   O PR roda o workflow `sayersync-release` como dry-run (testes Go, build reproduzível, smoke da
   versão embutida, conferência contra o Storage) — a decisão aparece no resumo do run.
2. Depois do merge: **GitHub → Actions → `sayersync-release` → Run workflow** (branch `main`).
   - Desmarcado = **dry-run**: compila, testa e diz o que faria (`PUBLICAR`, `RETOMAR`,
     `JA_PUBLICADO` ou o erro). Não escreve nada.
   - Marcado **"Publicar no Storage?"** = o job `build` roda e o job `publicar` **espera a sua
     aprovação** no Environment `sayersync-release`. Confira no resumo do build a versão, o sha256
     e a fonte (commit) e aprove.
3. O job `publicar` (com os bytes EXATOS do build):
   login do robô → refaz a decisão → sobe `sayersync-<versao>.exe` sem sobrescrever → baixa o
   servido e confere o sha256 → **só então** grava o `manifest.json` → relê pela rota pública.
   Fim esperado: `ESTADO=PUBLICADO` (ou `GRAVADO_PROPAGACAO_PENDENTE`: gravou, mas a rota pública
   ainda não mostrou — reconfira em minutos com o `curl` abaixo).
4. As lojas pegam a versão na próxima checagem diária.

Conferir o que está no ar:

```bash
curl -s https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/manifest.json
```

Rodar a publicação de novo é seguro: se caiu entre os uploads, retoma (`RETOMAR`); se já foi,
termina em `JA_PUBLICADO`.

## Sessões do Claude

- Podem: mudar código e `VERSION` por PR, disparar o **dry-run**, ler o resultado.
- **Não** aprovam o Environment `sayersync-release` nem disparam publicação sem o founder pedir —
  as sessões usam o `gh` do founder, então a aprovação só protege se a sessão nunca a der.
- Nunca seguram a senha do robô (ela só existe como secret do Environment).

## Rollback

- **Republicar o manifest antigo NÃO desfaz nada**: o conector recusa downgrade. Serve só para
  parar a distribuição para lojas que ainda não atualizaram.
- **Versão que quebra no boot**: o próprio conector volta para o `.prev` e põe a versão em
  quarentena (recovery externo do SCM). Nada a fazer além de publicar a correção.
- **Versão que roda mas com bug**: reverta o código por PR, suba o `VERSION` (próximo passo) e
  publique. "Voltar" é sempre uma versão **nova** com o código antigo.

## Configuração (uma vez — founder)

```bash
cd <worktree ou clone do afiacao>
bash connector/sayersync/configurar-publicador.sh voce+sayersync-robo@gmail.com
```

Cria o Environment (você como aprovador, só `main`), as variáveis, o usuário-robô e grava a senha
dele como secret sem exibi-la. Imprime o **UUID do robô**: mande para a sessão, que cria as policies
do robô (escrita só em `releases/sayersync/`, `.exe` sem sobrescrita, UPDATE só no manifest).
Confirme o e-mail do robô se chegar link.

- **Trocar a senha** (rotina ou vazamento): reset pelo e-mail do robô e
  `gh secret set SAYERSYNC_ROBO_SENHA --env sayersync-release`.
- **Cortar o robô na hora**: `ALTER POLICY` das 3 `releases_*_publicador` para `false` (ou DROP), pelo
  envelope `db:aplicar` (a sessão faz). Origem: `db/2026-12-04-releases-publicador-robo.sql`.
- O robô é um usuário de Auth com profile e papel `customer` criados pelo trigger de signup, mas
  **`is_approved=false`**: no app ele não enxerga nada. **Nunca o aprove** na fila de aprovação. O link
  de confirmação do e-mail loga o navegador como o robô (tela "Cadastro Pendente"); clique em Sair e
  entre com a sua conta. Não confundir com os aliases fiscais
  `@placeholder.local` nem apagar: sem ele, o workflow falha no login (e não publica nada).

## Caminho manual de exceção

A aba **Tintométrico → Integração → Releases do conector** (master) continua funcionando com as
mesmas regras de nome: rode `connector/sayersync/release.sh` e arraste o `.exe`. Use só se o
workflow estiver fora — dois publicadores ao mesmo tempo disputam o manifest.

## Limite conhecido

O conector confere o sha256 que o próprio manifest traz, e a url fica presa ao bucket. Quem
conseguir criar um `.exe` novo no bucket (master do app ou o robô) ainda decide o que roda na
loja. A defesa completa é o conector conferir uma **assinatura** do manifest — fase 3, não feita.
