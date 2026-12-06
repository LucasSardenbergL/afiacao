import { useMemo } from 'react';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { fmtInstanteSP } from '@/lib/reposicao/corantes-helpers';
import {
  fmtLitros,
  porqueSemDesvio,
  rotuloEstado,
  rotuloLado,
  rotuloVeredito,
  textoAgregado,
  ultimoAgregado,
  ultimoParPorWp,
  type EstadoPar,
  type Veredito,
} from '@/lib/reposicao/corantes-conciliacao';
import { useConciliacaoCorantes } from './useConciliacaoCorantes';

const COR_ESTADO: Record<EstadoPar, string> = {
  primeira_contagem: 'text-muted-foreground',
  desconhecido: 'text-status-warning',
  nao_medido: 'text-muted-foreground',
  coerente: 'text-status-success',
  exige_conciliacao: 'text-status-error',
};

const COR_VEREDITO: Record<Veredito, string> = {
  passa: 'border-status-success/40 text-status-success',
  reprova: 'border-status-error/40 text-status-error',
  nao_medido: 'border-border text-muted-foreground',
};

/**
 * Sensor contado × estimado (giro de corante Fase 2, §9): o último desvio e veredito por WP e o aviso agregado da
 * última contagem. Não decide a compra: pede conciliação e mostra deriva. WP sem par aparece com o motivo, nunca 0.
 */
export function ConciliacaoCorantes({ wps }: { wps: { tint_corante_id: string; wp_codigo: string }[] }) {
  const { dados, query } = useConciliacaoCorantes();
  const estado = estadoDeLeitura(query);
  const ultimos = useMemo(() => (dados ? ultimoParPorWp(dados.pares) : null), [dados]);
  const agregado = useMemo(() => (dados ? ultimoAgregado(dados.agregados) : null), [dados]);

  if (naoConsegui(estado)) return <AvisoLeituraFalhou oque="o sensor contado × estimado" estado={estado} testId="aviso-conciliacao-falhou" />;
  if (estado !== 'pronta' || ultimos === null) return <PageSkeleton variant="list" />;

  return (
    <section className="space-y-2" aria-labelledby="conciliacao-corantes-titulo">
      <h3 id="conciliacao-corantes-titulo" className="text-sm font-medium">
        Contado × estimado
      </h3>
      {agregado === null ? (
        <p className="rounded-md border px-3 py-2 text-sm text-muted-foreground" data-testid="conciliacao-aviso">
          Nenhuma contagem registrada ainda. O sensor começa na 2ª contagem de cada WP.
        </p>
      ) : (
        <p className={`rounded-md border px-3 py-2 text-sm ${COR_VEREDITO[agregado.veredito]}`} data-testid="conciliacao-aviso">
          <strong>Contagem de {fmtInstanteSP(agregado.contadoEm)}: {rotuloVeredito(agregado.veredito)}.</strong>{' '}
          <span className="text-foreground">{textoAgregado(agregado)}</span>
        </p>
      )}
      <div className="overflow-x-auto rounded-md border">
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>WP</TableHead>
              <TableHead>Última contagem</TableHead>
              <TableHead>Estado</TableHead>
              <TableHead className="text-right">Desvio</TableHead>
              <TableHead className="text-right">Tolerância</TableHead>
              <TableHead className="min-w-[16rem]">Leitura</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {wps.map((w) => {
              const p = ultimos.get(w.tint_corante_id);
              return (
                <TableRow key={w.tint_corante_id} data-testid={`conciliacao-${w.wp_codigo}`}>
                  <TableCell className="font-medium">{w.wp_codigo}</TableCell>
                  <TableCell>{p ? fmtInstanteSP(p.contadoEm) : '—'}</TableCell>
                  <TableCell className={p ? COR_ESTADO[p.estado] : 'text-muted-foreground'}>
                    {p ? rotuloEstado(p.estado) : 'Sem contagem'}
                  </TableCell>
                  <TableCell className="text-right tabular-nums">{p ? fmtLitros(p.desvioMl, true) : '—'}</TableCell>
                  <TableCell className="text-right tabular-nums">{p ? fmtLitros(p.toleranciaMl) : '—'}</TableCell>
                  <TableCell className="text-xs text-muted-foreground">
                    {!p
                      ? 'conte este WP na tela de contagem'
                      : p.lado
                        ? rotuloLado(p.lado)
                        : p.desvioMl === null
                          ? porqueSemDesvio(p)
                          : `dentro da tolerância (retirada ${fmtLitros(p.retiradaMl)})`}
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </div>
      <p className="text-xs text-muted-foreground">
        Desvio = contado − (contagem anterior + entradas − dosado). O sensor não muda o pedido: pede conciliação.
      </p>
    </section>
  );
}
