package ci

// Keep the existing pinned action revisions and toolchain. The evented Linux
// job deliberately retains its separate mise action pin.
cueVersion:   "v0.18.1"
#checkout:    "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
#mise:        "jdx/mise-action@409a78585f16b1cb5a75497118d8054c35839b01"
#miseVersion: "2026.12.11"
#sharedCI:    "6ef9d2e4bb1b1e1bcd3b33fad962d0de7e29d106"

#Workflow: {
	name: string
	on:   {[string]: _}
	jobs: {[string]: {...}}
	...
}
workflows: {[string]: #Workflow}
