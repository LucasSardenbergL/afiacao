# Expurgo diário × retenção legal: a corrida que apagava o texto (2026-12-27)

**Estado.** Migration `20261227105113_expurgo_trava_retencao_legal.sql` provada e **aplicada** em produção em
2026-12-27 com o OK do founder (`db:aplicar`, recibo #2206), depois de um ensaio com ROLLBACK. Conferida por `psql-ro`:
md5 `17f2ef55…` (antes `74fe49d4…`), EXECUTE negado a `anon`/`authenticated`/`service_role`, cron 205 ativo. Sem edge, sem Publish.

**O defeito.** `private.expurgar_conteudo_conversas` (cron `lgpd-expurgo-conversas-diario`, 04:40 UTC) lia o `legal_hold`
da conversa sem travá-la. Se `public.definir_legal_hold` ainda não tinha confirmado, o expurgo via falso, apagava o texto
das mensagens de mais de 90 dias, e a retenção era confirmada em seguida, sobre conteúdo já perdido. Apontado pelo Codex na F1.1 do
agente de pedido, que corrigiu os campos novos e deixou este de fora. **Nenhum caso real:** em produção, em
2026-12-27, havia zero conversas, zero mensagens e zero sessões do copiloto.

**Quem tinha a corrida.** O que decide é onde o `legal_hold` mora.

| Tabela apagada | Onde está o hold | Corrida? |
|---|---|---|
| `whatsapp_messages` | na conversa | **sim**, corrigida |
| `farmer_copilot_events` | na sessão | **sim**, corrigida (não estava no achado original) |
| `farmer_calls`, `farmer_copilot_sessions`, `call_log` | na própria linha | não: o `UPDATE` espera a trava e reavalia o `WHERE` na versão nova (cena R2) |

**A correção.** O desenho do bloco do agente: trava a linha-mãe com `FOR SHARE SKIP LOCKED`, apaga só os filhos do que
travou, e a mãe ocupada fica para a noite seguinte. Os dois blocos foram para depois dos `UPDATE` que podem esperar, para
a conversa não ficar travada enquanto o expurgo espera outra tabela. Assinatura, retorno e ACL iguais.

- `FOR SHARE`, não `FOR KEY SHARE`: a trava fraca só barra a RPC, e deixaria passar uma retenção feita por `UPDATE` direto no
  SQL Editor (H5, H6).
- `whatsapp_inbound_registrar` usa `FOR UPDATE` e espera se a conversa estiver sendo expurgada. Só entram conversas com
  conteúdo de mais de 90 dias ainda não apagado, ou seja, as de um dia em regime normal.

**Por quanto tempo a conversa fica travada** (`MODO=medir`, Postgres local, com 10 vezes mais mensagens recentes na tabela):

| Conversas | Mensagens apagadas | Travadas por |
|---|---|---|
| 100 | 2.000 | 25 a 31 ms |
| 1.000 | 20.000 | cerca de 0,2 s |
| 2.000 | 40.000 | 6,8 s |
| 5.000 | 100.000 | 75 s |

O salto é escrita em disco, não a trava nem o plano: com 100.000 mensagens o corpo anterior também levou 45 s. A diferença
é que agora a conversa espera junto. Só importa num acúmulo grande (cron parado por semanas).

**Prova.** `db/test-expurgo-corrida-legal-hold.sh`, 22 asserts, em `C` e `pt_BR.UTF-8`, no núcleo do CI. Usa a RPC real e duas
sessões. H0 reproduz a perda com o corpo de produção; nove sabotagens têm o retrato exato esperado; sem concorrência, retorno e
estado final são idênticos aos do corpo anterior.

**Revisão independente (Codex): aprovado**, sem P0 e sem P1 introduzido por esta mudança. Cinco P2:

- Três eram da prova, e foram corrigidos: R2 só exercitava a reavaliação em uma das três tabelas; R3 não mostrava a retenção
  sendo confirmada depois do expurgo, nem o `FOR UPDATE` do registro de mensagens; faltava o `CHECK` do motivo.
- Aceito: o registro de mensagens espera pelo expurgo (tabela acima).
- Aceito: uma conversa ocupada às 04:40 em todas as noites nunca seria expurgada. As travas de quem escreve nela duram
  milissegundos, e um sensor para isso não tem incidente que o justifique.

**Achado vizinho** (P1 do Codex, anterior a esta mudança): prospect em vínculo. Reproduzido e corrigido, na seção abaixo.

**Lição de método.** Dentro de uma transação, `pg_stat_activity` fica congelado na primeira leitura: a sessão que segurava a
trava nunca via quem chegou depois, e a prova falhava de vez em quando. `pg_locks` é lido ao vivo.

## Prospect sendo vinculado, e os dois impasses (2026-12-27)

**Estado.** Migration `20261227161416_expurgo_trava_prospect.sql` provada e **aplicada** em produção em 2026-12-27 com o OK
do founder (`db:aplicar`, recibo #2214), depois de um ensaio com ROLLBACK. Conferida por `psql-ro`: md5 `7d217aa4…` (antes
`17f2ef55…`), EXECUTE negado a `anon`/`authenticated`/`service_role`, cron 205 ativo. Sem edge, sem Publish. **Nenhum caso
real:** produção tinha zero prospects.

**O defeito, reproduzido em PG17 com a RPC real.** Um prospect de mais de 90 dias, só com ligação antiga, recebe pela
`telefonia_cadastrar_prospect` o vínculo de uma ligação nova. O `UPDATE` do expurgo espera pela linha, reavalia, mas o
`NOT EXISTS` em `call_log` continua no snapshot do início do comando. O cadastro é anonimizado e a ligação nova aponta
para um cadastro vazio, mesmo em retenção legal (cenas V1 e V2).

**Os impasses (`40P01`), também reproduzidos.** A vítima perde a transação: ou a vendedora vê erro, ou a noite inteira do
expurgo é desfeita.

| Cena | A RPC tem | e quer | O expurgo tem | e quer |
|---|---|---|---|---|
| D1 | o prospect | uma ligação antiga do mesmo telefone | essa ligação | o prospect |
| D2 | uma ligação antiga | outra, do mesmo telefone | essa outra | a primeira |

**A correção.** Ligações e prospects são travados com `FOR UPDATE SKIP LOCKED`, e o vínculo é conferido de novo num comando
posterior. O ocupado fica para a noite seguinte. Assinatura, retorno e ACL iguais.

- **A trava sozinha não basta** (H2): o vínculo pode ser confirmado entre o snapshot do comando que trava e a trava.
- `FOR UPDATE`, não `FOR NO KEY UPDATE`: só ela conflita com a trava da FK, e protege também um vínculo feito por `UPDATE`
  direto (H4).
- `call_log` deixou de esperar a retenção em voo: a linha fica para a noite seguinte, e então a retenção vale (L1).
- Se o expurgo chega primeiro, a RPC espera e cria um cadastro novo (X1).
- **Limite conhecido, fixado na prova (X2):** um `UPDATE` direto de `prospect_id` que chegue depois da trava espera e, ao
  confirmar, aponta para o cadastro já anonimizado, porque a FK só confere a chave. Não há escritor assim: só a RPC grava
  essa coluna, e ela não tem esse caso.

**Prova.** `db/test-expurgo-corrida-prospect.sh`, 21 asserts, em `C` e `pt_BR.UTF-8`, no núcleo do CI. H0 reproduz os defeitos
com o corpo anterior; sete sabotagens têm o retrato exato esperado; sem concorrência, retorno e estado são idênticos.

**Revisão independente (Codex): aprovado com ajustes**, sem P0 nem P1. O corpo não mudou. Os ajustes foram na prova:

- L1 dizia "não espera" e passava com quem esperava: a sessão que segurava a trava a soltava ao ser esperada. Agora L1 só solta
  por sinal, e L2 cobre o apagamento.
- X1 passou a provar que a RPC esperou; o retrato mostra a que cadastro cada ligação aponta; D1 e D2 rodam as noites seguintes;
  e a TRAVA da migration ganhou sabotagem própria (S5, S6).

Riscos aceitos, nenhum com caso real:

- **Os dois impasses reproduzidos acabaram, não todo `40P01` possível.** Restam uma janela estreitíssima dentro do Postgres
  (deduzida do código, não reproduzida) e quem marcar retenção em várias tabelas numa só transação (anterior a esta mudança).
- Uma ligação ocupada às 04:40 em todas as noites nunca seria expurgada. As travas de quem escreve nela duram milissegundos.
