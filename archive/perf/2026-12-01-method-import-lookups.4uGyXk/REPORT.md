# Look up admitted methods only for module aliases

The typechecker synthesizes a method import for `import m as A`. Two passes also looked up the exporting module for member imports such as `import m.{x}`, then discarded the result. A VM session creates many member imports as earlier declarations enter scope. Moving the lookup into the module-alias pattern reduced total user instructions by 5.4–6.0% over 160 distinct declarations. Elapsed-time improvement was not established.

| Worker | Whole-process user instructions | Median bytes allocated while checking the last eight declarations |
|---|---:|---:|
| Before | 56.20–56.29 billion | 105.44–105.45 million |
| Look up module aliases only | 52.95–53.25 billion | 104.07 million |
| Also scan the graph up front and bypass rewriting an alias-free graph | 52.30–53.01 billion | 102.55 million |

The additional graph scan was a local experiment. It adds a traversal even to graphs containing a module alias. The production change is confined to the two lookups.

The baseline worker used GitLab main `d085c5ab0` with the linked-session changes through `8f53d096e` and the shared type-origin map from `d3853c649`. The two candidate workers used the same compiler sources with the changes described above. All used the same linked standard library and retained the checked prelude across inputs. Each fresh process accepted `binding1 = 1` through `binding160 = 160` and returned 161 for `binding1 + binding160`. CPU 6 ran each worker under `perf stat -e instructions:u,cycles:u`. The comparison ran the three workers twice in reverse order. Cycle counts overlapped and did not show a reliable reduction. [Raw counters and allocations](samples.tsv)

A separate profile enabled `perf record -e cycles:u` only for inputs 193 through 200. The two method lookup callers accounted for about 6% of sampled cycles in the baseline. The measurements cover a linked VM development worker. The import-order fixtures also exercise the rewrite when real module aliases and same-spelled methods are present.
