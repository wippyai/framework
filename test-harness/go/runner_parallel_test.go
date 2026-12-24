// SPDX-License-Identifier: MPL-2.0

package runner_test

import (
	"os"
	"testing"

	lua "github.com/wippyai/go-lua"
)

func TestRunnerSuiteWorkers(t *testing.T) {
	for _, scenario := range []string{
		"sequential",
		"parallel",
		"invalid_zero",
		"invalid_word",
		"invalid_fraction",
		"worker_error",
	} {
		t.Run(scenario, func(t *testing.T) {
			testRunnerSuiteWorkers(t, scenario)
		})
	}
}

func testRunnerSuiteWorkers(t *testing.T, scenario string) {
	root := "../../src/test"
	if baseline := os.Getenv("RUNNER_SOURCE_ROOT"); baseline != "" {
		root = baseline
	}
	l := lua.NewState()
	defer l.Close()
	l.SetGlobal("scenario", lua.LString(scenario))
	if err := l.DoFile(root + "/runner_verdict.lua"); err != nil {
		t.Fatal(err)
	}
	l.SetGlobal("actual_verdict", l.Get(-1))
	l.Pop(1)
	if err := l.DoFile("testdata/parallel_env.lua"); err != nil {
		t.Fatal(err)
	}
	if err := l.DoFile(root + "/runner.lua"); err != nil {
		t.Fatal(err)
	}
	module := l.Get(-1).(*lua.LTable)
	l.Pop(1)
	err := l.CallByParam(lua.P{Fn: l.GetGlobal("run_scenario"), NRet: 1, Protect: true}, module.RawGetString("main"))
	if err != nil {
		t.Fatal(err)
	}
	l.Pop(1)
	if err := l.DoString("check()"); err != nil {
		t.Fatal(err)
	}
}
