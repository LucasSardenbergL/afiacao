import { useEffect } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { Crown } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent } from '@/components/ui/card';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { EmptyState } from '@/components/EmptyState';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { useDisplayAccess } from '@/hooks/useDisplayAccess';
import { track } from '@/lib/analytics';
import { desatualizado, estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { formatMes, hojeSP, mesAtualSP } from '@/lib/prime/competencia';
import {
  extratoCongelado,
  formatMultiplo,
  multiploDaMensalidade,
  type ResumoExtratoCliente,
} from '@/lib/prime/extrato-cliente';
import { formatBRL, formatData } from '@/lib/prime/format';
import { usePrimeExtratoCliente } from '@/queries/usePrimeCliente';
import { PRIME_STATUS_CLASSES, PRIME_STATUS_LABEL, type PrimeExtratoMensal } from '@/types/prime';

/**
 * /prime — extrato mensal do assinante Prime Colacor (spec 2026-07-09 §7, PR-3).
 *
 * Honestidade (spec §7 "Honestidade embutida" + fold Codex): a mensalidade é "contratada", NUNCA
 * "você pagou" (não há fato de pagamento na v1); mês sem lançamento não vira R$ 0 nem "0 dentes";
 * o valor é "dos benefícios registrados" (afiação a preço de tabela + desconto concedido), e a tela
 * diz isso. Sensor de uso: `navegacao.rota_servida` no ledger (PageViewTracker) — leitura em
 * db/sensor-prime-extrato.sql, com os assinantes como denominador.
 */
export default function Prime() {
  const navigate = useNavigate();
  const { displayIsStaff } = useDisplayAccess();
  const query = usePrimeExtratoCliente();
  const estado = estadoDeLeitura(query);
  const temDado = query.data !== undefined;
  const avisoDesatualizado = desatualizado(query, temDado);

  const resumo = query.data?.resumo ?? null;
  const nLinhas = resumo?.historico.length ?? 0;
  const statusTelemetria = resumo?.contrato.status ?? 'sem_assinatura';
  useEffect(() => {
    if (estado === 'pronta') track('prime.extrato_aberto', { linhas: nLinhas, status: statusTelemetria });
  }, [estado, nLinhas, statusTelemetria]);

  if (!temDado && naoConsegui(estado)) {
    return (
      <Moldura>
        <Cabecalho />
        <AvisoLeituraFalhou oque="o seu extrato Prime" estado={estado} variante="bloco" />
      </Moldura>
    );
  }

  if (!temDado) {
    return (
      <Moldura>
        <PageSkeleton variant="detail" />
      </Moldura>
    );
  }

  const aviso = avisoDesatualizado && (
    <div className="mb-4">
      <AvisoLeituraFalhou oque="o seu extrato Prime (mostrando a última leitura)" estado={avisoDesatualizado} />
    </div>
  );

  if (!resumo) {
    return (
      <Moldura>
        <Cabecalho />
        {aviso}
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

  return (
    <Moldura>
      <Cabecalho status={resumo.contrato.status} />
      {aviso}
      {resumo.atual ? (
        <MesEmDestaque linha={resumo.atual} />
      ) : (
        <SemMesAinda inicio={resumo.contrato.data_inicio} />
      )}
      {resumo.historico.length > 0 && <Historico resumo={resumo} truncado={query.data?.truncado ?? false} />}
      <p className="mt-4 text-xs text-muted-foreground">
        Valor dos benefícios registrados = afiação pelo preço de tabela (o que custaria sem o Prime) + desconto
        concedido em abrasivos. A mensalidade mostrada é a contratada; o extrato não confirma pagamento.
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

/** Contrato existe mas a view ainda não tem mês dele (início futuro) — nunca "não é assinante". */
function SemMesAinda({ inicio }: { inicio: string }) {
  const futuro = inicio > hojeSP();
  return (
    <Card>
      <CardContent className="p-4 text-sm" data-testid="prime-sem-mes">
        {futuro
          ? `Sua assinatura começa em ${formatData(inicio)}. O extrato aparece a partir desse mês.`
          : 'Ainda não há mês no extrato desta assinatura.'}
      </CardContent>
    </Card>
  );
}

function textoCongelado(linha: PrimeExtratoMensal): string {
  const mes = formatMes(linha.competencia);
  return linha.status === 'suspensa'
    ? `Assinatura suspensa: o extrato vai até ${mes}. Ao reativar, os meses da pausa voltam a aparecer no histórico.`
    : `Assinatura cancelada: ${mes} é o último mês do extrato.`;
}

function MesEmDestaque({ linha }: { linha: PrimeExtratoMensal }) {
  const congelado = extratoCongelado(linha.status);
  const ehMesCorrente = linha.competencia === mesAtualSP();
  const titulo =
    ehMesCorrente && !congelado
      ? `Este mês · ${formatMes(linha.competencia)}`
      : `Último mês do extrato · ${formatMes(linha.competencia)}`;
  const multiplo = multiploDaMensalidade(linha);
  const semLancamento = linha.n_registros === 0;

  return (
    <Card>
      <CardContent className="p-4 space-y-4">
        <p className="text-sm text-muted-foreground">{titulo}</p>
        {congelado && (
          <p className="text-sm text-status-warning" data-testid="prime-congelado">
            {textoCongelado(linha)}
          </p>
        )}
        {semLancamento && (
          <p className="text-sm text-muted-foreground" data-testid="prime-sem-lancamento">
            Nenhum uso registrado neste mês.
          </p>
        )}

        <div>
          <p className="text-sm text-muted-foreground">Afiação — dentes restantes</p>
          <p className="text-3xl font-semibold tabular-nums">
            {linha.dentes_restantes}
            <span className="text-base font-normal text-muted-foreground"> de {linha.franquia_total}</span>
          </p>
          <p className="text-sm text-muted-foreground" data-testid="prime-dentes-usados">
            {linha.dentes_usados === null ? 'Nenhuma afiação registrada' : `${linha.dentes_usados} dentes usados`}
            {linha.dentes_bonus !== null && ` · +${linha.dentes_bonus} de bônus`}
          </p>
          {linha.dentes_excedentes > 0 && (
            <p className="text-sm text-status-warning" data-testid="prime-excedente">
              {linha.dentes_excedentes} dentes além da franquia (faturados à parte)
            </p>
          )}
        </div>

        <div className="grid grid-cols-2 gap-3">
          <div>
            <p className="text-xs text-muted-foreground">Valor dos benefícios registrados</p>
            <p className="text-lg font-semibold tabular-nums" data-testid="prime-monetizado">
              {linha.monetizado_total === null ? 'Nenhum registrado' : formatBRL(linha.monetizado_total)}
            </p>
          </div>
          <div>
            <p className="text-xs text-muted-foreground">Mensalidade contratada</p>
            <p className="text-lg font-semibold tabular-nums">{formatBRL(linha.mensalidade_contratada)}</p>
          </div>
        </div>
        {multiplo !== null && (
          <p className="text-sm" data-testid="prime-multiplo">
            Equivale a <strong>{formatMultiplo(multiplo)}</strong> a mensalidade contratada.
          </p>
        )}
        {linha.usos_operacionais > 0 && (
          <p className="text-sm text-muted-foreground" data-testid="prime-usos-operacionais">
            {linha.usos_operacionais === 1
              ? '1 benefício de serviço usado (coleta, prioridade ou atendimento técnico)'
              : `${linha.usos_operacionais} benefícios de serviço usados (coleta, prioridade ou atendimento técnico)`}
          </p>
        )}
      </CardContent>
    </Card>
  );
}

function Historico({ resumo, truncado }: { resumo: ResumoExtratoCliente; truncado: boolean }) {
  return (
    <section className="mt-6" aria-labelledby="prime-historico">
      <h2 id="prime-historico" className="text-sm font-medium text-muted-foreground mb-2">
        Histórico
      </h2>
      <Card>
        <CardContent className="p-0 divide-y divide-border">
          {resumo.historico.map((l) => (
            <LinhaHistorico
              key={`${l.assinatura_id}-${l.competencia}`}
              linha={l}
              contratoDesde={resumo.variosContratos ? resumo.inicioDoContrato[l.assinatura_id] : undefined}
            />
          ))}
        </CardContent>
      </Card>
      {truncado && (
        <p className="mt-2 text-xs text-muted-foreground" data-testid="prime-truncado">
          Há meses mais antigos que não aparecem aqui. Peça o extrato completo à sua vendedora.
        </p>
      )}
    </section>
  );
}

function resumoDoMes(l: PrimeExtratoMensal): string {
  if (l.n_registros === 0) return 'Nenhum uso registrado';
  if (l.dentes_usados === null) return 'Nenhuma afiação registrada';
  return `${l.dentes_usados} de ${l.franquia_total} dentes`;
}

function LinhaHistorico({ linha, contratoDesde }: { linha: PrimeExtratoMensal; contratoDesde?: string }) {
  return (
    <div className="flex items-center justify-between gap-3 px-4 py-3 text-sm">
      <div>
        <p className="font-medium">{formatMes(linha.competencia)}</p>
        <p className="text-muted-foreground">{resumoDoMes(linha)}</p>
        {contratoDesde && (
          <p className="text-xs text-muted-foreground">contrato desde {formatData(contratoDesde)}</p>
        )}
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
