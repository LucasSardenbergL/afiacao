import { SkuDetailSheet } from "@/components/reposicao/SkuDetailSheet";
import { useRevisaoParametros } from "@/components/reposicao/revisao/useRevisaoParametros";
import { FiltrosCard } from "@/components/reposicao/revisao/FiltrosCard";
import { RevisaoTable } from "@/components/reposicao/revisao/RevisaoTable";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import { AvisoDadosSoMaster } from "@/components/reposicao/AvisoSoMaster";

// "Ajuste manual" — conteúdo da aba de Parâmetros (AdminReposicaoParametros) e alvo do
// redirect /admin/reposicao/revisao. Sem chrome de página própria (container/h1/Histórico):
// o cockpit já fornece título + pointer card; "Histórico" é uma aba do cockpit.
export default function AdminReposicaoRevisao() {
  const {
    empresa,
    classes,
    statusFilter,
    search,
    page,
    openSku,
    setOpenSku,
    isLoading,
    leituraSemLeitura,
    precosIndisponiveis,
    rows,
    total,
    totalPages,
    toggleClasse,
    clearClasses,
    onStatusChange,
    onSearchChange,
    prevPage,
    nextPage,
    updateMutation,
    promoverMutation,
    reativarMutation,
    descontinuarMutation,
  } = useRevisaoParametros();

  return (
    <div className="space-y-4">
      <AvisoDadosSoMaster />
      <p className="text-sm text-muted-foreground">
        Os parâmetros são ajustados automaticamente todo dia. Use esta tela pra travar um mínimo de
        compra por SKU, editar valores na mão ou promover um candidato de 1ª compra.
      </p>
      {statusFilter === "primeira_compra" && (
        <p className="text-sm text-status-info">
          Itens que vendem com recorrência mas estão fora da reposição automática. Revise a recorrência
          e clique em <strong>Promover</strong> — entram no fluxo normal de compra com uma quantidade-teste
          capada (o motor só compra se o estoque estiver baixo).
        </p>
      )}
      {statusFilter === "descontinuados" && (
        <p className="text-sm text-muted-foreground">
          SKUs que você descontinuou de propósito (fora da reposição automática). Clique em
          <strong> Reativar</strong> quando o preço voltar a ser competitivo — o item volta ao fluxo
          normal de compra a partir do próximo ciclo (o motor só compra se o estoque estiver baixo).
        </p>
      )}
      {statusFilter === "fora_do_motor" && (
        <p className="text-sm text-status-warning">
          SKUs que vendem, mas o motor não sugere: a reposição automática deles está desligada sem que ninguém
          tenha decidido isso — uma inativação no Omie que não religou na volta, ou o cadastro inicial. Nenhum
          deles aparece no cockpit, nem com o estoque zerado. Clique em <strong>Religar</strong> para o SKU voltar
          a ser sugerido, ou em <strong>Descontinuar</strong> se ele não deve ser comprado.
        </p>
      )}

      <FiltrosCard
        empresa={empresa}
        statusFilter={statusFilter}
        onStatusChange={onStatusChange}
        search={search}
        onSearchChange={onSearchChange}
        classes={classes}
        toggleClasse={toggleClasse}
        clearClasses={clearClasses}
      />

      {leituraSemLeitura && (
        <AvisoLeituraFalhou
          oque="os SKUs da revisão de parâmetros"
          estado={leituraSemLeitura}
          variante="bloco"
          testId="revisao-sem-leitura"
        />
      )}
      {!leituraSemLeitura && precosIndisponiveis && (
        <AvisoLeituraFalhou
          oque="os preços e o status de sugestão destes SKUs (as colunas aparecem vazias)"
          estado="erro"
          testId="revisao-precos-sem-leitura"
        />
      )}

      <RevisaoTable
        total={total}
        page={page}
        totalPages={totalPages}
        isLoading={isLoading}
        rows={rows}
        semLeitura={!!leituraSemLeitura && rows.length === 0}
        onOpenDetail={setOpenSku}
        onPrevPage={prevPage}
        onNextPage={nextPage}
        onPromover={(sku) => promoverMutation.mutate(sku)}
        promovendo={promoverMutation.isPending}
        onReativar={(sku) => reativarMutation.mutate(sku)}
        reativando={reativarMutation.isPending}
        onDescontinuar={(sku) => descontinuarMutation.mutate(sku)}
        descontinuando={descontinuarMutation.isPending}
      />

      <SkuDetailSheet
        sku={openSku}
        onClose={() => setOpenSku(null)}
        onSaveValues={(values) =>
          // Fecha ao salvar: openSku é uma cópia, e reeditar a cópia velha desfaria a meta recém-fixada.
          openSku && updateMutation.mutate({ id: openSku.id, values }, { onSuccess: () => setOpenSku(null) })
        }
        isSaving={updateMutation.isPending}
      />
    </div>
  );
}
