# Recibo por conta: B12 do 2.2 (o não visto para o pedido seguinte sem prazo; o bloqueio antes do Omie não vira "pendente")

> O recibo está **ligado** em produção e **sem uso** (0 linhas em `pedido_rascunho`/`pedido_recibo_conta`/
> `pedido_recibo_ciencia`, lidas por `psql-ro` em 2026-12-09).
> Entregáveis:
> - migration `20261211090000_recibo_b12_nao_visto_sem_janela.sql`;
> - front `orderSubmission/recibo/fluxo.ts` (`bloqueioSemPv`);
> - provas `db/test-recibo-b12.sh` e o bloco B12 de `envio-por-recibo.test.ts`.
>
> Sem edge.

## O que fecha

| Achado | Fecho |
|---|---|
| **P2 residual da revisão do B11.** Um 2º PV sem aviso ainda era possível com três coisas juntas: (1) a conta se confirma no Omie sem a tela gravar nem o "pendente" nem o "visto" (rede caindo duas vezes, aba fechada no meio do envio, erro inesperado, app antigo); (2) o vendedor refaz o pedido ao mesmo cliente mais de 7 dias depois; (3) o envelope novo não reconhece o anterior. | **`B12_SEM_JANELA`** no `abrir_ou_retomar_rascunho`: o ramo do não visto (`B10_NAO_VISTO`) perde o prazo. Toda tentativa PV `confirmada`/`divergente` sem visto e sem ciência para o envelope novo do mesmo vendedor+titular **até a ciência explícita** (`ciente_do_anterior`, o 2º clique do B9). Nada mais muda no `abrir`: rascunho aberto, `pendente_em`, `B8_PENDENTE`, aviso completo. |
| **P3 (falso positivo do B11).** Um pedido barrado por bloqueio de crédito, de estoque (ATP) ou de preço de tinta gravava "pendente" (`recibo_pendente_mostrado`) sem ter havido PV. Se depois a mesma tentativa confirmasse, o pedido seguinte ao cliente parava com aviso falso. | **`bloqueioSemPv`** no front: só deixa de marcar com as **duas** provas juntas. (a) A edge **respondeu** o bloqueio, e todo erro desta conta na chamada é `bloqueio_credito_*`, `bloqueio_atp_*` ou `bloqueio_tint_*`. (b) A releitura mostra a tentativa **`aberta`**, ou seja, nunca despachada: o `registrar_despacho` a vira `despachada` na mesma transação, e não há volta. A `despachada`, a releitura que falhou, o `bloqueio_desconhecido_*` e o crédito com documento criado (B11) **seguem marcando**. |

## Decisões

- **A saída é a ciência, não o prazo.** O app que não grava o visto (bundle B9) para 1x por pedido seguinte ao mesmo cliente e segue com um clique. S3 prova o caminho: para, a ciência libera **este** envelope, e o seguinte abre. A postcondição da migration exige que `ciente_do_anterior` exista, seja DEFINER e esteja aberta ao `authenticated` e fechada ao `anon`, porque sem ela o pedido seguinte ficaria preso.
- **Classificar pelos gates da edge.** Crédito, tinta e ATP devolvem `{success:false, blocked}` antes do `criarPedidoVenda` (o `IncluirPedido`) e depois da reconciliação da `despachada`. A edge **não** classifica pela mensagem do Omie: a recusa definitiva do Omie (`FaultDefinitivoOmie`, B6) já vira despacho `recusado`, e a tentativa fica `despachada`, então segue marcando. O "bloqueio de crédito" do achado é o gate da nossa edge, que é a resposta que o front recebe.
- **Por que exigir a releitura `aberta`.** A `despachada` que a reconciliação não achou cai nos gates e pode voltar `blocked: 'credito'`. Nesse caso o PV pode existir, então a resposta de bloqueio sozinha não prova ausência.
- **Camadas.** Se a marca deixar de ser gravada num caso raro (uma 2ª aba do mesmo envelope despachando em paralelo), o não visto sem prazo do item 1 ainda para o envelope novo, desde que a conta confirme sem visto. As duas mudanças se cobrem.
- **Custo.** Com 0 uso real, é zero hoje. Nos bundles B10/B11, o pedido seguinte só para quando o visto falhou. No B9, para 1x por pedido seguinte ao mesmo cliente, sem prazo.

## Fora do escopo (registrado, não feito)

- **"Visto" gravado sem leitura.** O visto exige 2 s com a aba visível (`gravarVistosDepoisDeMostrar`), mas `visibilityState` não prova que o vendedor leu o resumo. Visto a mais abre a porta. É o P3 do B11 que ficou.
- **App anterior ao B9.** Ele não entende `anterior_no_omie` e mostra um erro genérico fail-closed. Com o prazo removido, fica bloqueado **para aquele cliente** até o SW trocar de build (o vendedor clica em atualizar). Nunca há 2º PV. Antes, o bloqueio durava no máximo 7 dias. A saída é atualizar o app: o B9 está publicado desde 2026-12-09, e o B11 (`35ef3f3f`) está no ar.

## Provas

- `db/test-recibo-b12.sh`: setup do B11 (B1a→B6 reais, mais o B8, B9, B10 e B11 **reais**) e o B12 sabotável. O B0 confere o md5 das 4 funções contra a prod (lido por `psql-ro` em 2026-12-09): `abrir` `7ecae3ff…`, `recibo_pendente_mostrado` `ec45c31f…`, `recibo_visto` `74878b62…`, `ciente_do_anterior` `c8da7507…`. **21 asserts**:
  - R1: antes do B12, confirmada sem marca e sem visto, 8 dias depois → `criado`, o 2º PV;
  - B0–B7: migration, pré-voo, postcondição e ACL;
  - S1–S8: 8 e 400 dias param; a ciência é a saída; o visto libera; a marca do B11 segue; OS não para; outro vendedor não para; a divergente para;
  - M1–M2: multi-conta.

  `--falsificar` foi rodado em `LC_ALL=C` e em `HARNESS_LOCALE=pt_BR.UTF-8`, com controle verde na mesma invocação: **10 sabotagens**, todas vermelhas no assert declarado (`janela_volta`, `nao_visto_cego`, `visto_ignorado`, `ciencia_ignorada`, `os_entra`, `prevoo_sem_md5`, `pos_sem_marca`, `pos_sem_ciencia`, `pos_sem_dono`, `revoke_some`).
- Front: vitest `envio-por-recibo.test.ts`, bloco B12:
  - crédito/ATP/tinta com `aberta` não marcam, na Oben e na Colacor;
  - `despachada`, releitura falha, bloqueio desconhecido e crédito com documento marcam;
  - teste puro do `bloqueioSemPv`.

  Sabotagem uma camada por vez com controle verde: **7/7** vermelhas no teste declarado (`side-session-notes/…/2.2-B12-falsificar-front.sh`). Camadas redundantes, ficam verdes por desenho: o filtro `passoDesconfirmaConta` + o sufixo da conta (um bloqueio de outra conta já sai no filtro) e o `afiacao` (o `marcarPendenteMostrado` também o exclui).

## Revisão independente (Fable adversarial; `sem-codex: retirado do roadmap pelo founder · extra=revisão independente`)

Veredito: **pode deployar**. Sem P0, P1 ou P2. O corpo do `abrir` difere do B11 só no predicado e no comentário, e o md5 da prod (`7ecae3ff…`) confere com o pré-voo.

- **P3-1 (residual aceito):** duas abas no mesmo envelope. A aba A passa nos gates e fica lenta; a aba B recebe `blocked`, relê `aberta` e não marca; depois a A despacha. A aba A trata o próprio desfecho. Se ela fechar, a conta fica confirmada sem visto, e o `B12_SEM_JANELA` para o envelope novo.
- **P3-2:** o arquivo não tem `BEGIN/COMMIT` (convenção do B11). O `db:aplicar` aplica numa transação só: o `--ensaio` é o mesmo caminho com rollback. Colar no SQL Editor comando a comando perderia a atomicidade com a postcondição.
- **P3-3:** o bundle anterior ao B9 perde o teto de 7 dias (ver "Fora do escopo"). É fail-closed e nunca causa 2º PV.
- Menor: o teste da Colacor não confere `aberta`/`documentosCriados`. O teste puro cobre a decisão.


## Desfecho (2026-12-09)

- **PR #4578** mergeado (squash `f1748d1a`).
- **Migration (OK do founder):** o `db:aplicar --ensaio` na prod passou e fez rollback. Depois o `db:aplicar` gerou o recibo **#1859** (sha256 `72916c77…`). 2ª testemunha via psql-ro: o md5 do `abrir` é `a98dd84b…`, igual ao do laboratório PG17. Ele tem o `B12_SEM_JANELA`, sem o prazo do `encerrado_em`, é DEFINER com `search_path=public, pg_temp`, executável por `authenticated` e fechado ao `anon`.
- **Edge:** nenhuma.
- **Publish (OK do founder):** `lovable-publish.sh --esperar f1748d1a --ate-o-ar` → `NO_AR=f1748d1a`. É disponibilidade, não adoção: o SW só troca quando o vendedor clica.
- `pendencias:deploy` rc=0.
