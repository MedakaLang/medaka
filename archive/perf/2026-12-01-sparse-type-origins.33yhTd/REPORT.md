# Type origins in a session of value declarations

The resolver records the defining module for types, constructors, interfaces and effect labels. Previous value-only inputs contribute no such origins, so the resolver can skip their import paths when the table is empty. A test sibling still sees its subject's private origins while other modules see only the exported ones.

| Resolver | User instructions per session | Allocation for checking a late input |
|---|---:|---:|
| Before | 53.26–53.32 billion | 104.07 MB |
| Keep empty rows and skip their contents | 51.97–52.02 billion | 98.47–98.48 MB |
| Store only modules with origins | 49.66–49.97 billion | 93.80 MB |

Each fresh VM worker accepted 160 distinct declarations, then evaluated the sum of the first and last bindings and returned 161. Both rounds ran all three workers on CPU 6 in opposite orders. Instructions cover the whole process. Allocation is the median of the final eight declaration checks. The sparse table saved about 10 MB per late check. Its cycle counts did not improve. [Raw counters](sessions.tsv)

The workers use the linked-session compiler and the alias-import change from MedakaLang/medaka#4807. The source change was then applied separately to GitLab main at `0474b3873`.

On that base, the installed VM's four-import program ran in 187.28 ms before and 186.18 ms after the change, with 882.54 and 882.53 million user instructions. The Fibonacci-zero control ran in 59.72 and 58.46 ms with 242.37 million instructions in both arms. Both installations used default collector settings, checked one user module and selected linked, user-only lowering. Medians cover 15 alternating elapsed-time pairs and seven separate counter pairs on CPU 7. The instruction counts show that the long-session saving does not materially change ordinary startup. [Installed samples](installed.tsv)
