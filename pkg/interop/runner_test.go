package interop

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"testing"
	"time"
)

// TestHelperProcess is the test helper for mocking exec.Command.
// It is invoked as a subprocess by the test helper pattern.
func TestHelperProcess(t *testing.T) {
	if os.Getenv("GO_TEST_HELPER_PROCESS") != "1" {
		return
	}
	defer os.Exit(0)

	action := os.Getenv("GO_TEST_HELPER_ACTION")
	switch action {
	case "pass":
		fmt.Fprintln(os.Stdout, "test passed")
		os.Exit(0)
	case "fail":
		fmt.Fprintln(os.Stderr, "test failed")
		os.Exit(1)
	case "skip":
		fmt.Fprintln(os.Stdout, "skipping")
		os.Exit(ExitCodeSkip)
	case "exit42":
		os.Exit(42)
	case "slow":
		// Sleep longer than any test timeout to trigger deadline exceeded
		time.Sleep(10 * time.Second)
		os.Exit(0)
	default:
		fmt.Fprintf(os.Stderr, "unknown helper action: %s\n", action)
		os.Exit(1)
	}
}

// fakeCommandRunner returns a CommandRunner that delegates to TestHelperProcess
// with the given action set via environment variable.
func fakeCommandRunner(action string) CommandRunner {
	return func(ctx context.Context, name string, args ...string) *exec.Cmd {
		cs := []string{"-test.run=TestHelperProcess", "--"}
		cmd := exec.CommandContext(ctx, os.Args[0], cs...)
		cmd.Env = append(os.Environ(),
			"GO_TEST_HELPER_PROCESS=1",
			"GO_TEST_HELPER_ACTION="+action,
		)
		return cmd
	}
}

func TestRunStep_Pass(t *testing.T) {
	r := &Runner{CmdRunner: fakeCommandRunner("pass")}
	step := Step{
		Name:    "test-pass",
		Command: []string{"/bin/bash", "-c", "echo pass"},
		Timeout: 30 * time.Second,
	}

	result := r.RunStep("myproduct", step)

	if !result.Passed {
		t.Errorf("expected Passed=true, got false")
	}
	if result.Skipped {
		t.Errorf("expected Skipped=false, got true")
	}
	if result.ExitCode != 0 {
		t.Errorf("expected ExitCode=0, got %d", result.ExitCode)
	}
	if result.ProductID != "myproduct" {
		t.Errorf("expected ProductID=myproduct, got %q", result.ProductID)
	}
	if result.StepName != "test-pass" {
		t.Errorf("expected StepName=test-pass, got %q", result.StepName)
	}
	if result.Duration <= 0 {
		t.Error("expected positive duration")
	}
	if result.Stdout == "" {
		t.Error("expected non-empty stdout")
	}
}

func TestRunStep_Fail(t *testing.T) {
	r := &Runner{CmdRunner: fakeCommandRunner("fail")}
	step := Step{
		Name:    "test-fail",
		Command: []string{"/bin/bash", "-c", "exit 1"},
		Timeout: 30 * time.Second,
	}

	result := r.RunStep("myproduct", step)

	if result.Passed {
		t.Error("expected Passed=false")
	}
	if result.Skipped {
		t.Error("expected Skipped=false")
	}
	if result.ExitCode != 1 {
		t.Errorf("expected ExitCode=1, got %d", result.ExitCode)
	}
	if result.Error == "" {
		t.Error("expected non-empty Error")
	}
}

func TestRunStep_Skip(t *testing.T) {
	r := &Runner{CmdRunner: fakeCommandRunner("skip")}
	step := Step{
		Name:    "test-skip",
		Command: []string{"/bin/bash", "-c", "exit 66"},
		Timeout: 30 * time.Second,
	}

	result := r.RunStep("myproduct", step)

	if result.Passed {
		t.Error("expected Passed=false")
	}
	if !result.Skipped {
		t.Error("expected Skipped=true")
	}
	if result.ExitCode != ExitCodeSkip {
		t.Errorf("expected ExitCode=%d, got %d", ExitCodeSkip, result.ExitCode)
	}
}

func TestRunStep_Timeout(t *testing.T) {
	r := &Runner{CmdRunner: fakeCommandRunner("slow")}
	step := Step{
		Name:    "test-timeout",
		Command: []string{"/bin/bash", "-c", "sleep 999"},
		Timeout: 200 * time.Millisecond,
	}

	result := r.RunStep("myproduct", step)

	if result.Passed {
		t.Error("expected Passed=false for timeout")
	}
	if result.Skipped {
		t.Error("expected Skipped=false for timeout")
	}
	if result.Error == "" {
		t.Error("expected non-empty Error for timeout")
	}
}

func TestRunStep_EmptyCommand(t *testing.T) {
	r := NewRunner()
	step := Step{
		Name:    "empty",
		Command: []string{},
		Timeout: time.Second,
	}

	result := r.RunStep("prod", step)
	if result.Error == "" {
		t.Error("expected error for empty command")
	}
}

func TestRunStep_NonzeroExit(t *testing.T) {
	r := &Runner{CmdRunner: fakeCommandRunner("exit42")}
	step := Step{
		Name:    "test-exit42",
		Command: []string{"/bin/bash", "-c", "exit 42"},
		Timeout: 30 * time.Second,
	}

	result := r.RunStep("myproduct", step)

	if result.Passed {
		t.Error("expected Passed=false")
	}
	if result.Skipped {
		t.Error("expected Skipped=false for non-66 exit")
	}
	if result.ExitCode != 42 {
		t.Errorf("expected ExitCode=42, got %d", result.ExitCode)
	}
}

func TestNewRunner(t *testing.T) {
	r := NewRunner()
	if r.CmdRunner == nil {
		t.Fatal("expected non-nil CmdRunner")
	}
}
