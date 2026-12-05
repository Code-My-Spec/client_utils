# Structure check cases

`cases.json` is what any stack's structure check must agree on: each case is a
structure file (as data), the references a stack's tooling found, and the
violations expected, each by `rule`, `from`, `to`, `file` and `line`. A check
written for another stack runs these same cases, so every stack means the same
thing by the same structure file.
