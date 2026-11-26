# TLS survey of real hosts with `openssl s_client`, 2026-11-26: what the servers accept

One run on 2026-11-26 (UTC, 08:22 to 09:02) of `openssl s_client` against
119 public hosts, nine offers each. No Medaka code ran: this is a measurement
of the servers, to put numbers on gaps the client does not fill. It is a dated
record, not a gate: one run, one network, one day. It is the fourth record of
the survey, beside `RESULTS-2026-11-25.md`, `RESULTS-2026-11-25-tls12.md` and
`RESULTS-2026-11-26.md`, and it was run because the owner of the repository
allowed a survey of about a hundred hosts with `s_client` only.

- Box: Debian 13, x86_64, Linux 6.12, outbound internet access. `OpenSSL
  3.5.7 9 Jun 2026` (`openssl version`).
- Each (offer, host) pair was dialled once, port 443, `-servername HOST`, a 15 s
  `timeout`, input `/dev/null`, two seconds between connections, no retry. No
  HTTP request was sent: the connection ends after the handshake. The offers
  went one after another across the whole list, so a host was dialled about
  every four minutes. No other host was dialled.
- The list is large, well-known public sites: the 28 hosts of `survey.mdk` and
  91 more (the list is in the table below). No government or personal sites, no
  login or API endpoints.
- The offers are `s_client`'s, not this client's: its ClientHello carries other
  extensions and another order of signature schemes, so the table says what a
  server accepts of that offer. `s_client` also checks the server's ECDSA
  certificate against its own `-groups` before it goes on (`wrong curve`), which
  is the client side of OpenSSL's curve rule and not a message of the server.

| offer | options | what it plays |
|---|---|---|
| P1 | `-ciphersuites TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256 -cipher ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256 -groups X25519:P-256 -showcerts` | the default offer of this client, both versions, six suites, two groups |
| P2 | `-tls1_3 -ciphersuites TLS_AES_256_GCM_SHA384 -groups X25519:P-256` | TLS 1.3, AES-256-GCM alone |
| P3 | `-tls1_2` and the four TLS 1.2 suites of P1, `-groups X25519:P-256` | TLS 1.2 alone |
| P4 | as P3, `-groups P-256` | TLS 1.2, a server with no X25519 |
| P5 | `-tls1_2 -cipher ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384 -groups X25519:P-256` | TLS 1.2, AES-256-GCM alone |
| P6 | `-tls1_3`, the two TLS 1.3 suites of P1, `-groups P-256` | TLS 1.3, P-256 alone |
| P7 | as P6, `-groups X25519` | TLS 1.3 with the group of the first two records |
| P8 | as P3, `-groups X25519` | TLS 1.2 with the group of the first two records |
| P9 | as P3, `-groups P-384` | TLS 1.2, P-384 alone |

Cells: version, suite (`cha` ChaCha20-Poly1305, `a128` and `a256` AES-GCM; `E-`
and `R-` the ECDSA and RSA suites of TLS 1.2) and the group agreed (`x` X25519,
`p256`, `p384`); or `alert <name>` received from the server, or `fail <why>`
(`wrong_curve` is `s_client`'s own check, `other` an error with no alert, such
as a timeout or an end of file). `key` is the algorithm of the leaf certificate
in P1.


| host | key | P1 | P2 | P3 | P4 | P5 | P6 | P7 | P8 | P9 |
|---|---|---|---|---|---|---|---|---|---|---|
| example.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.google.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| cloudflare.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.wikipedia.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| github.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.amazon.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.microsoft.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.apple.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.mozilla.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.debian.org | RSA-4096 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.python.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.rust-lang.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| go.dev | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.openssl.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| letsencrypt.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | alert handshake_failure |
| nginx.org | EC-P-256 | 1.2 E-cha x | alert protocol_version | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | alert protocol_version | alert protocol_version | alert handshake_failure | alert handshake_failure |
| www.bbc.co.uk | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.nytimes.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| stackoverflow.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.reddit.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.kernel.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.eff.org | RSA-2048 | 1.2 R-cha x | alert protocol_version | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | alert protocol_version | alert protocol_version | 1.2 R-cha x | 1.2 R-cha p384 |
| www.facebook.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 p256 | 1.2 E-a128 p256 | 1.2 E-a256 p256 | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.linkedin.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.netflix.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.paypal.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.ibm.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.cnn.com | EC-P-384 | 1.3 cha x | 1.3 a256 x | alert handshake_failure | alert handshake_failure | alert handshake_failure | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | 1.2 E-cha p384 |
| www.yahoo.com | EC-P-256 | 1.3 a128 x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.bing.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| duckduckgo.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.instagram.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 p256 | 1.2 E-a128 p256 | 1.2 E-a256 p256 | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.pinterest.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.twitch.tv | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.spotify.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.dropbox.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| slack.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| zoom.us | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.salesforce.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.cisco.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.intel.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.nvidia.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.amd.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.samsung.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.sony.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.hp.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | alert handshake_failure | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.dell.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.lenovo.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.ebay.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | alert handshake_failure |
| www.walmart.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.target.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.bestbuy.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.etsy.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.shopify.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| stripe.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.godaddy.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.namecheap.com | EC-P-384 | 1.3 cha x | 1.3 a256 x | fail wrong_curve | fail wrong_curve | fail wrong_curve | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | 1.2 E-a128 p384 |
| wordpress.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| wordpress.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| medium.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.quora.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.imdb.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.bbc.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.theguardian.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.reuters.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.washingtonpost.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.forbes.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.bloomberg.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.wsj.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.npr.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.nature.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| arxiv.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.ietf.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.w3.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.gnu.org | RSA-2048 | 1.3 cha x | fail connection_refused | fail other | fail other | fail other | fail other | fail other | 1.2 R-cha x | 1.2 R-cha p384 |
| www.freebsd.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.openbsd.org | RSA-4096 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| ubuntu.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| fedoraproject.org | RSA-4096 | 1.3 cha x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| archlinux.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.redhat.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.suse.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.docker.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| kubernetes.io | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | alert handshake_failure |
| www.npmjs.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| pypi.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| crates.io | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| rubygems.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| nodejs.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.ruby-lang.org | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.php.net | EC-P-256 | 1.3 a128 x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 a128 p256 | 1.3 a128 x | alert handshake_failure | alert handshake_failure |
| www.haskell.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| kotlinlang.org | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.swift.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| julialang.org | RSA-2048 | 1.2 R-cha x | alert protocol_version | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | alert protocol_version | alert protocol_version | 1.2 R-cha x | 1.2 R-cha p384 |
| ocaml.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| gitlab.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| bitbucket.org | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-a128 x | alert handshake_failure |
| sourceforge.net | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| aws.amazon.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| cloud.google.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.digitalocean.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.heroku.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| vercel.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | 1.2 R-cha p384 |
| www.netlify.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | alert handshake_failure |
| www.ovhcloud.com | EC-P-256 | 1.2 E-cha x | alert protocol_version | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | alert protocol_version | alert protocol_version | alert handshake_failure | alert handshake_failure |
| www.baidu.com | RSA-2048 | 1.2 R-a128 p256 | alert protocol_version | 1.2 R-a128 p256 | 1.2 R-a128 p256 | alert handshake_failure | alert protocol_version | alert protocol_version | alert handshake_failure | alert handshake_failure |
| www.booking.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.airbnb.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | alert handshake_failure | alert handshake_failure |
| www.ikea.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.mit.edu | RSA-2048 | 1.2 R-cha x | alert protocol_version | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | alert protocol_version | alert protocol_version | 1.2 R-cha x | alert handshake_failure |
| www.stanford.edu | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | alert handshake_failure |
| www.ox.ac.uk | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.berkeley.edu | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.siemens.com | EC-P-256 | 1.3 a128 x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 a128 p256 | 1.3 a128 x | fail wrong_curve | fail wrong_curve |
| www.toyota.com | RSA-2048 | 1.3 a128 x | 1.3 a256 x | 1.2 R-a128 x | 1.2 R-a128 p256 | 1.2 R-a256 x | 1.3 a128 p256 | 1.3 a128 x | 1.2 R-a128 x | 1.2 R-a128 p384 |
| www.nike.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-cha x | 1.2 E-cha p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |
| www.visa.com | EC-P-256 | 1.3 cha x | 1.3 a256 x | 1.2 E-a128 x | 1.2 E-a128 p256 | 1.2 E-a256 x | 1.3 cha p256 | 1.3 cha x | fail wrong_curve | fail wrong_curve |
| www.mastercard.com | RSA-2048 | 1.3 cha x | 1.3 a256 x | 1.2 R-cha x | 1.2 R-cha p256 | 1.2 R-a256 x | 1.3 cha p256 | 1.3 cha x | 1.2 R-cha x | alert handshake_failure |

## Counts

Derived from the table above, and equal to the counts of the run's own script,
which is not in the tree (its raw output, one file per offer and host, is in the
scratch directory of the run and is not kept). Hosts: 119. `-` rows of the table
are not repeated here.

| offer | completed | refused by an alert | other failure |
|---|---|---|---|
| P1 default offer | 119 | 0 | 0 |
| P2 TLS 1.3, AES-256-GCM alone | 112 | 6 `protocol_version` | 1 connection refused |
| P3 TLS 1.2, X25519 and P-256 | 116 | 1 `handshake_failure` | 2 |
| P4 TLS 1.2, P-256 alone | 116 | 1 `handshake_failure` | 2 |
| P5 TLS 1.2, AES-256-GCM alone | 114 | 3 `handshake_failure` | 2 |
| P6 TLS 1.3, P-256 alone | 112 | 6 `protocol_version` | 1 |
| P7 TLS 1.3, X25519 alone | 112 | 6 `protocol_version` | 1 |
| P8 TLS 1.2, X25519 alone | 81 | 16 `handshake_failure` | 22 `wrong_curve` |
| P9 TLS 1.2, P-384 alone | 54 | 48 `handshake_failure` | 17 `wrong_curve` |

P1, by what the server agreed: 101 with TLS 1.3 and `TLS_CHACHA20_POLY1305_SHA256`,
12 with TLS 1.3 and `TLS_AES_128_GCM_SHA256`, all over X25519; and 6 over TLS 1.2:
`nginx.org` and `www.ovhcloud.com` with ECDHE-ECDSA-CHACHA20-POLY1305 and
X25519, `www.eff.org`, `julialang.org` and `www.mit.edu` with
ECDHE-RSA-CHACHA20-POLY1305 and X25519, and `www.baidu.com` with
ECDHE-RSA-AES128-GCM-SHA256 over P-256. Leaf keys of the 119: RSA-2048 60,
ECDSA P-256 54, RSA-4096 3, ECDSA P-384 2 (`www.cnn.com`, `www.namecheap.com`).

`www.gnu.org` answered P1 and then refused the connection once (P2) and timed
out five times (P3 to P7: the five `rc=124` of the run), and answered P8 and P9
again. Its rows for P2 to P7 are transport failures, not evidence about its
protocol, and it is left out of every sentence below that counts hosts for or
against an offer. It was not dialled again.

## What it decides

1. **SHA-384 and AES-256-GCM: no host needed them.** All 119 hosts completed
   the default offer, which has neither. No host refused P1 and accepted
   AES-256-GCM alone (P2, P5): the set of hosts that need `0x1302`, `0xc030` or
   `0xc02c` is empty in this sample. Most hosts accept AES-256-GCM (112 under
   TLS 1.3, 114 under TLS 1.2), so a server can be reached with it; none must be.
2. **P-256 as a group: one host needed the exchange, three needed it listed.**
   Six of the 119 hosts have no TLS 1.3 (P7 refuses with `protocol_version`).
   Of those six, `www.baidu.com` completes TLS 1.2 only over P-256: with X25519
   alone (P8) it answers `handshake_failure`, and with the default offer it
   agreed `prime256v1`. It is the one host here that a client with no P-256
   exchange could not reach. `nginx.org` and `www.ovhcloud.com` have ECDSA P-256
   certificates and also refuse X25519 alone with `handshake_failure` (the
   server's curve rule) but complete with P-256 listed, over X25519: they need
   P-256 in the list, not the exchange. The other three of the six (`www.eff.org`,
   `julialang.org`, `www.mit.edu`) complete with X25519 alone.
3. **The retry was never needed.** All 113 hosts that speak TLS 1.3 agreed
   X25519 from the default offer, so none would have answered a first hello
   that shares X25519 with a HelloRetryRequest for P-256. All 112 that answered
   P6 completed with P-256 alone. This sample has no TLS 1.3 server that
   prefers P-256 over X25519.
4. **P-384 as a group: no host needed it.** `www.cnn.com` and
   `www.namecheap.com` have P-384 leaves and refuse TLS 1.2 unless P-384 is
   listed (P3, P4, P5 and P8: `handshake_failure` from `www.cnn.com`,
   `wrong_curve` from `s_client` for `www.namecheap.com`), and complete with
   P-384 alone (P9); both speak TLS 1.3, which this client reaches without it.
   None of the six hosts without TLS 1.3 has a P-384 leaf (their keys are
   ECDSA P-256 for two and RSA for four).
5. **Which suite a server takes from the default offer.** With
   ChaCha20-Poly1305 first, 101 TLS 1.3 hosts took it and 12 took AES-128-GCM
   (`www.amazon.com` and `www.php.net` among them); under TLS 1.2, five took
   ChaCha20-Poly1305 and one (`www.baidu.com`) AES-128-GCM. Whether any of those
   13 hosts refuses ChaCha20-Poly1305 is not measured: no offer here was
   AES-128-GCM alone, so the table does not show that the AES-128-GCM suites
   reached a host that ChaCha20-Poly1305 alone would not have.

## What it does not show

- The offers are `s_client`'s. A server's answer to this client's own
  ClientHello can differ; the earlier records (`RESULTS-2026-11-26.md`) are the
  measurement of this client on the 28 hosts that overlap, and on each of them
  that client agreed the same version and suite as P1 (checked by a script over
  the two tables; `nginx.org` and `www.eff.org` over TLS 1.2).
- 119 large public hosts, one run, one network. The six hosts without TLS 1.3
  are a small tail: `www.baidu.com` is one of six, so 1 of 119 here is not a
  rate. Servers of older stacks (a TLS 1.2-only enterprise or an appliance) are
  what the sample was not built to find; a library meant to reach them could meet
  suites and groups that no host here used.
- `s_client`'s `wrong_curve` is its own check. It is shown as such and is not
  counted as a server's refusal.
- Whether a server accepts a first hello that shares X25519 and lists P-256 (the
  default offer of this client) and answers a HelloRetryRequest to P-256 is not
  measured: no host asked for it.
