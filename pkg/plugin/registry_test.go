package plugin

import (
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/RedHatQE/interop-testing/pkg/interop"
)

func testCatalog() *interop.Catalog {
	return &interop.Catalog{
		Products: map[string]interop.Product{
			"alpha": {
				DisplayName: "Alpha Product",
				Steps: []interop.Step{
					{Name: "deploy", Command: []string{"/bin/echo", "deploy"}, Timeout: 10 * time.Minute},
					{Name: "test", Command: []string{"/bin/echo", "test"}, Timeout: 20 * time.Minute},
				},
			},
			"beta": {
				DisplayName: "Beta Product",
				Steps: []interop.Step{
					{Name: "run", Command: []string{"/bin/echo", "run"}, Timeout: 15 * time.Minute},
				},
			},
		},
	}
}

func TestBuildExtension_Specs(t *testing.T) {
	cat := testCatalog()
	ext := BuildExtension(cat)
	specs := ext.GetSpecs()

	// 2 steps for alpha + 1 step for beta = 3 specs
	if len(specs) != 3 {
		t.Fatalf("expected 3 specs, got %d", len(specs))
	}

	// Collect spec names
	names := make([]string, len(specs))
	for i, s := range specs {
		names[i] = s.Name
	}
	sort.Strings(names)

	expected := []string{
		"[interop] alpha / deploy",
		"[interop] alpha / test",
		"[interop] beta / run",
	}

	for i, exp := range expected {
		if names[i] != exp {
			t.Errorf("spec[%d] name = %q, want %q", i, names[i], exp)
		}
	}
}

func TestBuildExtension_SpecProperties(t *testing.T) {
	cat := testCatalog()
	ext := BuildExtension(cat)
	specs := ext.GetSpecs()

	for _, spec := range specs {
		// All specs should have Run function
		if spec.Run == nil {
			t.Errorf("spec %q has nil Run", spec.Name)
		}

		// Check labels
		if !spec.Labels.Has("interop") {
			t.Errorf("spec %q missing 'interop' label", spec.Name)
		}

		// Check tags
		if spec.Tags["product"] == "" {
			t.Errorf("spec %q missing 'product' tag", spec.Name)
		}
		if spec.Tags["step"] == "" {
			t.Errorf("spec %q missing 'step' tag", spec.Name)
		}

		// Check source is set (AddSpecs sets this)
		if spec.Source == "" {
			t.Errorf("spec %q has empty source", spec.Name)
		}
	}
}

func TestBuildExtension_Suites(t *testing.T) {
	cat := testCatalog()
	ext := BuildExtension(cat)

	// Check that we can get the "all" suite
	allSuite, err := ext.GetSuite("interop/all")
	if err != nil {
		t.Fatalf("getting interop/all suite: %v", err)
	}
	if allSuite.Description != "All interop layered-product tests" {
		t.Errorf("all suite description = %q", allSuite.Description)
	}

	// Check per-product suites
	for _, pid := range []string{"alpha", "beta"} {
		suiteName := "interop/" + pid
		suite, err := ext.GetSuite(suiteName)
		if err != nil {
			t.Errorf("getting suite %q: %v", suiteName, err)
			continue
		}
		if suite.Description == "" {
			t.Errorf("suite %q has empty description", suiteName)
		}
		// Each product suite should have qualifiers
		if len(suite.Qualifiers) == 0 {
			t.Errorf("suite %q has no qualifiers", suiteName)
		}
	}
}

func TestBuildRegistry(t *testing.T) {
	cat := testCatalog()
	registry := BuildRegistry(cat)

	// Registry should have the extension
	ext := registry.Get("openshift:interop:interop-tests")
	if ext == nil {
		t.Fatal("expected extension 'openshift:interop:interop-tests' in registry")
	}

	specs := ext.GetSpecs()
	if len(specs) != 3 {
		t.Errorf("expected 3 specs in registry, got %d", len(specs))
	}
}

func TestBuildExtension_WithEmbeddedCatalog(t *testing.T) {
	// Test with the real embedded catalog
	cat, err := interop.LoadCatalog()
	if err != nil {
		t.Fatalf("LoadCatalog() error: %v", err)
	}

	ext := BuildExtension(cat)
	specs := ext.GetSpecs()

	// Should have specs for opp, cnv, acm (2 steps each = 6 total)
	if len(specs) != 6 {
		t.Fatalf("expected 6 specs from embedded catalog, got %d", len(specs))
	}

	// Verify all expected test names
	nameSet := make(map[string]bool)
	for _, s := range specs {
		nameSet[s.Name] = true
	}

	expectedNames := []string{
		"[interop] acm / deploy",
		"[interop] acm / test",
		"[interop] cnv / deploy",
		"[interop] cnv / test",
		"[interop] opp / deploy",
		"[interop] opp / test",
	}

	for _, name := range expectedNames {
		if !nameSet[name] {
			t.Errorf("missing expected spec: %q", name)
		}
	}
}

func TestBuildExtension_SuiteQualifiers(t *testing.T) {
	cat := testCatalog()
	ext := BuildExtension(cat)

	// The alpha suite should have a qualifier containing "alpha"
	suite, err := ext.GetSuite("interop/alpha")
	if err != nil {
		t.Fatalf("getting interop/alpha suite: %v", err)
	}

	found := false
	for _, q := range suite.Qualifiers {
		if strings.Contains(q, "alpha") {
			found = true
			break
		}
	}
	if !found {
		t.Error("expected qualifier containing 'alpha' in interop/alpha suite")
	}
}

func TestStepResultToOTE_Pass(t *testing.T) {
	r := &interop.StepResult{
		ProductID: "opp",
		StepName:  "deploy",
		Passed:    true,
		Stdout:    "success",
		Duration:  5 * time.Second,
	}

	res := stepResultToOTE(r)
	if string(res.Result) != "passed" {
		t.Errorf("Result = %q, want %q", res.Result, "passed")
	}
	if res.Output != "success" {
		t.Errorf("Output = %q, want %q", res.Output, "success")
	}
}

func TestStepResultToOTE_Fail(t *testing.T) {
	r := &interop.StepResult{
		ProductID: "cnv",
		StepName:  "test",
		Error:     "command failed",
		Stderr:    "error output",
		Duration:  3 * time.Second,
	}

	res := stepResultToOTE(r)
	if string(res.Result) != "failed" {
		t.Errorf("Result = %q, want %q", res.Result, "failed")
	}
	if res.Error != "command failed" {
		t.Errorf("Error = %q, want %q", res.Error, "command failed")
	}
}

func TestStepResultToOTE_Skip(t *testing.T) {
	r := &interop.StepResult{
		ProductID: "acm",
		StepName:  "deploy",
		Skipped:   true,
		Stdout:    "skip reason",
		Duration:  1 * time.Second,
	}

	res := stepResultToOTE(r)
	if string(res.Result) != "skipped" {
		t.Errorf("Result = %q, want %q", res.Result, "skipped")
	}
}

func TestSortedKeys(t *testing.T) {
	m := map[string]interop.Product{
		"charlie": {},
		"alpha":   {},
		"bravo":   {},
	}
	keys := sortedKeys(m)
	expected := []string{"alpha", "bravo", "charlie"}
	for i, k := range keys {
		if k != expected[i] {
			t.Errorf("key[%d] = %q, want %q", i, k, expected[i])
		}
	}
}

