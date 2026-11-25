# tls/survey/

A program that dials each public host of its list once with the TLS client and prints one line per host: what was agreed, or the error and the alert, and the handshake's milliseconds. It is run by hand, is no test and is in no gate.
It opens real connections to real servers, so a person runs it, rarely: `medaka build tls/survey/survey.mdk -o /path/outside/the/tree/survey`, then run the binary; compare each host with `openssl s_client -connect HOST:443 -tls1_3 -ciphersuites TLS_CHACHA20_POLY1305_SHA256 -groups X25519 -servername HOST -verify_return_error`.
The list is large, well-known public sites, front page only: no small or personal sites, no government sites, no login or API endpoints. A host that answers with a 429 or a block page is removed from the list.
The program sends `GET /` with `Host`, `Connection: close` and `User-Agent: medaka-tls-survey` and nothing else, and does not retry a host.
`RESULTS-<date>.md` is the record of one run: the table of each host's outcome beside `s_client`'s, the counts, and what they decide.
`python3 -I tls/survey/summarise.py tls/survey/RESULTS-<date>.md` derives the counts from the table; a record's counts are that output.
Its manifest grants `Net` with no host, because each session's host is a value of the list: it is not the pinned `tls/examples/get.mdk`.
