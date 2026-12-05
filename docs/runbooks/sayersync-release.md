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
   passo **Assinar** (o único que vê a chave do CI: assina só o dist exato do build, com a versão e o
   sha que o build calculou) → `publicar.sh` (não vê a chave): confere a assinatura → login do robô →
   refaz a decisão → sobe `sayersync-<versao>.exe` sem sobrescrever → baixa o servido e confere o
   sha256 → **só então** grava o `manifest.json` → relê pela rota pública e confere a assinatura.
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
- Nunca seguram a senha do robô nem as chaves de assinatura (secret do Environment / offline com o
  founder). As sessões só veem as chaves PÚBLICAS (`connector/sayersync/assinatura/chaves.go`).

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
dele como secret sem exibi-la. Depois, uma vez, as chaves de assinatura:

```bash
cd <worktree ou clone do afiacao>
bash connector/sayersync/gerar-chaves-assinatura.sh
```

Grava a chave do CI como secret, deixa a de recuperação em `~/sayersync-chave-recuperacao.txt` (guarde
no gerenciador de senhas e apague o arquivo) e imprime as duas PÚBLICAS para a sessão embutir. Imprime o **UUID do robô**: mande para a sessão, que cria as policies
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

## Assinatura do manifest (fase 3)

Desde a **0.3.2** o conector só instala manifest **assinado** (campo `sig`, Ed25519) por uma das duas
chaves cujas públicas estão embutidas nele (`connector/sayersync/assinatura/chaves.go`):

| chave | privada fica | assina |
|---|---|---|
| **CI** | secret `SAYERSYNC_ASSINATURA_CHAVE` do Environment `sayersync-release` | toda release pelo workflow |
| **recuperação** | offline, no seu gerenciador de senhas | caminho manual de exceção e troca da chave do CI |

Quem grava no bucket (master do app, robô) **não** faz loja nenhuma instalar nada sem uma delas. A 0.3.1
(que está nas lojas em 2026-12) ainda não confere — ela instala a 0.3.2, e daí em diante vale a trava.

- **Conferir um manifest** (o servido, ou um que você assinou):
  ```bash
  cd <worktree ou clone do afiacao>/connector/sayersync
  curl -s <url-do-manifest> > /tmp/m.json && go run ./cmd/assinar-manifest verificar /tmp/m.json
  ```
- **Chave do CI vazou ou se perdeu:** gere uma chave nova, ponha a pública no `chaves.go` no lugar da
  antiga (por PR), suba o `VERSION` e assine ESSA release com a chave de **recuperação** (caminho manual
  abaixo). As lojas instalam a versão nova e passam a confiar só na lista nova. Depois grave a privada
  nova no secret (`gh secret set SAYERSYNC_ASSINATURA_CHAVE --env sayersync-release < arquivo`).
- **Chave de recuperação se perdeu:** mesma coisa, assinando com a do CI pelo workflow normal. Perder
  AS DUAS = nenhuma loja instala versão nova; a única saída é reinstalar o conector à mão em cada loja.
- Lista de chaves vazia ou inválida não passa no CI (`TestChavesProducao_validas`) nem no `release.sh`.
  A aba tem a MESMA lista (`CHAVES_PUBLICAS_SAYERSYNC` em `src/lib/tint/release-sayersync.ts`) — um
  teste exige que as duas sejam iguais; trocar chave = mudar os dois no mesmo PR.

### Conferir a chave de recuperação (founder, uma vez — e de tempos em tempos)

A chave de recuperação só prova que existe quando é usada. Confira que a cópia do gerenciador de senhas
é a certa **sem** abrir o conteúdo na tela:

```bash
cd <worktree ou clone do afiacao>/connector/sayersync
pbpaste > /tmp/rec.txt && chmod 600 /tmp/rec.txt     # copie a nota do gerenciador antes
go run ./cmd/assinar-manifest chave-publica --chave-arquivo /tmp/rec.txt
rm -P /tmp/rec.txt
```

Tem de imprimir `P3zm+mfrSTbpd7ux4cVwN31fMawMYpsRDWCscg+bWwY=` (a `[1]` do `chaves.go`). Se imprimir
outra coisa, a cópia está errada: a recuperação **não existe** — trate como "chave de recuperação se
perdeu" acima, enquanto a do CI ainda funciona.

## Caminho manual de exceção

A aba **Tintométrico → Integração → Releases do conector** (master) segue como exceção, mas agora
pede o `.exe` **e** o `manifest.json` assinado. Use só se o workflow estiver fora — dois publicadores
ao mesmo tempo disputam o manifest.

```bash
cd <worktree ou clone do afiacao>/connector/sayersync
./release.sh                                   # gera dist/sayersync-X.Y.Z.exe + dist/manifest.json
go run ./cmd/assinar-manifest assinar --chave-arquivo <arquivo-com-a-chave-de-recuperação> dist/manifest.json
go run ./cmd/assinar-manifest verificar dist/manifest.json   # tem de dizer ASSINATURA_OK
```

Arraste os dois arquivos na aba. Ela confere que o manifest assinado é do MESMO `.exe` (versão, sha256,
url) antes de subir qualquer coisa. Apague o arquivo da chave depois (`rm -P`). ⚠️ O build local sai
com outro sha que o do CI (outro patch do Go) — não misture `.exe` de um com manifest do outro.

## Limite conhecido

Com a fase 3, decidir o que roda na loja exige uma das duas chaves de assinatura. O que sobra:

- Quem tem a chave do CI **e** consegue rodar o job `publicar` (aprovação sua no Environment) publica —
  por desenho.
- Quem grava no bucket ainda pode **parar** a distribuição (apagar/estragar o manifest): a loja fica na
  versão que tem, nunca instala nada não assinado.
- **Transição 0.3.1 → 0.3.2:** a 0.3.1 não confere assinatura. Até TODAS as lojas estarem na 0.3.2, quem
  grava no bucket ainda decide o que essas lojas instalam (a próxima atualização delas). Publique a
  0.3.2 logo e confira no app que cada loja reportou 0.3.2.
- **Rollback para a 0.3.1** (se a 0.3.2 quebrar no boot) devolve a loja ao estado SEM trava, até a
  próxima versão assinada.
- **Rotação de chave deixa para trás loja desligada:** quem não instalou a versão com a lista nova
  continua confiando só na lista velha. Se a chave velha foi descartada antes, essa loja só volta com
  reinstalação manual — mantenha a chave antiga válida até todas as lojas reportarem a versão nova.
