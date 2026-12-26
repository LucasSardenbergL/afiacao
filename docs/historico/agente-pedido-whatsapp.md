# Agente de pedido por WhatsApp — diário de entregas

Programa: `docs/superpowers/specs/2026-12-24-agente-pedido-venda-whatsapp-design.md` (spec v6) e
`docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md` (plano das fases F0 e F1). Uma entrada por
fatia, na ordem em que foram entregues.

## F0.1 — o expurgo passa a apagar o bruto do webhook pela data de recebimento (2026-12-25)

**O que mudou.** `private.expurgar_conteudo_conversas` apagava `whatsapp_webhook_events` só quando a marca de
processamento estava preenchida, e nenhum escritor a preenche para o WhatsApp (a edge `whatsapp-inbound` só
insere o payload). Agora o corte é `received_at < corte`, e mais nada mudou na função.
Migration `20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql`; prova `db/test-expurgo-bruto-whatsapp.sh`
(20 asserts, cadastrada em `db/nucleo-ci.d/`).

**Evidência do defeito.** Produção, 2026-12-25 20:51 UTC, por `psql-ro`: 1 linha no bruto, recebida em
2026-05-30, sem marca, que o cron diário `lgpd-expurgo-conversas-diario` (04:40) nunca apagou. A prova
reproduz: contra o corpo anterior sobram `a,c,d` (a linha de 100 dias sem marca fica).

**Leitores do bruto conferidos** (`git grep` na main e `pg_proc.prosrc` em produção):

| Leitor | Lê linha com mais de 90 dias? |
|---|---|
| `private.expurgar_conteudo_conversas` | é o próprio expurgo |
| `public.whatsapp_inbound_reconciliar` | não mais: conta o bruto na janela fixa da troca de edge, e a reconciliação já foi marcada (`inbound_reconciliado_em` = 2026-12-21). Reexecutá-la mais de 90 dias depois da troca subcontaria `trafego_na_troca`, mas não há motivo para reexecutar |
| `whatsapp_inbound_itens(payload)` | função pura sobre o payload que recebe; não varre a tabela |
| gatilho `trg_whatsapp_webhook_events_paradas` | só no INSERT |
| `whatsapp_inbound_paradas.evento_id` | uuid solto, sem chave estrangeira (0 FKs de ou para o bruto em `pg_constraint` de produção, que é a evidência; o assert `E2` roda sobre um stub sem FK e só documenta a expectativa, não pegaria uma FK criada depois) |

Nenhuma tela, edge de leitura ou view consulta a tabela.

**Limite conhecido, não resolvido aqui: retenção legal não alcança o bruto.** A tabela tem só `id`, `payload`,
`received_at` e a marca; não há ligação com a conversa, e o expurgo nunca consultou `legal_hold` para ela. O
conteúdo de uma conversa em retenção legal continua preservado em `whatsapp_messages` (assert `E4`), mas a
cópia crua do payload sai em 90 dias. Fazer o bruto respeitar a retenção exigiria derivar o telefone do payload
e casar com `whatsapp_conversations.phone_key` pelas variantes, dentro da rotina diária. Em 2026-12-25 havia 0
conversas em retenção legal. Quem recriar a função na F1.1 decide se isso entra.

Na prática o efeito muda, não só o código: como ninguém marcava o processamento, o bruto nunca saía, e a cópia
crua de uma conversa em retenção legal ficava preservada por acidente. Agora sai em 90 dias. Para mensagem que a
edge recusa como ilegível (o caminho 422), o bruto é a única cópia.

**Achado vizinho, fora desta fatia.** `whatsapp_inbound_paradas` guarda o telefone (`chave`) e a `ocorrencia` de
quem mandou parar e não entra em nenhum expurgo. Não foi medido em produção nem decidido se é retenção devida
(prova de revogação de consentimento) ou sobra; fica para a F0.5 (LGPD: operadores e base legal).

**Revisão independente.** Fable no lugar do Codex, por decisão do founder em 2026-12-25: sem P0 nem P1. Os P2
(o `E2` sem dente, apply sem exigir o marcador da PÓS) foram tratados neste PR; dois predicados da PÓS são
redundantes com o md5 e ficaram, por não abortarem migration sã.

**Lições de método (o que a prova ensinou a montar).**

- A pós-condição de conteúdo (`prosrc` sem a condição antiga) aborta o apply da migration sabotada. Por isso a
  falsificação do comportamento (`F1`) aplica o corpo sabotado **por cima** da migration já aplicada; sabotar
  o arquivo prova outra camada (`F2`, a própria pós-condição). Uma sabotagem só, no arquivo, teria provado a
  pós-condição e deixado o assert de comportamento sem teste.
- "Exatamente um assert vermelho" não fecha quando a função devolve um contador do mesmo efeito: com a condição
  antiga de volta ficam vermelhos `E1` (o que sobrou) e `E5` (o contador). A prova exige os dois vermelhos pelo
  valor certo (`B=a,c,d`, `N=1`) e os outros três verdes na mesma base.

**Próxima fatia que não depende do número fixo:** F0.3 (cota de IA para chamador de sistema).
