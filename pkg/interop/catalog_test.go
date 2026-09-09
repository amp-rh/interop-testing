package interop

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLoadCatalog_Embedded(t *testing.T) {
	cat, err := LoadCatalog()
	if err != nil {
		t.Fatalf("LoadCatalog() error: %v", err)
	}
	if len(cat.Products) == 0 {
		t.Fatal("expected at least one product in embedded catalog")
	}
	// Verify known products exist
	for _, id := range []string{"opp", "cnv", "acm"} {
		p, ok := cat.Products[id]
		if !ok {
			t.Errorf("expected product %q in catalog", id)
			continue
		}
		if p.DisplayName == "" {
			t.Errorf("product %q has empty display_name", id)
		}
		if len(p.Steps) == 0 {
			t.Errorf("product %q has no steps", id)
		}
	}
}

func TestLoadCatalog_Override(t *testing.T) {
	dir := t.TempDir()
	customCatalog := filepath.Join(dir, "custom.yaml")
	err := os.WriteFile(customCatalog, []byte(`
products:
  custom:
    display_name: "Custom Product"
    steps:
      - name: run
        command: ["/bin/echo", "hello"]
        timeout: 5m
`), 0o644)
	if err != nil {
		t.Fatalf("writing custom catalog: %v", err)
	}

	t.Setenv("OTE_INTEROP_CATALOG", customCatalog)

	cat, err := LoadCatalog()
	if err != nil {
		t.Fatalf("LoadCatalog() with override error: %v", err)
	}
	if _, ok := cat.Products["custom"]; !ok {
		t.Error("expected 'custom' product from override catalog")
	}
	if len(cat.Products) != 1 {
		t.Errorf("expected 1 product, got %d", len(cat.Products))
	}
}

func TestLoadCatalog_OverrideNotFound(t *testing.T) {
	t.Setenv("OTE_INTEROP_CATALOG", "/nonexistent/path.yaml")

	_, err := LoadCatalog()
	if err == nil {
		t.Fatal("expected error for nonexistent override")
	}
}

func TestParseCatalog_Valid(t *testing.T) {
	data := []byte(`
products:
  test:
    display_name: "Test Product"
    steps:
      - name: setup
        command: ["/bin/bash", "-c", "echo setup"]
        timeout: 10m
      - name: verify
        command: ["/bin/bash", "-c", "echo verify"]
        timeout: 20m
`)
	cat, err := ParseCatalog(data)
	if err != nil {
		t.Fatalf("ParseCatalog() error: %v", err)
	}
	p := cat.Products["test"]
	if p.DisplayName != "Test Product" {
		t.Errorf("display_name = %q, want %q", p.DisplayName, "Test Product")
	}
	if len(p.Steps) != 2 {
		t.Fatalf("expected 2 steps, got %d", len(p.Steps))
	}
	if p.Steps[0].Timeout != 10*time.Minute {
		t.Errorf("step 0 timeout = %v, want 10m", p.Steps[0].Timeout)
	}
	if p.Steps[1].Name != "verify" {
		t.Errorf("step 1 name = %q, want %q", p.Steps[1].Name, "verify")
	}
}

func TestParseCatalog_InvalidYAML(t *testing.T) {
	_, err := ParseCatalog([]byte(`{{{not yaml`))
	if err == nil {
		t.Fatal("expected error for invalid YAML")
	}
}

func TestValidate_Errors(t *testing.T) {
	tests := []struct {
		name string
		yaml string
		want string
	}{
		{
			name: "no products",
			yaml: `products: {}`,
			want: "catalog has no products",
		},
		{
			name: "missing display_name",
			yaml: `
products:
  x:
    display_name: ""
    steps:
      - name: s
        command: ["/bin/echo"]
        timeout: 1m`,
			want: "has no display_name",
		},
		{
			name: "no steps",
			yaml: `
products:
  x:
    display_name: "X"
    steps: []`,
			want: "has no steps",
		},
		{
			name: "step missing name",
			yaml: `
products:
  x:
    display_name: "X"
    steps:
      - name: ""
        command: ["/bin/echo"]
        timeout: 1m`,
			want: "has no name",
		},
		{
			name: "step missing command",
			yaml: `
products:
  x:
    display_name: "X"
    steps:
      - name: s
        command: []
        timeout: 1m`,
			want: "has no command",
		},
		{
			name: "step zero timeout",
			yaml: `
products:
  x:
    display_name: "X"
    steps:
      - name: s
        command: ["/bin/echo"]
        timeout: 0s`,
			want: "non-positive timeout",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := ParseCatalog([]byte(tt.yaml))
			if err == nil {
				t.Fatal("expected validation error")
			}
			if got := err.Error(); !contains(got, tt.want) {
				t.Errorf("error = %q, want substring %q", got, tt.want)
			}
		})
	}
}

func contains(s, substr string) bool {
	return len(s) >= len(substr) && searchSubstring(s, substr)
}

func searchSubstring(s, substr string) bool {
	for i := 0; i <= len(s)-len(substr); i++ {
		if s[i:i+len(substr)] == substr {
			return true
		}
	}
	return false
}
