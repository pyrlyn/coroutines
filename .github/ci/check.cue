package ci

// This workflow is generated from CUE too. It runs on changes to the generator,
// source or output, including pushes to an existing pull request.
workflows: "ci-generated.yml": {
	name: "CI configuration"
	on: {
		push: {
			branches: ["main"]
			paths:    [".github/ci/**", ".github/workflows/**"]
		}
		pull_request: {
			types: ["opened", "synchronize", "reopened", "ready_for_review"]
			paths: [".github/ci/**", ".github/workflows/**"]
		}
		workflow_dispatch: null
	}
	permissions: contents: "read"
	jobs: generated: {
		name:              "Verify generated workflows"
		"runs-on":         "ubuntu-latest"
		"timeout-minutes": 5
		steps: [{
			uses: #checkout
			with: "persist-credentials": false
		}, {
			uses: "cue-lang/setup-cue@b0e30e540a2dae47304ebf16586a5b2db023b61c" // v2
			with: version: cueVersion
		}, {
			run: "python3 .github/ci/render.py --check"
		}, {
			run: "python3 -m unittest discover -s .github/ci/tests"
		}]
	}
}
