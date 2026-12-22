package harness

// ChatImagePromptHint teaches official CLIs to embed screenshots and figures in Morph chat replies
// using local or workspace-relative paths rather than private GitHub blob/raw URLs (which require
// GitHub auth and fail to load in Morph). Morph automatically snapshots local image paths and serves
// lightweight previews.
const ChatImagePromptHint = "[Morph Code Images]\nWhen showing screenshots or images in your chat reply, embed local or workspace-relative paths (e.g. `![caption](path/to/image.png)`), not private GitHub `blob`/`raw` URLs. Morph automatically snapshots local images and serves lightweight previews in chat.\n"

func chatImagePromptHint(req TurnRequest) string {
	if req.IsStaff || req.IsInternalMemory {
		return ""
	}
	return ChatImagePromptHint
}
