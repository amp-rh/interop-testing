package interop

import (
	"encoding/xml"
	"fmt"
	"os"
	"path/filepath"
)

// JUnitTestSuites is the top-level container for jUnit XML output.
type JUnitTestSuites struct {
	XMLName xml.Name         `xml:"testsuites"`
	Suites  []JUnitTestSuite `xml:"testsuite"`
}

// JUnitTestSuite represents a single test suite in jUnit XML.
type JUnitTestSuite struct {
	XMLName    xml.Name        `xml:"testsuite"`
	Name       string          `xml:"name,attr"`
	Tests      int             `xml:"tests,attr"`
	Failures   int             `xml:"failures,attr"`
	Skipped    int             `xml:"skipped,attr"`
	Time       float64         `xml:"time,attr"`
	TestCases  []JUnitTestCase `xml:"testcase"`
}

// JUnitTestCase represents a single test case in jUnit XML.
type JUnitTestCase struct {
	XMLName   xml.Name          `xml:"testcase"`
	Name      string            `xml:"name,attr"`
	Classname string            `xml:"classname,attr"`
	Time      float64           `xml:"time,attr"`
	Failure   *JUnitFailure     `xml:"failure,omitempty"`
	Skipped   *JUnitSkipMessage `xml:"skipped,omitempty"`
	SystemOut string            `xml:"system-out,omitempty"`
}

// JUnitFailure holds failure details in jUnit XML.
type JUnitFailure struct {
	Message string `xml:"message,attr"`
	Output  string `xml:",chardata"`
}

// JUnitSkipMessage holds skip details in jUnit XML.
type JUnitSkipMessage struct {
	Message string `xml:"message,attr,omitempty"`
}

// ResultToTestCase converts a StepResult to a JUnitTestCase.
func ResultToTestCase(r *StepResult) JUnitTestCase {
	tc := JUnitTestCase{
		Name:      fmt.Sprintf("[interop] %s / %s", r.ProductID, r.StepName),
		Classname: fmt.Sprintf("interop.%s", r.ProductID),
		Time:      r.Duration.Seconds(),
	}

	switch {
	case r.Skipped:
		tc.Skipped = &JUnitSkipMessage{
			Message: "skipped (exit 66)",
		}
	case r.Passed:
		tc.SystemOut = r.Stdout
	default:
		errMsg := r.Error
		if errMsg == "" {
			errMsg = fmt.Sprintf("exit code %d", r.ExitCode)
		}
		tc.Failure = &JUnitFailure{
			Message: errMsg,
			Output:  r.Stderr,
		}
	}

	return tc
}

// WriteJUnitReport writes a jUnit XML report from step results to the given directory.
func WriteJUnitReport(results []*StepResult, suiteName, dir string) error {
	suite := JUnitTestSuite{
		Name: suiteName,
	}

	for _, r := range results {
		tc := ResultToTestCase(r)
		suite.TestCases = append(suite.TestCases, tc)
		suite.Tests++
		if r.Skipped {
			suite.Skipped++
		} else if !r.Passed {
			suite.Failures++
		}
		suite.Time += r.Duration.Seconds()
	}

	suites := JUnitTestSuites{
		Suites: []JUnitTestSuite{suite},
	}

	data, err := xml.MarshalIndent(suites, "", "  ")
	if err != nil {
		return fmt.Errorf("marshaling jUnit XML: %w", err)
	}

	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("creating artifact dir %s: %w", dir, err)
	}

	path := filepath.Join(dir, "junit_interop.xml")
	header := []byte(xml.Header)
	content := append(header, data...)
	if err := os.WriteFile(path, content, 0o644); err != nil {
		return fmt.Errorf("writing jUnit report to %s: %w", path, err)
	}

	return nil
}
