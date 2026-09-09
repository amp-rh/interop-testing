// Package plugin builds the OTE registry: suites interop/all + interop/{product},
// one native spec per step.
package plugin

import (
	"context"
	"fmt"
	"sort"

	"github.com/openshift-eng/openshift-tests-extension/pkg/extension"
	et "github.com/openshift-eng/openshift-tests-extension/pkg/extension/extensiontests"
	"github.com/openshift-eng/openshift-tests-extension/pkg/util/sets"

	"github.com/RedHatQE/interop-testing/pkg/interop"
)

// BuildExtension creates an OTE Extension from the interop catalog,
// registering suites and test specs for each product and step.
func BuildExtension(cat *interop.Catalog) *extension.Extension {
	ext := extension.NewExtension("openshift", "interop", "interop-tests")

	runner := interop.NewRunner()

	// Sort product IDs for deterministic ordering
	productIDs := sortedKeys(cat.Products)

	var allSpecs et.ExtensionTestSpecs

	for _, pid := range productIDs {
		product := cat.Products[pid]
		for _, step := range product.Steps {
			spec := buildSpec(pid, product, step, runner)
			allSpecs = append(allSpecs, spec)
		}
	}

	ext.AddSpecs(allSpecs)

	// Register the "all" suite (matches all specs from this extension)
	ext.AddSuite(extension.Suite{
		Name:        "interop/all",
		Description: "All interop layered-product tests",
	})

	// Register per-product suites
	for _, pid := range productIDs {
		product := cat.Products[pid]
		suiteName := fmt.Sprintf("interop/%s", pid)
		qualifier := fmt.Sprintf("name.contains('[interop] %s /')", pid)
		ext.AddSuite(extension.Suite{
			Name:        suiteName,
			Description: fmt.Sprintf("Interop tests for %s", product.DisplayName),
			Qualifiers:  []string{qualifier},
		})
	}

	return ext
}

// BuildRegistry creates an OTE Registry with the interop extension.
func BuildRegistry(cat *interop.Catalog) *extension.Registry {
	registry := extension.NewRegistry()
	ext := BuildExtension(cat)
	registry.Register(ext)
	return registry
}

// buildSpec creates a single ExtensionTestSpec for one product step.
func buildSpec(productID string, product interop.Product, step interop.Step, runner *interop.Runner) *et.ExtensionTestSpec {
	testName := fmt.Sprintf("[interop] %s / %s", productID, step.Name)

	// Capture step and runner in closure
	capturedStep := step
	capturedRunner := runner
	capturedProductID := productID

	spec := &et.ExtensionTestSpec{
		Name:      testName,
		Lifecycle: et.LifecycleBlocking,
		Labels:    sets.New[string]("interop", productID, step.Name),
		Tags: map[string]string{
			"product": productID,
			"step":    step.Name,
		},
		Run: func(ctx context.Context) *et.ExtensionTestResult {
			result := capturedRunner.RunStep(capturedProductID, capturedStep)
			return stepResultToOTE(result)
		},
		Timeout: step.Timeout,
	}

	return spec
}

// stepResultToOTE converts a StepResult to an OTE ExtensionTestResult.
func stepResultToOTE(r *interop.StepResult) *et.ExtensionTestResult {
	res := &et.ExtensionTestResult{
		Name:     fmt.Sprintf("[interop] %s / %s", r.ProductID, r.StepName),
		Duration: r.Duration.Milliseconds(),
	}

	switch {
	case r.Skipped:
		res.Result = et.ResultSkipped
		res.Output = r.Stdout
	case r.Passed:
		res.Result = et.ResultPassed
		res.Output = r.Stdout
	default:
		res.Result = et.ResultFailed
		res.Error = r.Error
		res.Output = r.Stderr
	}

	return res
}

// sortedKeys returns the keys of a map in sorted order.
func sortedKeys(m map[string]interop.Product) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

