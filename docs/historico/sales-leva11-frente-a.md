# /sales leva 11 — Frente A (edição × Omie, origem imutável, centavos por linha), 2026-12-02

Fonte: revisão final do Codex (2026-12-02), com 1 P1 e os P2-2 a P2-6. A Frente B (folha `/sales/print` e backfill dos 33 totais) tem diário
próprio em [sales-leva11-frente-b.md](sales-leva11-frente-b.md).
Decisões do founder: **P2-2 importado vence** (o recibo do app some do feed quando a importada do mesmo PV está viva); **P2-3 rotular
"Total dos produtos"**, sem coluna nova de frete/ST/IPI.

## O que mudou

| # | Achado | Correção | Onde |
|---|---|---|---|
| P1 (money-path) | Salvar só a observação de um pedido do app excluía e reincluía os itens com o preço do RECIBO. Uma correção de preço feita direto no Omie era desfeita sem aviso. | Antes de qualquer escrita, `vereditoItensVivosEdicao` compara os itens vivos do `ConsultarPedido` com o recibo: multiset da chave `sku:qtd:preço4:centavos(qtd×preço)` e legibilidade dos dois lados (`itemLegivel` recusa booleano/null/""). Se divergir → `blocked: pv_mudou_no_omie`, nada é despachado e a posse é liberada. Edição só de cabeçalho (`itensIguaisAoRecibo`) não exclui nem reinclui, dispensa o plano de CFOP e tira o `det` do espelho da leitura final. Leitura final ilegível → divergente. | edge `omie-vendas-sync` v1.62 (#4404) |
| P2-2 | O gêmeo app+importado contava 2× em "Todos" (24 pares, R$ 13.419,56). | View `order_feed`: o ramo sales esconde o recibo do app (`hash_payload` nulo, com PV) quando existe a importada viva `omie_<conta>_<pid>` na mesma conta. `gemeo_importado_id` segue fechada a `authenticated`. | migration `20261202150000` (#4406); folha → Frente B |
| P2-3 | Frete/ST/IPI ficam fora do total. | Rótulo "Total dos produtos" no cupom de venda, na ficha (`SalesOrderDetailSheet`) e no WhatsApp. "Subtotal conhecido" quando falta preço em algum item. Afiação mantém "Total". | front (#4406) |
| P2-4 | O total arredondava a soma bruta; o Omie arredonda por linha. | `_shared/centavos.ts` (half-up via `toFixed(9)`; o `toFixed(6)` da 1ª versão promovia 1,7049997 → 1,705, achado do Codex). `apurarSubtotalPedido`, a releitura e o write-back da edição somam centavos por linha. RPC `aplicar_edicao_pedido_omie` aceita `p_total` a ≤ R$ 0,005 da soma por linha ou da crua e grava o canônico por linha. | edge v1.62 + `sync-reprocess` v1.24 (#4404); migration `150000` (#4406) |
| P2-5 | Importados com total bruto. | Backfill de 33 (Frente B): Σ R$ 37.829,50 → R$ 33.736,96. | migration `20261202160000` (#4405) |
| P2-6 | Staff alterava pedido importado pelo PostgREST. | Trigger `private.sales_orders_origem_omie_imutavel` (SECURITY INVOKER, BEFORE INSERT OR UPDATE, `tgtype=23`): com `current_user` authenticated/anon, INSERT ou UPDATE de linha `omie_%` → 42501 `ORIGEM_OMIE_IMUTAVEL`. O service_role (sync) segue escrevendo. Ficou em migration **irmã** porque o DDL em `sales_orders` dentro da 1ª migration fazia as provas de corpo vivo (`cv_cadeia`) reaplicarem a view e cair no PRE estrito. | migration `20261202150100` (#4406) |
| extra | O checkout podia re-enviar um pedido que outra tentativa acabou de mandar ao Omie. | `idempotency.ts`: o UPDATE leva `.is('omie_pedido_id', null)`; 0 linhas → relê e lança "já enviado" ou "estado indeterminado". | front (#4406) |

## Provas

- `db/test-sales-leva11.sh` (PG17, núcleo do CI): **20/20** asserts nos dois locales; **14/14** sabotagens vermelhas, com controle verde na mesma invocação.
- Edge: os 6 gates verdes (test:edges, edges:typecheck, edges:sintaxe, vitest, sonda:bump, sonda:fingerprint) + canaria:bump (`identidade-a2-client-to-user-v5`) + mutcheck `omie-pedido-subtotal.mut` 12/12.
- Codex: 2 rodadas no desenho e 1 no diff (9 achados; incorporados todos, menos o #3 e o #6/#7, ver follow-ups).

## Deploy (3 camadas)

- **Migrations:** `150000` (recibo 1688), `150100` (1689) e o backfill `160000` (1691), em 2026-12-02 ~20:07 UTC. Validado por psql-ro: `order_feed` md5 `6dfdfa04…` com `security_invoker=true`; RPC md5 `d889284b…`; trigger `tgtype=23`, sem EXECUTE para authenticated/anon; backup `private.leva11_backfill_total` com 33 linhas.
- **Edges:** `omie-vendas-sync` v1.62 e `sync-reprocess` v1.24, deployadas pela sessão via MCP Lovable em 2026-12-02 20:56 UTC, com a colagem do `pendencias:pacote` (`c31cb2df1386`). O agente conferiu 78/78 sha256 contra `58e81e2b6` e respondeu `No files were edited.` (2,3 créditos). O sensor de edição deu `SEM_EDICAO` (0 commits do bot em 6 min). A atestação do par `(versao, fonte)` fica com o cron de sonda (`37 */2`), pela regra de não sondar de novo à mão.
- **Publish:** feito pelo vigia; `lovable-publish.sh --julgar` → `ar=58e81e2b head=58e81e2b` `VEREDITO=JA_NO_AR`. O build cobre #4405, #4406 e #4404. O SW só troca quando o cliente clica: isso é disponibilidade, não adoção.

## Follow-ups (fora desta leva)

1. ✅ Resolvido no #4426, ver [sales-receita-centavos-por-linha.md](sales-receita-centavos-por-linha.md). Era: `receitaLiquidaItem` (src e edge) e a linha do cupom ainda usavam `Math.round` em ponto flutuante: `0,5 × 2,01` dá 101 centavos no cabeçalho e 100 na receita. Mexer quebra a paridade src×edge (fin-valor-cockpit), então fica para uma leva própria.
2. A releitura final da edição não confere o `codigo_parcela`. Edição só de prazo pode confirmar a parcela pedida mesmo que o Omie devolva outra (latente #9 do relatório). **Resolvido na #4427 (edge v1.65-releitura-parcela):** `vereditoParcelaReleitura` em `edicao-omie.ts` compara a parcela relida com a enviada; divergente ou ausente lança antes do write-back e a posse sai divergente. Teste Deno casa a marca do ramo (`parcela_releitura_divergente`/`_ausente`), falsificado em 4 sabotagens; o vitest de fiação garante que o throw vem antes do `aplicar_edicao_pedido_omie`.
   - **A versão de 8 argumentos de `aplicar_edicao_pedido_omie` fica. Ela é o núcleo, não uma sobra** (decisão de 2026-12-04, ver a seção abaixo). A nota antiga dizia "só sai depois que o resolver migrar para a de 9 argumentos", e estava errada: a de 9 também chama a de 8.
3. ✅ Resolvido em 2026-12-04, ver [sales-desconto-3-importados-oben.md](sales-desconto-3-importados-oben.md): desconto lido no Omie (gêmeas com valor igual) e aplicado pelo envelope (recibo #1744). Era: 3 importados (oben 10068, 10116, 12227) seguiam brutos porque a linha tinha `desconto_valor` NULL, e ausente ≠ zero.

## Decisão 2026-12-04: a sobrecarga de 8 argumentos é o núcleo e fica (sem migration)

O pedido era remover a "sobrecarga antiga" de 8 argumentos. A decisão foi **mantê-la**. O Codex concordou, com ressalvas (achados 1 a 6 abaixo).

**Evidência (psql-ro, prod, 2026-12-04, consultas terminadas com marcador `FIM-OK`):**

| assinatura | prosecdef | ACL | anon / authenticated / service_role | pronargdefaults |
|---|---|---|---|---|
| `aplicar_edicao_pedido_omie(…8)` | f (INVOKER) | `{postgres=X/postgres}` | f / f / f (PUBLIC f) | 0 |
| `aplicar_edicao_pedido_omie(…8, p_token uuid)` | t (DEFINER) | `{postgres=X, service_role=X}` | f / f / t | 0 |

- A de 9 valida a posse (token, `deleted_at`, tentativa despachada e sem desfecho, tudo sob `FOR UPDATE`), chama `public.aplicar_edicao_pedido_omie(` com os **8 argumentos posicionais** e marca `concluida`. O COMMENT dela diz isso: "grava pela versão de 8 args".
- `pedido_edicao_omie_resolver_com_recibo(…11)` também chama a de 8 e marca `resolvida`.
- O dono das três é `postgres`, e `has_function_privilege(proowner, A, 'EXECUTE')` dá `t` para todas.
- `pg_depend` vem vazio, porque PL/pgSQL é late-bound. Com `track_functions = none` não há estatística de chamadas. Um `DROP` passaria sem erro e só quebraria em RUNTIME (`42883`), **depois** de o Omie já ter sido mutado.
- Repo (varredura Fable): a única chamada `.rpc` é a da edge `omie-vendas-sync/index.ts:4400`, com 9 argumentos (`p_token`). `db/test-pedido-edicao-recibo.sh` já sabota `oito_args_vivo`, e `db/test-pedido-edicao-cabecalho.sh` exercita a de 8 pelo resolver.

**Por que não DROP:** quebraria a edição com posse e a liberação com recibo. O resolver também não pode "migrar para a de 9": ela exige `desfecho IS NULL` e grava `concluida`, enquanto o resolver precisa gravar `resolvida`/`resolvida_por` e atende tentativas `divergente` (Codex, achado 2). Cada entrada autoriza a sua transição, e as duas reutilizam o mesmo núcleo de gravação.

**Por que não renomear agora** (`_…_nucleo`): `ALTER FUNCTION … RENAME` preserva OID, dono e ACL e pode ir atômico com o `CREATE OR REPLACE` dos dois chamadores. O benefício hoje é só nominal, e o risco é real: referência textual esquecida, ou `SECURITY DEFINER`/`search_path` omitidos ao substituir o corpo. Vira opção defensável se o requisito for tirar o nome sobrecarregado da API.

**Riscos que ficam registrados:**
1. O ACL fecha a chamada direta pelas três roles da aplicação. "Só postgres" descreve o *grant explícito*: um superusuário, ou um dono de `SECURITY DEFINER` que herde o privilégio, chega à de 8. Um `GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public` a reabriria hoje. (`ALTER DEFAULT PRIVILEGES` só afeta objetos futuros.)
2. **Nunca dar `DEFAULT` a `p_token`.** Com ele, as duas aceitariam os mesmos 8 tipos e as chamadas internas falhariam com `42725` (ambiguous_function), sem que cast nem qualificação desempatem. A guarda é `pronargdefaults = 0` na de 9.

O COMMENT da de 8 no catálogo poderia ganhar "núcleo interno — não remover", mas uma migration manual só para isso não se paga. O resíduo da leva 1 ("revogar a de 8 args depois da drenagem") já foi cumprido pelo `REVOKE ALL … FROM PUBLIC, anon, authenticated, service_role` da migration `20261129120000` (l.188).

## 2026-12-04 (b): a lápide `pedido_edicao_omie_resolver_com_recibo` de 9 args sai (migration `20261204141257`)

A de 9 args do resolver era uma **lápide**. Desde a `20261201113627`, o corpo dela é só `RAISE … 0A000`, para que a edge anterior à v1.60 não liberasse com a nota e o prazo velhos. Ela ainda tinha EXECUTE para `service_role`, mas não fazia nada.

**Por que sai:** a edge servida é a v1.66 (sonda no ledger `deploy_atestacoes`, 2026-12-04 16:37) e a `argsDaLiberacao` manda sempre os 11 argumentos. Nenhuma função do banco cita a lápide, e nenhuma baseline (deriva, authz, snapshot) a registra. Se uma edge antiga voltasse, ela receberia `PGRST202`/`42883` em vez de `0A000`. A falha continua **fechada**: nada é liberado.

**A migration** segue o molde LOCK → PRE → DROP → PÓS:
- trava `pedido_edicao_omie_tentativa` como as migrations históricas, para que ninguém reviva a lápide entre a PRE e o DROP;
- a PRE aborta se o `md5(prosrc)` da lápide não for o lido da PROD (`f1b02813…`);
- `DROP … RESTRICT`;
- a PÓS confere: a lápide sumiu; sobra **uma** resolver; a de 11 e a posse de 9 seguem DEFINER, do dono do núcleo, com `search_path` vazio e sem DEFAULT, e o ACL delas é exatamente {dono, `service_role`} (conferido por `aclexplode`); o núcleo de 8 segue INVOKER e só o dono o executa;
- `NOTIFY pgrst, 'reload schema'`.

**Prova:** `db/test-drop-resolver-recibo-9args.sh` (PG17), com 16 asserts e 6 sabotagens × 2 locales, registrada em `db/nucleo-ci.d/`.

**Codex: concorda com ressalvas.** Todas foram incorporadas (LOCK, `aclexplode`, dono/`search_path`, NOTIFY, D2 com as 11 chaves nomeadas). Ficam registrados dois pontos:
1. **DR:** depois deste DROP, reaplicar **sozinha** a `20261201113627` aborta na PRE dela, que exige a de 9 args. O replay cronológico funciona: o recibo cria a de 9, o cabeçalho a troca pela lápide e esta migration a remove.
2. **Nunca dar DEFAULT a `p_notes_relida`/`p_notes`.** Com DEFAULT, a de 11 passaria a casar as 9 chaves de uma edge antiga, e `p_notes_relida DEFAULT false` liberaria com a nota velha.

A prova usa a fixture do núcleo de 27/11. O núcleo da leva 11 (`20261202150000`) não muda com esta migration, e o D2 só prova que o elo resolver → núcleo sobrevive ao DROP.
