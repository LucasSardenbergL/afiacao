# docs/runbooks/ — procedimentos operacionais (movido do CLAUDE.md em 2026-06-14)

Passo-a-passo estável pra tocar áreas sensíveis. **Leia o runbook relevante ANTES de agir.** As REGRAS-chave estão destiladas no CLAUDE.md (§0 Armadilhas + §5 "Banco & deploy"); aqui fica o detalhe operacional completo.

> 🚦 **A tabela abaixo é GATEADA** (`scripts/docs-indice-gate-check.ts`, dentro do `bun run test`): o que vale é a **1ª coluna** — ser citado dentro do resumo de outra entrada **não** conta como estar indexado. Deixam o CI **vermelho**: runbook sem linha própria · linha apontando para arquivo que não existe · o mesmo doc em duas linhas · `[a.md](b.md)` (texto ≠ destino) · resumo com menos de 30 chars. O `tint-sync-corte-csv.md` viveu fora do índice **sem um único link no repo inteiro**: existia e era inalcançável. Detalhe em [gate-indice-docs.md](../historico/gate-indice-docs.md).

| Runbook | Quando ler |
| --- | --- |
| [lovable-supabase.md](lovable-supabase.md) | tocar **banco, migration, edge function, deploy do frontend, cron, schema** no Lovable/Supabase |
| [sayersync-release.md](sayersync-release.md) | **publicar uma versão nova do conector SayerSync** (workflow com aprovação, rollback, configuração do robô) |
| [datawedge-picking.md](datawedge-picking.md) | configurar o **leitor Zebra (DataWedge)** para o picking v2: perfil KEYSTROKE com prefixo `~~` + AIM id + ENTER, e o teste do aparelho |
| [tint-sync-corte-csv.md](tint-sync-corte-csv.md) | **aposentar o CSV manual** do catálogo tintométrico e ligar o sync SayerSystem em tempo real (faxina → re-scan → reconciliação → flip). ⚠️ money-path: o **flip** é a operação de risco — só depois da reconciliação provar divergência ~zero |
| [tint-staging-vacuum-full.md](tint-staging-vacuum-full.md) | **`VACUUM FULL` do staging de fórmulas tint** (T2 do plano v8): pausa da ingestão (`sync_enabled`), pré-voo read-only com impressão digital do conteúdo, `SKIP_LOCKED` numa instrução só no SQL Editor com teto de 2 min, e pós com contagem exata + digital iguais e tamanho menor. Founder roda |
| [radar-indices-lista-nulls-last.md](radar-indices-lista-nulls-last.md) | **Recriar `idx_radar_lista_estab` e `idx_radar_lista_novas` com `NULLS LAST`** (B4 do plano v9): pré-voo read-only, `CREATE INDEX CONCURRENTLY` com nome `_nl`, prova de plano sem `Sort`, só então `DROP`+`RENAME`, reversão. Um bloco por execução no SQL Editor. Founder roda |
| [importar-nfe-recebimento-rpc.md](importar-nfe-recebimento-rpc.md) | aplicar a **RPC transacional de recebimento de NF-e** (`db/2026-10-18-importar-nfe-recebimento-rpc.sql`) e as edges `omie-nfe-webhook` v1.5 / `omie-nfe-recebimento-sync` v1.5 NA ORDEM certa (migration → validação → `NOTIFY pgrst` → as 2 edges na mesma leva → validação ponta a ponta com denominador). ⚠️ money-path: edge sem a migration responde 500 nomeando-a; a janela de versões mistas e o passivo (52 efetivado sem itens) estão descritos |
| [sayerlack-pedido-portal-nao-entrou.md](sayerlack-pedido-portal-nao-entrou.md) | pedido digitado no **portal Sayerlack não virou pedido de compra no Omie** (CP006, IP002–IP008, "não sei se entrou", senha do portal, Browserless, cron parado, backlog) |
