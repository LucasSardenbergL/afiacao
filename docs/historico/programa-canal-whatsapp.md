# Programa Canal WhatsApp — benchmark "WhatsApp da Lu" (Magalu) → Colacor/Oben

> Origem: pesquisa de benchmark em 2026-07-12 (pedido do founder: "o que dá pra copiar da Lu?"), priorizada com parecer do Codex (gpt-5.6-sol, reasoning high) e aprovada pelo founder ("quero fazer tudo"). Specs de design que este programa retoma: [2026-05-28-whatsapp-ia-orcamento-design.md](../superpowers/specs/2026-05-28-whatsapp-ia-orcamento-design.md) (v1, PR1 inbox mergeado #479) e [2026-05-28-whatsapp-pr2-rota-disparo-design.md](../superpowers/specs/2026-05-28-whatsapp-pr2-rota-disparo-design.md) (PR2a lista entregue; PR2b/c pendentes).

## O benchmark em 3 fatos

1. **Fundação transacional primeiro:** a conta da Lu no WhatsApp fez SÓ acompanhamento de pedido de 2018 a 2024 (15M de opt-ins) antes de virar canal de venda. A confiança/opt-in veio de mensagem ÚTIL, não de marketing.
2. **AI commerce (nov/2025):** jornada completa in-chat (busca por texto/áudio/foto → recomendação → carrinho → Pix/cartão → rastreio proativo → NPS). R$ 100M em 8 meses, 7,7M usuários, conversão 3×, NPS 84,5, ~20% recompra no canal, 75% dos pagamentos via Pix copia-e-cola.
3. **Arquitetura:** orquestrador multi-agente com modelo-por-tarefa (custo/latência), carrosséis + WhatsApp Flows, identidade CPF/e-mail, rollout gated (300k→1M→30M).

Fontes: [Exame](https://exame.com/inteligencia-artificial/lu-do-magalu-ganha-cerebro-com-ia-e-vira-vendedora-dentro-do-whatsapp/) · [case Meta](https://whatsappbusiness.com/resources/success-stories/magalu/) · [TI Inside 07/2026](https://tiinside.com.br/07/07/2026/magalu-vende-mais-de-r-100-milhoes-por-whatsapp/) · [Mundo do Marketing](https://mundodomarketing.com.br/com-ia-magalu-permite-compra-total-pelo-whatsapp-sem-sair-da-conversa).

## Parecer do Codex (síntese fiel; cru preservado na sessão de 2026-07-12)

- Tese: *"a prioridade não é copiar a Lu; é fechar o ciclo rota → proposta → resposta → pedido no Omie"*. Aposta central: **HSM → fila+métricas → proposta 1-toque → disparo por rota** — provar que a proposta converte com humano escolhendo enviar ANTES de automatizar o gatilho.
- Onde a analogia B2C quebra no nosso B2B de rota: reposição lidera (não descoberta); preço é contextual (CNPJ/volume/prazo — sempre Omie, nunca IA); Pix in-chat NÃO é o checkout nosso (boleto/prazo é parte do valor) → **cortado**; rastreio honesto por estados de rota (sem ETA falso); o canal AUMENTA as vendedoras (não substitui); identidade = contato+cliente+CNPJ+carteira (telefone é compartilhado); **não copiar o orquestrador multi-agente agora** (máquina de estados + ferramentas determinísticas + 1 modelo bastam); copiar o PRINCÍPIO do rollout gated (1 rota × 1 vendedora × 1 CNPJ), não os números.
- Métricas do canal são **critério de aceite desde o 1º PR**, não projeto de dashboard.

## O programa (espinha aprovada 2026-07-12)

- ✅ **PR-1 — Núcleo HSM** (#1316): catálogo `whatsapp_templates` + log idempotente `whatsapp_template_sends` (dedupe-first, opt-out enforced) + edge `whatsapp-send-template` + statuses de entrega no `whatsapp-inbound`. Prova PG17 (dedupe/CHECKs/RLS/falsificação).
- ✅ **PR-2 — Fila "respondeu→topo"** (#1318): pendentes no Meu Dia via RPC sem cap com `last_outbound_at` real (mata o falso-negativo documentado em `useWhatsappPendentes`).
- ✅ **PR-3 — Funil do canal** (#1320): elo explícito `sales_orders.whatsapp_conversation_id` + RPC `get_whatsapp_funil` + seção em /whatsapp/sla. Atribuição conservadora (sem elo não conta).
- ✅ **PR-4 — Proposta 1-toque** (#1332, mergeado 2026-08-06 · `250754cd`): enviar a cesta de `/rota/propostas` via template com recotação Omie no envio (RPC `get_whatsapp_proposta_cotacao`: praticado▸tabela▸NULL); linha sem preço/estoque/unidade/prazo trava a proposta INTEIRA (ausente≠zero); envio grava orçamento com o elo do funil. Spec: `docs/superpowers/specs/2026-07-13-whatsapp-pr4-proposta-1-toque-design.md`. 🟥 prove-sql (2 falsificações) + Codex adversarial. ⚠️ **Ficou 3 semanas parado em conflito** (não-draft + `CONFLICTING` = o auto-merge nunca dispara) e o merge da `main` expôs 2 gates estruturais criados DEPOIS dele — um deles achado real de money-path: a leitura do dono da conversa descartava o `error`, e `donoConversa=null` apaga a trava `conversa_de_outro_cliente` (proposta com preços sairia no fio de outro cliente). Detalhe em [prs-parados-2026-08-06.md](prs-parados-2026-08-06.md). **Deploy pendente:** migration `20260713050000_whatsapp_proposta_cotacao_v2.sql` no SQL Editor (só a v2 — `CREATE OR REPLACE` da mesma assinatura da v1, e traz o `ALTER TABLE sales_orders` + índice de dedupe) + Publish.
- 🔄 **PR-5 — Status transacional v0 (utility)** (PR aberto 2026-12-11, dormente): aviso `colacor_status_pedido` quando o pedido **entra em `faturado`** (único estado com fonte determinística; "confirmado", "rota de amanhã" e "entregue" ficaram FORA — motivo em [§PR-5](#pr-5--status-transacional-v0-detalhe)). Ledger `whatsapp_status_pedido_eventos` por `(account, omie_pedido_id, estado)` alimentado por trigger em `sales_orders`; edge `whatsapp-status-pedido` (cron 07:00–19:50 BRT) que reusa `whatsapp-send-template`; consentimento EXPLÍCITO em `whatsapp_consentimentos` (sem ele, zero envio). 🟥 prove-sql `db/test-whatsapp-status-pedido.sh` (36 asserts, 7 sabotagens) + Codex consult.
- 🚧 **PR-6 — Motor de disparo por rota** (2026-12-11; DRAFT, nasce DORMENTE): edge `whatsapp-disparo-rota` (cron 09h/12h BRT) monta a fila da rota de amanhã POR CARTEIRA com o mesmo código da tela (`fila-rota.ts` extraído do `useRouteContactList`; núcleo puro espelhado em `_shared/wa-*.ts`, vigiado por `whatsapp-nucleo.parity.test.ts`) e envia pelo caminho do 1-toque (cotação → travas → `whatsapp-send-template`, mesma `dedupe_key` e `origem`). O **banco é o portão**: `whatsapp_disparo_rota_reservar` exige chave ligada, template ativo, piloto, opt-in REGISTRADO e dono inequívoco do telefone, elegibilidade revalidada (compra no universo canônico, cadência), folga no tier Meta por telefone canônico e no teto do dia. Dormente = simula e grava o porquê no ledger `whatsapp_disparo_rota_log`. 🟥 prove-sql `db/test-whatsapp-disparo-rota.sh` (69 asserts, 23 sabotagens vermelhas). Codex 2 rodadas, ambas **NÃO APROVAR**: a 2ª fechou proposta/datas/cron/ACL e boa parte do portão; os P0 restantes exigem integrar o motor à `whatsapp-send-template`/`whatsapp_template_reservar` (compartilhadas com o PR-5) e corrigir o `whatsapp-inbound` (evento de sistema grava `opt_in`) — por isso DRAFT. Spec: `docs/superpowers/specs/2026-12-11-whatsapp-pr6-motor-disparo-rota-design.md`. Pendências e como ligar: corpo do PR.
- ⏳ **Épicos:** E1 áudio→rascunho na inbox (transcrição; nunca executa pedido) · E2 pedido conversacional (intenção→cesta→cotação Omie→confirmação→revisão humana→pedido idempotente; knowledge-base e Flows DENTRO; autonomia por níveis) · E3 2ª via de boleto (condicional a documento/status determinísticos no Omie).
- ⏸️ **Cortado do horizonte:** Pix in-chat; orquestrador multi-agente; loja conversacional aberta.

## PR-5 — status transacional v0 (detalhe)

**Medido em prod (psql-ro, 2026-12-11).** `sales_orders.status`: faturado 21.404 · cancelado 11.342 · importado 93 · enviado 23 · separacao 12 — **não existe** `confirmado` nem `entregue`. ~385 faturados/30d (147 clientes, ~13/dia), 100% com nome, telefone em `profiles` e nº Omie. `whatsapp_conversations` = 0 linhas.

**Por que só `faturado` no v0** (precisão > recall, sem fabricar marco):
- **confirmado** — `importado` (etapa 10/desconhecida) inclui proposta, e não há histórico de status para saber quantos pedidos passam por ele antes de faturar (30d: 389 faturados, 39 ainda importados, 7 em separação) — avisar "confirmado" de algo que pode ser só proposta seria fabricar. `separacao` (etapa 50) só sustentaria "em separação".
- **sai na rota de amanhã** — não existe romaneio/carga: `route_schedule` é calendário cidade×dia-da-semana e não amarra pedido a caminhão. Inferir pela cidade do cliente = ETA inventado por pedido.
- **entregue** — não há sinal de entrega (canhoto/comprovante) no banco; `omie_payload` é quase sempre NULL, então nem a etapa 70 ("Entrega") é distinguível da 60.
- Texto do `{{3}}`: **"foi faturado"** — sem prometer NF, prazo ou entrega (parecer Codex: a frase "a nota fiscal já foi emitida" exigiria evidência fiscal vinculada).

**Desenho (após Codex consult, gpt-6.2-astra high, 47s/48k tokens).**
- `updated_at` NÃO detecta transição (377 de 378 faturados "atualizados" num dia eram só reconciliação) → **trigger** AFTER INSERT / UPDATE OF status com `OLD.status IS DISTINCT FROM NEW.status` no `WHEN` (reconciliação que regrava o mesmo status nem enfileira a função). Falha do INSERT do evento vira WARNING com SQLSTATE: perder um aviso > derrubar o sync.
- **Identidade = `(account, omie_pedido_id, estado)`**, não o uuid: há gêmeos push/pull (pares não-excluídos em prod) que dariam 2 avisos. Sem FK — a memória do disparo sobrevive à exclusão.
- **Corte de ativação** (`config.liberado_em`): a 1ª execução com os 3 gates verdes corta em `now()`; o acumulado dormente expira (`antes_da_liberacao`), nunca sai. Gate vermelho desfaz o corte.
- **Consentimento explícito**: o `opt_in_status='opt_in'` da inbox NÃO prova autorização (qualquer "oi" promove `unknown→opt_in`, `whatsapp-inbound`). Política Meta exige opt-in para business-initiated, mesmo utility. Tabela `whatsapp_consentimentos` (cliente × finalidade, telefone, evidência, aceito_em, revogado_em); o destino é o telefone CONSENTIDO, não o do `profiles`. Hoje: zero consentimentos ⇒ zero envio (correto).
- **Reivindicação atômica** (config `FOR UPDATE` como mutex + `SKIP LOCKED` + token, retomada após 10 min). Desfecho só com o token; `409 duplicate` vira `duplicata` (terminal, NÃO conta como enviado); incerto vira `falhou` sem reenvio; teto/template inativo liberam. Retomar após queda é seguro porque a reserva do `whatsapp-send-template` pela `dedupeKey` garante no máximo 1 POST.
- Guardas extras: carência 15 min (cancelamento/NF revertida), janela 24h, pedido com mais de 7 dias (data de SP) é tratado como backfill; status somando os gêmeos (`divergente`/`excluido` → não avisa).

**Para ligar (founder, nesta ordem):** (1) Meta aprova `colacor_status_pedido` → `UPDATE whatsapp_templates SET ativo=true`; (2) secrets `D360_BASE_URL`/`D360_API_KEY`; (3) registrar consentimentos (até haver tela: `INSERT` por master); (4) `UPDATE whatsapp_status_pedido_config SET ativo=true WHERE id`. Sensor de volume desde o dia 1: `SELECT desfecho, desfecho_motivo, count(*) FROM whatsapp_status_pedido_eventos GROUP BY 1,2`.

**Follow-ups (fora do v0):** tela de captura de consentimento (cadastro/balcão); estado "em separação" se o founder quiser; "entregue" quando houver sinal de entrega; "rota de amanhã" só com romaneio por pedido.

## Ações externas do founder (fora do código)

> Passo a passo (número fixo (37) 3222-1035 em modo Coexistência, templates, ligar e o erro #2655094 de WABA fantasma): `docs/runbooks/360dialog-coexistence-onboarding.md`. Estado em 2026-12-11: templates com `ativo = false` e 0 envios em produção, à espera só do número.

1. **Submeter os 2 templates na 360dialog** para aprovação da Meta (textos de referência no seed da migration `20260713010000_whatsapp_templates_hsm.sql`; wording ajustável — brand-voice é do founder). Categoria: `colacor_proposta_recompra` = marketing (~R$0,33/msg); `colacor_status_pedido` = utility.
2. Após aprovado, **ativar**: `UPDATE public.whatsapp_templates SET ativo = true WHERE nome = '<nome>';` (SQL Editor).
3. Deploys manuais do PR-1: migration no SQL Editor + 2 edges pelo chat do Lovable (checklist no corpo do PR).

## Regra de execução

1 entrega = 1 sessão (handoff entre PRs via `/handoff-sessao`). Todo PR que toca preço/pedido (PR-4, PR-6, E2) exige `prove-sql-money-path` + passe adversarial do Codex — não é opcional no money-path.
