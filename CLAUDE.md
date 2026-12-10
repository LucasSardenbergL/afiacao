# CLAUDE.md — Afiação (Sistema Operacional B2B Sardenberg)

> Manual de **regras VIVAS** para agentes de código. O detalhe operacional de cada domínio vive em `docs/agent/*` (índice abaixo, carregado sob demanda); o **diário de PR** em `docs/historico/`; spec/plano profundo em `docs/superpowers/{specs,plans}/`.
> **Política (mantenha enxuto):** só **REGRA/invariante que vale sempre** fica aqui. Histórico → `docs/historico/`; lição de domínio → `docs/agent/`; pendência em voo → PR/issue. Ao concluir uma entrega, registre em `docs/historico/` (ou no doc/agent se for lição nova) — **não engorde este arquivo**. O CI vigia o tamanho (`bun run claude:size` — teto do arquivo **e de cada seção**; estourar = mover para `docs/`, nunca pagar encolhendo outra seção — subir o teto da PRÓPRIA seção (`--gerar-baseline`) é legítimo e fica no diff).

## Preferências do founder (Lucas)

- **🗣️ Idioma:** responda SEMPRE em **português brasileiro** — nesta e em QUALQUER sessão nova ou subagente spawnado. Código/rotas/commits/PRs já são pt-BR.
- **🪟 Contexto:** em sessões longas, **sugira `/compact foco: <próximo passo>` proativamente** (compact sem foco preserva mal; não há auto-compact por %). **No 2º compact da MESMA sessão → proponha split com `/handoff-sessao`** (1 entrega = 1 sessão). Subagentes têm janela própria. **"Retome" sem briefing → `scripts/onde-parei.sh` ANTES de reconstruir** (exit 3 = nada a retomar · 6 = não consegui consultar, nunca "nada").
- **🧭 Roadmap:** mantenha um **roadmap vivo no CHAT** (✅ feito · 🔄 andamento · ⏳ pendente · 🚧 bloqueado · ⏸️ adiado · 🧭 aguardando decisão) e re-renderize quando mudar — é como o founder acompanha. **NÃO** criar arquivo compartilhado de roadmap (vira ímã de conflito entre worktrees); se precisar persistir, no worktree da sessão ou no corpo do PR. O **1º roadmap é a definição de pronto**: o que entrega · **onde mais** o comportamento aparece (tela, cupom, RPC/edge vizinha) · camadas de deploy e quem faz cada uma (o que a sessão pode, ela faz).
- **🗑️ Fecho de sessão:** quando o Lucas perguntar se pode **excluir/apagar a sessão** (qualquer fraseado) → **invoque a skill `/fecho`** (checklist com EVIDÊNCIA: PRs mergeados de verdade · migrations aplicadas via psql-ro · edges/Publish · chips com título exato · resumo padrão · `wt:status` + ofertas de limpeza).
- **🪁 Delegar a subagente (autorizado 2026-08-24):** em **varredura ampla** — procurar padrão/símbolo em muitos arquivos, mapear domínio, auditar convenção, levantar candidatos — **delegue DIRETO, sem perguntar**, com `model: "fable"` (Fable custa ~1/3 e a janela é do subagente, não desta sessão). Traga só a CONCLUSÃO, nunca o despejo de arquivos. **Não** delegue decisão, money-path, nem edição — isso é meu.
- **🤝 2ª opinião (Codex):** em decisão de arquitetura/metodologia/trade-off não-óbvio — e SEMPRE no money-path — eu proponho e conduzo o ritual `/codex` eu mesmo, sem o founder copiar/colar. **Transporte: `scripts/codex-async.sh` em background** (preflight+retry — NUNCA `codex exec` cru em foreground segurando a sessão). Detalhe em `docs/agent/money-path.md`.
- **💻 Comando pro seu terminal:** entregue sempre com `cd <path do worktree>` ANTES — o terminal do founder não fica no worktree (sem o `cd` → "fatal: not a git repository").
- **🎫 Chip (`spawn_task`): no máximo 1 por sessão, e só para** bug de PRODUTO/dinheiro com evidência que não coube, ou continuação via `/handoff-sessao`. Achado na PRÓPRIA entrega → conserta na sessão; meta de passagem → descarta em 1 linha; estado compartilhado (main vermelha, CI, cota) nunca vira chip. Anuncie o **título exato** e que **quem clica é o founder** — não clicar é válido. → [loop-de-chips.md](docs/historico/loop-de-chips.md)
- **🔐 Segredo nunca em texto plano no chat** (secret/token/`decrypted_secret`) — a transcrição persiste em disco; use placeholder e o Supabase secrets.

## Índice — `docs/agent/` (referência operacional, LEIA o doc ANTES de tocar o domínio)

| Domínio | Doc |
|---|---|
| banco · migration · RLS · **acesso read-only** · PostgREST | [database.md](docs/agent/database.md) |
| deploy Lovable (3 camadas manuais, verificação) | [deploy.md](docs/agent/deploy.md) |
| sync · cron · Sentinela · assinaturas de incidente | [sync.md](docs/agent/sync.md) |
| **money-path** (precisão>recall, prove-sql, Codex/Caminho B) | [money-path.md](docs/agent/money-path.md) |
| financeiro (engines A1-A4/DRE/funding, data de baixa/DSO-DPO) | [financeiro.md](docs/agent/financeiro.md) |
| reposição/compras (motor, cmc-first, portal Sayerlack) | [reposicao.md](docs/agent/reposicao.md) |
| base de conhecimento (boletim↔SKU, versionamento) | [knowledge-base.md](docs/agent/knowledge-base.md) |
| tintométrico (fórmula↔receita, preço fail-closed, import) | [tintometrico.md](docs/agent/tintometrico.md) |
| lente "Ver como" (impersonação, write-guard) | [impersonation.md](docs/agent/impersonation.md) |
| telefonia (WebRTC, SIP, LGPD) | [telefonia.md](docs/agent/telefonia.md) |
| analytics · ler PostHog (HogQL read-only, sensores) | [analytics.md](docs/agent/analytics.md) |
| skills & MCPs (roteamento canônico) | [skills.md](docs/agent/skills.md) |
| modelos de dev (Opus/GLM/Codex/Gemini · portas) | [modelos.md](docs/agent/modelos.md) |
| **mapa do app** ("onde faço X" · rotas/gates · **3 empresas** · princípios) | [mapa-do-app.md](docs/agent/mapa-do-app.md) |
| worktrees · multi-sessão · RAM/Node · `heavy` | [worktrees.md](docs/agent/worktrees.md) |

Diário de PR/entregas: `docs/historico/` (`bugs-resolvidos.md`, `programas-vendas.md`, `auditoria-ux-redesign.md`, `estoque-picking-recebimento.md`). Runbook passo-a-passo de banco/deploy: `docs/runbooks/lovable-supabase.md`.

## ⚠️ Armadilhas recorrentes (caras — a maioria money-path/banco; detalhe no doc/agent indicado)

- **Lovable: 3 deploys fora do merge** (Publish · edge · migration) — **merge ≠ produção**; custom **não** auto-aplica (SILENCIOSA); **nunca** tocar `supabase/migrations/` (=DR). **4ª: o SW só troca de build quando o cliente clica** — bytes = **disponibilidade, não adoção**. → `deploy.md`/`database.md`
- **Acesso ao banco:** **leitura/diagnóstico EU rodo direto** via `~/.config/afiacao/psql-ro` (role `claude_ro`; read-only é do **wrapper**, não do papel). **Nuvem**: conector Lovable + `--sql-nuvem`/`--dados-nuvem`, nunca chip pro Mac. **Escrita**: eu aplico no ENVELOPE (idempotente+transacional+postcondição, pré-voo 🟢, validada por fora); fora dele, founder no SQL Editor. Script: `-v ON_ERROR_STOP=1` + marcador positivo de fim (senão sai **0 com ERROR**; CI: `test:hooks`). → `database.md` §1 · `docs/historico/psql-ro-exit-zero-em-sql-que-falhou.md`
- **Sync bidirecional do Lovable pode REVERTER a main:** commit "Changes" empurra o workspace VELHO sobre arquivo recém-mergeado (#1445: 4h; #1694: **2min35s**). Confira **defasado**, em **todos** os arquivos, `git log -S <string-nova> -- <arquivo>`; atropelou → restaure por PR. → `deploy.md`
- **PL/pgSQL é late-bound:** `CREATE` passa, a função só falha em RUNTIME → **teste EXECUTANDO** (PG17 `db/test-*.sh` / skill `prove-sql-money-path`), nunca só criando. → `money-path.md`
- **`CREATE OR REPLACE` função/view:** pré-flight `pg_get_functiondef`/`pg_get_viewdef` da PROD (apply manual diverge do repo); a última a recriar **vence**. VIEW só ACRESCENTA coluna no fim. **Repita o `WITH (security_invoker=on)` em TODO replace** — omitir RESETA a opção → a view lê como OWNER e **bypassa RLS** (falha ABERTA que o CI não vê); mas `off` **também é DESENHO** (view-gate `selfservice_*`) — ligar `on` ZERA o customer. **`DROP FUNCTION`+`CREATE` RESETA o ACL** (`REPLACE` preserva) → reemita o `REVOKE` **nomeando as roles**. → `database.md` §4
- **Cron `net.http_post` precisa de `timeout_milliseconds` explícito** (default 5s mata silencioso; `cron.job_run_details=succeeded` só prova o ENQUEUE — a verdade HTTP está em `net._http_response`). `_data_health_compute`+`data_health_watchdog`+`fin_sync_heartbeat` são um conjunto ACOPLADO. → `sync.md`
- **PostgREST:** capa em 1.000 linhas silencioso, **inclusive `.rpc()`** (`.range()` + `.order` estável). **`.or()` quebra em UPDATE** (42703 mesmo a coluna existindo) → RPC SQL-pura; negação é **NULL-blind**. **Nunca** interpolar input em `.or()` cru (ESLint `no-restricted-syntax` barra — usar helpers `@/lib/postgrest`). → `database.md`
- **Supabase RLS:** fechar função por `REVOKE` exige DUAS pontas (`PUBLIC` **e** `anon`), via `has_function_privilege`; SECURITY DEFINER bypassa RLS (gate na fronteira). Tabela nova **sempre** com RLS. → `database.md`
- **Money-path: ausente ≠ zero** (`Number(null)===0` é fabricação) → degradar para `null`/baixa-confiança, **nunca** fabricar número. Sinal money-path **nunca** em coluna jsonb multi-writer (upsert destrutivo) → coluna dedicada + 1 writer. → `money-path.md`
- **Cliente do grupo = 2 cadastros Omie LEGÍTIMOS** (Colacor SC + Oben, CNPJs distintos por vantagem fiscal): os users `@placeholder.local` **sem `profiles`** são **aliases fiscais**, NÃO lixo de import → **nunca deleção ad-hoc** de `auth.users`. Mas **canonicalizar** o histórico é decisão legítima de produto (≠ deleção). → `database.md` §5
- **Omie:** não confiar em `total_de_paginas` (paginar até página vazia + guard); enumeração pesada (~10k+) → bulk + `waitUntil` + retry, nunca N+1; após corrigir a FONTE, re-invocar o recompute (snapshots derivados não se regeneram). → `reposicao.md`/`sync.md`
- **Lente "Ver como":** `useAuth()` é SEMPRE real (escrita/identidade/RLS); só LEITURA usa `display*`/`effectiveUserId`. WebRTC fura o write-guard → gatear na fonte. → `impersonation.md`
- **Multi-sessão (worktrees paralelas):** coordene antes de tocar arquivo/função QUENTE — detalhe na §Multi-sessão ao fim. → `worktrees.md`
- **Teste SQL negativo** com `WHEN OTHERS THEN 'OK'` é teatro → capturar a SQLSTATE esperada + re-lançar o resto + **falsificar** (sabotar e exigir vermelho); o **gêmeo em TS** é `toThrow()`/`assertThrows` pelado — case a **marca do ramo**, não "lançou algo". RLS sob `SET ROLE authenticated` + GUC. **1 ambiente não prova** (#1483, locale): rode nos DOIS (`LC_ALL=C` **e** `pt_BR.UTF-8`), case **ASCII caixa-fixa sem `-i`**. **COMMITE antes** (`restaurar()` = `git checkout --`). Sabote **uma camada por vez** (a VERDE é redundante/inalcançada) e **com CONTROLE verde na MESMA invocação** — senão a sempre-vermelha aprova TUDO (`test:hooks` é outra invocação). → `money-path.md` · [base](docs/historico/falsificacao-sem-linha-de-base.md)
- **Validação só conta com EVIDÊNCIA POSITIVA** — rode o comando autoritativo, confirme que **terminou** e capture `exit 0` **colado**. Ausência de sinal NÃO é aprovação: processo enfileirado, `grep` sem ocorrência (**confira caixa/acento**) e linter sem a regra são **ausência de dado**. E o **shell fabrica VEREDITO** (recorte que engole o exit, `$?` de compound, wrapper que aborta sem rodar, `jq`/`grep`/flag locais) → catálogo completo em `docs/historico/evidencia-positiva-shell.md`
- **Máquina meta nova (gate, sensor, sonda, hook, motor, laboratório) só com INCIDENTE citado por ID no PR** — dano fora do repo (prod, dinheiro, deploy/migration ausente) ou verde-falso provado num PR de produto. CI vermelho/lento/flaky não é incidente, e o vermelho de uma máquina nunca justifica outra; sensor de uso de PRODUTO que nasce com a superfície é exceção. Construindo uma (stripper compartilhado, sonda fail-CLOSED, laço com teto) → [maquinas-meta.md](docs/agent/maquinas-meta.md)
- **Corte por ranking: o teto é o EIXO, não o tamanho.** `ORDER BY x DESC LIMIT n` só é seguro se `x` for o MESMO eixo da decisão que a tela serve — quando não é, aumentar `n` não corrige, só adia. Corrija por **UNIÃO com a fonte que conhece a decisão** (carteira/roteiro), nunca por limite maior. → `docs/historico/roteirizador-corte-cidades.md`
- **Fase N+1 exige SINAL da fase N** (a de PRODUTO): exija ≥1 sinal POSITIVO de uso em prod **com denominador** — "no ar e ninguém reclamou" é ausência de dado. Superfície de uso nasce **com o sensor**, no **ledger** (PostHog bloqueado no founder); sem sensor, a fase N+1 é instalá-lo. "Quando medir" é **query**, não recado. → `docs/historico/fase-sem-sinal.md`
- **Edge tem 6 gates no CI e nenhum cobre o outro:** `test:edges` (Deno, `--no-remote` — **nunca afrouxe o flag**), `edges:typecheck` (a Deno **NÃO** type-checa), **`edges:sintaxe`** (V8 parseia; redeclaração é BOOT_ERROR, #2720), **vitest** (lê a edge como TEXTO), e OS DOIS de sonda, que não se substituem: **`sonda:bump`** (`VERSAO` = O QUE mudou) e **`sonda:fingerprint`** (hash = QUE mudou; `-- --write`). → `docs/historico/ci-testes-edge-deno.md`
- **Deploy de edge: quem decide é `bun run pendencias:deploy` (ledger `deploy_atestacoes`), não o diff do PR.** Deploy ⇔ `(versao, fonte)` servido ≠ main; "o mapa mudou" **não** é motivo. Sonda humana só na 1ª atestação e **uma por leva** pós-deploy — nunca "para conferir de novo". **Cron de sonda ATIVO** (allowlist `sonda-cron-alvos.ts`; `sonda:cron-prova` exige zero efeito). → `docs/historico/deploy-redundante-ledger-e-cron-de-sonda.md`
- **Manifesto de módulos:** arquivo NOVO em `src/` precisa de dono em `src/lib/modulos/manifesto.ts` (`codigo`/`testes`) — senão `manifesto.gate` falha SÓ no CI (não no typecheck/lint local). Teste que importa código de OUTRO módulo = vazamento de fronteira → co-localize fonte+teste no MESMO módulo, não registre na baseline. → `docs/historico/modularizacao.md`
- **Roteamento de modelos (dev assistido):** dado real/secret nunca em modelo externo; **core sensível** (money-path/cliente/financeiro/auth/RLS/migrations/Supabase/estoque/vendas/sync-Omie) → **Opus real**; **GLM/DeepSeek** só em repo/worktree neutro. → `docs/agent/modelos.md`

## Merge (auto)

Todo PR não-draft **auto-mergeia (squash) quando o CI `validate` passa** (`.github/workflows/auto-merge.yml`, zero clique do founder). Para **segurar**, deixe-o **DRAFT**; nunca `gh pr merge --admin` de rotina. **No app, ao criar PR: ligue o Auto-fix** (`set_monitor`, `auto_fix`+`address_comments`) — o `<ci-monitor-event>` já autoriza consertar, commitar e push, e substitui o `pr-watch`. **Sem o app:** `scripts/pr-watch.sh <nº>` em background (cloud: `subscribe_pr_activity`, sem perguntar) e PushNotification no desfecho; **exit 6 = NÃO consultei** (≠ 5): `gh pr view` antes de avisar. Detalhe e conflito: `worktrees.md`. **Push cancela o CI em voo:** junte commits, reproduza o vermelho local, docs só após o verde.

## Stack

React 18 + TS 5.8 (**strict**) + Vite 5 + react-router 6 (lazy). Estado: `@tanstack/react-query` (`staleTime 60s`, sem refetch-on-focus, `retry 2`). UI: shadcn/ui sobre Radix; Tailwind 3. Tipografia Geist/Newsreader. Forms: react-hook-form + zod. Backend: **Supabase** (prod ref `fzvklzpomgnyikkfkzai`). Analytics PostHog (via `track()` de `@/lib/analytics`). PWA Workbox (offline-first picking/recebimento + fila de mutação). Toasts: **`sonner`** (único — `import { toast } from 'sonner'`). Cmd-K global ativo. Host: Lovable Cloud.

### Scripts

```bash
bun dev · bun build · bun lint
bun run test        # vitest — CANÔNICO (é o que o CI roda); bun test (runner nativo) ≠ disto
bun run typecheck   # 2 tsc: src (app.json) + scripts/&db/ (scripts.json). Só src = `typecheck:app`. tsc cru = no-op (root files:[])
heavy bun run test  # 'heavy' = semáforo de RAM (M2 8GB); prefixe test/build/typecheck/vitest
```

Health stack (`/health`): typecheck · lint · test · `bunx knip` (deadcode) · `bun run lint:shell` (shellcheck·`scripts/`·hooks·**`db/`**). Worktree novo: `bun install`.

## Design System (v3 — "fintech premium": Vercel/Mercury/Stripe Dashboard)

Tokens em `src/index.css` (paleta quase-neutra low-fatigue; `--status-*` dessaturadas; radius 6px; motion easing Vercel; dark via `next-themes`; `density-compact` global). Direção, benchmarks (pattern nominal, nunca skin) e anti-referências: `docs/visual-direction/`. **Convenções de código novo:**

- Status colors: `text-status-success/warning/error/info` — **não** `text-emerald-600`/`text-red-600`.
- Filtros de lista: `useUrlState` — não `useState`. Listas grandes: `useInfiniteScroll` + `useInfiniteQuery`.
- Atalhos: `useRegisterShortcuts` (dialog `?` auto-descobre); Cmd-K: `useRegisterCommands` — não listener `keydown` solto.
- Toast: só `sonner`. Skeleton: `<PageSkeleton variant>` — não `<Loader2 spin>` de página inteira. Empty: `<EmptyState tone="operational">`.
- Touch: `<Button size="touch">` (44px) / `balcao` (56px); `pointer:coarse` já dá ≥44px global.
- Ação global (sincronizar/importar/recalcular/gerar): `useMutationComRegistro` + `<UltimaExecucao acao>` (`src/components/execucoes/`) — não `useMutation` cru; edge single-shot com cron registra server-side (`_shared/registro-execucao.ts`). **1 escritor por slug**; ação sobre UM registro: estado no próprio registro.
- Heading hero: `font-display` (Newsreader). Analytics: `track()` com `<area>.<action>` — não `posthog` direto.

## Auth & roles

`AppRole = 'employee' | 'customer' | 'master'`; `isStaff = isAdmin || isEmployee || isMaster` — tudo via **`useAuth()`** (não recriar). **Fail-closed:** query de role/approval falha → role `null`, approval `false`. Customers precisam de `is_approved`; staff é auto-aprovado. `commercial_roles` é paralelo — **2 vocabulários numa coluna** (authz: **0 linhas**), exclusivos por `UNIQUE(user_id)` → [vocabulario-de-papel-pela-metade.md](docs/historico/vocabulario-de-papel-pela-metade.md). Sales-only por CPF: `useSalesOnlyRestriction`. 5 personas operacionais = **recortes de acesso**, não roles.

## Convenções de código

Pages PascalCase; hooks `useX` camelCase; rotas **e** código em **pt-BR** (`/recebimento`, `agruparPorMes`); imports absolutos `@/`; tabelas Supabase `snake_case` PT. **LLM em edge:** código novo → Anthropic direto (`ANTHROPIC_API_KEY` + `MODELO_PADRAO` + prompt caching + tool-use não-forçado + gate `authorizeCronOrStaff`); legado usa o gateway Lovable/Gemini. Roteamento de skills (qual usar por tarefa): `docs/agent/skills.md`.

## gstack (REQUIRED)

Obrigatório no Mac: `/review` `/investigate` `/browse` `/qa` vêm dele. **Sensor, não bloqueio**: [`vigia-gstack.sh`](.claude/hooks/vigia-gstack.sh) avisa no boot se faltar; na nuvem não existe por desenho → substitutos. Web → `/browse` (nuvem: `WebFetch`).

## Multi-sessão (regra — detalhe em `docs/agent/worktrees.md`)

**Uma sessão Claude por working tree.** NUNCA 2 sessões no diretório principal — o branch-flip vaza entre elas (risco de perda). Worktrees isolam (`bun run wt <branch>`). **Antes de tocar arquivo/função QUENTE:** conferir `origin/main` + `gh pr list` + migrations paralelas — **e RE-conferir imediatamente antes do `gh pr create`** (o auto-merge fecha PR em minutos). **Conflito de ARQUIVO é só UM eixo:** a tarefa pode já estar ENTREGUE na main sem colidir com arquivo seu — antes de implementar **e** antes de entregar, procure o ARTEFATO com `git fetch && git grep <símbolo> origin/main`; busca por TÍTULO de PR é CEGA a isso. **Sincronize antes de MEDIR.** **Guarda por estado de PR é de INSTANTE** (#2875 mergeou 18s após a leitura `isDraft`): antes de gasto IRREVERSÍVEL e COMPARTILHADO (cota Codex, deploy) re-confira colado — `updatedAt`/`mergeStateStatus`; aviso de sessão-irmã é PISTA, prova é o artefato. Higiene de RAM/Node na M2 8GB: `wt:status`/`wt:clean`/`wt:reap`/`wt:prune`.
