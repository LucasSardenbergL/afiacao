// Abas da página Mercado (/admin/reposicao/sessao/mercado).
// As 4 abas são as páginas de rota própria (/admin/reposicao/oportunidades etc.) embutidas. Dentro do
// Mercado elas não repetem título/moldura e a navegação entre elas TROCA DE ABA em vez de sair da
// tela; na rota própria, nada muda (sem provider → navega para a rota antiga).
import { createContext, useContext, type ReactNode } from "react";
import { useNavigate } from "react-router-dom";

export type AbaMercado = "oportunidades" | "promocoes" | "aumentos" | "negociacao";

const ROTA_DA_ABA: Record<AbaMercado, string> = {
  oportunidades: "/admin/reposicao/oportunidades",
  promocoes: "/admin/reposicao/promocoes",
  aumentos: "/admin/reposicao/aumentos",
  negociacao: "/admin/reposicao/negociacao-paralela",
};

/** `?tab=` é texto livre: valor desconhecido deixava o Mercado sem aba nenhuma aberta. */
export function abaDaUrl(raw: string | null): AbaMercado {
  return raw != null && Object.prototype.hasOwnProperty.call(ROTA_DA_ABA, raw) ? (raw as AbaMercado) : "oportunidades";
}

const IrParaAbaCtx = createContext<((aba: AbaMercado) => void) | null>(null);

export function MercadoAbasProvider({
  irPara,
  children,
}: {
  irPara: (aba: AbaMercado) => void;
  children: ReactNode;
}) {
  return <IrParaAbaCtx.Provider value={irPara}>{children}</IrParaAbaCtx.Provider>;
}

/** `embutido`: a página está dentro do Mercado. `irPara`: troca de aba lá, navega fora dele. */
export function useAbasMercado(): { embutido: boolean; irPara: (aba: AbaMercado) => void } {
  const irParaCtx = useContext(IrParaAbaCtx);
  const navigate = useNavigate();
  return {
    embutido: irParaCtx != null,
    irPara: (aba) => (irParaCtx ? irParaCtx(aba) : navigate(ROTA_DA_ABA[aba])),
  };
}
