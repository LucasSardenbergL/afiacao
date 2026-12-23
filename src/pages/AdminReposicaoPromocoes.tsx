import { useState, useMemo, useCallback } from "react";
import { useNavigate } from "react-router-dom";
import { keepPreviousData, useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { toast } from "sonner";
import { Percent, Upload, FilePlus, Handshake, AlertTriangle } from "lucide-react";
import { agruparPorMes, chavesUltimosNMeses } from "@/lib/agruparPorMes";
import { fetchAllPages, ilikeContainsPattern } from "@/lib/postgrest";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { EMPRESA, ALL, ESTADOS, type CampanhaComContagem } from "@/components/reposicao/promocoes/types";
import { useUploadPromocoes } from "@/components/reposicao/promocoes/useUploadPromocoes";
import { AvisoSoMaster } from "@/components/reposicao/AvisoSoMaster";
import { MOTIVO_SO_MASTER } from "@/components/reposicao/escrita-compras";
import { CampanhasFiltros } from "@/components/reposicao/promocoes/CampanhasFiltros";
import { CampanhasTable } from "@/components/reposicao/promocoes/CampanhasTable";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { ListaEmBusca } from "@/components/reposicao/mercado/ListaEmBusca";
import { UploadDialog } from "@/components/reposicao/promocoes/UploadDialog";
import { useAbasMercado } from "@/components/reposicao/mercado/abas";
import { invalidarMercado } from "@/components/reposicao/mercado/invalidar";
import { comSelecionado, leituraDaLista, useBuscaComPausa, valorConhecido } from "@/components/reposicao/mercado/lista-filtrada";
import { useUrlState } from "@/hooks/useUrlState";

export default function AdminReposicaoPromocoes() {
  const { embutido } = useAbasMercado();
  const navigate = useNavigate();
  const qc = useQueryClient();

  // Filtros na URL com prefixo `pr_`: as 4 abas do Mercado dividem a mesma URL.
  const [filtros, setFiltros, resetFiltros] = useUrlState({ pr_estado: "", pr_fornecedor: "", pr_busca: "" });
  const filtroEstado = valorConhecido(filtros.pr_estado, ESTADOS, ALL);
  const filtroFornecedor = filtros.pr_fornecedor || ALL;
  const busca = filtros.pr_busca;
  const campoBusca = useBuscaComPausa(busca, (v) => setFiltros({ pr_busca: v }));
  const setFiltroEstado = (v: string) => setFiltros({ pr_estado: v === ALL ? "" : v });
  const limparFiltros = () => {
    campoBusca.limpar();
    resetFiltros();
  };

  const [uploadOpen, setUploadOpen] = useState(false);

  // ============ QUERIES ============
  const campanhasQuery = useQuery({
    queryKey: ["promocao-campanhas", filtroEstado, filtroFornecedor, busca],
    queryFn: async () => {
      const buscaPat = ilikeContainsPattern(busca.trim());
      const rows = await fetchAllPages((de, ate) => {
        let q = supabase
          .from("promocao_campanha")
          .select(
            "id, nome, fornecedor_nome, tipo_origem, data_inicio, data_fim, estado, extracao_confianca, criado_em",
          )
          .eq("empresa", EMPRESA);
        if (filtroEstado !== ALL) q = q.eq("estado", filtroEstado);
        if (filtroFornecedor !== ALL) q = q.eq("fornecedor_nome", filtroFornecedor);
        if (buscaPat) q = q.ilike("nome", buscaPat);
        return q.order("criado_em", { ascending: false }).order("id", { ascending: false }).range(de, ate);
      }, "promocao_campanha/lista");

      // Contagem de itens em batch. Paginada: acima de 1.000 itens a capa do PostgREST cortava calada e
      // as campanhas do fim saíam com itens a menos. Falha LANÇA — senão toda campanha saía "0 itens".
      const ids = rows.map((c) => c.id);
      const counts: Record<number, number> = {};
      if (ids.length > 0) {
        const itens = await fetchAllPages(
          (de, ate) =>
            supabase
              .from("promocao_item")
              .select("id, campanha_id")
              .in("campanha_id", ids)
              .order("id", { ascending: true })
              .range(de, ate),
          "promocao_item/contagem",
        );
        for (const it of itens) counts[it.campanha_id] = (counts[it.campanha_id] || 0) + 1;
      }

      return rows.map<CampanhaComContagem>((c) => ({
        ...c,
        num_itens: counts[c.id] || 0,
      }));
    },
    placeholderData: keepPreviousData,
  });

  const { isLoading } = campanhasQuery;
  // Falha sem resposta para este filtro ≠ "nenhuma campanha": a tela avisa em vez de mostrar a lista.
  const { semLeitura: campanhasSemLeitura, velha: campanhasVelhas, buscando } = leituraDaLista(campanhasQuery);
  const campanhas = useMemo(
    () => (campanhasSemLeitura ? [] : (campanhasQuery.data ?? [])),
    [campanhasQuery.data, campanhasSemLeitura],
  );
  const filtrado = filtroEstado !== ALL || filtroFornecedor !== ALL || busca.trim() !== "";

  const { data: fornecedores = [] } = useQuery({
    queryKey: ["promocao-fornecedores", EMPRESA],
    queryFn: async () => {
      const rows = await fetchAllPages(
        (de, ate) =>
          supabase
            .from("promocao_campanha")
            .select("id, fornecedor_nome")
            .eq("empresa", EMPRESA)
            .order("id", { ascending: true })
            .range(de, ate),
        "promocao_campanha/fornecedores",
      );
      const set = new Set<string>();
      for (const r of rows) if (r.fornecedor_nome) set.add(r.fornecedor_nome);
      return Array.from(set).sort();
    },
  });

  const aguardandoRevisao = useMemo(
    () => campanhas.filter((c) => c.estado === "rascunho").length,
    [campanhas],
  );

  // Agrupa campanhas por mês (data_inicio), com meses vazios entre o mais antigo e o atual
  const grupos = useMemo(
    () => agruparPorMes(campanhas, (c) => c.data_inicio),
    [campanhas],
  );

  // Default: últimos 3 meses expandidos, demais recolhidos
  const [collapsedMeses, setCollapsedMeses] = useState<Record<string, boolean>>({});
  const ultimos3 = useMemo(() => chavesUltimosNMeses(3), []);
  const isCollapsed = useCallback(
    (chave: string) =>
      chave in collapsedMeses ? collapsedMeses[chave] : !ultimos3.has(chave),
    [collapsedMeses, ultimos3],
  );
  const toggleMes = useCallback((chave: string) => {
    setCollapsedMeses((prev) => ({ ...prev, [chave]: !(prev[chave] ?? false) }));
  }, []);

  // ============ UPLOAD MULTIPLO ============
  const upload = useUploadPromocoes(() => void invalidarMercado(qc));
  // Upload por imagem é só do master: quem não é vê a lista, e o atalho do estado vazio explica em vez de abrir.
  const abrirUpload = () => {
    if (!upload.podeEnviar) {
      toast.error(`${MOTIVO_SO_MASTER}.`);
      return;
    }
    setUploadOpen(true);
  };

  const fecharModal = () => {
    if (upload.processando) return;
    setUploadOpen(false);
    upload.resetUpload();
  };

  const irParaLista = () => {
    if (upload.concluidos > 0) {
      toast.success(
        `${upload.concluidos} ${upload.concluidos === 1 ? "campanha criada" : "campanhas criadas"}`,
      );
    }
    setUploadOpen(false);
    upload.resetUpload();
    void invalidarMercado(qc);
  };

  return (
    <div className={embutido ? "space-y-4" : "container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl"}>
      <header className={`flex flex-col sm:flex-row sm:items-center gap-3 ${embutido ? "sm:justify-end" : "sm:justify-between"}`}>
        {!embutido && (
          <div className="flex items-center gap-3">
            <Percent className="h-6 w-6 text-primary" />
            <div>
              <h1 className="text-2xl font-bold">Promoções</h1>
              <p className="text-sm text-muted-foreground">
                Campanhas promocionais de fornecedores e negociações com clientes
              </p>
            </div>
          </div>
        )}
        <div className="flex flex-wrap items-center gap-2">
          {!upload.podeEnviar && <AvisoSoMaster />}
          <Button size="sm" onClick={abrirUpload} disabled={!upload.podeEnviar}>
            <Upload className="h-4 w-4" /> Upload PDF/imagem
          </Button>
          <Button
            size="sm"
            variant="outline"
            onClick={() =>
              navigate("/admin/reposicao/promocoes/novo?tipo=fornecedor_impoe")
            }
          >
            <FilePlus className="h-4 w-4" /> Cadastro manual
          </Button>
          <Button
            size="sm"
            variant="outline"
            onClick={() =>
              navigate("/admin/reposicao/promocoes/novo?tipo=negociacao_cliente")
            }
          >
            <Handshake className="h-4 w-4" /> Nova negociação
          </Button>
        </div>
      </header>

      {/* Alerta de campanhas aguardando revisão */}
      {aguardandoRevisao > 0 && filtroEstado !== "rascunho" && (
        <Card className="border-status-warning/40 bg-status-warning/5">
          <CardContent className="flex items-center justify-between gap-3 py-4">
            <div className="flex items-center gap-3">
              <AlertTriangle className="h-5 w-5 text-status-warning" />
              <div>
                <p className="font-medium">
                  {aguardandoRevisao}{" "}
                  {aguardandoRevisao === 1
                    ? "campanha aguardando revisão"
                    : "campanhas aguardando revisão"}
                </p>
                <p className="text-sm text-muted-foreground">
                  Itens em rascunho precisam de confirmação de SKU antes de ativar.
                </p>
              </div>
            </div>
            <Button
              size="sm"
              variant="outline"
              onClick={() => setFiltroEstado("rascunho")}
            >
              Ver rascunhos
            </Button>
          </CardContent>
        </Card>
      )}

      <Card>
        <CardHeader>
          <CardTitle className="text-base">Campanhas</CardTitle>
        </CardHeader>
        <CardContent className="space-y-4">
          <CampanhasFiltros
            filtroEstado={filtroEstado}
            setFiltroEstado={setFiltroEstado}
            filtroFornecedor={filtroFornecedor}
            setFiltroFornecedor={(v) => setFiltros({ pr_fornecedor: v === ALL ? "" : v })}
            busca={campoBusca.rascunho}
            setBusca={campoBusca.setRascunho}
            onBuscaBlur={campoBusca.subirJa}
            fornecedores={comSelecionado(fornecedores, filtroFornecedor, ALL)}
          />

          {campanhasSemLeitura ? (
            <AvisoLeituraFalhou
              oque="as campanhas de promoção"
              estado={campanhasSemLeitura}
              variante="bloco"
              testId="aviso-leitura-campanhas"
            />
          ) : (
          <>
          {campanhasVelhas && (
            <AvisoLeituraFalhou
              oque="a atualização das campanhas (a lista abaixo é da leitura anterior)"
              estado={campanhasVelhas}
              testId="aviso-campanhas-desatualizadas"
            />
          )}
          <ListaEmBusca buscando={buscando}>
          <CampanhasTable
            isLoading={isLoading}
            onLimparFiltros={filtrado ? limparFiltros : undefined}
            grupos={grupos}
            isCollapsed={isCollapsed}
            toggleMes={toggleMes}
            onOpenUpload={abrirUpload}
            onNavigate={(id) => navigate(`/admin/reposicao/promocoes/${id}`)}
          />
          </ListaEmBusca>
          </>
          )}
        </CardContent>
      </Card>

      {/* Modal de Upload — múltiplos arquivos */}
      <UploadDialog
        open={uploadOpen}
        onOpenChange={(o) => (o ? setUploadOpen(true) : fecharModal())}
        upload={upload}
        onIrParaLista={irParaLista}
        onCancelar={fecharModal}
      />
    </div>
  );
}
