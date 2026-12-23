// Aumentos anunciados — reajustes de preços anunciados pelos fornecedores.
// Composição: useAumentos (dados/filtros/upload) + banner + filtros + grupos + modal.
// God-component split de src/pages/AdminReposicaoAumentos.tsx (comportamento 1:1).
import { useNavigate } from "react-router-dom";
import { TrendingUp, Upload, FilePlus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { toast } from "sonner";
import { useAumentos } from "@/components/reposicao/aumentos/useAumentos";
import { AvisoSoMaster } from "@/components/reposicao/AvisoSoMaster";
import { MOTIVO_SO_MASTER } from "@/components/reposicao/escrita-compras";
import { AtivosAguardandoBanner } from "@/components/reposicao/aumentos/AtivosAguardandoBanner";
import { AumentosFiltros } from "@/components/reposicao/aumentos/AumentosFiltros";
import { AumentosGrupos } from "@/components/reposicao/aumentos/AumentosGrupos";
import { ListaEmBusca } from "@/components/reposicao/mercado/ListaEmBusca";
import { UploadDialog } from "@/components/reposicao/aumentos/UploadDialog";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { useAbasMercado } from "@/components/reposicao/mercado/abas";

export default function AdminReposicaoAumentos() {
  const { embutido } = useAbasMercado();
  const navigate = useNavigate();

  const {
    fornecedores,
    isLoading,
    aumentosSemLeitura,
    aumentosVelhos,
    buscando,
    filtrado,
    limparFiltros,
    ativosAguardando,
    grupos,
    isCollapsed,
    toggleMes,
    filtroFornecedor,
    setFiltroFornecedor,
    filtroEstado,
    setFiltroEstado,
    campoBusca,
    podeEnviar,
    uploadOpen,
    setUploadOpen,
    arquivo,
    extraindo,
    fileInputRef,
    handleFileChange,
    resetUpload,
    handleExtrair,
  } = useAumentos();
  // Upload por imagem é só do master: quem não é vê a lista, e o atalho do estado vazio explica em vez de abrir.
  const abrirUpload = () => {
    if (!podeEnviar) {
      toast.error(`${MOTIVO_SO_MASTER}.`);
      return;
    }
    setUploadOpen(true);
  };

  return (
    <div className={embutido ? "space-y-4" : "container mx-auto p-4 sm:p-6 space-y-6 max-w-7xl"}>
      <header className={`flex flex-col sm:flex-row sm:items-center gap-3 ${embutido ? "sm:justify-end" : "sm:justify-between"}`}>
        {!embutido && (
          <div className="flex items-center gap-3">
            <TrendingUp className="h-6 w-6 text-primary" />
            <div>
              <h1 className="text-2xl font-bold">Aumentos anunciados</h1>
              <p className="text-sm text-muted-foreground">
                Reajustes de preços anunciados pelos fornecedores
              </p>
            </div>
          </div>
        )}
        <div className="flex flex-wrap items-center gap-2">
          {!podeEnviar && <AvisoSoMaster />}
          <Button size="sm" onClick={abrirUpload} disabled={!podeEnviar}>
            <Upload className="h-4 w-4" /> Upload PDF
          </Button>
          <Button
            size="sm"
            variant="outline"
            onClick={() => navigate("/admin/reposicao/aumentos/novo")}
          >
            <FilePlus className="h-4 w-4" /> Novo aumento
          </Button>
        </div>
      </header>

      {ativosAguardando > 0 && filtroEstado !== "ativo" && (
        <AtivosAguardandoBanner
          count={ativosAguardando}
          onVerAtivos={() => setFiltroEstado("ativo")}
        />
      )}

      <Card>
        <CardHeader>
          <CardTitle className="text-base">Anúncios</CardTitle>
        </CardHeader>
        <CardContent className="space-y-4">
          <AumentosFiltros
            filtroFornecedor={filtroFornecedor}
            onFiltroFornecedorChange={setFiltroFornecedor}
            filtroEstado={filtroEstado}
            onFiltroEstadoChange={setFiltroEstado}
            busca={campoBusca.rascunho}
            onBuscaChange={campoBusca.setRascunho}
            onBuscaBlur={campoBusca.subirJa}
            fornecedores={fornecedores}
          />

          {aumentosSemLeitura ? (
            <AvisoLeituraFalhou
              oque="os aumentos anunciados"
              estado={aumentosSemLeitura}
              variante="bloco"
              testId="aviso-leitura-aumentos"
            />
          ) : (
            <>
            {aumentosVelhos && (
              <AvisoLeituraFalhou
                oque="a atualização dos aumentos (a lista abaixo é da leitura anterior)"
                estado={aumentosVelhos}
                testId="aviso-aumentos-desatualizados"
              />
            )}
            <ListaEmBusca buscando={buscando}>
            <AumentosGrupos
              isLoading={isLoading}
              onLimparFiltros={filtrado ? limparFiltros : undefined}
              grupos={grupos}
              isCollapsed={isCollapsed}
              onToggleMes={toggleMes}
              onUploadClick={abrirUpload}
              onRowClick={(id) => navigate(`/admin/reposicao/aumentos/${id}`)}
            />
            </ListaEmBusca>
            </>
          )}
        </CardContent>
      </Card>

      <UploadDialog
        open={uploadOpen}
        onOpenChange={(o) => {
          if (!extraindo) {
            setUploadOpen(o);
            if (!o) resetUpload();
          }
        }}
        arquivo={arquivo}
        onFileChange={handleFileChange}
        onCancel={() => {
          setUploadOpen(false);
          resetUpload();
        }}
        onExtrair={handleExtrair}
        extraindo={extraindo}
        fileInputRef={fileInputRef}
      />
    </div>
  );
}
