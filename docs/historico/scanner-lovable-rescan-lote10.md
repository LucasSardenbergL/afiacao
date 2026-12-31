# Rescan do scanner Lovable Security — lote 10 (2026-12-24)

Continuação do [lote 9](scanner-lovable-rescan-lote9.md). O painel foi de 17 para **41 achados** (3 críticos, 38 avisos). De novo só com os títulos dos prints: a atribuição título → código é nossa. Triagem por três agentes de leitura; os fatos que mudaram permissão foram reconferidos no código ou na PROD (`psql-ro`).

## Decisões do founder (2026-12-24)

1. **Resultado das ligações da rota:** cada vendedor vê a própria carteira. O master vê tudo.
2. **Cobertura de carteira:** o vendedor segue liberando sozinho, mas só para quem é da equipe.
3. **Sincronizações do Omie sem tela** (NF-e, CT-e, pedidos de compra, itens de venda, itens por SKU): humano, só master. Muda o "fora, de propósito" de 23/12, que não tinha visto que o corpo escolhe a empresa.
4. **PARAR no WhatsApp:** vale também para texto livre.

## O que era real

| Achado | O que foi feito |
|---|---|
| Retrato mensal da carteira regravável por funcionário (crítico) | `carteira-positivacao-snapshot`: humano só master |
| Resultado das ligações da rota visível a toda a equipe (crítico) | Recorte de carteira em `route_contact_log` e na fila do dia (`route_queue_snapshot`) |
| **Relatório mensal com HTML do cadastro do cliente** | Escape na edge e `sandbox=""` na prévia (abaixo) |
| Ciclo diário do Omie com empresa livre | `omie-cron-diario`: humano só master, lista fechada de empresas |
| Simulação do tintométrico sobre integração só do master | `/simulate` e `/reconcile` só master |
| Consulta livre ao Omie | `omie-sonda-recebimento`: humano só master |
| Visitante descobre quem é cliente, e gasta cota do Omie e da ReceitaWS (3 avisos) | `buscar_por_documento` responde sempre igual, sem consultar nada; o cadastro parou de chamar |
| Ex-funcionário lê ligações, rascunhos e financeiro | Trava de leitura por papel em 10 tabelas e em `standard_processes`; o desligamento apaga `fin_permissoes` |
| Carteira liberada para qualquer conta | Trava em `carteira_coverage`; quem liberou não muda depois |
| Pedido recorrente com endereço alheio | Trava no banco; na edge, `user_id` no endereço e nas ferramentas |
| Autoria forjável (grupo de cliente, pedido programado, execução) | Trigger `private.carimba_autoria` |

O **relatório mensal** era pior que o título. O nome do cliente e o da ferramenta entravam crus no HTML, e a prévia abria esse HTML num iframe da mesma origem: um cliente podia rodar script na sessão de quem abrisse a prévia. Não foi reproduzido em navegador. Na medição não havia nenhum nome com `<` ou `>`.

Quase tudo era latente: 0 linhas em `route_contact_log`, `carteira_coverage`, `fin_permissoes`, `standard_processes`, `recurring_schedules` e `cliente_grupos`. Alcançáveis no dia: o retrato mensal, o relatório mensal, o ciclo do Omie e a consulta por documento.

## O que ficou como está (aceitar no painel)

Modelos de WhatsApp e conversa com qualquer cliente (caixa compartilhada; teto de 200/dia e opt-out valem) · pedido removido legível pela equipe (trilha de auditoria; o desfazer precisa ler) · conta bancária inativa e arquivo recusado visíveis ao financeiro · valor de estoque para o papel estratégico · configuração da rota legível pela equipe (a fila depende) · rascunho de pedido, relatório e processo de qualquer cliente (não há recorte por carteira na venda) · recalcular custos e sincronizar status de produto (só antecipam o cron) · importar NF-e por chave e buscar CEP (recebimento e roteirizador usam) · arquivo do master em pasta de outra empresa (não há segregação por empresa).

Já resolvidos, o painel está atrasado: `nvoip-calls` (410) e autoria na base de conhecimento.

**Não identificados:** os 2 "Staff can see internal database object names". Melhores candidatos: `jobname` em `get_carteira_saude` e mensagem crua do Postgres na resposta de edges de equipe.

## Fora deste lote

- O relatório mensal vai para `profiles.email`, que o próprio cliente edita. Com o HTML escapado o conteúdo é o nosso, e só o master envia.
- Cancelar de novo um pedido de compra já cancelado sobrescreve o motivo (só master).
- `fin_estoque_valor` legível por funcionário (0 linhas), enquanto as RPCs do mesmo dado exigem papel estratégico.
- `fin_user_can_access` aceita linha em `fin_permissoes` sem papel: é o desenho da tabela.

## Prova

- **Banco:** `db/test-seg-lote10.sh`. ANTES reproduz os furos; depois, 90 asserts com controles e 24 sabotagens, mais um clone sem sabotagem que tem de ficar verde, em `LC_ALL=C` e `pt_BR.UTF-8`.
- **Edges:** `_shared/gate-master_test.ts` (employee → 403 com zero efeito), `monthly-report/html-escapado_test.ts`, `tint-sync-agent/simulacao-master_test.ts`, `whatsapp-send/parar_test.ts`.

## Revisão

**Revisor adversarial independente (Caminho B):** nenhum P0 ou P1. Entraram no mesmo PR: o recorte da fila do dia, que tinha ficado aberta à equipe; `fin_permissoes` na idempotência do desligamento; dono das ferramentas no pedido recorrente; nome da execução seguindo quem consta nela; e as provas que faltavam (UPDATE da cobertura, INSERT de membro de grupo, as duas tabelas de score, edição de rascunho).

**REVISÃO INDEPENDENTE (Codex) PENDENTE:** a cota reabre em 2026-12-26 18:50, junto com os lotes 8 e 9.

**Revisão por Fable no lugar do Codex (2026-12-25, decisão do founder):** revisor adversarial em contexto separado, conferindo em produção. Nenhum P0/P1. P2 e P3 em [scanner-lovable-revisao-fable-lotes-8-a-11.md](scanner-lovable-revisao-fable-lotes-8-a-11.md).

## Produção (2026-12-24)

| Camada | Prova |
|---|---|
| PR #4815 | Mergeado às 21:22Z, CI verde |
| Migration `20261224150000` | Ensaio, depois tentativa #2110. Por fora, via `psql-ro`: 10 `so_equipe_le`, os 2 recortes da rota sem as policies antigas, 5 triggers `carimba_autoria`, md5 de `desligar_funcionario` = `050deb7a…` |
| 13 edges | Publicadas pela sessão, com 85 arquivos conferidos por sha256. As 13 em `CONFERE` no ledger: 8 pela sonda (tentativa #2112), 4 pelo relé OPTIONS (#2115) e `omie-cliente` pela sonda (#2116) |
| Telas | Publicadas pelo vigia; o ar serve `16f4b7b6`, que contém o merge |

### Painel

O scan das 18:49Z (anterior ao merge) tinha 50 findings. Por ordem do founder, 21 de funcionamento previsto foram aceitos com motivo: 20 pela sessão e o crítico `8cd5202411e13c97` (modelos de WhatsApp) por ele, porque o Lovable exige aprovação humana para ignorar crítico.

**Os 2 "internal database object names" foram identificados:** `fin-ic-reconcile` e `omie-nfe-recebimento-sync` devolvem o nome de uma tabela na mensagem de erro à equipe. Risco aceito.

**Reais, abertos, risco baixo:**
- `call_log`: o vendedor pode alterar resultado, duração e cliente das próprias ligações (a gravação é do navegador; só alcança as linhas dele).
- `cancelar_pedido_sugerido`: cancelar de novo sobrescreve autor e motivo (só master).

**Rescan:** o scan completo só roda com o projeto aberto no editor do Lovable; pela sessão a ferramenta recusa. Restam 29 abertos: 26 corrigidos (lotes 9 e 10 e anteriores) que só saem com esse scan, e os 3 acima.

**Lição:** pedido "somente leitura" ao agente do Lovable não impediu edição. Um aviso automático de erro de build o levou a commitar `deee14c3c` direto na main (2 anotações de tipo em `release-sayersync.ts`, sem efeito em execução). Depois de qualquer mensagem ao Lovable, confira `git log origin/main`.
