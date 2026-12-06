# Giro de corante, Fase 2, PR 3 — tela de contagem e recarga dos WP no balcão

> Spec: `docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md` §5 (contagem), §6 (recarga), §11 item 3.
> Depende do PR 2 (#4492, estimador: tabelas `tint_contagem*`/`tint_recarga`/`tint_canister_conversao*` e as RPCs
> `tint_contagem_registrar`/`tint_recarga_registrar`). **Sem a migration do PR 2 aplicada a tela não funciona** —
> por isso o PR 3 ficou em draft até ela estar em prod. O #4492 mergeou em 2026-12-05 16:18 UTC com a migration já
> aplicada (conferido por `psql-ro`: funções DEFINER, coluna `vencido_ml`, filtro de fuso, `sobra_quartos` 0..3), e a tela
> foi ajustada ao contrato final: o pedido VENCIDO (sem NF > 30 d) também entra no "chegou".

## O que entrou

- Rota **`/tintometrico/contagem`** (staff, dentro do `<RequireStaff>`), no menu do Tintométrico e no Cmd-K.
  Duas abas (`?aba=contagem|recarga`, `useUrlState`), botões `size="balcao"` (56 px).
- **Contagem** (§5.1): a pessoa escolhe os WP que vai contar (parcial vale); por WP, latas QT e GL lacradas, sobra
  de GL aberto em quartos (0 · ¼ · ½ · ¾), a altura de cada canister de máquina ativa escolhendo a marcação da
  tabela (ou digitando em mm) e, se houver algo a caminho, **quantas latas já chegaram** (§4.4, resposta
  obrigatória). O **estimado só aparece depois de salvar** (`EstimadoPosContagem`, lê
  `tint_estoque_wp_estimado_em`), para não ancorar a leitura.
- **Recarga** (§6): WP, máquina (pré-escolhida quando há uma só), origem `lata_qt`/`lata_gl`/`sobra`, latas
  abertas e ml despejados (atalho "despejei tudo").
- **Offline pela fila da PWA**: kinds `tint.contagem-registrar` e `tint.recarga-registrar`, registrados no boot em
  `src/lib/offline-handlers.ts` (aresta plataforma→tintométrico consciente na baseline de fronteiras, como as
  outras 5). A tela mostra quantos registros DESTE usuário estão parados no aparelho.

## Invariantes (cada um com teste falsificado)

| Regra | Onde | Prova |
|---|---|---|
| Campo não preenchido é erro, nunca 0 (ausente ≠ zero) | `montarContagem` / `Contador` (vazio = `null`) | `contagem-wp.test.ts` |
| Sem tabela altura→ml o WP **não é contado** (nunca supor canister vazio) | `problemaDaLeitura` | idem |
| Leitura fora da faixa medida é recusada (nunca extrapolada) | idem | idem |
| A tabela escolhida é a mesma da RPC (`tint_canister_ml`: WP > modelo, vigência, versão) | `conversaoVigente` | idem |
| a caminho + vencido > 0 **ou desconhecido** → "chegou" obrigatório (fail-closed); teto = `a_caminho_ml + vencido_ml`, como a RPC final | `limiteChegouMl` / `montarContagem` | idem |
| `contado_em`/`registrada_em` com offset numérico explícito | `isoComOffset` | idem |
| `client_uuid` gerado uma vez por registro; reenvio usa o MESMO; só troca em sucesso, fila ou TC004 | `clientUuidDepois` / `enviarRegistro` | idem |
| A fila reenvia o payload **byte a byte** (o md5 da RPC é sobre o jsonb) | handler → `registrarContagem` | `contagem-wp-fila.test.ts` |
| Resposta da RPC com outro `client_uuid` não é sucesso | `registrarContagem`/`registrarRecarga` | idem |
| Erro da RPC vira mensagem por SQLSTATE, **sempre com o código** (`[TC001] …`) | `interpretarErroRpc` | `contagem-wp.test.ts` |

SQLSTATE mapeados: TC001 (leitura fora da tabela) · TC002 (tabela ausente/inválida) · TC003 (payload inválido,
com o detalhe do servidor) · TC004 (`client_uuid` reusado com outro conteúdo → uuid novo) · 42501 (sem papel) ·
PGRST202 (função ausente = migration não aplicada) · demais: `[código] … (mensagem do servidor)`.

## Sensor de uso (fase-sem-sinal)

`db/sensor-giro-corante-contagem.sql` (read-only, `psql-ro`). **Numerador**: as próprias linhas de
`tint_contagem`/`tint_recarga` (server-side, não purgadas, por semana, pessoas, WP, atraso da fila). **Denominador**:
`navegacao.rota_servida` da rota `/tintometrico/contagem` no ledger (`analytics_outbox`, retenção curta) + staff
com papel. Mais a cobertura dos 14 WP (dias desde a última contagem). Nenhuma migration nova: o ledger já registra
a rota servida e o domínio já é o registro durável. `track('tint.contagem_registrada' | 'tint.recarga_registrada')`
é complementar (censurável).

**Correção pós-merge (1ª execução em prod, 2026-12-05):** o sensor entregue no #4494 nunca tinha rodado contra prod
até o fim, e quebrou em duas seções: (1) chamava `tint_estoque_wp_catalogo`, função DEFINER com EXECUTE só para
`authenticated` → `permission denied` no `claude_ro`; (2) filtrava o ledger por uma coluna `chave` que não existe (a
rota fica em `props->>'rota'`). Agora a cobertura lê as tabelas (a mesma âncora QT da função) e o denominador lê
`props`; a execução terminou com `rc=0` e o marcador `OK`, listando os 14 WP e 1 abertura da rota. Lição: sensor
read-only também se prova **executando em prod até o marcador** antes do merge, não só pela leitura do SQL.

## Limitações conhecidas

- **Item recusado pela RPC dentro da fila fica preso** (comportamento da fila para todos os kinds: o flush só faz
  `attempts++`). A tela valida antes de enfileirar tudo o que a RPC valida (faixa, tabela, "chegou"), então a
  recusa no reenvio só acontece se o banco mudou entre a leitura e o envio (ex.: NF efetivada no meio). O aviso de
  pendentes mostra as tentativas; recontar gera um registro novo.
- Abrir a tela **sem conexão e sem cache** não conta (não há persister do react-query no app): o contexto (WP,
  máquinas, tabelas) precisa ter sido carregado com rede. A ESCRITA é que é offline.
- Enquanto o founder não cadastrar as tabelas dos canisters (§14), a contagem fica bloqueada na tela (aviso
  explícito); a recarga funciona.

## Deploy

Só **Publish** (frontend). Nenhuma edge, nenhuma migration própria. Pré-requisito: migration do PR 2 aplicada
(`tint_contagem_registrar` presente em prod).
