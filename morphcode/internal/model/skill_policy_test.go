package model

import "testing"

func TestSkillAllowsAutoInvokeDefaultsAndFlags(t *testing.T) {
	cases := []struct {
		name      string
		content   string
		isAccount bool
		want      bool
	}{
		{
			name:      "account skill without flags defaults off",
			content:   "---\nname: deploy\ndescription: Deploy checks\n---\n\nRun checks\n",
			isAccount: true,
			want:      false,
		},
		{
			name:      "account skill without frontmatter defaults off",
			content:   "# Plain markdown\n",
			isAccount: true,
			want:      false,
		},
		{
			name:      "account skill with auto-invoke true opts in",
			content:   "---\nname: deploy\nauto-invoke: true\n---\n\nRun checks\n",
			isAccount: true,
			want:      true,
		},
		{
			name:      "account skill with autoInvoke camelCase opts in",
			content:   "---\nname: deploy\nautoInvoke: true\n---\n\nRun checks\n",
			isAccount: true,
			want:      true,
		},
		{
			name:      "disable-model-invocation beats auto-invoke",
			content:   "---\nname: deploy\nauto-invoke: true\ndisable-model-invocation: true\n---\n\nRun checks\n",
			isAccount: true,
			want:      false,
		},
		{
			name:      "project skill without flags defaults on",
			content:   "---\nname: repo-guide\ndescription: Repo guide\n---\n\nBody\n",
			isAccount: false,
			want:      true,
		},
		{
			name:      "project skill with disable-model-invocation opts out",
			content:   "---\nname: repo-guide\ndisable-model-invocation: true\n---\n\nBody\n",
			isAccount: false,
			want:      false,
		},
		{
			name:      "project skill with auto-invoke false opts out",
			content:   "---\nname: repo-guide\nauto-invoke: false\n---\n\nBody\n",
			isAccount: false,
			want:      false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := SkillAllowsAutoInvoke(tc.content, tc.isAccount); got != tc.want {
				t.Fatalf("SkillAllowsAutoInvoke(isAccount=%v) = %v, want %v", tc.isAccount, got, tc.want)
			}
		})
	}
}
