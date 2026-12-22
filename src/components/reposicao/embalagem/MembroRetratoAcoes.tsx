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
      {membro.impedimento ? (
        <p className="text-muted-foreground text-xs">{membro.impedimento}</p>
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
                    : `O último número lido é ${soma === 0 ? 'zero' : numero(soma)}${membro.posicaoLida ? '' : ', sem contar a posição de estoque'}.`}{' '}
                  Se ainda houver unidades na prateleira ou a caminho, a próxima compra pode sair maior do que o necessário.
                </p>
                {!membro.posicaoLida && (
                  <p className="text-status-warning">
                    A posição de estoque não foi lida: seu acesso pode não incluí-la, e pode haver saldo ali. Peça a um
                    gestor para conferir antes de desativar.
                  </p>
                )}
                {membro.pedidosRecentes && (
                  <p className="text-status-warning">
                    Há {numero(membro.pedidosRecentes.quantidade)} embalagem(ns) em pedidos de compra dos últimos 90 dias, o
                    último de {membro.pedidosRecentes.ultimoEm.split('-').reverse().join('/')}. Confira se já chegaram: o
                    motor deixa de contar o que estiver a caminho.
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
