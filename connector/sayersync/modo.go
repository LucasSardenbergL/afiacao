package main

// modo.go — o modo da loja decide o ciclo (giro de corante, Fase 2 PR 6).
//
// A 2ª máquina tintométrica entra em `preparations_only`: manda SÓ as preparações (doses).
// Catálogo, fórmulas, keys-snapshot e o full re-scan semanal são da máquina PRIMÁRIA da conta —
// a edge recusa essas rotas com 422 antes de qualquer efeito (modo-rotas.ts), e o conector nem
// tenta: pergunta o modo em POST /test no início do ciclo.
//
// Edge anterior ao PR 6 não devolve `integration_mode` → "" → ciclo completo, como antes.
// Consulta que FALHA também cai no ciclo completo: numa loja preparations_only as rotas de
// catálogo respondem 422 sem escrever nada e a falha aparece no heartbeat — o pior caso é ruído,
// nunca escrita indevida. O contrário (pular o catálogo da M01 por um /test que falhou) seria
// pior: a máquina primária pararia de sincronizar calada.

import (
	"context"
	"encoding/json"
	"fmt"
)

const modoSoPreparacoes = "preparations_only"

type respostaTeste struct {
	OK   *bool   `json:"ok"`
	Modo *string `json:"integration_mode"`
}

// ModoIntegracao pergunta à edge (POST /test) o modo da loja. "" = a edge não informou.
func (c *Client) ModoIntegracao(ctx context.Context) (string, error) {
	_, bruto, err := c.postBruto(ctx, "/test", map[string]any{}, "")
	if err != nil {
		return "", fmt.Errorf("modo da loja: %w", err)
	}
	if bruto.Status != 200 {
		return "", fmt.Errorf("modo da loja: HTTP %d (esperado 200)", bruto.Status)
	}
	var r respostaTeste
	if err := json.Unmarshal(bruto.Corpo, &r); err != nil {
		return "", fmt.Errorf("modo da loja: resposta não é JSON: %w", err)
	}
	if r.OK == nil || !*r.OK {
		return "", fmt.Errorf("modo da loja: servidor respondeu ok:false")
	}
	if r.Modo == nil {
		return "", nil
	}
	return *r.Modo, nil
}

// cicloSoPreparacoes: true só quando a edge CONFIRMA `preparations_only`. Sem token, consulta
// que falhou ou modo ausente → false (ciclo completo, ver o cabeçalho).
func cicloSoPreparacoes(ctx context.Context, cfg *Config) bool {
	token, err := cfg.Token()
	if err != nil || token == "" {
		return false
	}
	modo, err := NewClient(cfg.AppURL, token, cfg.StoreCode).ModoIntegracao(ctx)
	if err != nil {
		logger.Warnf("RunCycle: modo da loja indisponível (%v) — ciclo completo", err)
		return false
	}
	return modo == modoSoPreparacoes
}
