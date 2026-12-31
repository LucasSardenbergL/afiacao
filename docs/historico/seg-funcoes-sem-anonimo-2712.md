# 22 funções que gravam estavam abertas a quem não faz login (2026-12-27)

**Achado:** o revisor do #4874 viu `gerar_pedidos_sugeridos_ciclo` executável por `anon`. Medida a classe em produção,
eram 22 funções `VOLATILE` e `SECURITY INVOKER` de `public`, todas com o mesmo ACL.

**Por que escaparam:** as varreduras anteriores miravam `SECURITY DEFINER`, que fura a RLS. Estas são `INVOKER`: a RLS
das tabelas ainda vale para o anônimo, então o risco era menor, não zero.

**Causa:** função criada em `public` recebe EXECUTE por dois caminhos, PUBLIC e o grant nominal de `anon` dado pelo
default privilege do Supabase. Fechar exige os dois (`FROM PUBLIC, anon`).

**Correção:** migration `20261227180000`, só permissão, nenhum corpo recriado. Prova: `db/test-seg-funcoes-sem-anonimo.sh`.
As 22 entraram em `AUTHZ_FUNCOES_FECHADAS` e `ACL_ONLY_INTERNAL`: um `DROP`+`CREATE` que reabra o acesso, ou uma
que vire `SECURITY DEFINER`, reprova no `authz:check`.

**Efeito colateral:** papéis que só executavam por PUBLIC, como `claude_ro` (o `psql-ro`), também perdem o acesso.

**Ficou de fora:** `get_public_tool_history(uuid)`, pública de propósito, e 29 funções abertas a `anon` que não são
`VOLATILE` (só leitura, também `INVOKER`).

**Consulta para medir de novo** (esperado: 0 linhas):

```sql
SELECT p.oid::regprocedure FROM pg_proc p
WHERE pronamespace = 'public'::regnamespace AND prokind = 'f' AND provolatile = 'v' AND NOT prosecdef
  AND prorettype <> 'trigger'::regtype AND has_function_privilege('anon', p.oid, 'EXECUTE')
  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e');
```
