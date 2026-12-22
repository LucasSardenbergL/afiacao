import { useState } from 'react';
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription,
  AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from '@/components/ui/alert-dialog';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { descreverMotivo } from '@/lib/reposicao/membro-embalagem-retrato';
import { useDesativarMembro, type MembroRetrato } from './useMembrosRetrato';

const numero = (v: number) => v.toLocaleString('pt-BR', { maximumFractionDigits: 2 });

/** Situação do membro (inativo, número velho) e a ação de tirá-lo do grupo. Sem nada a dizer, não aparece. */
export function MembroRetratoAcoes({ empresa, membro, podeAgir }: { empresa: string; membro: MembroRetrato; podeAgir: boolean }) {
  const [aberto, setAberto] = useState(false);
  const desativar = useDesativarMembro(empresa);
  const motivo = descreverMotivo(membro.diagnostico);
  if (!membro.inativoNoOmie && !motivo) return null;
  const soma = membro.diagnostico.somaNoGrupo;

  return (
    <div className="mt-2 space-y-1">
      <div className="flex flex-wrap items-center gap-2">
        {membro.inativoNoOmie && <Badge variant="outline">inativo no Omie</Badge>}
        {motivo && <span className="text-status-warning text-xs">{motivo}</span>}
      </div>
      {membro.ehBase ? (
        <p className="text-muted-foreground text-xs">Embalagem base do grupo: corrija o cadastro no Omie.</p>
      ) : podeAgir && (
        <Button variant="outline" size="sm" onClick={() => setAberto(true)} disabled={desativar.isPending}>
          {desativar.isPending ? 'Desativando…' : 'Desativar no grupo'}
        </Button>
      )}
      <AlertDialog open={aberto} onOpenChange={setAberto}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>Desativar {membro.descricao} no grupo?</AlertDialogTitle>
            <AlertDialogDescription asChild>
              <div className="space-y-2">
                <p>
                  O motor de compra deixa de contar o estoque desta embalagem no grupo.{' '}
                  {soma == null
                    ? 'Não há estoque lido para ela.'
                    : soma === 0
                      ? 'O último número lido é zero.'
                      : `O último número lido é ${numero(soma)}.`}{' '}
                  Se ainda houver unidades na prateleira ou a caminho, a próxima compra pode sair maior do que o necessário.
                </p>
                {membro.catalogoAtivo && (
                  <p className="text-status-warning">
                    Ela ainda está ativa no catálogo: o cadastro automático diário pode colocá-la de volta. Para valer de
                    vez, inative o produto no Omie.
                  </p>
                )}
                <p>Isto não altera o produto no Omie.</p>
              </div>
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel>Cancelar</AlertDialogCancel>
            <AlertDialogAction onClick={() => desativar.mutate(membro)}>Desativar</AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  );
}
