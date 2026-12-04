package main

// preparacoes.go — extração e envio das PREPARAÇÕES (dosagens) do giro de corante, Fase 1.
// Tasks 11–12 do plano docs/superpowers/plans/2026-10-27-giro-corante-fase1.md.
//
// Money-path (precisão > recall, ausente ≠ zero) + LGPD:
//   - A origem é um PostgreSQL 9.3 (passo 0, 2026-12-04): a consulta é SQL mínimo (SELECT de
//     colunas + WHERE simples). Sem FILTER, ON CONFLICT, jsonb — o harness PG17 não prova isso,
//     quem guarda é TestJanelaSQL_SoSintaxeDoPG93ESemColunaDeTextoLivre.
//   - FUSO: data_dosagem é `timestamp without time zone` em hora de parede de São Paulo, e o tzdata
//     do 9.3 ainda aplica o horário de verão abolido em 2019. O Postgres NUNCA converte fuso aqui:
//     o conector passa os limites da janela já em hora de parede (regras ATUAIS, Go + time/tzdata)
//     e lê a data como texto fixo (to_char), interpretando-a em São Paulo. Se quem grava usar a hora
//     errada do PG, a dosagem parece até 1 h mais TARDE, nunca mais cedo: no máximo cai na janela
//     seguinte, nunca numa já fechada.
//   - Anomalia da origem vira `rejeitadas` (entra no denominador da faixa 1), nunca item "válido".
//   - Só saem id, data e slots. `cliente` mora em `vendas`, que nunca é lida, e nenhum struct de
//     envio tem campo para ele (nem para o texto livre da vendas_item).

import (
	"context"
	"fmt"
	"sort"
	"sync"
	"time"
	_ "time/tzdata" // obrigatório no Windows: sem ele LoadLocation("America/Sao_Paulo") falha
)

// qtdMlMax é o teto FÍSICO de corante por item (ml): a maior embalagem é a BH de 18 L. É a ÚNICA
// constante de política espelhada no conector — paridade com QTD_ML_MAX (edge) e o CHECK de
// tint_consumo_corante provada por TestParidadeQtdMlMax.
const qtdMlMax = 18000.0

// statusDosada separa a dosagem executada (passo 0: as 'a dosar' têm data_dosagem NULL).
const statusDosada = "dosada"

// slotLivre é a sentinela de slot vazio na vendas_item (a mesma da fórmula, #1541).
const slotLivreVI = "0"

// prazoPreparacoes limita a entidade inteira no ciclo (extração + até max_lotes POSTs com retry):
// um lock na vendas_item ou uma edge lenta não seguram o serviço (Codex PR E, P1). var: os testes
// encurtam.
var prazoPreparacoes = 15 * time.Minute

// loteMaxPreparacoes = MAX_BATCH_ITEMS da edge (válidas + rejeitadas por lote).
const loteMaxPreparacoes = batchSize

// Formatos: a origem entrega a data com to_char(..., 'YYYY-MM-DD HH24:MI:SS.US') — sempre 6 casas.
const (
	layoutParedeSP = "2006-01-02 15:04:05.000000"
	layoutEnvio    = "2006-01-02T15:04:05.999999Z07:00" // RFC3339 com fuso, no máximo µs (a edge recusa ns)
)

var (
	fusoSPOnce sync.Once
	fusoSPLoc  *time.Location
	fusoSPErr  error
)

// fusoSP é America/Sao_Paulo pelas regras ATUAIS (tzdata embutido no binário).
func fusoSP() (*time.Location, error) {
	fusoSPOnce.Do(func() {
		fusoSPLoc, fusoSPErr = time.LoadLocation("America/Sao_Paulo")
	})
	return fusoSPLoc, fusoSPErr
}

// paredeSP converte um instante na hora de parede de São Paulo (o formato do `timestamp` da origem).
func paredeSP(t time.Time) (string, error) {
	loc, err := fusoSP()
	if err != nil {
		return "", err
	}
	return t.In(loc).Format(layoutParedeSP), nil
}

// instanteDeParedeSP interpreta a hora de parede da origem (6 casas) como hora de São Paulo.
func instanteDeParedeSP(s string) (time.Time, error) {
	loc, err := fusoSP()
	if err != nil {
		return time.Time{}, err
	}
	return time.ParseInLocation(layoutParedeSP, s, loc)
}

func formatoEnvio(t time.Time) (string, error) {
	loc, err := fusoSP()
	if err != nil {
		return "", err
	}
	return t.In(loc).Format(layoutEnvio), nil
}

// ─── contrato do payload /preparations (sem `cliente`, sem texto livre) ───

type ItemEnvio struct {
	Ordem               int      `json:"ordem"`
	IDCoranteOrigem     string   `json:"id_corante_origem"`
	CodigoCoranteOrigem *string  `json:"codigo_corante_origem"`
	QtdML               float64  `json:"qtd_ml"`
	PesoEspecifico      *float64 `json:"peso_especifico"`
}

type PreparacaoEnvio struct {
	PreparacaoID string      `json:"preparacao_id"`
	DataDosagem  string      `json:"data_dosagem"`
	Itens        []ItemEnvio `json:"itens"`
}

type RejeitadaEnvio struct {
	PreparacaoID string `json:"preparacao_id"`
	DataDosagem  string `json:"data_dosagem"`
	Motivo       string `json:"motivo"`
}

type ManifestoEnvio struct {
	ExtracaoID           string  `json:"extracao_id"`
	Lote                 int     `json:"lote"`
	TotalLotes           int     `json:"total_lotes"`
	Modo                 string  `json:"modo"`
	JanelaDesde          string  `json:"janela_desde"`
	JanelaAte            string  `json:"janela_ate"`
	ConsultadoEm         string  `json:"consultado_em"`
	NPreparacoes         int     `json:"n_preparacoes"`
	NRejeitadas          int     `json:"n_rejeitadas"`
	NItens               int     `json:"n_itens"`
	PrimeiraPreparacaoID *string `json:"primeira_preparacao_id"`
	UltimaPreparacaoID   *string `json:"ultima_preparacao_id"`
}

type LoteEnvio struct {
	Manifesto   ManifestoEnvio    `json:"manifesto"`
	Preparacoes []PreparacaoEnvio `json:"preparacoes"`
	Rejeitadas  []RejeitadaEnvio  `json:"rejeitadas"`
}

// ─── consulta (PG 9.3) ───

// consultaJanela monta o SELECT da janela com os nomes FÍSICOS resolvidos. Parâmetros:
// $1/$2 = desde/até em hora de parede SP (texto → timestamp SEM fuso: o PG não converte nada),
// $3 = 'dosada'. A ordem é feita no Go (bytes), não no SQL.
func consultaJanela(est EstadoIsolada) (string, error) {
	if !est.OK || est.Tabela == "" {
		return "", fmt.Errorf("vendas_item não resolvida no schema (faltando=%v)", est.Faltando)
	}
	cols := est.Colunas
	need := func(logic string) (string, error) {
		c, ok := cols[logic]
		if !ok || c == "" {
			return "", fmt.Errorf("vendas_item: coluna lógica %q não resolvida", logic)
		}
		return quoteIdent(c), nil
	}
	id, err := need("id")
	if err != nil {
		return "", err
	}
	data, err := need("data_dosagem")
	if err != nil {
		return "", err
	}
	status, err := need("status")
	if err != nil {
		return "", err
	}
	sel := id + "::text, to_char(" + data + ", 'YYYY-MM-DD HH24:MI:SS.US')"
	for i := 1; i <= 6; i++ {
		c, err := need(fmt.Sprintf("corante%d", i))
		if err != nil {
			return "", err
		}
		q, err := need(fmt.Sprintf("qtd%dml", i))
		if err != nil {
			return "", err
		}
		sel += ", " + c + "::text, " + q + "::text"
	}
	return fmt.Sprintf("SELECT %s FROM %s WHERE %s = $3::text AND %s >= $1::text::timestamp AND %s < $2::text::timestamp",
		sel, tabelaPublica(est.Tabela), status, data, data), nil
}

// tabelaPublica qualifica o schema: o Validate e o tipo leem `public`; sem o prefixo, o FROM
// seguiria o search_path e uma tabela homônima noutro schema seria lida (Codex PR E, P1).
func tabelaPublica(tabela string) string {
	return quoteIdent("public") + "." + quoteIdent(tabela)
}

// consultaDosadaSemData conta as dosagens EXECUTADAS sem data: o predicado da janela as exclui de
// TODA janela (nem consumo nem rejeitada) — a cobertura alegaria dias completos sem elas.
func consultaDosadaSemData(est EstadoIsolada) string {
	return fmt.Sprintf("SELECT count(*) FROM %s WHERE %s = $1::text AND %s IS NULL",
		tabelaPublica(est.Tabela), quoteIdent(est.Colunas["status"]), quoteIdent(est.Colunas["data_dosagem"]))
}

// extrairJanela roda a consulta da janela [desde, ate) e devolve linhas com chaves LÓGICAS:
// "id" (string), "data_dosagem" (time.Time, instante), "coranteN"/"qtdNml" (string ou nil).
func extrairJanela(ctx context.Context, db querier, rm *ResolvedMapping, desde, ate time.Time) ([]map[string]any, error) {
	est := rm.Isoladas["vendas_item"]
	q, err := consultaJanela(est)
	if err != nil {
		return nil, err
	}
	// O eixo da janela TEM de ser `timestamp without time zone`: num timestamptz o to_char
	// converteria pelo fuso da sessão — justamente o tzdata errado do 9.3. Fail-closed.
	tipo, err := tipoDaColuna(ctx, db, est.Tabela, est.Colunas["data_dosagem"])
	if err != nil {
		return nil, err
	}
	if tipo != "timestamp without time zone" {
		return nil, fmt.Errorf("vendas_item.%s é %q, esperado timestamp without time zone — preparações não rodam", est.Colunas["data_dosagem"], tipo)
	}
	// Dosagem executada sem data não cabe em janela nenhuma: falha FECHADA, antes de atestar
	// cobertura (precisão > recall; Codex PR E, P1). O passo 0 só viu data nula nas 'a dosar'.
	var semData int64
	semRows, err := db.QueryContext(ctx, consultaDosadaSemData(est), statusDosada)
	if err != nil {
		return nil, fmt.Errorf("ExtractJanela: contagem de dosadas sem data: %w", err)
	}
	for semRows.Next() {
		if err := semRows.Scan(&semData); err != nil {
			semRows.Close()
			return nil, fmt.Errorf("ExtractJanela: contagem de dosadas sem data: %w", err)
		}
	}
	semErr := semRows.Err()
	semRows.Close()
	if semErr != nil {
		return nil, fmt.Errorf("ExtractJanela: contagem de dosadas sem data: %w", semErr)
	}
	if semData > 0 {
		return nil, fmt.Errorf("vendas_item tem %d dosagem(ns) 'dosada' com data_dosagem NULL — fora de toda janela; preparações não rodam até a origem ser corrigida", semData)
	}
	d, err := paredeSP(desde)
	if err != nil {
		return nil, err
	}
	a, err := paredeSP(ate)
	if err != nil {
		return nil, err
	}
	rows, err := db.QueryContext(ctx, q, d, a, statusDosada)
	if err != nil {
		return nil, fmt.Errorf("ExtractJanela: %w", err)
	}
	defer rows.Close()
	var out []map[string]any
	for rows.Next() {
		var id, data nullStr
		var slots [12]nullStr
		dest := []any{&id, &data}
		for i := range slots {
			dest = append(dest, &slots[i])
		}
		if err := rows.Scan(dest...); err != nil {
			return nil, fmt.Errorf("ExtractJanela scan: %w", err)
		}
		r := map[string]any{"id": id.valor()}
		if data.Valid {
			t, err := instanteDeParedeSP(data.String)
			if err != nil {
				return nil, fmt.Errorf("ExtractJanela: data_dosagem ilegível %q: %w", data.String, err)
			}
			r["data_dosagem"] = t
		} else {
			r["data_dosagem"] = nil
		}
		for i := 1; i <= 6; i++ {
			r[fmt.Sprintf("corante%d", i)] = slots[2*(i-1)].valor()
			r[fmt.Sprintf("qtd%dml", i)] = slots[2*(i-1)+1].valor()
		}
		out = append(out, r)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("ExtractJanela: %w", err)
	}
	return out, nil
}

func tipoDaColuna(ctx context.Context, db querier, tabela, coluna string) (string, error) {
	rows, err := db.QueryContext(ctx, `SELECT data_type FROM information_schema.columns
		WHERE table_schema = 'public' AND lower(table_name) = $1 AND lower(column_name) = $2`, tabela, coluna)
	if err != nil {
		return "", fmt.Errorf("tipo de vendas_item.%s: %w", coluna, err)
	}
	defer rows.Close()
	tipo := ""
	n := 0
	for rows.Next() {
		if err := rows.Scan(&tipo); err != nil {
			return "", fmt.Errorf("tipo de vendas_item.%s: %w", coluna, err)
		}
		n++
	}
	if err := rows.Err(); err != nil {
		return "", err
	}
	if n != 1 {
		return "", fmt.Errorf("tipo de vendas_item.%s: %d coluna(s) encontradas", coluna, n)
	}
	return tipo, nil
}

// nullStr é um sql.NullString que devolve nil (NULL) ou a string crua.
type nullStr struct {
	String string
	Valid  bool
}

func (n *nullStr) Scan(v any) error {
	switch x := v.(type) {
	case nil:
		n.String, n.Valid = "", false
	case string:
		n.String, n.Valid = x, true
	case []byte:
		n.String, n.Valid = string(x), true
	default:
		return fmt.Errorf("valor %T onde se esperava texto", v)
	}
	return nil
}

func (n nullStr) valor() any {
	if !n.Valid {
		return nil
	}
	return n.String
}

// ─── montagem ───

// montarPreparacoes classifica cada linha da janela em válida ou rejeitada (Task 11). Erro =
// linha que nem rejeitar dá (sem chave/data, chave repetida): falha da extração, não da origem.
func montarPreparacoes(rows []map[string]any, lk *Lookups) ([]PreparacaoEnvio, []RejeitadaEnvio, error) {
	validas := []PreparacaoEnvio{}
	rejeitadas := []RejeitadaEnvio{}
	vistos := make(map[string]bool, len(rows))
	for _, r := range rows {
		id, _ := r["id"].(string)
		if id == "" {
			return nil, nil, fmt.Errorf("linha da vendas_item sem id")
		}
		if vistos[id] {
			return nil, nil, fmt.Errorf("vendas_item: id %q repetido na extração", id)
		}
		vistos[id] = true
		t, ok := r["data_dosagem"].(time.Time)
		if !ok {
			return nil, nil, fmt.Errorf("vendas_item %q sem data_dosagem", id)
		}
		data, err := formatoEnvio(t)
		if err != nil {
			return nil, nil, err
		}
		itens, motivo := itensDaLinha(r, lk)
		if motivo != "" {
			rejeitadas = append(rejeitadas, RejeitadaEnvio{PreparacaoID: id, DataDosagem: data, Motivo: motivo})
			continue
		}
		validas = append(validas, PreparacaoEnvio{PreparacaoID: id, DataDosagem: data, Itens: itens})
	}
	return validas, rejeitadas, nil
}

// itensDaLinha lê os 6 slots. Devolve o motivo de rejeição da 1ª anomalia (ordem dos slots), ou "".
func itensDaLinha(r map[string]any, lk *Lookups) ([]ItemEnvio, string) {
	itens := []ItemEnvio{}
	for i := 1; i <= 6; i++ {
		c, cOK := r[fmt.Sprintf("corante%d", i)].(string)
		qs, qOK := r[fmt.Sprintf("qtd%dml", i)].(string)
		var q float64
		qNum := false
		if qOK {
			q, qNum = parseFloatStr(qs)
		}
		qZero := !qOK || (qNum && q == 0)
		if !cOK || c == slotLivreVI {
			// Slot livre: só vale com qtd nula/zero. '0' NÃO é corante.
			if qZero {
				continue
			}
			return nil, "slot_parcial"
		}
		if qZero {
			return nil, "slot_parcial"
		}
		if _, ok := lk.CoranteIdent[c]; !ok {
			return nil, "corante_nao_resolvido"
		}
		if !qNum || !(q > 0 && q <= qtdMlMax) {
			return nil, "qtd_fora_da_faixa"
		}
		it := ItemEnvio{Ordem: i, IDCoranteOrigem: c, QtdML: q}
		if cod, ok := lk.CoranteCodigo[c]; ok && cod != "" {
			cod := cod
			it.CodigoCoranteOrigem = &cod
		}
		itens = append(itens, it)
	}
	return itens, ""
}

// montarLotes fatia a extração em lotes contíguos na ordem de BYTES do preparacao_id (a do Go e
// do COLLATE "C" da promoção), com o manifesto de cada um. Janela vazia = 1 lote vazio. Mais
// lotes que max_lotes → erro: a janela não é enviada (falha fechada).
func montarLotes(validas []PreparacaoEnvio, rejeitadas []RejeitadaEnvio, maxLotes int, j JanelaPlano, consultadoEm time.Time) ([]LoteEnvio, error) {
	type entrada struct {
		id  string
		val *PreparacaoEnvio
		rej *RejeitadaEnvio
	}
	todas := make([]entrada, 0, len(validas)+len(rejeitadas))
	for i := range validas {
		todas = append(todas, entrada{id: validas[i].PreparacaoID, val: &validas[i]})
	}
	for i := range rejeitadas {
		todas = append(todas, entrada{id: rejeitadas[i].PreparacaoID, rej: &rejeitadas[i]})
	}
	sort.Slice(todas, func(a, b int) bool { return todas[a].id < todas[b].id })

	total := (len(todas) + loteMaxPreparacoes - 1) / loteMaxPreparacoes
	if total == 0 {
		total = 1
	}
	if consultadoEm.Before(j.Ate) {
		return nil, fmt.Errorf("consultado_em %s antes de janela_ate %s (a edge recusaria o manifesto)", consultadoEm.Format(time.RFC3339Nano), j.Ate.Format(time.RFC3339Nano))
	}
	if total > maxLotes {
		return nil, fmt.Errorf("janela com %d preparações = %d lotes > max_lotes %d — não enviada", len(todas), total, maxLotes)
	}
	desde, err := formatoEnvio(j.Desde)
	if err != nil {
		return nil, err
	}
	ate, err := formatoEnvio(j.Ate)
	if err != nil {
		return nil, err
	}
	consultado, err := formatoEnvio(consultadoEm)
	if err != nil {
		return nil, err
	}
	lotes := make([]LoteEnvio, 0, total)
	for n := 0; n < total; n++ {
		ini := n * loteMaxPreparacoes
		fim := min(ini+loteMaxPreparacoes, len(todas))
		l := LoteEnvio{Preparacoes: []PreparacaoEnvio{}, Rejeitadas: []RejeitadaEnvio{}}
		itens := 0
		for _, e := range todas[ini:fim] {
			if e.val != nil {
				l.Preparacoes = append(l.Preparacoes, *e.val)
				itens += len(e.val.Itens)
			} else {
				l.Rejeitadas = append(l.Rejeitadas, *e.rej)
			}
		}
		l.Manifesto = ManifestoEnvio{
			ExtracaoID: j.ExtracaoID, Lote: n + 1, TotalLotes: total, Modo: j.Modo,
			JanelaDesde: desde, JanelaAte: ate, ConsultadoEm: consultado,
			NPreparacoes: len(l.Preparacoes), NRejeitadas: len(l.Rejeitadas), NItens: itens,
		}
		if fim > ini {
			p, u := todas[ini].id, todas[fim-1].id
			l.Manifesto.PrimeiraPreparacaoID, l.Manifesto.UltimaPreparacaoID = &p, &u
		}
		lotes = append(lotes, l)
	}
	return lotes, nil
}

// ─── envio (Task 12) ───

// syncPreparacoes executa o plano do servidor: para cada janela, corta no relógio da ORIGEM,
// extrai, classifica e envia os lotes com o manifesto. Sem HWM: o estado é do servidor.
// Lote não confirmado → os seguintes daquela janela não vão (a extração fica incompleta e o plano
// a repete com extracao_id novo) e segue para a próxima janela. Devolve as preparações confirmadas.
func syncPreparacoes(ctx context.Context, ex Extractor, cli *Client, lk *Lookups) (int, error) {
	if lk == nil || len(lk.CoranteIdent) == 0 {
		// Sem o catálogo de corantes da origem toda preparação viraria corante_nao_resolvido:
		// uma extração "completa" de 100% rejeitadas. Falha a entidade em vez disso.
		return 0, fmt.Errorf("preparações: catálogo de corantes da origem vazio")
	}
	if _, err := fusoSP(); err != nil {
		return 0, fmt.Errorf("preparações: fuso America/Sao_Paulo indisponível: %w", err)
	}
	plano, err := cli.PlanoPreparacoes(ctx)
	if err != nil {
		return 0, err
	}
	if len(plano.Janelas) == 0 {
		logger.Infof("preparações: plano sem janelas (motivo=%q)", plano.Motivo)
		return 0, nil
	}
	enviadas := 0
	var falhas []string
	puladas := 0
	for _, j := range plano.Janelas {
		// Relógio da origem relido JUSTO antes de extrair CADA janela (Codex PR E, P1): uma amostra
		// do começo do ciclo, com o relógio da loja recuando no meio, fecharia um dia que a origem
		// ainda está vivendo. O manifesto vai no µs (a edge recusa ns); truncar só ANTECIPA o corte.
		originNow, err := ex.OriginNow(ctx)
		if err != nil {
			logger.Warnf("preparações: janela %s sem o relógio da origem: %v", j.ExtracaoID, err)
			falhas = append(falhas, j.ExtracaoID)
			continue
		}
		originNow = originNow.Truncate(time.Microsecond)
		je, ok := janelaEfetiva(j, originNow)
		if !ok {
			puladas++
			logger.Warnf("preparações: janela %s [%s, %s) começa depois do relógio da origem (%s) — nada a extrair",
				j.ExtracaoID, j.Desde.Format(time.RFC3339), j.Ate.Format(time.RFC3339), originNow.Format(time.RFC3339))
			continue
		}
		n, err := enviarJanela(ctx, ex, cli, lk, je, plano.MaxLotes, originNow)
		enviadas += n
		if err != nil {
			logger.Warnf("preparações: janela %s (%s) falhou: %v", je.ExtracaoID, je.Modo, err)
			falhas = append(falhas, je.ExtracaoID)
		}
	}
	if len(falhas) > 0 {
		return enviadas, fmt.Errorf("preparações: %d janela(s) sem confirmação: %v", len(falhas), falhas)
	}
	if puladas == len(plano.Janelas) {
		logger.Warnf("preparações: as %d janela(s) do plano começam depois do relógio da origem — nada enviado (relógio da loja atrasado?)", puladas)
	}
	return enviadas, nil
}

func enviarJanela(ctx context.Context, ex Extractor, cli *Client, lk *Lookups, j JanelaPlano, maxLotes int, originNow time.Time) (int, error) {
	rows, err := ex.ExtractJanela(ctx, j.Desde, j.Ate)
	if err != nil {
		return 0, fmt.Errorf("extração: %w", err)
	}
	// Defesa da fronteira: o SQL já filtra; uma linha fora de [desde, ate) é bug de extração, e a
	// edge reprovaria o lote. Falha FECHADA (nunca descarta calado).
	for _, r := range rows {
		t, ok := r["data_dosagem"].(time.Time)
		if ok && (t.Before(j.Desde) || !t.Before(j.Ate)) {
			return 0, fmt.Errorf("extração devolveu dosagem %v fora da janela [%s, %s)", r["id"], j.Desde.Format(time.RFC3339Nano), j.Ate.Format(time.RFC3339Nano))
		}
	}
	validas, rejeitadas, err := montarPreparacoes(rows, lk)
	if err != nil {
		return 0, err
	}
	lotes, err := montarLotes(validas, rejeitadas, maxLotes, j, originNow)
	if err != nil {
		return 0, err
	}
	confirmadas := 0
	for _, l := range lotes {
		chave := fmt.Sprintf("%s:%d", j.ExtracaoID, l.Manifesto.Lote)
		ar, err := cli.Post(ctx, "/preparations", l, chave)
		if err != nil {
			return confirmadas, fmt.Errorf("lote %d/%d: %w", l.Manifesto.Lote, l.Manifesto.TotalLotes, err)
		}
		if !loteConfirmado(ar) {
			return confirmadas, fmt.Errorf("lote %d/%d não confirmado (%s)", l.Manifesto.Lote, l.Manifesto.TotalLotes, resumoAck(ar))
		}
		confirmadas += len(l.Preparacoes) + len(l.Rejeitadas)
		logger.Infof("preparações: %s lote %d/%d confirmado (run %s, %d válidas, %d rejeitadas)",
			j.ExtracaoID, l.Manifesto.Lote, l.Manifesto.TotalLotes, ar.SyncRunID, len(l.Preparacoes), len(l.Rejeitadas))
	}
	return confirmadas, nil
}
