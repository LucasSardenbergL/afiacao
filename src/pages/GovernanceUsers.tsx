import { useAuth } from '@/contexts/AuthContext';
import { useCommercialRole, CommercialRole } from '@/hooks/useCommercialRole';
import { useAuthzContract } from '@/hooks/useAuthzContract';
import { supabase } from '@/integrations/supabase/client';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Skeleton } from '@/components/ui/skeleton';
import { toast } from 'sonner';
import { avisarMudancaPermissao, exigirAutor, registrarMudancaPermissao } from '@/lib/governanca/registro-permissao';
import { Shield, Users, History } from 'lucide-react';
import { RadarEmailSemanalCard } from '@/components/governanca/RadarEmailSemanalCard';
import { DesligarFuncionarioDialog } from '@/components/governanca/DesligarFuncionarioDialog';

const ROLE_LABELS: Record<string, string> = {
  operacional: 'Operacional',
  gerencial: 'Gerencial',
  estrategico: 'Estratégico',
  super_admin: 'Super Admin',
};

const ROLE_COLORS: Record<string, string> = {
  operacional: 'bg-blue-500/10 text-blue-700 border-blue-500/30',
  gerencial: 'bg-purple-500/10 text-purple-700 border-purple-500/30',
  estrategico: 'bg-amber-500/10 text-amber-700 border-amber-500/30',
  super_admin: 'bg-red-500/10 text-red-700 border-red-500/30',
};

/**
 * 🔐 Papéis que dependem da matriz de capability (E1 #1424 → E2/FU4, spec 2026-07-18).
 *
 * Enquanto o banco estava no contrato v1, estes papéis acionavam `pode_ver_carteira_completa` —
 * um gate único sobre 64 policies em 34 tabelas: conceder qualquer um deles entregava ESCRITA em
 * `cliente_tier_preco` (preço) e `venda_excecao_credito` (crédito) e LEITURA de `cmc_ledger`
 * (custo) de uma vez. Por isso a E1 os desabilitou aqui.
 *
 * Com o contrato v2 aplicado, cada recurso tem capability própria: `gerencial` não carrega mais
 * preço/crédito/custo/compras, e `estrategico` ganha custo mas não escrita de preço. A trava sai —
 * mas SÓ quando o banco confirma a v2 (`useAuthzContract`), nunca por constante no código: no
 * Lovable a migration é manual e falha em silêncio, e destravar sem ela reabriria o furo.
 */
const PAPEIS_DEPENDENTES_DA_MATRIZ: readonly CommercialRole[] = ['gerencial', 'estrategico', 'super_admin'];

export default function GovernanceUsers() {
  const { user, isAdmin } = useAuth();
  const { isSuperAdmin } = useCommercialRole();
  const { matrizAtiva, loading: loadingContrato } = useAuthzContract();
  const queryClient = useQueryClient();

  // Fetch all employees with profiles and commercial roles
  const { data: employees, isLoading } = useQuery({
    queryKey: ['governance-employees'],
    queryFn: async () => {
      // Get all employee profiles
      const { data: profiles, error: pError } = await supabase
        .from('v_perfil_equipe')
        .select('user_id, name, email, is_employee')
        .eq('is_employee', true);
      if (pError) throw pError;

      // Get all commercial roles
      const { data: roles, error: rError } = await supabase
        .from('commercial_roles')
        .select('user_id, commercial_role');
      if (rError) throw rError;

      const roleMap = new Map(roles?.map(r => [r.user_id, r.commercial_role]) || []);

      return (profiles || []).filter((p): p is typeof p & { user_id: string } => p.user_id !== null).map(p => ({
        ...p,
        commercial_role: roleMap.get(p.user_id) || null,
      }));
    },
    enabled: isAdmin || isSuperAdmin,
  });

  // Fetch permission change log
  const { data: changeLog } = useQuery({
    queryKey: ['governance-log'],
    queryFn: async () => {
      const { data, error } = await supabase
        .from('permission_change_log')
        .select('*')
        .order('created_at', { ascending: false })
        .limit(50);
      if (error) throw error;
      return data || [];
    },
    enabled: isAdmin || isSuperAdmin,
  });

  // Mutation to set commercial role
  const setRoleMutation = useMutation({
    mutationFn: async ({ userId, role }: { userId: string; role: CommercialRole }) => {
      // Guarda da E2/FU4: o `disabled` do SelectItem é só a UI — isto barra qualquer outro
      // caller enquanto o BANCO não confirmar a matriz de capability (contrato v2).
      if (!matrizAtiva && PAPEIS_DEPENDENTES_DA_MATRIZ.includes(role)) {
        throw new Error(
          `Atribuir "${ROLE_LABELS[role] ?? role}" está bloqueado: o banco ainda está no contrato de ` +
          `autorização v1, onde este papel concede escrita em preço e crédito e leitura de custo de uma vez ` +
          `(64 policies em 34 tabelas). Aplique a migration da matriz de capability (E2/FU4) e recarregue.`,
        );
      }

      const autor = exigirAutor(user?.id);

      // Upsert commercial role
      const { error } = await supabase
        .from('commercial_roles')
        .upsert({
          user_id: userId,
          commercial_role: role,
          assigned_by: autor,
          updated_at: new Date().toISOString(),
        }, { onConflict: 'user_id' });
      if (error) throw error;

      // Log change
      return registrarMudancaPermissao({
        target_user_id: userId,
        changed_by: autor,
        change_type: 'commercial_role_change',
        new_value: role,
      });
    },
    onSuccess: (registrado) => {
      queryClient.invalidateQueries({ queryKey: ['governance-employees'] });
      queryClient.invalidateQueries({ queryKey: ['governance-log'] });
      avisarMudancaPermissao(registrado, 'Perfil comercial atualizado');
    },
    onError: (e) => toast.error('Erro: ' + e.message),
  });

  if (!isAdmin && !isSuperAdmin) {
    return (
      <div className="flex items-center justify-center h-64">
        <p className="text-muted-foreground">Acesso restrito</p>
      </div>
    );
  }

  if (isLoading) {
    return (
      <div className="space-y-4">
        <Skeleton className="h-8 w-64" />
        {Array.from({ length: 5 }).map((_, i) => <Skeleton key={i} className="h-16" />)}
      </div>
    );
  }

  return (
    <div className="space-y-4">
      <div>
        <h1 className="text-xl font-bold tracking-tight flex items-center gap-2">
          <Shield className="w-5 h-5" />
          Governança — Usuários e Perfis
        </h1>
        <p className="text-sm text-muted-foreground">
          Gerencie perfis comerciais e permissões dos funcionários
        </p>
      </div>

      {/* Employee List */}
      <Card>
        <CardHeader className="pb-2">
          <CardTitle className="text-sm font-semibold flex items-center gap-2">
            <Users className="w-4 h-4" />
            Funcionários ({employees?.length || 0})
          </CardTitle>
        </CardHeader>
        <CardContent>
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead>
                <tr className="border-b">
                  <th className="text-left py-2 font-medium text-muted-foreground">Nome</th>
                  <th className="text-left py-2 font-medium text-muted-foreground">Email</th>
                  <th className="text-center py-2 font-medium text-muted-foreground">Perfil Comercial</th>
                  <th className="text-right py-2 font-medium text-muted-foreground">Ação</th>
                </tr>
              </thead>
              <tbody>
                {employees?.map(emp => (
                  <tr key={emp.user_id} className="border-b border-border/50 hover:bg-muted/50">
                    <td className="py-2 font-medium">{emp.name}</td>
                    <td className="py-2 text-muted-foreground">{emp.email || '—'}</td>
                    <td className="text-center py-2">
                      {emp.commercial_role ? (
                        <Badge variant="outline" className={`text-2xs ${ROLE_COLORS[emp.commercial_role] || ''}`}>
                          {ROLE_LABELS[emp.commercial_role] || emp.commercial_role}
                        </Badge>
                      ) : (
                        <span className="text-muted-foreground">Não definido</span>
                      )}
                    </td>
                    <td className="text-right py-2">
                      <div className="flex items-center justify-end gap-1">
                      <Select
                        value={emp.commercial_role || ''}
                        onValueChange={(v) => setRoleMutation.mutate({ userId: emp.user_id, role: v as CommercialRole })}
                      >
                        <SelectTrigger className="h-7 w-[140px] text-xs">
                          <SelectValue placeholder="Atribuir perfil" />
                        </SelectTrigger>
                        <SelectContent>
                          <SelectItem value="operacional">Operacional</SelectItem>
                          {/* Habilitados só com o contrato v2 no banco (ver PAPEIS_DEPENDENTES_DA_MATRIZ).
                              Desabilitados em vez de omitidos: sumir com eles leria como bug. O rótulo
                              diz o que cada papel concede — promover sem saber foi o risco que originou o FU4. */}
                          <SelectItem value="gerencial" disabled={!matrizAtiva || loadingContrato}>
                            {matrizAtiva ? 'Gerencial — carteira' : 'Gerencial — requer matriz (v2)'}
                          </SelectItem>
                          <SelectItem value="estrategico" disabled={!matrizAtiva || loadingContrato}>
                            {matrizAtiva ? 'Estratégico — carteira + custo' : 'Estratégico — requer matriz (v2)'}
                          </SelectItem>
                          {isSuperAdmin && (
                            <SelectItem value="super_admin" disabled={!matrizAtiva || loadingContrato}>
                              {matrizAtiva ? 'Super Admin — carteira + custo' : 'Super Admin — requer matriz (v2)'}
                            </SelectItem>
                          )}
                        </SelectContent>
                      </Select>
                      <DesligarFuncionarioDialog alvo={emp} equipe={employees ?? []} />
                      </div>
                    </td>
                  </tr>
                ))}
                {employees?.length === 0 && (
                  <tr><td colSpan={4} className="text-center py-6 text-muted-foreground">Nenhum funcionário encontrado</td></tr>
                )}
              </tbody>
            </table>
          </div>
        </CardContent>
      </Card>

      {/* Radar D1: e-mail semanal de leads por pessoa + envio automático (só master; o card some para o resto) */}
      <RadarEmailSemanalCard />

      {/* Change Log */}
      <Card>
        <CardHeader className="pb-2">
          <CardTitle className="text-sm font-semibold flex items-center gap-2">
            <History className="w-4 h-4" />
            Log de Alterações
          </CardTitle>
        </CardHeader>
        <CardContent>
          <div className="space-y-2">
            {changeLog?.map(log => (
              <div key={log.id} className="flex items-center justify-between text-xs border-b border-border/50 py-2">
                <div>
                  <span className="font-mono">{log.target_user_id.slice(0, 8)}...</span>
                  <span className="mx-2 text-muted-foreground">→</span>
                  <Badge variant="outline" className="text-2xs">{log.new_value}</Badge>
                </div>
                <span className="text-muted-foreground">
                  {new Date(log.created_at).toLocaleDateString('pt-BR')} {new Date(log.created_at).toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' })}
                </span>
              </div>
            ))}
            {(!changeLog || changeLog.length === 0) && (
              <p className="text-sm text-muted-foreground text-center py-4">Nenhuma alteração registrada</p>
            )}
          </div>
        </CardContent>
      </Card>
    </div>
  );
}
