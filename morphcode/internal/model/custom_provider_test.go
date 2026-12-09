package model

import (
	"slices"
	"testing"
)

func TestMiniMaxPreset(t *testing.T) {
	presets := BuiltinCustomProviderPresets()
	idx := slices.IndexFunc(presets, func(p ProviderPreset) bool { return p.ID == "minimax" })
	if idx == -1 {
		t.Fatal("MiniMax preset is missing")
	}
	preset := presets[idx]
	if preset.Name != "MiniMax" || preset.BaseURL != "https://api.minimax.io/v1" || preset.Protocol != ProtocolOpenAIChat || !preset.RequiresKey {
		t.Fatalf("unexpected MiniMax configuration: %+v", preset)
	}
	want := []CustomModelSpec{
		{ID: "MiniMax-M3.1-Flash", Name: "MiniMax-M3.1-Flash", ContextWindow: 1_000_000},
		{ID: "MiniMax-M3", Name: "MiniMax-M3", ContextWindow: 1_000_000},
		{ID: "MiniMax-M4", Name: "MiniMax-M4", ContextWindow: 1_000_000},
	}
	if !slices.Equal(preset.DefaultModels, want) {
		t.Fatalf("unexpected default models: %+v", preset.DefaultModels)
	}
}
