# Saúde de Dados: o aviso de produto sem família diz qual é o produto (2026-12-22)

O founder viu "1 produto(s) ativo(s) sem família (oben 0 · colacor 1)" e teve de perguntar qual era (P004320, um
pneu cadastrado na Colacor). O e-mail do watchdog já levava a lista; a tela, não.

- `get_data_health()` (só ela, migration `20261222231500`) acrescenta à message a lista de
  `_vendas_familia_ausente_lista_email(10)`, numa linha. O predicado segue num lugar só.
- `_data_health_compute()` não mudou de propósito: a message dele é o fingerprint do watchdog. Com a lista ali, o
  alerta reabriria a cada produto e o e-mail a traria duas vezes.
- `dhv_migracao_nova` (`db/lib/data-health-vivo.sh`) reaplica a cadeia sobre o banco já atualizado. Foi a 1ª
  redefinição de `get_data_health` depois da `20261005150000`, e a PRE dela recusou o corpo novo; a função agora volta
  ao predecessor antes de reaplicar.
