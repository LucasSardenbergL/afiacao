package assinatura

// ChavesProducao — chaves PÚBLICAS Ed25519 (base64 padrão) em que o conector confia para instalar
// uma versão. Não são segredo. As privadas correspondentes:
//   - [0] CI: secret SAYERSYNC_ASSINATURA_CHAVE do Environment `sayersync-release`;
//   - [1] recuperação: offline, com o founder (gerenciador de senhas).
//
// Geradas pelo founder com connector/sayersync/gerar-chaves-assinatura.sh. TROCAR uma chave é
// publicar uma versão (assinada por uma chave AINDA confiável) com a lista nova — o conector que
// já está na loja só aceita o que a lista DELE aceita.
var ChavesProducao = []string{
	// preenchidas com a saída do gerar-chaves-assinatura.sh
}
