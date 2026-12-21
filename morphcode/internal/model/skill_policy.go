package model

import (
	"os"
	"path/filepath"
	"strings"
)

// SkillAllowsAutoInvoke reports whether a SKILL.md may be auto-discovered and invoked by agents
// without an explicit `/slug` call.
//
// Rules:
//   - `disable-model-invocation: true` always disables auto-invocation across all scopes.
//   - `auto-invoke` / `autoInvoke` explicitly opts in (`true`) or out (`false`).
//   - When unspecified, account skills (`isAccountSkill == true`) default to manual-only (`false`),
//     while project/local ambient skills keep legacy auto-discovery (`true`).
func SkillAllowsAutoInvoke(content string, isAccountSkill bool) bool {
	normalized := strings.ReplaceAll(content, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	if len(lines) == 0 || strings.TrimSpace(lines[0]) != "---" {
		return !isAccountSkill
	}
	endIdx := -1
	for i := 1; i < len(lines); i++ {
		if strings.TrimSpace(lines[i]) == "---" {
			endIdx = i
			break
		}
	}
	if endIdx < 0 {
		return !isAccountSkill
	}

	var explicitAuto *bool
	for i := 1; i < endIdx; i++ {
		line := lines[i]
		if strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") {
			continue
		}
		key, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		lowerKey := strings.ToLower(strings.TrimSpace(key))
		cleanVal := strings.Trim(strings.TrimSpace(value), `"'`)
		switch lowerKey {
		case "disable-model-invocation", "disable_model_invocation", "disablemodelinvocation":
			if strings.EqualFold(cleanVal, "true") {
				return false
			}
		case "auto-invoke", "auto_invoke", "autoinvoke":
			if strings.EqualFold(cleanVal, "true") {
				v := true
				explicitAuto = &v
			} else if strings.EqualFold(cleanVal, "false") {
				v := false
				explicitAuto = &v
			}
		}
	}
	if explicitAuto != nil {
		return *explicitAuto
	}
	return !isAccountSkill
}

// SkillDirAllowsAutoInvoke reads `<skillDir>/SKILL.md` and reports whether the skill should be exposed
// in auto-discovery skill directories for CLIs.
func SkillDirAllowsAutoInvoke(skillDir string, isAccountSkill bool) bool {
	data, err := os.ReadFile(filepath.Join(skillDir, "SKILL.md"))
	if err != nil {
		return false
	}
	return SkillAllowsAutoInvoke(string(data), isAccountSkill)
}
