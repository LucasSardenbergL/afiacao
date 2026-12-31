import { format, isSameDay } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { CalendarClock, Calculator, Store } from 'lucide-react';
import { proximaRodadaMotor, rodadaNaoRegistrada, portalSayerlackFechado, reaberturaPortal, comprasPausadas, soSayerlackNoCalculo, sabadoSoSayerlack } from './ciclo-agenda';
import type { Leitura } from './contadores';

const hhmm = (d: Date) => format(d, 'HH:mm', { locale: ptBR });

/** "há 20 min" / "há 3 h" / "há 2 d" — curto e sem arredondar para "agora". */
function ha(iso: string, agora: Date): string {
  const min = Math.max(0, Math.floor((agora.getTime() - Date.parse(iso)) / 60_000));
  if (min < 60) return `há ${min} min`;
  const h = Math.floor(min / 60);
  return h < 24 ? `há ${h} h` : `há ${Math.floor(h / 24)} d`;
}

const ITEM = 'inline-flex items-center gap-1 text-xs';

/**
 * Estado do ciclo no cabeçalho (substitui o "Ciclo finalizado" de horário fixo): último cálculo das sugestões (dado:
 * `reposicao_motor_run`), próxima rodada automática (agenda do cron, conferida contra o dado) e a pausa
 * de compras do fim de semana, que é a janela do portal Sayerlack. Puro de apresentação: recebe o "agora".
 */
export function StatusCiclo({ ultimoCalculo, agora }: { ultimoCalculo: Leitura<string | null>; agora: Date }) {
  const proxima = proximaRodadaMotor(agora);
  const naoRegistrada = ultimoCalculo.estado === 'ok' ? rodadaNaoRegistrada(agora, ultimoCalculo.valor) : null;
  const fechado = portalSayerlackFechado(agora);
  const reabre = reaberturaPortal(agora);
  const iso = ultimoCalculo.estado === 'ok' ? ultimoCalculo.valor : null;
  const pausadas = comprasPausadas(iso);
  const soSayerlack = soSayerlackNoCalculo(iso);
  const sabadoCedo = sabadoSoSayerlack(agora);
  const volta = reabre ? proximaRodadaMotor(reabre) : null;

  return (
    <div className="flex flex-wrap items-center gap-x-4 gap-y-1" data-testid="status-ciclo">
      <span
        className={`${ITEM} ${ultimoCalculo.estado === 'sem_leitura' || naoRegistrada ? 'text-status-warning' : 'text-muted-foreground'}`}
        data-testid="status-ciclo-calculo"
        title={iso ? `Último cálculo do motor: ${format(new Date(iso), "dd/MM 'às' HH:mm:ss", { locale: ptBR })}` : undefined}
      >
        <Calculator className="h-3.5 w-3.5" aria-hidden />
        {ultimoCalculo.estado === 'carregando' ? 'Último cálculo: …'
          : ultimoCalculo.estado !== 'ok' ? 'Último cálculo: sem leitura'
          : iso ? `Último cálculo ${ha(iso, agora)} · ${format(new Date(iso), 'dd/MM HH:mm', { locale: ptBR })}`
          : 'Último cálculo: nenhum registrado'}
      </span>
      <span className={`${ITEM} ${naoRegistrada ? 'text-status-warning' : 'text-muted-foreground'}`} data-testid="status-ciclo-proxima">
        <CalendarClock className="h-3.5 w-3.5" aria-hidden />
        Próxima rodada automática: {isSameDay(proxima, agora) ? hhmm(proxima) : `amanhã ${hhmm(proxima)}`}
        {naoRegistrada ? ` · a das ${hhmm(naoRegistrada)} não registrou` : ''}
      </span>
      <span className={`${ITEM} ${fechado || pausadas || soSayerlack || sabadoCedo ? 'text-status-warning' : 'text-muted-foreground'}`} data-testid="status-ciclo-portal">
        <Store className="h-3.5 w-3.5" aria-hidden />
        {fechado
          ? pausadas
            ? `Compras pausadas no fim de semana — novo cálculo ${volta ? format(volta, "EEE HH:mm", { locale: ptBR }) : 'na segunda'}`
            : `Portal Sayerlack fechado${reabre ? ` até ${format(reabre, "EEE HH:mm", { locale: ptBR })}` : ''} — sem sugestão nova`
          : sabadoCedo ? 'Sábado: só a Sayerlack, até 12h — os outros fornecedores voltam na segunda'
          : pausadas || soSayerlack ? 'Compras voltam no próximo cálculo'
          : 'Portal Sayerlack aberto'}
      </span>
    </div>
  );
}
