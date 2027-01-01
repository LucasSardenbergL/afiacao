import { History } from "lucide-react";
import { format } from "date-fns";
import { ptBR } from "date-fns/locale";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";
import { cn } from "@/lib/utils";
import { useUltimaExecucao } from "./useUltimaExecucao";
import { rotuloUltimaExecucao } from "./rotulo";

const COR_POR_TOM = {
  muted: "text-muted-foreground",
  andamento: "text-primary",
  erro: "text-status-error",
} as const;

/**
 * Caption "última execução" de um botão de ação global. Par do useMutationComRegistro
 * (ou do registro server-side via _shared/registro-execucao.ts) — mesma acao/slug.
 * Aceita array quando o card tem 2+ botões da mesma família (mostra a mais recente).
 */
export function UltimaExecucao({
  acao, className, titulo,
}: {
  acao: string | string[];
  className?: string;
  /** Nome do carimbo no lugar de "Última execução" (ex.: "Última sincronização manual"), quando a tela tem vários. */
  titulo?: string;
}) {
  const { data: execucao, isLoading } = useUltimaExecucao(acao);
  if (isLoading) return null;

  // `undefined` = ninguém leu (falhou, ou a busca está pausada sem rede, que não é isLoading nem isError); `null` = leu
  // e não há. Com título, o primeiro diz "sem leitura": "nunca" afirmaria uma ausência que ninguém leu.
  const { texto, tom } = titulo && execucao === undefined
    ? { texto: `${titulo}: sem leitura`, tom: 'erro' as const }
    : rotuloUltimaExecucao(execucao ?? null, new Date(), titulo);
  const conteudo = (
    <span className={cn("inline-flex items-center gap-1 text-xs", COR_POR_TOM[tom], className)}>
      <History className="h-3 w-3 shrink-0" aria-hidden />
      {texto}
    </span>
  );

  if (!execucao) return conteudo;
  return (
    <Tooltip>
      <TooltipTrigger asChild>{conteudo}</TooltipTrigger>
      <TooltipContent side="bottom" className="text-xs">
        {format(new Date(execucao.finalizado_em ?? execucao.iniciado_em), "dd/MM/yyyy 'às' HH:mm", {
          locale: ptBR,
        })}
        {" — "}
        <code className="font-mono">{execucao.acao}</code>
      </TooltipContent>
    </Tooltip>
  );
}
