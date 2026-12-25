package ci

workflows: "ci.yml": {
	// Order: the Linux tests, then macOS and Windows; a failed job cancels the rest.
	// A pull request starts CI once, when it is opened or marked ready for review; drafts and later
	// pushes start nothing. Comment `/ci` or `run ci` on the pull request to run it for the last commit
	// (ci-command.yml); `manual-result` then copies the result to that commit.
	name: "CI"
	on: {
		push: branches:      ["main"]
		pull_request: types: ["opened", "reopened", "ready_for_review"]
		workflow_dispatch: null
	}

	// A pull request and the manual runs on its branch share a group, so a new run replaces the old one.
	concurrency: {
		group:                "ci-${{ github.event.pull_request.head.label || format('{0}:{1}', github.repository_owner, github.ref_name) }}"
		"cancel-in-progress": true
	}
	permissions: contents: "read"
	jobs: {
		linux: {
			name:              "test (ubuntu-latest)"
			if:                "github.event_name != 'pull_request' || !github.event.pull_request.draft"
			"runs-on":         "ubuntu-latest"
			"timeout-minutes": 30
			permissions: {
				contents: "read"
				actions:  "write" // cancel the run on failure
			}
			steps: [{
				uses: #checkout // v7.0.1
			}, {
				uses: #mise // v5.6.2
				with: version: #miseVersion
			}, {
				run: "zig version"
			}, {
				run: "zig build test --summary all"
			}, {
				name: "Cancel whole run on failure"
				if:   "failure()"
				env: GH_TOKEN: "${{ github.token }}"
				run: "gh run cancel ${{ github.run_id }} --repo ${{ github.repository }}"
			}]
		}
		"evented-linux": {
			name:              "evented (ubuntu-latest)"
			if:                "github.event_name != 'pull_request' || !github.event.pull_request.draft"
			"runs-on":         "ubuntu-latest" // io_uring
			"timeout-minutes": 30
			permissions: {
				contents: "read"
				actions:  "write" // cancel the run on failure
			}
			steps: [{
				uses: #checkout // v7.0.1
			}, {
				uses: "jdx/mise-action@6612f0ef07ed2a736cd1e00a94a065522dd41195" // v5.2.5
				with: version: #miseVersion
			}, {
				run: "zig version"
			}, {
				name:  "Evented runtime tests (Debug; optimized builds hit an upstream fiber bug)"
				run:   #"zig test src/root.zig --test-filter evented 2>&1 | tee evented.log; test "${PIPESTATUS[0]}" -eq 0"#
				shell: "bash"
			}, {
				name:  "Fail if the evented tests were all skipped"
				shell: "bash"
				run: """
					if grep -q "evented.test.Runtime: spawn and await...SKIP" evented.log; then
					  echo "evented backend unavailable on this runner"; exit 1
					fi

					"""
			}, {
				name: "Cancel whole run on failure"
				if:   "failure()"
				env: GH_TOKEN: "${{ github.token }}"
				run: "gh run cancel ${{ github.run_id }} --repo ${{ github.repository }}"
			}]
		}
		test: {
			name:              "test (${{ matrix.os }})"
			needs:             ["linux", "evented-linux"]
			"runs-on":         "${{ matrix.os }}"
			"timeout-minutes": 30
			permissions: {
				contents: "read"
				actions:  "write" // cancel the run on failure
			}
			strategy: {
				"fail-fast": true
				matrix: os: ["windows-latest", "macos-latest"]
			}
			steps: [{
				uses: #checkout // v7.0.1
			}, {
				uses: #mise // v5.6.2
				with: version: #miseVersion
			}, {
				run: "zig version"
			}, {
				run: "zig build test --summary all"
			}, {
				name:  "Cancel whole run on failure"
				if:    "failure()"
				shell: "bash"
				env: GH_TOKEN: "${{ github.token }}"
				run: "gh run cancel ${{ github.run_id }} --repo ${{ github.repository }}"
			}]
		}
		"evented-macos": {
			name:              "evented (macos-latest)"
			needs:             ["linux", "evented-linux"]
			"runs-on":         "macos-latest" // libdispatch
			"timeout-minutes": 30
			permissions: {
				contents: "read"
				actions:  "write" // cancel the run on failure
			}
			steps: [{
				uses: #checkout // v7.0.1
			}, {
				uses: #mise // v5.6.2
				with: version: #miseVersion
			}, {
				run: "zig version"
			}, {
				name:  "Evented runtime tests (Debug; optimized builds hit an upstream fiber bug)"
				run:   #"zig test src/root.zig --test-filter evented 2>&1 | tee evented.log; test "${PIPESTATUS[0]}" -eq 0"#
				shell: "bash"
			}, {
				name:  "Fail if the evented tests were all skipped"
				shell: "bash"
				run: """
					if grep -q "evented.test.Runtime: spawn and await...SKIP" evented.log; then
					  echo "evented backend unavailable on this runner"; exit 1
					fi

					"""
			}, {
				name: "Cancel whole run on failure"
				if:   "failure()"
				env: GH_TOKEN: "${{ github.token }}"
				run: "gh run cancel ${{ github.run_id }} --repo ${{ github.repository }}"
			}]
		}
		"manual-result": {
			name:  "manual result"
			needs: ["linux", "evented-linux", "test", "evented-macos"]
			if:    "always() && github.event_name == 'workflow_dispatch'"
			permissions: statuses: "write"
			uses: "pyrlyn/ci/.github/workflows/ci-report.yml@\(#sharedCI)"
			with: needs: "${{ toJSON(needs) }}"
		}
	}
}
