# Recebimento 1.5-C2b-i — coordenação da escrita no Omie (época, decisão do Concluir, retomada, trégua no banco)

**Data:** 2026-12-21 · **Edge:** `omie-nfe-recebimento` `v2.5-coordenacao-epoca-decisao-tregua` · **Migration manual PENDENTE** (`db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql`) · Publish só pela tela (aviso sem corte).
**Contexto:** 5º PR antes de ligar a escrita no Omie para o armazém OB (A = 1.3, #4687; B = edge defensiva, #4689; C1 = leitura no primário, #4704; C2a = gate de armazém e tentativa no primário, #4710; **C2b-i = este**; C2b-ii = status durável e cron; D = `ARMAZENS_COM_ESCRITA`). `ARMAZENS_COM_ESCRITA` continua **vazia**: nada aqui escreve no Omie em produção.

## A divisão C2b-i / C2b-ii, e por quê

O C2b pedido juntava duas coisas de risco diferente: a **coordenação** de quem escreve (época, intenção com prova, decisão do Concluir, retomada exclusiva, trégua no banco) e o **status durável com cron** (`aguardando_confirmacao_*`, despacho, coleta de `net._http_response`, `resolver_confirmacao_nfe`). As rodadas 1 e 2 do Codex sobre o desenho mostraram que o cron dobrava a superfície (P1.2, P1.3, P1.6–P1.9, P2.3 são todos dele) sem que a coordenação dependesse dele. O desenho v3 recortou:

- **C2b-i (este):** época como fencing token; RPC de intenção com prova quantitativa que devolve o `intencao_id`; tabela privada de decisão `envio_autorizado | nao_enviado` com portão final; retomada exclusiva desde a 1ª intenção; premissa fiscal congelada (P0.2); RLS do ledger por armazém (P0.3); pendência e resolução imutáveis e vinculadas; trégua no banco por (conta, método, parâmetro canônico); saída manual do dono (§7).
- **C2b-ii (v2.6):** tudo o que arma confirmação ou promove por RPC. Até lá a promoção continua a da v2.4 (reconciliação com confronto integral e CAS pelo status).

A condição (2) da mãe, "nada prende sem saída", vale sem o cron: E1 (só SETs) e E2 (Concluir retomável) saem pelo Reprocessar; E3 (pedido e o Omie mostra recebida) sai pelo "Já recebida no Omie?"; E4 (pedido que o Omie nunca mostra) sai pelo encerramento do dono, que o cron do C2b-ii só repetiria.

## Sequência invertida (Caminho B, sem cota do Codex)

O Codex ficou sem cota até **26/12 18:50** (exit 75, plano `prolite`). A sessão-mãe aprovou em 21/12 a opção A: régua adversarial própria (`c2b-i-regua-caminho-b.md`: 10 provas → IDs, achados R1–R9), código, PG17 com falsificação, gates e **PR em DRAFT antes do Codex**. Ficam para **depois do APROVADO** do Codex (desenho e código): `db:aplicar` (ensaio e real), deploy, tirar do draft, merge e sonda. Se o desenho for reprovado, o código é **refeito**, não remendado. O login do Codex é do founder.

## O que muda

**Migration (pronta e provada antes deste PR):** `reservar_efetivacao_nfe` (lock E época numa instrução); claim legado também sobe a época; `incrementar_tentativa_efetivacao_nfe` com época; guarda de controle (época só sobe de 1 em 1, marca monotônica); `registrar_intencao_escrita_nfe` (posse, status, identidade, RCB21, RCB19, prova quantitativa integral, conversão sob `SHARE` lock, Concluir igual ao último Alterar, regra do pedido, status/motivo de retomada atômicos) e a antiga recusando com RCB24; `nfe_concluir_decisao` + `autorizar_envio_concluir_nfe` + `registrar_concluir_nao_enviado_nfe`; `recebimento_encerrar_retomada_nfe`; `ler_estado_efetivacao_nfe` vendo `retomada_encerrada`; trégua `omie_tregua_*`; guardas de INSERT, imutabilidade, TRUNCATE; premissa fiscal; RLS do ledger por `recebimento_pode_nfe`.

**Edge v2.5:**

- `index.ts`: a reserva é `reservar_efetivacao_nfe` e devolve a época; **todo** UPDATE e o liberar levam `.eq('efetivacao_epoca', epoca)`; incremento com época; `registrar` grava a época na coluna; repo novo: `registrarIntencao` (contrato tipado `{intencao_id, status, efetivacao_erro}`), `autorizarEnvioConcluir`, `registrarConcluirNaoEnviado`, `treguaReservar/Liberar`.
- `fluxo.ts`:
  - toda linha do ledger leva `epoca` e `detalhe.execucao/epoca` (CHECK `ck_nfe_efetivacao_prova`), num ponto só;
  - consulta coordenada: reserva no banco → espera `espera_ms` se couber no `PRAZO_ESPERA_MS` (senão throttle) → chamada → `notarSeRecebida` → liberar (falha só loga; a posse vence em 180 s). A reserva vem **depois** da leitura C1 e da orientação (Q10);
  - intenção pela RPC nova; o fluxo **adota** o status e o motivo devolvidos (R2) e passa os itens na Etapa e no Concluir (R3);
  - Concluir: intenção → portão pós-intenção (falhou → **única** prova de não envio pela RPC, que fecha a pendência; R1 zera `ctx.pendente`) → `autorizar_envio_concluir_nfe` (false/erro/resposta perdida → não envia, sem prova) → **último portão síncrono** (decisora < 61 s, deadline ≥ 20 s), sem `await` até o envio;
  - `naoEnviado` do transporte **depois** da autorização grava `nao_enviado_transporte` (não é prova; fica pedido) — o banco recusaria a prova (RCB20, DEC-1);
  - retomada exclusiva desde a 1ª intenção: sem `aberta_no_omie` nem "receba no Omie"; a resposta sai `em_retomada: true` com a orientação em `erro` e o bruto em `causa`; o motivo persistido só da família de retomada; escrita desligada em retomada → `MSG_RETOMADA_SUSPENSA` (R8);
  - retomada do Concluir (todas as intenções com a sua prova) numa época nova, **sem SET**; o ramo `MSG_CONCLUIR_NAO_ENVIADO` (que mandava receber no Omie) saiu e o texto entrou para a lista de motivos obsoletos;
  - reconciliação confronta com a intenção de Concluir mais recente (sem Concluir, o último Alterar);
  - retomada encerrada: `efetivar` recusa antes de ler itens; `reconciliar` volta a `aberta_no_omie`.
- `regras.ts`: `concluirFoiPedido`/`concluirRetomavel` pareiam por `detalhe.intencao_id === id` (a v2.4 contava N intenções contra N "não enviado" quaisquer).
- `historico.ts`: `retomada_encerrada` é linha do contrato.
- **Tela** (`TabelaRecebimentos.tsx` + `motivoEhAvisoReservado` em `src/lib/recebimento/lista.ts`): motivo com prefixo reservado (`concluir_recebimento:`, `alterar_recebimento:`, `alterar_etapa:`, `leitura_regressiva:`, `retomada_encerrada:`, `ler_ledger:`, com ou sem a marca de recebida) aparece **sem** `line-clamp`.

## Provas

- **PG17** `db/test-recebimento-1-5-c2b-i-coordenacao.sh`: 112/112 em `LC_ALL=C` e `pt_BR.UTF-8`; `--falsificar` 58/58 vermelhas nos dois, controle verde na mesma invocação.
- **Deno** `fluxo_test.ts` + `historico_test.ts`: 224 testes. Provas da régua: D-AUT4 (F-P01), D-AUT-PERDIDA, D-AUT-FALSE, D-TRG1, D-TRG-ESPERA, D-TRG-ERRO, D-TRG-LIBERAR (P0.1), D-RET3, matriz I(A)N(A) × {aberta 40, etapa 80, lote, escrita desligada}, D-QUEDA + D-QUEDA-2 (R1), retomada do Concluir sem SET tentado, D-CAS (R2), D-PAYLOAD (R3), época em todo UPDATE/liberar/RPC, época velha, D-REC7, retomada encerrada, D-TRG-40 (R5).
- **Falsificação Deno** `scripts/falsificar-recebimento-c2b-i-edge.sh`: 16 sabotagens, uma camada por vez, controle verde na mesma invocação, **16/16 vermelhas no teste certo** em `LC_ALL=C` e em `pt_BR.UTF-8`. Lição: a guarda `retomadaConcluir` ficava mascarada pelas flags dos SETs — o teste passou a desligar as flags para que a guarda seja a camada que segura; e um `&& false` dentro do `if` do último portão estreitava o tipo (a suíte nem rodava), daí a sabotagem por `ultimoPortao.length < 0`.
- **Tela:** teste de render (aviso sem `line-clamp`, motivo comum cortado); a sabotagem "corte incondicional" deixa o teste vermelho.

## Runbook — `recebimento_encerrar_retomada_nfe` (saída manual do E4)

**Quem executa:** o **founder**, no SQL Editor do Supabase (papel dono). Nenhum papel do app executa: a prova PG17 N4a/N4b/N4c mostra **anon, authenticated e service_role recusados com 42501**; só o dono encerra (N2).

**Quando usar:** a NF está em `efetivacao_parcial` (ou em `falha_efetivacao` depois de uma intenção) com o Concluir **pedido** (intenção sem prova de não envio: autorizado e segurado pelo último portão, resposta da autorização perdida, resposta do Omie perdida/indeterminada, ou rejeitado) e o Omie **nunca** passa a mostrar a NF recebida. Antes de encerrar, confira no Omie (Recebimento de NF-e → a NF pela chave): ela **não** está recebida, e a etapa e as quantidades são as que o app pediu. Se estiver recebida, **não encerre**: use "Já recebida no Omie?".

**Pré-condições que a RPC exige (todas recusam com a mesma SQLSTATE, RCB09; o que distingue é a mensagem — N1a–N1f, N3):** lock livre ou vencido (10 min); status `efetivacao_parcial` ou `falha_efetivacao` (N6); há intenção de escrita; a última intenção tem ≥ 30 min; nenhuma evidência de recebida (`omie_recebida_vista`, `reconciliado` ou a marca no motivo); nenhum resultado de Concluir com sucesso ou "já concluído"; ainda não encerrada; justificativa com ≥ 15 caracteres.

**SQL exato** (os dois valores são da NF e do caso: a chave de acesso de 44 dígitos e a justificativa de ≥ 15 caracteres; o autor a função resolve sozinha — `session_user`, quem executa —, então o runbook não carrega dado pessoal):

```sql
SELECT public.recebimento_encerrar_retomada_nfe(
  (SELECT id FROM public.nfe_recebimentos WHERE chave_acesso = '42261212345678000190550010000955811000955811'),
  'Conferido no Omie em 2026-12-27: NF não recebida, etapa 40, quantidades iguais às pedidas pelo app'
);
```

⚠️ A justificativa acima é só exemplo: escreva o que você viu no Omie. Se o Omie **rejeitou** o Alterar, as quantidades não estão iguais às pedidas, e encerrar pode deixar a NF sem estado terminal (P1 na §"Revisão Fable do trecho final").

**Efeito (N2b–N2d, N5, C1):** acrescenta a linha `retomada_encerrada` no ledger (`detalhe {justificativa, por}`, `por` = `session_user` quando `p_por` não é dado — registra o **papel** que executou, `postgres` no SQL Editor, não a pessoa; o dono é único) e troca o motivo para `retomada_encerrada: o app NÃO escreve mais nesta NF — confira no Omie: se não estiver recebida lá, receba no Omie e use "Já recebida no Omie?"`. **Não** muda status, flags, tentativas nem época, e não apaga evidência (o ledger anterior fica intacto). Depois: a RPC de intenção recusa (RCB21); a edge recusa `efetivar` antes de ler itens e responde `aberta_no_omie` no reconciliar; receber no Omie passa a ser a saída, e o "Já recebida no Omie?" confronta com a intenção.

**Conferir depois:** `SELECT status, efetivacao_erro FROM public.nfe_recebimentos WHERE chave_acesso = '…';` mostra o motivo acima e o status inalterado.

## Desvios do desenho (registrados para o Codex)

1. **Família RCB em vez de REC29.** O REC29 do desenho (TRUNCATE) virou **RCB04**, e os SQLSTATEs novos são da família RCB, porque REC28 e REC29 já existem na contagem do recebimento.
2. **O encerramento aceita a NF com Concluir indeterminado.** O desenho recusava "resultado de Concluir com sucesso, **indeterminado** ou benigno". A implementação recusa só sucesso e benigno: o indeterminado (resposta perdida) **é** o próprio E4, e recusá-lo deixaria a NF presa sem saída (condição 2 da mãe). O founder confere no Omie antes (runbook). Pergunta ao Codex.
3. **A trégua serializa só pelo `FOR UPDATE`.** O INSERT da linha da trégua roda apenas quando ela não existe; um `ON CONFLICT` incondicional também esperava a transação alheia e mascarava a falta da trava (a 1ª falsificação o mostrou verde).
4. **`naoEnviado` do transporte depois da autorização não vira prova.** O briefing dizia "só com `naoEnviado` do transporte, `registrar_concluir_nao_enviado_nfe`"; o banco recusa a prova depois da autorização (RCB20, DEC-1) e o desenho §2 manda gravar `nao_enviado_transporte`. A prova de não envio sai só do portão pós-intenção, antes da autorização. Pergunta ao Codex se a ordem deve mudar.

## Revisão Fable (2ª opinião no lugar do Codex, por decisão do founder em 21/12)

Dois revisores Fable independentes, só leitura: **desenho = APROVADO COM RESSALVAS** · **código = APROVADO COM RESSALVAS**. Nenhum achou intercalação que leve a dupla escrita ou dupla conclusão no Omie.

Consertado neste PR (com falsificação, 16/16 nos dois locales):
- **`parar` rebaixava a NF em retomada** para `falha_efetivacao` (Omie rejeita a escrita logo depois da 1ª intenção). O motivo mandava não receber no Omie e o encerramento do dono recusava (RCB09). Agora, em retomada, o status fica `efetivacao_parcial`.
- **A recusa do `efetivar` com retomada encerrada gravava `retomada_encerrada`**, operação que a guarda de INSERT reserva à RPC do dono (RCB05). O insert falhava calado e a recusa não ficava auditada; o teste passava porque o banco falso não espelhava a guarda. Agora grava `recusa_retomada_encerrada` (fora do `ler_estado`), e o falso espelha a guarda.

Ressalvas abertas (follow-ups, nenhuma move dinheiro):
- A tela não mostra `causa`; NF presa em retomada por causa permanente só mostra "use Reprocessar". Escalar a orientação para "acione o responsável" depois de N tentativas iguais.
- A trégua chaveia `ConsultarRecebimento` pelo parâmetro (3 formatos para a mesma NF) e não cobre o diagnóstico nem o cron `omie-nfe-reconcile`; o comentário do fluxo diz que a trava do Omie é por método e conta. Degrada para throttle.
- `omie_tregua_canonizar` exige conta `^[A-Z]{2,10}$` sem `trim` na edge (código fora do padrão vira 429 eterno em vez de erro de configuração); `liberarTregua` manda `chamou=true` mesmo sem chamada (61 s de trégua à toa); falha ao liberar custa até ~241 s.
- ~~NF rebaixada para `falha_efetivacao` sem saída~~ — **consertado também no banco** (pedido da sessão-mãe): `recebimento_encerrar_retomada_nfe` aceita `falha_efetivacao` com intenção; PG17 N6 reproduz a sequência (intenção → rebaixamento como a edge fazia, via `service_role` → encerramento) e a sabotagem `encerrar_falha_presa` reabre o bug e exige vermelho. O runbook deixou de ter placeholder (`p_por` opcional, autor = `session_user`).
- O encerramento confia só no runbook humano para o Concluir indeterminado (endurecer: exigir consulta posterior à última intenção mostrando a NF aberta).

## Follow-ups delimitados

- `incrementar_tentativa_efetivacao_nfe` de 2 argumentos fica para o `omie-nfe-reconcile` legado (soma e libera por timestamp; não escreve no Omie).
- Diagnóstico e edges irmãs não reservam a trégua (disponibilidade degradável; REDUNDANT segue throttle e alimenta `bloqueado_ate`).
- Guardas por `current_user='postgres'`: papel NOLOGIN próprio é follow-up.

## Ensaio do db:aplicar (2026-12-22, autorizado pelo founder)

- **1º ensaio (commit 347954f2b): falhou na postcondição, rc=4, ROLLBACK, nada gravado.** Erro: `POS FALHOU: claude_ro tem privilégio em tabela privada nova`. Causa: a prod tem `DEFAULT PRIVILEGES` em `public` que dão `sandbox_exec*=ar` e `claude_ro=r` a toda tabela nova (`pg_default_acl`, psql-ro). O `REVOKE` só nomeava PUBLIC/anon/authenticated/service_role, e a fixture PG17 não espelhava esse default, por isso o teste ficou verde e a prod vermelha.
- **Conserto (1cf79b2ff):**
  - A migration revoga `nfe_concluir_decisao` e `omie_tregua_parametro` de `sandbox_exec`, `sandbox_exec_fzvklzpomgnyikkfkzai` e `claude_ro`, só onde o papel existe.
  - A fixture passa a espelhar o default ACL de tabela da prod.
  - A sabotagem nova `privada_papeis_extras` desliga esse REVOKE e exige vermelho no A00.
- **Prova PG17 (1cf79b2ff):** C e pt_BR.UTF-8, os dois com exit 0: 112/112 VERDE; falsificação com 59 vermelhas / 0 falhas.
- **2º ensaio (1cf79b2ff, sha256 9b9db0ee…):** `🧪 ENSAIO ok — rodou inteiro e fez ROLLBACK. Nada foi gravado.`, rc=0.
- **claude_ro volta a LER (32750d84f, pedido da coordenação C2):** o REVOKE ALL cegaria o psql-ro do diagnóstico.
  - O `sandbox_exec*` segue sem nada; o `claude_ro` (BYPASSRLS) recebe só SELECT nas duas tabelas.
  - Nenhuma das duas guarda dado sensível: ids, decisão, época e o parâmetro do método Omie; a credencial vai fora dele.
  - A PÓS exige do `claude_ro` SELECT e nenhuma escrita.
  - O teste N7 lê como `claude_ro` as mesmas linhas que o dono vê.
  - As sabotagens `claude_ro_sem_select` e `claude_ro_escreve` dão vermelho.
  - PG17 nos dois locales: 113/113, falsificação 61/0, exit 0.
- **3º ensaio (32750d84f, sha256 517c3a6f…):** `🧪 ENSAIO ok — rodou inteiro e fez ROLLBACK. Nada foi gravado.`, rc=0.
- **APLICADA em prod (2026-12-22, ordem explícita do founder: "aplicar a migration de verdade").**
  - Commit 8526a6ee3, com o mesmo sha256 do 3º ensaio (517c3a6f…). Saída: `✅ APLICADO — tentativa #2012 virou recibo, na mesma transação.`, rc=0.
  - Validação por fora (psql-ro, rc=0):
    - as duas tabelas existem, com ACL exatamente `{postgres=arwdDxtm/postgres,claude_ro=r/postgres}`;
    - o `claude_ro` lê as duas (0/0 linhas);
    - as 8 funções estão presentes; o md5 de `recebimento_encerrar_retomada_nfe` é `b87aa71f7a3c83534dd8db79572b57c9`, igual à PÓS;
    - `anon` e `authenticated` não executam o encerramento.
  - **Janela v2.4 contra o banco novo (pergunta da coordenação C2, conferida no código da main e nos corpos em prod):**
    - Os caminhos que rodam hoje seguem íntegros: reconciliar, diagnóstico, "Já recebida", consulta e pendência.
      - O claim de 3 args só sobe a época, que a v2.4 ignora.
      - O `incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)` antigo continua em prod, filtrando só pelo lock.
      - `ler_estado_efetivacao_nfe` tem a mesma assinatura.
      - As linhas que a v2.4 grava são `fase='resultado'` de operações que não são Concluir, então não caem no `ck_nfe_efetivacao_prova` nem na guarda RCB05.
      - O `parar` com `concluir_recebimento` só roda se houver intenção de Concluir no histórico, e a PRÉ provou que havia zero.
    - **Só o caminho de efetivar quebra:** `registrar_intencao_efetivacao_nfe` recusa com RCB24. Esse caminho fica atrás do gate `escritaHabilitada`, e `ARMAZENS_COM_ESCRITA` está vazia na main, então é inalcançável até a v2.5.
  - Edge no ar ainda v2.4: as RPCs que ela chama mantêm as assinaturas na prod, e `ARMAZENS_COM_ESCRITA` vazia na main. Falta o deploy da edge v2.5 e o merge.

## Merge e deploy da v2.5 (2026-12-22, ordem do founder: "Mergear e deployar")

- **Merge:** #4728 na main, `e2ecb0049`, sem revisão do Codex (sem cota até 26/12); a 2ª opinião foi a do Fable, a pedido do founder.
- **Deploy:** MCP do Lovable, 12:49 UTC, pacote `dfbb7ef14067` (1 edge, pré-condição de banco satisfeita). O agente reportou 17/17 hashes iguais.
- **Sonda** (`db/sonda-omie-nfe-recebimento-v25-coordenacao-20261222.sql`, recibo #2015): HTTP 200, `v2.5-coordenacao-epoca-decisao-tregua`, fonte `8f6ba753…`, veredito `DEPLOY CONFIRMADO`.
- **A janela v2.4 contra o banco novo está fechada.** `ARMAZENS_COM_ESCRITA` segue vazia: nada é escrito no Omie.
- **Sensor de edição do bot:** exit 0 depois de 5 min do envio, sem commit do `gpt-engineer-app` fora dos gerados tolerados.

## Revisão Fable do trecho final (pós-63bf453d0, 2026-12-22)

Rodada pela sessão Estoque/Recebimentos com um revisor Fable novo, só leitura, sobre a migration em prod e os 4 desvios do desenho (os 4 aceitos). **DESENHO e CÓDIGO: APROVADO COM RESSALVAS, sem P0.** O Codex não revisou.

**P1 — NF sem estado terminal. Resolver ANTES do D (ligar a escrita); a solução espera decisão do founder.** Inalcançável hoje, com `ARMAZENS_COM_ESCRITA` vazia. Sequência:

1. A intenção é gravada e o Omie rejeita o Alterar → `falha_efetivacao`.
2. O dono encerra a retomada.
3. O operador recebe a NF no Omie e usa "Já recebida".
4. `fluxo.ts` (`situacao === "recebida"`, ramo `appJaEscreveu`; ramo conferido na main) confronta com a intenção rejeitada, não bate e grava `efetivacao_parcial`.
5. O app não escreve mais (RCB21) e a RPC recusa novo encerramento ("retomada já encerrada").

**P2 — sem efeito hoje:**

- A postcondição de ACL das 2 tabelas novas é denylist por nome: não compara `relacl`, então PUBLIC, `claude_rw` e `dashboard_user` escapariam. Em prod a ACL foi lida depois do apply e só tem `postgres` e `claude_ro=r`.
- O md5 da PRÉ/PÓS cobre só o corpo, não DEFAULT, `prosecdef` nem `proconfig`.
- `p_por` aceita uuid arbitrário e divide a chave `detalhe.por` com o `session_user`.
- Testes fracos: N6c não distingue `session_user` de `current_user`; N7 compara 0 com 0 na trégua.
- As recusas do encerramento são todas RCB09 (runbook corrigido acima).
- O encerramento ignora `consulta_pendente` aberta e sobrescreve o `efetivacao_erro` anterior.

**A auditar antes do D — `sandbox_exec*` forjar `reconciliado`/`omie_recebida_vista` no ledger.** Apurado em leitura (psql-ro, 2026-12-22), sem tentar o INSERT: os dois papéis têm `ar` (SELECT+INSERT) em `nfe_efetivacao_tentativas`, BYPASSRLS e login, e a guarda de INSERT não cita essas duas operações. A guarda de UPDATE/DELETE as torna imutáveis, então uma linha forjada também não sairia sem o dono. Os indícios são de que **conseguem**; falta provar no PG17 e decidir se o conserto é REVOKE ou guarda.
