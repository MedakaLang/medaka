## CPU-s (user+sys incl. children): median (n, rep-to-rep spread = max-min)
| workload | R | A1 | D1 | D1p | D0p |
|---|---|---|---|---|---|
| B_full | 565.6 (n=3, spread 64.1) | 567.4 (n=3, spread 51.6) | 458.7 (n=3, spread 90.5) | 296.8 (n=3, spread 32.2) | 167.0 (n=3, spread 10.1) |
| B_edit_hub | 380.3 (n=3, spread 16.1) | 382.6 (n=3, spread 83.3) | 326.6 (n=3, spread 52.1) | 302.3 (n=3, spread 33.0) | - |
| B_edit_leaf | 126.2 (n=3, spread 11.1) | 130.6 (n=3, spread 22.1) | 133.5 (n=3, spread 28.4) | 193.8 (n=3, spread 22.3) | - |
| U_check | 49.2 (n=3, spread 7.6) | 49.7 (n=3, spread 2.6) | 48.0 (n=3, spread 4.5) | 52.4 (n=3, spread 5.0) | - |
| U_build | 12.3 (n=3, spread 2.7) | 11.7 (n=3, spread 1.4) | 13.0 (n=3, spread 1.7) | 12.6 (n=3, spread 1.2) | - |
| U_probe | 8.4 (n=3, spread 2.2) | 9.6 (n=3, spread 1.4) | 9.2 (n=3, spread 1.4) | 8.7 (n=3, spread 1.6) | - |
| U_gates | 64.8 (n=3, spread 6.6) | 65.9 (n=3, spread 8.5) | 65.1 (n=3, spread 10.0) | 59.8 (n=3, spread 13.1) | - |
| U_emit_cli | 84.5 (n=3, spread 17.2) | 83.4 (n=3, spread 17.3) | 94.4 (n=3, spread 17.9) | 93.9 (n=3, spread 19.8) | 115.2 (n=3, spread 2.0) |
| U_emit_drv | 49.1 (n=3, spread 8.6) | 47.6 (n=3, spread 3.3) | 46.2 (n=3, spread 9.7) | 52.5 (n=3, spread 10.6) | 59.1 (n=3, spread 5.1) |
| U_emit_pm | 4.2 (n=3, spread 1.3) | 4.6 (n=3, spread 1.1) | 4.4 (n=3, spread 1.7) | 5.0 (n=3, spread 0.6) | 5.8 (n=3, spread 0.3) |

## Wall-s
| workload | R | A1 | D1 | D1p | D0p |
|---|---|---|---|---|---|
| B_full | 219.3 (n=3, spread 31.4) | 223.4 (n=3, spread 29.6) | 191.8 (n=3, spread 36.3) | 251.2 (n=3, spread 29.1) | 124.2 (n=3, spread 13.6) |
| B_edit_hub | 167.0 (n=3, spread 7.5) | 194.3 (n=3, spread 45.9) | 162.8 (n=3, spread 30.7) | 262.1 (n=3, spread 32.8) | - |
| B_edit_leaf | 90.8 (n=3, spread 5.4) | 90.9 (n=3, spread 15.0) | 86.1 (n=3, spread 28.6) | 172.1 (n=3, spread 28.1) | - |
| U_check | 33.0 (n=3, spread 8.2) | 31.7 (n=3, spread 4.9) | 28.3 (n=3, spread 4.3) | 31.8 (n=3, spread 2.7) | - |
| U_build | 10.6 (n=3, spread 3.1) | 10.0 (n=3, spread 1.8) | 10.5 (n=3, spread 1.1) | 10.5 (n=3, spread 1.1) | - |
| U_probe | 7.1 (n=3, spread 2.9) | 8.7 (n=3, spread 2.5) | 8.0 (n=3, spread 1.4) | 7.5 (n=3, spread 1.4) | - |
| U_gates | 62.9 (n=3, spread 11.8) | 69.2 (n=3, spread 14.1) | 59.9 (n=3, spread 17.6) | 53.1 (n=3, spread 14.4) | - |
| U_emit_cli | 62.2 (n=3, spread 14.1) | 55.4 (n=3, spread 11.5) | 64.4 (n=3, spread 12.8) | 63.6 (n=3, spread 14.0) | 82.5 (n=3, spread 3.7) |
| U_emit_drv | 38.5 (n=3, spread 12.0) | 30.4 (n=3, spread 0.9) | 28.4 (n=3, spread 6.0) | 35.0 (n=3, spread 3.9) | 44.0 (n=3, spread 2.8) |
| U_emit_pm | 3.3 (n=3, spread 1.1) | 3.2 (n=3, spread 1.1) | 3.2 (n=3, spread 0.9) | 3.5 (n=3, spread 0.6) | 4.3 (n=3, spread 1.0) |

## user-mode instructions (G), median
| workload | R | A1 | D1 | D1p | D0p |
|---|---|---|---|---|---|
| B_full | 1720.0 | 1659.6 | 1473.5 | 794.3 | 658.9 |
| B_edit_hub | 1257.9 | 1208.5 | 1084.7 | 804.4 | - |
| B_edit_leaf | 355.6 | 375.3 | 353.5 | 523.9 | - |
| U_check | 132.6 | 134.0 | 145.3 | 148.4 | - |
| U_build | 42.2 | 43.1 | 43.0 | 44.6 | - |
| U_probe | 25.4 | 26.6 | 26.9 | 28.2 | - |
| U_gates | 162.6 | 164.2 | 166.7 | 173.4 | - |
| U_emit_cli | 213.9 | 222.8 | 230.9 | 245.9 | 448.1 |
| U_emit_drv | 126.3 | 131.4 | 131.3 | 140.2 | 249.5 |
| U_emit_pm | 14.1 | 14.8 | 14.6 | 16.9 | 28.9 |

## peak RSS of largest process (MB), median
| workload | R | A1 | D1 | D1p | D0p |
|---|---|---|---|---|---|
| B_full | 4097 | 4162 | 4161 | 4085 | 4206 |
| B_edit_hub | 3999 | 4113 | 4166 | 4003 | - |
| B_edit_leaf | 3978 | 4117 | 4146 | 3967 | - |
| U_check | 2167 | 2112 | 2162 | 2086 | - |
| U_build | 274 | 277 | 275 | 278 | - |
| U_probe | 149 | 149 | 149 | 148 | - |
| U_gates | 148 | 148 | 148 | 147 | - |
| U_emit_cli | 3988 | 3981 | 4026 | 4056 | 4214 |
| U_emit_drv | 2334 | 2358 | 2357 | 2344 | 2449 |
| U_emit_pm | 272 | 272 | 274 | 278 | 296 |

## Rules R1-R3 (CPU-s)
- A1: B_full 567.4 / R 565.6 = 1.003 (R1a FAIL); IR identity checked separately; edit: B_edit_hub: +2.3 vs noise 83.3 -> not worse; B_edit_leaf: +4.5 vs noise 22.1 -> not worse; L(A1)=507.8 L(R)=502.7
  R2: L(X)-L(R) = +5.2 vs summed-spread noise 95.8
  R3 U_check: +1.1% (X 49.7 vs R 49.2)
  R3 U_gates: +1.8% (X 65.9 vs R 64.8)
- D1: B_full 458.7 / R 565.6 = 0.811 (R1a FAIL); IR identity checked separately; edit: B_edit_hub: -53.7 vs noise 52.1 -> not worse; B_edit_leaf: +7.4 vs noise 28.4 -> not worse; L(D1)=448.9 L(R)=502.7
  R2: L(X)-L(R) = -53.8 vs summed-spread noise 68.0
  R3 U_check: -2.5% (X 48.0 vs R 49.2)
  R3 U_gates: +0.4% (X 65.1 vs R 64.8)
- D1p: B_full 296.8 / R 565.6 = 0.525 (R1a PASS); IR identity checked separately; edit: B_edit_hub: -78.0 vs noise 33.0 -> not worse; B_edit_leaf: +67.6 vs noise 22.3 -> WORSE; L(D1p)=423.1 L(R)=502.7
  R2: L(X)-L(R) = -79.5 vs summed-spread noise 52.6
  R3 U_check: +6.4% (X 52.4 vs R 49.2)
  R3 U_gates: -7.8% (X 59.8 vs R 64.8)
