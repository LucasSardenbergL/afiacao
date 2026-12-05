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
	"oMuzw2a3eHqPfSh+g3UmaZ3gsR5GFABnk9LkoqHPAr4=", // [0] CI — gerada em 2026-12-05
	"P3zm+mfrSTbpd7ux4cVwN31fMawMYpsRDWCscg+bWwY=", // [1] recuperação — gerada em 2026-12-05
}
