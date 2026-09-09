package interop

import (
	"encoding/xml"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestResultToTestCase_Passed(t *testing.T) {
	r := &StepResult{
		ProductID: "opp",
		StepName:  "deploy",
		Passed:    true,
		Duration:  5 * time.Second,
		Stdout:    "deploy output",
	}

	tc := ResultToTestCase(r)

	if tc.Name != "[interop] opp / deploy" {
		t.Errorf("Name = %q, want %q", tc.Name, "[interop] opp / deploy")
	}
	if tc.Classname != "interop.opp" {
		t.Errorf("Classname = %q, want %q", tc.Classname, "interop.opp")
	}
	if tc.Time != 5.0 {
		t.Errorf("Time = %f, want 5.0", tc.Time)
	}
	if tc.Failure != nil {
		t.Error("expected nil Failure for passed test")
	}
	if tc.Skipped != nil {
		t.Error("expected nil Skipped for passed test")
	}
	if tc.SystemOut != "deploy output" {
		t.Errorf("SystemOut = %q, want %q", tc.SystemOut, "deploy output")
	}
}

func TestResultToTestCase_Failed(t *testing.T) {
	r := &StepResult{
		ProductID: "cnv",
		StepName:  "test",
		ExitCode:  1,
		Duration:  10 * time.Second,
		Error:     "step \"test\" failed with exit code 1",
		Stderr:    "error output",
	}

	tc := ResultToTestCase(r)

	if tc.Failure == nil {
		t.Fatal("expected non-nil Failure for failed test")
	}
	if tc.Failure.Message != r.Error {
		t.Errorf("Failure.Message = %q, want %q", tc.Failure.Message, r.Error)
	}
	if tc.Failure.Output != "error output" {
		t.Errorf("Failure.Output = %q, want %q", tc.Failure.Output, "error output")
	}
}

func TestResultToTestCase_Skipped(t *testing.T) {
	r := &StepResult{
		ProductID: "acm",
		StepName:  "deploy",
		ExitCode:  ExitCodeSkip,
		Skipped:   true,
		Duration:  1 * time.Second,
	}

	tc := ResultToTestCase(r)

	if tc.Skipped == nil {
		t.Fatal("expected non-nil Skipped for skipped test")
	}
	if tc.Failure != nil {
		t.Error("expected nil Failure for skipped test")
	}
}

func TestResultToTestCase_FailedWithoutExplicitError(t *testing.T) {
	r := &StepResult{
		ProductID: "opp",
		StepName:  "test",
		ExitCode:  2,
		Duration:  3 * time.Second,
	}

	tc := ResultToTestCase(r)

	if tc.Failure == nil {
		t.Fatal("expected non-nil Failure")
	}
	if tc.Failure.Message != "exit code 2" {
		t.Errorf("Failure.Message = %q, want %q", tc.Failure.Message, "exit code 2")
	}
}

func TestWriteJUnitReport(t *testing.T) {
	dir := t.TempDir()
	results := []*StepResult{
		{ProductID: "opp", StepName: "deploy", Passed: true, Duration: 2 * time.Second, Stdout: "ok"},
		{ProductID: "opp", StepName: "test", Skipped: true, ExitCode: ExitCodeSkip, Duration: 1 * time.Second},
		{ProductID: "cnv", StepName: "test", ExitCode: 1, Duration: 5 * time.Second, Error: "failed", Stderr: "err"},
	}

	err := WriteJUnitReport(results, "interop/all", dir)
	if err != nil {
		t.Fatalf("WriteJUnitReport() error: %v", err)
	}

	path := filepath.Join(dir, "junit_interop.xml")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading junit file: %v", err)
	}

	// Parse and validate the XML structure
	var suites JUnitTestSuites
	if err := xml.Unmarshal(data, &suites); err != nil {
		t.Fatalf("unmarshaling jUnit XML: %v", err)
	}

	if len(suites.Suites) != 1 {
		t.Fatalf("expected 1 suite, got %d", len(suites.Suites))
	}

	suite := suites.Suites[0]
	if suite.Name != "interop/all" {
		t.Errorf("suite.Name = %q, want %q", suite.Name, "interop/all")
	}
	if suite.Tests != 3 {
		t.Errorf("suite.Tests = %d, want 3", suite.Tests)
	}
	if suite.Failures != 1 {
		t.Errorf("suite.Failures = %d, want 1", suite.Failures)
	}
	if suite.Skipped != 1 {
		t.Errorf("suite.Skipped = %d, want 1", suite.Skipped)
	}
	if len(suite.TestCases) != 3 {
		t.Errorf("len(TestCases) = %d, want 3", len(suite.TestCases))
	}
}

func TestWriteJUnitReport_CreatesDir(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "nested", "dir")
	results := []*StepResult{
		{ProductID: "opp", StepName: "deploy", Passed: true, Duration: time.Second},
	}

	err := WriteJUnitReport(results, "test", dir)
	if err != nil {
		t.Fatalf("WriteJUnitReport() error: %v", err)
	}

	if _, err := os.Stat(filepath.Join(dir, "junit_interop.xml")); err != nil {
		t.Errorf("expected junit file to exist: %v", err)
	}
}
