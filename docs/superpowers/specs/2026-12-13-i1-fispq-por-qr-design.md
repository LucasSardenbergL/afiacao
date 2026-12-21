# I1 — FISPQ por QR (Picking & Estoque, eixo I) — desenho curto

> Item I1 de `docs/superpowers/plans/2026-12-13-picking-estoque-estado-da-arte.md`. Escopo **A (completa)** escolhido pelo founder em 2026-12-13.

## Intenção

Quem separa, recebe ou expede produto químico escaneia um QR (etiqueta, prateleira ou tela de separação) e abre a **FISPQ vigente** daquele SKU. Se não houver FISPQ, a tela diz isso claramente, sem link quebrado nem documento errado.

## Medição que mudou o desenho (prod, psql-ro, 2026-12-13, `FIM-OK`)

| empresa | SKUs ativos | com boletim confirmado | com FISPQ |
|---|---|---|---|
| colacor | 2.288 | 0 | 0 |
| oben | 985 | 0 | 0 |

- `kb_documents`: 297, todos `boletim_tecnico`, com **0 `msds`**.
- `omie_product_spec_links`: **0 linhas**. A premissa "partir do vínculo boletim↔SKU" estava vazia.
- `colacor_sc` não aparece em `omie_products`. O picking v2 só conhece `oben`/`colacor`.

## Abordagens

- **A (escolhida): cadastro próprio + QR.** Tabelas `fispq_documentos` e `produto_fispq` (append-only, 1 vigente por SKU), RPCs master para escrever, rota staff para ler. Dá valor assim que alguém cadastra a primeira FISPQ.
- **B: só front.** Hoje mostraria "sem FISPQ" em 100% dos SKUs, e o cadastro viraria I1b.
- **Descartada: FISPQ como `kb_documents.type='msds'`.** O upload da base de conhecimento dispara a ingestão/extração paga de boletim, e o vínculo spec↔SKU não serve a um documento sem spec.

## Decisões

1. **Rota autenticada (staff), não pública:** `/admin/estoque/fispq/:conta/:produto`, sob `RequireStaff`. A URL leva só a conta e o código Omie. O PDF vive no bucket **privado** `knowledge-base/fispq/` e abre por **signed URL de 10 min**. Quem escaneia sem sessão passa pelo login. Uma FISPQ pública para o socorrista na rua é desejável, mas fica para a I4 (ficha de emergência), com desenho próprio de LGPD.
2. **QR:** página `/admin/estoque/fispq` para imprimir etiquetas, a partir das FISPQs vigentes ou de qualquer SKU buscado. O QR aponta para o **SKU**, não para o PDF, e por isso a etiqueta impressa continua valendo quando a FISPQ é revisada.
3. **No picking v2:**
   - `SeparacaoV2`: botão "FISPQ" em cada linha abre um diálogo, sem sair da tarefa, com a ficha e o QR.
   - Supervisor: card de cobertura com denominador (`AdminEstoquePicking`, aba Supervisor).
4. **Vínculo só por humano (master):** o cadastro sobe o PDF e o master escolhe os SKUs (todas as embalagens). Não há casamento automático de código (precisão > recall: FISPQ errada é pior que nenhuma).
   - **Revisão 2026-12-21 (cadastro em lote, pedido do founder):** o humano continua no circuito, mas a tela agora **sugere**. O master solta vários PDFs; o navegador lê o texto (pdf.js, sem edge e sem LLM) e as regras de `src/lib/picking/fispqLote.ts` preenchem produto, código, fabricante e revisão. Campo não lido fica vazio e destacado. A data **nunca** é inventada: duas datas rotuladas diferentes, data futura ou inválida dão vazio.
   - A sugestão de SKU é por **código exato** seguido de sufixo de embalagem conhecido (`QT GL LT L5 BD BH BB FG BA Q4`, `NNN ML`), só entre SKUs **ativos da Oben**. Código que continua (`FL.6269` × `FL.6269.02BD`, `FC.6975` × `FC.6975.EXP`) não casa. Se alguma descrição tem o código com resto desconhecido (`DPA.1505AQT`), o código é **ambíguo** e a linha fica **sem** sugestão. Sem casamento também fica sem. Nessas linhas o master vincula à mão ou não vincula.
   - Os SKUs sugeridos vêm pré-marcados e editáveis. **Nada é gravado sem o clique em "Registrar todas"**, que grava cada linha completa pela `fispq_registrar` e mostra o resumo do que foi gravado e do que ficou para trás, com o motivo.
   - Versionamento na tela: revisão mais antiga que a vigente não grava; mesma revisão do mesmo produto conta como "já cadastrada"; SKU marcado em duas linhas do lote bloqueia as duas. Sem a lista de vigentes, nada grava.
   - Precisão medida no 1º lote (12 PDFs Sayerlack, 2026-12-21): 12/12 cabeçalhos lidos certo; 11/12 com SKUs sugeridos; o `FC.6975.EXP` ficou sem sugestão, como esperado (o SKU é `FC.6975`), e o vínculo é feito à mão.
5. **Sensor no servidor:** `fispq_consultar` grava `fispq_consultas` (`com_fispq`/`sem_fispq`, origem `qr`/`separacao`/`admin`) na mesma chamada que serve. O denominador fica em `fispq_cobertura()`, com consultas de 30 dias e SKUs ativos com FISPQ. O PostHog (`fispq.consultada`, `fispq.pdf_aberto`, `fispq.etiquetas_impressas`, `fispq.registrada`) é só conveniência. A allowlist do `analytics_ledger_registrar` não foi tocada (função viva disputada por outras trilhas).
6. **Ausente ≠ vazio:** a borda (`src/lib/picking/fispq.ts`) lança erro em chave ausente ou tipo trocado. A tela distingue "não consegui verificar" de "nenhuma FISPQ cadastrada".

## Deploy

Migration manual `20261213201731_fispq_por_sku.sql` (SQL Editor) e Publish. Não há edge. Se o front for publicado antes da migration, a tela mostra "não consegui verificar", nunca "sem FISPQ".

## Fica para depois

- I2 (classe ONU na linha e no volume) e I4 (ficha de emergência pública).
- Arquivo órfão no storage quando o upload passa e a RPC falha: raro e inofensivo, porque fica no bucket privado. Limpeza só se aparecer volume.
- `colacor_sc`, quando o picking v2 passar a conhecê-la.
- Leitura de FISPQ de outros fabricantes (Norquima, Mastercol): as regras cobrem rótulos comuns (`Nome do produto:`, `Fornecedor:`, `Data de revisão:`), mas não foram medidas com PDF real. O que não ler fica vazio para o master.
