# Recebimento 1.5-B — edge defensiva (PR B do piloto de escrita OB)

**Data:** 2026-12-19 · **Edge:** `omie-nfe-recebimento` `v2.2-edge-defensiva` · **Sem migration · sem Publish.**
**Contexto:** 2º dos 4 PRs antes de ligar a escrita no Omie para o armazém OB (A = 1.3 + P0.1 no ar; C = status durável + intenção com época + REDUNDANT coordenado no banco; D = `ARMAZENS_COM_ESCRITA=['OB']`, em DRAFT).

## O que a edge passa a garantir

- **Desfecho de escrita em 3 vias** (`classificarRespostaEscrita`): sucesso só com `cCodStatus = "0"` **e** o `nIdReceb` enviado ecoado; `codigo_status` sozinho nunca é sucesso; sinais contraditórios, corpo 2xx ilegível ou sem `cCodStatus` = **indeterminada** (efeito possível, nunca reenvio cego).
- **Transporte em 1 tentativa para todo método:** o retry apagava a ambiguidade da escrita e, na leitura, caía sempre em REDUNDANT (trava do Omie por método+conta).
- **Rejeição "benigna" não é sucesso** ("já está na etapa"/"já concluído"): vai ao ledger como `sucesso:false` + `{benigno:true}`, nenhuma flag liga; a revalidação por consulta decide.
- **Portão único antes de TODA escrita** (dentro do passo): antes da intenção, nada depois de 105s desde a entrada nem com a consulta decisora ≥ 46s; entre a intenção gravada e o envio, consulta ≥ 61s ou deadline com sobra < 20s → `{nao_enviado:true}`. Antes do 1º SET, consulta velha → espera a trégua e reconsulta `{cChaveNfe}` (identidade, estado aberto, etapa legível e estrita, itens).
- **"Não enviado" é explícito:** o transporte só lança exceção comum numa escrita quando recusa por falta de tempo ANTES do fetch → `nao_enviado`. Um Concluir comprovadamente não enviado (par intenção→não enviado) não conta como pedido; como o banco só aceita UMA intenção de Concluir por NF (`uq_nfe_concluir_intencao`), a saída até o PR C é a manual segura (receber no Omie + "Já recebida no Omie?").
- **Conversão revalidada** pelo decisor canônico (`recebimento_resolver_conversao`) cedo, logo antes do 1º SET e logo antes do Concluir (sempre depois das esperas), em lotes concorrentes de 8; adaptador estrito (uuid ou `null` explícito, inteiro ou `null`, senão lança).
- **Contradição de códigos** (`cCodStatus` × `codigo_status`) prevalece sobre faultstring e "benigno" na escrita (indeterminada) e reprova a leitura.
- **Prazo desde a entrada da requisição:** deadline absoluto `entrada + 140s` em toda chamada ao Omie; nenhuma intenção nova depois de 105s.
- **Frescor mede do INÍCIO da consulta** (a idade da informação); a trégua do Omie mede do fim. A reconsulta antes do SET roda depois da revalidação de conversão, sempre que a consulta envelheceu.
- **Teto de 40 produtos distintos por NF** para a escrita pelo app (prod: máximo 31 em 180 dias no OB); acima, recusa antes de qualquer consulta ou escrita.
- **Só re-checa o que uma escrita do app pode ter invalidado:** numa chamada sem escrita enviada (retomada), a consulta e o cadastro frescos da própria chamada valem para o Concluir — sem a 2ª trégua que travava o Reprocessar. Etapa 40 comprovada por consulta não reenvia o SET. Na reconsulta antes do SET, o cadastro envelhecido também é reconsultado (só os produtos velhos — um recém-consultado cairia na trava).
- **Evidência de "já recebida" prevalece:** toda consulta com identidade validada que vê cRecebido=S grava `omie_recebida_vista`; essa linha, `reconciliado` ou o status `efetivado` provam que o Omie mostrou a NF recebida; uma leitura posterior aberta não orienta receber de novo nem sobrescreve status/motivo. NF efetivada nunca regride para parcial.
- **Concluir aceito ≠ efetivado:** sai `efetivacao_parcial` + `aguardando_confirmacao:true` ("use Reprocessar em 1 minuto"); com a conclusão já pedida e o Omie ainda sem recebida (aberta, etapa 80 sem recebido, ou desconhecido), nenhuma ação orienta receber manualmente no Omie (2ª entrada de estoque) — `reconciliar` troca só o motivo, `efetivar` para em parcial.

## Provas

- Deno 142 testes (fake com trava simulada por método+conta, unicidade da intenção de Concluir, trânsito da consulta e relógio controlado).
- Falsificação: **64 sabotagens**, uma camada por vez, todas vermelhas com controle verde na mesma invocação. Duas camadas saíram VERDES na 1ª passada e eram redundantes: uma foi removida, a outra ganhou o teste do caso em que é a única defesa. A espera antes da revalidação ficou INALCANÇÁVEL com o corte de 90s (só seria necessária a ≥122s) — mantida como defesa (sem ela, REDUNDANT renovaria a trava), sem sabotagem.
- `test:edges` 4383 · `edges:typecheck` · `edges:sintaxe` · `sonda:bump` · `sonda:fingerprint` · 22 vitest que leem a edge.
- Codex: 1ª rodada REPROVADA (2 P0, 6 P1, 3 P2); 2ª REPROVADA (P0 novo — a reordenação do Concluir deixava a revalidação envelhecer — e 5 resíduos) → portão único; 3ª REPROVADA (P0: frescor medido do fim da consulta; 4 P1, 2 delas regressões das próprias correções) → corrigidas; 4ª REPROVADA (P0: a recebida vista na revalidação não virava evidência; 5 P1, 2 regressões) → princípio "só re-checar o que uma escrita invalidou"; 5ª rodada registrada no PR.
- **Lição:** corrigir frescor ponto a ponto (1º SET, Concluir) deixou buracos a cada reordenação; o que fechou foi pôr a regra **dentro do passo de escrita**, valendo para todas.

## Pendências conhecidas (fora deste PR)

- **Granularidade da trava de `ConsultarProduto` NÃO medida.** Segurança vale nas duas hipóteses (REDUNDANT no meio = throttle, zero escritas — testado sob a conservadora), mas se for por método+conta uma NF com ≥2 produtos nunca chega a escrever. **Medir por LEITURA antes do PR D.**
- Validar a conversão **na mesma transação** da intenção (o conjunto de itens inteiro) exige RPC nova → PR C.
- **2º pedido de Concluir** depois de um "não enviado" exige intenção com época → PR C (hoje: saída manual segura).
- Status durável `aguardando_confirmacao` + cron de confirmação → PR C.
