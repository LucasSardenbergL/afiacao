# Recibo por conta: B11 do 2.2 (a conta mostrada como "pendente" não escapa pela janela de 24h)

> O recibo está **ligado** em produção e **sem uso** (0 linhas em `pedido_rascunho`/`pedido_recibo_conta`/
> `pedido_recibo_ciencia`, lidas por `psql-ro` em 2026-12-09).
> Entregáveis:
> - migration `20261210120000_recibo_b11_pendente_mostrado.sql`;
> - front `orderSubmission/recibo/{rpc,fluxo}.ts` (+ tipo da RPC em `integrations/supabase/types.ts`);
> - provas `db/test-recibo-b11.sh` e o assert A3 em `db/test-recibo-b10.sh`.
>
> Sem edge.

## O que fecha

| Achado (revisão do B10) | Fecho |
|---|---|
| **P2-1** Fora da janela de 24h, o 2º PV silencioso volta. A tela mostra "pendente", a edge confirma segundos depois (rascunho encerrado em T0), o vendedor refaz com envelope novo depois de T0+24h (sexta → segunda): sai o 2º PV sem aviso, em qualquer bundle, porque a conta pendente nunca grava visto. | **Marca positiva:** a RPC nova `recibo_pendente_mostrado` grava `pedido_recibo_ciencia.pendente_em` (a marca do achado 2 do B9, que o `B9_ANTERIOR` já trata **sem janela** até a ciência). O front a grava, com `await` e antes de devolver o resultado, em toda conta PV que a tela mostra sem desfecho final: "pendente ERP", erro específico da edge com o documento criado ("conferir no Omie") e a recusa com a tentativa anterior no Omie. **Janela:** o fallback do não visto passa de 24h a 7 dias (`B11_JANELA`). |
| **P2-1b** A ciência do `ja_enviado_diverge` era só o toast fixo, sem `pendente_em`, e caía na mesma janela. | A recusa com `anterior` ≠ `ausente` grava a marca da tentativa viva da conta (ou do `reciboId` da recusa, se a releitura falhou). |
| **P3-1** (PLAUSÍVEL) O visto era gravado por `setTimeout` de 2s sem olhar `document.visibilityState`: com a aba em 2º plano, gravava sem o vendedor ver. | `gravarVistosDepoisDeMostrar` só conta o tempo com a aba **visível**: em 2º plano o relógio para e recomeça do zero na volta, e sem página (fora do navegador) não grava. O ouvinte de `visibilitychange` sai depois de gravar. |
| **P3-2** Faltava o assert do multi-conta "uma conta vista, outra não" em rascunho encerrado, só pelo ramo `visto_em IS NULL`. | A3 em `db/test-recibo-b10.sh` (sabotagem `nao_visto_cego` agora exige V1, V7 e A3) e M1/M2 em `db/test-recibo-b11.sh`. |

## Decisões

- **Reusar `pendente_em`, não criar marca própria.** O `B9_ANTERIOR` já a lê sem janela e a ciência (o 2º clique) já a tira; nenhuma regra nova no `abrir`. A auditoria distingue a origem pelo vendedor e pela hora, e o comentário da coluna registra as duas fontes.
- **A RPC marca toda tentativa PV, exceto a `sem_efeito`** (provada sem documento). A `aberta` entra (revisão Fable, P2-2): a edge pode seguir e confirmar depois que o vendedor desistiu, e enquanto aberta a marca é inofensiva, porque o `abrir` só olha confirmada/divergente. A OS não entra, como no B8/B9/B10. Fora disso devolve `false` sem gravar. Só o vendedor dono (`cap_pedido_escrever` + `auth.uid()`), idempotente (a 2ª não reescreve a hora), sob o advisory do vendedor+titular. `REVOKE` de PUBLIC, anon e `sandbox_exec*`.
- **A marca é gravada ANTES de a tela mostrar, o visto DEPOIS.** Marca a mais custa um clique; marca perdida custava o 2º PV. O visto é o oposto (visto a mais é que abre a porta), por isso espera a aba visível.
- **Janela de 7 dias.** Com a marca, a janela só cobre o visto que falhou (aba fechada nos 2s, aba que nunca voltou a ficar visível, rede). O bundle B10 está publicado; quem sente a janela maior é o bundle B9 ou anterior, que não grava visto (para 1x por pedido seguinte ao mesmo cliente na semana e segue pela ciência). Sem uso real, o custo hoje é zero.
- **Fica como está (residual, 1 clique a mais):** a marca não sai com um visto posterior da mesma tentativa (N1 do B10: o visto não tira o `pendente_em`). Se a tela mostrou "pendente" e o mesmo envelope depois mostrou o sucesso, o próximo envelope novo ainda para uma vez. Nunca é 2º PV.

## Provas

- `db/test-recibo-b11.sh`: setup do B10 (B1a→B6 reais), o B8, o B9 e o **B10 reais** por cima e o B11 sabotável. B0 confere o md5 da base contra a prod (lido por `psql-ro` em 2026-12-09): `abrir` `41c389b8…`, `recibo_visto` `74878b62…`, `ciente_do_anterior` `c8da7507…`. **28 asserts:** R1 (antes do B11: pendente → confirmada → 25h → `criado`, o 2º PV), B0–B7 (migration, pré-voo, postcondição, ACL), P1–P8 (marca: 8 dias depois ainda para; ciência; idempotente; dono; anon/ausente/NULL/sem papel; `sem_efeito` e OS não marcam; marca com a tentativa ainda aberta vale; marca depois da confirmação; despachada segue no `B8_PENDENTE`; outro vendedor), J1–J4 (janela 25h/6d23h/7d1h + visto), M1–M2 (multi-conta). `--falsificar` em `LC_ALL=C` e `HARNESS_LOCALE=pt_BR.UTF-8`, controle verde na mesma invocação, 13 sabotagens vermelhas no assert declarado.
- Front: vitest `envio-por-recibo.test.ts`, bloco B11 (marca no "pendente ERP", no erro específico com documento e na recusa com anterior no Omie; nada no sucesso, na OS e na recusa com ausência provada; falha da marca não muda o envio; o pedido seguinte para pela marca fora da janela; visto só com a aba visível, relógio zerado ao sair, sem página não grava). Sabotagem uma camada por vez com controle verde: **11/11** vermelhas no teste declarado (`side-session-notes/…/2.2-B11-falsificar-front.sh`).

## Revisão adversarial (Caminho B: Fable; cota do Codex só reabre em 10/12 07:40)

Veredito: **pode deployar**, sem P1. O corpo do `abrir` difere do B10 só no comentário e na janela. O pré-voo foi conferido contra a prod (md5 `41c389b8…`, 0 linhas). O ACL foi conferido na prod.

- **P2-2 (corrigido):** a marca de uma tentativa ainda `aberta` devolvia `false`, e ninguém repetia. Se o vendedor desistia antes de a edge registrar o despacho e a edge seguia, a marca nunca existia. Agora a `aberta` é marcada (P5c e sabotagem `pendente_recusa_aberta`).
- **P2-1 (residual, decisão do founder):** a marca é um tiro único e pode falhar junto com a causa do "pendente". Exemplos: a rede cai durante o envio e também na RPC da marca; a aba fecha no meio do envio. Sem marca e sem visto, só a janela de 7 dias segura. É o residual do B10, que antes era de 24h. A correção de raiz é server-side: (a) tirar a janela do não visto, de modo que todo PV terminal sem visto pare o próximo envelope uma vez, o que custa 1 clique a mais em todo pedido cujo sucesso a tela não confirmou; ou (b) o servidor marca no despacho e o visto limpa a marca.
- **P3 (ficam):**
  - a divergente degradada no front (valor ilegível) entra nos vistos (pré-existente do B10);
  - na recusa sem releitura e sem `reciboId`, não há o que marcar (em geral o rascunho ainda está aberto e segura);
  - `visibilityState` não prova que o resumo está na tela;
  - o ouvinte fica preso se a aba nunca volta (vazamento pequeno por envio);
  - o visto não limpa o `pendente_em` (1 clique a mais, nunca PV).


## Desfecho (2026-12-09)

- **PR #4576** mergeado (squash `35ef3f3f`). Revisão: Fable adversarial (Caminho B), veredito "pode deployar"; o P2-2 foi corrigido no PR. O P2-1 fica como residual: o founder escolheu deployar como está.
- **Migration (OK do founder):** `db:aplicar --ensaio` na prod passou, com rollback. Depois `db:aplicar` gerou o recibo **#1857** (sha256 `a2661c80…`). 2ª testemunha via psql-ro:
  - `abrir` com `B11_JANELA`, prazo de 7 dias e sem o de 24h;
  - `recibo_pendente_mostrado` SECURITY DEFINER, executável por `authenticated` e fechada a `anon`/`sandbox_exec*`.
- **Publish (OK do founder):** feito pelo vigia do Mac. `lovable-publish.sh --esperar 35ef3f3f --ate-o-ar` → `NO_AR=35ef3f3f`, e o carimbo servido é `__BUILD_SHA__="35ef3f3f"`. Isso é disponibilidade, não adoção: o SW só troca quando o vendedor clica.
- `pendencias:deploy` rc=0. Sem edge.
