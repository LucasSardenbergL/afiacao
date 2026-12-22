import { Link } from 'react-router-dom';
import { descreverMotivo } from '@/lib/reposicao/membro-embalagem-retrato';
import { useMembrosRetrato } from '../embalagem/useMembrosRetrato';

/** Grupo fora da compra por número velho de um equivalente: aponta QUAL embalagem e leva à tela que resolve. */
export function AvisoGrupoRetratoAntigo({ empresa, ancoras }: { empresa: string; ancoras: string[] }) {
  const { data: membros, isError } = useMembrosRetrato(empresa, ancoras.length > 0);
  if (ancoras.length === 0) return null;

  const grupos = new Set((membros ?? []).filter((m) => ancoras.includes(m.sku_codigo_omie)).map((m) => m.grupo_id));
  const culpados = (membros ?? []).filter((m) => grupos.has(m.grupo_id) && m.diagnostico.motivo != null);

  return (
    <div className="mb-2 text-sm space-y-1">
      <p>
        <strong>Grupo com retrato antigo:</strong> uma embalagem equivalente tem um número de estoque que o sync parou
        de renovar. O grupo fica fora da compra até isso ser resolvido. Se ela saiu do Omie, desative-a em{' '}
        <Link className="underline" to="/admin/reposicao/embalagem">Embalagem econômica</Link>. Se ainda é usada, corrija
        no Omie o cadastro ou a quantidade do saldo ou do pedido de compra aberto.
      </p>
      {isError ? (
        <p className="text-status-warning text-xs">Não foi possível ler qual embalagem travou o grupo. Recarregue a página.</p>
      ) : membros && (culpados.length > 0 ? (
        <ul className="list-disc pl-5 space-y-0.5">
          {culpados.map((m) => (
            <li key={m.sku_codigo_omie}>
              {m.descricao} <span className="text-muted-foreground font-mono text-xs">· {m.sku_codigo_omie}</span>:{' '}
              {descreverMotivo(m.diagnostico)}
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-muted-foreground text-xs">
          Nenhuma embalagem aparece com número antigo agora: ela pode já ter sido corrigida, ou seu acesso não mostra a
          posição de estoque. Recalcule para confirmar.
        </p>
      ))}
    </div>
  );
}
