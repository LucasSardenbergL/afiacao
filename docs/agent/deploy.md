# Deploy no Lovable — 3 camadas manuais + o secret (referência operacional)

> O que NÃO acontece sozinho no merge. Lição durável carregada sob demanda. Runbook passo-a-passo completo: `docs/runbooks/lovable-supabase.md`. Banco/migration: `docs/agent/database.md`. Verificação: skill `lovable-deploy-verify`.

## Domínio canônico — `https://steu.lovable.app`

É **a** URL de produção: o que verificar depois de um Publish, o host do QA visual, e o destino de todo link que uma edge mande para o cliente. **`afiacao.lovable.app` está MORTO** — HTTP 404 `Project not found` (conferido 2026-07-18), assim como `preview--afiacao.lovable.app` e as variações por project-id. O nome do projeto no Lovable não é o nome do repo; não dá para adivinhar a URL a partir de "afiacao".

**Edge que linka o app não hardcoda host** — lê a env, com o canônico só como fallback:

```ts
const APP_URL = Deno.env.get("APP_URL") ?? "https://steu.lovable.app";
```

Padrão em `gerar-pedidos-diario`/`disparar-pedidos-aprovados`. O guard `src/__tests__/edge-app-url.test.ts` quebra o CI se alguma edge voltar a citar host nu ou o domínio morto (#1413: o CTA "Agendar Afiação" do `monthly-report` apontava para o 404 — e só era renderizado para o cliente COM ferramenta atrasada, o de maior intenção).

Como provar o que está **SERVIDO** nesse host (hash do index + grep nos chunks): skill `lovable-deploy-verify` — o método vive lá, não é duplicado aqui.

## O que BLOQUEIA o PR — leia o `ci.yml` INTEIRO, não os primeiros steps

O CI do `.github/workflows/ci.yml` tem **muito mais que os 5 gates óbvios**. Desde 2026-09-07 os steps
vivem em **4 jobs paralelos** (`typecheck` · `testes` · `edges-e-build` · `gates-e-falsificacao`), e
`validate` virou o **agregador** que os exige — é ele o único required check, então continua sendo
"o que bloqueia o PR", mas o vermelho agora aparece no job filho.

O censo abaixo é MANTIDO PELA MÁQUINA: `bun run gates:frescura` reprova se um gate do `ci.yml`
faltar aqui **e** se um nome daqui deixar de reprovar. A versão anterior desta lista era prosa
datada — congelou em "15 steps" de 2026-08-23 enquanto o CI crescia, e por dois meses foi a única
menção que `docs:indice`, `docs:links`, `bunpin:check`, `mutcheck:selftest` e `scripts:typecheck`
tinham no repo inteiro. Não edite o bloco à mão sem rodar o gate: ele confere os dois lados.

<!--gates:frescura inicio-->

**Gates do CI — reprovam o PR** (41): `authz:carimbo` · `authz:check` · `build` · `bunpin:check` · `canaria:bump` · `casts:stale` · `claude:size` · `docs:citacoes` · `docs:indice` · `docs:links` · `edges:sintaxe` · `edges:typecheck` · `evals:deploy-verify` · `evals:deploy-verify:falsificacao` · `exclusividade` · `gate:ambiente` · `gate:senha-bootstrap` · `gates:frescura` · `knip` · `lint` · `lint:shell` · `scripts:typecheck` · `sonda:autentica` · `sonda:bump` · `sonda:cron-prova` · `sonda:fingerprint` · `sonda:nova` · `test:edges` · `test:falsificacao:1` · `test:falsificacao:2` · `test:falsificacao:3` · `test:falsificacao:4` · `test:falsificacao:5` · `test:falsificacao:6` · `test:hooks` · `test:shard:1` · `test:shard:2` · `test:shard:3` · `test:shard:4` · `test:sonda-rollback` · `tsc`.

**Rodam no CI mas NÃO reprovam** (3, informativos por desenho): `mutcheck` · `mutcheck:escopo` · `mutcheck:selftest`.

**Hooks que NEGAM a chamada de ferramenta** (6, deny dentro de hookSpecificOutput com hookEventName): `destructive-bash-guard.sh` · `heavy-guard.sh` · `migration-collision-guard.sh` · `migration-immutability-guard.sh` · `pr-collision-guard.sh` (só o gatilho 3: gates rápidos reprovados no create do PR) · `push-gates-guard.sh`.

<!--gates:frescura fim-->

⚠️ **Deny fora desse envelope não nega nada — e agora reprova (`DENY-SEM-ENVELOPE`).** O `check-gstack.sh` ficou nesta lista de 2026-05-14 a 2026-09-27 sem negar uma chamada: emitia `{"permissionDecision":"deny"}` no topo do JSON, e o censo o contava por uma regex que casava o token em qualquer lugar do fonte. Medido com sonda no harness: no topo, ou sem o `hookEventName`, a chamada passa. Ele saiu (o gstack virou sensor de SessionStart, `vigia-gstack.sh`) → [gate-gstack-fail-open.md](../historico/gate-gstack-fail-open.md).

⚠️ **Hook ligado sem suíte que o EXECUTE também reprova (`HOOK-SEM-TESTE`).** O `check-gstack.sh` era ainda o único hook fora do `test:hooks`. O `gates:frescura` lê os DOIS laços do `test:hooks` no `package.json` e exige que alguma suíte deles cite o hook como caminho (`…/<hook>`) fora de comentário — rótulo de `echo` não conta; laço ilegível ou stripper perdido é rc=2. Ligou hook novo: crie a suíte `scripts/test-*.sh` e ponha o nome num laço ([detalhe](../historico/vigia-de-cobertura-parcial.md)).

⚠️ **A segunda lista não é decoração — até 2026-09-07 aqueles dois nomes estavam na PRIMEIRA.** O
job `mutation-check` está fora de `validate.needs` (job `mutation-check` no `ci.yml`) e abre Issue em vez de barrar,
desde o #2344; o censo mesmo assim os anunciava como "reprovam o PR". A causa é que `inventarioCI`
filtra `continue-on-error` no **step** e não enxerga a outra forma de ser informativo, que é o
**job inteiro** ficar fora do `needs`. Quem separa hoje é `jobsBloqueantes`
(`scripts/lib/exclusividade.ts`), pelo fecho transitivo do grafo — derivado, e não uma lista de
exceções que envelhece sozinha.

⚠️ **`bunx knip` É bloqueante** — export sem consumidor derruba PR. O `/health` roda o mesmo knip localmente, mas "também roda no /health" **não** significa "só roda no /health".

**A armadilha real (mordido 2026-08-23):** ler `sed -n '1,80p' ci.yml` de um arquivo de **424 linhas**, não achar o knip, e afirmar que ele não é gate. O arquivo tem ~30 linhas de comentário por step, então os 5 primeiros gates ocupam as primeiras 230 linhas e **os 10 restantes ficam fora de qualquer leitura truncada**. Custo: um PR vermelho e uma errata errada escrita em 3 documentos. Use `grep -n "^      - name:" .github/workflows/ci.yml` — cabe numa tela e não mente.

**Dois gates costumam pegar código novo, e são independentes:**

1. **`manifesto.gate.test.ts`** (dentro do `bun run test`) — todo arquivo de `src/` precisa de **1 dono declarado** em `src/lib/modulos/manifesto.ts` (`codigo`/`testes` do módulo). Arquivo novo sem entrada sai como `[orfao]`. Sobreposição de globs entre módulos e glob que não casa nada também são erro. `NAO_CLASSIFICADOS` é dívida datada e está VAZIO — não seja o primeiro a sujá-lo.
2. **`bunx knip`** — export sem consumidor. Núcleo de domínio novo, ainda sem UI, tende a bater aqui: os testes tornam as *funções* alcançáveis (o `vitest.config.ts` é entry no `knip.json`), mas **tipo/interface exportado que só o próprio arquivo usa fica órfão**. Correção certa é tirar o `export` do que é interno — reexportar quando a fase seguinte lhe der consumidor —, não engordar o `ignore` do `knip.json`.

⚠️ **CLASSE — artefato JSON versionado lido com cast lê o formato ALHEIO como o de hoje** ([base](../historico/exclusividade-media-outra-coisa.md), 2026-09-25). Assinatura: `JSON.parse(...) as <Tipo>` sobre arquivo COMMITADO que carrega `schemaVersion` — o campo gravado e nunca conferido vira TypeError (exit 2) no melhor caso e, no pior, veredito calculado sobre dado de outro formato. Leia por uma porta que confere a versão ANTES da forma e devolve RECUSA com código: `lerMatriz` (matriz do `exclusividade`, gate e motor), `avaliarCarimbo` (gate do carimbo de authz) e `lerCarimboAnterior` (o GRAVADOR do carimbo, [base](../historico/carimbo-gravador-rele-por-porta.md)). **Escritor que relê o próprio artefato aceita uma JANELA** — a versão de hoje e a imediatamente anterior (a migração do PR do bump) —, nunca "qualquer versão cuja forma bata": código desatualizado regravaria no formato velho, jogando fora o que não conhece. **E confere com a cópia AUTORITATIVA** (a origin/main, a que o CI lê, depois de um fetch): arquivo local ausente não zera o que ela guarda, local velho não regride o que a main já viu, e main sem o artefato é recusa. **A TRAVA que protege o artefato mora no CÓDIGO e no GATE, nunca no próprio arquivo** — o operador edita o arquivo, e num repo que auto-mergeia "fica no diff" não é revisão (`PROJETO_HASH_PROD`, 2026-10-05). Gates: o bloco "a CLASSE" de `scripts/exclusividade-gate.test.ts` (zero `as Matriz` em `scripts/`) e o de `scripts/authz-carimbo.test.ts` (zero `as Carimbo` nem anotação equivalente fora do gate; o núcleo com um `JSON.parse` só; todo leitor do carimbo passa por porta), ambos com sentinela contra cegueira. Re-varrido em 2026-10-01 (33 casamentos em `scripts/`, `db/`, `src/`, `supabase/functions/`): **zero afetado**.

## Merge na `main` ≠ produção — 3 deploys MANUAIS e independentes (+ a 4ª dependência)

1. **Migration** → colar o SQL no **SQL Editor do Lovable** → Run → validar com query de contagem. **Aplicada fora do envelope (SQL Editor/MCP)?** `bun run db:aplicar <migration.sql> --atestar` grava o recibo que o vigia do Publish lê — só depois de provar o efeito em sessão READ ONLY, no snapshot da transação que grava o recibo (sob a trava do envelope) e DE NOVO num snapshot fresco com o recibo ainda não commitado (divergiu = exit 4, sem recibo), com os bytes amarrados ao blob do commit, pela **definição** (função por assinatura exata + argumentos + corpo + atributos e dono; tabela/coluna/índice/policy/trigger idem; ACL final; nome com schema explícito). O que não normaliza no servidor read-only (VIEW, DO, DML, predicado de policy, CHECK, ADD COLUMN com DEFAULT) é `NAO_PROVAVEL` e exige `--pos <prova.sql>` commitado, com a linha `-- atesta-sha256: <sha da migration>`, que imprima `POSCONDICAO_OK`. Nunca declaração pura. **O vigia NÃO aplica migration sozinho (M3 fase 2 🔒):** a forma segura cobriu 0 dos 11 episódios medidos. O Lovable **NÃO** aplica migration de nome custom sozinho (falha SILENCIOSA: a feature compila e quebra em runtime). Detalhe + ritual + skill `lovable-db-operator`: `docs/agent/database.md`.
2. **Frontend** → **Publish automático = o VIGIA do Mac** (`dev.afiacao.lovable-vigia`, launchd a cada 60 s, `scripts/lovable-vigia.sh` + `scripts/lovable-publish.sh --decidir`; desenho, gates e PRs 1–5 em [lovable-publish-automatico.md](../historico/lovable-publish-automatico.md)): julga ar..main, retém por migration sem recibo do `db:aplicar`/edge sem ledger (`_shared/` vai ao ledger quando toda consumidora está no mapa de fingerprints — `sonda-fan-out.ts --prova-ledger`; fora do mapa, `liberar` humano), publica pelo MCP `deploy_project` e PROVA pelo ar. O workflow `lovable-publish.yml` segue sem efeito — ⚠️ **o secret `LOVABLE_API_KEY` não está configurado no repo** e o `schedule:` foi desligado em 2026-11-27 (só `push`/`workflow_dispatch`) (medido 2026-10-16: `gh secret list` sem ele; run `workflow_dispatch` 38888350365 termina com o notice "LOVABLE_API_KEY não configurado — Publish automático desligado"). Toda run agendada sai **`success` sem publicar** — o verde do workflow **não** é Publish; o #3106 ficou fora do ar até o clique manual. **Até o secret existir, vale o caminho manual abaixo** — e a prova é sempre o `__BUILD_SHA__` servido conter o merge, nunca o run. O desenho, para quando for ligado: workflow `lovable-publish.yml` (desde 2026-10-11) — cron de 15 min (na prática o GitHub espaça o schedule em horas: 22:47 → 00:54 → 05:18 → 10:00 UTC em 2026-10-15/16), porque merge do auto-merge não dispara `push` (API `POST /v1/projects/{id}/publish`, secret `LOVABLE_API_KEY`, plano Business), lógica em `scripts/lovable-publish.sh`. O marcador é o **SHA que o ar serve** (`__BUILD_SHA__`), não tag nem run verde. Se o intervalo ar..main tem `supabase/migrations/` ou `supabase/functions/`, o Publish fica **RETIDO** (Issue `lovable-publish-retido`): aplique as camadas e rode o workflow à mão com `liberar_sha` = SHA da main (libera só esse SHA). Resultado **AMBÍGUO** (503, deployment sem desfecho) abre `lovable-publish-ambiguo` e **trava** os runs seguintes até alguém conferir o ar e fechá-la. O gate é por diff: não prova que a migration foi aplicada, só que existe uma no caminho; e front novo chamando RPC SEM migration no intervalo passa. Sem o secret, o caminho manual abaixo segue valendo. Desenho e challenge Codex: [lovable-publish-automatico.md](../historico/lovable-publish-automatico.md).
   Caminho manual: **Publish** no editor do Lovable. `steu.lovable.app` serve o **build velho** até o Publish (lição 2026-05-31: mergear e achar que foi pro ar é o erro recorrente). **Desde 2026-09-29 a SESSÃO também publica, pelo MCP** (a pedido do founder, no fecho do #2627): `mcp__lovable__deploy_project` com o projeto `8f005805-000a-42b7-88a1-9683f785fab6` e `name: "steu"`. O `name` é o slug da URL publicada: fixe o canônico, porque outro valor muda o endereço de produção. Não é `send_message`, então não acorda o agente, e o bot não commitou nada depois. Antes, a ordem da casa: DDL aplicada (`deriva:corpo:prod` em exit 0) e `pendencias:deploy` em exit 0. O Lovable publica o commit em que o workspace está (`get_project` → `latest_commit_sha`), então confira que é a main. **Espere o commit ter 3 min na main antes de publicar** (o vigia já espera): antes disso o builder monta sem o histórico do git e o site sai sem carimbo (`__BUILD_SHA__=dev`) em 44% das vezes (42 de 95; depois, 0 de 34). A prova é a troca do bundle de entrada no HTML de `steu.lovable.app` (`/assets/index-*.js`), lido antes e depois do Publish, com espera limitada. Medido no 1º uso: `index-CQMs4SNa.js` → `index-D6F9cOzP.js`. Bytes provam disponibilidade, não adoção: o PWA só troca de build quando o cliente aceita a atualização.

   **Pós-merge, a sessão ESPERA o Publish sem polling (2026-11-25).** Com o vigia do Mac (`dev.afiacao.lovable-vigia`, [lovable-publish-automatico.md](../historico/lovable-publish-automatico.md)) publicando sozinho, a sessão que mergeou roda **uma** chamada Bash com `run_in_background: true` e é acordada quando ela termina — **nunca** CronCreate/ScheduleWakeup/`/loop`/polling manual (cada tick seria um turno de LLM):

   ```bash
   scripts/lovable-publish.sh --esperar <sha-do-merge-na-main>
   ```

   Loop em shell (sem LLM, sem chave): lê o carimbo servido a cada 45 s (`LP_ESPERAR_INTERVALO`) até o ar **conter** o SHA (ancestralidade — um Publish posterior também conta), prazo 30 min (`LP_ESPERAR_PRAZO`). Leia a **última linha**: `NO_AR=<servido>` (0) → seguir; `NADA_A_PUBLICAR=<servido>` (0) → o intervalo só tem docs/scripts/db, não haverá Publish; `RETIDO=migration:<arq>` / `RETIDO=edge:<arq>` (10) → **não é demora** — as linhas `ACAO=` acima dela dizem o comando exato (`bun run db:aplicar <arq>`, `--atestar` se já aplicada fora do envelope, ou as edges a deployar); com `--ate-o-ar` a espera NÃO encerra no RETIDO, segue até o ar: aplicar a camada (migration pelo `bun run db:aplicar`, que grava o recibo e invalida o cache de recibos do vigia, e o próximo tick libera sozinho; fora do envelope, `echo <sha-main> > ~/.local/state/afiacao/lovable-vigia/liberar`, que o vigia apaga quando o ar a ultrapassa; edge pelo MCP até o ledger dizer servida) e esperar de novo; `TIMEOUT` (30) → fila/Mac dormindo — conferir `vigia.log`; `TIMEOUT=vigia parado há N min` (30) → o `batimento` do vigia está velho: o launchd não está rodando o vigia (Mac dormindo, agente descarregado); `MECANICA=<motivo>` (6) → não medi (SHA do ramo em vez do squash = `FORA_DA_MAIN`). Carimbo `__BUILD_SHA__` ausente/inválido (Publish por fora de workspace sujo, 27/11) **não trava mais o vigia**: depois de 5 ticks ele julga do último ar medido (`ar-ultimo`), com o gate inteiro, e republica a main; um RETIDO que acaba com o ar na main sem o vigia liberar vira aviso + `divida-camadas` (só alerta). Passe o SHA do **merge** (`gh pr view <n> --json mergeCommit -q .mergeCommit.oid`), não o do ramo. Fora do Mac, o sensor `lovable-ar-atrasado.yml` (a cada 30 min, só mede) abre a Issue `lovable-ar-atrasado` quando o front publicável espera o ar há mais de 90 min, e a fecha quando o ar volta a estar em dia. `--help` lista tudo.
3. **Edge functions** → criadas/editadas pelo **chat do Lovable** (ele lê `supabase/functions/<nome>/index.ts` do repo e deploya **verbatim**), **NÃO** pela UI Cloud (que só mostra logs). **Desde 2026-09-08 quem cola é a SESSÃO, pelo MCP** — §Deploy de edge pela SESSÃO.
4. **Import entre pastas de função NÃO entra no bundle.** O deploy pelo Lovable sobe só `supabase/functions/<edge>/` + `_shared/`. `import … from "../outra-edge/x.ts"` compila, passa em Deno/typecheck/sintaxe/fingerprint (todos leem o repo inteiro) e o pacote até lista o arquivo com hash — e o deploy falha com `Module not found` (2026-10-19, `omie-nfe-webhook` v1.3, PR #3157). Módulo de dois writers mora em `_shared/`; o gate `edge-import-entre-funcoes-gate.test.ts` barra o resto.
5. **SECRET novo de edge** → **Edge Functions → Secrets**, e **antes** do deploy da edge. Não é camada de código — nenhuma das 3 acima o acusa — e falha do jeito mais caro: a edge fica **Active**, o cron fica **verde**, `cron.job_run_details` diz `succeeded`, e a função morre no 1º `Deno.env.get` devolvendo 500 sem fazer nada. Deployar antes do secret **arma** exatamente esse estado, e a verificação por sonda pode carimbar "no ar" uma edge que não faz nada. #2035 (`analytics-outbox-drain` ↔ `POSTHOG_INGEST_KEY`, lido por essa edge e por nenhuma outra) só não quebrou porque o secret já estava lá — **sorte, não processo**.

**Achar UMA camada pendente é SINTOMA — audite as TRÊS do MESMO PR.** As camadas deployam separado, mas o PR que as tocou é um só: migration não-aplicada é evidência de **PR não-deployado**, não de migration esquecida. E o caminho de detecção enviesa — um `/fecho` que varre migrations acha migrations; frontend e edge nem entram no campo de visão. Ao detectar qualquer pendência, classifique o diff por camada antes de fechar o caso:

```bash
git show --name-only --format="" <sha> | awk '/^supabase\/migrations/{m++} /^supabase\/functions/{e++} /^src\//{f++} END{print "mig="m+0" edge="e+0" front="f+0}'
# as 4 de uma vez (secret inclusive), da RAIZ do repo — fonte única do Passo 1 da lovable-deploy-verify:
git show --name-only --format="" <sha> | .claude/skills/lovable-deploy-verify/evals/classify.sh
```

Mordido 2026-08-14 (#1520 `9f7e8962`, FU4-F fase 3): o `/fecho` pegou `…130000_fecha_product_costs.sql` mergeada e não aplicada, aplicou, verificou — caso encerrado. O mesmo PR trazia **5 migrations + frontend (já publicado) + 2 edges nunca confirmadas**, e edge velha ali é money-path concreto, porque o front novo é que mudou o contrato: `generate-bundle-argument` imprime `p.margin.toFixed(2)`/`bundle.lieBundle.toFixed(2)` num payload que o hook publicado **parou de mandar** (→ **TypeError**, argumento de venda não gera); `generate-tactical-plan` ordena as recomendações por `lie_bundle DESC`, hoje NULL em toda linha, e DESC implica NULLS FIRST → **topBundle arbitrário, plano tático sobre ranking fabricado**. ⚠️ O risco é assimétrico: com as duas metades faltando elas se cancelam, então **aplicar só a camada que apareceu pode ser o que ARMA a quebra** — é a armadilha do `carteira-rebuild` (abaixo) vista pelo lado do PR, não da edge.

### O gate de ordem: "existe" ≠ "está na versão que a edge espera" (#2428)

`bun run pendencias:pacote` recusa a colagem da edge enquanto prod não tem as RPCs que ela chama. Até 2026-09-09 ele perguntava só se a função **existe** — e existência não distingue a versão. Medido: `criar_pedidos_com_itens` estava em prod na versão anterior à migration da leva (mergeada, não aplicada); a edge mandava o desconto apurado e a **RPC velha descartava o campo sem erro nenhum**. Sem 500, sem log, sem sintoma: o sync reporta sucesso e o ledger passa a atestar `CONFERE` sobre metade de uma entrega. É o modo de falha mais caro do #2285 — a versão silenciosa dele.

⚠️ **O conserto óbvio é o errado.** Reprovar "o corpo em prod diverge do repo" TRAVA TODO DEPLOY: apply manual diverge por DESENHO (§4 de `database.md`; ~210 objetos sem `CREATE` commitado). Medido nas 65 RPCs literais das 97 edges: **14 divergem, e 11 são deriva benigna** — um gate assim bloquearia 17/65 e seria contornado na 1ª semana.

O que BLOQUEIA é **evidência POSITIVA de regressão**: prod rodar um corpo que o **próprio repo commitou ANTES** do atual (`md5(prosrc)` × histórico das migrations da ref). Divergir é normal; regredir para uma versão commitada não é. Quatro estados — `EM_DIA` (libera) · `CORPO_ANTERIOR` (**bloqueia**) · `DERIVA` e `INDECIDIVEL` (declaram a não-cobertura e liberam). A unidade conferida é a **MIGRATION**, não a função: ela confere as irmãs do mesmo `BEGIN; … COMMIT;`, senão um dos três escritores acoplados escapa por ser chamado por outra edge.

Fica descoberto, de propósito: `DERIVA` não bloqueia — uma edição manual que também ignore o campo novo passa. **Fecha-se commitando a DDL**, não com mais gate. Narrativa completa, a medição e as três formas de o extrator FABRICAR o corpo esperado: [existe-nao-e-a-versao-que-a-edge-espera.md](../historico/existe-nao-e-a-versao-que-a-edge-espera.md).

## Edge — armadilhas

- **Deploy SÓ depois do merge** — o chat lê a `main`; deployar antes pega o código velho.
- **Deployar uma edge sobe o ARQUIVO INTEIRO da `main`, não só o seu diff** → o pré-flight é das dependências de banco de TODO o arquivo, inclusive código de PRs de TERCEIROS mergeados desde o último deploy dela. É a irmã da armadilha da migration silenciosa, vista do outro lado: não foi a migration que faltou aplicar — foi o **deploy do código que a exigia** que chegou depois e revelou a falta. Mordido 2026-07-17 (Fatia 2 do épico-drop): deployei `carteira-rebuild` verbatim (a MINHA mudança tinha as deps checadas: `identity_state` existia no schema) — mas o arquivo da main carregava junto o lease do #1333 (`claim_carteira_rebuild`/`finalizar_carteira_rebuild`), mergeado dias antes, cuja migration NUNCA fora aplicada. As duas metades faltando (edge do #1333 nunca deployada + migration nunca aplicada) se cancelavam; meu deploy correto trouxe só a metade-código → **rebuild 500 em produção por ~40min** (`claim: Could not find the function ... in the schema cache`), carteira congelada no snapshot do dia anterior (modo-falha seguro: o `claim` é o 1º passo, morre ANTES de escrever). **Pré-flight barato (roda em segundos, teria pego):** antes de dar o prompt de deploy de uma edge, cruze as RPCs que ela chama com o que existe em prod —
- ⚠️ **Fatia com edge NOVA + RPC nova: a migration vai PRIMEIRO — e `PGRST202` é a assinatura de que não foi** (medido 2026-09-05, #2176/pedido #2459). O Publish da edge é um clique independente e chega antes do apply manual; o aviso em prosa no corpo do PR **não** impediu. No intervalo, a edge chama uma função que o PostgREST não acha no schema cache e devolve **`PGRST202`** — se um sensor mostra esse código, o diagnóstico não é a lógica nem o dado externo, é **migration não colada**, sem abrir log. O fail-closed protege o BANCO (nada parcial, nada fabricado) e **não** protege o efeito externo: no #2459 o pedido seguiu ao fornecedor e o PO Omie nasceu 3,49% acima do que o portal cobrou. ⇒ o estado intermediário é **money-path**, não higiene: aplique a migration antes, e vigie o intervalo em vez de presumi-lo inócuo.
- ⚠️ **"Tocou `src/` ⇒ falta Publish" é FALSO — a camada de deploy se decide por ALCANCE, não por diretório** (medido 2026-09-05, no próprio #2176). O PR tocou `src/lib/reposicao/sayerlack-scraping-pedido.ts` e um handoff leu isso como Publish pendente; o arquivo é **espelho verbatim** da edge (Deno não importa de `src/`), existe para o vitest, e seu **único** importador é o próprio teste — sem barrel, sem import dinâmico ⇒ nenhum entry point o alcança e ele **nunca entra em bundle servido ao browser**. Hoje são **2** assim, ambos com 0 importadores de runtime: `sayerlack-scraping-pedido.ts` e `sayerlack-classificacao.ts`. ⇒ antes de pedir Publish por causa de um caminho em `src/`, meça quem importa (`grep -rE "from ['\"].*<base>['\"]" src` descontando testes); pedir o Publish que não era necessário gasta a única alavanca manual que o founder tem e ensina a ignorar o pedido seguinte.
  ```bash
  bun run preflight:rpcs <edge> [<edge>...]
  ```
  Ele segue o **fecho transitivo dos imports locais** (o mesmo grafo que dá o `fonte` da sonda de versão — pré-flight e sonda falam do MESMO conjunto de arquivos), lista cada RPC com `arquivo:linha`, e emite o SQL pronto para o `psql-ro`. **Exit `3` = a lista está INCOMPLETA** (há chamada cujo nome não é literal); `0` = completa. O `3` existe porque um `0` sobre uma lista que o extrator sabe estar furada é o falso verde que o pré-flight existe para matar.

  ⚠️ **O comando anterior deste runbook era um `grep` e ele MENTIA.** Era `grep -rhoE "\.rpc\('[a-z_]+'"` sobre o diretório da edge, com três cegueiras que produzem a mesma falha — uma lista curta que parece completa: (1) só casava **aspas simples**; (2) só varria o **diretório** da edge, e helpers de `_shared/` chamam RPC; (3) só via o nome **literal** colado no `.rpc(`. Medido em 2026-08-30: das **53** RPCs literais chamadas em `supabase/functions/`, ele enxergava **16**. A frase que este parágrafo substituiu dizia *"das 16 RPCs chamadas por edges, as 16 existem em prod"* — o denominador era 53, e o 16/16 tranquilizava sobre um terço do universo. Varredura das 95 edges com a ferramenta nova: **4** têm chamada por indireção (`calculate-scores`, `melhoria-triagem`, `fin-valor-cockpit`, `omie-analytics-sync`) — as 4 RPCs que estavam escondidas ali existem em prod (conferido), então a cegueira não tinha bomba armada hoje; o que ela tinha era um detector incapaz de dizer isso.

  Vale o mesmo raciocínio p/ tabela/coluna/view nova que o arquivo referencie — para essas o cruzamento segue manual.

  ⚠️ **Mas emitir a query não é rodá-la — e no #2285 ninguém rodou.** O `preflight:rpcs` entrega o SQL
  e confia no operador; é a mesma prosa executável do cabeçalho da migration, só que em SQL. Quem
  fecha o laço é **`bun run pendencias:pacote <edge>…`** (ou `pendencias:deploy --json | pendencias:pacote -`):
  ele RODA a sonda pelo `psql-ro`, julga fail-closed e **recusa emitir a colagem da edge** enquanto
  prod não tiver as RPCs — a colagem não é "marcada como pendente", ela **não é escrita**, porque um
  pacote que traz a colagem junto de um aviso entrega a tentação com a advertência. Exit **`3` =
  bloqueado**; o pacote sai em ARQUIVO (markdown), identificado por SHA da estrutura (mesma leva ⇒
  mesmo SHA), na ordem **DDL → edges → Publish**. Cada RPC ausente vem com a contagem da **família**
  (irmãs de mesmo prefixo), que separa duas ações opostas: família povoada ⇒ falta ESTA migration,
  aplique-a; família **vazia** ⇒ o domínio não está em prod ou o nome mudou ⇒ **diagnostique, não
  reaplique**. Cobre só RPC **literal**, só **função** e só **existência** — assinatura incompatível
  de RPC de mesmo nome passa (coluna/tabela/policy seguem manuais) — e não decide deploy: quem
  decide é o ledger. **As duas metades leem a `origin/main`**: a fatia da colagem E a descoberta das
  RPCs que a liberam. Ler as RPCs do disco enquanto a colagem saía da ref foi um bug real (2026-09-08,
  §6 do doc abaixo) — numa worktree atrasada o gate media o `index.ts` que ninguém vai deployar e
  liberava. Por isso `coletarDaEdge` exige a árvore como ARGUMENTO, sem default. Narrativa e falsificação:
  [`precondicao-de-banco-como-gate.md`](../historico/precondicao-de-banco-como-gate.md).
- **Proibir "melhorias"** — instrua o chat a deployar **verbatim** o arquivo do repo (o Lovable tende a reescrever a função).
- **Verificar por comportamento/bytes, não pela palavra do Lovable** — `503 LOAD_FUNCTION_ERROR` + zero `running` no log = a edge não BOOTA → fix é **redeploy**, não código (ver `docs/agent/sync.md`).
- **`config.toml` pode vir com `[functions.<x>]` DUPLICADO** (bug do bot do Lovable) → TOML inválido (`redefine an already defined table`) que **quebra o `supabase` CLI** no parse. Fix: apagar a 2ª entrada (se idêntica = no-op de comportamento) — pode reaparecer num "Changes" do bot. (#974)
- **Edge "fantasma" (deployada, mas sem invocador):** *deployada/gerenciada pelo Lovable* = commits `gpt-engineer-app[bot]` tocando `<x>/index.ts` (+ commit "Deployou edge function `<x>`"); *invocada* = `cron.job` + `net._http_response` (+ `pg_proc`/código/CI). Antes de apagar um `supabase/functions/<x>/` órfão do repo: prove os DOIS lados E **delete no Lovable PRIMEIRO** (senão o bot regenera o diretório no próximo deploy de scoring). (#974: `n` era clone byte-idêntico de `calculate-scores` — deployado, zero invocador.)
- **Deploy de edge pode REVERTER um fix mergeado (money-path!)** — o Lovable reconcilia com a cópia VELHA dele e **commita a reversão na `main`** como `Changes`, desfazendo o PR (mordido 2026-06-26: o fallback do `analyze-unified-order` #1077 voltou a `override`, `main` silenciosamente revertida; re-aplicado #1080; noutro deploy o bot apagou o comentário-aviso mas manteve o gate). É **evento que MUDA código**, não deploy puro — não está pronto até `main` E comportamento conferidos. **Pós-deploy, 2 camadas:** (1) **source** — `git fetch origin main` + grep o invariante-alvo (ex.: `&& !priceMap[productId]`); sumiu = deploy FALHO; (2) **comportamento** — grep é necessário mas **NÃO suficiente** (o bot pode deployar da cópia interna SEM refletir na `main`) → canária com fixture (ex.: Omie=999 vs local=123 → espera 123). O aviso anti-reversão **não pode morar no código** (o bot remove comentários) — mora aqui.
- **A reversão pode chegar em MINUTOS, sem deploy nenhum** (2026-08-08): o #1694 mergeou às 00:56:49Z e o `Changes` `942a69b8` reverteu às 00:59:24Z — **2min35s** — **1 dos 17** arquivos do PR (`@2`→`^2` em `carteira-positivacao-snapshot`). A conferência pós-merge tinha rodado e passado: caiu **dentro** da janela. Duas consequências: confira **defasado** (ou na sessão seguinte), e confira **todos** os arquivos do PR — amostra de um teria dado falso "sobreviveu". Ficou 2 meses na `main` até ser restaurado. → `docs/historico/ci-testes-edge-deno.md`
- **"Deploy verbatim" manual é frágil p/ edge money-path** (cópia-fonte mutável do Lovable pode vencer — Codex 2026-06-26). Mitigar: prompt "deploy from `main` at SHA `<sha>`; do NOT reconcile from your internal copy; abort+report if it differs"; idealmente CI que falha se o invariante some, ou deploy por SHA/Action.
- **Validar edge com `deno lint` é FALSO VERDE: quem barra o CI é o ESLint, e a SUPRESSÃO não é intercambiável.** Os dois lintam as edges, com regras diferentes: `bun lint` (= `eslint .`) cobre `supabase/functions/**` — de tudo que está sob `supabase/functions/`, o `ignores` do `eslint.config.js` exclui **só** `functions/mcp/**` (bundle auto-gerado) — e aplica `tseslint.configs.recommended`, onde **`no-explicit-any` é ERROR**. O `deno lint` tem a mesma regra, mas **cada linter só enxerga o SEU comentário**: `// deno-lint-ignore no-explicit-any` não diz nada ao ESLint, e `// eslint-disable-next-line @typescript-eslint/no-explicit-any` não diz nada ao deno lint. O repo exibe os dois lados da armadilha ao mesmo tempo (medido 2026-07-18): os **6 `any` pré-existentes** das edges têm supressão de ESLint e por isso figuram nos 198 problemas do `deno lint` **com o CI verde**; no #1432 eu fiz o inverso — suprimi só p/ deno, `deno lint` limpo, **CI vermelho com 4 erros**. Ou seja: nenhum dos dois linters, sozinho, prova o outro. **Regra: mexeu em edge, rode `bun lint` (o do CI) antes do push** — `deno lint`/`deno check`/`test:edges` são complemento, não substituto. (E o `bun lint` também não basta sozinho: o **vitest** é o terceiro caminho pelo qual uma edge reprova — bullet abaixo.) (Por que `deno lint` não entrou no CI: `docs/historico/ci-testes-edge-deno.md`.)
- **O `vitest` também reprova edge — por TESTE DE FORMA, que lê `supabase/functions/` como TEXTO.** É a terceira perna, e **nenhum dos três comandos "de edge" a enxerga**: `test:edges` roda a suíte Deno, `edges:typecheck` type-checa, `bun lint` linta — o guardrail mora em `src/`, dentro do `include` do vitest (`src/**/*.{test,spec}.{ts,tsx}`), e casa **regex contra o código-fonte da edge** via `readFileSync`. Não é caso de canto: medido 2026-08-18, **20 arquivos de teste** leem edge como texto, cobrindo **70 dos 95** diretórios de `supabase/functions/` (reproduza com `for f in $(grep -rl supabase/functions src --include='*.test.ts'); do grep -q readFileSync "$f" && echo "$f"; done`). ⇒ **mudança PURAMENTE sintática numa edge — extrair helper de resposta, reordenar, renomear — pode ficar vermelha sem nenhuma mudança de semântica.** Mordido no #1772 (sonda de versão nas 5 edges de escrita money-path): centralizar as respostas da `omie-cliente` num helper `jsonRes(body, status)` — necessário para o marcador `versao` ir em TODA resposta — transformou o `status: 409` que o `edge-money-path-invariants` exigia a ≤700 chars de `if (mappingError)` em `jsonRes(..., 409)`. Os três comandos de edge **exit 0** (`test:edges`; `edges:typecheck` baseline 136/0; `bun lint` zero ocorrências em `supabase/functions`) e o `validate` **vermelho** mesmo assim. Corrigido em `f765a71b`: o padrão passou a aceitar as duas grafias **sem afrouxar o poder discriminante** — o que reprova continua sendo um ramo do `mappingError` que não responde 409 (engolir o erro faz a UI anexar a ferramenta ao cliente ERRADO), e o `toBe(2)` segue exigindo os DOIS ramos. **O guardrail estava CERTO em reagir**: em refactor legítimo, **reescrever o teste junto — não deletar** (mesma regra da §Lovable abaixo). **Rede estrutural (2026-08-18):** não precisa lembrar da lista — ao editar arquivo sob `supabase/functions/`, o hook `.claude/hooks/edge-guardrail-nudge.sh` (PreToolUse Write/Edit/MultiEdit) responde **quem lê AQUELE arquivo**, com o `bunx vitest run` já montado só com os testes afetados. Motor: `scripts/edges-guardrails-afetados.ts` (também rodável à mão: `bun scripts/edges-guardrails-afetados.ts supabase/functions/<edge>/index.ts`). Ele só **avisa** — quem reprova segue sendo o CI. Histórico das três pernas: `docs/historico/ci-testes-edge-deno.md`.

### Deploy de edge pela SESSÃO (MCP) — o gesto deixou de ser do founder (2026-09-08)

O chip *"a edge X precisa de deploy no chat do Lovable"* renascia a cada sessão porque o único
braço capaz de colar era humano. Não é mais: o MCP oficial do Lovable está autenticado como o
founder nesta máquina, e `send_message` é o MESMO canal do chat — medido em 2026-09-07/08
(`docs/historico/piloto-deploy-mcp-lovable.md`).

O procedimento — e ele não é "mandar um recado":

```bash
PEND=$(mktemp -t pend)                                     # caminho ÚNICO — ver a nota abaixo
bun scripts/pendencias-deploy.ts --json > "$PEND"          # quem julga é o LEDGER, não o diff do PR
bun scripts/pendencias-pacote.ts - < "$PEND"               # gate de ordem: banco → edge e edge → edge (exit 4 = onda parcial)
```

⚠️ **O caminho é `mktemp`, não `/tmp/pend.json` — e isso não é preciosismo.** Este doc prescrevia o
nome FIXO, e com ~30 worktrees rodando o mesmo procedimento ele é um ímã de colisão: em 2026-09-08 o
arquivo foi sobrescrito por OUTRA sessão entre a escrita e a leitura desta (22.563 → 22.577 bytes,
`JSON Parse error: Unexpected EOF` no meio da análise). O modo de falha ruidoso é o sortudo; o caro é
o silencioso — o `pendencias-pacote.ts` lendo o veredito de uma leva que não é a sua, com a saída
inteira parecendo normal. `ausente ≠ zero` na dimensão **ARQUIVO COMPARTILHADO**.

**Antes do `send_message`: `list_messages` do projeto e os PRs abertos (2026-09-27, #2595).** O ledger
só enxerga um deploy depois da sonda, então ele não diz que outra sessão pediu a mesma edge minutos
antes. No caso medido, o `sync-reprocess` saiu duas vezes em 15 min. O deploy redundante não custa só
crédito: cada mensagem de deploy acorda o agente, e foi depois de uma delas que ele editou edges por
conta própria (a proibição no prompt e o sensor pós-envio são do #2596). Desde 27/09 o **Knowledge
do projeto** também carrega a regra, e vale para toda mensagem, inclusive as do chat: nenhuma edição
sem pedido explícito na mensagem atual, e erro de build em log só se reporta. Confira com
`get_project_knowledge`. O `set_project_knowledge` SUBSTITUI o conteúdo inteiro, então leia antes de
gravar.

O **Passo 2** do pacote vai **verbatim** para `mcp__lovable__send_message` (projeto `steu`,
`8f005805-000a-42b7-88a1-9683f785fab6`). O prompt carrega o `sha256` de cada arquivo do closure e
manda o agente **conferir antes de deployar** (#2362) — na `copilot-analyze` de 2026-09-08 os 9
hashes foram conferidos contra `36f4fab91` e reportados batendo, e o `deploy_edge_functions` veio
na tool call seguinte, sem edição entre as duas. Isso **estreita** a janela do "verbatim" que o
piloto deixou NÃO ATESTADA — não a fecha: o `sha256sum` mede o REPO no sandbox, não os bytes que
o runtime passou a servir, e essa última ponte segue sendo o `fonte` DECLARADO da sonda. Custo medido:
**0,9 crédito** para uma edge. O bot commita um merge `Lovable update` na `main` logo depois —
confira o `git diff --stat` dele (no caso medido: só `src/integrations/supabase/types.ts`, +10
linhas), porque é por esse mesmo caminho que o sync já reverteu fix mergeado.

⚠️ **O agente "conserta" o que ninguém pediu** (#2541, #2579 — duas vezes em dois dias): deploya certo e
DEPOIS edita OUTRAS edges pelo `build-errors.log`; o sync empurra "Changes" na `main`. A colagem já
proíbe (`blocoDeEscopo`: nenhum arquivo, erro de log só reportado, fecho `No files were edited.`) —
e **≥5 min após o envio** rode `bun scripts/lovable-sensor-edicao.ts --desde <ISO> <resposta>` (exit 1 =
editou → revert por PR com bump de `VERSAO`). O sensor É o `git log origin/main --author=gpt-engineer-app
--since=<envio>` (tolerados só os GERADOS da lista `ARQUIVOS_TOLERADOS_DO_BOT`: `types.ts` regenerado e a edge
`mcp/index.ts` que o `@lovable.dev/mcp-js` bundla de `src/lib/mcp/` — #3206), e os DOIS emissores mandam rodá-lo
(`INSTRUCAO_POS_ENVIO`: Passo 2 do pacote e stderr do `pendencias:prompt`). O `bun lint` dos arquivos
tocados já roda sozinho: o push do bot dispara o CI, e o vermelho abre a Issue `ci-main-red` (no #2541,
14 min depois do push). [Narrativa](../historico/agente-lovable-conserta-o-que-nao-pediram.md).
**O commit do bot nem sempre é "conserto"** (4× até 2026-11-17): ele traz só `+2 devDependencies @lovable.dev/vite-plugin-*`
em `package.json`/`bun.lock`, pendentes no sandbox — o agente diz que não commitou, a plataforma empurra. Enquanto
isso está na `main`, o `knip` reprova TODO branch novo (`Unused devDependencies (2)`): o revert é urgente, e `knip`
vermelho logo depois de um deploy tem essa causa antes de qualquer outra ([caso](../historico/scanner-lovable-rescan-lote5.md#deploy)).
**A colagem só sai do `montarPrompt`** (`pendencias:prompt <edge>` aceita qualquer edge pelo nome). A
skill de deploy ensinava 3 moldes à mão, sem escopo nem conferência, e o `[COLAGEM_SO_DO_GERADOR]` barra a volta deles.
**Quem reacorda o agente depois do fecho pode ser a PLATAFORMA** (medido em 2026-09-27 19:37Z).
Com erro no `build-errors.log`, o Lovable injeta *"Fix them … including the ones that predate your
changes. Don't ask first"* e insiste se ele só reporta. O Knowledge segurou, mas o turno custou 3,2
créditos (0,9–1,4 sem o empurrão), e o log passou a trazer a dívida de tipo de 9 edges, money-path
incluído. Toda mensagem ao agente é exposição: só mande o que o ledger pede. **Sem o bloco de escopo, o Knowledge NÃO segura** (2026-10-13): um "redeploy these 3 functions" escrito à mão (sem sha256 nem `blocoDeEscopo`) fez o agente concluir *"That system message overrides"*, editar 7 edges — 2 com mudança de comportamento — e deixar a `main` vermelha; revert no #3041, e o deploy em si tinha saído do commit humano, antes das edições. A defesa é a colagem do gerador, não o Knowledge ([narrativa](../historico/agente-lovable-conserta-o-que-nao-pediram.md#2026-10-13)).

**Desde 2026-12-04 quem cola, na maioria dos casos, é o VIGIA (M5 completo).** Quando o Publish fica RETIDO por
edge, o `scripts/lovable-vigia-edges.sh` faz este mesmo procedimento sozinho e loga `DEPLOY_EDGE …` no
`vigia.log`. Ele usa `mktemp`, o ledger em exit 1, o pacote em exit 0 com `--colagem` e o sha amarrado à main.
Antes do envio, exige `list_messages` sem pedido recente das mesmas edges e o agente ocioso. O envio é verbatim,
liberado pelo hook `lovable-vigia-gate.sh`, e o sensor pós-envio segura o Publish. **Antes de colar à mão,
confira `grep DEPLOY_EDGE ~/.local/state/afiacao/lovable-vigia/vigia.log`**: uma colagem duplicada é o #2595. O
vigia não deploya edge ⚫, onda parcial (exit 4), par já tentado nem leva com dúvida: nesses casos o RETIDO segue
avisando e a colagem é humana. Desenho e revisão: [lovable-publish-automatico.md §M5 completo](../historico/lovable-publish-automatico.md).

#### Ordem ENTRE edges: o pacote sai em ONDAS (#2469, 2026-09-14)

O gate acima é banco → edge. Entre duas edges, a ordem **só existe se estiver no artefato**
`supabase/functions/<B>/deploy-ordem.json`, junto da edge que ESPERA:

```json
{ "formato": "deploy-ordem/1",
  "depoisDe": [{ "edge": "sync-reprocess", "motivo": "na ordem inversa o reprocess velho reescreve os pedidos novos para bruto", "pr": 2469 }] }
```

- **A prosa do PR não é lida por máquina.** No #2469 o corpo exigia `sync-reprocess` → `omie-vendas-sync`
  e o pacote saiu com as duas numa mensagem. Medido em 400 PRs: 30 parágrafos com "≥2 edges + palavra
  de ordem", UMA declaração real. Ordem que importa vai no manifesto, no MESMO PR que muda as edges.
- **O pacote parte a leva.** B só ganha colagem com a predecessora **provada**: o par `(versao, fonte)`
  da REF observado no ledger, com a observação entre 10 min (a invocação velha em voo) e 6 h. Estar na
  mesma leva não prova nada. Exits: `0` integral · `3` nenhuma colagem · **`4` onda parcial** (cole só
  o Passo 2, prove, meça o ledger e rode o pacote de novo — entre ondas o `pendencias:deploy` sai 1, e
  está certo) · `2` mecânica (manifesto ilegível, ciclo).
- **A seção "Retidas" não tem colagem, de propósito.** Colar a retida à mão, ou juntar as edges numa
  mensagem, é reencenar o #2469. `pendencias:prompt` recusa (exit 3) a leva com manifesto: ele não faz ondas.
- **Exit `5` = RECUSADO: o mapa da ref não descreve a fonte da ref** (#2611). Os dois emissores
  (`pacote` e `prompt`) recalculam o fingerprint do fecho de cada edge instrumentada da leva **e das
  predecessoras** NA ÁRVORE DO SHA que vai deployar, e recusam se diverge do `sonda-fingerprints.ts`
  commitado. É o commit "Changes" do bot editando corpo sem regravar o mapa: a sonda serve o mapa
  ESTÁTICO, então o corpo do bot iria ao ar respondendo o par canônico e o ledger daria CONFERE.
  Remédio: edição não pedida → revert por PR (com bump); legítima → PR com `sonda:fingerprint -- --write`.
  Nunca "regravar o mapa para passar" sem ler o que o bot mudou. →
  [`mapa-incoerente-recusa-o-pacote.md`](../historico/mapa-incoerente-recusa-o-pacote.md)
- **Não há expiração automática.** Retirar uma exigência é PR com motivo — inércia por VERSAO liberaria
  o deploy INCOERENTE (parecer do Codex). Parecer, desenho e o que fica descoberto:
  [`ordem-entre-edges-da-mesma-leva.md`](../historico/ordem-entre-edges-da-mesma-leva.md).
- **Esquecer o manifesto fica vermelho no PR.** PR que muda o corpo de ≥2 edges (`contaComoCorpo`;
  `_shared/` fora, salvo `FATIAS_EM_SHARED`) ou toca um manifesto precisa de UMA linha crua no corpo:
  `Ordem entre edges: nenhuma` ou `Ordem entre edges: a → b` (pares separados por `;`). Par declarado
  tem de estar no manifesto de `b` no HEAD, e par que o manifesto GANHA no PR tem de estar declarado.
  Roda no workflow próprio `ordem-entre-edges.yml` (com `edited`/`ready_for_review`): editar o corpo
  reroda em segundos, sem push. Exits `0` · `1` achado · `2` mecânica. **Só segura o merge com o
  contexto `ordem-entre-edges` exigido na proteção da `main`** — ativação do founder; antes disso é aviso.
  [`ordem-entre-edges-declaracao-no-pr.md`](../historico/ordem-entre-edges-declaracao-no-pr.md).
- **A leva que NINGUÉM declarou recebe aviso, não gate.** Colagem com ≥2 edges e nenhum par
  determinado por manifesto → `⚠️ Ordem entre edges: NÃO DECLARADA` no pacote **e** no stderr,
  nomeando a onda; exit code NÃO muda. Determinada = TODO par da onda tem regra (meia-ordem não é
  ordem); regra com a outra ponta retida ou já no ar não conta. Por que aviso: o gate do corpo do PR
  pergunta **por PR**, e a leva vem do LEDGER — pode juntar PRs distintos; e com ZERO manifesto no
  repo, recusar seria recusar toda leva. **Risco por tabela/domínio fica FORA**: medido, a interseção
  das RPCs que `omie-vendas-sync` e `sync-reprocess` chamam é VAZIA, então avisar por "RPC
  compartilhada" ficaria calado no próprio #2469.
  [`onda-sem-ordem-declarada.md`](../historico/onda-sem-ordem-declarada.md).

**O que continua sendo do founder, e por quê:**

- **Publish** (Camada 2) e **migration** (Camada 3) — camadas independentes, e o resultado de uma
  não se estende às outras. `query_database` entra como `postgres`, com `BYPASSRLS` medido e sem
  rastro em `list_edits`: abrir escrita é decisão dele, em conversa própria.
- **A PROVA no ledger.** O deploy sai pelo MCP; a atestação exige `net.http_post` (escrita) ou o
  cron de sonda — e nem toda edge está na allowlist (`supabase/functions/_shared/sonda-cron-alvos.ts`).
  Enquanto o ledger não vê, `pendencias:deploy` segue acusando divergência, e está **certo**: "o
  Lovable disse Active" não é prova do bundle servido. Sonda anônima não substitui: em edge com
  `authorizeCronOrStaff`, `{"probe":true}` com a chave publicável devolve **401** (medido).

### Conferência de prod pela NUVEM — conector Lovable + transporte (2026-09-27)

A sessão da nuvem não tem `psql-ro` (a credencial é local e não sai do Mac — [database.md](database.md)
§1) nem rede até o Supabase (o proxy do container nega `*.supabase.co`, medido). Sem braço, todo
`/fecho` na nuvem terminava num chip "Conferir prod" que só uma sessão LOCAL rodava, e o Mac do
founder virava o gargalo. O braço que a nuvem PODE ter é o mesmo da sessão local: o MCP oficial do
Lovable (`https://mcp.lovable.dev`, OAuth), ligado como **conector do claude.ai**
(claude.ai/customize/connectors). Medido em 2026-09-27: o conector entrou na sessão EM CURSO,
logo depois do OAuth, e também caiu no meio dela. Sumiram as ferramentas? Peça a reconexão em UMA
linha. Nenhum segredo entra em repo, runner ou ambiente.

**Leitura por um canal de escrita: a trava é do SQL, e quem a atesta é o banco.** `query_database`
não tem modo leitura. O transporte (`scripts/lib/transporte-nuvem.ts`) emite UM texto: a 1ª linha é
`SET TRANSACTION READ ONLY; SET LOCAL statement_timeout = '30s';`, depois vem um `WITH … SELECT json`.
O lote é UMA transação implícita (piloto, Camada 3), então a trava cobre o SELECT. A resposta traz,
medidos pelo PRÓPRIO banco e amarrados num md5: `somente_leitura`, `teto`, `medido_em`, as `marcas`
(quantas vezes o SQL do transporte aparece no lote: tem de ser `1/1`) e o `sql_md5` do texto
executado (`current_query()`), do 1º caractere até a marca final. O MCP acrescenta um rastro de
~105 caracteres DEPOIS do SQL (medido), e esse rastro fica fora do hash. O `--dados-nuvem` recusa
(exit 2, marca `TRANSPORTE_*`) se qualquer um não bater, e entrega ao juízo as MESMAS linhas do
`psql -A -F '|' -t` (o `record_out` de cada tipo). Prova PG no núcleo do CI:
`db/test-transporte-nuvem.sh` (byte a byte, 18 asserts, 10 sabotagens).

**O que isso prova, e o que NÃO prova.** O md5 pega erro de TRANSCRIÇÃO (linha trocada, resposta
truncada), não forja: quem monta um payload à mão também sabe calcular md5. O hash e as marcas
DETECTAM escrita fora do texto emitido, mas não a impedem. Um statement enfiado ANTES da trava roda
e PERSISTE (passar a READ ONLY depois de escrever é permitido), e a leitura sai recusada (medido, T11).
Qual banco respondeu também não está no payload: a amarra é o `project_id` da chamada. Daí a regra:
**nunca monte, reconstrua nem calcule o payload**. Erro ou truncagem do `query_database` é mecânica.
Resposta grande que o harness gravou em arquivo vai direto para o `--dados-nuvem`, que aceita os
blocos do resultado de ferramenta. Não transcreva.

**O procedimento.** O modelo TRANSPORTA, nunca redige: copie o SQL VERBATIM e grave a resposta sem editar.

```bash
SQL=$(mktemp "${TMPDIR:-/tmp}/sqlnuvem.XXXXXX"); RESP=$(mktemp "${TMPDIR:-/tmp}/respnuvem.XXXXXX")
PEND=$(mktemp "${TMPDIR:-/tmp}/pend.XXXXXX")
bun run pendencias:deploy --sql-nuvem > "$SQL"
#   query_database(project_id = "8f005805-000a-42b7-88a1-9683f785fab6", sql = <conteúdo de $SQL>)
#   → grave em "$RESP" a resposta inteira ({"rows":[{"dados_nuvem":…}]}) ou só o objeto dados_nuvem
bun run pendencias:deploy --dados-nuvem="$RESP" --json > "$PEND"   # o MESMO veredito e os MESMOS exits
# resolver = o deploy pela SESSÃO (seção acima), com a sonda de pré-condição pelo transporte:
bun run pendencias:pacote - --sql-nuvem < "$PEND" > "$SQL"   # stdout vazio COM exit 0 = leva sem RPC: rode sem as flags (exit 5 = mapa recusado)
#   query_database(…, sql = <conteúdo de $SQL>) → grave em "$RESP"
bun run pendencias:pacote - --dados-nuvem="$RESP" < "$PEND"  # a MESMA entrada nas duas rodadas
```

| marca (exit 2) | o que aconteceu | remédio |
|---|---|---|
| `TRANSPORTE_MD5` | a resposta mudou na transcrição (linha trocada ou truncada) | grave de novo sem editar, ou rode o SQL de novo |
| `TRANSPORTE_SQL_DIVERGENTE` | o banco executou outro texto: cópia não verbatim, statement antes da trava, o SQL em dobro no lote (marcas ≠ 1/1), ou a entrada mudou (a main andou) | rode o `--sql-nuvem` de novo e cole sem tocar. Houve statement a mais? Confira se ele ESCREVEU |
| `TRANSPORTE_SOMENTE_LEITURA` | `transaction_read_only = off`: a trava não pegou (statements enviados separados?) | **não** contorne — leitura sem trava é recusada por desenho |
| `TRANSPORTE_VELHO` / `_FUTURO` | resposta de outra rodada (> 30 min) ou relógio incoerente | rode o SQL de novo |
| `TRANSPORTE_FORMATO` / `_CONSULTAS` | arquivo de outro CLI ou formato (`transporte-nuvem/1` é recusado), consulta faltando, `medido_em` ilegível | confira o arquivo gravado |
| `TRANSPORTE_SONDA_PAPEL` | uma sonda executiva NÃO rodou como o papel: o canal (`postgres`) não tem SET nele | o founder cola o `GRANT` que a mensagem traz ([database.md](database.md) §1). **Nunca** leia como "negado" |
| `TRANSPORTE_SONDA` | a sonda não deixou desfecho: o preâmbulo não rodou no lote | rode o `--sql-nuvem` de novo e cole SEM tocar |

Se o próprio `query_database` devolver ERRO, não há resposta a gravar: é mecânica, nunca "nada
pendente". `relation … does not exist` nomeia o objeto cuja migration não está em prod (o ledger, a
sonda por cron); a leitura inteira falha junto, onde o `psql-ro` degradaria só a seção da sonda.

**As vigílias 2b/2c do `/fecho` também vão por aqui (2026-10-01)** — `authz:claude-ro:prod` e
`deriva:corpo:prod`, com as mesmas duas flags e os MESMOS vereditos e exits do `psql-ro` (a skill
`/fecho` traz os comandos). A 2c refaz o `git fetch` nas duas rodadas, e se a main mudar o conjunto
de funções entre elas o `sql_md5` recusa: rode de novo. A resposta dela tem ~2 MB, e o harness a
grava em arquivo: medido, 2,5 MB atravessam o conector íntegros. A 2b precisou de uma peça nova, as
**sondas executivas** (`gerarSqlNuvem(…, sondas)`): consulta que só prova alcance rodando COMO outro
papel, com um erro como resposta esperada. Um preâmbulo `DO` fixo, entre a trava e o `WITH`, roda
cada sonda num sub-bloco com `SET LOCAL ROLE` (sempre desfeito por exceção) e devolve o desfecho por
GUC de transação. As consultas reservadas `sonda__<nome>` o leem, e sem `devolverValor` o desfecho é
só `RODOU`, nunca o dado. O canal precisa de SET no papel: o `postgres` tem SET em `claude_ro`
desde 2026-10-01 ([database.md](database.md) §1). Sem ele, o `SET ROLE` sai 42501, a mesma SQLSTATE
da negação esperada, e por isso o leitor recusa (`TRANSPORTE_SONDA_PAPEL`) em vez de ler "negado".
Prova PG: T13–T17 de `db/test-transporte-nuvem.sh`.

**Só metadado viaja por aqui.** A resposta passa pela transcrição da sessão, que fica em disco: as
consultas destes CLIs leem ledger, catálogo e respostas de sonda — nunca dado de cliente. Não use o
transporte (nem o `query_database` cru) para ler tabela de negócio.

**Migrations** (Passo 2 do `/fecho`) não têm CLI: a query de validação vai direto, numa string só,
com a trava na frente e o atestado no resultado: `SET TRANSACTION READ ONLY; SET LOCAL
statement_timeout = '30s'; SELECT current_setting('transaction_read_only') AS somente_leitura, …`.
Só vale com `on`. Sem o transporte não há md5 nem `sql_md5`, então a query sai do doc/PR que a
define, sem redigir, e o veredito é só catálogo (`to_regprocedure`, `pg_get_functiondef`).

**O que isto NÃO muda.** Só a LEITURA ganhou transporte. Escrita — o PASSO 1 da sonda
(`net.http_post`), migration — segue a regra de sempre: o envelope da `lovable-db-operator` exige o
pré-voo pelo `psql-ro`, então na nuvem ela é do founder no SQL Editor (que abre de qualquer
aparelho, sem sessão local). Estender o envelope à nuvem é decisão dele, com Codex. E sem o conector não há
braço: o destino é UMA linha pedindo para conectá-lo, **nunca** um chip "Conferir prod" para uma
sessão LOCAL. Narrativa e medições: [conferencia-de-prod-pela-nuvem.md](../historico/conferencia-de-prod-pela-nuvem.md).

## Gateway de IA do Lovable — teto MENSAL de créditos derruba 7 edges de uma vez

O `ai.gateway.lovable.dev` (e o `ai.lovable.dev/chat/v1` do `copilot-analyze`) tem orçamento PRÓPRIO — *"AI features usage limit"*, **teto de 4 créditos/mês**, reset no dia 1º. Ao estourar, ele para de servir **todas** as edges de uma vez, e o sintoma NÃO aponta para créditos: o gateway devolve um status fora do `429`/`402` que as edges tratam, então cada uma cai no `else` genérico e reporta **HTTP 500**. Estourou em 2026-07-27 (4,20 de 4) e a geração de planos táticos ficou **3 dias em zero** — cron disparando certo, batch reportando honestamente `{"ok":false,"erros":59}`.

- **Diagnóstico rápido:** quebra ABRUPTA e TOTAL numa feature de IA, com o cron saudável, é teto de créditos até prova em contrário — **não** modelo descontinuado. O discriminante é o conjunto: o gateway serve modelos diferentes (`gemini-3-flash-preview` e `gemini-2.5-flash`), então "modelo removido" derrubaria só um subconjunto; teto derruba todos. `git log -S "<modelo>" --all` acha o diagnóstico anterior em segundos.
- **A conta que decide a prioridade:** o consumo é MUITO desigual. O batch noturno de planos táticos sozinho fazia 59 chamadas/dia (~1.770/mês) — tirá-lo do gateway protege as demais no mês seguinte. Antes de migrar por ordem alfabética, conte as chamadas/mês de cada uma.
- **Migração (padrão dos #1592/#1608/#1618):** modelo de `MODELO_PADRAO` (`_shared/anthropic.ts`) via `npm:@anthropic-ai/sdk` (nunca `esm.sh` — falha no boot sem stack), tool-use com `disable_parallel_tool_use: true` (forçado com `type:"tool"` só enquanto o modelo aceitar — 400 nos 5.5; lá, `auto` + instrução no prompt), prompt caching no `system`, gate de auth preservado, contrato de request/response inalterado, e **mapear o 402 explicitamente** (a Anthropic devolve `billing_error`; sem mapear, crédito esgotado volta a virar `http_500` genérico e o próximo diagnóstico recomeça do zero).
- **Ao migrar, procure o FALLBACK FABRICADO junto.** Todas essas edges nasceram parseando JSON de texto livre com `try/catch`, e o `catch` costuma inventar uma saída "padrão" que é gravada como real. Forced tool-use elimina a causa; o fallback tem de ser removido no mesmo PR, senão vira falha silenciosa com outro provedor.

## Canárias de deploy (a única prova do que está SERVIDO)

Grep na `main` prova a **fonte**; a canária prova o **deploy**. Chame com `?canary=1` (staff-gated). Nas canárias **VERSIONADAS** (as que têm `contrato` na tabela abaixo) exija os **TRÊS** campos — nunca só o `ok`:

```text
canary === true   E   contrato === '<marcador da fatia>'   E   ok === true
```

**As 8 canárias estão versionadas** (a dívida das 3 sem marcador fechou em 2026-08-23; a 7ª nasceu versionada no #1991 e só entrou nesta tabela em 2026-08-25 — ver ⚠️ "canária fora da tabela" abaixo). Canária sem `contrato` só tem `canary` + `ok`, o que **não** protege contra deploy integralmente velho (ver ⚠️ abaixo): canária nova nasce COM marcador — e o marcador **nomeia a fatia** que ela verifica, nunca um `v1.0-sensor-inicial` genérico (esse só é honesto quando o sensor nasce na mesma fatia).

| edge | rota | `contrato` esperado | o que a fixture discrimina |
|---|---|---|---|
| `analyze-unified-order` | Governança → Auditoria (card "Canária de preço") | `ia-nao-precifica-v4` | a IA não precifica: 0 preços atravessam a fronteira de saída e os 2 itens da fixture saem (v3 = #4413 PR 3, `grupo`/`notes` na lista fechada da sugestão; v2 = PR 3.1, lista fechada com `quantidade_inferida`/`descartados`; `ia-nao-precifica-v1` no ar → "canária de OUTRA fatia"; `praticado-vence-omie-v1` → card vermelho "a edge no ar ainda PRECIFICA") |
| `omie-vendas-sync` | `identidade_probe` ⚠️ a resposta ecoa **também** `versao` (sonda `{"probe":true}` desde o #2026), mas **não** o `fonte` — fatia que toca `_shared/` exige as DUAS chamadas (⚠️ abaixo) | `identidade-a2-client-to-user-v6` | identidade derivada por documento: 1-dono resolve, e divergência advisory×derivado / ambiguidade / ausência / bigint fora de range **recusam** (velho: o advisory sobrescrevia o derivado). **+ assinatura A2 (#1888)** em `assinatura_a2`: o `client_to_user` do snapshot é exigido (ausente = fail-closed), a prova positiva VENCE o cache divergente, o revogado SAI do cache e a revogação em massa aborta. ⚠️ `ok` já agrega os dois — mas leia `assinatura_a2.ok` e `casos` para saber QUAL lado falhou |
| `omie-analytics-sync` | `doc_ambiguo_probe` ⚠️ resposta embrulhada em `data` | `doc-ambiguo-mutilacao-nao-e-ambiguidade-v3` | doc ambíguo (>1 código Omie) não vira vínculo — e **mutilação não é ambiguidade**: o numérico que é a mutilação de um CNPJ alfanumérico do mesmo run é dono DISTINTO (snapshot preserva letras, #3195) → `[]` no caso `alfanumerico_mutilacao_de_outro` (velho v2: `["12345678909"]` nesse caso; pré-v1: helper sempre-∅ → `[]` no caso de 2 códigos) |
| `omie-analytics-sync` (2ª) | `transferencia_probe` ⚠️ resposta embrulhada em `data` | `transferencia-codigo-fail-closed-v1` | P1-c: código que muda de dono vira CONFLITO, não transferência (velho: 23505 derrubava o chunk de 500 e o run inteiro). 6 fixtures que se falsificam mutuamente — `codigo_livre`/`refresh_mesmo_user`/`duplicata_paginacao` → `aplicar`, `transferencia_de_dono` → `transferencia`, `manual_protegido` (override humano não é rebaixado), `disputa_intra_lote` |
| `carteira-rebuild` | `?canary=1` | `trava-saida-v1` | conflito permanece com `eligible=false` (velho: some) **+** trava de saída do bootstrap (velho: grava ~Hunter) | ⚠️ **também tem sonda `{"probe":true\}` desde o #2009** — a canária prova COMPORTAMENTO (a trava de saída) e o `VERSAO` prova o DEPLOY; antes ela acumulava os dois papéis e o `contrato` ficou parado de 2026-07-20 a 2026-08-08 enquanto duas fatias reais entravam.
| `generate-tactical-plan` | `{"canary":true}` | `v1.1-paginacao-eof-e-cursor` ⚠️ servido no campo **`versao`**, não `contrato` (é o `VERSAO` da sonda; o `canaria:bump` **enxerga** essa forma e resolve o símbolo) | margem ausente degrada em vez de fabricar (velho: NULL→`?? 0`→R$0/h; #1498) |
| `omie-financeiro` | `paginacao_probe` | `paginacao-guards-v1` | guards de paginação do #1598: piso NÃO encolhe (vazia antes do fim = anomalia; velho: `\|\| 1` → "fim"), reversa só completa com sonda vazia (velho: `pagina < 1` → complete), fingerprint sem colisão (velho: `1ºcódigo:count`), resposta sem array LANÇA (velho: `\|\| []` → "página vazia" = fim) |
| `copilot-analyze` | `{"canary":true}` | `tudo-ou-nada-normalizar-v1` | o tudo-ou-nada de `normalizarAnalise` (#2367): meia análise é `null`, confiança fora de 0–100 é `null`, enum inválido é `null` — e, nas duas direções, string numérica vira número e motivo não-string sai da lista sem derrubar a análise. **6 fixtures que se falsificam mutuamente** (helper sempre-`null` morre em 3, helper relaxado morre nos outros 3). ⚠️ Ela nasceu para o buraco que o #2362 NÃO fecha: aquele prova o que ENTRA no deploy (sha256 por arquivo, de `origin/main`), esta prova o que SAI |

### Como DISPARAR (`bun run sonda:sql --canaria`)

O SQL sai pronto do mesmo gerador da sonda — **não escreva `net.http_post` à mão**:

```bash
bun run sonda:sql --canaria                     # todas as alcançáveis pelo SQL Editor
bun run sonda:sql --canaria copilot-analyze omie-financeiro
```

O que ele fecha, e por que cada um importa:

- **O corpo é POR CANÁRIA** (a tabela acima tem quatro formas). Corpo errado não é "canária que não respondeu": a edge cai no **fluxo real** — na `carteira-rebuild` isso é o rebuild inteiro (lease + upserts), na `generate-tactical-plan` é token de LLM sem gate de auth na frente. Quem cai nessa classe sai em bloco **com trava**, e a trava vem do REGISTRO (`fluxoRealSeVelho`), não da memória de quem chama.
- **O marcador esperado é DERIVADO do repo** pelo mesmo extrator do gate `canaria:bump` (`localizarCanarias`), nunca digitado — nas **duas** formas que ele conhece desde o #2374: `contrato: "<literal>"` (7 canárias) e `versao: VERSAO`, por referência ao símbolo do `versao.ts` (a `generate-tactical-plan`). O `campoMarcador` do registro é conferido contra a forma que o repo usa **nos dois sentidos**: canária que troque de forma RECUSA a geração até o registro acompanhar — sem isso, o sentido `versao`→`contrato` diria "sem marcador" (causa errada) e o inverso leria o marcador da SONDA achando que é o da canária.
- **A `analyze-unified-order` é recusada**: a canária dela vive depois do gate de staff (JWT), o SQL Editor recebe 401, e 401 se lê como bundle velho. Ela é do APP LOGADO. (A **sonda** dela é alcançável.)
- **PASSO 1 é do founder** (vault + INSERT) e devolve o **PASSO 2 já escrito, com o mapa `nome → request_id` dentro** — aqui isso não é conveniência: a resposta da canária **não ecoa o slug**, então sem o mapa nenhuma linha é atribuível. Por isso `--so-leitura` é recusado.
- **BUNDLE VELHO ≠ CANÁRIA VERMELHA**, e o veredito diz qual é: ausência do eco `canary` (401 com controle de credencial, outro 4xx, ou **200 que rodou o fluxo real**) sai como `SEM CANARIA NO AR` — desfecho DEPLOY. Marcador divergente sai como `CANARIA DE OUTRA FATIA` (a armadilha 2 abaixo: o bundle velho compara velho×velho e responde `ok:true`). Só `ok:false` **com o marcador batendo** é `CANARIA VERMELHA` — desfecho investigar a regressão. ⚠️ O eco é julgado **antes** do status: a `generate-tactical-plan` responde **HTTP 500** quando a canária dela reprova.

Prova executada (PG17, 21 asserções + 15 sabotagens com controle verde): `bash db/test-canaria-veredito.sh [--falsificar]`. **Está no `nucleo-ci.txt`** desde o #2403 — o job `provas-sql` carrega o runtime `bun` (sem `bun install`) e `fetch-depth: 0` por causa dela. O SQL sai do gerador DESTE disco por `db/lib/gerar-canaria-fixture.ts`, e não pela CLI: a CLI tem guard de sincronia com a `origin/main`, que num PR é impossível de satisfazer (`sonda:bump` e `sonda:fingerprint` exigem justamente divergir — #2414). O artefato de fixture é INERTE por construção (o SQL inteiro é o valor de uma variável dentro de um `DO` que só faz `RAISE`), e as duas pontas disso são medidas na própria suíte. ⚠️ **Gerar o SQL de outro lugar que não este disco cega a prova**: a tentativa de rodar a CLI num worktree de `origin/main` (#2405) deixou a suíte **19 ok / 0 fail** com o gerador sabotado — as sabotagens `GERADOR …` do `--falsificar` existem para reprovar essa volta. **A fixture NÃO é o artefato operacional**, e o que garante que ela representa o que a CLI emite é uma asserção, não a leitura do código: `EQUIVALENCIA_CANARIA` (em `scripts/sonda-versao-sql.test.ts`) exige que o stdout do EXECUTÁVEL da fixture seja a moldura FIXA envolvendo, byte a byte, o que a CLI emitiu para os mesmos insumos. Sem ela a prova fica verde com a CLI divergente — MEDIDO em 2026-09-09: janela trocada só no ramo da CLI, prova 21 ok / 0 fail; e verde também com a CLI emitindo ZERO bytes. Falsificação no `scripts/mutcheck.d/sonda-versao-sql.mut`.

⚠️ **O `canaria:bump` só enxerga o `contrato` emitido como LITERAL no `index.ts`** (`RE_EMISSAO`, regex de `contrato: "..."`) — canária cujo marcador more num módulo da edge, ou saia por identificador, nasce FORA do único gate que vigia o bump dela, e o gate segue verde: MEDIDO no #2367, "6 canária(s) conferida(s)" antes e depois de a 7ª existir. Por isso a `copilot-analyze` duplica o marcador de propósito — literal no `index.ts` para o gate, constante em `canaria.ts` para o teste Deno — com a igualdade vigiada por `scripts/canaria-contrato-espelhado.test.ts`, que traz também o controle positivo da cegueira.


### Sonda de versão (`{"probe":true}`) — quando a edge não tem canária e o efeito é irreversível

Canária prova **comportamento** com fixture; a **sonda** prova só **qual bundle está no ar** — e serve o caso em que a canária não cabe porque a edge não tem caminho barato nenhum. Mecanismo em `_shared/sonda-versao.ts` (#1747/#1750); cada edge contribui `VERSAO` + `EFEITO` no seu `versao.ts`. Instrumentadas — **disparo de pedido** (#1747/#1750): `disparar-pedidos-aprovados` (`v1.1-marco-causal`), `enviar-pedido-portal-sayerlack`, `conciliar-pedido-portal`, `gerar-pedidos-diario`, `pedido-programado-enviar`; **sem caminho de prova** (#1520): `generate-tactical-plan` (`v1.1-paginacao-eof-e-cursor`), `generate-bundle-argument` (`v1.1-cota-ia`); **efeito fora do nosso banco** (#1753): `omie-nfe-recebimento` e `process-nfe` — gêmeas, mesma tríade `AlterarRecebimento` → `AlterarEtapaRecebimento` etapa 40 → `ConcluirRecebimento`, que dá entrada de estoque e fiscal no ERP, e a `process-nfe` **não tem modo de teste nenhum**, nem o `diagnostico` read-only que a gêmea tem —, `sayerlack-captura-precos` (monta linha no pedido do portal do FORNECEDOR p/ ler preço; aborto deixa rascunho que passa por pedido humano) e `reposicao-depara-sayerlack-auto`; **escrita money-path no NOSSO banco** (#1767): `omie-cliente` — a mais cara das cinco, porque CRIA `auth.users` `@placeholder.local` + `profiles` e a ausência de `profiles` é o discriminante dos ~1.633 aliases fiscais (§5 do `database.md`): errar aqui apaga uma FRONTEIRA, não um número —, `fin-cashflow-engine` (projeção de 13 semanas que vira `fin_projecao_snapshots`/`fin_alertas` quando `save_snapshot:true`, o caminho do cron), `omie-sync-estoque` (reescreve o saldo do motor de reposição **e** avança o marcador de frescor: o run parcial apaga o sinal de que foi parcial), `omie-sync-nfes-recebidas` (rastreio nota↔pedido + `fin_sync_log`, lido sem filtro de `action` pelo cálculo de frescor) e `omie-nfe-webhook` (materializa o recebimento; cabeçalho e itens não são transacionais e a retentativa cai em "já importada", que esconde em vez de consertar). **escrita money-path no NOSSO banco, 2ª rodada**: `recommend` (#1898 — grava `recommendation_log`, o SENSOR DE DESFECHO do motor: sondar sem guarda inventaria uma recomendação que ninguém fez e enviesaria a própria medição de acerto; marcador hoje em `v1.5-denominador-observados`) e `omie-analytics-sync` (#1905 — reescreve `product_costs`, `order_items`, `sales_orders`, `inventory_position` e o mapa de identidade). ⚠️ Esta última JÁ tinha canária (`doc_ambiguo_probe`, na tabela acima) e mesmo assim precisou de sonda: a canária é NÃO-VERSIONADA e responde igual num bundle de hoje e num de três fatias atrás — **ter canária não dispensa marcador**. Nela a sonda é barata e o veredito é binário, porque a edge roteia por `action` e o bundle PRÉ-sensor cai no `default` com `400 "Ação desconhecida"`, sem tocar Omie nem banco. **oitava leva — as 7 que serviam o `paginate.ts` sem sensor NENHUM** (#1889/#1901): `calculate-scores`, `ai-ops-agent`, `omie-sync-status-produtos`, `sync-reprocess`, `scoring-recalc-batch`, `tactical-plans-batch` e `visit-score-recalc-batch` — o deploy delas era literalmente INVERIFICÁVEL (sem marcador, e sem fixture possível porque o #1889 é no-op por desenho). Junto vieram os bumps de `omie-cliente`, `generate-tactical-plan` e `reposicao-depara-sayerlack-auto`, presas num marcador que já respondia em prod, todas para `v1.1-paginacao-eof-e-cursor`. ⚠️ **O custo do bundle VELHO ignorando `probe` varia, e é ele que decide se sondar às cegas é seguro** — tabela por edge em `docs/historico/deploy-no-op-por-desenho.md` §8ª leva; das 7, só a `sync-reprocess` é barata (cai no `default` 400 antes de escrever) e só a `ai-ops-agent` é inócua (401 do gate de JWT). Nas outras 5, sondar um bundle pré-sensor DISPARA o run. Um gate novo (`nenhuma edge que serve o paginate.ts fica SEM prova de deploy`) fecha a classe: dependente nova nasce com sensor ou o CI reprova nomeando-a. Ficaram DE FORA de propósito as de leitura pura (`fin-funding`, `fin-valor-engine`, `fin-next-best-action`, …): chamá-las já é grátis, então a sonda não resolve problema que elas tenham — o que falta nelas é só o campo `versao` na resposta. Sem marcador declarado = `v1.0-sensor-inicial`. **sétima leva — `analyze-unified-order`** (#1930, marcador hoje em `v1.1-corpo-tipado`): a primeira que entra sem escrever no nosso banco E sem ser leitura barata. Motivo é o SEGUNDO do #1520 — chamada pelo BROWSER, não deixa rastro em `net._http_response` nem em `cron.job_run_details`. ⚠️ **Ela TEM canária versionada e mesmo assim precisou de sonda, e as duas NÃO se substituem:** o `contrato` da canária (`ia-nao-precifica-v1`, tabela acima; até 2026-09-30 `praticado-vence-omie-v1`, o MERGE DE PREÇO que saiu da edge) nomeia o que ela atesta e vive DEPOIS do gate de staff — só o app logado a alcança; a `versao` da sonda nomeia a fatia do corpo/prompt e responde ANTES desse gate, com gate próprio, então é a única das duas que o founder dispara sem abrir o app. ⚠️ **Foi aqui que a armadilha "marcador congelado" mordeu de verdade:** `v1.0-prompt-invertido-cacheado` atravessou o #1938 sem bump, e a sonda provava "≥ #1930" e nada mais (medido em prod 2026-08-25, request_id 59657). O bump é obrigatório ANTES do deploy, e desde então há **dois** gates, que cobrem metades diferentes e nenhum substitui o outro: `bump v1.1-corpo-tipado` de `_shared/sonda-versao-contrato_test.ts` barra a **REGRESSÃO** (voltar ao valor literal que já respondia em prod), e `scripts/sonda-versao-bump-gate.ts` (`bun run sonda:bump`, no `validate`, só em `pull_request`) barra a **OMISSÃO** — que foi o que de fato aconteceu no #1938. Este último lê o DIFF contra o merge-base (por isso o checkout do job carrega `fetch-depth: 0`) e reprova nomeando a edge quando o **corpo servido** muda sem o `VERSAO` mudar junto. Corpo servido exclui `*_test.ts` (o bundle é byte-idêntico), o próprio `versao.ts` (é o marcador, e é quase todo prosa) e o que não sobrevive ao `removerComentarios` — comentário e reindentação não pedem marcador. Régua medida contra as 414 fatias anteriores a 2026-08-25, com o próprio gate decidindo: **26** tocam uma das 32 edges instrumentadas, **6 reprovariam** e o #1938 está entre elas, nenhuma sem mudança real de `index.ts` (o denominador ~68 do histórico conta os **94** diretórios de edge, não só os instrumentados). `supabase/functions/_shared/` fica **fora de propósito**: cobri-lo daria 290 pares (edge, fatia) em 25 PRs — ~12 marcadores a bumpar por PR —, e gate que grita 12× por PR é gate que alguém afrouxa. É fail-CLOSED: sem base determinável ou sem `VERSAO` legível ele reprova, porque não medir não é o mesmo que estar em ordem. ⚠️ **Ele NÃO era fail-CLOSED de verdade até 2026-08-25, e o furo era na fronteira de I/O — não no núcleo, que tinha 23 testes verdes:** o status do `git diff` era descartado, então comando que falha devolvia saída vazia, virava "nenhuma edge tocada" e imprimia o `✓` (a MESMA fatia que reprova dava `rc=0` trocando o `--head` por rev inexistente, porque o `--head` entrava CRU sem ser resolvido); e `versao.ts` ausente no HEAD era `continue` silencioso, ou seja **apagar o marcador junto com a mudança de corpo passava**. Corrigidos, com um assert por furo (eles se cobriam) e contrato de mutação em `scripts/mutcheck.d/sonda-versao-bump-gate.mut`. **Auditoria do débito ANTIGO** (o que o gate de transição não vê), feita com o próprio gate por `--base <c>^ --head <c>`: 12 fatias pós-bump e **2 congeladas**; re-medido após rebase, **1** (`disparar-pedidos-aprovados`/`dc67b4261`) — a `omie-analytics-sync` foi bumpada por worktree paralela em `5d8f1f779`. Nas duas o deploy JÁ tinha acontecido, então o bump tardio não devolve discriminação e deixa **deploy de edge pendente** só para realinhar marcador (prod respondia `v1.1-mapa-codigo-sem-alias`). Auditoria de débito **tem prazo de validade** com ~30 worktrees: re-meça antes de afirmar. Para auditar assim, use `git log -G` (o `-S` conta ocorrências e é cego a mudança só de VALOR) e exija o `✓` POSITIVO: "reprovou" e "recusou medir" dão o mesmo `exit 1`. A variante do `FONTE_SHA256` por **ledger guardado** foi desenhada, levada ao Codex e **perde para o fingerprint SERVIDO** que o `sonda:fingerprint` entregou: ledger fecha o furo no CI, servir fecha na PRODUÇÃO — regravar o hash deixa de ser exploit porque a resposta da sonda muda junto. Registro em `docs/historico/sonda-marcador-congelado.md`. **décima leva — os 4 steps restantes do `omie-cron-diario`** (2026-08-27): `omie-sync-pedidos-compra`, `omie-sync-ctes-recebidos`, `omie-sync-sku-items` e `omie-sync-vendas-items`, todas em `v1.0-eco-versao-passivo`. O critério aqui não é o efeito (os cinco steps escrevem money-path) — é que o deploy delas era **inverificável**: sem `versao.ts`, sem sonda e com o corpo de resposta byte-idêntico antes e depois de uma fatia. Medido no #2031 (coleira de RELÓGIO no `omieCall` dos 5 steps): só o 5º (`omie-sync-nfes-recebidas`, o único com sensor) se provou em prod; os outros quatro ficaram como INFERÊNCIA — e o sintoma que a coleira corrige (request pendurado) é indistinguível de "o Omie estava lento" quando não se sabe qual bundle está no ar. ⚠️ Sondar bundle PRÉ-sensor nas quatro é **caro**: nenhuma roteia por `action`, então o corpo desconhecido cai nos defaults e a varredura roda inteira. É exatamente por isso que elas vieram com o eco PASSIVO do bullet abaixo.

- **11ª leva — as 5 de efeito FORA do nosso banco que estavam na CLASSE CEGA do Passo 3** (2026-09-05): `whatsapp-send`, `whatsapp-send-template` (template é TARIFADO), `enviar-push`, `nvoip-calls` (origina LIGAÇÃO) e `dispatch-notifications` (e-mail pelo Gmail + evento no Calendar). Todas em `v1.0-sensor-inicial`; o mapa vai de 40 para 45. O critério da escolha é o de sempre (#1753, efeito que rollback nenhum recolhe), mas o motivo de ELAS terem aparecido é novo e vale a régua: **a união das duas vias de enumeração do `edges-pendentes.sh` deixava uma CLASSE fora — edge FORA do mapa que importa `_shared/`**. Medido sobre `origin/main`: 95 pastas com `index.ts`, 81 importam `_shared/`, 40 no mapa ⇒ **41 cegas**, e na janela 21/08→05/09 duas foram afetadas de fato (`visit-score-recalc-client` por `_shared/leitura-critica.ts`, e `elevenlabs-transcribe`). ⚠️ **Instrumentar as 41 seria o conserto ERRADO** — fecha os casos e não a classe, e como entrar no mapa só vira evidência positiva DEPOIS do deploy manual, uma leva de 41 produziria 41 deploys e 41 chips, exatamente a enxurrada que aquele script existe para cortar. O conserto da classe é a **via (c)** (`scripts/edges-afetadas.ts`): afetada = algum arquivo do fecho transitivo aparece no `git diff`, com universo = toda pasta com `index.ts`, no mapa ou fora. Não toca produção e erra para cima. → `docs/historico/uniao-de-vias-cegas-nao-e-cobertura.md`
- **12ª leva — as 6 do SYNC OMIE que escrevem no money-path do NOSSO banco e também estavam na CLASSE CEGA** (2026-09-05): `omie-sync` (roteia por `action` e escreve dos DOIS lados — `IncluirOS`/`AlterarOS`/`ExcluirOS`/`IncluirCliente` no ERP mais `orders`/`omie_ordens_servico`/`loyalty_points`/carteira aqui), `omie-malha-sync` (reescreve `pcp_malha_staging`, de onde sai a necessidade de compra), `omie-nfe-recebimento-sync` (insere `nfe_recebimentos` e, em escrita SEPARADA, `nfe_recebimento_itens` — e o guard de duplicata faz a retentativa PULAR a NF que ficou só com cabeçalho, em vez de consertá-la), `omie-sync-metadados` (reescreve `omie_products` das duas contas e CARIMBA o frescor em `sync_state` — run parcial apaga o sinal de que foi parcial, igual à `omie-sync-estoque`), `omie-webhook` (grava `omie_webhook_events` e despacha o processamento em `waitUntil`) e `omie-aplicar-parametros` (`AlterarProduto` — escrita no ERP, não aqui). Todas em `v1.0-sensor-inicial`. **Num segundo PR, o lado PEDIDO/COMPRA da mesma classe:** `process-recurring-orders` (insere `orders` de verdade e AVANÇA o `next_order_date` — o run legítimo do dia seguinte PULA a data que a sonda consumiu), `pedido-programado-extrair` (paga token da Anthropic e faz delete+insert em `pedidos_programados_itens`) e `cmc-snapshot-backfill` (reescreve `cmc_snapshot`, a base de custo do motor de reposição e do DRE). Mapa: 45 → 51 → **54**. Foram DOIS PRs de propósito — 9 deploys manuais numa tacada é o que faz a fila de deploy virar pendência esquecida. ⚠️ E foi aqui que se descobriu que a lista `EDGES` do gate de contrato também era um universo OPT-IN: as 5 da 11ª leva estavam instrumentadas e FORA dela, logo sem gate de FORMA nenhum, com `sonda:fingerprint` dizendo 45/45 e o contrato dizendo 40/40 ao mesmo tempo. O contrato passou a exigir que `EDGES` cubra toda pasta com `versao.ts`, comparando contra a ÁRVORE. → `docs/historico/verificar-sonda-versao.md` §15 ⚠️ Duas entram com forma própria: a `omie-webhook` é a gêmea estrutural da `omie-nfe-webhook` e precisa de **gate PRÓPRIO** (o gate dela é `x-webhook-secret`, que o SQL Editor não emite) **e** de linha em `ANCORA_CLIENT` — o client dela nasce no TOPO do módulo, então `createClient(` não aparece no trecho do handler e o gate de posição cairia no ramo "controle positivo vazio"; a âncora honesta é o primeiro USO (`registrarEvento`). E na `omie-malha-sync` há **colisão de nomes que não é a mesma coisa**: o `action:"probe"` DELA inspeciona a forma do payload do Omie (read-only); a sonda de versão decide pelo campo `probe` do corpo. Um não substitui o outro.

- **13ª leva — `whatsapp-inbound`, a única edge do canal WhatsApp que tinha ficado fora do mapa** (2026-09-26), em `v1.0-sensor-inicial`. O critério é "não existe caminho de prova": quem chama é a 360dialog, e o log próprio (`whatsapp_webhook_events`) é gravado por toda versão. Na entrada, a versão servida era INDETERMINADA entre três bundles, e um deploy sem sensor seria inatestável ([histórico](../historico/whatsapp-inbound-sem-prova-edicao-de-tipo.md)). A forma é a da `omie-webhook`: a sonda fica ANTES do gate `x-whatsapp-secret`, com `authorizeCronOrStaff` próprio (`GATE_PROPRIO`). O harness executado mostrou que os caminhos que não são sonda respondem byte a byte igual ao bundle anterior, e que sondar o pré-sensor devolve 401 sem I/O (BARATA). Fica **fora** da sonda por cron de propósito: o relé exige bloco `OPTIONS` com CORS, e webhook servidor-a-servidor não tem preflight.

- **Efeito irreversível não é a única indicação — "não existe caminho de prova" também é.** As duas edges do #1520 entraram por este segundo motivo: o efeito é caro-mas-reversível (token do modelo, plano regravável), só que elas são chamadas pelo **BROWSER** e por isso não deixam rastro em `net._http_response` nem linha em `cron.job_run_details` — o par que torna uma edge de cron auditável de fora. Quando a pergunta "qual bundle está no ar?" não tem NENHUMA resposta possível, a sonda é o sensor, independentemente de o efeito ser reversível.

- ⚠️ **Campo `versao` na resposta do FLUXO REAL não é sensor de deploy — é o disfarce mais perigoso que existe.** A `omie-nfe-reconcile` respondia `versao:"v3.3-paginacao-janelas"` em dois `return`, e verificar o #2025 (coleira de relógio no `omieCall`) travou no N1 com todo o resto fechado: N2 indisponível, o rastro do bot `gpt-engineer-app[bot]` só prova que UM deploy rodou, e o marcador é **idêntico byte a byte nos dois bundles** — o #2025 não o tocou nem acrescentou campo algum à resposta. Quem sondasse leria `versao: v3.3` e concluiria "verificado". É o `canaria-papel-duplo.md` com uma volta a mais: lá o marcador de papel duplo mora na CANÁRIA (caminho barato, aceso à mão); aqui mora na resposta do fluxo real, que custa a varredura inteira contra o Omie — o preço de descobrir o disfarce é pagar o efeito. **Régua:** marcador só é sensor de BUNDLE se um gate obrigar a movê-lo (`sonda:bump`) ou se ele for DERIVADO da fonte (`fonte`/`sonda:fingerprint`); aceso à mão e sem gate, ele nomeia a FATIA e nada mais. O `v3.3` **não** foi substituído quando a edge ganhou sonda (2026-08-26) — ele identifica o emissor em `net._http_response` (jobid 162, `docs/historico/cron-teto-volume-vs-latencia.md`); a sonda **acrescenta**, como no #2009/#2026.
- ✅ **O eco de `versao` no fluxo real É sensor de deploy quando o marcador vem do `versao.ts` — e é o caminho N3 PASSIVO mais barato do repo.** É o inverso do disfarce acima, e a régua que separa os dois é a do próprio bullet anterior: marcador aceso à mão e sem gate nomeia a FATIA; marcador que um gate obriga a mover (`sonda:bump`) e que o `sonda:fingerprint` deriva da fonte identifica o BUNDLE. O `v3.3` hardcoded da `omie-nfe-reconcile` é o primeiro caso; `versao: VERSAO` importado do `versao.ts` é o segundo. Nos **5 steps do `omie-cron-diario`** (2026-08-27) o helper `jsonRes` de cada edge anexa `versao: VERSAO` a **TODA** resposta, não só à da sonda — e o orquestrador faz `JSON.parse` do corpo de cada step e o devolve inteiro em `resultados.<key>.body`, então o tick de 2h do **jobid 52** (`afiacao_omie_oben_sync_incremental_2h`) já grava em `net._http_response` o marcador de cada step **que respondeu a tempo** (3 dos 5, medido). É **evidência OPORTUNISTA, não cobertura 5/5**: com `modo:"respondido"` e o marcador esperado em `body.versao`, prova que AQUELE POST foi atendido por código que servia esse `VERSAO` — e **não** prova que o trabalho terminou com sucesso (o eco viaja igual na resposta de erro, de propósito). `modo:"background"`, `coletado:false`, erro de transporte, `abortado_total_timeout` ou corpo sem marcador são amostras **INCONCLUSIVAS**, jamais evidência de bundle velho. Prova de deploy **sem invocar nada**, sem cron secret, sem o founder logado e sem pagar efeito — que é o que importa em edge cujo bundle pré-sensor DISPARA o fluxo real quando sondado. ⚠️ **MEDIDO EM PROD 2026-08-28 — o eco cobre os steps que RESPONDEM dentro dos 25s, e são os 2 mais pesados que ficam de fora.** No tick pós-deploy (id 61756) vieram com marcador `ctes`, `sku_items` e `vendas`; `pedidos` e `nfes` vieram `modo:"background"`, logo SEM corpo e sem `versao`. Nos 4 ticks da janela de retenção: `nfes` background **4/4**, `pedidos` **3/4**, os outros três `respondido` 4/4 (amostra pequena — 4 ticks é o que o `pg_net.ttl` permite). ⇒ a régua honesta **não** é "os 5 steps provam por eco": é **o eco prova o step que cabe no `STEP_TIMEOUT_MS`; o que estoura precisa de sonda ativa** — e é justamente nos pesados que a sonda é mais cara. Prometer os cinco seria a própria classe que esta fatia combate: régua mais forte que o mecanismo. Foi assim que o #2031 se provou na `omie-sync-nfes-recebidas` (ids 61498/61560, 2026-08-27, `v1.1-deadline-relogio`). Gates: `os 5 steps do cron diário ECOAM versao em toda resposta` + a CALIBRAÇÃO gêmea, em `_shared/sonda-versao-contrato_test.ts`.
  - ⚠️ **Leia o `modo` ANTES do `versao`.** Em `modo:"background"` — o orquestrador aborta o cliente em 25s pelo `STEP_TIMEOUT_MS` e a edge segue server-side — o corpo **não foi coletado** e `versao` sai vazio. Vazio ali é **linha inutilizável, não "marcador velho"**: julgar por ele reprova um deploy correto e manda redeployar edge money-path à toa. Mesma família da linha de timeout do `net._http_response`, que vem com `content` e `status_code` NULL e devolve linha vazia com exit 0.
  - ⚠️ **O eco passivo carrega `versao`, NÃO `fonte`** — a mesma ressalva do #2054 sobre a canária da `omie-vendas-sync`. Fatia que chegue inteira por `_shared/` não move o `VERSAO` (o `sonda:bump` exclui `_shared/` por medição) e o eco responde idêntico nos dois bundles. ⇒ quando a fatia tocar `_shared/`, o veredito exige a chamada à sonda `{"probe":true}`, que é quem serve o `fonte`.
- ⚠️ **Sonda SEM marcador prova "≥ o PR que a criou" e nada mais** — e isso se lê como prova de deploy sem ser. A `generate-tactical-plan` tinha `{"probe":true}` desde o #1618 respondendo a CONSTANTE `motor:"anthropic"`: provava a migração para a Anthropic e ficou congelada aí. Todo deploy posterior respondia byte-idêntico, então no fecho do FU4-F fase 3 (#1520, o último commit a tocar a edge) a verificação caiu em "o founder confirmou" **com a sonda respondendo verde** — é a armadilha 2 (abaixo) na sonda em vez de na canária. Corrigido no #1754: marcador versionado + o `versao` também na resposta da canária de margem. A sonda daqui é **superset** da do #1618 (`motor`/`modelo`/`tool`/`fallback_fabricado` continuam servidos, pinados em `generate-tactical-plan/versao_test.ts`) — quem tem o `curl` antigo anotado não perde nada.

- **A pergunta que ela responde** é "está no ar?", em 1 request, sem custo: responde ANTES do `createClient`, de toda query e de toda chamada externa. Com `x-cron-secret` o gate de auth decide por comparação de env pura ⇒ IO-free de ponta a ponta.
- **A sonda também responde `fonte` — fingerprint da FONTE da edge (#1998).** SHA-256 sobre o fecho transitivo dos imports LOCAIS a partir do `index.ts`, **`_shared/` incluso**, gerado por `bun run sonda:fingerprint -- --write` e servido por `criarRespostaSonda`. Ele cobre o que o `versao` não alcança: mudança que chega inteira por `_shared/` não move o marcador humano, e o gate `sonda:bump` deixa `_shared/` de fora por medição (~12 bumps à mão por PR). Ler os dois: `versao` diz **o que** mudou (slug humano), `fonte` diz **que** mudou (derivado, sem depender de disciplina). `fonte` diferente do mapa da `main` ⇒ o bundle no ar foi buildado de outra fonte. ⚠️ É fingerprint da **FONTE**, não hash do bundle — não há `deno.lock` versionado e há range aberto (`npm:@supabase/supabase-js@2`), então a mesma fonte pode resolver dependência externa diferente; e ele **não prova atomicidade** do deploy manual.
- ✅ **E ele rodou PONTA-A-PONTA em prod pela primeira vez em 2026-08-25**, na `carteira-rebuild` (instrumentada no #2009), logo após o deploy manual dela: `status_code=200`, `eco_probe=true`, `versao=v1.0-sensor-inicial` e `fonte=8d2589d0…986eb78a` — **idêntico** ao que `_shared/sonda-fingerprints.ts` guarda para ela na `main`. `versao` + `eco_probe` sozinhos só provariam que ALGUM bundle com sonda subiu; é o **`fonte` bater** que prova que o código servido hasheia o **grafo transitivo inteiro** igual à `main` — ou seja, **que o Lovable deployou VERBATIM**, a dúvida que a Lei de Ferro #3 da skill `lovable-deploy-verify` existe para cobrir e que até aqui ninguém conseguia responder. ⚠️ Prova a **FONTE, não o artefato final** (o range aberto do bullet acima continua valendo) — por isso o campo se chama `fonte` e não `bundle`.
- ⚠️ **Resposta de sonda COM eco (`probe`+`versao`) e SEM `fonte` é prova POSITIVA de bundle anterior ao #1998 — nunca "não observei nada".** A leitura que filtra as respostas por `content ? 'fonte'` **antes** de classificar descarta exatamente essa classe e a edge cai no ramo de ausência de dado. Medido em 2026-09-05 (request_ids 69305–69314): **7 das 40** edges do mapa responderam 200 assim, e o Passo 3 do `/fecho` imprimiu "nenhuma sonda em 6 hours" para as 7 — mandando investigar o SENSOR quando o defeito era **deploy pendente**. Se a edge está no mapa, a main serve `fonte`; o ar não servir ⇒ o ar não é a main. Corrigido em `.claude/skills/fecho/scripts/edges-pendentes.sh` (ramo `PRE_SONDA_FONTE`); o gêmeo do #2148 (filtro `"probe"` perdendo o eco passivo) é o mesmo defeito no sinal oposto → `docs/historico/ausencia-fabricada-por-filtro-de-forma.md`.
- ⚠️ **Um degrau ANTES: resposta de sonda SEM eco de `edge` EXISTE e não é atribuível — e isso também não é "não observei nada".** O eco do slug só nasceu no **#1789**; bundle anterior responde `{ok,probe,versao}` e mais nada, então toda leitura que casa por `content->>'edge'` (o `/fecho` e o `sonda:sql` sem colagem) fica cega para ele. Medido 2026-09-05 (request_ids 69377–69381): das 5 edges sondadas, só as 2 que ecoam `edge` saíram `PRE_SONDA_FONTE`; as 3 restantes saíram "nenhuma sonda em 6 hours" — pendência PROVADA virando ausência de dado, o **mesmo** erro da linha acima uma geração de campo atrás. **A identidade não se presume:** `net.http_request_queue` é a única tabela do pg_net que guarda a URL e é APAGADA quando a resposta chega (conferido no mesmo dia — a fila só tinha os ids em voo), então o `request_id` do disparo é o **único vínculo determinístico** que sobrevive. Daí o `--request-ids` do `edges-pendentes.sh` e o `ids` do `sonda:sql` — com os 5 ids colados, as 5 edges saíram `PRE_SONDA_FONTE`. Sem eles a saída diz `SONDA_ANONIMA` e **conta** quantas anônimas há, em vez de alegar que ninguém sondou; o veredito segue INDETERMINADO (chip), o que muda é o diagnóstico não mentir.
- ⚠️ **`fonte` AUSENTE ≠ `fonte` valendo `nao-mapeada` — e um `COALESCE` fundindo os dois nomeia a causa ERRADA.** O `sonda:sql` respondia `DEPLOY PARCIAL — subiu index.ts+versao.ts, mas _shared/sonda-fingerprints.ts NAO` para as 5 respostas acima, em que não houve deploy parcial nenhum: é bundle inteiro anterior ao #1998. O desfecho prático coincide (redeployar), mas quem lê vai investigar um prompt de deploy que nomeou poucos arquivos — e ele não existiu. **Campo ausente ⇒ `PRE_SONDA_FONTE`** (o mesmo nome que o `edges-pendentes.sh` já usava: dois nomes para um estado é como o operador conclui que são dois problemas). **Campo presente valendo `nao-mapeada` ⇒ `DEPLOY PARCIAL` de verdade** — o bundle conhece o campo (logo é ≥ #1998) e o mapa que subiu não tem esta edge. A separação é semântica de ordem de `WHEN` e de `?` sobre jsonb: só aparece EXECUTANDO, e é o que o eval `edges-pendentes-sql-eval.sh` (+ os 2 cenários novos do `sonda-veredito-401-eval.sh`) guarda no CI.
- ⚠️ **Verificar exige o eco `probe:true` E `versao`** — é a armadilha 1 acima vista de outro ângulo: bundle ANTERIOR à sonda **ignora o parâmetro e roda o FLUXO REAL**. Resposta sem esses campos = bundle velho **e ele executou o efeito caro** (PO no Omie, pedido no portal do fornecedor). **Sonde só depois de confirmar o deploy** — ou, quando a edge aceitar, com parâmetro que torne o fluxo real um no-op (no `disparar-pedidos-aprovados`, `"data_ciclo":"1970-01-01"`: nada casa no `.eq`/`.lte`).
- **`probe` com valor não reconhecido é 400 fail-closed**, nunca execução por omissão — e grafias que o SQL Editor produz (`"true"`, `"1"`, caixa/espaço) contam como sonda: um `=== true` cru mandaria `{"probe":"true"}` para o efeito irreversível.
- **Onde a sonda entra quando o gate da edge não aceita `x-cron-secret`:** nas duas de NF-e o gate é JWT de usuário staff, e é pelo SQL Editor (cron-secret) que a sonda é invocada — atrás do gate ela seria inalcançável justamente para quem precisa dela. Nelas a sonda responde ANTES desse gate, com gate PRÓPRIO (`authorizeCronOrStaff`): nenhum caminho fica sem auth, o fluxo real continua exigindo os dois, e o custo só é pago quando `probe` vem no corpo. Ao instrumentar uma edge nova, cheque **qual** gate ela tem antes de copiar o padrão. O #1767 acrescentou dois formatos de gate que o padrão original não previa: a `omie-nfe-webhook` usa `x-webhook-secret` (segredo compartilhado com o Omie, que não emite JWT), e a `omie-cliente` **não tem um gate só** — ele é POR AÇÃO dentro do switch, e `buscar_por_documento` é PÚBLICA (pré-cadastro, só rate-limit por IP). Nessa última, deixar a sonda seguir o gate da ação a tornaria ou inalcançável (nas de staff) ou **pública** (na de pré-cadastro) — as duas erradas; o gate próprio evita os dois. Regra prática: se a edge tem mais de um gate, o gate da sonda é sempre o dela, nunca "o da ação que calhar".
- ⚠️ **O sensor só prova versões A PARTIR DE SI MESMO.** Ausência do campo `versao` = bundle pré-sensor, não "versão errada". Ele nunca responde retroativamente — é a regra "superfície de uso nasce COM o sensor" aplicada a deploy, e o motivo de criar a sonda JUNTO do fix.
- ⚠️ **Comentário que promete caminho seguro inexistente é a armadilha irmã** (2 casos achados): `dry_run` do `disparar-pedidos-aprovados` chama `IncluirPedCompra` incondicionalmente e cria PO real; e o header do `enviar-pedido-portal-sayerlack` anunciava um modo `ECO (validacao)` **que não existe no código**. Antes de usar um "modo de teste" documentado em comentário, **confirme no código que ele é tratado**.

⚠️ **Só é canária se a resposta tiver `"canary":true` E o `contrato` esperado.** Duas falhas distintas:
1. Deploy ANTERIOR à canária ignora o param e roda o **fluxo real** — no `carteira-rebuild` isso é um rebuild completo (lease + upserts; idempotente e guardado, mas é escrita). Resposta sem `canary:true` = canária não rodou **e** o deploy é velho: já é o veredito.
2. Deploy **integralmente velho** (com a canária de uma fatia anterior) carrega o `expected` VELHO junto e compara velho×velho → responde `canary:true, ok:true` e **mente verde** (Codex 2026-07-20). Por isso o **`contrato` (version marker) é obrigatório na verificação**: `ok` sozinho não discrimina reversão de fatia. Faça **bump do marcador** a cada fatia que mude o contrato da canária — senão a próxima reversão volta a passar despercebida. **Há gate desde 2026-08-25:** `scripts/canaria-contrato-bump-gate.ts` (`bun run canaria:bump`, no `validate`, só em `pull_request`) reprova o PR nomeando a canária quando o que ela atesta muda e o `contrato` fica parado — é o que a auditoria dos 7 `contrato` apontou como o furo real ("não é um contrato parado, é a falta de gate"). **A régua não é a do `sonda:bump`, e a diferença foi medida:** cobrar bump do `contrato` a cada mudança do corpo reprovaria 8 de 10 fatias em 400, e 7 dessas 8 mexem em parte da edge que a canária não atesta. Ela sai de o `contrato` ter dois trabalhos — identificar o bundle e nomear o contrato verificado — e de quem responde pelo primeiro: **edge sem `versao.ts`** (desde o #2026, **nenhuma** — a `omie-vendas-sync` era a última) teria o `contrato` como ÚNICO marcador de bundle ⇒ régua = corpo servido inteiro; **edge com `versao.ts`** já tem `sonda:bump` + `fonte` servido respondendo por isso ⇒ régua = a **superfície da canária** (o bloco dela mais o fecho dos símbolos que ela exercita, `_shared/` incluído **por símbolo**, que custou zero reprovação a mais e é o que põe `desfechoVarreduraReversa` e `fingerprintPagina` dentro do gate). Assim medido: **2 reprovações em 400 fatias**, mais o `f6561b0b2` — o caso concreto da auditoria — logo antes da janela. **A régua sai do HEAD em RUNTIME** (`temSonda ? 'superficie-da-canaria' : 'corpo-servido'`), não de lista no código: instalar `versao.ts` migra a edge de categoria sozinha, sem tocar no gate — foi o que o #2009 fez com a `carteira-rebuild`. Medido em 2026-08-25: o encanamento do `5f5523df9` a reprovava pela régua de corpo e hoje **passa**, enquanto sabotar `computeCarteira` a reprova pela de superfície. Logo é a **lista de nomes deste parágrafo** que envelhece calada, não o gate. É fail-CLOSED: sem base, ou com emissão de `contrato` cujo bloco não dá para delimitar, reprova. → `docs/historico/sonda-marcador-congelado.md`

⚠️ **Canária cujo CONSUMIDOR é o frontend precisa de DOIS deploys para discriminar.** A `analyze-unified-order` é a única das 6 assim: ela não aceita `x-cron-secret` (gate por JWT de staff), então não sai pelo SQL Editor — quem exige o `contrato` é o card de Governança, ou seja **código do frontend**. Com o Publish do frontend pendente, o card servido é o ANTIGO, que classifica pela forma pré-marcador (`ok && resolved===123 && expected===123`) e pinta **verde com edge nova OU velha** — e o texto do verde é idêntico nas duas versões, então a tela não desempata. Medido 2026-08-23 no #1922. **Ao verificar essa canária, confirme o Publish do frontend antes de ler o card**; sem ele, a prova independente é a resposta CRUA da edge (DevTools → Network → `analyze-unified-order` → Response, procurando `"contrato"`). Regra geral: a canária herda as camadas de deploy de TODO mundo que participa do veredito, não só da edge que responde. **A sentinela desse Publish é `ia-nao-precifica-v1`** (até 2026-09-30, `praticado-vence-omie-v1`) — o `verify-frontend.sh` da skill `lovable-deploy-verify` a acha no chunk `GovernanceAudit-*` (medido 2026-08-23 com a sentinela anterior: exit 0, 334 chunks). Provar o card pelos BYTES vem ANTES de pedir a tela: se o Publish estiver pendente, o verde que o founder relatar não é veredito, e a viagem até a tela foi perdida. O DevTools acima é a via de quem já está com o app aberto.

⚠️ **Canária que não discrimina é teatro verde.** Se a mudança for no-op nos dados de hoje (caso do #1397: 0 conflitos em prod), a resposta do fluxo REAL é byte-idêntica com código velho ou novo — não prova deploy nenhum. A fixture tem de exercitar **o comportamento que mudou**, e o teste tem de provar que sob o comportamento ANTIGO a canária ficaria vermelha (ver `rebuild-helpers.test.ts` → "a fixture DISCRIMINA"; e `_shared/omie-paginacao_test.ts` → bloco "CONTROLE DE CALIBRAÇÃO", que roda a forma pré-#1598 sobre os fixtures homônimos da `paginacao_probe`). Sem esse assert, a canária só prova que a função responde.

⚠️ **O `contrato` da canária e o `VERSAO` da sonda são marcadores INDEPENDENTES — nenhum cobre o outro, e cada um tem o SEU gate (o do `contrato` desde o #2005).** Auditoria dos 7 `contrato` pelo critério do marcador congelado (2026-08-25, tabela em `docs/historico/sonda-marcador-congelado.md`): **nenhum congelado** — em todas, os símbolos que a fixture exercita (`mergeCustomerPrices`, `docsComCodigoAmbiguoNoOmie`, `classificarLoteProof`, `computeCarteira`/`verificarCobertura`/`avaliarGuardResultado`, `desfechoVarreduraReversa`/`fingerprintPagina`/`listaOmie`) estão intocados desde a fatia que definiu o contrato. Mas o resultado limpo esconde uma assimetria de MECANISMO: `scripts/sonda-versao-bump-gate.ts` só olha edges com `versao.ts` (`if (fonteHead === null) continue`), então a omissão de bump de `contrato` ficou **sem gate nenhum até o #2005** criar o `canaria-contrato-bump-gate.ts` acima — antes dele, o teste de contrato pegava só a REGRESSÃO. O fingerprint SERVIDO do #1998 **não fecha isto e aprofunda o desnível**: desde o #2026 as **6** edges com canária têm sonda e entram no mapa de `_shared/sonda-fingerprints.ts`, ganhando um discriminador imune a disciplina — o desnível que este ⚠️ descrevia está fechado, e o que resta dele é a regra: **canária nova nasce com sonda**, senão o `contrato` volta a acumular os dois papéis. Como as duas últimas foram fechadas, na ordem: a `carteira-rebuild` ficava fora do gate `nenhuma edge que serve o paginate.ts…` por não importar o helper, e o caso concreto era o `f6561b0b2` — 4 guards money-path (`data == null` → `failLease` em vez de encerrar o laço com carteira TRUNCADA) contra um `trava-saida-v1` de 8 dias antes; o #2009 lhe deu `versao.ts` e o `fonte` foi VALIDADO em prod (#2018). A `omie-vendas-sync` era o inverso — IMPORTA o `paginate.ts` (`import type`, que o gate conta) e era a única entrada de `VERIFICAVEL_POR_CANARIA`, a dispensa que aquele gate concede a quem tem canária: registrava a canária como prova, mas não dava discriminador de BUNDLE. O #2026 lhe deu `versao.ts` + rota `{"probe":true}` e fez o `identidade_probe` **ecoar o `versao` ao lado do `contrato`** (desenho da `generate-tactical-plan`), então o mapa `VERIFICAVEL_POR_CANARIA` ficou vazio — e fica, como válvula para a próxima edge que sirva o `paginate.ts` provando deploy só por canária.

⚠️ **Nem `contrato` + `VERSAO` JUNTOS cobrem `_shared/` — só o `fonte`, e ele NÃO viaja na canária** (achado do `/codex challenge` sobre o #2026, gpt-5.6-sol/xhigh). A canária da `omie-vendas-sync` ecoa `versao` ao lado do `contrato` justamente para poupar uma segunda chamada — e isso vale enquanto a fatia for edge-local. Um PR que mexa **só** em `_shared/` não bumpa o `VERSAO` (o `sonda:bump` exclui `_shared/` de propósito: cobri-lo daria ~12 bumps à mão por PR) **nem** o `contrato` (o `canaria:bump` traz de `_shared/` apenas os símbolos que a FIXTURE exercita, e o `authorizeCronOrStaff` roda ANTES dela). Sem o deploy, a canária do bundle velho responde os três campos IDÊNTICOS e **mente verde** — inclusive para um hardening do próprio gate de auth desta edge money-path. Só o `fonte` da rota `{"probe":true}` discrimina, porque o fingerprint é do fecho transitivo COM `_shared/`. ⇒ **Quando a fatia tocar `_shared/`, verifique com as DUAS chamadas:** sonda (`fonte` idêntico ao de `_shared/sonda-fingerprints.ts`) **e** canária (`contrato` + `ok`). O eco de `versao` economiza a 2ª chamada só no caso edge-local.

⚠️ **Canária pode existir FORA desta tabela — e canária que a tabela não lista é canária que ninguém exige.** A `transferencia_probe` (#1991, 81f9a111c) nasceu versionada e correta, e mesmo assim ficou 1 dia invisível: quem verifica deploy lê esta tabela, e o que não está aqui não entra no veredito. Ela é a **segunda** canária da mesma edge — o par (edge, canária) é 1:N, então "a canária da `omie-analytics-sync`" é ambíguo e a `action` é quem desempata. Ao criar canária, editar esta tabela é parte da entrega, não follow-up. Inventário autoritativo: **`bun run canaria:bump`**, que responde a CONTAGEM (8 hoje) — o `git grep -n "contrato: *[\"']" supabase/functions/` acha só 7, porque é cego à `generate-tactical-plan`, que serve o marcador em `versao`. O `x` que aparece nesse grep é fixture de `assinatura-a2_test.ts`, não canária.

⚠️ **O campo nem sempre se chama `contrato` — e o verificador que assume o nome lê `undefined`.** A `generate-tactical-plan` serve o marcador em **`versao`** (`{ canary: true, versao: VERSAO, ok, resultados }`), não em `contrato`: ela ACOPLA o contrato da canária ao `VERSAO` da sonda de propósito, e um verificador que faça `contrato === 'v1.1-paginacao-eof-e-cursor'` recebe `undefined` e reprova uma canária sadia. O acoplamento é o desenho mais forte das 7, e vale copiar: sendo o mesmo símbolo, a canária **herda o gate da sonda** — o `sonda:bump` já barra a omissão, que é justamente o que falta às canárias com `contrato` literal.

⚠️ **Herdar o `sonda:bump` cobre o DIRETÓRIO da edge, não `_shared/` — e a diferença foi MEDIDA.** Sabotando a `generate-tactical-plan` sem bumpar o marcador: mexer em `plano-helpers.ts` (dentro do diretório) faz o `sonda:bump` reprovar (exit 1); mexer em `_shared/tactical-margem.ts` — a `margemConhecida` fabricando zero, que é a decisão money-path que essa canária EXISTE para atestar — passava nos **dois** gates. A causa era de DESCOBERTA, não de régua: o `canaria:bump` achava canária por regex de `contrato:` e não via essa edge, então respondia "7 conferidas" com e sem o buraco (a classe do #2363). Ele agora reconhece o marcador servido em `versao` por símbolo e resolve o literal no `versao.ts` — o marcador continua **um**, vigiado por dois gates em eixos complementares: diretório da edge (`sonda:bump`) e superfície da canária, `_shared/` incluído (`canaria:bump`). E uma edge que EMITA `canary: true` sem que o gate localize canária nenhuma agora **reprova por não conseguir medir**, em vez de seguir verde.

⚠️ **No-op por DESENHO: quando NENHUMA fixture existe, e o marcador vira a única prova.**
A armadilha acima é no-op por **acaso dos dados** (#1397: 0 conflitos em prod) e conserta-se com
fixture melhor. Há um caso em que isso é impossível: o PR cujo ganho é **proteção contra mudança
futura**, que por desenho não altera comportamento nenhum hoje — bundle novo e velho produzem
bytes IDÊNTICOS (o #1889 da paginação: o `max-rows` de prod é 1000, igual ao `PAGE` do helper).
Procurar fixture aí é procurar o que o PR garante não haver. Sobra a **sonda de versão** — e ela
só prova se o marcador for **bumpado ANTES do deploy**: marcador igual na `main` e em prod
responde a mesma string tendo o deploy acontecido ou não. **Compare `main`×prod no PRÉ-FLIGHT**;
iguais, a viagem é inverificável e o bump vira pré-requisito, não consequência. Nas 3 edges do
#1889 as três falhavam nisso, uma delas por canária NÃO-VERSIONADA (a ⚠️ #2 acima).
→ `docs/historico/deploy-no-op-por-desenho.md`

**Como o founder invoca uma probe sem terminal** (ele não tem acesso de shell ao backend): cole no **SQL Editor do Lovable** — o segredo sai do vault, nunca do chat. Trocando `url`/`action`, serve para as outras probes.

⚠️ **São DOIS blocos, e com o que está instalado fundi-los é IMPOSSÍVEL — a limitação é estrutural, não ergonômica.** O `net.http_post` só **enfileira** (`INSERT INTO net.http_request_queue … RETURNING id`); quem despacha é um **worker de fundo, em outra conexão**, que enxerga apenas linha **COMMITADA**. E o SQL Editor roda o que você cola como **UMA transação** (provado neste repo: um erro de sintaxe faz rollback do batch inteiro). Logo, dentro do mesmo bloco a requisição **ainda não saiu**, e nenhum truque contorna: `DO … PERFORM pg_sleep(20)` dorme ANTES do envio e lê zero linhas; temp table no mesmo batch idem (e num batch novo ela já morreu com a sessão); `\gset` é sintaxe do **cliente psql**, que não existe num editor web. Confirmado ao vivo 2026-08-24 — batch abortado ⇒ `http_request_queue` vazia e zero sondas disparadas. O que resolveria de fato é extensão: `http` (pgsql-http, síncrono, resposta na MESMA query) ou `dblink` (commit autônomo) — as duas **disponíveis e NÃO instaladas** neste banco, e instalar é mudança de banco em prod money-path, fora do escopo de uma receita de verificação.

**O que muda então: o `request_id` nunca passa pela mão do founder.** O passo 1 dispara **e escreve o passo 2 já pronto, com o id embutido**, numa célula única — copia-se a célula, não se lê nem se redigita número nenhum. Foi exatamente esse pulo humano que fabricou veredito em 2026-08-24 → [`sonda-request-id-a-mao.md`](../historico/sonda-request-id-a-mao.md).

```sql
-- PASSO 1 — dispara a sonda E ESCREVE O PASSO 2. Copie inteira a célula devolvida.
--   Para outra probe, troque em 3 lugares: edge_esperada, a url e o corpo (action/canary).
WITH disparo AS (
  SELECT 'omie-financeiro'::text AS edge_esperada,
         net.http_post(
           url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-financeiro',
           headers := jsonb_build_object('Content-Type','application/json',
             'x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)),
           body := jsonb_build_object('action','paginacao_probe'),
           timeout_milliseconds := 20000) AS request_id  -- EXPLÍCITO: o default de 5s mata silencioso
)
SELECT format($f$
-- PASSO 2 — espere ~5s e rode ISTO. O id já veio embutido: não há campo a preencher.
WITH alvo AS (SELECT %1$s::bigint AS id, %2$L::text AS edge_esperada),
     r AS (SELECT a.id, a.edge_esperada, h.status_code,
                  -- COALESCE: a `omie-analytics-sync` responde {success,data:{…}}; as demais no TOPO.
                  COALESCE(content::jsonb->'data', content::jsonb) AS corpo
           FROM alvo a LEFT JOIN net._http_response h ON h.id = a.id)  -- LEFT: devolve 1 linha SEMPRE
SELECT id AS request_id, edge_esperada, status_code,
       corpo->>'edge' AS edge, corpo->>'versao' AS versao, corpo->>'contrato' AS contrato,
       corpo->'probe' AS probe, corpo->'canary' AS canary, corpo->'ok' AS ok,
       (SELECT jsonb_agg(c->'caso') FROM jsonb_array_elements(corpo->'casos') c
         WHERE (c->>'ok')::bool IS NOT TRUE) AS casos_vermelhos,
       CASE WHEN corpo IS NULL                  THEN 'AGUARDE - sem resposta ainda (ou expirada: retencao ~6h)'
            WHEN corpo->>'edge' = edge_esperada THEN 'SONDA - leia versao/contrato ao lado'
            WHEN corpo->>'edge' IS NOT NULL     THEN 'ID TROCADO A MAO - respondeu OUTRA edge'
            WHEN status_code >= 400             THEN 'BUNDLE VELHO recusou na borda - nada executou'
            ELSE 'BUNDLE PRE-SENSOR - ignorou o probe e RODOU o fluxo real' END AS leitura
FROM r;
$f$, request_id, edge_esperada) AS passo_2_copie_esta_celula
FROM disparo;
```

**Por que `edge`/`versao`/`contrato` estão na projeção — e por que o `CASE` só é honesto com o id vindo do banco.** Resposta de cron **não emite `edge`**: medido nesta tabela em 2026-08-24, **159 respostas em 355 min (uma a cada ~2,2 min) e ZERO com o campo**. Na receita antiga, `edge NULL` significava DUAS coisas — "bundle pré-sensor" **ou** "li a linha de outro emissor" — e a segunda, que era a que acontecia, não tinha como se denunciar. Carregando o id por dentro do banco, a linha lida **é** a do meu request por construção: `edge NULL` volta a significar uma coisa só, e o ramo `ID TROCADO A MAO` só dispara se alguém editar o número à mão. A proteção aqui é **estrutural** (o humano saiu do caminho do id), não um check na saída — nenhuma coluna consegue acusar "você leu a linha errada" quando a linha errada é um cron mudo.

⚠️ **Por que o bloco acima carrega o id por dentro: `ORDER BY id DESC LIMIT 1` fabrica veredito NEGATIVO.** As três ⚠️ desta subseção são o histórico da receita de DOIS passos com o número copiado à mão — hoje o passo 2 nasce com o id embutido e nenhuma delas é alcançável pelo caminho principal. Continuam valendo para o **fallback manual** (célula perdida, sonda disparada por outra via) e para qualquer receita nova. Este banco recebe resposta de cron o tempo todo (só o watchdog responde a cada ~5 min, e há timestamps com DUAS respostas no mesmo microssegundo), então "a última linha" quase nunca é a sua: entre disparar e ler, um tick alheio entra na frente. Mordido ao vivo em 2026-08-23, com a receita desta seção: a sonda da `recommend` respondeu `{"ok":true,"probe":true,"versao":"v1.5-…","edge":"recommend"}` no id 58859, o `SELECT` pegou o 58858 (`{"modo":"watchdog",…}`, 41s antes) e devolveu `edge NULL, versao NULL, status_code 200` — que é **exatamente a assinatura de "bundle pré-sensor ignorou o probe e rodou o fluxo real"** (armadilha 1 abaixo). Um deploy correto lido como deploy ausente, e o desfecho seguinte é redeployar uma edge money-path à toa. O `id` de `net._http_response` **é** o `request_id` devolvido pelo `net.http_post` — filtrar por ele é determinístico e não custa nada. Sem o número em mãos, o desempate possível é `WHERE content::jsonb->>'edge' = '<nome-da-edge>'` (o campo nasceu para isso), mas ele **degrada para zero linhas** justamente no caso que mais importa — bundle velho não emite `edge` —, e zero linhas é indistinguível de "a resposta ainda não chegou": aí confirme com `SELECT max(id) FROM net._http_response` antes de concluir.

⚠️ **Número de EXEMPLO no `WHERE id =` erra CALADO — é PIOR que o placeholder.** Variante da anterior, mordida 2026-08-23/24 na MESMA verificação, e é a Lei de Ferro #5 (`zero placeholders`) pelo avesso: o `<VALOR>` não substituído falha **ruidoso** — `<nome-da-edge>` deixado na URL rendeu dois `404 {"code":"NOT_FOUND"}` do **gateway** (ids 58965/58966): 2 chamadas perdidas e **zero veredito falso**. Já a "correção" que trocou o marcador por um id PLAUSÍVEL (`WHERE id = 58967`) não falhou — devolveu uma linha REAL de outro emissor. O probe era o **58977** (`{"ok":true,"probe":true,"versao":"v1.0-prompt-invertido-cacheado","edge":"analyze-unified-order"}`, verde); o 58967 era o tick do watchdog de 01:20:00Z, e `{"modo":"watchdog","conciliacao":0,"duracao_ms":193}` projeta `edge NULL, status_code 200, versao NULL` — **byte a byte** a assinatura de bundle pré-sensor. Deploy CORRETO lido como ausente, mesmo desfecho da ⚠️ acima (redeployar edge money-path à toa), e **nada na saída denuncia** que se leu o alvo errado. Não é azar: medido nesta tabela em 2026-08-24, **198 respostas em 355 min — uma nova a cada ~1,8 min, e ZERO delas emitindo `edge`** ⇒ id vizinho é tick alheio por padrão. **Regra: em receita de verificação, o campo que o founder substitui NUNCA carrega valor de EXEMPLO** — deixe-o sintaticamente inválido de propósito (`COLE_AQUI_O_REQUEST_ID` devolve `ERROR: column "cole_aqui_o_request_id" does not exist`, que ecoa a própria instrução), ou leia pelo `edge` do corpo com o guard de zero-linhas acima. Vale para TODA receita, não só esta: `id`, timestamp, ref de projeto, nº de PR. ⚠️ **E a lição mais forte veio depois (2026-08-24): campo que o founder preenche à mão é campo que se deve ELIMINAR, não deixar inválido.** Placeholder inválido protege contra o esquecimento, nunca contra a substituição ERRADA — o número plausível continua entrando. Quando o valor pode ser carregado pelo próprio banco (aqui, o `format()` que escreve o passo 2), carregue: some-se a classe inteira em vez de sinalizá-la. → [`sonda-request-id-a-mao.md`](../historico/sonda-request-id-a-mao.md) ⚠️ **"Inválido" é a regra do bloco que só LÊ** — no bloco que DISPARA (lote, abaixo) o placeholder é VÁLIDO e a trava real vai no `CASE`: lá o inválido aborta o batch inteiro por rollback, o que protege por ACIDENTE e mata a leitura junto. O eixo não é a sintaxe, é o que o campo errado CUSTA: numa leitura, ler a linha de outro emissor; num disparo, executar o efeito.

⚠️ **Edge NOVA nasce fora do radar, e nenhum gate de sonda reclama.** O universo de `sonda:bump` e
`sonda:fingerprint` são as edges **instrumentadas**, e o denominador de `pendencias:deploy` sai do
**mapa commitado** — quem nunca entrou na lista não reprova, some. A `analytics-outbox-drain` (#2035)
passou assim e o deploy dela só se provou por arqueologia (N1 + uma string de erro que estava no corpo
por acaso). Ao criar edge com cron próprio, a régua barata é conferir se ela **aparece** em
`bun run pendencias:deploy`; e se ela é chamada por `net.http_post`, ecoe `versao`/`edge`/`fonte` em
TODA resposta — o corpo já cai em `net._http_response`, e o N3 passivo sai de graça. →
`docs/historico/verificar-sonda-versao.md` §14

#### Sondar VÁRIAS edges numa tacada (leva inteira) — e as 3 armadilhas do SQL Editor

Uma leva tem 5–10 edges, e repetir o par disparo/leitura por edge convida ao erro de trocar o `request_id`
entre uma e outra. O padrão é disparar todas com `net.http_post` sobre um `VALUES` de nomes e agregar o par com
`jsonb_object_agg(edge, request_id)::text` — e, desde 2026-09-06, **esse agregado não é mais ENTREGUE**: ele é
interpolado por `format()` no texto do passo seguinte, que sai pronto numa **célula única**. Copia-se a célula,
não o número. É a mesma correção do bloco de UMA edge acima, pela mesma razão
([sonda-request-id-a-mao.md](../historico/sonda-request-id-a-mao.md)), e os DOIS blocos continuam dois pela
mesma imposição do `pg_net`: o `http_post` só ENFILEIRA e o worker de fundo só enxerga linha COMMITADA,
enquanto o SQL Editor roda o batch inteiro como UMA transação. Medido 2026-08-24 sondando a oitava leva
(#1937); `format()` provado contra prod em 2026-09-06 (#2278).

⚠️ **Pelo `db:aplicar` a célula NÃO volta — o passo vem por NOTICE, no log.** O executor roda o arquivo
dentro do `aplicar_sql()`, por `EXECUTE`, que descarta o resultado do SELECT (2 sessões seguiram o
cabeçalho antigo até um log vazio, #2578/#2593). Desde 2026-09-27 o bloco de disparo repete o texto
num NOTICE entre `SONDA_PASSO_<n>_INICIO`/`_FIM`, e o próprio cabeçalho traz o `awk` que o extrai do
`log: …` para o `psql-ro`. Log de `--ensaio` não serve: o ROLLBACK desfez o disparo e aquele passo
fica em AGUARDE para sempre. → [sonda-passo-seguinte-pelo-db-aplicar.md](../historico/sonda-passo-seguinte-pelo-db-aplicar.md)

⚠️ **A leitura NÃO pede mais o `request_id` colado — ela acha a linha pelo ECO do slug.** A resposta da
sonda carrega o próprio nome no corpo (`criarRespostaSonda` devolve `{ok, probe, versao, edge, fonte}`),
então o passo de leitura procura, dentro de uma janela curta, a resposta que diz ser daquela edge. A
colagem à mão era um passo que simplesmente **não acontece**: em 2026-08-30, verificando
`generate-bundle-argument`, o disparo tinha funcionado (4 respostas HTTP 200 em `net._http_response`) e o
veredito saiu `SEM ID — esta edge não saiu no JSON colado (bloco errado, ou trava fechada)`. Honesto, e
ainda assim um round-trip inteiro com o founder por um deploy que já estava no ar. O `jsonb_each_text('{}')` VAZIO
sobrevive no bloco standalone do `--so-leitura` — o caminho do eco, que o agente roda sozinho. No passo que o
disparo ESCREVE, ele já vem preenchido, e é por isso que esse passo é estritamente melhor: o que o eco não
alcança (bundle PRE-SENSOR e recusa HTTP, que respondem sem eco do slug) tem id e sai DETERMINADO — em vez de
cair no INDETERMINADO junto com "não disparou" (ver os dois guards abaixo).

⚠️ **O casamento exige `probe = 'true'`, não só o slug — senão ele lê a linha do CRON.** Medido em prod
2026-08-30: a `analytics-outbox-drain` gravou **72** respostas em 6h com `{"edge":…,"versao":…}` e **sem**
`probe` (é o cron dela, de 5 em 5 minutos), contra 5 respostas de sonda. Casando só pelo slug, o `LIMIT 1`
escolhe a linha do cron, cujo `probe` é nulo, e o veredito cai no `ELSE`: **"BUNDLE VELHO" citando a versão
CERTA** — falso NEGATIVO fabricado a partir da linha de outra execução, e o desfecho é redeployar à toa.
Provado com as duas consultas lado a lado: `só-slug` devolveu a resposta 64047 (`probe` ausente),
`slug+probe` devolveu zero. E o `ORDER BY` precisa do desempate por `id`: em prod as respostas 64031 e
64032 têm `created` **idêntico ao microssegundo**, então `ORDER BY created DESC` sozinho deixa a escolha
para o plano, não para o dado.

⚠️ **Janela curta é obrigatória, e ausência de linha é `INDETERMINADO` — nunca "bundle velho".** Sem a
janela, uma sondagem ANTIGA da mesma edge (o `pg_net.ttl` guarda 6h) seria lida como veredito de AGORA —
o guard do #2079. Padrão 20 min, teto 120 (`--janela=<min>`); querer a janela inteira do TTL é querer a
irmã PASSIVA, `bun run pendencias:deploy`, que já trata "não observada" como ausência de dado. E o que o
eco **não** alcança: bundle PRÉ-SENSOR (HTTP 200 rodando o fluxo real) e recusa HTTP (>=400) respondem
**sem** eco do slug, então caem em `INDETERMINADO` junto com "não disparou" e "ainda não chegou". O ramo
nomeia as três causas em vez de escolher uma — contar as respostas sem eco na janela **não** as separa,
porque a janela é cheia de cron alheio. Quem separa é o `request_id` do disparo, e é só para isso que a
colagem continua existindo.

**A divisão de trabalho que sai daí — o founder dispara, o agente lê.** Só o disparo precisa dele: lê
`vault.decrypted_secrets` e faz INSERT via `net.http_post`, e o wrapper read-only recusa os dois
(`permission denied for schema vault`, `cannot execute INSERT in a read-only transaction` — provado
2026-08-30). A leitura é `SELECT` em `net._http_response`, que o `psql-ro` serve. Os recortes são flags,
e a numeração dos passos é **absoluta** nos dois lados, para founder e agente nomearem a mesma coisa:

```bash
bun run sonda:sql --so-disparo <edge>…                                           # cole ISTO no SQL Editor do Lovable
bun run sonda:sql --so-leitura <edge>… | ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1   # e leia o veredito você mesmo
```

**Não digite esse SQL: gere-o.** `bun run sonda:sql <edge>… [--caro=<edge>,…]` lê o `VERSAO` de cada
`supabase/functions/<edge>/versao.ts` **e o fingerprint de `_shared/sonda-fingerprints.ts`**, e emite
os quatro blocos prontos (disparo + leitura das baratas; disparo travado + leitura das caras). A
lista `esperado(edge, versao_esperada, fonte_esperada)` transcrita na unha é o buraco que ele fecha:
**marcador digitado errado produz veredito FALSO** — "BUNDLE VELHO" numa edge que está no ar (e o
desfecho é redeployar edge de money-path à toa), ou o inverso. Edge sem `versao.ts` **ou fora do
mapa de fingerprints** derruba a geração inteira (nada de SQL parcial em silêncio), e `--caro` que
não casa um nome da leva também — o typo deixaria a edge cara no bloco SEM trava.

⚠️ **E "o repo" pode ser um checkout VELHO — o gerador confere isso ANTES de emitir SQL.** Ler a
fonte da verdade do disco só é melhor que a memória do operador se o disco estiver na versão que a
produção serve: o Lovable deploya a **`main`** (o mesmo eixo do #2123, que aqui o gerador não
aplicava a si próprio). **Medido 2026-09-05:** worktree dois merges atrás emitiu
`versao_esperada = v1.5-custo-portal-rpc-cas` para `enviar-pedido-portal-sayerlack`; a main já
estava em `v1.7` (#2194/#2198) e a edge no ar respondeu `v1.7` ⇒ o veredito seria **"BUNDLE VELHO
SERVINDO" numa edge recém-deployada** — falso NEGATIVO, e o desfecho é redeployar money-path à toa.
Só não saiu errado porque o request tinha 37 min e o guard temporal do #2079 devolveu
`INDETERMINADO` antes da comparação: **acidente, não desenho**. Hoje `sonda:sql` faz
`git fetch origin main` e compara a fatia que vira o `esperado(...)` (o `versao.ts` de cada edge
**pedida** + `_shared/sonda-fingerprints.ts`) contra `origin/main`; divergiu — ou não existe lá,
que é bump ainda não mergeado — **aborta sem emitir SQL**, nomeando os arquivos e o
`git fetch origin && git merge --ff-only origin/main`. O `fetch` é do script porque comparar contra
a `origin/main` **em disco** é o mesmo defeito um nível acima (medido: fetch 0,9 s, `git show`
0,03 s). Offline, `--sem-rede` pula **só o fetch** — a comparação continua, e o SQL sai com a idade
do ref no topo. Detalhe e a decisão sobre "não consigo consultar":
[sonda-le-worktree-defasado.md](../historico/sonda-le-worktree-defasado.md).

**E a allowlist do cron também vem da REF — a classe reincidiu nos DOIS sensores (2026-09-10).** A
recusa do bloco legado (`guardEfeitoLegado`: edge com relé não leva `POST {"probe":true}` direto) e o
guard de intrusos do `pendencias:deploy` liam `SONDA_CRON_ALVOS` do **disco**. Worktree atrás da main
⇒ num, a recusa sumia calada (fail-OPEN); no outro, saía `UPDATE … ativo = false` numa edge aprovada.
Hoje os dois leem `origin/main:_shared/sonda-cron-alvos.ts` pelo parser compartilhado
(`scripts/lib/sonda-cron-allowlist.ts`, AST do TS — regex aprovaria slug citado em comentário); falha
de leitura é MECÂNICA (`ALLOWLIST_ILEGIVEL`), nunca lista vazia, que desligaria o guard para todas; o
disco só NOMEIA a defasagem (`ALLOWLIST_DEFASADA` + N commits atrás/à frente). **Assinatura da classe
e o gate:** importador novo de `_shared/sonda-cron-alvos` em `scripts/`/`db/`/`.claude/` reprova em
`scripts/gate-allowlist-sonda-da-ref.test.ts` — quem decide contra a ref usa a lib; quem lê disco ×
disco entra na lista de permitidos com o porquê escrito.

**QUEM entra no `--caro` é MEDIDO, não presumido — o critério é o EFEITO, não a FORMA do handler.**
Regra curta: edge que **não escreve nem chama serviço externo** no fluxo real é BARATA, e o pior
caso de sondá-la com bundle pré-sensor é computar e devolver. O proxy "a edge despacha por
`body.action`?" está **REPROVADO** — marcou `fin-valor-cockpit`, que não escreve nada, como cara
(`ausente ≠ zero` aplicado à forma do handler: o `default:` que recusa prova que AQUELE caminho é
inócuo, a ausência de dispatch não prova o contrário). O `grep` de triagem, as duas armadilhas que
invertem a leitura (`fetch(` de GET de auth não é efeito; `.delete(` casa com `Set.delete` do JS) e
o eixo reversibilidade/alcance ficam na **escada de edge** da skill `lovable-deploy-verify` —
**cópia única de propósito**, porque só lá o critério é EXECUTADO pelo gate, que extrai o grep da
própria skill e o roda contra as edges-exemplo
(`.claude/skills/lovable-deploy-verify/evals/criterio-caro-eval.sh`).

⚠️ **O veredito julga o `fonte`, não só o `versao` — e o ramo `DEPLOY PARCIAL` vem ANTES do de
confirmação.** O `versao` sai do `versao.ts` da PRÓPRIA edge: um deploy que suba `index.ts` +
`versao.ts` e deixe `_shared/sonda-fingerprints.ts` para trás (o risco do Passo 3 da skill
`lovable-deploy-verify` — prompt que nomeia poucos arquivos) responde `versao` **certo** e
`fonte: "nao-mapeada"`. Julgando só pelo `versao`, isso saía como **'DEPLOY CONFIRMADO'**: falso
POSITIVO num money-path, a classe estritamente pior, porque **encerra** a verificação. Confirmação
exige os dois campos batendo; `fonte` ausente é ramo próprio, e a dúvida cai sempre no lado que
manda olhar de novo. Testes: `scripts/sonda-versao-sql.test.ts` (as falsificações GÊMEAS sabotam o
`versao.ts` e a entrada do mapa, e exigem que o valor velho suma do SQL) +
`scripts/mutcheck.d/sonda-versao-sql.mut`, que no CI prova que a suíte **pega** a trava trocada por
`WHERE`, o `LEFT JOIN` virado `JOIN`, o marcador/fingerprint hardcoded, o ramo `DEPLOY PARCIAL`
neutralizado, o `AND fonte = fonte_esperada` dispensado do `DEPLOY CONFIRMADO` — e, desde a leitura sem
colagem, o casamento sem `probe:true`, a janela alargada, o teto da janela removido, o `LIMIT 1` sem
desempate e o `INDETERMINADO` trocado por veredito negativo.

⚠️ **HTTP 401 é o ÚNICO 4xx ambíguo — tem ramo próprio, e o veredito determinado exige um controle
de CREDENCIAL cruzado na mesma consulta.** Um 404 diz "não há edge servida nessa URL"; um 401 tem
DUAS causas que o dado **não separa**: (a) bundle **pré-sonda** que ignorou o `{"probe":true}`, caiu
no gate JWT e recusou, ou (b) **`CRON_SECRET` ausente/errado no vault**, com `authorizeCronOrStaff`
recusando o header. Nos dois casos `versao` vem NULL e o status é 401. O ramo antigo (`versao IS NULL
AND status_code >= 400 → 'BUNDLE VELHO … NADA executou'`) lia os dois como (a): **falso negativo
confiante**, cujo desfecho é redeployar edge que já está no ar — `ausente ≠ zero` na dimensão
CREDENCIAL, irmão exato do guard temporal do #2079 (`verify-edge-eco.sh`), onde tick pré-merge lido
como pendência produzia o mesmo erro. Agora o bloco carrega DOIS controles, e **quem decide é o ATIVO**
(`controle_ativo`, desde 2026-09-09): ele conta, entre os `request_id` **desta leva**, as respostas
com **identidade verificada** — eco de sonda com `versao` E `fonte` iguais às esperadas (na canária,
`canary:true` + o marcador). Uma dessas basta: o `fonte` é o sha256 do arquivo servido, logo o bundle
no ar é VERBATIM o do repo; no repo o gate autentica antes de responder (imposto por
`bun run sonda:autentica`); e o `request_id` amarra a resposta a ESTE disparo. Só então o 401 vira
`'BUNDLE VELHO (pre-sonda)'`. Sem testemunha o veredito é **`INDETERMINADO`**, nunca "bundle velho":
fail-CLOSED, como o `CONTROLE_CRUZADO_NAO_OBSERVADO` do `verify-edge-escrita.sh`.
⚠️ **2xx CRU não é testemunha** — `monthly-report@ef08dddd2` é um bundle histórico que responde 200 a
qualquer POST ignorando a credencial; contá-lo seria fail-OPEN (parecer Codex, 2026-09-09).
O `controle_credencial` (histórico: **≥10 2xx e ZERO 401** de FORA da leva em 6h, excluindo-a por
`NOT EXISTS`, porque `NOT IN` seria NULL-blind com a trava fechada) continua **exibido como
contexto** e não condiciona ramo nenhum: ele é populacional e não sabe QUAL credencial autenticou o
que contou — com header errado, a leva inteira toma 401, fica fora da contagem dele, e ele avaliza um
transporte quebrado. O piso segue valendo como **denominador** do contexto: com 1–2 respostas,
"nenhum 401" não distingue secret bom de ninguém-bateu-na-porta. Nasceu de o
desempate ter sido feito **à mão, fora da ferramenta**, ao verificar `generate-bundle-argument`
(#2101) — ferramenta que depende de o operador lembrar é a armadilha da sentinela não-exclusiva.
Provado **EXECUTANDO** em `.claude/skills/lovable-deploy-verify/evals/sonda-veredito-401-eval.sh`
(Postgres efêmero, 8 cenários + 6 sabotagens): casar string ficaria verde justamente quando a ordem
dos `WHEN` está errada, e `NULL > 0` não é falso — é NULL.

⚠️ **O que esse controle NÃO fecha — e está escrito no próprio SQL:** ele é **populacional**, conclui
"o secret está sendo aceito" a partir de tráfego que passou. Se o `CRON_SECRET` foi trocado **há
poucos minutos** e **nenhum cron rodou desde a troca**, os 2xx da janela foram feitos com o secret
ANTIGO e o controle avaliza indevidamente. O ramo **estreita** muito o erro (antes ele era
incondicional), não o elimina; na próxima execução dos crons a recusa vira 401 e o controle se
desqualifica sozinho. Regra prática: **se você acabou de mexer no vault, leia o veredito determinado
como INDETERMINADO.**

- ⚠️ **O JSON colado aqui era o análogo do `request_id` do bloco de cima — MIGRADO em 2026-09-06 (#2278).** O
  passo 1 (e o 3) agora terminam em `format($sonda$…$sonda$, m.ids)`: devolvem o passo 2 (e o 4) já escrito, com o
  mapa `edge→id` dentro, e nenhum identificador passa pela mão. **Mas o `LEFT JOIN` da bullet abaixo continua
  obrigatório, e por um motivo que a migração NÃO cobre:** a célula é copiada por uma pessoa, e uma célula de
  OUTRA leva (ou de outra sessão) tem mapa VÁLIDO com os nomes errados. Falsificado contra prod em 2026-09-06
  trocando o mapa por `{"edge-de-outra-leva": 71275}`: a leitura devolveu **as 2 edges esperadas** com
  `INDETERMINADO`, não zero linhas. O que a migração fecha é o dígito redigitado; o que o `LEFT JOIN` fecha é o
  blob inteiro trocado — classes diferentes, guards diferentes. ⚠️ E `format()` obriga a **escapar `%` como
  `%%`** no corpo embutido (senão `%` vira diretiva) e a conferir o dollar-quoting: o gerador escapa o corpo
  ANTES de inserir o `%1$L` (na ordem inversa o próprio placeholder viraria `%%1$L`) e ABORTA se o texto contiver
  a tag `$sonda$`, que encerraria a string no meio e emitiria um passo truncado.

- ⚠️ **A trava do bloco perigoso tem de ser `CASE`, NÃO `WHERE`.** Quando parte da leva só pode ser sondada
  DEPOIS do deploy confirmado (bundle pré-sensor ignora o `probe` e dispara o run), a tentação é
  `... FROM alvos, guard WHERE guard.confirmei = 'sim'`. **Isso não protege**: o Postgres avalia a projeção
  independentemente do filtro, e o `http_post` sai do mesmo jeito. Falsificado nos dois sentidos com
  `1/(length(edge)-1)` no lugar do post: sob `WHERE` explode com a trava FECHADA (avaliou), sob
  `CASE WHEN guard.confirmei = 'sim' THEN net.http_post(…) END` só explode com ela ABERTA. Guard por `WHERE`
  aqui é teatro — a classe "sonda de script destrutivo é fail-CLOSED" aplicada ao SQL. ⚠️ E o `WHERE`
  é dependente de PLANO: na forma SIMPLES (projeção sem agregação) ele filtra antes e parece proteger —
  quem testar a trava assim lê "seguro" e leva para produção o bloco agregado, que é onde ela falha
  (4 formas medidas em `docs/historico/deploy-no-op-por-desenho.md`).
- ⚠️ **Id que aponta para resposta que NÃO é sonda sai como "BUNDLE VELHO" com a versão CERTA.** Achado ao
  falsificar a migração contra prod (2026-09-06): apontado para a resposta 71275 — o cron da
  `analytics-outbox-drain`, que ecoa `edge`/`versao`/`fonte` e **não** ecoa `probe` —, o `CASE` caía no `ELSE` e
  imprimia `BUNDLE VELHO — respondeu versao=v1.1-…` com versão e fonte IDÊNTICAS às esperadas. É o falso
  NEGATIVO da armadilha do casamento só-por-slug, entrando pelo caminho dos `ids` (o `LATERAL` do eco já filtra
  `probe = 'true'`; o `LEFT JOIN` pelo id não filtrava nada). O ramo `NAO E RESPOSTA DE SONDA` fecha isso, e vem
  **antes** do `? 'fonte'`: um cron que ecoe `versao` sem `fonte` sairia como `PRE_SONDA_FONTE`, que nomeia
  "bundle anterior ao #1998" — causa errada, mesma classe.
- ⚠️ **A leitura tem de partir da lista canônica de edges, não dos ids.** Com `FROM ids JOIN esperado`, colar
  o JSON do bloco errado devolve **zero linhas** — e zero linhas lê-se como "nada a reportar", não como erro.
  Inverta (`FROM esperado LEFT JOIN ids`) e dê um ramo próprio ao id ausente: toda edge esperada aparece
  SEMPRE, e a sem id se acusa. Mesmo motivo do `LEFT JOIN` contra `net._http_response`: sem ele, "a resposta
  ainda não chegou" e "veredito negativo" ficam indistinguíveis.
- ⚠️ **Placeholder que quebra o batch não é proteção — é sorte.** Um `'<COLE_AQUI>'::jsonb` literal aborta com
  `22P02 invalid input syntax for type json`, e o SQL Editor faz **rollback do batch inteiro**; como o `pg_net`
  só envia após o COMMIT, nada é disparado (confirmado ao vivo em 2026-08-24: `http_request_queue` vazia e
  zero respostas de sonda, com a tabela viva e recebendo cron). Foi o erro que salvou a viagem — mas depender
  disso é depender de o founder colar o arquivo INTEIRO e de o Editor abortar no ponto certo. Use um
  placeholder VÁLIDO (`'{}'::jsonb`, que cai no ramo "sem id") e ponha a trava real no `CASE` acima. Com o mapa
  embutido o bloco que dispara não tem mais campo de ids nenhum: o **único** campo que o founder toca ali é a
  trava `'nao'` → `'sim'`, e ela é válida por construção — o `'{}'` continua vivo no bloco standalone do
  `--so-leitura`, que é onde o placeholder ainda existe.
- **Distinga rejeição de execução no veredito.** `status_code >= 400` sem `versao` é bundle velho que
  **recusou** o request (401 do gate de JWT na `ai-ops-agent`, 400 do `default` na `sync-reprocess`) —
  nada executou. Só `200` sem `versao` é "ignorou o `probe` e RODOU o fluxo real". Um veredito que junta os
  dois manda investigar efeito colateral que não houve.
- **`net._http_response` retém ~6h** (medido 2026-08-24: 195 linhas, 04:10→10:05 UTC). Sonde e leia na mesma
  sessão; expirada a linha, o `LEFT JOIN` devolve "aguarde" para sempre e a ambiguidade volta.

Verde = `status_code 200` **E** `canary true` **E** `contrato` batendo com a tabela acima **E** `ok true` **E** `casos_vermelhos NULL` (os cinco, não só o `ok`). `400` com `"Ação desconhecida"` = **bundle velho**, a probe não subiu — e a lista `acoes_disponiveis` da resposta é a confirmação (não cita a action nova). ⚠️ Probe é **dry-run**: se um dia uma delas abrir linha em `fin_sync_log`, ela fabrica frescor — `_data_health_compute` e `fin_calcular_confiabilidade` leem essa tabela **sem filtrar `action`** (só o `fin_sync_heartbeat` filtra). No `omie-financeiro` isso é o `PROBE_ACTIONS` → `logId=""`, pinado no `edge-money-path-invariants`.

#### O CUSTO da sonda, edge a edge — a triagem que decide `--caro` (2026-09-04)

O `sonda:sql` aceita `--caro=<edge>,…` e o doc só registrava **uma** decisão ("das 7 daquela leva, só
a `sync-reprocess` é barata"). Quem chega depois refaz a leitura de cabo a rabo, ou — pior — chuta
pelo nome. Triadas as **25 edges mapeadas que não responderam** numa janela de `pg_net.ttl`, lendo o
`index.ts` de cada uma: **5 baratas, 20 caras**.

A pergunta da triagem é sempre a mesma: *se o bloco de sonda não existisse, o que este handler faria
com um body `{"probe": true}`* — ou seja, sem `action` e sem os demais campos?

**Baratas — o bundle velho recusa antes de qualquer efeito:**

| edge | o que barra |
|---|---|
| `conciliar-pedido-portal` | 400 `pedido_id inválido` (`Number(undefined)` não é inteiro) |
| `analyze-unified-order` | 401 do gate `Bearer` antigo; passando, 400 por falta de `text`/imagem antes da Anthropic |
| `omie-nfe-recebimento` | 401 do gate staff (JWT) — **rigor feito no pai da sonda** (2026-09-06, `a086cc60a^`): `Authorization` sem `Bearer ` → 401 nas linhas 342-344, ANTES do `req.json()` da linha 378 — o bundle pré-sonda nem lê o corpo |
| `omie-nfe-webhook` | 401 do gate `x-webhook-secret` |
| `process-nfe` | 401 (`Bearer` + `getUser`); `nf_number` obrigatório barraria em seguida |

⚠️ **Quatro das cinco recusam com 401 — que é o único 4xx ambíguo** (bundle pré-sonda *ou*
`CRON_SECRET` errado). O bloco gerado já cruza o `controle_credencial` e responde `INDETERMINADO`;
só a `conciliar-pedido-portal` devolve um 400 inequívoco. "Barata" aqui quer dizer **segura de
disparar**, não **conclusiva**.

✅ E as cinco **são sondáveis**: o gate que protege a sonda é `authorizeCronOrStaff`, que aceita
`x-cron-secret`. Em `omie-nfe-recebimento` e `omie-nfe-webhook` isso é DELIBERADO — a sonda tem gate
**próprio**, porque atrás do gate da edge (JWT staff / webhook-secret, que o Omie e o SQL Editor não
emitem) ela seria inalcançável por quem precisa dela.

**Caras (20) — não sonde:** `algorithm-a-audit`, `calculate-scores`, `carteira-positivacao-snapshot`,
`carteira-rebuild`, `disparar-pedidos-aprovados`, `gerar-pedidos-diario`, `monthly-report`,
`omie-nfe-reconcile`, `omie-sync-ctes-recebidos`, `omie-sync-nfes-recebidas`,
`omie-sync-pedidos-compra`, `omie-sync-sku-items`, `omie-sync-status-produtos`,
`omie-sync-vendas-items`, `pedido-programado-enviar`, `reposicao-depara-sayerlack-auto`,
`sayerlack-captura-precos`, `scoring-recalc-batch`, `tactical-plans-batch`, `visit-score-recalc-batch`.

🔴 **O padrão que faz uma edge ser cara quase nunca é `switch(action)` sem `default` — é o DEFAULT
que transforma "sem parâmetro" em ação real.** `body.empresa ?? "OBEN"`, `?? "ALL"`, `dias = 30`,
`resolverEmpresas(null) → ["OBEN"]`: o corpo `{"probe":true}` não tem nenhum campo, e é exatamente
por isso que o caminho padrão dispara inteiro. Os dois piores: `monthly-report`, onde
`send_email !== false` é **true** por omissão e `user_id` ausente significa **todos** (a sonda
manda e-mail de verdade para a base); e `pedido-programado-enviar`, onde a falta de `envio_id` cai
no ramo cron e processa **todos os envios agendados do dia**. Ao triar, procure `??`, `||` e default
de destructuring ANTES de procurar o `default:` do switch.

**12ª leva, triada na mesma régua (2026-09-05).** A triagem de cada uma fica no cabeçalho do
`versao.ts` dela, junto do `EFEITO` — este é o resumo para escolher o `--caro`:

| edge | bundle PRÉ-sensor com `{"probe":true}` | veredito |
|---|---|---|
| `omie-sync` | sem `action`, o `switch` cai no `default:` 400 `Ação não reconhecida` | barata, **inequívoca** |
| `omie-malha-sync` | `action` ausente vira o `"probe"` DELA: `ListarEstruturas` p.1, 2 registros, read-only | barata, inequívoca |
| `omie-aplicar-parametros` | `ids` vazio → 400 `ids vazio`, antes dos secrets e de toda escrita | barata, inequívoca |
| `omie-webhook` | gate `x-webhook-secret` → 401 | barata, **ambígua** (cruze `controle_credencial`) |
| `omie-nfe-recebimento-sync` | **não lê o corpo** — cai direto no laço de sync de todas as credenciais | **CARA** |
| `omie-sync-metadados` | sem `accounts`, o default é as DUAS contas → sync inteiro + carimbo em `sync_state` | **CARA** |
| `pedido-programado-extrair` | falta `pedido_programado_id` → 400 antes do Storage, da Anthropic e do delete | barata, inequívoca |
| `cmc-snapshot-backfill` | `account` fora de `CONTAS_VALIDAS` → 400 antes do Omie e do upsert | barata, inequívoca |
| `process-recurring-orders` | **não lê o corpo** — executa o tick inteiro; cria `orders` E avança `next_order_date` | **CARA** (a pior) |

Confirma o padrão do bloco vermelho acima: nenhuma das três caras é `switch` sem `default` — **duas
não leem o corpo NENHUM** (`omie-nfe-recebimento-sync`, `process-recurring-orders`) e a terceira tem
`?? ["vendas","colacor_vendas"]`. Procure o default — e a ausência de leitura de corpo — ANTES do switch.

⚠️ **A triagem lê o `index.ts` ATUAL descontando o bloco de sonda — é uma APROXIMAÇÃO do bundle
velho, não o bundle velho.** Para rigor, confirme o guard no pai
(`git show <sha-da-sonda>^:supabase/functions/<edge>/index.ts`); foi feito só na `process-nfe`. O
erro possível é conservador nas que dependem de gate (um 401 a mais), mas não é nulo: guard que
NASCEU com a fatia da sonda faria uma "barata" ser cara no bundle que está no ar.

### Assinatura no PRÓPRIO log da edge — N3 retroativo, sem canária e sem sonda

Terceiro caminho, e o mais barato quando existe: **a edge que ESCREVE numa tabela já carrega a
prova do que ela é**. Se o defeito corrigido deixava rastro nos dados que a edge grava, a versão
se prova por SQL — sem canária, sem sonda, sem `?canary=1`, sem o founder chamar nada, e
**retroativamente** (serve para deploy que já aconteceu, inclusive um que ninguém verificou na
hora). Diferença para as duas outras: canária e sonda exigem CÓDIGO na edge, escrito ANTES do
deploy; esta não exige nada — só que o defeito tenha uma testemunha na tabela de saída.

**Como achar a assinatura.** Pergunte: *que valor o código VELHO gravava e o NOVO não pode
gravar?* Não serve um valor que os dois possam produzir. Tem de ser um estado que a correção
torna IMPOSSÍVEL.

**Caso que a fundou (`recommend`, 2026-08-21, PR #1836).** As seis leituras não paginavam, então
o custo de ~73% dos candidatos ficava fora da página do PostgREST e a edge gravava
`recommendation_log.cost_source = 'UNKNOWN'`. Depois da paginação, produto **que tem custo
cadastrado** não pode mais sair UNKNOWN. Duas queries fecharam:

```sql
-- (1) O defeito, medido no PRODUTO: o custo existia e a edge não via.
SELECT count(*) FILTER (WHERE rl.cost_source='UNKNOWN')                            AS unknown,
       count(*) FILTER (WHERE rl.cost_source='UNKNOWN' AND pc.product_id IS NOT NULL) AS unknown_mas_tem_custo
FROM recommendation_log rl LEFT JOIN product_costs pc ON pc.product_id = rl.product_id
WHERE rl.event_type='impression';        -- 283 UNKNOWN, dos quais 279 (98,6%) TINHAM custo

-- (2) A linha de base POR CHAMADA, que é o que dá poder estatístico ao veredito.
SELECT date_trunc('minute',created_at) chamada, count(*) n,
       count(*) FILTER (WHERE cost_source='UNKNOWN') unk
FROM recommendation_log WHERE event_type='impression' GROUP BY 1 ORDER BY 1 DESC LIMIT 10;
-- 9 chamadas históricas: 60–100% UNKNOWN · 1ª chamada pós-deploy: 0 de 5
```

⚠️ **A linha de base é obrigatória, e é POR CHAMADA.** "0 de 5 UNKNOWN" não significa nada sozinho
— é a regra do denominador de novo. Contra uma base de 60–100%, um 0/5 seria sorte de ~1% no
melhor caso e ~0,001% no típico; contra uma base de 10%, não provaria coisa alguma. Agrupe por
chamada (as impressões de uma mesma chamada **não são independentes** — mesmo catálogo, mesmo
cliente, mesma página truncada), e diga o tamanho da amostra no veredito.

⚠️ **Descarte o confundidor antes de concluir.** "Caiu o UNKNOWN" também aconteceria se alguém
tivesse feito backfill de `product_costs`. Foi a query (1) que eliminou isso: os UNKNOWN antigos
**já tinham** custo no banco — o dado existia, a edge é que não alcançava.

### Assinatura de GATE — quando a sonda EXISTE mas está FECHADA para você

Quarto caminho, e o que resolve o impasse que a própria sonda criou: desde o #1877 ela exige
credencial (`authorizeCronOrStaff`), então quem não tem JWT de staff **não consegue mais ler a
versão** — o agente inclusive, que só tem `claude_ro` no banco e nenhuma credencial de edge. Mas
**um gate que RECUSA também informa**: cada gate erra com a sua própria string, então a mensagem de
recusa é uma assinatura de versão. Não precisa de credencial, nem de canária, e serve retroativo.

**Como achar a assinatura.** Uma string de erro que a versão NOVA emite e a VELHA **não podia**
emitir. Status HTTP não serve (401 é 401 nas duas) — tem de ser o CORPO.

**Caso que a fundou (`recommend`, 2026-08-22, #1876 + #1877).** Quatro chamadas, zero credencial:

| chamada | HTTP | corpo | quem respondeu |
|---|---|---|---|
| edge **inexistente** | 404 | `{"code":"NOT_FOUND"}` | **gateway** — prova que ele não valida JWT |
| `recommend`, **sem** `Authorization` | 401 | `{"error":"Não autorizado"}` | gate do handler (pt-BR) |
| `recommend`, `{}` + `Bearer x` | 401 | `{"error":"Token inválido"}` | gate do handler (pt-BR) |
| `recommend`, `{"probe":true}` + `Bearer x` | 401 | `{"error":"Unauthorized"}` | `authorizeCronOrStaff` (en) |

A quarta decide — mas **só depois de três descartes**:

1. **o gateway não é a origem**: a chamada à edge inexistente voltou 404, logo ele roteia sem
   validar JWT (se voltasse 401, nada abaixo valeria — a edge nem teria rodado);
2. **a edge está executando**: as outras duas respostas são em português, dos gates internos dela;
3. **a versão velha não podia emitir aquilo**: no bundle anterior `{"probe":true}` retornava
   **200 + versão incondicionalmente**, e a string `"Unauthorized"` não existe em `index.ts` nenhum
   (velho nem novo) — só pode vir de `_shared/auth.ts`, chamado no caminho da sonda **apenas a
   partir do #1877**.

⚠️ **Sem os três descartes isto é adivinhação.** Um 401 sozinho é compatível com "gateway barrou",
"edge não existe" e "gate velho barrou". A conclusão vem do CONJUNTO de respostas DISTINTAS, não de
uma. E confira a string velha com `git show <commit-velho>:<arquivo>`, nunca de memória — o ponto
inteiro é provar que a versão anterior era incapaz daquela saída.

⚠️ **Isto prova o BUNDLE, não o seu arquivo.** "Meu PR está no ar" é conclusão TRANSITIVA: o commit
cuja assinatura você viu precisa ter o seu como ancestral **e** carregar o seu símbolo. Confirme os
dois (`git merge-base --is-ancestor` e `git show <commit>:<arquivo>`), e confirme que ninguém tocou
o arquivo entre eles — a reversão do Lovable (seção abaixo) é exatamente esse risco.

⚠️ **A assinatura é POR VERSÃO — e é isso que a torna útil.** Horas depois da medição acima, o
#1882 moveu a sonda para ANTES do gate de `Bearer ` do handler, e a MESMA chamada (`{"probe":true}`
**sem** `Authorization`) passou de `{"error":"Não autorizado"}` (v1.3) para `{"error":"Unauthorized"}`
(v1.4). Foi exatamente assim que o deploy do #1882 se provou: **a técnica flagrou a troca de versão
ao vivo**, sem credencial e sem ninguém avisar. A consequência prática, porém, é que a tabela acima
descreve o `v1.3` e não uma constante do sistema — levante a SUA assinatura com
`git show <commit>:<arquivo>` a cada uso, nunca copie a tabela.

**A PROMOÇÃO: com marcador EXPLÍCITO no corpo do erro, os três descartes caem (2026-08-28, #2063).**
A tabela acima infere a versão de uma string **acidental** — daí exigir os três descartes e
envelhecer a cada fatia. O #2063 fez o oposto por desenho: o helper `jsonRes` anexa `versao: VERSAO`
a **TODA** resposta das suas 4 edges, o 401 do gate inclusive. A leitura vira direta, sem credencial:

```console
$ curl -s -X POST -d '{"probe":true}' .../functions/v1/omie-sync-pedidos-compra
{"error":"Unauthorized","versao":"v1.0-eco-versao-passivo"}          # HTTP 401
```

O descarte (3) — "a versão velha não podia emitir isto" — se responde sozinho: o campo **nomeia** a
versão em vez de deixá-la inferir, e não existia no bundle anterior (`versao.ts` é arquivo NOVO na
fatia). O (1), do gateway, continua valendo e é barato: confira `verify_jwt = false` no
`config.toml` ANTES, senão o 401 é do gateway e o corpo não é seu.

**Custo ZERO de efeito — é o que a torna preferível à sonda `{"probe":true}` aqui.** O gate recusa
antes de qualquer I/O (`if (!authHeader?.startsWith("Bearer ")) return false;`), então não há
varredura no Omie nem escrita. Sondar um bundle PRÉ-sensor faria o oposto: sem roteamento por
`action`, o corpo cai nos defaults e roda o sync inteiro (o aviso que cada `versao.ts` dos 4 traz).

**Controle negativo de graça:** edge irmã SEM `versao.ts` (`omie-cron-diario`,
`omie-sonda-recebimento`) responde `{"error":"Unauthorized"}` **sem** o campo — mesma linha de gate,
mesma forma de corpo, mesmo 401. É o que prova que o marcador vem do nosso código, não da
plataforma; sem esse par, "achei o campo" não discrimina.

⚠️ **É o SOCORRO do eco passivo quando a linha do cron é INUTILIZÁVEL** (o `modo:"background"` da
§anterior): em 2026-08-28 02:15Z, no MESMO tick, três steps trouxeram o marcador e `pedidos` veio
com `versao` vazio. O 401 resolveu na hora — e mede AGORA, não no último tick.

⚠️ **PRÉ-CONDIÇÃO que a via exige: o gate tem de ser INLINE na edge.** Medido no fecho de
2026-08-29, e o modo de falha é o falso negativo caro. Nas 4 edges do #2063 o
`authorizeCronOrStaff` é inline e a recusa passa pelo `jsonRes`, então o 401 carrega o marcador.
Quando o gate vem de `_shared/auth.ts`, **não passa**: a edge faz `if (!auth.ok) return
auth.response;` e a `Response` já vem pronta de lá (`function unauthorized(message =
"Unauthorized")`), **por fora** do helper. O 401 dessa edge nunca carrega marcador — nem no bundle
NOVO. Ler a ausência como "bundle velho" ⇒ pedir deploy de edge money-path **já no ar**.

O caso: `analytics-outbox-drain` (#2094) respondeu `{"error":"Unauthorized"}` **sem** o campo, e o
`jsonRes` dela na main anexa `versao`/`edge`/`fonte` — leitura que gritaria "não deployou". O eco
PASSIVO desmentiu na mesma janela: o cron de 5 min (jobid 181) grava `versao:"v1.0-sensor-inicial"`
+ `edge:"analytics-outbox-drain"` em `net._http_response`, 4 ticks seguidos, status 200. **No ar.**

⇒ **Antes de usar a via, confirme onde nasce o 401** (`grep -n 'Unauthorized' index.ts` — achou nada
e o import é `_shared/auth.ts`? a via não discrimina AQUI). E o inverso do socorro vale: onde o 401
é cego, quem enxerga é o eco passivo. As duas vias se cobrem em direções opostas — nenhuma sozinha
cobre o parque.

### Coluna NOVA como testemunha — o caso BINÁRIO do caminho anterior

Quinto caminho, e um **caso especial do "Assinatura no PRÓPRIO log"** acima — vale destacar porque a
prova muda de natureza. Lá a testemunha é uma coluna PREEXISTENTE cujo *valor* o defeito enviesava
(`cost_source='UNKNOWN'`), e o veredito é estatístico: precisa argumentar que aquela distribuição não
vem do código novo. Aqui a testemunha é uma **coluna que o PR ESTREOU** — e aí o argumento some, porque
o código velho não podia escrever nela **por inexistência**: a ausência prévia é garantida por **DDL**,
não inferida de amostra. Um único valor não-nulo já prova, e o `updated_at` do write diz **qual run**
o gravou.

**Caso que a fundou (`omie-analytics-sync`, #1888/A2, provado 2026-08-23):** as duas edges do PR não
têm canária versionada, a Management API é indisponível e sondar às cegas dispara o sync real — os
três degraus fechados. A coluna `omie_customer_account_map.evidence_document_normalized`, criada pela
migration do próprio PR, foi de **0/16.118 para 10.822/16.118** em um dia, cada bloco com `updated_at`
em cima do horário do cron da sua conta.

**4 condições — todas obrigatórias:** (1) coluna NOVA; (2) migration **sem backfill** (senão prova o
SQL, não a edge); (3) **writer exclusivo** — cheque `pg_trigger` **e** `pg_get_functiondef`, não só o
TS; (4) um writer que roda **sozinho** (cron), senão "0" fica ambíguo entre bundle velho e
ninguém-acionou. Falsifique sempre com *"que OUTRO caminho poderia ter preenchido isto?"*. Bônus: uma
coluna que só o caminho saudável escreve vira **sensor de saúde** do writer — onde ela está NULL,
aquele writer não passou. Caso completo:
[`docs/historico/canaria-natural-de-schema.md`](../historico/canaria-natural-de-schema.md).


## Quando o Lovable reverte um fix — detectar e restaurar

O bot `gpt-engineer-app[bot]` commita direto na `main` SEM CI — e a mensagem é **variável e majoritariamente genérica** ("Lovable update"/"Work in progress" dominam; o explícito varia: "Changes", "Deployed snapshot edge func", "Deployou … verbatim", este em pt-BR **cego a um `grep -i deployed`**), então grep de mensagem **só confirma, nunca nega** um deploy — e às vezes reverte um PR (~16% dos commits; ≥4-5 reversões money-path recentes). Prevenção é inviável (o bot precisa de escrita direta) → o jogo é **detectar + restaurar rápido** (MTTR), não governança perfeita. Spec: `docs/superpowers/specs/2026-06-26-lovable-revert-mitigation-design.md`.

- **Sinais automáticos (CI desta frente, `.github/workflows/`):** Issue **`ci-main-red`** = a `main` quebrou build/typecheck/test (antes passava silencioso — ninguém alertado); Issue **`lovable-touched-sensitive`** = o bot tocou path money-path/edge **mesmo com CI verde** (regressão compilável — a classe do #1076/#1077); Issue **`lovable-reverted-merge`** = **reversão PROVADA por linha** — o commit direto removeu linhas que um merge das últimas 48h tinha adicionado; acusa QUAL PR foi desfeito + comando de restauração (`scripts/lovable-revert-scan.sh`, testável local: `test-lovable-revert-scan.sh`; filtra comentário puro e linha trivial — o bot apaga aviso sem reverter gate). Todas assinadas pro founder.
- **Guardrails como rede (testes-invariantes):** `src/lib/reposicao/__tests__/edges-onorder-guardrail.test.ts` (janela on-order #1072/#1076) e `src/__tests__/edge-money-path-invariants.test.ts` (analyze: helper espelhado + paridade edge×src + gate de fallback `!(… in priceMap)` + canária #1077/#1080/#1089; e margem do `algorithm-a-audit`) **quebram o CI** se a regressão volta ao REPO. Em refactor legítimo, **reescrever o teste junto** — não deletar.
- **Restauração rápida** (o que destravou #1076/#1085): `git checkout <sha-da-correção> -- <arquivo>` → abrir **PR** (auto-merge no verde). **Nunca** restaurar direto na `main` (vira guerra de commits com o bot).
- ⚠️ **O `lovable-watch` só enxerga o ÚLTIMO commit do push — reversão no PENÚLTIMO passa em silêncio (2026-07-23).** O workflow roda `git diff HEAD^ HEAD`, e o bot empurra em LOTE (`Changes` + `Deployed …` no mesmo push): o GitHub dispara UM run, no HEAD, e o commit intermediário nem tem run próprio. Medido: `018e8abc` ("Changes") removeu de novo as 3 linhas da RPC `farmer_association_rules_substituir` do `types.ts`; o run rodou em `54691cc5` (HEAD), cujo diff contra o pai **já não continha a remoção** → nenhuma issue aberta, `conclusion: success`. Na rodada anterior o gate acusou (issue #1583) só porque a reversão calhou de estar no HEAD do push. ⇒ **o gate cobre ~metade dos casos**; até ser corrigido (varrer `github.event.before..HEAD`, não `HEAD^..HEAD`), o **ritual manual abaixo continua obrigatório** — `git fetch` + conferir o diff de TODOS os commits do bot desde o último merge, não só o último. Corolário da causa-raiz: o bot regenera `types.ts` **a partir do BANCO**, então toda migration entregue e NÃO aplicada vira uma bomba-relógio — o próximo deploy de edge remove a RPC do types e quebra o build do Publish (loop observado 2×; some sozinho quando a migration é aplicada).
- **Ritual pós-Lovable:** após qualquer Publish/chat-edit, além da verificação de deploy de edge (acima), `git fetch origin main` e cheque o commit do bot — tocou money-path sem intenção → restaure na hora. Para o **edge de preço** (`analyze-unified-order`), confirme o COMPORTAMENTO deployado pela **canária**: Governança → Auditoria — o card "Canária de preço" **roda sozinho ao abrir** (botão "Verificar de novo" para re-checar). Verde = nenhum preço sai da edge (0 preços, 2 itens) **E** o contrato bate (`ia-nao-precifica-v1`); vermelho/erro = edge revertida → restaure (contrato `praticado-vence-omie-v1` no ar = a edge ainda PRECIFICA). ⚠️ Esta é a única das 6 canárias que **não** sai pelo SQL Editor: ela é gated por **JWT de staff** (não aceita `x-cron-secret`), então a leitura é a TELA — o card imprime o `detalhe`, que nomeia o contrato recebido vs o esperado quando a fatia diverge. É a única prova do que está SERVIDO em prod (o invariante do CI só prova o repo). Evite editar pelo Lovable arquivos mantidos via PR.

## Verificação de deploy

### Edge: o veredito é o ledger, não a lista de arquivos do PR (2026-09-05)

**Edge precisa de deploy ⇔ `(versao, fonte)` servido ≠ `(versao, fonte)` da main.** "O mapa mudou",
"o closure mudou", "o PR X tocou a edge" NÃO são motivo — o mapa é excluído do hash de propósito, e o
`fonte` já é o closure inteiro resumido. Quem responde é **`bun run pendencias:deploy`**, que lê o
ledger `public.deploy_atestacoes` (alimentado pelo cron `deploy-atestacoes-colher` a partir de
`net._http_response`, antes de o `pg_net.ttl` de 6h apagar) ∪ a janela viva, e julga a matriz do par:

| estado | significa | ação |
|---|---|---|
| `DIVERGE_P1` | `fonte` ≠ e `versao` ≠ (bump declarado) | deploy **no PR** |
| `DIVERGE_P2` | só o closure mudou (`_shared/`), par coerente com a main | leva agrupada; **escala em 7 d** |
| `INCOERENTE` | par que nunca existiu na main (deploy parcial) | deploy dos arquivos que faltaram |
| `SEM_MAPA_NO_BUNDLE` | `fonte: nao-mapeada` | subir o mapa |
| `NUNCA_ATESTADA` / `SEM_FONTE_NO_ECO` | nunca vista / eco sem fonte | **a única sonda humana**: o comando sai no relatório |
| exit 2 | mecânica (ledger ausente, coletor parado > 45 min, mapa ≠ fonte, linha fora do formato) | não é "tudo limpo" |

A sonda humana é **uma por leva de deploy** (e a 1ª de edge nova): o founder cola o `sonda:sql` uma
vez, a resposta entra no ledger em ≤ 15 min e vale até o `fonte` da main mudar. **A sonda por cron existe desde 2026-09-06 e é fail-closed por CONSTRUÇÃO**: o cron não fala com a
edge — fala com a edge-relé `sonda-relay`, que emite um `OPTIONS` com credencial dedicada
(`x-sonda-credencial`, HMAC de `SONDA_HMAC_KEY`). Bundle velho responde o CORS de sempre e **não
executa nada** — provado EXECUTANDO cada closure histórico das edges da allowlist
(`bun run sonda:cron-prova`), inclusive os que não autenticavam nada. Uma edge só entra na
allowlist com 100 % dos closures `PASSA`. Credencial em header de POST **não** resolveria: bundle
sem gate executa o fluxo real para qualquer POST (medido). Detalhe:
`docs/historico/sonda-por-cron-fail-closed.md`. Detalhe, medição e o que ficou para depois:
`docs/historico/deploy-redundante-ledger-e-cron-de-sonda.md`.

- ⚠️ **`NUNCA_ATESTADA` de edge RECÉM-instrumentada: a 1ª sonda vem DEPOIS do deploy, nunca antes (2026-09-25, #2540).** Até o deploy, o bundle servido é o velho, que não conhece a sonda. Como o POST do `sonda:sql` leva credencial, esse bundle passa no gate e executa o fluxo real: no `omie-cron-diario`, seriam os 5 steps. Além disso, o `pendencias:pacote -` não emite pacote para `NUNCA_ATESTADA`, porque não é estado de deploy. O caminho é outro:
  1. Decida por medição **passiva**. Se a resposta do cron que já chama a edge, em `net._http_response`, vem sem `edge` no topo, o bundle servido é o velho e difere da main.
  2. Monte o pacote nomeando a edge: `bun scripts/pendencias-pacote.ts <edge>`.
  3. A 1ª atestação vem do eco do próximo tick, ou de uma sonda, que a essa altura já é segura.

  Caso completo em `docs/historico/sku-items-consumo-redundante-no-ciclo.md` §9.
- A skill **`lovable-deploy-verify`** confere se o bundle servido bate com o esperado (bytes/comportamento). Use após Publish/deploy — não confiar cegamente no "deployed" do Lovable. **N2 de edge (prova de versão) é automático quando `~/.config/afiacao/supabase-pat` existe** (Access Token do Supabase, `chmod 600`, padrão psql-ro): `verify-edge.sh` resolve env `SUPABASE_PAT` > arquivo e consulta a Management API; sem o arquivo, cada verificação de versão vira handoff manual na UI (custou 3 retomadas de sessão p/ confirmar 1 deploy). Teste: `scripts/test-verify-edge-pat.sh`. A varredura por bytes é **paralela** (`xargs -P`, halt-on-hit) — o bundle passou de 300 chunks e o modo 1-a-1 estourava o timeout.
  - ⚠️ **NÃO PEÇA O PAT AO FOUNDER: o projeto roda em Lovable Cloud e o Supabase é da org do LOVABLE** (**MEDIDO 2026-09-07** na sessão logada do founder — até então isto era **lembrança** dele, de 2026-07-23, e `scripts/test-verify-edge-pat.sh` **stuba o curl**, então a Management API real nunca tinha sido chamada: `git grep` por 401/403 nesse contexto dava **zero**). A conta GitHub do founder no `supabase.com` tem **UMA** organização (`LucasSardenbergL's Org`, `ikmcoarorcprkhwhbksv`) com **2 projetos, ambos PAUSADOS e com uso zerado**: `Afiacao` (`lkotrsfdvnwxqyevhffh`) e `Sardenberg` (`eylbxymqucglkarplgto`) — o **Supabase standalone**, a armadilha de maio, não produção. O ref `fzvklzpomgnyikkfkzai` **não aparece em org nenhuma dela**, logo **não existe Access Token para ele gerar** e o N2 é estruturalmente indisponível. ⚠️ **Trocar de identidade NÃO resolve** (Google, e-mail, outro GitHub): o projeto não está atrás do login errado, está em **outra organização** — e o doc do Lovable (conferido 2026-09-07) não oferece conectar/transferir para um Supabase próprio: a única saída listada é *Remove Lovable Cloud*, que **apaga** a instância. **Não re-teste isto** — a pergunta está fechada por medição — o arquivo `supabase-pat` continua válido como mecanismo, só que ninguém pode preenchê-lo neste setup. A escada real de prova de edge aqui é: **N1** (`verify-edge.sh`, OPTIONS → servida) **+ rastro do commit do bot** na `main` (`Deployed …`/`Redeployed …` — evidência de que o deploy rodou, não de qual versão) **+ canária comportamental** quando a edge tiver uma (a ÚNICA prova de versão disponível). Edge sem canária: declare "N1 + rastro; versão não provada" — nunca "no ar". Se a entrega for money-path e a prova importar, **crie a canária junto do fix** (padrão `identidade_probe`/`credito_gate_probe`), porque depois não haverá como provar.
- ⚠️ **Grep de verificação anda PAREADO com um controle positivo, no MESMO comando — senão o vazio se lê como resposta (2026-07-20).** Verificação por bytes conclui por **ausência** ("a string não está lá"), e ausência é o resultado que qualquer erro de alvo produz: arquivo errado, download que não aconteceu, path inválido. Some ao grep da assinatura o grep de uma string que **comprovadamente existe** no alvo (ex.: `order_date_kpi` para o chunk do farmer); controle vazio = você mediu o lugar errado, e o resultado da assinatura **não vale nada** — não é "não encontrei", é "não procurei". Mordido 3× seguidas verificando o Publish de #1466/#1468/#1471: (a) grep no entry `index-*.js`, que **não contém** o código lazy-loaded — as ~119 páginas e vários hooks têm chunk próprio (`useFarmerScoring-*.js`, `useCrossSellEngine-*.js`), então o entry tem ~232KB de 5,6MB; (b) grep nos chunks `Farmer*.js` das páginas, quando o hook mora em chunk separado; (c) `xargs` abortando com `command line cannot be assembled, too long` → **0 arquivos baixados** e os dois greps seguintes lendo um diretório vazio, com cara de "não achei". Nas três o controle denunciou na hora. **Corolário:** valide a assinatura contra o código PRÉ-fix (`git show <sha>~1:<arquivo> | grep -c '<assinatura>'` tem de dar **0**, e `<sha>` dar ≥1) — sem isso você prova que uma string existe, não que a MUDANÇA entrou. **E prefira a skill à varredura ad-hoc:** ela já resolve paralelismo e lista de chunks; refazer com `curl` na mão é como se cai nos três buracos acima.
- ⚠️ **Sentinela NÃO-EXCLUSIVA dá falso POSITIVO — e falso positivo ENCERRA a verificação (2026-08-24).** O corolário acima ("assinatura ausente no código PRÉ-fix") não é opcional nem vale só para assinatura estrutural: vale para TODA string-alvo do `verify-frontend.sh`, que devolve `exit 0` para qualquer byte presente no bundle — **inclusive o que já estava lá antes do seu PR**. Verificando o #1949 (`src/hooks/useLastVisit.ts`, 3º PR no mesmo arquivo em um dia), a sentinela sugerida de início foi `visita_tentativa`: era do **#1945**, publicado horas antes, e daria verde com o #1949 inteiro fora do ar (`git grep -c visita_tentativa <sha-pai> -- src/` → 2 arquivos). ⇒ **a prova de exclusividade é do próprio script**: `verify-frontend.sh --pai <sha-do-commit-anterior> '<sentinela>'` exige, ANTES de tocar a rede, **0** ocorrência em `src/` no pai **e ≥1 no commit do PR** (`--novo`, default HEAD) — sem o lado positivo o zero é ausência de dado, não novidade. Recusa com **exit 3**, que nunca é veredito sobre o deploy; fora de repo git, sha que não resolve ou `--pai` sem valor **também** recusam (fail-closed, e `command -v git` não bastaria). Sem `--pai` a varredura roda igual, avisando `EXCLUSIVIDADE_NAO_PROVADA`. **O controle NEGATIVO da sonda deixou de ser recado e virou embutido** — o guard prova que a sentinela é nova, não que o script sabe dizer "não", e dois `exit 0` seguidos não distinguem "está no ar" de "o script dá verde pra tudo". Era um 2º comando manual (string inexistente exigindo exit≠0), e recado depende de alguém lembrar — que é exatamente como a armadilha da sentinela não-exclusiva passou. Agora, **quando o alvo casa**, o script reexecuta o MESMO pipeline (`curl`+`grep -q`+captura) no MESMO chunk que acabou de casar, com uma string hex aleatória nascida no processo; se ela "casar" → `SONDA_NAO_DISCRIMINA` e **exit 2** (que passou a significar "a mecânica da sonda não é confiável", não só "enumeração quebrada"). Sem entropia pra gerar a string, recusa (exit 3) antes da rede. **A escolha de UM chunk em vez de 2ª varredura completa saiu de número, não de opinião** (medido em prod 2026-08-24, 334 chunks: enumeração 337 req/73 s · varredura completa 334 req/18 s · 2ª invocação inteira 671 req/91 s · **controle de 1 chunk: 1 req/0,14 s**): discriminar é propriedade do par (padrão, `grep`), não do chunk, então repetir em 334 chunks é redundância — e os dois furos que sobram (fallback que devolve conteúdo constante, alvo degenerado tipo `.*`) escapam igualmente das duas versões. **Dois limites ficam nomeados:** (i) controle embutido não denuncia "o script inteiro mente" (a asserção é dele mesmo) — isso é do gate `evals/run.sh --falsify`, que sabota e exige vermelho em commit-time; (ii) o ramo `exit 1` (alvo ausente) audita o risco OPOSTO e por isso tem o **controle POSITIVO**, irmão deste — bullet abaixo. Sinal auxiliar de graça: `entry:`/chunk do `✅ ALVO` carregam hash de conteúdo, que muda a cada build — hash igual ao da verificação anterior = bundle velho. Método e caso: skill `lovable-deploy-verify` §Passo 4. É o **irmão** do id de EXEMPLO (§Sonda de versão): aquele reprova um deploy correto e a verificação continua; este **aprova um deploy ausente** e a verificação para.
- ⚠️ **"Ausente" é uma AFIRMAÇÃO sobre o mundo — e uma sonda CEGA a produz igualzinho (2026-08-25).** O `exit 1` do `verify-frontend.sh` diz "Publish pendente, OU o ALVO não é literal/único". Se os chunks passam a falhar (CDN 403/404 em `/assets/*`, rate limit, rede caída, DNS) **enquanto o `index.html` ainda responde** — e responde: o entry sai do HTML, o precache sai do `/sw.js`, ambos fora de `/assets/` —, o script varre os 334 chunks vazios e conclui **exatamente a mesma frase**, com o operador pedindo um Publish que não era necessário. O guard de enumeração (`N < 2`) **não pega**: o precache sozinho enche a lista. É a regra de EVIDÊNCIA POSITIVA — ausência de sinal não é sinal, e aqui a ausência estava sendo lida como afirmação. ⇒ **controle POSITIVO embutido**, irmão do negativo: antes de ENUNCIAR a ausência, uma **agulha** derivada do corpo do entry é procurada NO entry pelo MESMO `varre()` (curl+grep+captura que produz o veredito); não achou → **`SONDA_CEGA` + exit 2, nunca exit 1**. **Não é circular:** o corpo (baixado lá no closure) só **escolhe** a agulha; o veredito sai de um curl+grep **novo**, no momento da conclusão — se a rede caiu no meio dos 18 s de varredura, é esse request que denuncia. A agulha é **derivada, nunca fixa** (string fixa do bundle quebraria no build seguinte e viraria exit 2 espúrio) e **alfanumérica** — o maior token `[A-Za-z0-9_]` do corpo — porque o `grep` dos chunks é BRE. Três modos, marcas ASCII: **`ENTRY_NAO_E_JS`** — o chunk respondeu **HTML com 200** (fallback catch-all do SPA, página de erro): o `-f` do curl **não pega**, o corpo VEM, e sem esse check a agulha nasceria do próprio fallback e **casaria em si mesma**, verde por CEGUEIRA; **`AGULHA_INDISPONIVEL`** (corpo vazio ou curto — é o caso do curl que falhou); **`AGULHA_NAO_CASOU`**. **Custo medido:** o download do entry **já acontecia** no closure e passou só a ser salvo (0 request a mais ali); o controle em si é **1 req / 0,14 s** sobre os 91 s do pior caso do script — **+0,15%**. **Corolário que vale para todo guard escrito ANTES da feature:** o `falsify_case` do harness recebia o `exit_normal` **declarado**, e declarar o exit do script que você ainda vai escrever faz "divergiu do que eu disse" ficar verde **sem sabotagem nenhuma** — duas das três sabotagens novas passaram assim até o normal virar **MEDIDO** no script real, na mesma url, antes de comparar. Método, saídas e fixtures (`site-cego`, `site-fallback`): skill `lovable-deploy-verify` §Passo 4.
- **Fix que é uma AUSÊNCIA não se prova por bytes.** Remover um `|| 0`, um fallback ou um default não deixa assinatura: no bundle minificado o nome da variável sumiu, e `x.get(a)||0` legítimo (contador, onde 0 é a resposta certa) é indistinguível do que você tirou. Ou você grepa o **par positivo** que entrou junto (no #1471, o `.order("product_id"` da paginação, que só existe pós-fix), ou aceita que a prova é **comportamental** — e vai para a tela.
- **QA visual pós-Publish** (renderização/comportamento na tela, refactor visual sem texto novo): os bytes não bastam e o `/browse` headless **não monta** a SPA. O padrão é **Claude-in-Chrome na sessão logada do founder** (ele abre o app 1×; o agente confere as telas) — detalhado no Passo 4b da skill `lovable-deploy-verify`.
- O acesso **read-only** ao banco (`psql-ro`, ver `docs/agent/database.md`) confirma migration aplicada sem depender do founder.
- ⚠️ **A pendência escrita no corpo do PR ("falta deploy/Publish") é RECADO, não medição — MEÇA imediatamente antes de PEDIR (2026-09-06, chip do #2201).** Entre o PR e o chip, founder ou outra sessão já podem ter agido: o ledger foi de ⚪ NUNCA atestada a ✅ confere em **4 min** (sondas 70349/70352, `v1.1` + `fonte` da main), e o Publish já estava no ar (`verify-frontend.sh` exit 0). Edge: re-rode `bun run pendencias:deploy` (ou `bun run sonda:sql --so-leitura <edge> | psql-ro -v ON_ERROR_STOP=1`) na hora de ENTREGAR, não só ao começar. Front: rode `verify-frontend.sh --pai <pai-do-PR> '<sentinela>'` ANTES de listar "Publish pendente" — exit 0 cancela a linha; só exit 1 com `CONTROLE_POSITIVO_OK` a mantém. Dois atores sondaram a mesma edge em 2,5 min: inócuo com sensor no ar, **uma execução real por colagem** numa edge cara pré-sensor → `docs/historico/pendencia-do-pr-nao-e-medicao.md`.

## Atualização do PWA — SW ponte + recarregar só por decisão (offline-first; #1169 → 2026-10-18)

**Desde 2026-10-18 o SW é PRÓPRIO** (`src/sw/sw.ts`, vite-plugin-pwa `injectManifest`, publicado como `/sw.js`), não mais o gerado pelo Workbox. Motivo medido: o gerado acoplava "SW novo utilizável" a "baixou o precache INTEIRO (~6 MB) no `install`" + clique, e o iPhone do founder ficou 9+ dias em `index-92kmkUxx` sem nenhuma correção nossa alcançá-lo (o código velho mora no próprio aparelho). Modelo — **versão do SW ≠ versão do APP** (`src/sw/releases.ts`):

- **O SW instala sem baixar nada e assume na hora** (`skipWaiting` no `install`, `clients.claim` no `activate`). É o que alcança um cliente velho sem ação humana: o soft update da navegação acha o `/sw.js` novo e ele ativa.
- **Nunca recarrega página.** A página aberta segue no build dela, servida do cache que já está no aparelho (`caches.match` em qualquer cache, com a resposta validada também na leitura; o precache LEGADO do Workbox e as **2 releases anteriores** são retidos — uma aba que atravessa duas promoções não perde seus chunks).
- **Navegação = HTML da release PROMOVIDA** (cache-first). A release nova é preparada em segundo plano num cache próprio (`afiacao-release-<build>`), retomável, reaproveitando arquivos com hash já no aparelho; só é promovida com **todos** os arquivos do manifesto (offline-first de picking/recebimento) e validados (404 = obsoleta; HTML-200/206/opaca num asset = recusada) — e o `index.html` só entra se carregar o entry DESTA release (Publish no meio do preparo entregaria o HTML de outro build sob o mesmo URL: P1 do Codex). Cache promovido evictado pelo navegador é rebaixado no próximo gatilho. **Todo fetch retoma o preparo** (`waitUntil`) — disparado só no `activate`, o SW morria ocioso antes de promover (medido na prova E2E).
- **A página recarrega só por decisão**: clique em "Atualizar", exigência de build mínimo, ou **momento seguro** (app voltou do segundo plano após ≥ 30 min **e** fila offline vazia **e** nenhum campo preenchido na tela — lote digitado e não confirmado segura o reload; `pwa-atualizacao.ts`). Visível o tempo todo = nunca recarrega sozinha.
- **Registro NATIVO** (`src/lib/pwa-update.ts`), sem `virtual:pwa-register`: o wrapper do plugin, no modo prompt, arma `controlling → reload()` ao ver um SW em waiting — com o SW assumindo sozinho, isso viraria reload-surpresa. **Sem `updateViaCache` próprio**: mudar a opção em relação ao registro antigo disparou um ciclo de update extra e a 1ª página do build novo nasceu sem controle (medido).
- **O build da release = a 1ª entrada do manifesto**, posta lá por `entryPrimeiro` no `manifestTransforms` (há vários `index-*.js` no bundle; só o do `index.html` é o entry). Entry ausente = **build falha**.
- **Prova E2E** (build velho REAL `b79c98e98` → build novo, host apagando os assets do velho): página aberta sem reload, chunk velho servido do aparelho, release 362/362 promovida, abertura seguinte no build novo, abre offline — nos cenários iPhone (1 página: build novo sozinho em 2 aberturas, abre offline), Publish NO MEIO do preparo (nenhuma abertura quebrada, termina no mais novo), página aberta (0 reload) e "SW antigo em waiting com o toast armado" (0 reload medido; risco aceito pelo founder: ≤ 1). ⚠️ Limitação conhecida: desktop com várias abas do build velho abertas, logo após a transição, uma aba nova OFFLINE pode travar até as velhas fecharem (aparece um 2º SW em waiting; causa não isolada). Roteiro no corpo do PR #3133.
- ⚠️ **O host pina o browser num deployment pelo cookie `__dpl`** (medido 2026-10-19, [sw-cookie-dpl-deploy-pinado.md](../historico/sw-cookie-dpl-deploy-pinado.md)): pedido COM cookie recebe HTML e assets do deployment pinado (`x-deployment-id`, `cache-control: private, no-store`); `/sw.js` vem sempre do mais novo. Por isso **o preparo da release e o "Verificar agora" buscam com `credentials: 'omit'`** (`opcoesDeBusca`) — com cookie, o entry do build novo dava 404 no deployment velho, o SW julgava a release `obsoleta` para sempre e, como a navegação vem do cache, o cookie nunca se renovava (só desregistrar o SW resolvia). Sonda pelo browser: o mesmo URL com `credentials: 'omit'` e `'same-origin'`, comparando `x-deployment-id`. E com o SW ponte ativo, `reg.waiting` NÃO é "versão pronta" (é outro SW ponte segurado pelos eventos pendentes do ativo): a fase vem só do estado publicado.
- **Registro do SW tem fallback** — `main.tsx` faz `import('./lib/pwa-update')` guardado por `__PWA_ENABLED__`; no `.catch`, `navigator.serviceWorker.register('/sw.js')` + o mesmo acompanhamento.
- **A verificação de deploy NÃO é cegada pelo prompt mode** — `verify-frontend.sh` usa `curl` direto no host (sem service worker), então mede os **bytes do servidor**, não um cliente com SW velho. O cron não é um browser.
  ⚠️ **Mas ela mede DISPONIBILIDADE, nunca ADOÇÃO — e no modelo `prompt` os dois divergem por tempo
  indefinido.** A frase acima é verdadeira para o que o script mede e foi lida como garantia do que
  ele NÃO mede: em 2026-08-24 os PRs #1934/#1945/#1949 estavam todos servidos (`verify-bundle-multi`
  exit 0, 334/334 chunks, com controle positivo e negativo) enquanto o browser do founder executava
  um entry anterior, servido do precache pelo SW — o app inclusive exibia "Nova versão disponível".
  Resultado: uma visita ao dashboard gerada de propósito para testar o fix **testou o código de antes
  do fix**, e a tabela vazia quase virou "o fix não pegou". Não é caso de borda: com `skipWaiting`
  removido de propósito, **esperar é o comportamento correto**, e o cliente fica no build velho até
  clicar. O SW sustenta o build velho indefinidamente **a partir do precache** — o servidor, não:
  ⚠️ **medido 2026-10-16, o host serve SÓ os assets do build atual** (`index-DYF3GvHG.js`, build da
  manhã, já dava **404** uma hora depois; a versão anterior desta nota dizia "200, imutáveis" — falso
  hoje). Consequência: chunk fora do precache (`globIgnores`) some do cliente velho, e um install de
  SW que não termina antes do próximo Publish **morre** (um asset 404 → `redundant`).
  **A regra:** *"está no ar"* e *"está rodando"* são estados diferentes, e o segundo é **por
  cliente**. Bytes no servidor não fecham nenhuma verificação cujo sujeito seja o usuário — para
  essa, o oráculo tem de ser um efeito que só o código novo produz (uma linha que só ele grava, um
  evento que só ele emite), e o cliente precisa aceitar o update antes do teste.
- **A 4ª camada tem SENSOR desde 2026-08-24: `build_id` em todo evento de analytics.** As 3 camadas
  manuais do Lovable (Publish · edge · migration) terminam em "servido"; a 4ª é o **ACEITE do
  cliente**, e ela não tinha medição — a divergência de 2026-08-24 só apareceu porque um toast
  "Nova versão disponível" caiu num screenshot. Agora todo evento carrega o hash do chunk do entry
  que o browser executou (`src/lib/build-id.ts` → super property no `initAnalytics`), no **mesmo
  eixo** que o `verify-frontend.sh` (linha do `ENTRY=`, na skill `lovable-deploy-verify`) extrai do servidor (`/assets/index-*.js`) — os dois lados
  comparam sem tabela de tradução, e um teste de paridade (`build-id-paridade.test.ts`) impede que
  um dos regexes ande sozinho. Como ler e a conta de adoção: `docs/agent/analytics.md` §6.
  ⚠️ **O sensor só responde a partir do Publish que o contém** — antes disso a propriedade é
  ausente em 100% dos eventos, e ausente significa "build anterior à instrumentação", não "erro".
- **iPhone preso dias no build velho, sem toast (2026-10-16) — a checagem é ATIVA agora.** Medido em
  `telemetria_probes`: o iPhone do founder trocou de build 10× em 47 dias (1 a cada 3–7 dias) contra
  ~12 Publish/dia; de 09/10 20:12 a 16/10 ficou 16 boots em `index-92kmkUxx`. Não era defeito do build
  nem o fallback do `main.tsx` (o salto `DyZs→92km` em 1,6 s é um clique no toast — o prompt
  funcionava). Três causas somadas: (1) ninguém chamava `registration.update()` — só o soft update da
  navegação, e voltar ao app no iOS standalone é RESUMO, não navegação; (2) cada Publish troca o hash
  de **~82% do precache** (medido: #3101→#3103, mudança aditiva em 15 arquivos, mudou 267/326 entradas
  = 4,0 de 6,0 MB) e o host apaga os assets do build anterior, então no 4G em sessão curta o install
  não fecha antes do próximo Publish e morre em silêncio — sem waiting, sem toast; (3) toast dispensado
  só voltava no `online`. **Correção** (`src/lib/pwa-atualizacao.ts`, compartilhado pelos dois caminhos
  de registro): `update()` ao voltar pro app (throttle 5 min), no `online` e a cada 30 min visível; o
  toast reaparece ao voltar pro app enquanto houver versão pronta; o fallback nativo do `main.tsx`
  ganhou o mesmo aviso (SKIP_WAITING + reload no `controllerchange`); o modo `prompt` fica — nada
  recarrega sem clique. **Em que build estou:** menu do usuário (ícone de pessoa) → "Versão <hash>" +
  fase (em dia · baixando · pronta · falha · desatualizado) e "Verificar atualização", que também lê o
  entry do servidor. Sensor: evento `pwa.atualizacao` (`fase`: baixando/pronta/falhou/aceita) —
  `falhou` é o install que morria calado. Alavanca que sobra (follow-up): cortar a cascata de hash
  dos chunks, que é o que faz cada Publish custar 4 MB ao celular.
- **Build mínimo — EXIGIR o build novo antes de uma migration que quebra build velho (2026-10-17).**
  O modo `prompt` deixa o operador no build velho até ele clicar, por desenho. Migration que FECHA
  coluna/função que o build velho lê (as migrations B, #3072/#3084, fecham as colunas de margem →
  42501 no build velho) precisava de "todo mundo atualizou?" e não tinha como exigir. Agora tem:
  - **Carimbo ordenável**: `<meta name="app-build-em" content="<ISO UTC>">` no `index.html`
    (plugin `carimboDeBuild` no `vite.config.ts`), lido do MESMO documento que o `build_id`
    (`src/lib/build-id.ts` → `resolverBuildEm`/`extrairBuildEm`) e enviado ao PostHog como
    `build_em` junto do `build_id`. O **`build_id` segue sendo o eixo de adoção**; o carimbo só
    responde "este build é anterior àquele?", que o hash não sabe. É `<meta>` e não `define` de JS
    de propósito: um `define` que muda a cada build troca o hash de todo chunk que o lê e refaria a
    cascata do precache que o #3114 cortou. Paridade: `build-id-paridade.test.ts`.
  - **Versão legível do menu = data do COMMIT, não do build** (2026-10-18): `app-commit-sha` e
    `app-commit-em` (`git show -s --format=%cI HEAD`) vão no mesmo `index.html`. Motivo: preview
    Lovable e Publish são DUAS compilações do mesmo commit — minutos distintos e entry distinto
    (o preview compila sem o VitePWA) — e pelo carimbo de build pareciam versões diferentes
    ("16:06 / BIAVBR3F" × "16:07 / D8govl0X", mesmo HEAD `0153e797`). O Publish **expõe o SHA**
    (`window.__BUILD_SHA__`; a nota de 2026-06-19 "builder sem `.git`" está superada — zero env de
    SHA em `__BUILD_ENV_KEYS__`, logo é o `git rev-parse` que funciona). O menu mostra "Versão de
    <data do commit>" e "build X · commit Y"; sem `.git` cai no carimbo de build. `app-build-em`
    segue sendo o eixo do build mínimo e `build_id` o de adoção — o commit é só a VERSÃO humana.
  - **Config**: linha `key = 'pwa_build_minimo'` em `company_config` (RLS existente: staff lê,
    master escreve; **sem migration**), `value` = `{"build_minimo_em": <ISO>, "prazo": <ISO>}`.
    Linha ausente ou JSON ilegível = sem exigência (falha aberta: erro de digitação não tranca o
    staff). Regras puras e testes: `src/lib/pwa-build-minimo.ts`.
  - **Efeito** (só staff, identidade real; `src/components/shell/ExigenciaDeVersao.tsx`): build
    anterior ao mínimo → banner fixo **"Atualize o app até <prazo>"**; depois do prazo → **modal
    bloqueante** com "Atualizar" (ou "Reparar app" se o install falhou). **Nunca recarrega
    sozinho** — o modal só tira o operador do caminho; quem recarrega é o clique, e a fila offline
    (localStorage) sobrevive ao reload. Se o build que o SERVIDOR entrega também está abaixo do
    mínimo (mínimo erguido antes do Publish), fica no aviso: bloquear ali não teria saída. Sensor:
    evento `pwa.build_minimo` (`exigencia`: aviso/bloqueio).
  - **Runbook (nesta ordem):**
    1. Mergear e **Publicar** o código que já funciona com a migration (não lê o que ela fecha).
    2. Ler o carimbo do build SERVIDO (é ele o mínimo — não "agora", que pode ser antes do build):
       `curl -s "https://steu.lovable.app/?v=$(date +%s)" | grep -o 'app-build-em" content="[^"]*'`
    3. Subir o mínimo (sessão pelo envelope via MCP, ou founder no SQL Editor) com um prazo que dê
       pelo menos um turno inteiro para atualizar sem perder formulário:
       ```sql
       BEGIN;
       INSERT INTO public.company_config (key, value)
       VALUES ('pwa_build_minimo', jsonb_build_object(
         'build_minimo_em', '<CARIMBO DO PASSO 2>', 'prazo', '<ex.: 2026-10-20T18:00:00-03:00>')::text)
       ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now();
       DO $post$ BEGIN
         IF NOT EXISTS (SELECT 1 FROM public.company_config WHERE key = 'pwa_build_minimo'
                        AND (value::jsonb ->> 'build_minimo_em')::timestamptz = '<CARIMBO DO PASSO 2>'::timestamptz)
         THEN RAISE EXCEPTION 'pwa_build_minimo não gravou'; END IF;
       END $post$;
       COMMIT;
       ```
    4. Acompanhar a adoção pelo eixo de sempre (`telemetria_probes` por `build_id` / PostHog), e o
       `pwa.build_minimo` para ver quem ainda está no aviso/bloqueio.
    5. **Aplicar a migration só DEPOIS do prazo** — antes dele o build velho ainda roda (só avisado).
       A linha pode ficar: todo build posterior passa. Na próxima, sobrescreve.
  - ⚠️ **Limites**: só alcança quem já está num build que CONTÉM esta feature (o mesmo ovo-e-galinha
    do #3108 — o 1º salto ainda depende do toast); só staff (cliente não lê `company_config`);
    o prazo usa o relógio do aparelho; offline não relê a config (mas offline também não chega ao
    banco). Reabrir o app relê a config (`refetchOnWindowFocus`) e a cada 15 min.
- **Indicador no topbar + "Reparar app" (2026-10-17).** `IndicadorAtualizacao` aparece só em
  `baixando`/`pronta` (padrão do `NetworkStatusIndicator`: some no estado normal). Na fase `falhou`
  e online, o menu do usuário ganha **"Reparar app"**: desregistra o SW, apaga os caches (precache +
  runtime) e recarrega pela rede — sem tocar localStorage (a fila offline fica). Offline não
  oferece: sem SW e sem cache o app não abriria. Evento `pwa.atualizacao` com `fase: 'reparo'`.
- **Prova de build** (não confiar na config): `dist/sw.js` com `afiacao-sw-meta` (é o SW ponte, não o do Workbox), o manifesto começando por `assets/<entry do index.html>.js`, e `dist/index.html` **sem** auto-register (por `injectRegister: false`).
- **Entry fino = Publish barato no 4G** (`manualChunks` → `app-core`, 2026-10-16). O entry
  `index-*.js` muda em TODO Publish que mexe no app: carrega o `__vite__mapDeps` com o nome de
  todos os chunks lazy. Quando o código compartilhado (supabase client, contexts, `ui/*`, preload
  helper) morava dentro dele, ~266 chunks importavam `./index-<hash>.js`, e o hash do Rollup é
  transitivo: cada Publish trocava ~4 MB do precache, e o install do SW no celular morria antes do
  Publish seguinte. Agora vai para `app-core` o que é **estático a partir do entry E usado por
  algum chunk lazy**, e **nenhum chunk importa o entry**. O que só o shell usa (`AppShell`,
  `CommandPalette`, `GuardModuloCongelado` → `lib/modulos/manifesto.ts`, que quase todo PR edita)
  **fica no entry de propósito**: em `app-core` voltaria a cascatear a cada PR. **Invariantes:**
  (1) o build não pode emitir `Circular chunk`, por isso só código de `src/` vai para `app-core`,
  e `node_modules`/helpers `\0` ficam com os buckets de vendor (mandá-los junto criou
  `vendor-react → app-core → vendor-react`); (2) o entry continua sendo `index-*.js`, 1º
  `<script>` do HTML (eixo do `build_id` e do `verify-frontend.sh`). **Prova de build:**
  `grep -l "<entry>" dist/assets/*.js` dá **0**.
  **Por alcance (2026-10-17):** o `app-core` guarda só o que ≥ 20 chunks lazy usam
  (`LAZY_MIN_APP_CORE`: supabase client, `AuthContext`, `postgrest`, `ui/*`). O resto vai para
  um chunk `app-<módulo>` por **assinatura de alcance** (módulos usados pelas mesmas telas dividem
  chunk). Editar `useTarefas`/`offline-queue`/`financeiroV2Service` troca ~10 entradas (0,3 MB),
  não 268 (4 MB). Sem ciclo por construção: se X importa Y, alcance(Y) ⊇ alcance(X). Custo
  residual: editar um módulo do `app-core` ainda cascateia para quase todas as telas (3 de 74
  commits recentes com `src/`).
- **Transição para o SW ponte (1º Publish, 2026-10-18):** clientes com o SW do Workbox recebem o ponte no próximo "abrir do zero"; se tinham um SW antigo em waiting COM o toast mostrado naquela página, o wrapper velho pode recarregar 1× (medido: 0 no Chromium; risco aceito). Daí em diante, nada recarrega sem decisão.
