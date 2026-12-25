# Revisão dos lotes 8 a 11 do scanner por Fable, no lugar do Codex

**2026-12-25.** Os lotes 8 a 11 foram publicados sem a revisão do Codex, com a cota fechada até 26/12/2026 às 18:50 (-03). O founder decidiu rodar o Fable no lugar: cinco revisores adversariais, um por lote, cada um em contexto separado e só leitura. Cada um leu o commit do lote e conferiu em produção, por `psql-ro`, o que vale hoje.

**Resultado: nenhum P0 nem P1 nos cinco.** Sobraram 8 pontos P2 e 19 P3, listados abaixo com destino em aberto.

O que esta revisão é e não é: uma segunda leitura por Fable em contexto separado, sobre trabalho feito por Claude. Não é um modelo de outra família, como o Codex seria. As três correções de banco que esperavam o Codex (issue #4806, segundo cancelamento e `created_at`) passaram por um revisor igual e estão em [fin-period-lock-old-new.md](fin-period-lock-old-new.md) e [seg-historico-forjavel-cancelamento-created-at.md](seg-historico-forjavel-cancelamento-created-at.md).

## Lote 8 (#4772)

Registro: [scanner-lovable-rescan-lote8.md](scanner-lovable-rescan-lote8.md). Veredito do revisor: Não encontrei P0 nem P1: os objetos do lote 8 em produção batem com o repo e o gate de master vale no banco e nas 14 edges; sobram 3 P2 e 5 P3.

**P2**

- **`email-crs-ajuste-lote` envia e-mail ao fornecedor com gate só de staff.** Onde: supabase/functions/email-crs-ajuste-lote/index.ts, linhas 161-189 em origin/main (`authorizeCronOrStaff`, sem `recusarHumanoNaoMaster`, depois cliente service_role). Employee autenticado faz POST com `{"modo":"enviar"}` ou `{"modo":"cobrar"}`. A edge reserva o próximo ajuste via `ajuste_lote_email_reservar` e posta no Gmail para o CRS da Sayerlack pedindo redução de quantidade. É ação de compras com efeito externo, disparada por quem não é master. O conteúdo e a elegibilidade vêm do SQL; o chamador só escolhe o modo, então ele antecipa o que o cron faria, não forja o texto. O registro do lote lista esta edge como primeiro elo da cadeia Sayerlack, mas ela ficou fora das 14 gateadas. Ainda vale em produção: Não verifiquei o que está servido; o código da main não tem o gate de master, e o registro diz que as edges publicadas conferem com a main.
- **Buckets `promocoes` e `aumentos` continuam graváveis e apagáveis por employee.** Onde: Policies de storage.objects em produção: `Staff can upload promocoes`, `Staff atualiza promocoes`, `Staff deleta promocoes`, `Staff upload aumentos`, `Staff can update aumentos`, `Staff can delete aumentos`. Employee sobrescreve ou apaga, direto pela API de Storage, o PDF de promoção ou de aumento do fornecedor. As tabelas (`promocao_campanha`, `promocao_item`, `fornecedor_aumento_*`) e a edge de extração já são só do master, mas o arquivo-fonte que o master reextrai ou consulta pode ser trocado por quem não é master. É o mesmo desenho que o PR seguinte fechou para `portal_screenshots` (lá INSERT, UPDATE e DELETE já são master). Ainda vale em produção: Sim, lido em 2026-12-25.
- **`calculate-scores` recalcula os scores de todos com gate só de staff.** Onde: supabase/functions/calculate-scores/index.ts linha 363 em origin/main; botão em src/pages/IntelligenceDashboard.tsx linha 45. Employee chama `calculate-scores` e regrava `farmer_client_scores` de todas as carteiras com service_role. O lote fechou `scoring-recalc-client`, `visit-score-recalc-client` e os dois `-batch` com o argumento de que os batches contornavam o gate; esta irmã faz o mesmo recálculo em massa e ficou de fora. O impacto é baixo, como o do achado original: não recebe parâmetro do chamador e o resultado sai dos dados. Como existe botão na tela, pode ser desenho; fica como decisão a tomar. Ainda vale em produção: Não verifiquei o que está servido; a main não tem o gate de master.

**P3**

- Links assinados de 30 dias ainda vivos na coluna que todo staff lê.
- `pedido_compra_split` deixa passar quando `auth.uid()` é nulo.
- A prova de banco não cobre três negações.
- Employee vê o pedido de compra, mas não os itens.
- Nomes de cron seguem visíveis a todo staff em `get_carteira_saude`.

**Não verificado pelo revisor**

- O código realmente servido pelas edges em produção: não chamei edge nenhuma; confiei no registro (19 em CONFERE) e li a main.
- A prova `db/test-seg-lote8.sh` e `gate-master_test.ts` não foram executadas; só lidas (o teste Deno das edges nem foi lido em detalhe).
- Navegação no app com usuário real de cada papel (employee, hunter, master).
- Corpo de `ajuste_lote_email_reservar` e as condições de elegibilidade do e-mail ao CRS.
- Se os buckets `promocoes`, `aumentos` e `portal_screenshots` são privados: `claude_ro` não tem acesso a `storage.buckets`.
- As 5 edges só de log (`analyze-unified-order`, `claude-spin-analyze`, `generate-tactical-plan`, `omie-sync`, `posthog-error-webhook`): não conferi linha a linha se nome de cliente e resposta bruta saíram de todos os `console.*`.
- As mudanças de front do lote (botões escondidos para employee, remoção de `/docs`, assinatura de 60 s em promoções e aumentos) não foram revisadas arquivo a arquivo.
- Edges fora dos prefixos de compras, score e carteira que escrevam com service_role sob gate de staff: a varredura foi por nome e por tabela, não exaustiva.
- Se a retenção de `net._http_response` cobre desde o deploy de 2026-12-23: só olhei os últimos 3 dias.

## Complemento do lote 8 (Compras só master) (#4781)

Registro: [seg-insumos-compras-so-master.md](seg-insumos-compras-so-master.md). Veredito do revisor: Não há P0 nem P1: a trava do lote (18 tabelas, 4 RPCs e bucket) vale em produção e não achei outro caminho de escrita para funcionário; ficaram 1 P2 e 4 P3.

**P2**

- **Contagem e recarga do tintométrico seguem de staff e entram na decisão do motor, sem constar no 'Fora, de propósito'.** Onde: Produção: public.tint_contagem_registrar e public.tint_recarga_registrar (SECURITY DEFINER, gate master OU employee) -> tint_contagem / tint_recarga -> tint_estoque_wp_estimado_em_interno -> tint_politica_wp_decisao_em -> gerar_pedidos_sugeridos_ciclo. Registro: docs/historico/seg-insumos-compras-so-master.md, seção 'Fora, de propósito' (cita só tint_corantes e tint_embalagens). Funcionário registra uma contagem de corante menor que a real (ou deixa de registrar recarga) pela RPC -> o estoque WP estimado cai -> a decisão da política WP que o motor consulta muda -> pedido sugerido de corante/WP maior. Com reposicao_auto_aprovacao_ativa ligada, esse é um insumo de funcionário chegando ao pedido sem passar pelo master, que é o que o lote diz ter fechado. Pode ser decisão legítima (é o trabalho do operador, como sales_orders), mas não está registrada como exceção. Ainda vale em produção: Sim, o caminho existe hoje. Impacto atual limitado: reposicao_auto_aprovacao_ativa = false em company_config, e ligar/aceitar a política WP é só master. Não verifiquei se reposicao_pedido_auto_aprovavel aprovaria sozinho um pedido de WP.

**P3**

- Gate de consolidar_demanda_sku falha aberto quando auth.role() é NULL.
- Duas das RPCs SECURITY DEFINER recriadas ficaram com search_path sem pg_temp.
- A prova não cobre anon, escrita de customer, nem INSERT/DELETE em sku_parametros, e roda sem constraints e gatilhos.
- raio_x_decidir grava sku_parametros por cap_custo_ler, capacidade que admite funcionário com papel estratégico.

**Não verificado pelo revisor**

- Não executei a prova db/test-seg-insumos-compras.sh (proibido subir PostgreSQL local); a análise dela foi só por leitura.
- Flag 'public' do bucket portal_screenshots: storage.buckets dá permission denied ao papel de leitura; se o bucket for público, a leitura não passa pela policy.
- Navegação real com usuário de cada papel e o teste de telas (dados-so-master.test.tsx) não foram exercitados; não li AdminReposicaoAlertas.tsx linha a linha para confirmar a trava no segundo chamador de atribuirGrupoAosSkus.
- O grafo de leitura do motor que montei é heurístico (regexp em prosrc, 3 níveis de função mais dependências de view, 40 relações) e é menor que o do registro; não prova que não exista outra tabela lida pelo motor fora dos prefixos que varri.
- Se reposicao_pedido_auto_aprovavel aprovaria sozinho um pedido influenciado pela contagem do tintométrico (achado P2).
- Não chamei nenhuma edge nem RPC em produção; gates de edge foram conferidos só por leitura do código da origin/main, não do que está implantado.
- SQL dinâmico (EXECUTE format) em funções DEFINER citando as tabelas: a busca não devolveu nada, mas é por regexp e pode não casar formas indiretas.
- db/authz-carimbo-prod.json, scripts/authz-manifest.ts e scripts/authz-funcoes-fechadas.ts não foram revisados.

## Lote 9 (#4799)

Registro: [scanner-lovable-rescan-lote9.md](scanner-lovable-rescan-lote9.md). Veredito do revisor: Não há P0 nem P1: a correção do lote 9 vale em produção como registrada, sem furo equivalente nem regressão encontrada; ficam 2 P2 e 3 P3.

**P2**

- **Funcionário ainda altera ou dispensa alerta de caixa direto pela tabela, que é o efeito que o gate de master do save_snapshot dizia reservar.** Onde: Produção: policy `fin_alertas_update_staff` em `public.fin_alertas` (UPDATE, USING e WITH CHECK = employee ou master, sem recorte de coluna). Contraponto no código: `supabase/functions/fin-cashflow-engine/index.ts` linhas 175-181 (comentário do gate: salvar "abre ou dispensa alerta de caixa: humano, só master"). Conta employee faz PATCH em `/rest/v1/fin_alertas?id=eq.<id>` com `dismissed_at`, `dismissed_until`, `resolvido_em`, `severidade`, `mensagem` ou `valor`. A RLS aceita e grava. O resultado é o mesmo que o gate novo da edge nega (dispensar ou reescrever alerta de caixa), por outro caminho. A foto em si (`fin_projecao_snapshots`) está fechada: só há policy de SELECT. Ainda vale em produção: Sim. A policy está viva hoje. Pode ser desenho (botão de dispensar alerta para a equipe), mas contradiz a justificativa escrita no gate; se dispensar for da equipe, falta ao menos restringir as colunas de conteúdo (mensagem, valor, severidade).
- **`set_config` de sessão pela edge omie-financeiro: o valor de `fin.origem` pode ficar na conexão do pool e carimbar edição humana como `omie_sync`.** Onde: `supabase/functions/omie-financeiro/index.ts` linhas 461-472 (`setAuditOrigem`, `is_local: false`, cliente service_role) e linha 3251; produção: `public.set_config(text,text,boolean)` e `public.fin_audit_trigger`. A edge chama `rpc('set_config', {parameter:'fin.origem', value:'omie_sync', is_local:false})` a cada sync. Cada rpc é uma transação do PostgREST; valor de sessão sobrevive ao commit e fica na conexão do pool. Uma edição manual posterior de `fin_*` por humano que caia nessa conexão seria auditada com origem `omie_sync` em vez de `manual`. Além disso a chamada é inútil para o próprio sync: `fin_audit_trigger` e `fin_period_lock_trigger` retornam cedo para service_role. O registro do lote admite que a persistência entre requisições não foi testada; o REVOKE fechou o abuso por conta logada, mas não este efeito colateral do único chamador legítimo. Ainda vale em produção: Não verifiquei o vazamento: exigiria escrever ou ler `current_setting` pela API em conexões do pool, e só tenho leitura por outra conexão. O código que faz a chamada de sessão está servido hoje. O ACL do `set_config` confere: só postgres, service_role e o papel sandbox do Lovable.

**P3**

- `tarefas_matcher_tick()` é SECURITY DEFINER, sem gate, executável por qualquer conta logada.
- A prova roda com triggers desligados e o assert de tabela esquecida mede o snapshot, não a produção.
- Restritivas `TO public` chamam `has_role`, que anon não pode executar.

**Não verificado pelo revisor**

- Não executei nada como usuário real: nenhuma chamada a edge de produção e nenhuma escrita pela API. Toda conclusão de comportamento vem de catálogo (`pg_policies`, `prosrc`, ACL) e leitura de código, não de requisição.
- Não rodei `db/test-seg-lote9.sh` nem os testes Deno (sem PostgreSQL local, por instrução). Não confirmei os 123 asserts nem as 14 sabotagens; só li o script.
- Se o GUC de sessão do `set_config` sobrevive entre requisições no pool do PostgREST (base do segundo P2).
- As respostas HTTP dos crons de 24 e 25/12: `net._http_response` só guarda cerca de 6 horas. Confirmei o efeito (fotos de caixa do dia, `cron.job_run_details` succeeded), não o status HTTP; para `carteira-rebuild-nightly` só tenho o enqueue.
- Bundle do frontend servido (o registro cita `AdminMonthlyReports-CXNLjtNG.js`): não conferi os bytes publicados.
- Escrita por SQL dinâmico: a busca de funções que escrevem nas 10 tabelas é por texto do corpo; um `EXECUTE format(..)` com nome de tabela montado escaparia.
- Campos do perfil que o cliente ainda edita (`document`, `cnpj`, `email`, `customer_type`, `requires_po`, `is_prospect`): vi que 4 policies `*_select_aprovados` e várias RPCs leem `profiles`, mas não analisei se algum desses campos decide acesso. Fora do lote 9.
- O upload de arquivo da base de conhecimento na pasta de um colega (storage), já anotado no registro como fora do lote: não conferi as policies de `storage.objects`.
- Os dois avisos 'Staff can see internal database object names', que o próprio registro deixou como não identificados.

## Lote 10 (#4815)

Registro: [scanner-lovable-rescan-lote10.md](scanner-lovable-rescan-lote10.md). Veredito do revisor: Não encontrei P0 nem P1 no lote 10: migration, 13 edges e policies conferem em produção; restam 1 P2 latente (mesma classe em tabelas fora do lote) e 4 P3 (prova, RPCs sem gate de papel, divergência repo x produção).

**P2**

- **A trava "só equipe lê" não cobriu tarefas, prospects de telefonia e gerações do farmer: ex-funcionário ainda lê (e em tarefas, altera) o que ficou no nome dele.** Onde: Produção, policies permissivas sem checagem de papel e sem policy RESTRICTIVE na tabela: tarefas.tarefas_select e tarefas.tarefas_update (ramo assigned_to = auth.uid()), tarefa_eventos.tevt_select, tarefa_satisfacao_candidatos.tcand_select, tarefa_templates.tt_select, telefonia_prospects."telefonia_prospects own select" (criado_por = auth.uid()), farmer_geracao_execucoes.fge_select_carteira e farmer_geracao_vigente.fgv_select_carteira (farmer_id = auth.uid()). O lote (supabase/migrations/20261224150000_seg_scanner_lote10.sql, item 1) criou so_equipe_le só em 10 tabelas. Funcionário é desligado por desligar_funcionario: perde user_roles, mas a função só transfere tarefas com status 'aberta'. Com o login ainda válido, um SELECT direto em tarefas devolve as tarefas fechadas com assigned_to = ele (e os eventos delas), e um UPDATE nelas passa pela tarefas_update. O mesmo vale para telefonia_prospects que ele criou e para as linhas de geração com farmer_id = ele. É exatamente o achado "ex-funcionário lê" que o lote fechou nas outras 10 tabelas. Ainda vale em produção: Sim, mas latente: tarefas, tarefa_templates e telefonia_prospects têm 0 linhas; farmer_geracao_execucoes tem 14 linhas, nenhuma de usuário desligado ou sem papel (contagens por psql-ro em 2026-12-25). Vira real quando houver tarefa fechada de alguém desligado.

**P3**

- A prova não exercita a checagem de papel dos dois recortes da rota.
- so_equipe_altera de standard_processes nunca é sabotada sozinha.
- RPCs SECURITY DEFINER vizinhas sem gate de papel.
- private.carimba_autoria em produção está à frente da main; reaplicar a migration do lote 10 desfaz o carimbo de created_at.

**Não verificado pelo revisor**

- Não executei db/test-seg-lote10.sh nem os testes Deno (sem PostgreSQL local, por regra): os achados sobre a prova vêm de leitura do script.
- Não testei nenhuma policy executando como usuário real (employee, cliente, ex-funcionário) em produção: só li catálogo. O comportamento de RLS descrito é dedução das policies.
- Não chamei nenhuma edge de produção: o gate master das 13 edges foi conferido por leitura de origin/main e pela versão no ledger, não por requisição.
- Não consegui ler auth.users (sem permissão no schema auth): não sei se o desligamento bane o login; assumi que o ex-funcionário ainda autentica.
- Grants de tabela para anon/authenticated: information_schema voltou vazio para o papel claude_ro em whatsapp_conversations e nas tabelas da rota; não confirmei os grants por has_table_privilege em cada tabela do lote.
- net._http_response só guarda cerca de 6 horas: não vi as respostas dos crons entre o deploy (24/12 21:30Z) e 25/12 10:35Z.
- Corpo do trigger trg_whatsapp_conversations_guarda_opt_in não foi lido: não confirmei que ele impede um funcionário de reverter opt_out por UPDATE direto.
- XSS do relatório mensal não foi reproduzido em navegador; conferi só o escape no código e o sandbox do iframe.
- Tela TintIntegrations e outras telas que chamam edges agora só master: não verifiquei se a rota é restrita a master no front (para employee o efeito seria só um 403 visível).
- Não revisei as outras edges que aceitam employee e escrevem com service_role fora das 13 do lote, nem os itens que o registro marca como aceitos no painel.
- SignupForm.tsx, authSchemas.ts e useSendWhatsapp.ts: não li os diffs do front linha a linha.

## Lote 11 (#4822)

Registro: [scanner-lovable-rescan-lote11.md](scanner-lovable-rescan-lote11.md). Veredito do revisor: Não há P0 nem P1: a correção do lote 11 fecha o que promete, está servida em produção na versão da main, e não achei outro caminho de escrita para os mesmos dados; ficam 1 P2 e 3 P3.

**P2**

- **Mesma classe do lote segue aberta em outras edges sem tela: funcionário comum ainda dispara syncs e rotinas de cron.** Onde: supabase/functions/{omie-malha-sync,omie-nfe-reconcile,omie-pv-exclusao-reconciliar,picking-fila-omie,analytics-outbox-drain,email-crs-ajuste-lote,whatsapp-disparo-rota,whatsapp-status-pedido}/index.ts: só `authorizeCronOrStaff`, sem `recusarHumanoNaoMaster` nem checagem de `auth.via`. Employee autenticado faz POST direto em /functions/v1/omie-malha-sync (ou omie-nfe-reconcile, omie-pv-exclusao-reconciliar) -> a edge passa do gate e roda com service_role, antecipando o cron. A decisão registrada do dono é "syncs do Omie sem tela só master"; estas três são syncs do Omie sem nenhuma menção em src/ e continuam aceitando employee. As de e-mail e WhatsApp parecem guiadas por estado no SQL (quem chama só antecipa o cron), mas não li o corpo inteiro de cada uma. Ainda vale em produção: Não verifiquei a versão servida de cada uma dessas edges; vale na main. O alcance é limitado: quem chama é da equipe, e não achei entrada do chamador virando valor gravado.

**P3**

- O registro diz que "o cron segue passando" para as 3, mas `sinais-batch` não tem cron em produção.
- `anon` mantém INSERT/UPDATE/DELETE/SELECT concedidos em `sku_fornecedor_externo`.
- Segredo do cron comparado com `===`, não em tempo constante.

**Não verificado pelo revisor**

- Não executei nenhum teste (deno test) nem chamei edge de produção: a análise da prova é por leitura, e o comportamento do 403 em produção é inferido do fingerprint do ledger, não de uma chamada real como employee.
- Resposta HTTP do cron do de-para de 25/12 04:00Z (primeira execução depois do deploy): `cron.job_run_details` diz `succeeded`, mas isso só prova o enfileiramento; `net._http_response` guarda só cerca de 6 horas (mais antigo: 10:35Z) e a resposta já foi apagada. A última atualização em `sku_fornecedor_externo` é de 15/12, o que é compatível com "nada novo a vincular", mas não prova que o cron passou do gate.
- O cron mensal do `cmc-snapshot-backfill` (job 148) ainda não rodou depois da correção; a próxima execução é 02/01/2027. O caminho do cron está coberto só pelo teste.
- Não confirmei que o `CRON_SECRET` do ambiente das edges é igual ao segredo do vault usado pelos crons (não leio segredo).
- A lista de edges do achado P2 saiu de busca por nome em src/; uma edge chamada por nome montado em tempo de execução escaparia do filtro, e não li o corpo inteiro de cada candidata (tint-import, rag-search, nvoip-calls e os webhooks ficaram de fora da análise).
- Painel do scanner do Lovable (os 19 aceitos e os 10 ativos): não tenho como ler.
