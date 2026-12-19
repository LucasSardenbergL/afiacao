# Recebimento 1.5-B — edge defensiva (PR B do piloto de escrita OB)

**Data:** 2026-12-19 · **Edge:** `omie-nfe-recebimento` `v2.2-edge-defensiva` · **Sem migration · sem Publish.**
**Contexto:** 2º dos 4 PRs antes de ligar a escrita no Omie para o armazém OB (A = 1.3 + P0.1 no ar; C = status durável + intenção com época + REDUNDANT coordenado no banco; D = `ARMAZENS_COM_ESCRITA=['OB']`, em DRAFT).

## O que a edge passa a garantir

- **Desfecho de escrita em 3 vias** (`classificarRespostaEscrita`): sucesso só com `cCodStatus = "0"` **e** o `nIdReceb` enviado ecoado; `codigo_status` sozinho nunca é sucesso; sinais contraditórios, corpo 2xx ilegível ou sem `cCodStatus` = **indeterminada** (efeito possível, nunca reenvio cego).
- **Transporte em 1 tentativa para todo método:** o retry apagava a ambiguidade da escrita e, na leitura, caía sempre em REDUNDANT (trava do Omie por método+conta).
- **Rejeição "benigna" não é sucesso** ("já está na etapa"/"já concluído"): vai ao ledger como `sucesso:false` + `{benigno:true}`, nenhuma flag liga; a revalidação por consulta decide.
- **Frescor:** a consulta que decide o 1º SET precisa ter < 61s **no instante do envio** (folga de 15s + checagem entre a intenção gravada e o envio → `{nao_enviado:true}`); senão espera a trégua e reconsulta `{cChaveNfe}`, confrontando identidade, estado aberto, etapa (legível nas duas leituras) e itens.
- **Conversão revalidada** pelo decisor canônico (`recebimento_resolver_conversao`) imediatamente antes da intenção do Concluir, depois de todas as esperas; adaptador estrito (uuid ou `null` explícito, inteiro ou `null`, senão lança).
- **Prazo desde a entrada da requisição:** deadline absoluto `entrada + 140s` em toda chamada ao Omie; nenhuma intenção nova depois de 105s.
- **Concluir aceito ≠ efetivado:** sai `efetivacao_parcial` + `aguardando_confirmacao:true` ("use Reprocessar em 1 minuto"); `reconciliar` com Concluir no ledger e o Omie ainda aberto **não** orienta receber manualmente no Omie (2ª entrada de estoque).

## Provas

- Deno 112 testes (fake com trava simulada por método+conta e relógio controlado).
- Falsificação: **35 sabotagens**, uma camada por vez, todas vermelhas com controle verde na mesma invocação.
- `test:edges` 4353 · `edges:typecheck` · `edges:sintaxe` · `sonda:bump` · `sonda:fingerprint` · 22 vitest que leem a edge.
- Codex: 1ª rodada REPROVADA (2 P0, 6 P1, 3 P2) → todos corrigidos com teste de regressão; re-verificação registrada no PR.

## Pendências conhecidas (fora deste PR)

- **Granularidade da trava de `ConsultarProduto` NÃO medida.** Segurança vale nas duas hipóteses (REDUNDANT no meio = throttle, zero escritas — testado sob a conservadora), mas se for por método+conta uma NF com ≥2 produtos nunca chega a escrever. **Medir por LEITURA antes do PR D.**
- Validar a conversão **na mesma transação** da intenção exige RPC nova → PR C (que já tem migration).
- Status durável `aguardando_confirmacao` + cron de confirmação → PR C.
