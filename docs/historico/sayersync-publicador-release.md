# Publicador de release do SayerSync pelo app (2026-10-11)

**Entrega:** bucket `releases` (`db/2026-10-11-bucket-releases-sayersync.sql`, aplicado via `db:aplicar`,
recibos #343 e #347) + aba master-only **Releases do conector** em Tintométrico → Integração
(`src/components/tint/PublicadorReleaseSayersync.tsx`, lógica em `src/lib/tint/release-sayersync.ts`).
Motivo: o auto-update do conector nunca foi ativado — o bucket não existia e o founder não tem painel
do Supabase (Lovable Cloud). Opção B (CI + edge) descartada: o conector muda poucas vezes por mês.

**Desenho:** leitura pública (rota `/object/public` não passa por RLS); INSERT/UPDATE/SELECT só master
em `storage.objects`; sem DELETE (binário publicado é imutável). A tela sobe o `.exe` com
`upsert=false` e SÓ DEPOIS grava o manifest (`upsert=true`, `cacheControl 60`), relendo-o para
conferir. Se o `.exe` já está no ar com o MESMO sha256, retoma (publicação que caiu entre os passos);
com sha diferente, recusa.

## Lições (medidas na prova `db/test-bucket-releases.sh`)

- **Upsert num nome existente não testa a policy de INSERT.** `INSERT … ON CONFLICT DO UPDATE` que
  colide cai no ramo UPDATE e é julgado pelas policies de UPDATE/SELECT. A 1ª versão da prova só
  fazia upsert do manifest — a sabotagem "INSERT aberto a todos" ficou VERDE. Corrigido com um
  INSERT de `.exe` NOVO por papel. É o caminho perigoso de verdade (publicar binário malicioso).
- **SELECT e UPDATE master-only são redundantes entre si na escrita:** UPDATE sob RLS só enxerga a
  linha que a SELECT mostra. Abrir só uma das duas fica verde; a sabotagem do ramo UPDATE tem de
  abrir as duas.
- **Sabotagem que quebra o texto que a postcondição procura prova a POSTCONDIÇÃO, não a RLS.**
  Trocar `'master'` por `'employee'` deixava vermelho pela postcondição (`LIKE '%has_role%master%'`).
  `… OR true` preserva o texto e abre a policy — aí o vermelho vem dos asserts.
- **Storage responde objeto ausente com HTTP 400 + `{"statusCode":"404"}`** (não 404). Bucket
  ausente também é 400, com `"Bucket not found"` — a tela só trata o 1º como "nenhum publicado".
- **Falha ao BUSCAR o manifest conta para o crash-loop guard** do conector (`update.go`
  `CheckAndApplyUpdate`): `update_manifest_url` só entra no `config.json` depois do manifest no ar.

## Fase 1 do publicador automático — endurecer antes de automatizar (2026-12-04)

Revisão Fable + Codex do desenho "publicar pelo GitHub Actions" achou furos que já existiam com a
aba manual, e que uma credencial no CI só tornaria mais baratos:

- **`update.go` aceitava qualquer `url` no manifest** (sem https, sem host, seguindo redirect):
  qualquer conta master apontava a loja para um servidor próprio, com sha próprio, e o binário
  rodava como LocalSystem. Agora a url tem de ser `<pasta do manifest configurado>/sayersync-<X.Y.Z>.exe`
  e redirect para outra origem é recusado (`urlBinarioEsperada`, `clienteSemRedirectExterno`).
- **O "crash-loop guard" rebaixava conector saudável**: 3 falhas de download/sha (nada instalado)
  restauravam o `.prev` — com a loja em 0.3.0 e `.prev` 0.2.6, um manifest 0.3.1 ruim a descia para
  0.2.6. Virou backoff puro; o único resgate é exe AUSENTE com `.prev` válido.
- **Semver tinha 3 contratos** (Go aceitava `v` e sufixo; TS e release.sh, estritos). Unificado no estrito.
- **Master sobrescrevia `.exe` pelo banco** (a imutabilidade era só da tela). `db/2026-12-04-releases-escrita-estreita.sql`
  (ALTER POLICY, nada dropado): INSERT só `sayersync/manifest.json` e `sayersync/sayersync-X.Y.Z.exe`;
  UPDATE só o manifest, em USING **e** WITH CHECK. Prova: `db/test-releases-escrita-estreita.sh`.

Lições:
- **UPDATE estreito precisa das duas pontas.** Abrir só o USING para `.exe` fica verde (o WITH CHECK
  barra a linha nova); abrir só o WITH CHECK é pego pelo rename do manifest para nome de `.exe`.
- **Exigir que o vermelho da sabotagem venha de um assert (`FALHA …`)**, não da postcondição: o laço
  da prova agora reprova sabotagem que fica vermelha por outro motivo.
- O harness PG17 usa `storage.objects` simplificada (coluna `conteudo`), não a Storage API real — o
  caminho real se confere na próxima publicação.

## Fase 2 — workflow `sayersync-release` (2026-12-04)

`workflow_dispatch` só da main, sem input de ref/versão (vem de `connector/sayersync/VERSION`); job
`build` sem segredo (roda também em PR: `go test`, `publicar_test.sh`, build 2× em caminhos/caches
distintos com sha igual, smoke `version` com o mesmo `release.sh` alvo linux, dry-run contra o
Storage); job `publicar` no Environment `sayersync-release` (aprovação do founder, só main) com o
artefato do build e a senha do usuário-robô. `publicar.sh` monta o manifest, refaz a decisão depois
da aprovação e só aceita o PRÓXIMO passo de versão. Runbook: `docs/runbooks/sayersync-release.md`.

Lições:
- **`info` dentro de `$(funcao | sed …)` some**: a função roda em subshell e o stdout vira dado.
  O 1º dry-run contra a prod não mostrou a versão servida — virou variável global + chamada direta.
- **Sabotagem verde por camada inalcançada**: tirar o `x-upsert:false` do `.exe` ficou VERDE porque a
  decisão anterior já barrava o exe divergente. Só um cenário de CORRIDA (exe aparece entre a
  checagem e o upload, policy aberta no mock) exercita essa camada.
- O CI não rodava `go test` do conector em lugar nenhum; o build do workflow em PR passa a rodar.

## Fase 2b — policies do usuário-robô (2026-12-04)

O founder rodou `configurar-publicador.sh` (Environment, variáveis, robô, secret). Robô conferido por
psql-ro: 0 linhas em `user_roles`/`profiles`/`commercial_roles`. Migration
`db/2026-12-04-releases-publicador-robo.sql`: `releases_{select,insert,update}_publicador`
amarradas ao UUID (`auth.uid() = …`), com o mesmo contrato de nome do master; UPDATE só no manifest,
SELECT só em `sayersync/%`, sem DELETE. Prova: `db/test-releases-publicador-robo.sh`, com 5
sabotagens; a `uid-livre` prova que quem barra é o UUID, não a falta de papel.

**Incidente: o #4474 apagou o #4473 da main 16 min depois do merge.** O commit dele tinha como pai o
#4473, mas a árvore era a de antes, e o squash removeu o workflow, os scripts e o runbook sem nenhum
conflito. Só apareceu porque o PR seguinte (as policies) não achou o runbook. Restaurado byte a byte
do `81c62774e`, depois de conferir que, nesses 10 arquivos, o #4474 só tinha devolvido o estado
pré-#4473. Lição: um PR nosso mergeado não prova que o artefato ainda está na main. Antes de seguir
sobre ele, confira o arquivo com `git ls-files`/`git grep` em `origin/main` (CLAUDE.md §Multi-sessão).

## Fase 3 — manifest assinado (Ed25519), conector 0.3.2 (2026-12-05)

**Por quê:** até a fase 2, quem gravasse no bucket (qualquer master, ou quem roubasse a senha do
robô) trocava `.exe` + `sha256` juntos, e a loja instalava o binário como LocalSystem. Agora o
conector só instala manifest com `sig` válida de uma das duas chaves cujas PÚBLICAS vêm embutidas
(`connector/sayersync/assinatura/chaves.go`). A chave do CI fica como secret do Environment, visível
só no passo **Assinar**. A de recuperação fica offline, com o founder. Escolhas do founder:
"CI + recuperação offline" e "aba como exceção, só com manifest assinado".

**Desenho:** a assinatura cobre uma mensagem canônica com separação de domínio
(`sayersync-manifest-v1\n<version>\n<sha256>\n<url>\n`), não os bytes do JSON. A conferência
acontece antes do download (um contador prova zero GETs do `.exe` na recusa). As chaves foram geradas
pelo founder (`gerar-chaves-assinatura.sh`), e nenhuma sessão viu as privadas. Mesma verificação em
três lugares: no conector, no `publicar.sh`/assinador e na aba (WebCrypto). Um vetor fixo gerado pelo
Go confere em TS, e um vitest exige que a lista da aba seja igual à do `chaves.go`.

## Lições (revisão Codex da 1ª versão)

- **A semente estava no ambiente de todo o `publicar.sh`**, que também processa texto vindo do
  bucket. A assinatura passou para um passo próprio, que assina só o dist exato do build (conjunto de
  arquivos, versão, sha e url conferidos). O script só confere, e o teste roda sem a chave
  (`env -u`).
- **`${{ steps.*.outputs.* }}` dentro de `run:` vira código do shell.** O `estado` do dry-run vinha
  de uma linha do log, e o log tem texto do bucket. Agora o estado sai de uma lista fixa, os valores
  chegam por `env:` e campos servidos só são impressos depois de validados por regex. O teste
  injeta `::error::` no sha servido e exige que nada disso apareça no log.
- **O `encoding/json` do Go casa chaves sem diferenciar maiúsculas, e uma chave repetida vence a
  anterior.** O python do `publicar.sh` lê só as chaves exatas, então os dois poderiam olhar campos
  diferentes do mesmo arquivo. A ferramenta passou a ler por token: chaves exatas, sem repetição,
  nada depois do objeto.
- **O `base64.StdEncoding.Strict()` do Go ainda ignora CR/LF**, e uma mesma assinatura teria várias
  grafias. Assinatura e chaves agora exigem re-encode idêntico à entrada. O mesmo vale na aba.
- **`JA_PUBLICADO` olhava só o manifest.** Com o `.exe` apagado do bucket, o workflow dizia "nada a
  fazer". Agora ele exige o manifest assinado e o `.exe` servido com o sha certo.
- **Releitura que mostra a versão nova com outra assinatura não é propagação**: alguém gravou por
  cima, e isso agora é erro. Só o manifest anterior em cache continua sendo `PENDENTE`.
- **Gerador:** a falha do `gh secret list` era lida como "não existe", e a chave do CI virava secret
  antes de a de recuperação estar salva. Agora a falha é explícita, e a de recuperação é movida e
  conferida (pela pública) antes do `gh secret set`.
- Descartado: o risco de chave Ed25519 de ordem pequena. As duas públicas foram geradas pelo próprio
  founder, e a conferência da recuperação pela pública cobre esse ponto.
- **Limites que ficam** (runbook §Limite conhecido): a 0.3.1 instala a primeira atualização sem
  conferir; o rollback para a 0.3.1 volta ao estado sem trava; e uma rotação de chave deixa para trás
  a loja que estiver desligada.
