import { UltimaExecucao } from '@/components/execucoes/UltimaExecucao';
import { useUltimaExecucao } from '@/components/execucoes/useUltimaExecucao';
import { resumoDoMotor } from '@/lib/whatsapp/resumo-motor';
import { cn } from '@/lib/utils';

/** Slug gravado pela edge whatsapp-disparo-rota (ACAO_REGISTRO). */
const ACAO = 'whatsapp.disparo_rota';

/** O que o envio automático fez na última execução. O porquê cliente a cliente fica em whatsapp_disparo_rota_log (só master). */
export function ResumoMotorRota() {
  const { data: execucao } = useUltimaExecucao(ACAO);
  const terminou = execucao?.status === 'sucesso';
  const resumo = terminou ? resumoDoMotor(execucao.detalhes) : null;
  return (
    <div className="flex flex-wrap items-center gap-x-2 text-xs">
      <UltimaExecucao acao={ACAO} titulo="Envio automático" />
      {terminou && (
        <span className={cn(resumo?.atencao ? 'text-status-warning' : 'text-muted-foreground')}>
          {resumo?.texto ?? 'resultado ilegível — avise a gestão'}
        </span>
      )}
    </div>
  );
}
