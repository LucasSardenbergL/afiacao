import { useEffect, useMemo } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { Crown } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { EmptyState } from '@/components/EmptyState';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { useDisplayAccess } from '@/hooks/useDisplayAccess';
import { track } from '@/lib/analytics';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { formatMes, mesAtualSP } from '@/lib/prime/competencia';
import {
  extratoCongelado,
  formatMultiplo,
  multiploDaMensalidade,
  resumirExtratoCliente,
} from '@/lib/prime/extrato-cliente';
import { formatBRL } from '@/lib/prime/format';
import { usePrimeExtratoCliente } from '@/queries/usePrimeCliente';
import { PRIME_STATUS_CLASSES, PRIME_STATUS_LABEL, type PrimeExtratoMensal } from '@/types/prime';

/**
 * /prime — extrato mensal do assinante Prime Colacor (spec 2026-07-09 §7, PR-3).
 *
 * Honestidade (spec §7 "Honestidade embutida" + fold Codex): a mensalidade é "contratada", NUNCA
 * "você pagou" (não há fato de pagamento na v1); mês sem lançamento é "sem uso registrado", nunca
 * R$ 0 nem "0 dentes"; os valores são de TABELA (o que custaria sem o Prime), e a tela diz isso.
 * Sensor de uso: `navegacao.rota_servida` no ledger (PageViewTracker) — leitura em
 * db/sensor-prime-extrato.sql, com os assinantes como denominador.
 */
export default function Prime() {
  const navigate = useNavigate();
  const { displayIsStaff } = useDisplayAccess();
  const query = usePrimeExtratoCliente();
  const estado = estadoDeLeitura(query);
  const resumo = useMemo(() => (query.data ? resumirExtratoCliente(query.data) : null), [query.data]);

  const pronto = estado === 'pronta';
  const nMeses = query.data?.length ?? 0;
  const statusAtual = resumo?.atual.status ?? 'sem_assinatura';
  useEffect(() => {
    if (pronto) track('prime.extrato_aberto', { meses: nMeses, status: statusAtual });
  }, [pronto, nMeses, statusAtual]);

  if (estado === 'carregando' || estado === 'desabilitada') {
    return (
      <Moldura>
        <PageSkeleton variant="detail" />
      </Moldura>
    );
  }

  if (naoConsegui(estado)) {
    return (
      <Moldura>
        <Cabecalho />
        <AvisoLeituraFalhou oque="o seu extrato Prime" estado={estado} variante="bloco" />
      </Moldura>
    );
  }

  if (!resumo) {
    return (
      <Moldura>
        <Cabecalho />
        <EmptyState
          tone="friendly"
          icon={Crown}
          title="Você ainda não é assinante Prime"
          description="O Prime Colacor inclui uma franquia mensal de afiação, coleta e devolução na rota e prioridade no atendimento. Fale com a sua vendedora para saber se a sua empresa pode participar."
          actionLabel="Falar com o suporte"
          onAction={() => navigate('/support')}
        />
        {displayIsStaff && <AvisoStaff />}
      </Moldura>
    );
  }

  const { atual, historico } = resumo;
  return (
    <Moldura>
      <Cabecalho status={atual.status} />
      <MesEmDestaque linha={atual} />
      <section className="mt-6" aria-labelledby="prime-historico">
        <h2 id="prime-historico" className="text-sm font-medium text-muted-foreground mb-2">
          Histórico
        </h2>
        <Card>
          <CardContent className="p-0 divide-y divide-border">
            {historico.map((l) => (
              <LinhaHistorico key={`${l.assinatura_id}-${l.competencia}`} linha={l} />
            ))}
          </CardContent>
        </Card>
      </section>
      <p className="mt-4 text-xs text-muted-foreground">
        Valores pelo preço de tabela — o que esses serviços custariam sem o Prime. A mensalidade mostrada é a
        contratada; o extrato não confirma pagamento.
      </p>
      {displayIsStaff && <AvisoStaff />}
    </Moldura>
  );
}

function Moldura({ children }: { children: React.ReactNode }) {
  return (
    <div className="min-h-screen bg-background pb-24">
      <main className="pt-16 px-4 max-w-lg mx-auto">{children}</main>
    </div>
  );
}

function Cabecalho({ status }: { status?: PrimeExtratoMensal['status'] }) {
  return (
    <header className="mb-4 flex items-center justify-between gap-3">
      <div className="flex items-center gap-2">
        <Crown className="h-5 w-5 text-muted-foreground" aria-hidden />
        <h1 className="font-display text-2xl font-semibold">Prime Colacor</h1>
      </div>
      {status && <Badge className={PRIME_STATUS_CLASSES[status]}>{PRIME_STATUS_LABEL[status]}</Badge>}
    </header>
  );
}

function MesEmDestaque({ linha }: { linha: PrimeExtratoMensal }) {
  const congelado = extratoCongelado(linha);
  const ehMesCorrente = linha.competencia === mesAtualSP();
  const titulo = ehMesCorrente && !congelado ? `Este mês · ${formatMes(linha.competencia)}` : `Último mês do extrato · ${formatMes(linha.competencia)}`;
  const multiplo = multiploDaMensalidade(linha);

  return (
    <Card>
      <CardContent className="p-4 space-y-4">
        <p className="text-sm text-muted-foreground">{titulo}</p>
        {congelado && (
          <p className="text-sm text-status-warning" data-testid="prime-congelado">
            {linha.status === 'suspensa'
              ? 'Assinatura suspensa: a franquia e o extrato estão parados neste mês até a reativação.'
              : 'Assinatura cancelada: este é o último mês do extrato.'}
          </p>
        )}

        <div>
          <p className="text-sm text-muted-foreground">Afiação — dentes restantes</p>
          <p className="text-3xl font-semibold tabular-nums">
            {linha.dentes_restantes}
            <span className="text-base font-normal text-muted-foreground"> de {linha.franquia_total}</span>
          </p>
          <p className="text-sm text-muted-foreground" data-testid="prime-dentes-usados">
            {linha.dentes_usados === null ? 'Sem uso registrado neste mês' : `${linha.dentes_usados} dentes usados`}
            {linha.dentes_bonus !== null && ` · +${linha.dentes_bonus} de bônus`}
          </p>
          {linha.dentes_excedentes > 0 && (
            <p className="text-sm text-status-warning">{linha.dentes_excedentes} dentes além da franquia</p>
          )}
        </div>

        <div className="grid grid-cols-2 gap-3">
          <div>
            <p className="text-xs text-muted-foreground">Valor de tabela recebido</p>
            <p className="text-lg font-semibold tabular-nums" data-testid="prime-monetizado">
              {linha.monetizado_total === null ? 'Sem uso registrado' : formatBRL(linha.monetizado_total)}
            </p>
          </div>
          <div>
            <p className="text-xs text-muted-foreground">Mensalidade contratada</p>
            <p className="text-lg font-semibold tabular-nums">{formatBRL(linha.mensalidade_contratada)}</p>
          </div>
        </div>
        {multiplo !== null && (
          <p className="text-sm" data-testid="prime-multiplo">
            Você recebeu <strong>{formatMultiplo(multiplo)}</strong> o valor da mensalidade contratada.
          </p>
        )}
        {linha.usos_operacionais > 0 && (
          <p className="text-sm text-muted-foreground">
            {linha.usos_operacionais === 1
              ? '1 benefício de serviço usado (coleta, prioridade ou atendimento técnico)'
              : `${linha.usos_operacionais} benefícios de serviço usados (coleta, prioridade ou atendimento técnico)`}
          </p>
        )}
      </CardContent>
    </Card>
  );
}

function LinhaHistorico({ linha }: { linha: PrimeExtratoMensal }) {
  return (
    <div className="flex items-center justify-between gap-3 px-4 py-3 text-sm">
      <div>
        <p className="font-medium">{formatMes(linha.competencia)}</p>
        <p className="text-muted-foreground">
          {linha.dentes_usados === null ? 'Sem uso registrado' : `${linha.dentes_usados} de ${linha.franquia_total} dentes`}
        </p>
      </div>
      <div className="text-right">
        <p className="tabular-nums">{linha.monetizado_total === null ? '—' : formatBRL(linha.monetizado_total)}</p>
        <p className="text-xs text-muted-foreground tabular-nums">
          contratada {formatBRL(linha.mensalidade_contratada)}
        </p>
      </div>
    </div>
  );
}

function AvisoStaff() {
  return (
    <p className="mt-6 text-xs text-muted-foreground">
      Esta é a visão do cliente. Para gerir assinaturas e registrar uso, abra o{' '}
      <Link to="/admin/prime" className="underline underline-offset-2">
        admin do Prime
      </Link>
      .
    </p>
  );
}
