package interop

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"time"
)

const (
	// ExitCodeSkip is the conventional exit code indicating a test was skipped.
	ExitCodeSkip = 66
)

// StepResult holds the outcome of executing a single step.
type StepResult struct {
	ProductID   string
	StepName    string
	ExitCode    int
	Stdout      string
	Stderr      string
	Duration    time.Duration
	Passed      bool
	Skipped     bool
	Error       string
}

// CommandRunner is the function signature for creating exec.Cmd.
// It can be replaced in tests to mock command execution.
type CommandRunner func(ctx context.Context, name string, args ...string) *exec.Cmd

// DefaultCommandRunner uses exec.CommandContext from the standard library.
func DefaultCommandRunner(ctx context.Context, name string, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, name, args...)
}

// Runner executes catalog steps via os/exec.
type Runner struct {
	// CmdRunner allows injection of a custom command runner for testing.
	CmdRunner CommandRunner
}

// NewRunner creates a Runner with the default command runner.
func NewRunner() *Runner {
	return &Runner{CmdRunner: DefaultCommandRunner}
}

// RunStep executes a single catalog step, respecting its timeout.
// Exit codes: 0 = pass, 66 = skip, anything else = fail.
func (r *Runner) RunStep(productID string, step Step) *StepResult {
	result := &StepResult{
		ProductID: productID,
		StepName:  step.Name,
	}

	ctx, cancel := context.WithTimeout(context.Background(), step.Timeout)
	defer cancel()

	start := time.Now()

	if len(step.Command) == 0 {
		result.Error = "empty command"
		result.Duration = time.Since(start)
		return result
	}

	cmd := r.CmdRunner(ctx, step.Command[0], step.Command[1:]...)

	// If Env is nil, the new process uses the calling process's environment.
	// We leave it nil by default so that the shell in command[0] resolves
	// env vars itself. Tests can set cmd.Env via a custom CmdRunner.

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	result.Duration = time.Since(start)
	result.Stdout = stdout.String()
	result.Stderr = stderr.String()

	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			result.ExitCode = -1
			result.Error = fmt.Sprintf("step %q timed out after %s", step.Name, step.Timeout)
			return result
		}
		if exitErr, ok := err.(*exec.ExitError); ok {
			result.ExitCode = exitErr.ExitCode()
		} else {
			result.ExitCode = -1
			result.Error = fmt.Sprintf("failed to execute command: %v", err)
			return result
		}
	}

	switch result.ExitCode {
	case 0:
		result.Passed = true
	case ExitCodeSkip:
		result.Skipped = true
	default:
		result.Error = fmt.Sprintf("step %q failed with exit code %d", step.Name, result.ExitCode)
	}

	return result
}
