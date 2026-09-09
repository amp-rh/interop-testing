// Package main is the entry point for the OTE interop plugin binary.
// It creates a Cobra root command with the standard OTE extension commands
// (info, list, run-suite, run-test, update, images) backed by the interop
// catalog of layered product test steps.
package main

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"

	otecmd "github.com/openshift-eng/openshift-tests-extension/pkg/cmd"

	"github.com/RedHatQE/interop-testing/pkg/interop"
	"github.com/RedHatQE/interop-testing/pkg/plugin"
)

func main() {
	cat, err := interop.LoadCatalog()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error loading interop catalog: %v\n", err)
		os.Exit(1)
	}

	registry := plugin.BuildRegistry(cat)

	root := &cobra.Command{
		Use:   "ote-plugin",
		Short: "OTE interop plugin — layered-product interoperability tests",
		Long:  "An OpenShift Tests Extension plugin that runs interoperability tests for layered products (OPP, CNV, ACM, etc.).",
	}

	root.AddCommand(otecmd.DefaultExtensionCommands(registry)...)

	if err := root.Execute(); err != nil {
		os.Exit(1)
	}
}
