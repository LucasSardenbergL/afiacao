# Recebimento 1.5-C2a — gate de armazém, NF gêmea e tentativa no primário (PR C2, fatia 1)

**Data:** 2026-12-20 · **Edge:** `omie-nfe-recebimento` `v2.4-gate-armazem-tentativa-primario` · **Migration manual (db:aplicar) · sem Publish.**
**Contexto:** 4º PR antes de ligar a escrita no Omie para o armazém OB (A = 1.3, #4687; B = edge defensiva, #4689; C1 = leitura no primário, #4704; **C2a = este**; C2b = coordenação; D = `ARMAZENS_COM_ESCRITA=['OB']`, em DRAFT). A escrita continua DESLIGADA.

## Recorte do C2

O C2 pedido tinha 6 itens. Num PR revisável couberam os três independentes de desenho:

- **C2a (este):** 1. gate de armazém na fronteira da edge · 2. índice único armazém + recebimento Omie, com o import tratando a duplicata como dado · 3. contador `tentativa` com incremento atômico no primário. Mais a medição do item 6, que é só leitura.
- **Gate no C2, não no D:** o C1 o tinha adiado para o D, e o briefing de handoff ainda dizia isso. A tarefa do C2 (sessão que coordena o programa, 2026-12-20) o pôs como item 1, por ser pré-requisito do D: o D só liga a escrita, e ligar com o gate na mesma PR misturaria autorização e efeito. Com a escrita desligada, o gate só afeta leituras.
- **C2b (próximo):** 4. trégua coordenada no banco + status durável + cron de retomada · 5. época do Concluir e conversão estável antes da intenção. Segue o rito desenho → Codex → código, e parte da medição abaixo e do parecer Codex da tentativa anterior (branch `claude/recebimento-ligar-escrita-c-4b4c9e`, nunca aplicada).

## Medição do `ConsultarProduto` (item 6, só leitura, conta Oben, 2026-12-21 ~01:25 UTC)

Credencial local de diagnóstico, `curl` direto em `geral/produtos`, parâmetro `{codigo_produto}`:

| sequência | resultado |
|---|---|
| 3 produtos diferentes com 3 s de intervalo | os 3 OK |
| o mesmo produto 2× seguidas (1 s) | OK, OK |
| o mesmo produto pela 3ª vez em 60 s | REDUNDANT "aguarde 60 segundos" |
| produto nunca consultado, logo depois do bloqueio de outro | OK, OK |

**A trava é por conta + método + PARÂMETRO idêntico, não por método.** Tolera 2 chamadas iguais em 60 s; a 3ª bloqueia até 60 s depois da última aceita. Bate com a medição de 2026-12-19 do `ConsultarRecebimento` (id e chave em sequência sem REDUNDANT). Corrige a hipótese conservadora do B (pendência "granularidade NÃO medida"): uma NF com vários produtos não serializa os cadastros entre si. **Consequência para o C2b:** a trégua coordenada no banco é por (conta, método, parâmetro).

## O que muda

- **Gate de armazém** (`autorizacao.ts`, chamado no `index.ts`): antes de qualquer leitura ou escrita no Omie, diagnóstico incluído, a edge chama `recebimento_pode_nfe(p_nfe_id)` com o **JWT de quem chama** (`auth.uid()` = o usuário; mesma regra da RLS do 1.7: master sempre, employee só com vínculo em `recebimento_staff_armazens`). Sem vínculo → 403. Erro, exceção ou resposta que não seja booleano → 500. Id que não é UUID → 400 sem consultar. A sonda continua antes, porque não tem efeito.
- **Índice único `uq_nfe_recebimentos_armazem_receb (warehouse_id, omie_id_receb) WHERE omie_id_receb IS NOT NULL`.** Armazém = conta Omie (OB → Oben, CC → Colacor SC), então o recebimento é único por armazém. Fecha a NF gêmea do C1 (duas NFs com o mesmo recebimento teriam locks independentes). Prod 2026-12-20: 118 NFs, 0 duplicatas; a PRE re-mede e aborta legível se houver.
- **`importar_nfe_recebimento`** recriada a partir do `pg_get_functiondef` da prod (md5 `b71d7cc6…`, guardado em `db/fixtures/`), com uma única mudança: a violação **desse** índice, no INSERT ou no reparo de metadados, vira `NFE04` com a NF que já tem o recebimento. As edges de import já tratam todo `NFE*` como dado (4xx + `nfe_importacao_falhas`); sem isso, o 23505 cru seria classificado como infra, repetível e sem registro. Outro 23505 relança como veio.
- **`incrementar_tentativa_efetivacao_nfe(p_nfe_id, p_lock_ts)`**: `efetivacao_tentativas + 1` sobre a linha, só para o dono do lock (RCB01), devolvendo `{tentativa, efetivacao_erro}` gravados. A edge usa esse valor e esse motivo (o `motivoObservado` do C1 passa a vir daqui) e recusa resposta fora do contrato. Antes ela somava 1 ao GET, que podia vir da réplica e regredir (Codex C1 P2.4).

## Ordem de deploy (obrigatória)

1. **Migration primeiro, ANTES do merge.** Sem ela, a v2.4 recusa toda execução ao contar a tentativa (falha fechada, mas a edge fica inútil), e o vigia do Lovable deploya a edge sozinho logo depois do merge. A migration é compatível com a v2.3 no ar: índice e import valem para quem importa; a RPC nova não tem chamador até a v2.4.
2. Depois a edge (pacote `pendencias:pacote`), com sonda pós-deploy.
3. Rollback para a v2.3: transparente (ela não usa a RPC nova; o índice e o import não mudam o contrato dela).

## Provas

- **PG17** (`db/test-recebimento-1-5-c2a-identidade-tentativa.sh`): 28 asserts com a trigger de guarda do 1.3 e o import vivos da prod como fixture. Índice com a definição exata; NFE04 no INSERT e no reparo, sem cabeçalho nem item; outro armazém, recebimento nulo e chave nova seguem; outra unicidade relança 23505; contador +1 sobre a linha (7 → 8), só para o dono do lock, e **duas sessões concorrentes** veem 9 e 10; allowlist (anon, authenticated, sandbox_exec → 42501; service_role executa sob a guarda); PRE aborta com corpo desconhecido, índice de outra definição e duplicata pré-existente.
  - `--falsificar`: 18 sabotagens, todas vermelhas no assert-alvo, com controle verde na mesma invocação, nos dois locales (`LC_ALL=C` e `pt_BR.UTF-8`).
- **`db:aplicar --ensaio`** em prod: rodou inteiro e fez ROLLBACK.
- **Deno:** 204 testes. Novos: GET atrasado não regride o contador (5 → 6, ledger com 6), resposta da tentativa fora do contrato (0, 1,5, NaN, −1) → 500 sem chamada ao Omie, e o gate (vínculo, sem vínculo, erro do banco, exceção, resposta não booleana, id não-UUID, e a fiação no `index.ts` antes do diagnóstico e da efetivação). Falsificação da edge: 10 sabotagens, uma camada por vez, todas vermelhas, controle verde na mesma invocação.
- `test:edges` 4485 · `edges:typecheck` · `edges:sintaxe` · `sonda:bump` · `sonda:fingerprint` · vitest (38 arquivos, 1991 testes) · shellcheck.
- **Codex (código, 1 rodada, gpt-6.3-astra max): APROVADO**, sem P0/P1. Os 5 P2 foram tratados no PR: a prova entrou no núcleo do CI (`db/nucleo-ci.d/`); o C7 passou a provar a DISPUTA (a sessão A só solta depois de ver a B esperando o lock, `VIU=1`), porque o 9,10,10 também sairia em série; a sabotagem `indice_sem_parcial` muda só o `WHERE` e mira I1; um teste prova que o cliente do gate leva o `Authorization` de quem chama (sabotagem `index_gate_sem_jwt`); o P2.5 (lacuna herdada de diagnóstico) foi para os residuais. Depois disso: PG17 28/28, falsificação 18/18 nos dois locales, edge 12/12.
- **`preflight:rpcs`:** o gate recebia o nome da RPC por variável e o pré-flight saía com 3 (lista incompleta), o que travaria o pacote de deploy. O nome ficou literal no `index.ts`.
- **Migration aplicada** em 2026-12-20 por `db:aplicar` (recibo **#1985**, sha256 `bfacb05a…`, o mesmo do ensaio), antes do merge. Validada por fora via psql-ro: índice válido e com a definição exata, import com md5 `3b25058f…` e ACL preservada, RPC nova SECURITY DEFINER executável só pelo service_role.

## No ar (2026-12-21)

- PR #4710 mergeado às 02:10 UTC (`7407cc21b`). O vigia não deployou a edge (último `DEPLOY_EDGE` não enviado às 22:50), e o histórico do Lovable não tinha deploy dela depois do merge.
- Deploy pelo `pendencias:pacote omie-nfe-recebimento` (pacote `a2b363c22cdb`, pré-condição de banco satisfeita, 9 RPCs). O Lovable conferiu 17/17 sha256 e publicou sem editar arquivos. O único commit dele (`597fb9ddd`) foi a regeneração de `src/integrations/supabase/types.ts` (+12 linhas, a RPC nova).
- **Sonda:** `db/sonda-omie-nfe-recebimento-v24-gate-armazem-tentativa-primario-20261221.sql`, ensaio ok, aplicada (recibo #1987), passo 2 via psql-ro: HTTP 200, `v2.4-gate-armazem-tentativa-primario`, fingerprint `df402394…`, **DEPLOY CONFIRMADO**. `pendencias:deploy` marca a edge atestada.
- Sem Publish: o PR não tocou `src/`.

## Residuais declarados

- **Residual 2 do B** (duas falhas seguidas do UPDATE da orientação deixam o aviso antigo) segue; não é deste recorte.
- **NF sem recebimento reenviada com um recebimento já de outra NF (Codex C2a P2.5, herdado):** se a NF tem itens e `omie_id_receb` nulo, o import responde `ja_importada` sem tentar o reparo, logo sem violar o índice nem registrar NFE04. Sem efeito em estoque: NF sem recebimento não é efetivada (`omie_id_receb ausente`). Lacuna de diagnóstico anterior a este PR.
- O registro em `nfe_importacao_falhas` é uma RPC separada da importação (Codex C2a, ressalva): a NFE04 é classificada certa, mas a gravação do registro pode falhar por timeout, como já acontecia com NFE01–03.
- O gate lê o armazém da NF no início da chamada. Um vínculo revogado no meio de uma execução já em curso não a interrompe (a próxima recusa).
