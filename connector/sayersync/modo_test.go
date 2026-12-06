package main

import (
	"context"
	"testing"
)

// Giro de corante, Fase 2 PR 6: a loja em preparations_only só manda preparações.

func cicloComModo(t *testing.T, modo any) *cicloFalso {
	t.Helper()
	c := prepararCiclo(t, schemaComVendasItem())
	c.ex.lookups = lkCorantes()
	c.srv.bodyFn = func(path string) any {
		switch path {
		case "/test":
			if modo == nil {
				return map[string]any{"ok": true, "account": "oben", "store_code": "M02"}
			}
			return map[string]any{"ok": true, "account": "oben", "store_code": "M02", "integration_mode": modo}
		case "/preparations/plano":
			return planoCom()
		}
		return nil
	}
	return c
}

func TestRunCycle_PreparationsOnlySoPreparacoes(t *testing.T) {
	c := cicloComModo(t, "preparations_only")

	ok := RunCycle(context.Background(), c.cfg)

	for _, rota := range []string{"/catalogs", "/formulas", "/keys-snapshot"} {
		if n := c.srv.countPathPrefix(rota); n != 0 {
			t.Fatalf("preparations_only não pode chamar %s (veio %d)", rota, n)
		}
	}
	if c.srv.countPathPrefix("/preparations") == 0 {
		t.Fatal("preparations_only tem de rodar as preparações")
	}
	if !ok {
		t.Fatalf("ciclo só de preparações saudável deveria ter sucesso; erros=%v", c.errosDoHeartbeat(t))
	}
	st, err := LoadState()
	if err != nil {
		t.Fatal(err)
	}
	if st.LastFullRescan != "" || st.LastKeysSnapshot != "" {
		t.Fatalf("preparations_only não marca full re-scan nem keys-snapshot: %+v", st)
	}
}

// Controle: o MESMO ciclo com a loja primária (ou edge sem o campo) sincroniza o catálogo.
func TestRunCycle_ModoPrimarioOuAusenteSegueCompleto(t *testing.T) {
	for _, modo := range []any{"automatic_primary", nil} {
		c := cicloComModo(t, modo)
		RunCycle(context.Background(), c.cfg)
		if c.srv.countPathPrefix("/catalogs") == 0 {
			t.Fatalf("modo %v: o catálogo tem de seguir", modo)
		}
		if c.srv.countPathPrefix("/test") != 1 {
			t.Fatalf("modo %v: o ciclo pergunta o modo uma vez (veio %d)", modo, c.srv.countPathPrefix("/test"))
		}
	}
}

// /test que falha → ciclo completo (pular o catálogo da primária por uma falha seria pior).
func TestRunCycle_TesteFalhouSegueCompleto(t *testing.T) {
	c := cicloComModo(t, "preparations_only")
	c.srv.statusFn = func(path string) int {
		if path == "/test" {
			return 401
		}
		return 200
	}
	RunCycle(context.Background(), c.cfg)
	if c.srv.countPathPrefix("/catalogs") == 0 {
		t.Fatal("com /test falhando o ciclo segue completo")
	}
}

func TestModoIntegracao_Contrato(t *testing.T) {
	casos := []struct {
		nome   string
		corpo  any
		status int
		quer   string
		querEr bool
	}{
		{"modo informado", map[string]any{"ok": true, "integration_mode": "preparations_only"}, 200, "preparations_only", false},
		{"edge velha sem o campo", map[string]any{"ok": true}, 200, "", false},
		{"ok false", map[string]any{"ok": false, "integration_mode": "preparations_only"}, 200, "", true},
		{"sem ok", map[string]any{"integration_mode": "preparations_only"}, 200, "", true},
		{"202 não é 200", map[string]any{"ok": true, "integration_mode": "preparations_only"}, 202, "", true},
		{"401", map[string]any{"ok": false}, 401, "", true},
	}
	for _, cs := range casos {
		t.Run(cs.nome, func(t *testing.T) {
			c := prepararCiclo(t, schemaComVendasItem())
			corpo, status := cs.corpo, cs.status
			c.srv.bodyFn = func(string) any { return corpo }
			c.srv.statusFn = func(string) int { return status }
			got, err := NewClient(c.cfg.AppURL, "tok", "M02").ModoIntegracao(context.Background())
			if (err != nil) != cs.querEr || got != cs.quer {
				t.Fatalf("got=%q err=%v; quer %q erro=%v", got, err, cs.quer, cs.querEr)
			}
		})
	}
}
